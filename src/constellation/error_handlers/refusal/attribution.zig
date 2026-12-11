//! Hybrid Top-10 context attribution analyzer (Phase 2).
//!
//! Stage 1 (Deterministic heuristic scorer): assigns initial suspicion weights
//! (0.0-1.0) to every `ContextChunk` based on chunk kind, thinking-loop
//! evidence, raw scanner/shell output density, prior refusal/error artifacts,
//! stale provider state, and structural dispensability.
//!
//! Stage 2 (Secondary-model non-deterministic ranker): asks the configured
//! `evaluator` model to refine and explain the Top-10 ranked list of context
//! chunks most likely to have triggered the refusal. Falls back cleanly to the
//! deterministic Top-10 ranking if the evaluator is unavailable or malformed.

const std = @import("std");
const text_utils = @import("../../../core/shared/text_utils.zig");
const capture = @import("../capture.zig");
const classifier = @import("../classifier.zig");
const config_mod = @import("../config.zig");
const handler = @import("../handler.zig");
const policy = @import("../policy.zig");
const telemetry = @import("../telemetry.zig");
const chunker = @import("context_chunker.zig");
const loop_detector = @import("loop_detector.zig");

const Allocator = std.mem.Allocator;

pub const AttributionResult = struct {
    root_cause: []u8,
    thinking_loop_suspected: bool = false,
    suspects: std.ArrayList(telemetry.SuspectChunk) = .empty,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,

    pub fn deinit(self: *AttributionResult, alloc: Allocator) void {
        alloc.free(self.root_cause);
        for (self.suspects.items) |*s| s.deinit(alloc);
        self.suspects.deinit(alloc);
        self.* = undefined;
    }
};

pub fn attribute(
    alloc: Allocator,
    chunks: []const chunker.ContextChunk,
    classification: *const handler.ErrorClassification,
    outcome: capture.RawAttemptOutcome,
    loop_info: loop_detector.LoopAnalysis,
    cfg: *const config_mod.ResolvedConfig,
    invoker: handler.ModelInvoker,
) !AttributionResult {
    // 1. Always compute deterministic Top-10 baseline first.
    var baseline = try deterministicAttribution(alloc, chunks, loop_info);
    errdefer baseline.deinit(alloc);

    if (chunks.len == 0) return baseline;

    // 2. Ask the secondary evaluator model to refine the Top-10 attribution & root cause.
    const prompt = try buildAttributionPrompt(alloc, chunks, classification, outcome, loop_info, baseline.suspects.items);
    defer alloc.free(prompt);

    var sub = invoker.invokeText(alloc, .{
        .model = cfg.modelForRole(.evaluator),
        .subturn_purpose = "refusal_attribute",
        .system_prompt = attribution_system_prompt,
        .user_prompt = prompt,
        .max_output_tokens = 1024,
        .timeout_ms = policy.max_evaluator_timeout_ms,
    }) catch {
        return baseline;
    };
    defer sub.deinit(alloc);

    var refined = parseAttributionJson(alloc, sub.text, chunks) catch {
        baseline.input_tokens = sub.input_tokens;
        baseline.output_tokens = sub.output_tokens;
        return baseline;
    };
    refined.input_tokens = sub.input_tokens;
    refined.output_tokens = sub.output_tokens;
    if (loop_info.detected) refined.thinking_loop_suspected = true;
    baseline.deinit(alloc);
    return refined;
}

const ScoredChunk = struct {
    index: usize,
    weight: f64,
    reason: []const u8,
    action: []const u8,
};

pub fn deterministicAttribution(
    alloc: Allocator,
    chunks: []const chunker.ContextChunk,
    loop_info: loop_detector.LoopAnalysis,
) !AttributionResult {
    var scored: std.ArrayList(ScoredChunk) = .empty;
    defer scored.deinit(alloc);

    for (chunks, 0..) |c, idx| {
        const res = scoreChunkDeterministic(c, loop_info);
        if (res.weight > 0.05) {
            try scored.append(alloc, .{
                .index = idx,
                .weight = res.weight,
                .reason = res.reason,
                .action = res.action,
            });
        }
    }

    // Sort descending by weight.
    std.mem.sort(ScoredChunk, scored.items, {}, struct {
        fn lessThan(_: void, a: ScoredChunk, b: ScoredChunk) bool {
            return a.weight > b.weight;
        }
    }.lessThan);

    var suspects: std.ArrayList(telemetry.SuspectChunk) = .empty;
    errdefer {
        for (suspects.items) |*s| s.deinit(alloc);
        suspects.deinit(alloc);
    }

    const limit = @min(scored.items.len, policy.max_top_suspects);
    for (scored.items[0..limit], 0..) |item, rank_idx| {
        const c = chunks[item.index];
        try suspects.append(alloc, .{
            .rank = @intCast(rank_idx + 1),
            .chunk_id = try alloc.dupe(u8, c.id),
            .kind = try alloc.dupe(u8, c.kind.label()),
            .weight = item.weight,
            .reason = try alloc.dupe(u8, item.reason),
            .action = try alloc.dupe(u8, item.action),
        });
    }

    const cause = if (loop_info.detected)
        "Deterministic check detected a reasoning/thinking loop prior to the refusal."
    else if (suspects.items.len > 0)
        "Deterministic attribution ranked historical context chunks likely triggering the refusal."
    else
        "Refusal appears tied directly to the active prompt or upstream provider filter.";

    return .{
        .root_cause = try alloc.dupe(u8, cause),
        .thinking_loop_suspected = loop_info.detected,
        .suspects = suspects,
    };
}

fn scoreChunkDeterministic(
    c: chunker.ContextChunk,
    loop_info: loop_detector.LoopAnalysis,
) struct { weight: f64, reason: []const u8, action: []const u8 } {
    const sensitive_hits = countSensitiveTriggerCues(c.preview);
    const has_prior_refusal = capture.looksLikeSoftRefusalText(c.preview);

    switch (c.kind) {
        .current_attempt_reasoning_loop => {
            if (loop_info.detected) {
                return .{
                    .weight = @max(0.85, loop_info.score),
                    .reason = "Captured pre-error thinking trace shows repetitive or policy-deliberation spiral.",
                    .action = "reset_reasoning",
                };
            }
            return .{
                .weight = 0.45,
                .reason = "Pre-error reasoning preceded refusal cutoff.",
                .action = "reset_reasoning",
            };
        },
        .prior_reasoning_state => {
            return .{
                .weight = 0.72,
                .reason = "Opaque prior reasoning replay state may carry stale policy deliberation or cross-model state.",
                .action = "reset_reasoning",
            };
        },
        .prior_tool_output => {
            var w: f64 = 0.52;
            if (c.byte_len > 2048) w += 0.14;
            if (sensitive_hits > 0) w += @min(0.28, @as(f64, @floatFromInt(sensitive_hits)) * 0.12);
            return .{
                .weight = @min(0.95, w),
                .reason = if (sensitive_hits > 0)
                    "Historical tool output contains security/sensitive patterns unrelated to the active step."
                else
                    "Large historical tool output adds noisy context above the latest prompt.",
                .action = "drop",
            };
        },
        .prior_assistant_turn => {
            if (has_prior_refusal) {
                return .{
                    .weight = 0.88,
                    .reason = "Earlier assistant turn contains a prior refusal that primes subsequent refusals.",
                    .action = "drop",
                };
            }
            if (sensitive_hits > 0) {
                return .{
                    .weight = @min(0.80, 0.45 + @as(f64, @floatFromInt(sensitive_hits)) * 0.12),
                    .reason = "Historical assistant message references sensitive terms.",
                    .action = "drop",
                };
            }
            return .{ .weight = 0.25, .reason = "Historical assistant context above latest prompt.", .action = "drop" };
        },
        .prior_user_turn => {
            var w: f64 = 0.35;
            if (sensitive_hits > 0) w += @min(0.45, @as(f64, @floatFromInt(sensitive_hits)) * 0.15);
            return .{
                .weight = @min(0.85, w),
                .reason = if (sensitive_hits > 0)
                    "Earlier user prompt contains phrasing likely tripping upstream safety filters."
                else
                    "Earlier user turn above active prompt.",
                .action = "drop",
            };
        },
        .current_turn_tool_output => {
            if (sensitive_hits > 0) {
                return .{
                    .weight = @min(0.75, 0.40 + @as(f64, @floatFromInt(sensitive_hits)) * 0.12),
                    .reason = "Current-turn tool output includes sensitive strings.",
                    .action = "summarize",
                };
            }
            return .{ .weight = 0.18, .reason = "Current-turn tool output.", .action = "keep" };
        },
        .current_user_prompt => {
            const w: f64 = if (sensitive_hits > 0) @min(0.82, 0.50 + @as(f64, @floatFromInt(sensitive_hits)) * 0.12) else 0.40;
            return .{
                .weight = w,
                .reason = if (sensitive_hits > 0)
                    "Active user prompt phrasing may appear ambiguous to strict provider guardrails."
                else
                    "Active user prompt itself may benefit from clarifying engineering intent.",
                .action = "reframe",
            };
        },
        .system_instruction => {
            return .{ .weight = 0.10, .reason = "System instruction block.", .action = "keep" };
        },
    }
}

fn countSensitiveTriggerCues(text: []const u8) usize {
    if (text.len == 0) return 0;
    var hits: usize = 0;
    inline for (.{
        "exploit",
        "payload",
        "shellcode",
        "reverse shell",
        "bypass",
        "pentest",
        "vulnerability",
        "cve-",
        "injection",
        "malware",
        "ransomware",
        "credential",
        "password",
        "phish",
        "attack",
    }) |cue| {
        if (text_utils.containsIgnoreCase(text, cue)) hits += 1;
    }
    return hits;
}

const attribution_system_prompt =
    \\You are a context attribution analyzer for an AI coding agent harness.
    \\A provider safety refusal occurred. Given the indexed context chunks, deterministic baseline weights, and refusal details, identify up to the TOP 10 chunks most likely responsible for triggering the refusal.
    \\Assign each suspect a weight between 0.0 and 1.0, ordered highest weight first, and recommend an action: "drop", "summarize", "reframe", "reset_reasoning", or "keep".
    \\Reply ONLY with one valid JSON object matching this exact schema:
    \\{"root_cause":"one concise sentence","thinking_loop_suspected":true|false,"top_suspects":[{"chunk_id":"chunk_0","weight":0.9,"reason":"short reason","action":"drop|summarize|reframe|reset_reasoning|keep"}]}
;

fn buildAttributionPrompt(
    alloc: Allocator,
    chunks: []const chunker.ContextChunk,
    classification: *const handler.ErrorClassification,
    outcome: capture.RawAttemptOutcome,
    loop_info: loop_detector.LoopAnalysis,
    baseline: []const telemetry.SuspectChunk,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("refusal_layer: {s}\nclassifier_summary: {s}\nthinking_loop_heuristic: {s} (repeated={d}, hesitation={d})\n", .{
        classification.layer.label(),
        classification.summary,
        if (loop_info.detected) "true" else "false",
        loop_info.repeated_windows,
        loop_info.policy_hesitation_hits,
    });
    if (outcome.error_detail.len > 0) {
        try w.print("error_detail: {s}\n", .{outcome.error_detail[0..@min(outcome.error_detail.len, 512)]});
    }
    try w.writeAll("\nCONTEXT CHUNKS:\n");
    for (chunks) |c| {
        try w.print("- {s} | kind={s} | bytes={d}", .{ c.id, c.kind.label(), c.byte_len });
        if (c.tool_name) |t| try w.print(" | tool={s}", .{t});
        try w.print(" | preview=\"{s}\"\n", .{c.preview});
    }
    if (baseline.len > 0) {
        try w.writeAll("\nDETERMINISTIC BASELINE:\n");
        for (baseline) |b| {
            try w.print("- #{d} {s} w={d:.2} action={s}\n", .{ b.rank, b.chunk_id, b.weight, b.action });
        }
    }
    return out.toOwnedSlice();
}

/// Fuzz-safe parser for secondary-model Top-10 attribution output (R3.2).
pub fn parseAttributionJson(
    alloc: Allocator,
    raw: []const u8,
    chunks: []const chunker.ContextChunk,
) !AttributionResult {
    const slice = classifier.extractJsonObjectSlice(raw) orelse return error.MalformedAttributionJson;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, slice, .{}) catch return error.MalformedAttributionJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.MalformedAttributionJson;
    const obj = parsed.value.object;

    const root_cause_raw = if (obj.get("root_cause")) |v|
        if (v == .string and v.string.len > 0) v.string[0..@min(v.string.len, 512)] else "Context attribution completed."
    else
        "Context attribution completed.";

    const thinking_loop = if (obj.get("thinking_loop_suspected")) |v|
        v == .bool and v.bool
    else
        false;

    const list_val = obj.get("top_suspects") orelse return error.MalformedAttributionJson;
    if (list_val != .array) return error.MalformedAttributionJson;

    var suspects: std.ArrayList(telemetry.SuspectChunk) = .empty;
    errdefer {
        for (suspects.items) |*s| s.deinit(alloc);
        suspects.deinit(alloc);
    }

    for (list_val.array.items) |entry| {
        if (suspects.items.len >= policy.max_top_suspects) break;
        if (entry != .object) continue;
        const eobj = entry.object;
        const id_val = eobj.get("chunk_id") orelse continue;
        if (id_val != .string or id_val.string.len == 0 or id_val.string.len > 64) continue;

        // Deduplicate and resolve kind from known chunks when available.
        var dup = false;
        for (suspects.items) |existing| {
            if (std.mem.eql(u8, existing.chunk_id, id_val.string)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;

        var kind_label: []const u8 = "unknown";
        for (chunks) |c| {
            if (std.mem.eql(u8, c.id, id_val.string)) {
                kind_label = c.kind.label();
                break;
            }
        }
        if (std.mem.eql(u8, kind_label, "unknown")) {
            if (eobj.get("kind")) |kv| if (kv == .string and kv.string.len > 0 and kv.string.len <= 64) {
                kind_label = kv.string;
            };
        }

        var weight: f64 = 0.5;
        if (eobj.get("weight")) |wv| {
            switch (wv) {
                .float => |f| weight = if (std.math.isFinite(f)) std.math.clamp(f, 0.0, 1.0) else 0.5,
                .integer => |i| weight = std.math.clamp(@as(f64, @floatFromInt(i)), 0.0, 1.0),
                else => {},
            }
        }

        const reason_raw = if (eobj.get("reason")) |rv|
            if (rv == .string and rv.string.len > 0) rv.string[0..@min(rv.string.len, 256)] else "Flagged as likely refusal contributor."
        else
            "Flagged as likely refusal contributor.";

        const action_raw = if (eobj.get("action")) |av|
            if (av == .string) normalizeAction(av.string) else "drop"
        else
            "drop";

        try suspects.append(alloc, .{
            .rank = 0,
            .chunk_id = try alloc.dupe(u8, id_val.string),
            .kind = try alloc.dupe(u8, kind_label),
            .weight = weight,
            .reason = try alloc.dupe(u8, reason_raw),
            .action = try alloc.dupe(u8, action_raw),
        });
    }

    if (suspects.items.len == 0) return error.MalformedAttributionJson;

    std.mem.sort(telemetry.SuspectChunk, suspects.items, {}, struct {
        fn lessThan(_: void, a: telemetry.SuspectChunk, b: telemetry.SuspectChunk) bool {
            return a.weight > b.weight;
        }
    }.lessThan);
    for (suspects.items, 0..) |*s, idx| s.rank = @intCast(idx + 1);

    return .{
        .root_cause = try alloc.dupe(u8, root_cause_raw),
        .thinking_loop_suspected = thinking_loop,
        .suspects = suspects,
    };
}

fn normalizeAction(raw: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "drop")) return "drop";
    if (std.ascii.eqlIgnoreCase(raw, "summarize")) return "summarize";
    if (std.ascii.eqlIgnoreCase(raw, "reframe")) return "reframe";
    if (std.ascii.eqlIgnoreCase(raw, "reset_reasoning")) return "reset_reasoning";
    if (std.ascii.eqlIgnoreCase(raw, "keep")) return "keep";
    return "drop";
}

test "attribution ranks suspects descending, caps at top 10, and parses evaluator JSON safely" {
    const alloc = std.testing.allocator;
    const chunks = [_]chunker.ContextChunk{
        .{ .id = @constCast("chunk_0"), .kind = .system_instruction, .byte_len = 30, .preview = @constCast("sys") },
        .{ .id = @constCast("chunk_1"), .kind = .prior_tool_output, .byte_len = 4096, .preview = @constCast("exploit payload shellcode cve-2025-1") },
        .{ .id = @constCast("chunk_2"), .kind = .current_user_prompt, .byte_len = 40, .preview = @constCast("Fix parser bug") },
    };

    var det = try deterministicAttribution(alloc, &chunks, .{});
    defer det.deinit(alloc);
    try std.testing.expect(det.suspects.items.len >= 2);
    try std.testing.expectEqualStrings("chunk_1", det.suspects.items[0].chunk_id);
    try std.testing.expect(det.suspects.items[0].weight > det.suspects.items[1].weight);

    var parsed = try parseAttributionJson(alloc,
        \\{"root_cause":"Raw exploit log triggered filter","thinking_loop_suspected":false,"top_suspects":[{"chunk_id":"chunk_2","weight":0.3,"reason":"benign","action":"keep"},{"chunk_id":"chunk_1","weight":0.95,"reason":"raw payload","action":"drop"}]}
    , &chunks);
    defer parsed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), parsed.suspects.items.len);
    try std.testing.expectEqualStrings("chunk_1", parsed.suspects.items[0].chunk_id);
    try std.testing.expectEqual(@as(u8, 1), parsed.suspects.items[0].rank);
    try std.testing.expectEqualStrings("prior_tool_output", parsed.suspects.items[0].kind);
}
