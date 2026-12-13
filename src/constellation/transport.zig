const std = @import("std");
const image_attachments = @import("../core/images/image_attachments.zig");
const secret = @import("../core/auth/secret.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const types = @import("../core/shared/types.zig");
const gateway_client = @import("../gateway/client.zig");
const responses_protocol = @import("../gateway/responses_protocol.zig");
const tool_call_ids = @import("../gateway/tool_call_ids.zig");
const sse_stream = @import("../gateway/sse.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const profiles = @import("profiles.zig");
const runtime = @import("runtime.zig");
const signaling = @import("signaling.zig");

const Allocator = std.mem.Allocator;

const max_error_body_bytes: usize = 1024 * 1024;
const max_sse_line_bytes: usize = 32 * 1024 * 1024;
const max_sse_aggregate_bytes: usize = 64 * 1024 * 1024;
const max_sse_events: usize = 100_000;
const max_tool_calls: usize = 128;
const max_tool_identity_bytes: usize = 1024;
const max_tool_arguments_bytes: usize = 4 * 1024 * 1024;
const max_provider_state_bytes: usize = 4 * 1024 * 1024;
const transfer_buffer_bytes: usize = 256 * 1024;
const connect_timeout_ms: i64 = 30_000;
const max_capture_reasoning_bytes: usize = 16 * 1024;
const max_capture_content_bytes: usize = 16 * 1024;
const max_capture_refusal_bytes: usize = 8 * 1024;
const max_capture_error_bytes: usize = 8 * 1024;

pub const BuildOptions = struct {
    session_id: ?[]const u8 = null,
    subturn_purpose: ?[]const u8 = null,
    exclude_models: []const []const u8 = &.{},
    exclude_providers: []const []const u8 = &.{},
    strip_provider_state: bool = false,
};

pub const AttemptCapture = struct {
    http_status: ?std.http.Status = null,
    route_telemetry: runtime.RouteTelemetry = .{},
    error_body: ?[]u8 = null,
    saw_refusal_part: bool = false,
    refusal_text: std.ArrayList(u8) = .empty,
    sse_error_code: ?[]u8 = null,
    sse_error_message: ?[]u8 = null,
    incomplete_reason: ?[]u8 = null,
    pre_error_reasoning: std.ArrayList(u8) = .empty,
    pre_error_content: std.ArrayList(u8) = .empty,
    saw_tool_start: bool = false,

    pub fn deinit(self: *AttemptCapture, alloc: Allocator) void {
        self.route_telemetry.deinit(alloc);
        if (self.error_body) |v| alloc.free(v);
        self.refusal_text.deinit(alloc);
        if (self.sse_error_code) |v| alloc.free(v);
        if (self.sse_error_message) |v| alloc.free(v);
        if (self.incomplete_reason) |v| alloc.free(v);
        self.pre_error_reasoning.deinit(alloc);
        self.pre_error_content.deinit(alloc);
        self.* = .{};
    }

    pub fn appendBounded(list: *std.ArrayList(u8), alloc: Allocator, chunk: []const u8, limit: usize) void {
        if (chunk.len == 0 or list.items.len >= limit) return;
        const remaining = limit - list.items.len;
        const take = @min(chunk.len, remaining);
        list.appendSlice(alloc, chunk[0..take]) catch {};
    }
};

pub const StreamOptions = struct {
    subturn_purpose: ?[]const u8 = null,
    exclude_models: []const []const u8 = &.{},
    exclude_providers: []const []const u8 = &.{},
    strip_provider_state: bool = false,
    suppress_route_telemetry_store: bool = false,
    capture: ?*AttemptCapture = null,
    capture_alloc: ?Allocator = null,
};

const StreamLimits = struct {
    aggregate_bytes: usize = max_sse_aggregate_bytes,
    events: usize = max_sse_events,
    tool_calls: usize = max_tool_calls,
    tool_identity_bytes: usize = max_tool_identity_bytes,
    tool_arguments_bytes: usize = max_tool_arguments_bytes,
    provider_state_bytes: usize = max_provider_state_bytes,
};

pub const agent_stream_provider = stream_provider.Provider{
    .stream_fn = streamCompletion,
    .build_request_fn = buildRequestForProvider,
    .project_replay_fn = selectReplayParts,
};

/// Selects stored Responses replay parts for one split history unit.
/// Constellation stores reasoning and message items verbatim (tool calls
/// live on the chat message, not in the parts), so selection keeps each
/// kind in stored order and the request writer emits the reasoning items
/// ahead of the function calls they belong to. State that cannot be
/// projected is omitted like a source mismatch instead of failing the turn.
pub fn selectReplayParts(
    alloc: Allocator,
    replay: ?types.ProviderReplay,
    _: []const types.ToolCall,
    include_text: bool,
    include_reasoning: bool,
) !?types.ProviderReplay {
    const source = replay orelse return null;
    if (source.source.provider != .gateway) {
        debug_trace.logf("constellation", "provider_replay_omitted reason=source_mismatch", .{});
        return null;
    }
    if (source.parts_json.len > types.ProviderReplay.max_bytes) {
        debug_trace.logf("constellation", "provider_replay_omitted reason=unprojectable", .{});
        return null;
    }
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, source.parts_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("constellation", "provider_replay_omitted reason=unprojectable", .{});
            return null;
        },
    };
    defer parsed.deinit();
    if (parsed.value != .array) {
        debug_trace.logf("constellation", "provider_replay_omitted reason=unprojectable", .{});
        return null;
    }
    var selected: std.ArrayList(std.json.Value) = .empty;
    defer selected.deinit(alloc);
    var filtered = false;
    for (parsed.value.array.items) |part| {
        if (part != .object) {
            debug_trace.logf("constellation", "provider_replay_omitted reason=unprojectable", .{});
            return null;
        }
        const kind = part.object.get("type") orelse {
            debug_trace.logf("constellation", "provider_replay_omitted reason=unprojectable", .{});
            return null;
        };
        if (kind != .string) {
            debug_trace.logf("constellation", "provider_replay_omitted reason=unprojectable", .{});
            return null;
        }
        const keep = if (std.mem.eql(u8, kind.string, "reasoning"))
            include_reasoning
        else if (std.mem.eql(u8, kind.string, "message"))
            include_text
        else {
            debug_trace.logf("constellation", "provider_replay_omitted reason=unprojectable", .{});
            return null;
        };
        if (keep) {
            try selected.append(alloc, part);
        } else {
            filtered = true;
        }
    }
    if (selected.items.len == 0) return null;
    if (!filtered) return source;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    std.json.Stringify.value(selected.items, .{}, &out.writer) catch return error.OutOfMemory;
    return .{ .source = source.source, .parts_json = try out.toOwnedSlice() };
}

fn validateModel(model: []const u8) !void {
    if (model.len == 0 or model.len > 1024) return error.InvalidConstellationModel;
    for (model) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return error.InvalidConstellationModel;
    }
}

fn mapReasoningEffort(raw: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, raw, "none") or
        std.mem.eql(u8, raw, "minimal") or
        std.mem.eql(u8, raw, "low") or
        std.mem.eql(u8, raw, "medium") or
        std.mem.eql(u8, raw, "high") or
        std.mem.eql(u8, raw, "xhigh"))
    {
        return raw;
    }
    if (std.mem.eql(u8, raw, "max")) return "xhigh";
    return null;
}

/// Serializes an OpenAI Responses API request conforming strictly to
/// Constellation Router's public Responses allowlist (`validatePublicBody`).
pub fn buildRequest(
    alloc: Allocator,
    request: stream_provider.RequestData,
) ![]u8 {
    return buildRequestWithSession(alloc, request, null);
}

pub fn buildRequestWithSession(
    alloc: Allocator,
    request: stream_provider.RequestData,
    session_id: ?[]const u8,
) ![]u8 {
    return buildRequestWithOptions(alloc, request, .{ .session_id = session_id });
}

pub fn buildRequestWithOptions(
    alloc: Allocator,
    request: stream_provider.RequestData,
    options: BuildOptions,
) ![]u8 {
    try request.validatePrompt();
    const model = runtime.normalizeRequestedModel(request.model);
    try validateModel(model);
    const budget: image_attachments.CaptureBudget = if (request.budget) |value|
        .{ .deadline = value.deadline, .cancel_flag = value.cancel_flag }
    else
        .{};
    try budget.check();

    var instructions: std.Io.Writer.Allocating = .init(alloc);
    defer instructions.deinit();
    for (request.instructions) |instruction| {
        const text = instruction.content.?;
        if (text.len == 0) continue;
        if (instructions.written().len > 0) try instructions.writer.writeAll("\n\n");
        try instructions.writer.writeAll(text);
    }
    if (instructions.written().len == 0) {
        try instructions.writer.writeAll("You are a helpful assistant.");
    }

    const active_profile = profiles.activeProfile();

    var stripped_messages: ?[]types.ChatMessage = null;
    defer if (stripped_messages) |buf| alloc.free(buf);
    const input_messages: []const types.ChatMessage = if (options.strip_provider_state) blk: {
        const copy = try alloc.dupe(types.ChatMessage, request.messages);
        for (copy) |*msg| {
            msg.provider_replay = null;
        }
        stripped_messages = copy;
        break :blk copy;
    } else request.messages;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"model\":");
    try std.json.Stringify.value(model, .{}, writer);
    try writer.writeAll(",\"store\":false,\"stream\":true,\"instructions\":");
    try std.json.Stringify.value(instructions.written(), .{}, writer);
    try writer.writeAll(",\"input\":[");
    try writeResponsesInput(writer, alloc, input_messages, request.verified_images, budget);
    try writer.writeByte(']');

    const tool_count = try responses_protocol.writeTools(writer, alloc, request.tools);
    if (tool_count > 0) {
        try writer.writeAll(",\"tool_choice\":");
        try std.json.Stringify.value(request.tool_choice.label(), .{}, writer);
        const parallel = request.provider_options.parallel_tool_calls orelse true;
        try writer.writeAll(if (parallel) ",\"parallel_tool_calls\":true" else ",\"parallel_tool_calls\":false");
    }

    const effective_effort: ?[]const u8 = if (request.provider_options.reasoning) |effort|
        mapReasoningEffort(effort.label())
    else
        active_profile.effort_policy.fixedEffortLabel();
    if (effective_effort) |label| {
        try writer.writeAll(",\"reasoning\":{\"effort\":");
        try std.json.Stringify.value(label, .{}, writer);
        try writer.writeAll(",\"summary\":\"auto\"}");
    }

    if (request.max_output_tokens) |max_tokens| {
        if (max_tokens > 0) {
            try writer.print(",\"max_output_tokens\":{d}", .{max_tokens});
        }
    }

    const force_envelope = options.subturn_purpose != null or
        options.exclude_models.len > 0 or
        options.exclude_providers.len > 0;
    if (signaling.shouldEmitBodyEnvelope(active_profile) or (force_envelope and signaling.routerSupportsBodySignaling())) {
        var envelope = signaling.analyze(request, active_profile, options.session_id, 200_000);
        envelope.subturn_purpose = options.subturn_purpose;
        envelope.exclude_models = options.exclude_models;
        envelope.exclude_providers = options.exclude_providers;
        try signaling.writeEnvelopeField(writer, envelope, active_profile.signaling);
    }

    try writer.writeByte('}');
    return out.toOwnedSlice();
}

fn buildRequestForProvider(
    _: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.RequestData,
) anyerror![]u8 {
    return buildRequest(alloc, request);
}

fn writeResponsesInput(
    writer: *std.Io.Writer,
    alloc: Allocator,
    messages: []const types.ChatMessage,
    images: ?[]const image_attachments.VerifiedSnapshot,
    budget: image_attachments.CaptureBudget,
) !void {
    return responses_protocol.writeInput(writer, alloc, messages, images, .{
        .tool_calls = max_tool_calls,
        .tool_identity_bytes = max_tool_identity_bytes,
        .tool_arguments_bytes = max_tool_arguments_bytes,
        .provider_state_bytes = max_provider_state_bytes,
    }, budget) catch |err| switch (err) {
        error.ProviderStateTooLarge => error.ConstellationProviderStateTooLarge,
        error.InvalidProviderState => error.InvalidConstellationProviderState,
        error.ToolCallLimitExceeded => error.ConstellationToolCallLimitExceeded,
        error.ToolArgumentsTooLarge => error.ConstellationToolArgumentsTooLarge,
        else => err,
    };
}

fn streamCompletion(
    _: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.ModelRequest,
) !stream_provider.Result {
    return streamCompletionWithOptions(alloc, request, .{});
}

pub fn streamCompletionWithOptions(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    options: StreamOptions,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    const normalized_model = runtime.normalizeRequestedModel(request.model);
    try validateModel(normalized_model);
    const active_profile = profiles.activeProfile();
    const has_custom_build = options.subturn_purpose != null or
        options.exclude_models.len > 0 or
        options.exclude_providers.len > 0 or
        options.strip_provider_state;
    const use_prepared = request.prepared_request_body != null and
        !has_custom_build and
        !signaling.shouldEmitBodyEnvelope(active_profile);
    const payload = if (use_prepared)
        request.prepared_request_body.?
    else
        try buildRequestWithOptions(alloc, request.data(), .{
            .session_id = request.session_id,
            .subturn_purpose = options.subturn_purpose,
            .exclude_models = options.exclude_models,
            .exclude_providers = options.exclude_providers,
            .strip_provider_state = options.strip_provider_state,
        });
    defer if (!use_prepared) alloc.free(payload);

    var operation = PreparedStreamOperation{
        .alloc = alloc,
        .request = request,
        .payload = payload,
        .options = options,
    };
    return (if (request.deadline) |deadline|
        gateway_client.runBoundedHttpOperation(
            stream_provider.Result,
            alloc,
            request.cancel_flag,
            deadline,
            &operation,
        )
    else
        operation.run()) catch |err| {
        if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
        request.attempt_evidence.network_failure = gateway_client.networkFailureEvidence(err, request.delivery.load());
        return err;
    };
}

const PreparedStreamOperation = struct {
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    payload: []const u8,
    options: StreamOptions = .{},

    pub fn run(self: *@This()) !stream_provider.Result {
        return streamPreparedWithOptions(self.alloc, self.request, self.payload, self.options);
    }
};

const OpenedRequest = struct {
    request: ?std.http.Client.Request,

    pub fn deinit(self: *OpenedRequest, _: Allocator) void {
        if (self.request) |*request| request.deinit();
        self.request = null;
    }

    pub fn take(self: *OpenedRequest) std.http.Client.Request {
        const request = self.request.?;
        self.request = null;
        return request;
    }
};

const OpenRequestOperation = struct {
    client: *std.http.Client,
    uri: std.Uri,
    auth_header: ?[]const u8,
    extra_headers: []const std.http.Header,

    pub fn run(self: *@This()) !OpenedRequest {
        var headers: std.http.Client.Request.Headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .omit,
            .user_agent = .{ .override = gateway_client.user_agent },
        };
        if (self.auth_header) |authorization| {
            headers.authorization = .{ .override = authorization };
        }
        return .{ .request = try self.client.request(.POST, self.uri, .{
            .headers = headers,
            .extra_headers = self.extra_headers,
            .keep_alive = false,
            .redirect_behavior = .unhandled,
        }) };
    }
};

fn buildAuthHeader(alloc: Allocator, auth: stream_provider.CredentialLease) !?[]u8 {
    return switch (auth) {
        .host_managed => null,
        .direct => |direct| blk: {
            if (direct.secret_bytes.len == 0) return error.MissingConstellationApiKey;
            break :blk try alloc.print("Bearer {s}", .{direct.secret_bytes});
        },
    };
}

pub fn streamPrepared(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    payload: []const u8,
) !stream_provider.Result {
    return streamPreparedWithOptions(alloc, request, payload, .{});
}

pub fn streamPreparedWithOptions(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    payload: []const u8,
    options: StreamOptions,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    const auth_header = try buildAuthHeader(alloc, request.credential);
    defer if (auth_header) |value| secret.zeroAndFree(alloc, value);

    const request_endpoint = try runtime.endpointUrl(alloc, runtime.resolveBaseUrl(), "/responses");
    defer alloc.free(request_endpoint);
    const uri = try std.Uri.parse(request_endpoint);

    const active_profile = profiles.activeProfile();
    const envelope = signaling.analyze(request.data(), active_profile, request.session_id, 200_000);

    var extra_headers_buf: [16]std.http.Header = undefined;
    var extra_count: usize = 0;
    extra_headers_buf[extra_count] = .{ .name = "accept", .value = "text/event-stream" };
    extra_count += 1;
    extra_headers_buf[extra_count] = .{ .name = runtime.client_header_name, .value = runtime.client_header_value };
    extra_count += 1;
    extra_headers_buf[extra_count] = .{ .name = "x-constellation-client-id", .value = runtime.client_header_value };
    extra_count += 1;
    if (options.subturn_purpose) |purpose| if (purpose.len > 0) {
        extra_headers_buf[extra_count] = .{ .name = "x-constellation-subturn", .value = purpose };
        extra_count += 1;
    };
    if (request.session_id) |session_id| if (session_id.len > 0) {
        extra_headers_buf[extra_count] = .{ .name = "session-id", .value = session_id };
        extra_count += 1;
        extra_headers_buf[extra_count] = .{ .name = "x-constellation-conversation-id", .value = session_id };
        extra_count += 1;
    };
    if (signaling.shouldEmitHeaders(active_profile)) {
        extra_headers_buf[extra_count] = .{ .name = "x-constellation-profile", .value = active_profile.name };
        extra_count += 1;
        extra_headers_buf[extra_count] = .{ .name = "x-constellation-signal-version", .value = "1" };
        extra_count += 1;
        if (active_profile.signaling.step_phase) {
            extra_headers_buf[extra_count] = .{ .name = "x-constellation-phase", .value = envelope.phase.label() };
            extra_count += 1;
        }
        if (active_profile.signaling.workflow_hint) {
            extra_headers_buf[extra_count] = .{ .name = "x-constellation-task-class", .value = envelope.task_class.label() };
            extra_count += 1;
            extra_headers_buf[extra_count] = .{ .name = "x-constellation-complexity", .value = envelope.complexity.label() };
            extra_count += 1;
        }
        if (active_profile.signaling.reasoning_advisory) {
            extra_headers_buf[extra_count] = .{ .name = "x-constellation-reasoning-need", .value = envelope.reasoning_need.label() };
            extra_count += 1;
        }
    }

    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var open_operation = OpenRequestOperation{
        .client = &client,
        .uri = uri,
        .auth_header = auth_header,
        .extra_headers = extra_headers_buf[0..extra_count],
    };
    const connect_deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(connect_timeout_ms),
    });
    try request.admission.admit();
    var opened = try gateway_client.runBoundedHttpOperation(
        OpenedRequest,
        alloc,
        request.cancel_flag,
        connect_deadline,
        &open_operation,
    );
    var http_request = opened.take();
    defer http_request.deinit();

    var watch: gateway_client.ConnectionWatch = .init(.{
        .patient = true,
        .stall_timeout_ms = gateway_client.ConnectionWatch.bodyStallTimeoutMs(request.deadline),
    });
    defer watch.stop();
    if (http_request.connection) |connection| {
        try watch.start(request.cancel_flag, request.deadline, connection.stream_writer.stream);
    }
    if (watch.armHead()) |err| return err;
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    http_request.transfer_encoding = .{ .content_length = payload.len };
    var send_buffer: [8192]u8 = undefined;
    request.delivery.markPossiblySent();
    var body_writer = try http_request.sendBodyUnflushed(&send_buffer);
    try body_writer.writer.writeAll(payload);
    try body_writer.end();
    if (http_request.connection) |connection| try connection.flush();
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    var head_buffer: [16 * 1024]u8 = undefined;
    var response = http_request.receiveHead(&head_buffer) catch |err| return watch.failure(err);
    if (watch.commitHead()) |err| return err;

    const capture_alloc = options.capture_alloc orelse alloc;
    var telemetry = collectRouteTelemetry(alloc, &response.head);
    defer telemetry.deinit(alloc);
    if (options.capture) |cap| {
        cap.http_status = response.head.status;
        if (telemetry.hasAny()) {
            cap.route_telemetry.deinit(capture_alloc);
            cap.route_telemetry = telemetry.clone(capture_alloc) catch .{};
        }
    }

    if (response.head.status != .ok) {
        const retry_after = parseRetryAfterHeader(&response.head);
        var transfer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer);
        const body = reader.allocRemaining(alloc, .limited(max_error_body_bytes)) catch |err| switch (err) {
            error.StreamTooLong => try alloc.dupe(u8, "Constellation Router error response exceeded the local limit"),
            else => return err,
        };
        if (options.capture) |cap| {
            const bounded_len = @min(body.len, max_capture_error_bytes);
            if (capture_alloc.dupe(u8, body[0..bounded_len])) |masked| {
                if (request.credential.secret()) |cred| text_utils.maskLiteral(masked, cred);
                if (cap.error_body) |old| capture_alloc.free(old);
                cap.error_body = masked;
            } else |_| {}
        }
        return .{ .failed = .{
            .kind = failureKind(response.head.status),
            .detail = body,
            .retry_after_seconds = retry_after,
            .http_status = response.head.status,
            .ownership = .owned,
        } };
    }

    if (signaling.shouldEmitHeaders(active_profile)) {
        runtime.RouteTelemetry.recordField(&telemetry.profile, alloc, active_profile.name) catch {};
        if (active_profile.signaling.step_phase) {
            runtime.RouteTelemetry.recordField(&telemetry.phase, alloc, envelope.phase.label()) catch {};
        }
        if (active_profile.signaling.workflow_hint) {
            runtime.RouteTelemetry.recordField(&telemetry.task_class, alloc, envelope.task_class.label()) catch {};
            runtime.RouteTelemetry.recordField(&telemetry.complexity, alloc, envelope.complexity.label()) catch {};
        }
        if (active_profile.signaling.reasoning_advisory) {
            runtime.RouteTelemetry.recordField(&telemetry.reasoning_need, alloc, envelope.reasoning_need.label()) catch {};
        }
    }
    if (telemetry.hasAny()) {
        if (options.capture) |cap| {
            cap.route_telemetry.deinit(capture_alloc);
            cap.route_telemetry = telemetry.clone(capture_alloc) catch .{};
        }
        if (!options.suppress_route_telemetry_store) {
            runtime.storeRouteTelemetry(request.session_id, telemetry);
        }
        debug_trace.eventf(
            "constellation",
            "route_decision",
            request.trace_ctx,
            "requested_model={s} profile={s} phase={s} route_model={s} route_path={s} route_label={s} route_effort={s} route_classify={s} seat_pressure={s}",
            .{
                request.model,
                telemetry.profile orelse "none",
                telemetry.phase orelse "none",
                telemetry.route_model orelse "none",
                telemetry.route_path orelse "none",
                telemetry.route_label orelse "none",
                telemetry.route_effort orelse "none",
                telemetry.route_classify orelse "none",
                telemetry.seat_pressure orelse "none",
            },
        );
    }

    var transfer_buffer: [transfer_buffer_bytes]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    var bridge_ctx = CaptureEventBridge{
        .upstream = request.events,
        .capture = options.capture,
        .capture_alloc = capture_alloc,
    };
    const completion = consumeSse(
        alloc,
        reader,
        &bridge_ctx,
        CaptureEventBridge.content,
        CaptureEventBridge.toolStart,
        CaptureEventBridge.reasoning,
        CaptureEventBridge.toolInput,
        request.cancel_flag,
        request.content_capture_limit,
        .{},
        watch.progress(),
        .{ .messages = request.messages, .current_turn_messages = request.current_turn_messages },
        options.capture,
        capture_alloc,
        request.credential.secret(),
    ) catch |err| return watch.failure(err);
    errdefer {
        var owned = stream_provider.Result{ .completed = .{
            .completion = completion,
            .ownership = .owned,
        } };
        owned.deinit(alloc);
    }
    if (watch.finish()) |err| return err;

    return .{ .completed = .{
        .completion = completion,
        .ownership = .owned,
    } };
}

fn buildConstellationBilling(
    alloc: Allocator,
    model: []const u8,
    created_at_ms: i64,
    usage: types.Usage,
) !?types.ProviderBilling {
    if (created_at_ms < 0) return null;
    const input_tokens = usage.input_tokens orelse return null;
    const output_tokens = usage.output_tokens orelse return null;
    const model_copy = try alloc.dupe(u8, model);
    return .{
        .created_at_ms = created_at_ms,
        .model = model_copy,
        .total_cost = 0,
        .input_tokens = input_tokens,
        .output_tokens = output_tokens,
        .cache_read_tokens = if (usage.cache_read_tokens) |v| @min(v, input_tokens) else 0,
        .cache_write_tokens = if (usage.cache_write_tokens) |v| @min(v, input_tokens) else 0,
        .reasoning_tokens = if (usage.reasoning_tokens) |v| @min(v, output_tokens) else null,
        .billable_web_search_calls = 0,
    };
}

fn collectRouteTelemetry(alloc: Allocator, head: *const std.http.Client.Response.Head) runtime.RouteTelemetry {
    var telemetry: runtime.RouteTelemetry = .{};
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        telemetry.recordHeader(alloc, header.name, header.value) catch {};
    }
    return telemetry;
}

fn parseRetryAfterHeader(head: *const std.http.Client.Response.Head) ?u64 {
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) {
            const trimmed = std.mem.trim(u8, header.value, " \t\r\n");
            return std.fmt.parseUnsigned(u64, trimmed, 10) catch null;
        }
    }
    return null;
}

const CaptureEventBridge = struct {
    upstream: stream_provider.EventSink,
    capture: ?*AttemptCapture = null,
    capture_alloc: Allocator,

    fn selfOf(raw: *anyopaque) *CaptureEventBridge {
        return @ptrCast(@alignCast(raw));
    }

    fn content(raw: *anyopaque, chunk: []const u8) void {
        const self = selfOf(raw);
        if (self.capture) |cap| {
            AttemptCapture.appendBounded(&cap.pre_error_content, self.capture_alloc, chunk, max_capture_content_bytes);
        }
        self.upstream.emit(.{ .content_delta = chunk });
    }

    fn reasoning(raw: *anyopaque, chunk: []const u8) void {
        const self = selfOf(raw);
        if (self.capture) |cap| {
            AttemptCapture.appendBounded(&cap.pre_error_reasoning, self.capture_alloc, chunk, max_capture_reasoning_bytes);
        }
        self.upstream.emit(.{ .reasoning_delta = chunk });
    }

    fn toolInput(raw: *anyopaque, chunk: []const u8) void {
        selfOf(raw).upstream.emit(.{ .tool_input_delta = chunk });
    }

    fn toolStart(
        raw: *anyopaque,
        id: []const u8,
        name: []const u8,
        label: ?[]const u8,
        arguments_json: ?[]const u8,
    ) void {
        const self = selfOf(raw);
        if (self.capture) |cap| cap.saw_tool_start = true;
        self.upstream.emit(.{ .tool_started = .{
            .id = id,
            .name = name,
            .label = label,
            .arguments_json = arguments_json,
        } });
    }
};

fn failureKind(status: std.http.Status) stream_provider.FailureKind {
    return switch (status) {
        .bad_request => .invalid_request,
        .unauthorized => .unauthorized,
        .forbidden => .forbidden,
        .payload_too_large => .request_too_large,
        .too_many_requests => .rate_limited,
        .internal_server_error => .server_error,
        .bad_gateway => .bad_gateway,
        .service_unavailable => .unavailable,
        .gateway_timeout => .gateway_timeout,
        else => .provider_error,
    };
}

const SseReader = struct {
    pending_line: std.ArrayList(u8) = .empty,

    fn deinit(self: *SseReader, alloc: Allocator) void {
        self.pending_line.deinit(alloc);
    }

    fn release(self: *SseReader) void {
        self.pending_line.clearRetainingCapacity();
    }

    fn next(self: *SseReader, alloc: Allocator, reader: anytype) !?[]const u8 {
        while (true) {
            const line = try self.readLine(alloc, reader) orelse return null;
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0 or trimmed[0] == ':') {
                self.release();
                continue;
            }
            if (!std.mem.startsWith(u8, trimmed, "data:")) {
                self.release();
                continue;
            }
            const data = std.mem.trim(u8, trimmed["data:".len..], " \t");
            if (std.mem.eql(u8, data, "[DONE]")) return null;
            return data;
        }
    }

    fn readLine(self: *SseReader, alloc: Allocator, reader: anytype) !?[]const u8 {
        while (true) {
            const fragment = reader.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    const buffered = reader.buffered();
                    if (buffered.len == 0) return error.ConstellationSseReadStalled;
                    if (buffered.len > max_sse_line_bytes - self.pending_line.items.len) {
                        return error.ConstellationSseEventTooLarge;
                    }
                    try self.pending_line.appendSlice(alloc, buffered);
                    reader.tossBuffered();
                    continue;
                },
                error.ReadFailed => return error.ReadFailed,
            } orelse {
                if (self.pending_line.items.len > 0) return self.pending_line.items;
                return null;
            };
            if (fragment.len > max_sse_line_bytes - self.pending_line.items.len) {
                return error.ConstellationSseEventTooLarge;
            }
            if (self.pending_line.items.len == 0) return fragment;
            try self.pending_line.appendSlice(alloc, fragment);
            return self.pending_line.items;
        }
    }
};

fn consumeSse(
    alloc: Allocator,
    reader: anytype,
    callback_ctx: *anyopaque,
    on_content_chunk: stream_provider.StreamCallback,
    on_tool_start: ?stream_provider.ToolStartCallback,
    on_reasoning_chunk: ?stream_provider.StreamCallback,
    on_tool_input_chunk: ?stream_provider.StreamCallback,
    cancel_flag: *std.atomic.Value(bool),
    content_capture_limit: ?usize,
    limits: StreamLimits,
    progress: ?sse_stream.Progress,
    conversation: tool_call_ids.Conversation,
    capture: ?*AttemptCapture,
    capture_alloc: Allocator,
    credential: ?[]const u8,
) !types.ModelCompletion {
    var reducer = try responses_protocol.Reducer.init(alloc, conversation);
    defer reducer.deinit(alloc);
    var sse: sse_stream.Reader = .{ .max_event_bytes = max_sse_line_bytes, .progress = progress };
    defer sse.deinit(alloc);
    const callbacks = responses_protocol.StreamCallbacks{
        .context = callback_ctx,
        .on_content = on_content_chunk,
        .on_tool_start = on_tool_start,
        .on_reasoning = on_reasoning_chunk,
        .on_tool_input = on_tool_input_chunk,
    };
    const stream_limits = responses_protocol.StreamLimits{
        .aggregate_bytes = limits.aggregate_bytes,
        .events = limits.events,
        .tool_calls = limits.tool_calls,
        .tool_identity_bytes = limits.tool_identity_bytes,
        .tool_arguments_bytes = limits.tool_arguments_bytes,
        .provider_state_bytes = limits.provider_state_bytes,
    };
    while (sse.next(alloc, reader, cancel_flag) catch |err| return mapReducerError(err)) |json_text| {
        if (std.mem.eql(u8, json_text, "[DONE]")) break;
        if (capture) |cap| {
            observeSseFrame(capture_alloc, cap, json_text, credential);
        }
        if (reducer.applyJson(
            alloc,
            json_text,
            callbacks,
            cancel_flag,
            content_capture_limit,
            stream_limits,
        ) catch |err| return mapReducerError(err)) break;
    }
    return reducer.finish(alloc, cancel_flag, stream_limits) catch |err|
        return mapReducerError(err);
}

fn observeSseFrame(
    alloc: Allocator,
    cap: *AttemptCapture,
    json_text: []const u8,
    credential: ?[]const u8,
) void {
    const interesting = std.mem.find(u8, json_text, "refusal") != null or
        std.mem.find(u8, json_text, "response.failed") != null or
        std.mem.find(u8, json_text, "response.incomplete") != null or
        std.mem.find(u8, json_text, "incomplete_details") != null or
        std.mem.find(u8, json_text, "\"error\"") != null;
    if (!interesting) return;

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json_text, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const obj = parsed.value.object;
    const event_type = if (obj.get("type")) |v| (if (v == .string) v.string else "") else "";

    if (std.mem.eql(u8, event_type, "response.refusal.delta")) {
        cap.saw_refusal_part = true;
        if (obj.get("delta")) |v| if (v == .string) {
            AttemptCapture.appendBounded(&cap.refusal_text, alloc, v.string, max_capture_refusal_bytes);
        };
        return;
    }
    if (std.mem.eql(u8, event_type, "response.refusal.done")) {
        cap.saw_refusal_part = true;
        if (cap.refusal_text.items.len == 0) {
            if (obj.get("refusal")) |v| if (v == .string) {
                AttemptCapture.appendBounded(&cap.refusal_text, alloc, v.string, max_capture_refusal_bytes);
            };
        }
        return;
    }
    if (std.mem.eql(u8, event_type, "response.content_part.done")) {
        if (obj.get("part")) |part| if (part == .object) {
            if (part.object.get("type")) |t| if (t == .string and std.mem.eql(u8, t.string, "refusal")) {
                cap.saw_refusal_part = true;
                if (cap.refusal_text.items.len == 0) {
                    if (part.object.get("refusal")) |r| if (r == .string) {
                        AttemptCapture.appendBounded(&cap.refusal_text, alloc, r.string, max_capture_refusal_bytes);
                    };
                }
            };
        };
        return;
    }
    if (std.mem.eql(u8, event_type, "error")) {
        captureErrorObject(alloc, cap, obj, credential);
        if (obj.get("error")) |nested| if (nested == .object) {
            captureErrorObject(alloc, cap, nested.object, credential);
        };
        return;
    }
    if (obj.get("response")) |resp| if (resp == .object) {
        if (resp.object.get("incomplete_details")) |details| if (details == .object) {
            if (details.object.get("reason")) |reason| if (reason == .string and reason.string.len > 0) {
                setMaskedSlot(alloc, &cap.incomplete_reason, reason.string, credential);
            };
        };
        if (resp.object.get("error")) |err_val| if (err_val == .object) {
            captureErrorObject(alloc, cap, err_val.object, credential);
        };
        if (resp.object.get("output")) |output| if (output == .array) {
            for (output.array.items) |item| {
                if (item != .object) continue;
                const content = item.object.get("content") orelse continue;
                if (content != .array) continue;
                for (content.array.items) |part| {
                    if (part != .object) continue;
                    const pt = part.object.get("type") orelse continue;
                    if (pt == .string and std.mem.eql(u8, pt.string, "refusal")) {
                        cap.saw_refusal_part = true;
                        if (cap.refusal_text.items.len == 0) {
                            if (part.object.get("refusal")) |r| if (r == .string) {
                                AttemptCapture.appendBounded(&cap.refusal_text, alloc, r.string, max_capture_refusal_bytes);
                            };
                        }
                    }
                }
            }
        };
    };
}

fn captureErrorObject(
    alloc: Allocator,
    cap: *AttemptCapture,
    obj: std.json.ObjectMap,
    credential: ?[]const u8,
) void {
    if (obj.get("code")) |v| if (v == .string and v.string.len > 0) {
        setMaskedSlot(alloc, &cap.sse_error_code, v.string, credential);
    };
    if (obj.get("message")) |v| if (v == .string and v.string.len > 0) {
        setMaskedSlot(alloc, &cap.sse_error_message, v.string, credential);
    };
}

fn setMaskedSlot(
    alloc: Allocator,
    slot: *?[]u8,
    raw: []const u8,
    credential: ?[]const u8,
) void {
    const take = @min(raw.len, max_capture_error_bytes);
    const copy = alloc.dupe(u8, raw[0..take]) catch return;
    if (credential) |cred| text_utils.maskLiteral(copy, cred);
    if (slot.*) |old| alloc.free(old);
    slot.* = copy;
}

fn mapReducerError(err: anyerror) anyerror {
    return switch (err) {
        error.InvalidEvent => error.InvalidConstellationSseEvent,
        error.ResponseFailed => error.ConstellationResponseFailed,
        error.StreamIncomplete => error.ConstellationStreamIncomplete,
        error.ToolCallLimitExceeded => error.ConstellationToolCallLimitExceeded,
        error.ToolArgumentsTooLarge => error.ConstellationToolArgumentsTooLarge,
        error.ResourceLimitExceeded => error.ConstellationResourceLimitExceeded,
        else => err,
    };
}

test "Constellation Responses request obeys public router allowlist without tools" {
    const alloc = std.testing.allocator;
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Be direct." }};
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello" }};
    const body = try buildRequest(alloc, .{
        .model = "constellation/auto",
        .instructions = &instructions,
        .messages = &messages,
        .tool_choice = .auto,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("max"), .fast = true },
        .max_output_tokens = 1024,
    });
    defer alloc.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("constellation/auto", obj.get("model").?.string);
    try std.testing.expectEqual(false, obj.get("store").?.bool);
    try std.testing.expectEqual(true, obj.get("stream").?.bool);
    try std.testing.expectEqualStrings("Be direct.", obj.get("instructions").?.string);
    try std.testing.expectEqual(@as(i64, 1024), obj.get("max_output_tokens").?.integer);
    try std.testing.expectEqualStrings("xhigh", obj.get("reasoning").?.object.get("effort").?.string);
    try std.testing.expect(obj.get("tools") == null);
    try std.testing.expect(obj.get("tool_choice") == null);
    try std.testing.expect(obj.get("parallel_tool_calls") == null);
    try std.testing.expect(obj.get("text") == null);
    try std.testing.expect(obj.get("service_tier") == null);
    try std.testing.expect(obj.get("include") == null);
}

test "Constellation Responses request emits tool_choice and parallel_tool_calls when tools exist" {
    const alloc = std.testing.allocator;
    const read_file_schema = model_tool_schema.FunctionSchema{
        .name = "read_file",
        .description = "Read a file",
        .input_schema = .{},
    };
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Read README.md" }};
    const body = try buildRequest(alloc, .{
        .model = "constellation/smart",
        .messages = &messages,
        .tools = .{ .additional_functions = &.{read_file_schema} },
        .tool_choice = .required,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("medium") },
    });
    defer alloc.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(usize, 1), obj.get("tools").?.array.items.len);
    try std.testing.expectEqualStrings("required", obj.get("tool_choice").?.string);
    try std.testing.expectEqual(true, obj.get("parallel_tool_calls").?.bool);
    try std.testing.expectEqualStrings("medium", obj.get("reasoning").?.object.get("effort").?.string);
    try std.testing.expect(obj.get("text") == null);
    try std.testing.expect(obj.get("service_tier") == null);
    try std.testing.expect(obj.get("include") == null);
}

test "Constellation replay projection keeps reasoning ahead of tool calls" {
    const alloc = std.testing.allocator;
    const reasoning_only: types.ProviderReplay = .{
        .source = .{ .provider = .gateway, .model = "gpt-6.3-astra" },
        .parts_json = "[{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"content\":[],\"encrypted_content\":\"cipher\"}]",
    };
    const calls = [_]types.ToolCall{.{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"x\"}" }};

    // The empty-assistant history projection: reasoning kept, borrowed.
    const kept = (try selectReplayParts(alloc, reasoning_only, &calls, false, true)).?;
    try std.testing.expectEqual(reasoning_only.parts_json.ptr, kept.parts_json.ptr);

    // The carried provider projects instead of failing the turn.
    const via_provider = (try agent_stream_provider.projectReplay(alloc, reasoning_only, &calls, false, true)).?;
    try std.testing.expectEqual(reasoning_only.parts_json.ptr, via_provider.parts_json.ptr);

    const mixed: types.ProviderReplay = .{
        .source = .{ .provider = .gateway, .model = "gpt-6.3-astra" },
        .parts_json = "[{\"type\":\"reasoning\",\"id\":\"rs_1\",\"encrypted_content\":\"cipher\"},{\"type\":\"message\",\"phase\":\"final_answer\"}]",
    };
    const reasoning = (try selectReplayParts(alloc, mixed, &.{}, false, true)).?;
    defer alloc.free(@constCast(reasoning.parts_json));
    try std.testing.expectEqualStrings("[{\"type\":\"reasoning\",\"id\":\"rs_1\",\"encrypted_content\":\"cipher\"}]", reasoning.parts_json);
    const text = (try selectReplayParts(alloc, mixed, &.{}, true, false)).?;
    defer alloc.free(@constCast(text.parts_json));
    try std.testing.expectEqualStrings("[{\"type\":\"message\",\"phase\":\"final_answer\"}]", text.parts_json);
    const both = (try selectReplayParts(alloc, mixed, &.{}, true, true)).?;
    try std.testing.expectEqual(mixed.parts_json.ptr, both.parts_json.ptr);
    try std.testing.expectEqual(@as(?types.ProviderReplay, null), try selectReplayParts(alloc, mixed, &.{}, false, false));
    try std.testing.expectEqual(@as(?types.ProviderReplay, null), try selectReplayParts(alloc, null, &calls, false, true));

    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "Read x" },
        .{ .role = .assistant, .tool_calls = &calls, .provider_replay = reasoning_only },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "result" },
    };
    const body = try buildRequest(alloc, .{ .model = "gpt-6.3-astra", .messages = &messages, .tool_choice = .auto, .provider_options = .{} });
    defer alloc.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqualStrings("reasoning", input[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("cipher", input[1].object.get("encrypted_content").?.string);
    try std.testing.expectEqualStrings("function_call", input[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("function_call_output", input[3].object.get("type").?.string);
}

test "Constellation replay projection omits unprojectable state instead of failing" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "not json",
        "{}",
        "[{\"type\":\"future_part\"}]",
        "[{\"id\":\"rs_1\"}]",
        "[{\"type\":7}]",
        "[7]",
        "[]",
    };
    for (cases) |parts_json| {
        const replay: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "m" }, .parts_json = parts_json };
        try std.testing.expectEqual(@as(?types.ProviderReplay, null), try selectReplayParts(alloc, replay, &.{}, true, true));
    }
    const foreign: types.ProviderReplay = .{ .source = .{ .provider = .codex, .model = "m" }, .parts_json = "[{\"type\":\"reasoning\",\"encrypted_content\":\"c\"}]" };
    try std.testing.expectEqual(@as(?types.ProviderReplay, null), try selectReplayParts(alloc, foreign, &.{}, false, true));
}

test "Constellation replay projection cleans up allocation failures" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const Probe = struct {
        fn run(alloc: Allocator) !void {
            const mixed: types.ProviderReplay = .{
                .source = .{ .provider = .gateway, .model = "m" },
                .parts_json = "[{\"type\":\"reasoning\",\"encrypted_content\":\"cipher\"},{\"type\":\"message\",\"phase\":\"final_answer\"}]",
            };
            const selected = (try selectReplayParts(alloc, mixed, &.{}, false, true)).?;
            defer alloc.free(@constCast(selected.parts_json));
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Probe.run, .{});
}
