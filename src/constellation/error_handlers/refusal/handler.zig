//! SafetyRefusalHandler implementing the `ErrorHandler` VTable across
//! Phases 1, 2, and 3, driven by the pure `policy.State` state machine.

const std = @import("std");
const io_mod = @import("../../../core/shared/io.zig");
const types = @import("../../../core/shared/types.zig");
const capture = @import("../capture.zig");
const classifier = @import("../classifier.zig");
const handler = @import("../handler.zig");
const overlay = @import("../overlay.zig");
const policy = @import("../policy.zig");
const telemetry = @import("../telemetry.zig");
const attribution = @import("attribution.zig");
const chunker = @import("context_chunker.zig");
const fallback = @import("fallback.zig");
const loop_detector = @import("loop_detector.zig");
const pruner = @import("pruner.zig");
const rewriter = @import("rewriter.zig");

const Allocator = std.mem.Allocator;

pub const safety_refusal_handler = handler.ErrorHandler{
    .id = "constellation.safety_refusal",
    .category = .safety_refusal,
    .supports_fn = supportsRefusal,
    .handle_fn = handleRefusal,
};

fn supportsRefusal(_: ?*anyopaque, cls: *const handler.ErrorClassification) bool {
    return cls.category == .safety_refusal and cls.is_safety_refusal;
}

fn nowBootMs() u64 {
    const ts = std.Io.Clock.boot.now(io_mod.getIo());
    const ms = @divFloor(ts.nanoseconds, std.time.ns_per_ms);
    return if (ms > 0) @intCast(ms) else 0;
}

fn handleRefusal(_: ?*anyopaque, params: handler.HandleParams) anyerror!handler.HandleOutcome {
    const alloc = params.alloc;
    const cls = params.classification;
    const cfg = params.config;

    const loop_info = loop_detector.analyzeReasoning(
        params.raw_outcome.pre_error_reasoning,
        params.raw_outcome.completion_content,
    );

    const refused_model = params.raw_outcome.served_model orelse params.original_request.model;
    const refused_provider = params.raw_outcome.served_provider;
    const needs_tools = params.original_request.tools.advertised_functions.len > 0 or
        params.original_request.tools.additional_functions.len > 0;

    var fallback_candidates = try fallback.selectFallbackCandidates(
        alloc,
        cfg,
        params.available_models,
        refused_model,
        refused_provider,
        needs_tools,
    );
    defer {
        for (fallback_candidates.items) |m| alloc.free(m);
        fallback_candidates.deinit(alloc);
    }

    var report = telemetry.RecoveryReport{
        .timestamp_ms = io_mod.milliTimestamp(),
        .recovered = false,
        .category = try alloc.dupe(u8, cls.category.label()),
        .refusal_layer = cls.layer,
        .confidence = cls.confidence,
        .classifier_summary = if (cls.summary.len > 0) try alloc.dupe(u8, cls.summary) else &.{},
        .original_model = try alloc.dupe(u8, refused_model),
        .original_provider = if (refused_provider) |p| try alloc.dupe(u8, p) else null,
        .thinking_loop_detected = loop_info.detected,
        .overhead_input_tokens = cls.evaluator_input_tokens,
        .overhead_output_tokens = cls.evaluator_output_tokens,
    };
    errdefer report.deinit(alloc);

    var chunks = try chunker.segmentContext(
        alloc,
        params.original_request.instructions,
        params.original_request.messages,
        params.raw_outcome,
    );
    defer chunker.freeChunks(alloc, &chunks);

    // Detect-only mode records attribution & report without replaying.
    if (cfg.refusal_policy == .detect) {
        var det_attr = try attribution.deterministicAttribution(alloc, chunks.items, loop_info);
        defer det_attr.deinit(alloc);
        try copySuspectsIntoReport(alloc, &report, det_attr.suspects.items);
        report.elapsed_ms = nowBootMs() -| params.started_ms;
        return .{ .passthrough = report };
    }

    const plan = policy.buildStrategyPlan(.{
        .policy = cfg.refusal_policy,
        .layer = cls.layer,
        .has_prior_context = chunker.hasPriorContextAboveLatestPrompt(params.original_request.messages),
        .thinking_loop_detected = loop_info.detected,
        .has_fallback_candidates = fallback_candidates.items.len > 0,
        .custom_order = cfg.custom_strategies.slice(),
    });

    var state: policy.State = .{};
    var action = policy.step(&state, .{
        .start = .{
            .plan = plan,
            .replay_safe = params.replay_safe,
            .max_attempts = cfg.max_recovery_attempts,
        },
    }, nowBootMs());

    var attr_result: ?attribution.AttributionResult = null;
    defer if (attr_result) |*a| a.deinit(alloc);

    // Track the best cleaned messages built so far so later steps (rewrite/fallback) can build on them.
    var working_pruned: ?pruner.PrunedContext = null;
    defer if (working_pruned) |*p| p.deinit(alloc);

    var working_rewrite: ?rewriter.RewritePlan = null;
    defer if (working_rewrite) |*r| r.deinit(alloc);

    while (true) {
        if (params.cancel_flag.load(.seq_cst)) {
            action = policy.step(&state, .cancelled, nowBootMs());
        }

        switch (action) {
            .abort_cancelled => {
                report.deinit(alloc);
                return .cancelled;
            },
            .passthrough_exhausted => {
                report.elapsed_ms = nowBootMs() -| params.started_ms;
                return .{ .passthrough = report };
            },
            .run_attribution => {
                telemetry.setActiveStage(.attributing);
                const attr = try attribution.attribute(
                    alloc,
                    chunks.items,
                    cls,
                    params.raw_outcome,
                    loop_info,
                    cfg,
                    params.invoker,
                );
                report.overhead_input_tokens += attr.input_tokens;
                report.overhead_output_tokens += attr.output_tokens;
                if (attr.thinking_loop_suspected) report.thinking_loop_detected = true;
                try copySuspectsIntoReport(alloc, &report, attr.suspects.items);
                if (attr_result) |*old| old.deinit(alloc);
                attr_result = attr;
                action = policy.step(&state, .attribution_complete, nowBootMs());
            },
            .run_strategy => |strategy| {
                const current_messages: []const types.ChatMessage = if (working_rewrite) |rw|
                    rw.messages
                else if (working_pruned) |pr|
                    pr.messages
                else
                    params.original_request.messages;

                switch (strategy) {
                    .reset_reasoning => {
                        telemetry.setActiveStage(.pruning);
                        var replay_outcome = params.invoker.invokeReplay(alloc, .{
                            .model = params.original_request.model,
                            .instructions = params.original_request.instructions,
                            .messages = current_messages,
                            .subturn_purpose = "refusal_fallback",
                            .strip_provider_state = true,
                            .override_reasoning_effort = types.ReasoningEffort.literal("low"),
                        }) catch |err| {
                            if (err == error.Cancelled) {
                                action = policy.step(&state, .cancelled, nowBootMs());
                                continue;
                            }
                            action = policy.step(&state, .strategy_failed, nowBootMs());
                            continue;
                        };
                        if (try acceptOrDropReplay(alloc, params, current_messages, params.original_request.model, &replay_outcome, &report)) {
                            overlay.recordExclusions(params.original_request.session_id, &.{}, true);
                            return commitWinner(alloc, &state, &report, strategy, params.original_request.model, replay_outcome, params.started_ms);
                        }
                        replay_outcome.deinit(alloc);
                        action = policy.step(&state, .strategy_refused, nowBootMs());
                    },
                    .isolate_latest_prompt => {
                        telemetry.setActiveStage(.pruning);
                        var isolated = (try pruner.buildIsolatedPromptMessages(alloc, params.original_request.messages)) orelse {
                            action = policy.step(&state, .strategy_failed, nowBootMs());
                            continue;
                        };
                        defer isolated.deinit(alloc);

                        var replay_outcome = params.invoker.invokeReplay(alloc, .{
                            .model = params.original_request.model,
                            .instructions = params.original_request.instructions,
                            .messages = isolated.messages,
                            .subturn_purpose = "refusal_fallback",
                            .strip_provider_state = true,
                        }) catch |err| {
                            if (err == error.Cancelled) {
                                action = policy.step(&state, .cancelled, nowBootMs());
                                continue;
                            }
                            action = policy.step(&state, .strategy_failed, nowBootMs());
                            continue;
                        };
                        if (try acceptOrDropReplay(alloc, params, isolated.messages, params.original_request.model, &replay_outcome, &report)) {
                            report.chunks_pruned = isolated.dropped_count;
                            overlay.recordExclusions(params.original_request.session_id, isolated.dropped_hashes.items, true);
                            return commitWinner(alloc, &state, &report, strategy, params.original_request.model, replay_outcome, params.started_ms);
                        }
                        replay_outcome.deinit(alloc);
                        action = policy.step(&state, .strategy_refused, nowBootMs());
                    },
                    .surgical_prune => {
                        telemetry.setActiveStage(.pruning);
                        const suspects: []const telemetry.SuspectChunk = if (attr_result) |a| a.suspects.items else &.{};
                        const maybe_pruned = try pruner.buildSurgicallyPrunedMessages(
                            alloc,
                            params.original_request.messages,
                            chunks.items,
                            suspects,
                        );
                        if (maybe_pruned == null) {
                            action = policy.step(&state, .strategy_failed, nowBootMs());
                            continue;
                        }
                        if (working_pruned) |*old| old.deinit(alloc);
                        working_pruned = maybe_pruned.?;
                        const pruned = &working_pruned.?;

                        var replay_outcome = params.invoker.invokeReplay(alloc, .{
                            .model = params.original_request.model,
                            .instructions = params.original_request.instructions,
                            .messages = pruned.messages,
                            .subturn_purpose = "refusal_fallback",
                            .strip_provider_state = pruned.strip_provider_state,
                        }) catch |err| {
                            if (err == error.Cancelled) {
                                action = policy.step(&state, .cancelled, nowBootMs());
                                continue;
                            }
                            action = policy.step(&state, .strategy_failed, nowBootMs());
                            continue;
                        };
                        if (try acceptOrDropReplay(alloc, params, pruned.messages, params.original_request.model, &replay_outcome, &report)) {
                            report.chunks_pruned = pruned.dropped_count;
                            overlay.recordExclusions(params.original_request.session_id, pruned.dropped_hashes.items, pruned.strip_provider_state);
                            return commitWinner(alloc, &state, &report, strategy, params.original_request.model, replay_outcome, params.started_ms);
                        }
                        replay_outcome.deinit(alloc);
                        action = policy.step(&state, .strategy_refused, nowBootMs());
                    },
                    .rewrite_prompt => {
                        telemetry.setActiveStage(.rewriting);
                        const base_msgs = if (working_pruned) |p| p.messages else params.original_request.messages;
                        const root_cause = if (attr_result) |a| a.root_cause else cls.summary;
                        const suspects: []const telemetry.SuspectChunk = if (attr_result) |a| a.suspects.items else &.{};

                        const maybe_rw = try rewriter.rewritePrompt(
                            alloc,
                            base_msgs,
                            cls,
                            root_cause,
                            suspects,
                            cfg,
                            params.invoker,
                        );
                        if (maybe_rw == null) {
                            action = policy.step(&state, .strategy_failed, nowBootMs());
                            continue;
                        }
                        if (working_rewrite) |*old| old.deinit(alloc);
                        working_rewrite = maybe_rw.?;
                        const rw = &working_rewrite.?;
                        report.overhead_input_tokens += rw.input_tokens;
                        report.overhead_output_tokens += rw.output_tokens;
                        report.prompt_rewritten = true;
                        if (report.rewrite_summary) |old| alloc.free(old);
                        report.rewrite_summary = try alloc.dupe(u8, rw.summary);

                        var replay_outcome = params.invoker.invokeReplay(alloc, .{
                            .model = params.original_request.model,
                            .instructions = params.original_request.instructions,
                            .messages = rw.messages,
                            .subturn_purpose = "refusal_fallback",
                            .strip_provider_state = true,
                        }) catch |err| {
                            if (err == error.Cancelled) {
                                action = policy.step(&state, .cancelled, nowBootMs());
                                continue;
                            }
                            action = policy.step(&state, .strategy_failed, nowBootMs());
                            continue;
                        };
                        if (try acceptOrDropReplay(alloc, params, rw.messages, params.original_request.model, &replay_outcome, &report)) {
                            if (working_pruned) |p| {
                                report.chunks_pruned = p.dropped_count;
                                overlay.recordExclusions(params.original_request.session_id, p.dropped_hashes.items, true);
                            }
                            return commitWinner(alloc, &state, &report, strategy, params.original_request.model, replay_outcome, params.started_ms);
                        }
                        replay_outcome.deinit(alloc);
                        action = policy.step(&state, .strategy_refused, nowBootMs());
                    },
                    .multi_provider_fallback => {
                        telemetry.setActiveStage(.fallback);
                        var fb = try fallback.runMultiProviderFallback(
                            alloc,
                            fallback_candidates.items,
                            params.original_request,
                            current_messages,
                            refused_model,
                            refused_provider,
                            cfg,
                            params.invoker,
                            params.cancel_flag,
                        );
                        defer fb.deinit(alloc);
                        report.overhead_input_tokens += fb.overhead_input_tokens;
                        report.overhead_output_tokens += fb.overhead_output_tokens;

                        // Preserve fallback model matrix in report.
                        for (report.model_outcomes.items) |*old| old.deinit(alloc);
                        report.model_outcomes.clearRetainingCapacity();
                        for (fb.model_outcomes.items) |item| {
                            try report.model_outcomes.append(alloc, try item.clone(alloc));
                        }

                        if (fb.cancelled and fb.winner == null) {
                            action = policy.step(&state, .cancelled, nowBootMs());
                            continue;
                        }
                        if (fb.winner) |*w| {
                            const win_model = try alloc.dupe(u8, w.model);
                            defer alloc.free(win_model);
                            const replay = w.outcome;
                            // Clear ownership from `w` before fb.deinit.
                            alloc.free(w.model);
                            if (w.provider) |p| alloc.free(p);
                            fb.winner = null;
                            if (working_pruned) |p| {
                                report.chunks_pruned = p.dropped_count;
                                overlay.recordExclusions(params.original_request.session_id, p.dropped_hashes.items, p.strip_provider_state);
                            }
                            return commitWinner(alloc, &state, &report, strategy, win_model, replay, params.started_ms);
                        }
                        action = policy.step(&state, .strategy_refused, nowBootMs());
                    },
                }
            },
            .commit_recovered => unreachable, // returned directly by commitWinner
        }
    }
}

fn acceptOrDropReplay(
    alloc: Allocator,
    params: handler.HandleParams,
    messages: []const types.ChatMessage,
    model: []const u8,
    replay: *handler.ReplayOutcome,
    report: *telemetry.RecoveryReport,
) !bool {
    var req = params.original_request;
    req.model = model;
    req.messages = messages;
    const raw_out = capture.RawAttemptOutcome.fromAttempt(req, &replay.result, &replay.attempt_capture);

    var cls = try classifier.classify(alloc, raw_out, params.config, params.invoker, false);
    defer cls.deinit(alloc);
    report.overhead_input_tokens += cls.evaluator_input_tokens;
    report.overhead_output_tokens += cls.evaluator_output_tokens;

    if (cls.is_safety_refusal) return false;
    return switch (replay.result) {
        .failed => false,
        .completed => |c| c.completion.finish_reason != .content_filter and c.completion.finish_reason != .provider_error,
    };
}

fn commitWinner(
    alloc: Allocator,
    state: *policy.State,
    report: *telemetry.RecoveryReport,
    strategy: policy.StrategyKind,
    model: []const u8,
    replay_val: handler.ReplayOutcome,
    started_ms: u64,
) !handler.HandleOutcome {
    var replay = replay_val;
    errdefer replay.deinit(alloc);

    _ = policy.step(state, .strategy_succeeded, nowBootMs());
    report.recovered = true;
    report.strategy_used = strategy;
    report.elapsed_ms = nowBootMs() -| started_ms;

    const served_model = replay.attempt_capture.route_telemetry.route_model orelse model;
    if (report.winning_model) |old| alloc.free(old);
    report.winning_model = try alloc.dupe(u8, served_model);
    if (replay.attempt_capture.route_telemetry.route_provider) |p| {
        if (report.winning_provider) |old| alloc.free(old);
        report.winning_provider = try alloc.dupe(u8, p);
    }

    var route_tel = try replay.attempt_capture.route_telemetry.clone(alloc);
    errdefer route_tel.deinit(alloc);
    if (route_tel.route_model == null) {
        route_tel.route_model = try alloc.dupe(u8, served_model);
    }

    const result = replay.result;
    const events = replay.captured_events;
    replay.attempt_capture.deinit(alloc);

    const moved_report = report.*;
    report.* = .{};

    return .{ .recovered = .{
        .result = result,
        .captured_events = events,
        .route_telemetry = route_tel,
        .report = moved_report,
    } };
}

fn copySuspectsIntoReport(
    alloc: Allocator,
    report: *telemetry.RecoveryReport,
    suspects: []const telemetry.SuspectChunk,
) !void {
    for (report.top_suspects.items) |*old| old.deinit(alloc);
    report.top_suspects.clearRetainingCapacity();
    for (suspects) |s| {
        try report.top_suspects.append(alloc, try s.clone(alloc));
    }
}
