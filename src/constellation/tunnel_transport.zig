const std = @import("std");
const io_mod = @import("../core/shared/io.zig");
const secret = @import("../core/auth/secret.zig");
const gateway_client = @import("../gateway/client.zig");
const runtime = @import("runtime.zig");

// Raw tunnel transport: POST /responses with the tunnel envelope from
// docs/cxn/RAW-TUNNEL-MODE.md section 8, and reduction of the additive
// constellation.* SSE events. No instructions, tools, or signaling are
// ever serialized here (D4: the vendor runtime owns prompt and tools).

const Allocator = std.mem.Allocator;

pub const max_handoff_transcript_bytes: usize = 128 * 1024;
const max_line_bytes: usize = 1 << 20;
const max_aggregate_bytes: usize = 64 << 20;
const connect_timeout_ms: i64 = 30_000;

pub const Handoff = enum {
    resumed,
    transcript,
    fresh,

    pub fn label(self: Handoff) []const u8 {
        return switch (self) {
            .resumed => "resume",
            .transcript => "transcript",
            .fresh => "fresh",
        };
    }
};

pub const CheckpointAnswer = struct {
    checkpoint_id: []const u8,
    kind: enum { permission, question },
    decision: ?[]const u8 = null, // permission: "allow" | "deny"
    answer: ?[]const u8 = null, // question free text
    selected: ?[]const []const u8 = null, // question option ids
};

pub const TurnRequest = struct {
    model: []const u8,
    runtime_id: []const u8,
    tunnel_session_id: []const u8,
    client_turn_id: []const u8,
    /// Null only when checkpoint_answer is set.
    user_text: ?[]const u8 = null,
    handoff: Handoff = .resumed,
    handoff_transcript: ?[]const u8 = null,
    checkpoint_answer: ?CheckpointAnswer = null,
    reasoning_effort: ?[]const u8 = null,
    /// Delivers the request, waits at most this long for the response head,
    /// then disconnects. Disconnecting ends the native turn.
    hang_up_after_ms: ?i64 = null,
};

pub fn buildTurnBody(alloc: Allocator, req: TurnRequest) ![]u8 {
    if (req.handoff == .transcript) {
        const text = req.handoff_transcript orelse return error.InvalidTunnelRequest;
        if (text.len > max_handoff_transcript_bytes) return error.InvalidTunnelRequest;
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"model\":");
    try std.json.Stringify.value(req.model, .{}, w);
    try w.writeAll(",\"store\":false,\"stream\":true,\"input\":[");
    if (req.checkpoint_answer) |answer| {
        _ = answer;
    } else {
        const text = req.user_text orelse return error.InvalidTunnelRequest;
        if (req.handoff == .transcript) {
            try w.writeAll("{\"role\":\"user\",\"handoff_transcript\":");
            try std.json.Stringify.value(req.handoff_transcript.?, .{}, w);
            try w.writeAll("},");
        }
        try w.writeAll("{\"role\":\"user\",\"content\":");
        try std.json.Stringify.value(text, .{}, w);
        try w.writeAll("}");
    }
    try w.writeAll("],\"constellation\":{\"mode\":\"raw_tunnel\",\"runtime\":");
    try std.json.Stringify.value(req.runtime_id, .{}, w);
    try w.writeAll(",\"tunnel_session_id\":");
    try std.json.Stringify.value(req.tunnel_session_id, .{}, w);
    try w.writeAll(",\"client_turn_id\":");
    try std.json.Stringify.value(req.client_turn_id, .{}, w);
    try w.writeAll(",\"handoff\":");
    try std.json.Stringify.value(req.handoff.label(), .{}, w);
    if (req.checkpoint_answer) |answer| {
        try w.writeAll(",\"checkpoint_answer\":{\"checkpoint_id\":");
        try std.json.Stringify.value(answer.checkpoint_id, .{}, w);
        try w.writeAll(",\"kind\":");
        try std.json.Stringify.value(@tagName(answer.kind), .{}, w);
        if (answer.decision) |decision| {
            try w.writeAll(",\"decision\":");
            try std.json.Stringify.value(decision, .{}, w);
        }
        if (answer.answer) |text| {
            try w.writeAll(",\"answer\":");
            try std.json.Stringify.value(text, .{}, w);
        }
        if (answer.selected) |selected| {
            try w.writeAll(",\"selected\":[");
            for (selected, 0..) |id, i| {
                if (i > 0) try w.writeByte(',');
                try std.json.Stringify.value(id, .{}, w);
            }
            try w.writeAll("]");
        }
        try w.writeAll("}");
    }
    try w.writeAll("}");
    if (req.reasoning_effort) |effort| {
        if (effort.len > 0 and !std.mem.eql(u8, effort, "auto")) {
            try w.writeAll(",\"reasoning\":{\"effort\":");
            try std.json.Stringify.value(effort, .{}, w);
            try w.writeAll("}");
        }
    }
    try w.writeAll("}");
    return out.toOwnedSlice();
}

/// One parsed `constellation.*` SSE event. All slices borrow `data`
/// and stay valid only for the duration of the callback.
pub const TunnelEvent = struct {
    name: []const u8,
    data: []const u8,
    // Common fields, extracted when present.
    runtime_session_id: ?[]const u8 = null,
    // notice
    notice_kind: ?[]const u8 = null,
    queue_position: ?i64 = null,
    text: ?[]const u8 = null,
    delta: ?[]const u8 = null,
    // tool activity
    tool_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
    tool_kind: ?[]const u8 = null,
    tool_summary: ?[]const u8 = null,
    tool_status: ?[]const u8 = null,
    tool_stream: ?[]const u8 = null,
    parent_tool_id: ?[]const u8 = null,
    // checkpoint
    checkpoint_id: ?[]const u8 = null,
    checkpoint_kind: ?[]const u8 = null,
    permission_tool_name: ?[]const u8 = null,
    permission_summary: ?[]const u8 = null,
    permission_targets: []const std.json.Value = &.{},
    question_prompt: ?[]const u8 = null,
    /// Null when the question takes free text.
    question_options: ?[]const std.json.Value = null,
    // completed / failed
    binding_state: ?[]const u8 = null,
    error_code: ?[]const u8 = null,
    error_message: ?[]const u8 = null,
    error_retryable: bool = false,
};

fn strField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn objField(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = obj.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

fn arrayField(obj: std.json.ObjectMap, key: []const u8) ?[]const std.json.Value {
    const v = obj.get(key) orelse return null;
    return if (v == .array) v.array.items else null;
}

/// Parses one event and invokes `cb` while every borrowed slice is
/// alive. Slices may point into `data` or into parser-owned copies;
/// both outlive the call. The callback must not retain slices.
pub fn dispatchEvent(
    alloc: Allocator,
    name: []const u8,
    data: []const u8,
    ctx: *anyopaque,
    cb: *const fn (*anyopaque, TunnelEvent) anyerror!void,
) !void {
    var ev: TunnelEvent = .{ .name = name, .data = data };
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch {
        try cb(ctx, ev);
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        try cb(ctx, ev);
        return;
    }
    const root = parsed.value.object;
    ev.runtime_session_id = strField(root, "runtime_session_id");
    ev.text = strField(root, "text");
    ev.delta = strField(root, "delta");
    ev.notice_kind = strField(root, "kind");
    if (objField(root, "notice")) |notice| ev.notice_kind = strField(notice, "kind") orelse ev.notice_kind;
    if (root.get("position")) |position| {
        if (position == .integer) ev.queue_position = position.integer;
    }
    if (objField(root, "tool")) |tool| {
        ev.tool_id = strField(tool, "id");
        ev.tool_name = strField(tool, "name");
        ev.tool_kind = strField(tool, "kind");
        ev.tool_summary = strField(tool, "summary");
        ev.parent_tool_id = strField(tool, "parent_tool_id");
    }
    if (objField(root, "subagent")) |sub| {
        ev.tool_id = ev.tool_id orelse strField(sub, "id");
        ev.tool_name = strField(sub, "label");
        ev.tool_kind = "subagent";
        ev.parent_tool_id = strField(sub, "parent_tool_id");
    }
    ev.tool_id = ev.tool_id orelse strField(root, "tool_id") orelse strField(root, "subagent_id");
    ev.tool_status = strField(root, "status");
    ev.tool_summary = ev.tool_summary orelse strField(root, "summary");
    ev.tool_stream = strField(root, "stream");
    if (objField(root, "permission")) |perm| {
        ev.checkpoint_id = strField(perm, "id");
        ev.permission_tool_name = strField(perm, "tool_name");
        ev.permission_summary = strField(perm, "summary");
        ev.permission_targets = arrayField(perm, "targets") orelse &.{};
    }
    if (objField(root, "question")) |question| {
        ev.checkpoint_id = strField(question, "id");
        ev.question_prompt = strField(question, "prompt");
        ev.question_options = arrayField(question, "options");
    }
    if (objField(root, "checkpoint")) |checkpoint| {
        ev.checkpoint_id = strField(checkpoint, "id");
        ev.checkpoint_kind = strField(checkpoint, "kind");
    }
    ev.binding_state = strField(root, "binding_state");
    if (objField(root, "error")) |err_obj| {
        ev.error_code = strField(err_obj, "code");
        ev.error_message = strField(err_obj, "message");
        if (err_obj.get("retryable")) |r| ev.error_retryable = r == .bool and r.bool;
    }
    try cb(ctx, ev);
}

pub const EventCallback = *const fn (*anyopaque, TunnelEvent) anyerror!void;

/// Reduces one SSE body stream. `reader` is anytype with
/// `takeDelimiter('\n')`, `buffered()`, and `tossBuffered()` like
/// `std.http.Client.Response.Reader`. Dispatches each complete
/// `event:`/`data:` frame; `[DONE]` and blank lines end frames.
/// Returns error.Cancelled when the flag flips between reads.
pub fn reduceSse(
    alloc: Allocator,
    reader: anytype,
    ctx: *anyopaque,
    cb: EventCallback,
    cancel_flag: *std.atomic.Value(bool),
) !void {
    var pending_line: std.ArrayList(u8) = .empty;
    defer pending_line.deinit(alloc);
    var event_name: std.ArrayList(u8) = .empty;
    defer event_name.deinit(alloc);
    var data_buf: std.ArrayList(u8) = .empty;
    defer data_buf.deinit(alloc);
    var aggregate: usize = 0;

    while (true) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        const line = readLine(alloc, reader, &pending_line) catch |err| switch (err) {
            error.StreamTooLong => continue,
            else => return err,
        } orelse break;
        aggregate += line.len;
        if (aggregate > max_aggregate_bytes) return error.TunnelStreamTooLarge;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) {
            if (data_buf.items.len > 0) {
                const payload = std.mem.trim(u8, data_buf.items, " \t");
                if (std.mem.eql(u8, payload, "[DONE]")) return;
                const name_copy = event_name.items;
                try dispatchEvent(alloc, name_copy, payload, ctx, cb);
                data_buf.clearRetainingCapacity();
                event_name.clearRetainingCapacity();
            }
            continue;
        }
        if (trimmed[0] == ':') continue;
        if (std.mem.startsWith(u8, trimmed, "event:")) {
            event_name.clearRetainingCapacity();
            try event_name.appendSlice(alloc, std.mem.trim(u8, trimmed["event:".len..], " \t"));
        } else if (std.mem.startsWith(u8, trimmed, "data:")) {
            if (data_buf.items.len > 0) try data_buf.append(alloc, '\n');
            try data_buf.appendSlice(alloc, std.mem.trim(u8, trimmed["data:".len..], " \t"));
            if (data_buf.items.len > max_line_bytes) return error.TunnelStreamTooLarge;
        }
    }
    if (data_buf.items.len > 0) {
        const payload = std.mem.trim(u8, data_buf.items, " \t");
        if (!std.mem.eql(u8, payload, "[DONE]")) {
            try dispatchEvent(alloc, event_name.items, payload, ctx, cb);
        }
    }
}

fn readLine(alloc: Allocator, reader: anytype, pending: *std.ArrayList(u8)) !?[]const u8 {
    while (true) {
        const fragment = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                const buffered = reader.buffered();
                if (buffered.len == 0) return error.StreamTooLong;
                if (buffered.len > max_line_bytes - pending.items.len) return error.TunnelStreamTooLarge;
                try pending.appendSlice(alloc, buffered);
                reader.tossBuffered();
                continue;
            },
            error.ReadFailed => return error.ReadFailed,
        } orelse {
            if (pending.items.len > 0) {
                const out = pending.items;
                pending.items = pending.items[0..0];
                return out;
            }
            return null;
        };
        if (fragment.len > max_line_bytes - pending.items.len) return error.TunnelStreamTooLarge;
        if (pending.items.len == 0) return fragment;
        try pending.appendSlice(alloc, fragment);
        const out = pending.items;
        pending.items = pending.items[0..0];
        return out;
    }
}

pub const StreamOutcome = struct {
    http_status: ?std.http.Status = null,
    error_code: ?[]u8 = null,
    error_message: ?[]u8 = null,

    pub fn deinit(self: *StreamOutcome, alloc: Allocator) void {
        if (self.error_code) |v| alloc.free(v);
        if (self.error_message) |v| alloc.free(v);
        self.* = .{};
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
    /// Borrowed for the request's whole life: std.http.Client keeps
    /// the slice and writes the head later, in sendBodyUnflushed.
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

fn buildAuthHeader(alloc: Allocator) !?[]u8 {
    if (try runtime.resolveApiKeyAlloc(alloc)) |key| {
        errdefer secret.zeroAndFree(alloc, key);
        const header = try alloc.print("Bearer {s}", .{key});
        secret.zeroAndFree(alloc, key);
        return header;
    }
    const mode = io_mod.getenv("FX_AUTH_MODE") orelse "";
    if (std.mem.eql(u8, mode, "host-managed")) return null;
    return error.MissingConstellationApiKey;
}

/// Streams one tunnel turn (or checkpoint answer). Mutates `outcome`
/// with HTTP/error details; events go to `cb`. Caller frees outcome
/// strings with `outcome.deinit`.
pub fn streamTurn(
    alloc: Allocator,
    req: TurnRequest,
    cancel_flag: *std.atomic.Value(bool),
    ctx: *anyopaque,
    cb: EventCallback,
    outcome: *StreamOutcome,
) !void {
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    const payload = try buildTurnBody(alloc, req);
    defer alloc.free(payload);

    const auth_header = try buildAuthHeader(alloc);
    defer if (auth_header) |value| secret.zeroAndFree(alloc, value);

    const endpoint = try runtime.endpointUrl(alloc, runtime.resolveBaseUrl(), "/responses");
    defer alloc.free(endpoint);
    const uri = try std.Uri.parse(endpoint);

    // Lives in this frame until the request is sent and read.
    const extra_headers = [_]std.http.Header{
        .{ .name = "accept", .value = "text/event-stream" },
        .{ .name = runtime.client_header_name, .value = runtime.client_header_value },
        .{ .name = "x-constellation-tunnel", .value = req.runtime_id },
    };
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var open_operation = OpenRequestOperation{
        .client = &client,
        .uri = uri,
        .auth_header = auth_header,
        .extra_headers = &extra_headers,
    };
    const connect_deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(@min(connect_timeout_ms, req.hang_up_after_ms orelse connect_timeout_ms)),
    });
    var opened = try gateway_client.runBoundedHttpOperation(
        OpenedRequest,
        alloc,
        cancel_flag,
        connect_deadline,
        &open_operation,
    );
    var http_request = opened.take();
    defer http_request.deinit();

    // Closes the socket on cancellation, so a turn that is queued or running
    // a silent tool can be cancelled. Silence itself never fails a turn.
    const deadline: ?std.Io.Clock.Timestamp = if (req.hang_up_after_ms) |ms| .fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(ms),
    }) else null;
    var watch: gateway_client.ConnectionWatch = .init(.{
        .patient = true,
        .stall_timeout_ms = std.math.maxInt(i64),
    });
    defer watch.stop();
    if (http_request.connection) |connection| {
        try watch.start(cancel_flag, deadline, connection.stream_writer.stream);
    }
    if (watch.armHead()) |err| return err;

    http_request.transfer_encoding = .{ .content_length = payload.len };
    var send_buffer: [8192]u8 = undefined;
    // A cancel closes the socket, which fails the write it interrupts.
    var body_writer = http_request.sendBodyUnflushed(&send_buffer) catch |err| return watch.failure(err);
    body_writer.writer.writeAll(payload) catch |err| return watch.failure(err);
    body_writer.end() catch |err| return watch.failure(err);
    if (http_request.connection) |connection| connection.flush() catch |err| return watch.failure(err);
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    var head_buffer: [16 * 1024]u8 = undefined;
    var response = http_request.receiveHead(&head_buffer) catch |err| return watch.failure(err);
    if (watch.commitHead()) |err| return err;
    outcome.http_status = response.head.status;
    if (req.hang_up_after_ms != null) return;
    var transfer: [64 * 1024]u8 = undefined;
    const reader = response.reader(&transfer);

    if (response.head.status != .ok) {
        const body = reader.allocRemaining(alloc, .limited(1 << 20)) catch |err| switch (err) {
            error.StreamTooLong => try alloc.dupe(u8, "Constellation Router error response exceeded the local limit"),
            else => return watch.failure(err),
        };
        defer alloc.free(body);
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch null;
        defer if (parsed) |*p| p.deinit();
        if (parsed) |p| {
            if (p.value == .object) {
                if (objField(p.value.object, "error")) |err_obj| {
                    if (strField(err_obj, "code")) |code| outcome.error_code = try alloc.dupe(u8, code);
                    if (strField(err_obj, "message")) |message| outcome.error_message = try alloc.dupe(u8, message);
                    if (err_obj.contains("checkpoint")) {
                        // `checkpoint_outstanding` carries the open prompt in
                        // the same shape as the events that first showed it.
                        const detail = try std.json.Stringify.valueAlloc(alloc, p.value.object.get("error").?, .{});
                        defer alloc.free(detail);
                        if (err_obj.contains("permission")) try dispatchEvent(alloc, "constellation.permission_request", detail, ctx, cb);
                        if (err_obj.contains("question")) try dispatchEvent(alloc, "constellation.user_question", detail, ctx, cb);
                        try dispatchEvent(alloc, "constellation.checkpoint", detail, ctx, cb);
                    }
                }
            }
        }
        outcome.error_code = outcome.error_code orelse try alloc.dupe(u8, "http_error");
        outcome.error_message = outcome.error_message orelse try alloc.dupe(u8, "Constellation Router returned an error");
        return;
    }

    reduceSse(alloc, reader, ctx, cb, cancel_flag) catch |err| return watch.failure(err);
}

test "buildTurnBody never serializes instructions or tools" {
    const alloc = std.testing.allocator;
    const body = try buildTurnBody(alloc, .{
        .model = "anthropic/claude-opus-5-6",
        .runtime_id = "claude-code",
        .tunnel_session_id = "ts-1",
        .client_turn_id = "ct-1",
        .user_text = "hello \"world\"",
    });
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"instructions\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"mode\":\"raw_tunnel\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "hello") != null);
}

test "buildTurnBody checkpoint answer has empty input" {
    const alloc = std.testing.allocator;
    const body = try buildTurnBody(alloc, .{
        .model = "anthropic/claude-opus-5-6",
        .runtime_id = "claude-code",
        .tunnel_session_id = "ts-1",
        .client_turn_id = "ct-1",
        .checkpoint_answer = .{
            .checkpoint_id = "cp-1",
            .kind = .permission,
            .decision = "allow",
        },
    });
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"input\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"checkpoint_id\":\"cp-1\"") != null);
}

test "dispatchEvent extracts common and tool fields" {
    const alloc = std.testing.allocator;
    const Data = struct {
        var seen_id: [16]u8 = undefined;
        var seen_id_len: usize = 0;
        var seen_delta: [16]u8 = undefined;
        var seen_delta_len: usize = 0;
        fn copyInto(dst: *[16]u8, len: *usize, src: []const u8) void {
            const n = @min(src.len, 16);
            @memcpy(dst[0..n], src[0..n]);
            len.* = n;
        }
        fn cb(_: *anyopaque, ev: TunnelEvent) anyerror!void {
            copyInto(&seen_id, &seen_id_len, ev.tool_id orelse "");
            copyInto(&seen_delta, &seen_delta_len, ev.delta orelse "");
        }
    };
    var dummy: u8 = 0;
    try dispatchEvent(
        alloc,
        "constellation.tool_output",
        "{\"seq\":3,\"tool_id\":\"t1\",\"delta\":\"out\",\"stream\":\"stdout\"}",
        &dummy,
        Data.cb,
    );
    try std.testing.expectEqualStrings("t1", Data.seen_id[0..Data.seen_id_len]);
    try std.testing.expectEqualStrings("out", Data.seen_delta[0..Data.seen_delta_len]);
}
