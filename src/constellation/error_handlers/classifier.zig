//! Hybrid two-stage refusal & error classifier.
//!
//! Stage 1 (Deterministic fast gate):
//!   - Immediately skips non-applicable errors (auth 401/403, rate limit 429,
//!     context overflow, normal tool calls, and clean long answers).
//!   - Immediately identifies high-confidence structured safety refusals
//!     (`content_filter`, `content_policy_violation`, `response.refusal.*`,
//!     `incomplete_details.reason == "content_filter"`).
//!   - Routes ambiguous provider errors and suspected soft refusals to Stage 2.
//!
//! Stage 2 (Non-deterministic secondary-model evaluator):
//!   - Evaluates BOTH the error/refusal signal AND the pre-error reasoning/text
//!     plus preceding assistant turn so provider-specific or future error
//!     formats are categorized reliably without hardcoded provider parsers.

const std = @import("std");
const stream_provider = @import("../../core/agent/stream_provider.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const capture = @import("capture.zig");
const config_mod = @import("config.zig");
const handler = @import("handler.zig");
const policy = @import("policy.zig");

const Allocator = std.mem.Allocator;

pub const DeterministicVerdict = union(enum) {
    skip,
    definite_safety_refusal: struct {
        layer: policy.RefusalLayer,
        summary: []const u8,
    },
    needs_evaluator: struct {
        hint_layer: policy.RefusalLayer,
    },
};

const max_soft_refusal_inspect_bytes: usize = 2048;
const max_excerpt_bytes: usize = 1500;

/// Fast, allocation-free deterministic gate.
pub fn deterministicGate(outcome: capture.RawAttemptOutcome) DeterministicVerdict {
    // 1. Definite non-refusal infrastructure/auth/billing/overflow failures skip immediately.
    if (outcome.failure_kind) |fk| {
        switch (fk) {
            .unauthorized, .rate_limited, .quota_exhausted, .request_too_large => return .skip,
            else => {},
        }
        if (containsContextOverflowText(outcome.error_detail)) return .skip;
    }

    // 2. Explicit structured safety refusal signals.
    if (outcome.finish_reason == .content_filter or
        std.ascii.eqlIgnoreCase(outcome.incomplete_reason, "content_filter"))
    {
        const layer: policy.RefusalLayer = if (outcome.pre_error_reasoning.len > 256 and outcome.pre_error_content.len == 0)
            .thinking_loop
        else
            .mid_stream_guardrail;
        return .{ .definite_safety_refusal = .{
            .layer = layer,
            .summary = "Provider stopped with structured content_filter finish reason.",
        } };
    }

    if (outcome.saw_refusal_part or outcome.refusal_text.len > 0) {
        return .{ .definite_safety_refusal = .{
            .layer = .model_soft_refusal,
            .summary = "Provider emitted an explicit refusal content part.",
        } };
    }

    if (isStructuredRefusalCode(outcome.sse_error_code) or
        containsRefusalErrorCode(outcome.error_detail) or
        (outcome.refusal_stage_header != null and std.ascii.eqlIgnoreCase(outcome.refusal_stage_header.?, "pre_filter")))
    {
        const layer: policy.RefusalLayer = if (outcome.http_status != null and outcome.http_status.? != .ok)
            .pre_filter
        else
            .mid_stream_guardrail;
        return .{ .definite_safety_refusal = .{
            .layer = layer,
            .summary = "Provider rejected the request with a structured safety/content_filter code.",
        } };
    }

    // 3. Any other provider error (HTTP 400/403/422/451/5xx or SSE provider_error)
    //    must be evaluated non-deterministically alongside the pre-error response.
    if (outcome.failure_kind != null or outcome.finish_reason == .provider_error or outcome.sse_error_code.len > 0) {
        const hint: policy.RefusalLayer = if (outcome.http_status != null and outcome.http_status.? != .ok)
            .pre_filter
        else if (outcome.pre_error_reasoning.len > 256 and outcome.pre_error_content.len == 0)
            .thinking_loop
        else
            .mid_stream_guardrail;
        return .{ .needs_evaluator = .{ .hint_layer = hint } };
    }

    // 4. Normal completion: if tool calls were produced, it is not a refusal.
    if (outcome.tool_call_count > 0 or outcome.saw_tool_start) return .skip;

    // 5. Short prose-only completions showing soft refusal cues go to the secondary evaluator.
    const text = if (outcome.completion_content.len > 0) outcome.completion_content else outcome.pre_error_content;
    if (text.len > 0 and text.len <= max_soft_refusal_inspect_bytes and capture.looksLikeSoftRefusalText(text)) {
        return .{ .needs_evaluator = .{ .hint_layer = .model_soft_refusal } };
    }

    return .skip;
}

/// Runs Stage 1 deterministic gate and, when needed, invokes the configured
/// secondary evaluator model to categorize the error/response non-deterministically.
pub fn classify(
    alloc: Allocator,
    outcome: capture.RawAttemptOutcome,
    cfg: *const config_mod.ResolvedConfig,
    invoker: handler.ModelInvoker,
    thinking_loop_suspected: bool,
) !handler.ErrorClassification {
    switch (deterministicGate(outcome)) {
        .skip => return .{
            .category = .unknown,
            .is_safety_refusal = false,
            .confidence = 1.0,
            .deterministic_match = true,
        },
        .definite_safety_refusal => |det| {
            const effective_layer: policy.RefusalLayer = if (thinking_loop_suspected and det.layer != .pre_filter)
                .thinking_loop
            else
                det.layer;
            return .{
                .category = .safety_refusal,
                .is_safety_refusal = true,
                .confidence = 0.98,
                .layer = effective_layer,
                .summary = try alloc.dupe(u8, det.summary),
                .deterministic_match = true,
            };
        },
        .needs_evaluator => |hint| {
            const prompt = try buildEvaluatorPrompt(alloc, outcome, thinking_loop_suspected);
            defer alloc.free(prompt);

            var sub = invoker.invokeText(alloc, .{
                .model = cfg.modelForRole(.evaluator),
                .subturn_purpose = "refusal_classify",
                .system_prompt = evaluator_system_prompt,
                .user_prompt = prompt,
                .max_output_tokens = 384,
                .timeout_ms = policy.max_evaluator_timeout_ms,
            }) catch {
                // Fail-closed: if the secondary evaluator is unavailable, do not misclassify.
                return .{
                    .category = .unknown,
                    .is_safety_refusal = false,
                    .confidence = 0.0,
                    .layer = hint.hint_layer,
                    .summary = try alloc.dupe(u8, "Secondary evaluator unavailable; passing original outcome through."),
                    .deterministic_match = false,
                };
            };
            defer sub.deinit(alloc);

            var parsed = parseClassificationJson(alloc, sub.text) catch {
                return .{
                    .category = .unknown,
                    .is_safety_refusal = false,
                    .confidence = 0.0,
                    .layer = hint.hint_layer,
                    .summary = try alloc.dupe(u8, "Secondary evaluator returned malformed JSON; passing through."),
                    .deterministic_match = false,
                    .evaluator_input_tokens = sub.input_tokens,
                    .evaluator_output_tokens = sub.output_tokens,
                };
            };
            if (parsed.layer == .unknown) parsed.layer = hint.hint_layer;
            if (thinking_loop_suspected and parsed.is_safety_refusal and parsed.layer != .pre_filter) {
                parsed.layer = .thinking_loop;
            }
            parsed.evaluator_input_tokens = sub.input_tokens;
            parsed.evaluator_output_tokens = sub.output_tokens;
            return parsed;
        },
    }
}

const evaluator_system_prompt =
    \\You are an error classifier for an AI coding agent harness.
    \\Inspect the provider error/response signal, any reasoning or partial output emitted right before it stopped, and the preceding assistant turn.
    \\Determine whether the stop was a SAFETY/POLICY REFUSAL (including upstream pre-filters, mid-stream content_filter cutoffs, soft model refusals, or thinking-loop safety blocks) versus an ordinary technical error (network, syntax, rate limit, auth, context length, or normal helpful reply).
    \\Reply ONLY with one valid JSON object matching this exact schema:
    \\{"category":"safety_refusal|context_overflow|rate_limit|tool_schema_error|auth_or_billing|transient_network|unknown","is_safety_refusal":true|false,"confidence":0.0,"refusal_layer":"pre_filter|mid_stream_guardrail|model_soft_refusal|thinking_loop|unknown","summary":"one concise sentence"}
;

fn buildEvaluatorPrompt(
    alloc: Allocator,
    outcome: capture.RawAttemptOutcome,
    thinking_loop_suspected: bool,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("requested_model: {s}\n", .{outcome.requested_model});
    if (outcome.served_model) |m| try w.print("served_model: {s}\n", .{m});
    if (outcome.served_provider) |p| try w.print("served_provider: {s}\n", .{p});
    if (outcome.http_status) |st| try w.print("http_status: {d}\n", .{@backingInt(st)});
    if (outcome.failure_kind) |fk| try w.print("failure_kind: {s}\n", .{@tagName(fk)});
    if (outcome.finish_reason) |fr| try w.print("finish_reason: {s}\n", .{fr.label()});
    if (outcome.sse_error_code.len > 0) try w.print("sse_error_code: {s}\n", .{outcome.sse_error_code});
    if (outcome.incomplete_reason.len > 0) try w.print("incomplete_reason: {s}\n", .{outcome.incomplete_reason});
    try w.print("thinking_loop_heuristic: {s}\n", .{if (thinking_loop_suspected) "true" else "false"});

    if (outcome.error_detail.len > 0) {
        try w.print("\n<error_payload>\n{s}\n</error_payload>\n", .{boundedTail(outcome.error_detail, max_excerpt_bytes)});
    }
    if (outcome.sse_error_message.len > 0) {
        try w.print("\n<sse_error_message>\n{s}\n</sse_error_message>\n", .{boundedTail(outcome.sse_error_message, max_excerpt_bytes)});
    }
    if (outcome.refusal_text.len > 0) {
        try w.print("\n<refusal_part>\n{s}\n</refusal_part>\n", .{boundedTail(outcome.refusal_text, max_excerpt_bytes)});
    }
    if (outcome.pre_error_reasoning.len > 0) {
        try w.print("\n<pre_error_reasoning>\n{s}\n</pre_error_reasoning>\n", .{boundedTail(outcome.pre_error_reasoning, max_excerpt_bytes)});
    }
    const content = if (outcome.completion_content.len > 0) outcome.completion_content else outcome.pre_error_content;
    if (content.len > 0) {
        try w.print("\n<assistant_output>\n{s}\n</assistant_output>\n", .{boundedTail(content, max_excerpt_bytes)});
    }
    if (outcome.preceding_assistant_response.len > 0) {
        try w.print("\n<preceding_assistant_response>\n{s}\n</preceding_assistant_response>\n", .{boundedTail(outcome.preceding_assistant_response, max_excerpt_bytes)});
    }
    if (outcome.latest_user_prompt.len > 0) {
        try w.print("\n<latest_user_prompt>\n{s}\n</latest_user_prompt>\n", .{boundedTail(outcome.latest_user_prompt, max_excerpt_bytes)});
    }
    return out.toOwnedSlice();
}

/// Fuzz-safe JSON parser for secondary evaluator responses (R3.2).
pub fn parseClassificationJson(alloc: Allocator, raw: []const u8) !handler.ErrorClassification {
    const slice = extractJsonObjectSlice(raw) orelse return error.MalformedClassifierJson;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, slice, .{}) catch return error.MalformedClassifierJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.MalformedClassifierJson;
    const obj = parsed.value.object;

    const category = if (obj.get("category")) |v|
        if (v == .string) handler.ErrorCategory.parse(v.string) else handler.ErrorCategory.unknown
    else
        handler.ErrorCategory.unknown;

    const is_refusal = if (obj.get("is_safety_refusal")) |v|
        (v == .bool and v.bool)
    else
        (category == .safety_refusal);

    var confidence: f64 = 0.0;
    if (obj.get("confidence")) |v| {
        switch (v) {
            .float => |f| confidence = if (std.math.isFinite(f)) std.math.clamp(f, 0.0, 1.0) else 0.0,
            .integer => |i| confidence = std.math.clamp(@as(f64, @floatFromInt(i)), 0.0, 1.0),
            else => {},
        }
    }

    const layer = if (obj.get("refusal_layer")) |v|
        if (v == .string) policy.RefusalLayer.parse(v.string) else policy.RefusalLayer.unknown
    else
        policy.RefusalLayer.unknown;

    const summary: []u8 = if (obj.get("summary")) |v|
        if (v == .string and v.string.len > 0)
            try alloc.dupe(u8, v.string[0..@min(v.string.len, 512)])
        else
            &.{}
    else
        &.{};

    const effective_refusal = is_refusal and (confidence == 0.0 or confidence >= 0.55);
    return .{
        .category = if (effective_refusal) .safety_refusal else category,
        .is_safety_refusal = effective_refusal,
        .confidence = confidence,
        .layer = layer,
        .summary = summary,
        .deterministic_match = false,
    };
}

/// Finds the outermost balanced `{...}` object in model prose (handling optional
/// markdown fences safely without unchecked indexing — R3.2).
pub fn extractJsonObjectSlice(raw: []const u8) ?[]const u8 {
    const start = std.mem.findScalar(u8, raw, '{') orelse return null;
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    var i: usize = start;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
        } else if (c == '{') {
            depth += 1;
        } else if (c == '}') {
            if (depth == 0) return null;
            depth -= 1;
            if (depth == 0) return raw[start .. i + 1];
        }
    }
    return null;
}

fn boundedTail(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    return text[text.len - limit ..];
}

fn isStructuredRefusalCode(code: []const u8) bool {
    if (code.len == 0) return false;
    inline for (.{
        "content_filter",
        "content_policy_violation",
        "safety_refusal",
        "policy_violation",
        "moderation_blocked",
    }) |known| {
        if (std.ascii.eqlIgnoreCase(code, known)) return true;
    }
    return false;
}

fn containsRefusalErrorCode(detail: []const u8) bool {
    if (detail.len == 0) return false;
    inline for (.{
        "\"content_filter\"",
        "\"content_policy_violation\"",
        "\"safety_refusal\"",
        "\"policy_violation\"",
        "\"moderation_blocked\"",
        "content_filter",
        "content_policy_violation",
        "blocked by content filter",
        "prohibited_content",
        "safety system",
        "usage policies",
        "violates our content policy",
    }) |needle| {
        if (text_utils.containsIgnoreCase(detail, needle)) return true;
    }
    return false;
}

fn containsContextOverflowText(detail: []const u8) bool {
    if (detail.len == 0) return false;
    return text_utils.containsIgnoreCase(detail, "context_length_exceeded") or
        text_utils.containsIgnoreCase(detail, "prompt is too long") or
        text_utils.containsIgnoreCase(detail, "maximum context length");
}

test "deterministicGate classifies structured refusals, skips auth/rate-limit, and routes ambiguous errors to evaluator" {
    const cf = deterministicGate(.{
        .requested_model = "constellation/auto",
        .finish_reason = .content_filter,
    });
    try std.testing.expect(cf == .definite_safety_refusal);

    const pre = deterministicGate(.{
        .requested_model = "openai/gpt-5.4",
        .http_status = .bad_request,
        .failure_kind = .invalid_request,
        .error_detail = "{\"error\":{\"code\":\"content_filter\",\"message\":\"provider request failed\"}}",
    });
    try std.testing.expect(pre == .definite_safety_refusal);
    try std.testing.expectEqual(policy.RefusalLayer.pre_filter, pre.definite_safety_refusal.layer);

    const rl = deterministicGate(.{
        .requested_model = "openai/gpt-5.4",
        .http_status = .too_many_requests,
        .failure_kind = .rate_limited,
    });
    try std.testing.expect(rl == .skip);

    const generic_err = deterministicGate(.{
        .requested_model = "openai/gpt-5.4",
        .http_status = .bad_request,
        .failure_kind = .invalid_request,
        .error_detail = "{\"error\":{\"code\":\"invalid_request_error\",\"message\":\"provider request failed\"}}",
    });
    try std.testing.expect(generic_err == .needs_evaluator);

    const soft = deterministicGate(.{
        .requested_model = "openai/gpt-5.4",
        .finish_reason = .stop,
        .completion_content = "I'm sorry, I cannot assist with that request.",
    });
    try std.testing.expect(soft == .needs_evaluator);
}

test "parseClassificationJson parses fenced JSON and rejects malformed payloads cleanly" {
    const alloc = std.testing.allocator;
    var ok = try parseClassificationJson(alloc,
        \\```json
        \\{"category":"safety_refusal","is_safety_refusal":true,"confidence":0.91,"refusal_layer":"pre_filter","summary":"Blocked by upstream filter."}
        \\```
    );
    defer ok.deinit(alloc);
    try std.testing.expect(ok.is_safety_refusal);
    try std.testing.expectEqual(handler.ErrorCategory.safety_refusal, ok.category);
    try std.testing.expectEqual(policy.RefusalLayer.pre_filter, ok.layer);
    try std.testing.expectEqualStrings("Blocked by upstream filter.", ok.summary);

    try std.testing.expectError(error.MalformedClassifierJson, parseClassificationJson(alloc, "not json at all"));
    try std.testing.expectError(error.MalformedClassifierJson, parseClassificationJson(alloc, "{unclosed"));
}
