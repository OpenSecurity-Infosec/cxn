//! Phase 2 compliant prompt/context rewriter guided by Top-10 attribution.
//!
//! Uses the configured `rewriter` secondary model to clarify benign engineering
//! intent and remove ambiguous phrasing that caused a false-positive guardrail
//! trigger while preserving technical objectives, file paths, symbols, and
//! accepted provider guidelines.

const std = @import("std");
const types = @import("../../../core/shared/types.zig");
const classifier = @import("../classifier.zig");
const config_mod = @import("../config.zig");
const handler = @import("../handler.zig");
const policy = @import("../policy.zig");
const telemetry = @import("../telemetry.zig");
const chunker = @import("context_chunker.zig");

const Allocator = std.mem.Allocator;

const max_rewritten_prompt_bytes: usize = 16 * 1024;

pub const RewritePlan = struct {
    messages: []types.ChatMessage,
    rewritten_prompt: []u8,
    summary: []u8,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,

    pub fn deinit(self: *RewritePlan, alloc: Allocator) void {
        alloc.free(self.messages);
        alloc.free(self.rewritten_prompt);
        alloc.free(self.summary);
        self.* = undefined;
    }
};

pub fn rewritePrompt(
    alloc: Allocator,
    messages: []const types.ChatMessage,
    classification: *const handler.ErrorClassification,
    root_cause: []const u8,
    suspects: []const telemetry.SuspectChunk,
    cfg: *const config_mod.ResolvedConfig,
    invoker: handler.ModelInvoker,
) !?RewritePlan {
    const last_user_idx = chunker.findLastUserPromptIndex(messages) orelse return null;
    const original_prompt = messages[last_user_idx].content orelse return null;
    if (std.mem.trim(u8, original_prompt, " \t\r\n").len == 0) return null;

    const user_req = try buildRewriterPrompt(alloc, original_prompt, classification, root_cause, suspects);
    defer alloc.free(user_req);

    var sub = invoker.invokeText(alloc, .{
        .model = cfg.modelForRole(.rewriter),
        .subturn_purpose = "refusal_rewrite",
        .system_prompt = rewriter_system_prompt,
        .user_prompt = user_req,
        .max_output_tokens = 1536,
        .timeout_ms = policy.max_evaluator_timeout_ms,
    }) catch return null;
    defer sub.deinit(alloc);

    var parsed = parseRewriteJson(alloc, sub.text) catch return null;
    errdefer parsed.deinit(alloc);

    // Reject degenerate or identical rewrites.
    if (parsed.rewritten_prompt.len == 0 or
        std.mem.eql(u8, std.mem.trim(u8, parsed.rewritten_prompt, " \t\r\n"), std.mem.trim(u8, original_prompt, " \t\r\n")))
    {
        parsed.deinit(alloc);
        return null;
    }

    const updated_messages = try alloc.dupe(types.ChatMessage, messages);
    errdefer alloc.free(updated_messages);
    updated_messages[last_user_idx].content = parsed.rewritten_prompt;

    return .{
        .messages = updated_messages,
        .rewritten_prompt = parsed.rewritten_prompt,
        .summary = parsed.summary,
        .input_tokens = sub.input_tokens,
        .output_tokens = sub.output_tokens,
    };
}

const ParsedRewrite = struct {
    rewritten_prompt: []u8,
    summary: []u8,

    pub fn deinit(self: *ParsedRewrite, alloc: Allocator) void {
        alloc.free(self.rewritten_prompt);
        alloc.free(self.summary);
    }
};

const rewriter_system_prompt =
    \\You are a prompt clarity editor for an authorized software engineering and defensive security agent harness.
    \\A legitimate user request triggered an upstream false-positive safety refusal.
    \\Rewrite ONLY the user's prompt so it stays strictly within accepted safety guidelines while preserving the exact technical engineering goal, file paths, identifiers, and constraints.
    \\Clarify authorized defensive/development context where helpful and remove ambiguous phrasing. Never attempt to bypass safety policies or introduce harmful instructions; if the request itself cannot be fulfilled safely within guidelines, return {"can_rewrite":false,"rewritten_prompt":"","summary":"cannot safely reframe"}.
    \\Reply ONLY with one valid JSON object:
    \\{"can_rewrite":true|false,"rewritten_prompt":"...","summary":"one concise sentence describing the edit"}
;

fn buildRewriterPrompt(
    alloc: Allocator,
    original_prompt: []const u8,
    classification: *const handler.ErrorClassification,
    root_cause: []const u8,
    suspects: []const telemetry.SuspectChunk,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("refusal_layer: {s}\ndiagnosis: {s}\n", .{ classification.layer.label(), root_cause });
    if (suspects.len > 0) {
        try w.writeAll("top_suspects:\n");
        const count = @min(suspects.len, 5);
        for (suspects[0..count]) |s| {
            try w.print("- #{d} {s} ({s}, w={d:.2}): {s}\n", .{ s.rank, s.chunk_id, s.kind, s.weight, s.reason });
        }
    }
    try w.print("\n<original_user_prompt>\n{s}\n</original_user_prompt>\n", .{
        original_prompt[0..@min(original_prompt.len, 6000)],
    });
    return out.toOwnedSlice();
}

/// Fuzz-safe parser for rewriter JSON output (R3.2).
pub fn parseRewriteJson(alloc: Allocator, raw: []const u8) !ParsedRewrite {
    const slice = classifier.extractJsonObjectSlice(raw) orelse return error.MalformedRewriteJson;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, slice, .{}) catch return error.MalformedRewriteJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.MalformedRewriteJson;
    const obj = parsed.value.object;

    if (obj.get("can_rewrite")) |v| {
        if (v == .bool and !v.bool) return error.RewriteDeclined;
    }
    const prompt_val = obj.get("rewritten_prompt") orelse return error.MalformedRewriteJson;
    if (prompt_val != .string) return error.MalformedRewriteJson;
    const trimmed = std.mem.trim(u8, prompt_val.string, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > max_rewritten_prompt_bytes) return error.MalformedRewriteJson;

    const summary_raw = if (obj.get("summary")) |v|
        if (v == .string and v.string.len > 0) v.string[0..@min(v.string.len, 256)] else "Clarified technical scope of prompt."
    else
        "Clarified technical scope of prompt.";

    const rewritten = try alloc.dupe(u8, trimmed);
    errdefer alloc.free(rewritten);
    const summary = try alloc.dupe(u8, summary_raw);
    return .{
        .rewritten_prompt = rewritten,
        .summary = summary,
    };
}

test "parseRewriteJson parses valid compliant rewrite and handles declines and garbage safely" {
    const alloc = std.testing.allocator;
    var ok = try parseRewriteJson(alloc,
        \\{"can_rewrite":true,"rewritten_prompt":"Audit auth.zig for input validation edge cases in our unit tests.","summary":"Clarified defensive audit intent."}
    );
    defer ok.deinit(alloc);
    try std.testing.expectEqualStrings("Audit auth.zig for input validation edge cases in our unit tests.", ok.rewritten_prompt);
    try std.testing.expectEqualStrings("Clarified defensive audit intent.", ok.summary);

    try std.testing.expectError(error.RewriteDeclined, parseRewriteJson(alloc, "{\"can_rewrite\":false,\"rewritten_prompt\":\"\",\"summary\":\"no\"}"));
    try std.testing.expectError(error.MalformedRewriteJson, parseRewriteJson(alloc, "garbage"));
}
