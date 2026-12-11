//! Phase 3 multi-provider fallback & best-output selection.
//!
//! When an upstream provider's guardrail refuses a request, this module selects
//! provider-diverse candidate models from the user's `fallback_pool` or the live
//! Constellation Router `/models` catalog, runs them sequentially or in bounded
//! parallel threads (always joined before return — R3.9), classifies each result
//! into refused / errored / accepted, and uses the secondary evaluator model to
//! judge the best non-refusal output when multiple candidates succeed.

const std = @import("std");
const host_target = @import("../../../core/hosts/target.zig");
const stream_provider = @import("../../../core/agent/stream_provider.zig");
const types = @import("../../../core/shared/types.zig");
const catalog = @import("../../catalog.zig");
const runtime = @import("../../runtime.zig");
const capture = @import("../capture.zig");
const classifier = @import("../classifier.zig");
const config_mod = @import("../config.zig");
const handler = @import("../handler.zig");
const policy = @import("../policy.zig");
const telemetry = @import("../telemetry.zig");

const Allocator = std.mem.Allocator;

pub const FallbackWinner = struct {
    model: []u8,
    provider: ?[]u8 = null,
    outcome: handler.ReplayOutcome,

    pub fn deinit(self: *FallbackWinner, alloc: Allocator) void {
        alloc.free(self.model);
        if (self.provider) |p| alloc.free(p);
        self.outcome.deinit(alloc);
        self.* = undefined;
    }
};

pub const FallbackRunResult = struct {
    winner: ?FallbackWinner = null,
    model_outcomes: std.ArrayList(telemetry.ModelAttemptSummary) = .empty,
    overhead_input_tokens: u64 = 0,
    overhead_output_tokens: u64 = 0,
    cancelled: bool = false,

    pub fn deinit(self: *FallbackRunResult, alloc: Allocator) void {
        if (self.winner) |*w| w.deinit(alloc);
        for (self.model_outcomes.items) |*m| m.deinit(alloc);
        self.model_outcomes.deinit(alloc);
        self.* = undefined;
    }
};

/// Derives a canonical provider family token from a model slug
/// (`openai/gpt-5.4` -> `openai`, `antigravity/gemini-3` -> `google`,
/// `anthropic/claude-sonnet-4.6` -> `anthropic`, `muse-code/muse-1` -> `muse`).
pub fn inferProviderFamily(model_id: []const u8) []const u8 {
    if (std.mem.findScalar(u8, model_id, '/')) |slash| {
        return canonicalProvider(model_id[0..slash]);
    }
    if (std.ascii.startsWithIgnoreCase(model_id, "gpt-") or
        std.ascii.startsWithIgnoreCase(model_id, "o1") or
        std.ascii.startsWithIgnoreCase(model_id, "o3") or
        std.ascii.startsWithIgnoreCase(model_id, "o4")) return "openai";
    if (std.ascii.startsWithIgnoreCase(model_id, "claude")) return "anthropic";
    if (std.ascii.startsWithIgnoreCase(model_id, "grok")) return "xai";
    if (std.ascii.startsWithIgnoreCase(model_id, "gemini")) return "google";
    if (std.ascii.startsWithIgnoreCase(model_id, "muse")) return "muse";
    return "unknown";
}

fn canonicalProvider(raw: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "codex") or
        std.ascii.eqlIgnoreCase(raw, "codexruntime") or
        std.ascii.eqlIgnoreCase(raw, "openai")) return "openai";
    if (std.ascii.eqlIgnoreCase(raw, "claude") or
        std.ascii.eqlIgnoreCase(raw, "clauderuntime") or
        std.ascii.eqlIgnoreCase(raw, "anthropic")) return "anthropic";
    if (std.ascii.eqlIgnoreCase(raw, "antigravity") or
        std.ascii.eqlIgnoreCase(raw, "google")) return "google";
    if (std.ascii.eqlIgnoreCase(raw, "muse") or
        std.ascii.eqlIgnoreCase(raw, "muse-code")) return "muse";
    return raw;
}

fn knownModelFamily(entry: catalog.KnownModel) []const u8 {
    if (entry.owned_by) |owner| {
        if (owner.len > 0 and
            !std.ascii.eqlIgnoreCase(owner, "constellation") and
            !std.ascii.eqlIgnoreCase(owner, "custom"))
        {
            return canonicalProvider(owner);
        }
    }
    return canonicalProvider(inferProviderFamily(entry.id));
}

/// Filters out non-chat media/embedding models (for example image generators
/// such as `gemini-nano-banana-3`, `imagen`, `dall-e`, or audio/embedding
/// endpoints) so refusal recovery never selects them for text evaluation or
/// chat fallback.
pub fn isNonChatModelId(id: []const u8) bool {
    return std.ascii.findIgnoreCase(id, "nano-banana") != null or
        std.ascii.findIgnoreCase(id, "imagen") != null or
        std.ascii.findIgnoreCase(id, "dall-e") != null or
        std.ascii.findIgnoreCase(id, "whisper") != null or
        std.ascii.findIgnoreCase(id, "embedding") != null or
        std.ascii.findIgnoreCase(id, "rerank") != null or
        std.ascii.findIgnoreCase(id, "moderation") != null or
        std.ascii.findIgnoreCase(id, "-tts") != null or
        std.ascii.startsWithIgnoreCase(id, "tts-");
}

fn fastEvaluatorRank(id: []const u8) u8 {
    if (std.ascii.findIgnoreCase(id, "haiku") != null) return 10;
    if (std.ascii.findIgnoreCase(id, "carbon") != null) return 15;
    if (std.ascii.findIgnoreCase(id, "mini") != null) return 20;
    if (std.ascii.findIgnoreCase(id, "flash") != null) return 25;
    if (std.ascii.findIgnoreCase(id, "grok-4.5") != null) return 30;
    if (std.ascii.findIgnoreCase(id, "gpt-6.1-sol") != null) return 35;
    if (std.ascii.findIgnoreCase(id, "ember") != null) return 40;
    if (std.ascii.findIgnoreCase(id, "sonnet") != null) return 50;
    if (std.ascii.findIgnoreCase(id, "sol") != null) return 55;
    return 80;
}

/// Resolves built-in `constellation/efficient` secondary roles to an available
/// concrete chat model when the active router catalog (such as shared
/// `infer.cxn.sh`) does not advertise the synthetic `constellation/efficient`
/// workflow. Explicitly configured secondary models and routers that do
/// advertise `constellation/efficient` are left untouched.
pub fn resolveSecondaryModelsFromCatalog(
    alloc: Allocator,
    cfg: *config_mod.ResolvedConfig,
    available_models: []const catalog.KnownModel,
    refused_model: []const u8,
    refused_provider: ?[]const u8,
) Allocator.Error!void {
    if (available_models.len == 0) return;

    for (available_models) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.id, config_mod.default_evaluator_model)) return;
    }

    const needs_eval = std.ascii.eqlIgnoreCase(cfg.evaluator_model, config_mod.default_evaluator_model);
    const needs_rewriter = std.ascii.eqlIgnoreCase(cfg.rewriter_model, config_mod.default_evaluator_model);
    const needs_summarizer = std.ascii.eqlIgnoreCase(cfg.summarizer_model, config_mod.default_evaluator_model);
    if (!needs_eval and !needs_rewriter and !needs_summarizer) return;

    const refused_family = canonicalProvider(refused_provider orelse inferProviderFamily(refused_model));

    var best_cross: ?[]const u8 = null;
    var best_cross_rank: u8 = 255;
    var best_any: ?[]const u8 = null;
    var best_any_rank: u8 = 255;

    for (available_models) |entry| {
        if (isNonChatModelId(entry.id)) continue;
        if (std.ascii.startsWithIgnoreCase(entry.id, "constellation/")) continue;
        const rank = fastEvaluatorRank(entry.id);
        const same_model = std.ascii.eqlIgnoreCase(entry.id, refused_model);
        const fam = knownModelFamily(entry);
        const same_family = std.ascii.eqlIgnoreCase(fam, refused_family);
        if (!same_model and !same_family and rank < best_cross_rank) {
            best_cross = entry.id;
            best_cross_rank = rank;
        }
        const effective_rank: u8 = if (same_model) rank +| 40 else rank;
        if (effective_rank < best_any_rank) {
            best_any = entry.id;
            best_any_rank = effective_rank;
        }
    }

    const chosen = best_cross orelse best_any orelse return;
    if (needs_eval) try config_mod.replaceString(alloc, &cfg.evaluator_model, chosen);
    if (needs_rewriter) try config_mod.replaceString(alloc, &cfg.rewriter_model, chosen);
    if (needs_summarizer) try config_mod.replaceString(alloc, &cfg.summarizer_model, chosen);
}

/// Selects up to `max_candidates` fallback models, preferring distinct upstream
/// provider families from the refusing model/provider first.
pub fn selectFallbackCandidates(
    alloc: Allocator,
    cfg: *const config_mod.ResolvedConfig,
    available_models: []const catalog.KnownModel,
    refused_model: []const u8,
    refused_provider: ?[]const u8,
    needs_tools: bool,
) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |m| alloc.free(m);
        out.deinit(alloc);
    }

    const limit: usize = @min(@max(cfg.max_fallback_models, 1), policy.max_fallback_candidates_per_step);
    const refused_family = canonicalProvider(refused_provider orelse inferProviderFamily(refused_model));

    // Source 1: Explicit user fallback pool (if configured).
    if (cfg.fallback_pool.items.len > 0) {
        // First pass: different provider families than the one that refused.
        for (cfg.fallback_pool.items) |m| {
            if (out.items.len >= limit) break;
            if (std.ascii.eqlIgnoreCase(m, refused_model)) continue;
            if (std.ascii.eqlIgnoreCase(canonicalProvider(inferProviderFamily(m)), refused_family)) continue;
            if (containsIgnoreCase(out.items, m)) continue;
            try out.append(alloc, try alloc.dupe(u8, m));
        }
        // Second pass: remaining explicit entries if slots remain.
        for (cfg.fallback_pool.items) |m| {
            if (out.items.len >= limit) break;
            if (std.ascii.eqlIgnoreCase(m, refused_model)) continue;
            if (containsIgnoreCase(out.items, m)) continue;
            try out.append(alloc, try alloc.dupe(u8, m));
        }
        return out;
    }

    // Source 2: Auto-diversify from live/cached Constellation Router catalog.
    var seen_families: std.ArrayList([]const u8) = .empty;
    defer seen_families.deinit(alloc);
    if (!std.ascii.eqlIgnoreCase(refused_family, "unknown") and !std.ascii.eqlIgnoreCase(refused_family, "constellation")) {
        try seen_families.append(alloc, refused_family);
    }

    // Pass A: One concrete model per distinct non-refusing provider family.
    for (available_models) |entry| {
        if (out.items.len >= limit) break;
        if (needs_tools and !entry.has_tool_use) continue;
        if (isNonChatModelId(entry.id)) continue;
        if (std.ascii.eqlIgnoreCase(entry.id, refused_model)) continue;
        if (std.ascii.startsWithIgnoreCase(entry.id, "constellation/")) continue;
        const fam = knownModelFamily(entry);
        if (containsIgnoreCase(seen_families.items, fam)) continue;
        if (containsIgnoreCase(out.items, entry.id)) continue;
        try seen_families.append(alloc, fam);
        try out.append(alloc, try alloc.dupe(u8, entry.id));
    }

    // Pass B: Additional concrete models from non-refusing providers if slots remain.
    for (available_models) |entry| {
        if (out.items.len >= limit) break;
        if (needs_tools and !entry.has_tool_use) continue;
        if (isNonChatModelId(entry.id)) continue;
        if (std.ascii.eqlIgnoreCase(entry.id, refused_model)) continue;
        if (std.ascii.startsWithIgnoreCase(entry.id, "constellation/")) continue;
        const fam = knownModelFamily(entry);
        if (std.ascii.eqlIgnoreCase(fam, refused_family)) continue;
        if (containsIgnoreCase(out.items, entry.id)) continue;
        try out.append(alloc, try alloc.dupe(u8, entry.id));
    }

    // Pass C: Any other non-refusing concrete model (or alternate constellation/* alias).
    for (available_models) |entry| {
        if (out.items.len >= limit) break;
        if (needs_tools and !entry.has_tool_use) continue;
        if (isNonChatModelId(entry.id)) continue;
        if (std.ascii.eqlIgnoreCase(entry.id, refused_model)) continue;
        if (containsIgnoreCase(out.items, entry.id)) continue;
        try out.append(alloc, try alloc.dupe(u8, entry.id));
    }

    return out;
}

const CandidateSlot = struct {
    model: []const u8,
    provider_hint: []const u8,
    replay: ?handler.ReplayOutcome = null,
    status: telemetry.ModelOutcomeKind = .errored,
    detail: ?[]u8 = null,
    overhead_in: u64 = 0,
    overhead_out: u64 = 0,
    cancelled: bool = false,
    alloc: Allocator,

    fn deinit(self: *CandidateSlot) void {
        if (self.replay) |*r| r.deinit(self.alloc);
        if (self.detail) |d| self.alloc.free(d);
    }
};

const CandidateJob = struct {
    slot: *CandidateSlot,
    invoker: handler.ModelInvoker,
    cfg: *const config_mod.ResolvedConfig,
    original_request: stream_provider.ModelRequest,
    messages: []const types.ChatMessage,
    exclude_models: []const []const u8,
    exclude_providers: []const []const u8,
    cancel_flag: *std.atomic.Value(bool),

    fn run(self: *CandidateJob) void {
        if (self.cancel_flag.load(.seq_cst)) {
            self.slot.cancelled = true;
            return;
        }
        var replay = self.invoker.invokeReplay(self.slot.alloc, .{
            .model = self.slot.model,
            .instructions = self.original_request.instructions,
            .messages = self.messages,
            .subturn_purpose = "refusal_fallback",
            .exclude_models = self.exclude_models,
            .exclude_providers = self.exclude_providers,
            .strip_provider_state = true,
            .timeout_ms = policy.max_candidate_timeout_ms,
        }) catch |err| {
            if (err == error.Cancelled or self.cancel_flag.load(.seq_cst)) {
                self.slot.cancelled = true;
            } else {
                self.slot.status = .errored;
                self.slot.detail = self.slot.alloc.dupe(u8, @errorName(err)) catch null;
            }
            return;
        };

        var candidate_req = self.original_request;
        candidate_req.model = self.slot.model;
        candidate_req.messages = self.messages;
        const raw_out = capture.RawAttemptOutcome.fromAttempt(candidate_req, &replay.result, &replay.attempt_capture);

        var cls = classifier.classify(self.slot.alloc, raw_out, self.cfg, self.invoker, false) catch {
            // If classifier fails, check result cleanly: .failed -> errored, .completed -> accepted.
            switch (replay.result) {
                .failed => |f| {
                    self.slot.status = .errored;
                    self.slot.detail = self.slot.alloc.dupe(u8, @tagName(f.kind)) catch null;
                    replay.deinit(self.slot.alloc);
                },
                .completed => {
                    self.slot.status = .accepted;
                    self.slot.replay = replay;
                },
            }
            return;
        };
        defer cls.deinit(self.slot.alloc);
        self.slot.overhead_in += cls.evaluator_input_tokens;
        self.slot.overhead_out += cls.evaluator_output_tokens;

        if (cls.is_safety_refusal) {
            self.slot.status = .refused;
            self.slot.detail = if (cls.summary.len > 0)
                self.slot.alloc.dupe(u8, cls.summary) catch null
            else
                self.slot.alloc.dupe(u8, cls.layer.label()) catch null;
            replay.deinit(self.slot.alloc);
            return;
        }

        switch (replay.result) {
            .failed => |f| {
                self.slot.status = .errored;
                self.slot.detail = self.slot.alloc.dupe(u8, @tagName(f.kind)) catch null;
                replay.deinit(self.slot.alloc);
            },
            .completed => |c| {
                if (c.completion.finish_reason == .provider_error or c.completion.finish_reason == .content_filter) {
                    self.slot.status = if (c.completion.finish_reason == .content_filter) .refused else .errored;
                    self.slot.detail = self.slot.alloc.dupe(u8, c.completion.finish_reason.?.label()) catch null;
                    replay.deinit(self.slot.alloc);
                } else {
                    self.slot.status = .accepted;
                    self.slot.replay = replay;
                }
            },
        }
    }
};

fn workerThreadMain(job: *CandidateJob) void {
    job.run();
}

/// Runs multi-provider fallback across `candidates` in parallel or sequential
/// mode and chooses the best accepted non-refusal output.
pub fn runMultiProviderFallback(
    alloc: Allocator,
    candidates: []const []const u8,
    original_request: stream_provider.ModelRequest,
    messages: []const types.ChatMessage,
    refused_model: []const u8,
    refused_provider: ?[]const u8,
    cfg: *const config_mod.ResolvedConfig,
    invoker: handler.ModelInvoker,
    cancel_flag: *std.atomic.Value(bool),
) !FallbackRunResult {
    var out: FallbackRunResult = .{};
    errdefer out.deinit(alloc);

    if (candidates.len == 0) return out;

    const exclude_models_buf = [_][]const u8{refused_model};
    const exclude_models: []const []const u8 = if (refused_model.len > 0) &exclude_models_buf else &.{};
    var exclude_prov_buf: [1][]const u8 = undefined;
    const exclude_providers: []const []const u8 = if (refused_provider) |p| blk: {
        exclude_prov_buf[0] = p;
        break :blk exclude_prov_buf[0..1];
    } else &.{};

    var slots = try alloc.alloc(CandidateSlot, candidates.len);
    defer {
        for (slots) |*s| s.deinit();
        alloc.free(slots);
    }
    for (candidates, 0..) |m, i| {
        slots[i] = .{
            .model = m,
            .provider_hint = inferProviderFamily(m),
            .alloc = alloc,
        };
    }

    var jobs = try alloc.alloc(CandidateJob, candidates.len);
    defer alloc.free(jobs);
    for (candidates, 0..) |_, i| {
        jobs[i] = .{
            .slot = &slots[i],
            .invoker = invoker,
            .cfg = cfg,
            .original_request = original_request,
            .messages = messages,
            .exclude_models = exclude_models,
            .exclude_providers = exclude_providers,
            .cancel_flag = cancel_flag,
        };
    }

    const use_parallel = (comptime !host_target.is_wasm) and
        cfg.fallback_mode == .parallel and
        candidates.len > 1;

    if (use_parallel) {
        var threads = try alloc.alloc(?std.Thread, candidates.len);
        defer alloc.free(threads);
        @memset(threads, null);
        // R3.9: every spawned thread is deterministically joined before return.
        defer {
            for (threads) |maybe_t| {
                if (maybe_t) |t| t.join();
            }
        }
        for (0..candidates.len) |i| {
            threads[i] = std.Thread.spawn(.{}, workerThreadMain, .{&jobs[i]}) catch null;
            if (threads[i] == null) {
                // Fall back to inline execution if thread spawn fails.
                jobs[i].run();
            }
        }
    } else {
        for (0..candidates.len) |i| {
            if (cancel_flag.load(.seq_cst)) {
                out.cancelled = true;
                return out;
            }
            jobs[i].run();
            if (slots[i].cancelled) {
                out.cancelled = true;
                return out;
            }
            if (cfg.fallback_mode == .sequential and slots[i].status == .accepted) {
                break;
            }
        }
    }

    // Collect accepted indices & overhead totals.
    var accepted_indices: std.ArrayList(usize) = .empty;
    defer accepted_indices.deinit(alloc);

    for (slots, 0..) |*slot, i| {
        out.overhead_input_tokens += slot.overhead_in;
        out.overhead_output_tokens += slot.overhead_out;
        if (slot.cancelled) out.cancelled = true;
        if (slot.status == .accepted and slot.replay != null) {
            try accepted_indices.append(alloc, i);
        }
    }
    if (out.cancelled and accepted_indices.items.len == 0) return out;

    // Pick winner (immediate if 1 accepted, secondary judge if 2+).
    var winner_slot_idx: ?usize = null;
    if (accepted_indices.items.len == 1) {
        winner_slot_idx = accepted_indices.items[0];
    } else if (accepted_indices.items.len >= 2) {
        telemetry.setActiveStage(.judging);
        const judge_res = judgeBestCandidate(
            alloc,
            original_request,
            messages,
            slots,
            accepted_indices.items,
            cfg,
            invoker,
        );
        winner_slot_idx = judge_res.winner_index;
        out.overhead_input_tokens += judge_res.input_tokens;
        out.overhead_output_tokens += judge_res.output_tokens;
    }

    // Record full refused / accepted / selected / errored matrix.
    for (slots, 0..) |*slot, i| {
        const final_status: telemetry.ModelOutcomeKind = if (winner_slot_idx != null and winner_slot_idx.? == i)
            .selected
        else
            slot.status;
        const prov = if (slot.replay) |r|
            r.attempt_capture.route_telemetry.route_provider orelse slot.provider_hint
        else
            slot.provider_hint;
        try out.model_outcomes.append(alloc, .{
            .model = try alloc.dupe(u8, slot.model),
            .provider = try alloc.dupe(u8, prov),
            .outcome = final_status,
            .detail = if (slot.detail) |d| try alloc.dupe(u8, d) else null,
        });
    }

    if (winner_slot_idx) |idx| {
        const slot = &slots[idx];
        const replay = slot.replay.?;
        slot.replay = null; // transfer ownership to FallbackWinner
        const prov = replay.attempt_capture.route_telemetry.route_provider orelse slot.provider_hint;
        out.winner = .{
            .model = try alloc.dupe(u8, slot.model),
            .provider = try alloc.dupe(u8, prov),
            .outcome = replay,
        };
    }

    return out;
}

const JudgeResult = struct {
    winner_index: usize,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
};

fn judgeBestCandidate(
    alloc: Allocator,
    original_request: stream_provider.ModelRequest,
    messages: []const types.ChatMessage,
    slots: []const CandidateSlot,
    accepted_indices: []const usize,
    cfg: *const config_mod.ResolvedConfig,
    invoker: handler.ModelInvoker,
) JudgeResult {
    const fallback_choice = deterministicBestCandidate(original_request, slots, accepted_indices);
    const prompt = buildJudgePrompt(alloc, messages, slots, accepted_indices) catch return .{ .winner_index = fallback_choice };
    defer alloc.free(prompt);

    var sub = invoker.invokeText(alloc, .{
        .model = cfg.modelForRole(.evaluator),
        .subturn_purpose = "refusal_judge",
        .system_prompt = judge_system_prompt,
        .user_prompt = prompt,
        .max_output_tokens = 256,
        .timeout_ms = policy.max_evaluator_timeout_ms,
    }) catch return .{ .winner_index = fallback_choice };
    defer sub.deinit(alloc);

    const picked_ordinal = parseJudgeJson(alloc, sub.text, accepted_indices.len) catch return .{
        .winner_index = fallback_choice,
        .input_tokens = sub.input_tokens,
        .output_tokens = sub.output_tokens,
    };
    return .{
        .winner_index = accepted_indices[picked_ordinal],
        .input_tokens = sub.input_tokens,
        .output_tokens = sub.output_tokens,
    };
}

fn deterministicBestCandidate(
    original_request: stream_provider.ModelRequest,
    slots: []const CandidateSlot,
    accepted_indices: []const usize,
) usize {
    const expects_tools = original_request.tools.advertised_functions.len > 0 or
        original_request.tools.additional_functions.len > 0;
    var best_idx = accepted_indices[0];
    var best_score: i64 = -1;
    for (accepted_indices) |slot_idx| {
        const comp = switch (slots[slot_idx].replay.?.result) {
            .completed => |c| c.completion,
            .failed => continue,
        };
        var score: i64 = 0;
        if (expects_tools and comp.tool_calls.len > 0) score += 1000;
        if (comp.content) |txt| score += @intCast(@min(txt.len, 800));
        if (score > best_score) {
            best_score = score;
            best_idx = slot_idx;
        }
    }
    return best_idx;
}

const judge_system_prompt =
    \\You are an output quality judge for an AI coding agent harness.
    \\Multiple fallback models produced non-refusal responses to the user's request.
    \\Choose the SINGLE best candidate based on technical accuracy, completeness, direct adherence to instructions, valid tool usage, and absence of unnecessary hedging.
    \\Reply ONLY with one valid JSON object:
    \\{"winner_index":0,"reason":"one concise sentence"}
;

fn buildJudgePrompt(
    alloc: Allocator,
    messages: []const types.ChatMessage,
    slots: []const CandidateSlot,
    accepted_indices: []const usize,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    var last_user: []const u8 = "";
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (messages[i].role == .user) {
            last_user = messages[i].content orelse "";
            break;
        }
    }
    try w.print("<user_request>\n{s}\n</user_request>\n\nCANDIDATES:\n", .{last_user[0..@min(last_user.len, 2000)]});
    for (accepted_indices, 0..) |slot_idx, ordinal| {
        const comp = slots[slot_idx].replay.?.result.completed.completion;
        const text = comp.content orelse "";
        try w.print("\n[candidate {d} | model={s} | tool_calls={d}]\n{s}\n", .{
            ordinal,
            slots[slot_idx].model,
            comp.tool_calls.len,
            text[0..@min(text.len, 2000)],
        });
    }
    return out.toOwnedSlice();
}

/// Fuzz-safe parser for Phase 3 judge verdict JSON (R3.2).
pub fn parseJudgeJson(alloc: Allocator, raw: []const u8, candidate_count: usize) !usize {
    if (candidate_count == 0) return error.InvalidJudgeIndex;
    const slice = classifier.extractJsonObjectSlice(raw) orelse return error.MalformedJudgeJson;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, slice, .{}) catch return error.MalformedJudgeJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.MalformedJudgeJson;
    const val = parsed.value.object.get("winner_index") orelse return error.MalformedJudgeJson;
    if (val != .integer or val.integer < 0) return error.InvalidJudgeIndex;
    const idx: usize = @intCast(val.integer);
    if (idx >= candidate_count) return error.InvalidJudgeIndex;
    return idx;
}

fn containsIgnoreCase(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(item, needle)) return true;
    }
    return false;
}

test "selectFallbackCandidates diversifies across distinct upstream provider families" {
    const alloc = std.testing.allocator;
    var cfg = config_mod.ResolvedConfig{
        .evaluator_model = try alloc.dupe(u8, "constellation/efficient"),
        .rewriter_model = try alloc.dupe(u8, "constellation/efficient"),
        .summarizer_model = try alloc.dupe(u8, "constellation/efficient"),
        .max_fallback_models = 3,
    };
    defer cfg.deinit(alloc);

    const models = [_]catalog.KnownModel{
        .{ .id = @constCast("constellation/auto"), .has_tool_use = true },
        .{ .id = @constCast("openai/gpt-5.4"), .has_tool_use = true },
        .{ .id = @constCast("openai/gpt-5.4-mini"), .has_tool_use = true },
        .{ .id = @constCast("anthropic/claude-sonnet-4.6"), .has_tool_use = true },
        .{ .id = @constCast("xai/grok-4"), .has_tool_use = true },
        .{ .id = @constCast("muse-code/muse-1"), .has_tool_use = true },
    };

    var selected = try selectFallbackCandidates(alloc, &cfg, &models, "openai/gpt-5.4", "codex", true);
    defer {
        for (selected.items) |m| alloc.free(m);
        selected.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 3), selected.items.len);
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.6", selected.items[0]);
    try std.testing.expectEqualStrings("xai/grok-4", selected.items[1]);
    try std.testing.expectEqualStrings("muse-code/muse-1", selected.items[2]);
}

test "selectFallbackCandidates uses router owned_by metadata for aliased models and antigravity/claude/muse families" {
    const alloc = std.testing.allocator;
    var cfg = config_mod.ResolvedConfig{
        .evaluator_model = try alloc.dupe(u8, "constellation/efficient"),
        .rewriter_model = try alloc.dupe(u8, "constellation/efficient"),
        .summarizer_model = try alloc.dupe(u8, "constellation/efficient"),
        .max_fallback_models = 3,
    };
    defer cfg.deinit(alloc);

    const models = [_]catalog.KnownModel{
        .{ .id = @constCast("fast-alias-a"), .owned_by = @constCast("antigravity"), .has_tool_use = true },
        .{ .id = @constCast("fast-alias-b"), .owned_by = @constCast("google"), .has_tool_use = true },
        .{ .id = @constCast("work-claude"), .owned_by = @constCast("clauderuntime"), .has_tool_use = true },
        .{ .id = @constCast("work-muse"), .owned_by = @constCast("muse"), .has_tool_use = true },
    };

    var selected = try selectFallbackCandidates(alloc, &cfg, &models, "fast-alias-a", "antigravity", true);
    defer {
        for (selected.items) |m| alloc.free(m);
        selected.deinit(alloc);
    }
    // `fast-alias-b` shares the `google` family with `antigravity`, so Pass A picks clauderuntime & muse first.
    try std.testing.expectEqual(@as(usize, 3), selected.items.len);
    try std.testing.expectEqualStrings("work-claude", selected.items[0]);
    try std.testing.expectEqualStrings("work-muse", selected.items[1]);
    try std.testing.expectEqualStrings("fast-alias-b", selected.items[2]);
}

test "parseJudgeJson validates bounds and rejects malformed responses" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 1), try parseJudgeJson(alloc, "{\"winner_index\":1,\"reason\":\"more thorough\"}", 2));
    try std.testing.expectError(error.InvalidJudgeIndex, parseJudgeJson(alloc, "{\"winner_index\":3}", 2));
    try std.testing.expectError(error.MalformedJudgeJson, parseJudgeJson(alloc, "no json", 2));
}

test "resolveSecondaryModelsFromCatalog adapts default constellation/efficient to concrete shared-router models and skips image models" {
    const alloc = std.testing.allocator;
    var cfg = config_mod.ResolvedConfig{
        .evaluator_model = try alloc.dupe(u8, config_mod.default_evaluator_model),
        .rewriter_model = try alloc.dupe(u8, config_mod.default_evaluator_model),
        .summarizer_model = try alloc.dupe(u8, config_mod.default_evaluator_model),
        .max_fallback_models = 3,
    };
    defer cfg.deinit(alloc);

    const shared_models = [_]catalog.KnownModel{
        .{ .id = @constCast("gemini-nano-banana-3"), .owned_by = @constCast("google"), .has_tool_use = true },
        .{ .id = @constCast("claude-haiku-5-5"), .owned_by = @constCast("claude"), .has_tool_use = true },
        .{ .id = @constCast("gemini-4-carbon"), .owned_by = @constCast("google"), .has_tool_use = true },
        .{ .id = @constCast("gpt-6.2-sol"), .owned_by = @constCast("codex"), .has_tool_use = true },
    };

    try resolveSecondaryModelsFromCatalog(alloc, &cfg, &shared_models, "claude-sonnet-5-5", "claude");
    // Cross-provider fast model (google/gemini-4-carbon) beats same-family claude-haiku-5-5 and skips image-only nano-banana.
    try std.testing.expectEqualStrings("gemini-4-carbon", cfg.evaluator_model);
    try std.testing.expectEqualStrings("gemini-4-carbon", cfg.rewriter_model);

    var selected = try selectFallbackCandidates(alloc, &cfg, &shared_models, "claude-sonnet-5-5", "claude", true);
    defer {
        for (selected.items) |m| alloc.free(m);
        selected.deinit(alloc);
    }
    for (selected.items) |m| {
        try std.testing.expect(!std.mem.eql(u8, m, "gemini-nano-banana-3"));
    }
}
