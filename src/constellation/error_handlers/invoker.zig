//! Constellation Router ModelInvoker implementation for secondary evaluation,
//! attribution, prompt rewriting, candidate replay, and judging.
//!
//! Every sub-call executes directly via `transport.streamCompletionWithOptions`
//! (bypassing the error-handling middleware so recursion is impossible) with a
//! local dummy `Admission`, bounded timeout, and shared parent `cancel_flag`.

const std = @import("std");
const stream_provider = @import("../../core/agent/stream_provider.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const transport = @import("../transport.zig");
const capture = @import("capture.zig");
const handler = @import("handler.zig");

const Allocator = std.mem.Allocator;

pub const ConstellationInvoker = struct {
    base_request: stream_provider.ModelRequest,

    pub fn init(base_request: stream_provider.ModelRequest) ConstellationInvoker {
        return .{ .base_request = base_request };
    }

    pub fn invoker(self: *ConstellationInvoker) handler.ModelInvoker {
        return .{
            .ctx = self,
            .invoke_text_fn = invokeTextImpl,
            .invoke_replay_fn = invokeReplayImpl,
        };
    }

    fn noopAdmit(_: *anyopaque) anyerror!void {}
    fn noopEmit(_: *anyopaque, _: stream_provider.Event) void {}

    fn effectiveDeadline(base_deadline: ?std.Io.Clock.Timestamp, timeout_ms: u64) std.Io.Clock.Timestamp {
        const sub_deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
            .clock = .awake,
            .raw = .fromMilliseconds(@intCast(timeout_ms)),
        });
        if (base_deadline) |parent| {
            return if (parent.raw.nanoseconds < sub_deadline.raw.nanoseconds) parent else sub_deadline;
        }
        return sub_deadline;
    }

    fn invokeTextImpl(
        raw_ctx: *anyopaque,
        alloc: Allocator,
        req: handler.TextSubcallRequest,
    ) anyerror!handler.TextSubcallResult {
        const self: *ConstellationInvoker = @ptrCast(@alignCast(raw_ctx));
        if (self.base_request.cancel_flag.load(.seq_cst)) return error.Cancelled;

        const instructions = [_]types.ChatMessage{.{
            .role = .system,
            .content = req.system_prompt,
        }};
        const messages = [_]types.ChatMessage{.{
            .role = .user,
            .content = req.user_prompt,
        }};

        var delivery = stream_provider.DeliveryCertainty.init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var dummy_ctx: u8 = 0;
        const model_req = stream_provider.ModelRequest{
            .credential = self.base_request.credential,
            .session_id = self.base_request.session_id,
            .model = req.model,
            .retry_count = 0,
            .instructions = &instructions,
            .messages = &messages,
            .tool_choice = .none,
            .provider_options = .{},
            .max_output_tokens = req.max_output_tokens,
            .trace_ctx = self.base_request.trace_ctx,
            .content_capture_limit = 64 * 1024,
            .deadline = effectiveDeadline(self.base_request.deadline, req.timeout_ms),
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &dummy_ctx, .emit_fn = noopEmit },
            .admission = .{ .context = &dummy_ctx, .admit_fn = noopAdmit },
            .cancel_flag = self.base_request.cancel_flag,
            .provider_attempt_owner = .agent,
        };

        var result = try transport.streamCompletionWithOptions(alloc, model_req, .{
            .subturn_purpose = req.subturn_purpose,
            .suppress_route_telemetry_store = true,
            .strip_provider_state = true,
        });
        defer result.deinit(alloc);

        return switch (result) {
            .failed => error.SecondaryModelCallFailed,
            .completed => |c| blk: {
                const text = c.completion.content orelse return error.EmptySecondaryModelResponse;
                break :blk .{
                    .text = try alloc.dupe(u8, text),
                    .input_tokens = c.completion.usage.input_tokens orelse 0,
                    .output_tokens = c.completion.usage.output_tokens orelse 0,
                };
            },
        };
    }

    fn invokeReplayImpl(
        raw_ctx: *anyopaque,
        alloc: Allocator,
        req: handler.ReplayRequest,
    ) anyerror!handler.ReplayOutcome {
        const self: *ConstellationInvoker = @ptrCast(@alignCast(raw_ctx));
        if (self.base_request.cancel_flag.load(.seq_cst)) return error.Cancelled;

        var cap_sink = capture.CaptureSink.initBuffered(alloc);
        errdefer cap_sink.deinit();

        var attempt_cap: transport.AttemptCapture = .{};
        errdefer attempt_cap.deinit(alloc);

        var delivery = stream_provider.DeliveryCertainty.init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var dummy_ctx: u8 = 0;

        var provider_opts = self.base_request.provider_options;
        if (req.override_reasoning_effort) |effort| {
            provider_opts.reasoning = effort;
        }

        const model_req = stream_provider.ModelRequest{
            .credential = self.base_request.credential,
            .session_id = self.base_request.session_id,
            .model = req.model,
            .retry_count = 0,
            .instructions = req.instructions,
            .messages = req.messages,
            .current_turn_messages = req.messages,
            .tools = self.base_request.tools,
            .tool_choice = self.base_request.tool_choice,
            .vision_mode = self.base_request.vision_mode,
            .provider_options = provider_opts,
            .max_output_tokens = self.base_request.max_output_tokens,
            .verified_images = self.base_request.verified_images,
            .prepared_request_body = null,
            .trace_ctx = self.base_request.trace_ctx,
            .content_capture_limit = self.base_request.content_capture_limit,
            .deadline = effectiveDeadline(self.base_request.deadline, req.timeout_ms),
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = cap_sink.eventSink(),
            .admission = .{ .context = &dummy_ctx, .admit_fn = noopAdmit },
            .cancel_flag = self.base_request.cancel_flag,
            .provider_attempt_owner = .agent,
        };

        const result = try transport.streamCompletionWithOptions(alloc, model_req, .{
            .subturn_purpose = req.subturn_purpose,
            .exclude_models = req.exclude_models,
            .exclude_providers = req.exclude_providers,
            .strip_provider_state = req.strip_provider_state,
            .suppress_route_telemetry_store = true,
            .capture = &attempt_cap,
            .capture_alloc = alloc,
        });

        debug_trace.eventf(
            "constellation",
            "recovery_replay",
            self.base_request.trace_ctx,
            "model={s} purpose={s} outcome={s}",
            .{ req.model, req.subturn_purpose, @tagName(result) },
        );

        return .{
            .result = result,
            .attempt_capture = attempt_cap,
            .captured_events = cap_sink,
        };
    }
};
