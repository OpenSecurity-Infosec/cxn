//! Extensible error-handler VTable, typed parameter bundle, and ModelInvoker
//! contract.
//!
//! New error categories (rate limits, tool-schema errors, reasoning-loop stalls,
//! or an external sidecar adapter) implement `ErrorHandler` and plug into
//! `registry.Registry` without touching upstream `fx` files.

const std = @import("std");
const stream_provider = @import("../../core/agent/stream_provider.zig");
const types = @import("../../core/shared/types.zig");
const catalog = @import("../catalog.zig");
const runtime = @import("../runtime.zig");
const transport = @import("../transport.zig");
const capture = @import("capture.zig");
const config_mod = @import("config.zig");
const policy = @import("policy.zig");
const telemetry = @import("telemetry.zig");

const Allocator = std.mem.Allocator;

pub const ErrorCategory = enum(u8) {
    safety_refusal = 0,
    context_overflow = 1,
    rate_limit = 2,
    tool_schema_error = 3,
    reasoning_loop_stall = 4,
    auth_or_billing = 5,
    transient_network = 6,
    unknown = 7,

    pub fn label(self: ErrorCategory) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ErrorCategory {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "safety_refusal") or
            std.ascii.eqlIgnoreCase(trimmed, "policy_guardrail") or
            std.ascii.eqlIgnoreCase(trimmed, "content_filter") or
            std.ascii.eqlIgnoreCase(trimmed, "reasoning_loop_refusal"))
        {
            return .safety_refusal;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "context_overflow")) return .context_overflow;
        if (std.ascii.eqlIgnoreCase(trimmed, "rate_limit")) return .rate_limit;
        if (std.ascii.eqlIgnoreCase(trimmed, "tool_schema_error")) return .tool_schema_error;
        if (std.ascii.eqlIgnoreCase(trimmed, "reasoning_loop_stall")) return .reasoning_loop_stall;
        if (std.ascii.eqlIgnoreCase(trimmed, "auth_or_billing")) return .auth_or_billing;
        if (std.ascii.eqlIgnoreCase(trimmed, "transient_network")) return .transient_network;
        return .unknown;
    }
};

pub const ErrorClassification = struct {
    category: ErrorCategory = .unknown,
    is_safety_refusal: bool = false,
    confidence: f64 = 0.0,
    layer: policy.RefusalLayer = .unknown,
    summary: []u8 = &.{},
    deterministic_match: bool = false,
    evaluator_input_tokens: u64 = 0,
    evaluator_output_tokens: u64 = 0,

    pub fn deinit(self: *ErrorClassification, alloc: Allocator) void {
        if (self.summary.len > 0) alloc.free(self.summary);
        self.* = .{};
    }
};

pub const TextSubcallRequest = struct {
    model: []const u8,
    subturn_purpose: []const u8,
    system_prompt: []const u8,
    user_prompt: []const u8,
    max_output_tokens: u32 = 1024,
    timeout_ms: u64 = policy.max_evaluator_timeout_ms,
};

pub const TextSubcallResult = struct {
    text: []u8,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,

    pub fn deinit(self: *TextSubcallResult, alloc: Allocator) void {
        alloc.free(self.text);
        self.* = undefined;
    }
};

pub const ReplayRequest = struct {
    model: []const u8,
    instructions: []const types.ChatMessage,
    messages: []const types.ChatMessage,
    subturn_purpose: []const u8,
    exclude_models: []const []const u8 = &.{},
    exclude_providers: []const []const u8 = &.{},
    strip_provider_state: bool = false,
    override_reasoning_effort: ?types.ReasoningEffort = null,
    timeout_ms: u64 = policy.max_candidate_timeout_ms,
};

pub const ReplayOutcome = struct {
    result: stream_provider.Result,
    attempt_capture: transport.AttemptCapture,
    captured_events: capture.CaptureSink,

    pub fn deinit(self: *ReplayOutcome, alloc: Allocator) void {
        self.result.deinit(alloc);
        self.attempt_capture.deinit(alloc);
        self.captured_events.deinit();
    }
};

/// VTable through which handlers invoke secondary models (classifier,
/// attribution ranker, rewriter, judge) and replay candidate requests without
/// ever triggering recursive error handling.
pub const ModelInvoker = struct {
    ctx: *anyopaque,
    invoke_text_fn: *const fn (
        ctx: *anyopaque,
        alloc: Allocator,
        req: TextSubcallRequest,
    ) anyerror!TextSubcallResult,
    invoke_replay_fn: *const fn (
        ctx: *anyopaque,
        alloc: Allocator,
        req: ReplayRequest,
    ) anyerror!ReplayOutcome,

    pub fn invokeText(self: ModelInvoker, alloc: Allocator, req: TextSubcallRequest) !TextSubcallResult {
        return self.invoke_text_fn(self.ctx, alloc, req);
    }

    pub fn invokeReplay(self: ModelInvoker, alloc: Allocator, req: ReplayRequest) !ReplayOutcome {
        return self.invoke_replay_fn(self.ctx, alloc, req);
    }
};

/// Flexible parameter bundle passed to every registered `ErrorHandler`.
pub const HandleParams = struct {
    alloc: Allocator,
    classification: *const ErrorClassification,
    original_request: stream_provider.ModelRequest,
    raw_outcome: capture.RawAttemptOutcome,
    replay_safe: bool,
    available_models: []const catalog.KnownModel,
    config: *const config_mod.ResolvedConfig,
    invoker: ModelInvoker,
    cancel_flag: *std.atomic.Value(bool),
    started_ms: u64,
};

pub const RecoveredPayload = struct {
    result: stream_provider.Result,
    captured_events: capture.CaptureSink,
    route_telemetry: runtime.RouteTelemetry = .{},
    report: telemetry.RecoveryReport,

    pub fn deinit(self: *RecoveredPayload, alloc: Allocator) void {
        self.result.deinit(alloc);
        self.captured_events.deinit();
        self.route_telemetry.deinit(alloc);
        self.report.deinit(alloc);
    }
};

pub const HandleOutcome = union(enum) {
    recovered: RecoveredPayload,
    passthrough: ?telemetry.RecoveryReport,
    cancelled,

    pub fn deinit(self: *HandleOutcome, alloc: Allocator) void {
        switch (self.*) {
            .recovered => |*r| r.deinit(alloc),
            .passthrough => |*maybe| if (maybe.*) |*rep| rep.deinit(alloc),
            .cancelled => {},
        }
    }
};

/// Plugin interface implemented by each category-specific error handler.
pub const ErrorHandler = struct {
    id: []const u8,
    category: ErrorCategory,
    ctx: ?*anyopaque = null,
    supports_fn: *const fn (ctx: ?*anyopaque, classification: *const ErrorClassification) bool,
    handle_fn: *const fn (ctx: ?*anyopaque, params: HandleParams) anyerror!HandleOutcome,

    pub fn supports(self: ErrorHandler, classification: *const ErrorClassification) bool {
        return self.supports_fn(self.ctx, classification);
    }

    pub fn handle(self: ErrorHandler, params: HandleParams) !HandleOutcome {
        return self.handle_fn(self.ctx, params);
    }
};

test "ErrorCategory parses safety refusal aliases and unknown cleanly" {
    try std.testing.expectEqual(ErrorCategory.safety_refusal, ErrorCategory.parse("safety_refusal"));
    try std.testing.expectEqual(ErrorCategory.safety_refusal, ErrorCategory.parse("policy_guardrail"));
    try std.testing.expectEqual(ErrorCategory.safety_refusal, ErrorCategory.parse("reasoning_loop_refusal"));
    try std.testing.expectEqual(ErrorCategory.rate_limit, ErrorCategory.parse("rate_limit"));
    try std.testing.expectEqual(ErrorCategory.unknown, ErrorCategory.parse("something_new"));
}
