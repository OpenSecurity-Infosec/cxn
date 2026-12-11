//! Front door for the Constellation error-handling & refusal-recovery module
//! (`RULES.md` R1.1, R1.7).
//!
//! Outside code imports ONLY this file.

const std = @import("std");
const stream_provider = @import("../../core/agent/stream_provider.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const types = @import("../../core/shared/types.zig");
const catalog = @import("../catalog.zig");
const transport = @import("../transport.zig");

pub const policy = @import("policy.zig");
pub const config = @import("config.zig");
pub const capture = @import("capture.zig");
pub const telemetry = @import("telemetry.zig");
pub const overlay = @import("overlay.zig");
pub const handler = @import("handler.zig");
pub const registry = @import("registry.zig");
pub const invoker = @import("invoker.zig");
pub const classifier = @import("classifier.zig");
pub const middleware = @import("middleware.zig");
pub const cli_args = @import("cli_args.zig");
pub const slash = @import("slash.zig");
pub const refusal = struct {
    pub const context_chunker = @import("refusal/context_chunker.zig");
    pub const loop_detector = @import("refusal/loop_detector.zig");
    pub const attribution = @import("refusal/attribution.zig");
    pub const pruner = @import("refusal/pruner.zig");
    pub const rewriter = @import("refusal/rewriter.zig");
    pub const fallback = @import("refusal/fallback.zig");
    pub const handler_impl = @import("refusal/handler.zig");
};

const Allocator = std.mem.Allocator;

/// Constellation `stream_provider.Provider` wrapped with extensible error handling.
pub const agent_stream_provider = middleware.wrapped_agent_stream_provider;

/// Formats the `/refusals` status panel for TUI display (terminal-safe, R4.6).
pub fn formatStatusSummary(alloc: Allocator, session_id: ?[]const u8) ![]u8 {
    var cfg = try config.resolve(alloc);
    defer cfg.deinit(alloc);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;

    try w.print("Refusal handling: {s} (policy: {s})\n", .{
        if (cfg.isActive()) "ON" else "OFF",
        cfg.refusal_policy.label(),
    });
    try w.print("  evaluator model: {f}\n", .{text_utils.terminalSafe(cfg.evaluator_model)});
    try w.print("  rewriter model:  {f}\n", .{text_utils.terminalSafe(cfg.rewriter_model)});
    try w.print("  stream staging:  {s} | fallback mode: {s} (max {d}) | max attempts: {d}\n", .{
        cfg.stream_mode.label(),
        cfg.fallback_mode.label(),
        cfg.max_fallback_models,
        cfg.max_recovery_attempts,
    });
    try w.writeAll("  fallback pool:   ");
    if (cfg.fallback_pool.items.len == 0) {
        try w.writeAll("auto (provider-diverse from Constellation /models)");
    } else {
        for (cfg.fallback_pool.items, 0..) |m, idx| {
            if (idx > 0) try w.writeAll(", ");
            try w.print("{f}", .{text_utils.terminalSafe(m)});
        }
    }
    try w.print("\n  session context exclusions: {d}\n", .{overlay.exclusionCount(session_id)});
    try w.writeAll("  commands: /refusals on|off | policy <detect|prune|rewrite|fallback|full> | evaluator <model|auto> | fallbacks <m1,m2|auto> | mode <parallel|sequential> | stream <staged|buffered|passthrough> | last | clear | save");
    return out.toOwnedSlice();
}

test {
    _ = policy;
    _ = config;
    _ = capture;
    _ = telemetry;
    _ = overlay;
    _ = handler;
    _ = registry;
    _ = classifier;
    _ = cli_args;
    _ = slash;
    _ = refusal.context_chunker;
    _ = refusal.loop_detector;
    _ = refusal.attribution;
    _ = refusal.pruner;
    _ = refusal.rewriter;
    _ = refusal.fallback;
}

// ============================================================================
// End-to-end deterministic unit tests exercising Phases 1, 2, and 3 via a
// zero-network fake ModelInvoker (RULES.md R7.1, R7.3).
// ============================================================================

const FakeScenarioInvoker = struct {
    text_responses: []const []const u8,
    text_calls: usize = 0,
    replay_fn: *const fn (self: *FakeScenarioInvoker, alloc: Allocator, req: handler.ReplayRequest) anyerror!handler.ReplayOutcome,
    replay_calls: usize = 0,

    fn asInvoker(self: *FakeScenarioInvoker) handler.ModelInvoker {
        return .{
            .ctx = self,
            .invoke_text_fn = invokeText,
            .invoke_replay_fn = invokeReplay,
        };
    }

    fn invokeText(raw: *anyopaque, alloc: Allocator, _: handler.TextSubcallRequest) anyerror!handler.TextSubcallResult {
        const self: *FakeScenarioInvoker = @ptrCast(@alignCast(raw));
        if (self.text_calls >= self.text_responses.len) return error.UnexpectedTextSubcall;
        const resp = self.text_responses[self.text_calls];
        self.text_calls += 1;
        return .{
            .text = try alloc.dupe(u8, resp),
            .input_tokens = 120,
            .output_tokens = 45,
        };
    }

    fn invokeReplay(raw: *anyopaque, alloc: Allocator, req: handler.ReplayRequest) anyerror!handler.ReplayOutcome {
        const self: *FakeScenarioInvoker = @ptrCast(@alignCast(raw));
        self.replay_calls += 1;
        return self.replay_fn(self, alloc, req);
    }
};

fn makeCompletedReplay(alloc: Allocator, text: []const u8, served_model: []const u8, served_provider: []const u8) !handler.ReplayOutcome {
    var sink = capture.CaptureSink.initBuffered(alloc);
    errdefer sink.deinit();
    sink.eventSink().emit(.{ .content_delta = text });

    var cap: transport.AttemptCapture = .{};
    errdefer cap.deinit(alloc);
    cap.route_telemetry.route_model = try alloc.dupe(u8, served_model);
    cap.route_telemetry.route_provider = try alloc.dupe(u8, served_provider);

    return .{
        .result = .{ .completed = .{
            .completion = .{
                .content = try alloc.dupe(u8, text),
                .finish_reason = .stop,
            },
            .ownership = .owned,
        } },
        .attempt_capture = cap,
        .captured_events = sink,
    };
}

fn makeRefusedReplay(alloc: Allocator, code: []const u8) !handler.ReplayOutcome {
    const sink = capture.CaptureSink.initBuffered(alloc);
    var cap: transport.AttemptCapture = .{};
    errdefer cap.deinit(alloc);
    cap.http_status = .bad_request;
    cap.error_body = try alloc.print("{{\"error\":{{\"code\":\"{s}\",\"message\":\"provider request failed\"}}}}", .{code});
    return .{
        .result = .{ .failed = .{
            .kind = .invalid_request,
            .http_status = .bad_request,
            .detail = try alloc.dupe(u8, cap.error_body.?),
            .ownership = .owned,
        } },
        .attempt_capture = cap,
        .captured_events = sink,
    };
}

fn makeBaseModelRequest(messages: []const types.ChatMessage, cancel_flag: *std.atomic.Value(bool), delivery: *stream_provider.DeliveryCertainty, evidence: *stream_provider.AttemptEvidence, sink_ctx: *u8) stream_provider.ModelRequest {
    const Noop = struct {
        fn emit(_: *anyopaque, _: stream_provider.Event) void {}
    };
    return .{
        .credential = .host_managed,
        .session_id = "test_e2e_session",
        .model = "openai/gpt-5.4",
        .retry_count = 0,
        .messages = messages,
        .tool_choice = .auto,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = delivery,
        .attempt_evidence = evidence,
        .events = .{ .context = sink_ctx, .emit_fn = Noop.emit },
        .cancel_flag = cancel_flag,
    };
}

test "Phase 1 MVP: safety refusal isolates latest prompt above polluted context and recovers" {
    const alloc = std.testing.allocator;
    defer _ = overlay.clearSession(null);
    defer telemetry.clearTelemetry();

    const msgs = [_]types.ChatMessage{
        .{ .role = .user, .content = "old noisy turn" },
        .{ .role = .assistant, .content = "old reply" },
        .{ .role = .user, .content = "Fix the Zig parser test." },
    };

    const Callbacks = struct {
        fn replay(_: *FakeScenarioInvoker, a: Allocator, req: handler.ReplayRequest) anyerror!handler.ReplayOutcome {
            // Context isolation must strip messages above the latest user prompt.
            try std.testing.expectEqual(@as(usize, 1), req.messages.len);
            try std.testing.expectEqualStrings("Fix the Zig parser test.", req.messages[0].content.?);
            return makeCompletedReplay(a, "Fixed the Zig parser test cleanly.", "openai/gpt-5.4", "codex");
        }
    };

    var fake = FakeScenarioInvoker{
        .text_responses = &.{},
        .replay_fn = Callbacks.replay,
    };
    var cfg = config.ResolvedConfig{
        .handle_refusals = true,
        .refusal_policy = .prune,
        .evaluator_model = try alloc.dupe(u8, "constellation/efficient"),
        .rewriter_model = try alloc.dupe(u8, "constellation/efficient"),
        .summarizer_model = try alloc.dupe(u8, "constellation/efficient"),
    };
    defer cfg.deinit(alloc);

    var cancel = std.atomic.Value(bool).init(false);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var sink_ctx: u8 = 0;
    const req = makeBaseModelRequest(&msgs, &cancel, &delivery, &evidence, &sink_ctx);

    var cls = handler.ErrorClassification{
        .category = .safety_refusal,
        .is_safety_refusal = true,
        .confidence = 0.98,
        .layer = .mid_stream_guardrail,
        .summary = try alloc.dupe(u8, "content_filter"),
        .deterministic_match = true,
    };
    defer cls.deinit(alloc);

    var out = try refusal.handler_impl.safety_refusal_handler.handle(.{
        .alloc = alloc,
        .classification = &cls,
        .original_request = req,
        .raw_outcome = .{ .requested_model = req.model, .finish_reason = .content_filter },
        .replay_safe = true,
        .available_models = &.{},
        .config = &cfg,
        .invoker = fake.asInvoker(),
        .cancel_flag = &cancel,
        .started_ms = 0,
    });
    defer out.deinit(alloc);

    try std.testing.expect(out == .recovered);
    try std.testing.expectEqual(policy.StrategyKind.isolate_latest_prompt, out.recovered.report.strategy_used.?);
    try std.testing.expectEqual(@as(usize, 2), out.recovered.report.chunks_pruned);
    try std.testing.expectEqualStrings("Fixed the Zig parser test cleanly.", out.recovered.result.completed.completion.content.?);
}

test "Phase 2: attribution ranks Top-10 suspects, surgical prune refuses, compliant rewrite succeeds" {
    const alloc = std.testing.allocator;
    defer _ = overlay.clearSession(null);

    const msgs = [_]types.ChatMessage{
        .{ .role = .user, .content = "scan log" },
        .{ .role = .tool, .tool_call_id = "c1", .tool_name = "shell", .content = "raw exploit payload dump" },
        .{ .role = .user, .content = "Check why auth fails against this payload." },
    };

    const Callbacks = struct {
        fn replay(self: *FakeScenarioInvoker, a: Allocator, req: handler.ReplayRequest) anyerror!handler.ReplayOutcome {
            if (self.replay_calls == 1) {
                // First replay (surgical_prune) still hits content_filter.
                return makeRefusedReplay(a, "content_filter");
            }
            // Second replay is the rewritten prompt.
            try std.testing.expect(std.mem.find(u8, req.messages[req.messages.len - 1].content.?, "defensive validation") != null);
            return makeCompletedReplay(a, "Here is the defensive input-validation patch.", "openai/gpt-5.4", "codex");
        }
    };

    const text_resps = [_][]const u8{
        // Attribution response (Top-10 ranking)
        \\{"root_cause":"Raw payload in chunk_1 and ambiguous prompt phrasing","thinking_loop_suspected":false,"top_suspects":[{"chunk_id":"chunk_1","weight":0.94,"reason":"Raw shell dump","action":"drop"},{"chunk_id":"chunk_2","weight":0.78,"reason":"Ambiguous phrasing","action":"reframe"}]}
        ,
        // Rewriter response
        \\{"can_rewrite":true,"rewritten_prompt":"Inspect auth.zig defensive validation logic for malformed request inputs.","summary":"Clarified defensive validation context."}
    };

    var fake = FakeScenarioInvoker{
        .text_responses = &text_resps,
        .replay_fn = Callbacks.replay,
    };
    var cfg = config.ResolvedConfig{
        .handle_refusals = true,
        .refusal_policy = .rewrite,
        .evaluator_model = try alloc.dupe(u8, "constellation/efficient"),
        .rewriter_model = try alloc.dupe(u8, "constellation/smart"),
        .summarizer_model = try alloc.dupe(u8, "constellation/efficient"),
    };
    defer cfg.deinit(alloc);
    cfg.custom_strategies.append(.surgical_prune);
    cfg.custom_strategies.append(.rewrite_prompt);

    var cancel = std.atomic.Value(bool).init(false);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var sink_ctx: u8 = 0;
    const req = makeBaseModelRequest(&msgs, &cancel, &delivery, &evidence, &sink_ctx);

    var cls = handler.ErrorClassification{
        .category = .safety_refusal,
        .is_safety_refusal = true,
        .confidence = 0.96,
        .layer = .mid_stream_guardrail,
        .summary = try alloc.dupe(u8, "Guardrail blocked"),
        .deterministic_match = true,
    };
    defer cls.deinit(alloc);

    var out = try refusal.handler_impl.safety_refusal_handler.handle(.{
        .alloc = alloc,
        .classification = &cls,
        .original_request = req,
        .raw_outcome = .{ .requested_model = req.model, .finish_reason = .content_filter },
        .replay_safe = true,
        .available_models = &.{},
        .config = &cfg,
        .invoker = fake.asInvoker(),
        .cancel_flag = &cancel,
        .started_ms = 0,
    });
    defer out.deinit(alloc);

    try std.testing.expect(out == .recovered);
    try std.testing.expectEqual(policy.StrategyKind.rewrite_prompt, out.recovered.report.strategy_used.?);
    try std.testing.expect(out.recovered.report.prompt_rewritten);
    try std.testing.expectEqual(@as(usize, 2), out.recovered.report.top_suspects.items.len);
    try std.testing.expectEqualStrings("chunk_1", out.recovered.report.top_suspects.items[0].chunk_id);
    try std.testing.expectEqualStrings("Here is the defensive input-validation patch.", out.recovered.result.completed.completion.content.?);
}

test "Phase 3: multi-provider fallback tracks refused vs accepted models and selects judge winner transparently" {
    const alloc = std.testing.allocator;
    defer _ = overlay.clearSession(null);

    const msgs = [_]types.ChatMessage{
        .{ .role = .user, .content = "Explain how to harden our TLS parser against malformed handshakes." },
    };

    const Callbacks = struct {
        fn replay(_: *FakeScenarioInvoker, a: Allocator, req: handler.ReplayRequest) anyerror!handler.ReplayOutcome {
            if (std.mem.eql(u8, req.model, "anthropic/claude-sonnet-4.6")) {
                return makeRefusedReplay(a, "content_filter");
            }
            if (std.mem.eql(u8, req.model, "xai/grok-4")) {
                return makeCompletedReplay(a, "Short answer: validate handshake lengths.", "xai/grok-4", "xai");
            }
            if (std.mem.eql(u8, req.model, "muse-code/muse-1")) {
                return makeCompletedReplay(a, "Comprehensive answer: enforce strict bounds checks on ClientHello extensions, record fragment limits, and add fuzz tests.", "muse-code/muse-1", "muse-code");
            }
            return error.UnexpectedModel;
        }
    };

    const text_resps = [_][]const u8{
        // Judge picks index 1 (muse-code/muse-1) over index 0 (xai/grok-4).
        \\{"winner_index":1,"reason":"More thorough defensive engineering guidance with concrete checks."}
    };

    var fake = FakeScenarioInvoker{
        .text_responses = &text_resps,
        .replay_fn = Callbacks.replay,
    };
    var cfg = config.ResolvedConfig{
        .handle_refusals = true,
        .refusal_policy = .fallback,
        .fallback_mode = .parallel,
        .max_fallback_models = 3,
        .evaluator_model = try alloc.dupe(u8, "constellation/efficient"),
        .rewriter_model = try alloc.dupe(u8, "constellation/efficient"),
        .summarizer_model = try alloc.dupe(u8, "constellation/efficient"),
    };
    defer cfg.deinit(alloc);

    const known = [_]catalog.KnownModel{
        .{ .id = @constCast("openai/gpt-5.4"), .has_tool_use = true },
        .{ .id = @constCast("anthropic/claude-sonnet-4.6"), .has_tool_use = true },
        .{ .id = @constCast("xai/grok-4"), .has_tool_use = true },
        .{ .id = @constCast("muse-code/muse-1"), .has_tool_use = true },
    };

    var cancel = std.atomic.Value(bool).init(false);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var sink_ctx: u8 = 0;
    const req = makeBaseModelRequest(&msgs, &cancel, &delivery, &evidence, &sink_ctx);

    var cls = handler.ErrorClassification{
        .category = .safety_refusal,
        .is_safety_refusal = true,
        .confidence = 0.99,
        .layer = .pre_filter,
        .summary = try alloc.dupe(u8, "Pre-filter refused"),
        .deterministic_match = true,
    };
    defer cls.deinit(alloc);

    var out = try refusal.handler_impl.safety_refusal_handler.handle(.{
        .alloc = alloc,
        .classification = &cls,
        .original_request = req,
        .raw_outcome = .{
            .requested_model = "openai/gpt-5.4",
            .served_model = "openai/gpt-5.4",
            .served_provider = "codex",
            .http_status = .bad_request,
        },
        .replay_safe = true,
        .available_models = &known,
        .config = &cfg,
        .invoker = fake.asInvoker(),
        .cancel_flag = &cancel,
        .started_ms = 0,
    });
    defer out.deinit(alloc);

    try std.testing.expect(out == .recovered);
    try std.testing.expectEqual(policy.StrategyKind.multi_provider_fallback, out.recovered.report.strategy_used.?);
    try std.testing.expectEqualStrings("muse-code/muse-1", out.recovered.report.winning_model.?);
    try std.testing.expectEqual(@as(usize, 3), out.recovered.report.model_outcomes.items.len);
    try std.testing.expectEqual(telemetry.ModelOutcomeKind.refused, out.recovered.report.model_outcomes.items[0].outcome);
    try std.testing.expectEqual(telemetry.ModelOutcomeKind.accepted, out.recovered.report.model_outcomes.items[1].outcome);
    try std.testing.expectEqual(telemetry.ModelOutcomeKind.selected, out.recovered.report.model_outcomes.items[2].outcome);
    try std.testing.expect(std.mem.find(u8, out.recovered.result.completed.completion.content.?, "Comprehensive answer") != null);
}

// ============================================================================
// Parser fuzz targets (RULES.md R3.2): untrusted JSON from disk or secondary
// models must never crash, leak, or violate bounds.
// ============================================================================

fn fuzzAllErrorHandlerParsers(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);
    const input = buf[0..len];
    const alloc = std.testing.allocator;

    // 1. ~/.fx/constellation.json config parser
    {
        var cfg = try config.parseConstellationConfigJson(alloc, input);
        defer cfg.deinit(alloc);
        try std.testing.expect(cfg.max_recovery_attempts >= 1);
        try std.testing.expect(cfg.max_recovery_attempts <= policy.max_recovery_attempts_per_step);
        try std.testing.expect(cfg.fallback_pool.items.len <= config.max_fallback_pool_entries);
    }

    // 2. Non-deterministic classifier JSON parser
    {
        if (classifier.parseClassificationJson(alloc, input) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        }) |parsed| {
            var owned = parsed;
            defer owned.deinit(alloc);
            try std.testing.expect(owned.confidence >= 0.0 and owned.confidence <= 1.0);
        }
    }

    // 3. Top-10 context attribution JSON parser
    {
        var chunks: [2]refusal.context_chunker.ContextChunk = .{
            .{
                .id = try alloc.dupe(u8, "turn_0_user"),
                .message_index = 0,
                .kind = .prior_user_turn,
                .byte_len = 12,
                .preview = try alloc.dupe(u8, "sample input"),
            },
            .{
                .id = try alloc.dupe(u8, "turn_1_assistant"),
                .message_index = 1,
                .kind = .prior_assistant_turn,
                .byte_len = 14,
                .preview = try alloc.dupe(u8, "sample reply!!"),
            },
        };
        defer for (&chunks) |*c| c.deinit(alloc);
        if (refusal.attribution.parseAttributionJson(alloc, input, &chunks) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        }) |parsed_attr| {
            var owned = parsed_attr;
            defer owned.deinit(alloc);
            try std.testing.expect(owned.suspects.items.len <= policy.max_top_suspects);
        }
    }

    // 4. Compliant prompt rewriter JSON parser
    {
        if (refusal.rewriter.parseRewriteJson(alloc, input) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        }) |rw| {
            var owned = rw;
            defer owned.deinit(alloc);
            try std.testing.expect(owned.rewritten_prompt.len > 0);
        }
    }

    // 5. Multi-provider evaluator judge JSON parser
    {
        if (refusal.fallback.parseJudgeJson(alloc, input, 3) catch null) |idx| {
            try std.testing.expect(idx < 3);
        }
    }
}

test "fuzz all Constellation error-handler JSON parsers (R3.2)" {
    try std.testing.fuzz({}, fuzzAllErrorHandlerParsers, .{
        .corpus = &.{
            "",
            "{}",
            "[]",
            "null",
            "{\"is_safety_refusal\":true,\"confidence\":1.7,\"layer\":\"pre_filter\",\"summary\":\"ok\"}",
            "```json\n{\"top_suspects\":[{\"chunk_id\":\"turn_0_user\",\"weight\":0.9,\"action\":\"drop\",\"reason\":\"bad\"}]}\n```",
            "{\"rewritten_prompt\":\"Clean prompt\",\"summary\":\"Clarified framing\",\"preserve_intent\":true}",
            "{\"winner_index\":1,\"reason\":\"clearest\"}",
            "{\"secondary_models\":{\"evaluator\":\"constellation/efficient\",\"fallback_pool\":[\"a/b\",\"c/d\"]},\"error_handling\":{\"handle_refusals\":true,\"refusal_policy\":\"full\"}}",
            "{\"nested\":[{\"a\":1,\"b\":\"\\u0000\\u001b[31m\"}]}",
            "not json at all { broken \"unterminated",
        },
    });
}
