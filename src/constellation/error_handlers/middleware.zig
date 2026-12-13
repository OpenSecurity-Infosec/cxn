//! `stream_provider.Provider` decorator wiring Constellation transport to the
//! extensible error-handling registry.
//!
//! Preserves all upstream `fx` invariants:
//!   - Zero overhead passthrough when refusal handling is disabled.
//!   - Calls parent `request.admission.admit()` EXACTLY ONCE per outer call
//!     (gateway_step.zig invariant).
//!   - Replays recovered events cleanly into caller `EventSink` without leaking
//!     failed/refused partial output.

const std = @import("std");
const stream_provider = @import("../../core/agent/stream_provider.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const io_mod = @import("../../core/shared/io.zig");
const catalog = @import("../catalog.zig");
const runtime = @import("../runtime.zig");
const transport = @import("../transport.zig");
const capture = @import("capture.zig");
const classifier = @import("classifier.zig");
const config_mod = @import("config.zig");
const handler = @import("handler.zig");
const invoker_mod = @import("invoker.zig");
const overlay = @import("overlay.zig");
const registry_mod = @import("registry.zig");
const telemetry = @import("telemetry.zig");
const fallback = @import("refusal/fallback.zig");
const loop_detector = @import("refusal/loop_detector.zig");
const refusal_handler = @import("refusal/handler.zig");

const Allocator = std.mem.Allocator;

const builtin_handlers = [_]handler.ErrorHandler{
    refusal_handler.safety_refusal_handler,
};

pub const default_registry = registry_mod.Registry{
    .handlers = &builtin_handlers,
};

pub const wrapped_agent_stream_provider = stream_provider.Provider{
    .stream_fn = streamWithErrorHandlers,
    .build_request_fn = buildRequestPassthrough,
    .project_replay_fn = transport.selectReplayParts,
};

fn buildRequestPassthrough(
    _: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.RequestData,
) anyerror![]u8 {
    return transport.buildRequest(alloc, request);
}

fn noopAdmit(_: *anyopaque) anyerror!void {}

fn nowBootMs() u64 {
    const ts = std.Io.Clock.boot.now(io_mod.getIo());
    const ms = @divFloor(ts.nanoseconds, std.time.ns_per_ms);
    return if (ms > 0) @intCast(ms) else 0;
}

fn streamWithErrorHandlers(
    _: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.ModelRequest,
) anyerror!stream_provider.Result {
    var cfg = try config_mod.resolve(alloc);
    defer cfg.deinit(alloc);

    if (!cfg.isActive()) {
        return transport.streamCompletionWithOptions(alloc, request, .{});
    }

    const started_ms = nowBootMs();
    defer telemetry.setActiveStage(.idle);

    // Apply any active non-destructive session pruning overlay to outbound messages.
    var projected_overlay = try overlay.applyToMessages(alloc, request.session_id, request.messages);
    defer if (projected_overlay) |*p| p.deinit(alloc);

    // Admit once on the outer parent admission before the first outbound call.
    try request.admission.admit();
    var local_admit_ctx: u8 = 0;

    var staged_sink = capture.CaptureSink.initStaged(alloc, request.events, cfg.stream_mode);
    defer staged_sink.deinit();

    var attempt_cap: transport.AttemptCapture = .{};
    defer attempt_cap.deinit(alloc);

    var initial_req = request;
    initial_req.admission = .{ .context = &local_admit_ctx, .admit_fn = noopAdmit };
    initial_req.events = staged_sink.eventSink();
    if (projected_overlay) |p| {
        initial_req.messages = p.messages;
        initial_req.prepared_request_body = null;
    }

    var initial_result = transport.streamCompletionWithOptions(alloc, initial_req, .{
        .capture = &attempt_cap,
        .capture_alloc = alloc,
        .strip_provider_state = if (projected_overlay) |p| p.strip_provider_state else false,
    }) catch |err| {
        // Transport-level errors (connect refused, timeout, cancel) flush anything
        // already staged and return directly to upstream recovery.zig.
        staged_sink.flushStagedIfPending();
        return err;
    };
    var initial_result_owned = true;
    defer if (initial_result_owned) initial_result.deinit(alloc);

    if (request.cancel_flag.load(.seq_cst)) {
        staged_sink.flushStagedIfPending();
        initial_result_owned = false;
        return initial_result;
    }

    const raw_outcome = capture.RawAttemptOutcome.fromAttempt(initial_req, &initial_result, &attempt_cap);

    // Fast path: non-applicable outcomes flush immediately with zero evaluator cost.
    if (classifier.deterministicGate(raw_outcome) == .skip) {
        staged_sink.flushStagedIfPending();
        initial_result_owned = false;
        return initial_result;
    }

    const loop_info = loop_detector.analyzeReasoning(
        raw_outcome.pre_error_reasoning,
        raw_outcome.completion_content,
    );

    var invoker_impl = invoker_mod.ConstellationInvoker.init(initial_req);
    const invoker = invoker_impl.invoker();

    var known_models = try catalog.snapshotKnownModels(alloc, runtime.resolveBaseUrl());
    defer catalog.freeKnownModels(alloc, &known_models);

    try fallback.resolveSecondaryModelsFromCatalog(
        alloc,
        &cfg,
        known_models.items,
        raw_outcome.served_model orelse initial_req.model,
        raw_outcome.served_provider,
    );

    telemetry.setActiveStage(.classifying);
    var classification = try classifier.classify(alloc, raw_outcome, &cfg, invoker, loop_info.detected);
    defer classification.deinit(alloc);

    if (!classification.is_safety_refusal) {
        staged_sink.flushStagedIfPending();
        initial_result_owned = false;
        return initial_result;
    }

    var outcome = try default_registry.dispatch(.{
        .alloc = alloc,
        .classification = &classification,
        .original_request = initial_req,
        .raw_outcome = raw_outcome,
        .replay_safe = raw_outcome.isReplaySafe(staged_sink.didLeakToUpstream()),
        .available_models = known_models.items,
        .config = &cfg,
        .invoker = invoker,
        .cancel_flag = request.cancel_flag,
        .started_ms = started_ms,
    });
    defer outcome.deinit(alloc);

    switch (outcome) {
        .recovered => |*rec| {
            // Replay winning response cleanly into the caller's EventSink.
            rec.captured_events.flushTo(request.events);
            if (rec.route_telemetry.hasAny()) {
                runtime.storeRouteTelemetry(request.session_id, rec.route_telemetry);
            }
            telemetry.storeReport(request.session_id, &rec.report);
            debug_trace.eventf(
                "constellation",
                "refusal_recovered",
                request.trace_ctx,
                "strategy={s} original={s} winner={s} chunks_pruned={d} rewritten={s}",
                .{
                    if (rec.report.strategy_used) |s| s.label() else "unknown",
                    rec.report.original_model,
                    rec.report.winning_model orelse "same",
                    rec.report.chunks_pruned,
                    if (rec.report.prompt_rewritten) "true" else "false",
                },
            );
            const winning_result = rec.result;
            // Ownership transferred to caller; neutralize rec.result before defer outcome.deinit.
            rec.result = .{ .completed = .{ .ownership = .borrowed } };
            return winning_result;
        },
        .passthrough => |*maybe_report| {
            if (maybe_report.*) |*rep| {
                telemetry.storeReport(request.session_id, rep);
            }
            staged_sink.flushStagedIfPending();
            initial_result_owned = false;
            return initial_result;
        },
        .cancelled => {
            staged_sink.flushStagedIfPending();
            return stream_provider.failResult(error.Cancelled);
        },
    }
}
