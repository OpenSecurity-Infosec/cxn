//! Event capture, staged initial streaming, and normalized raw attempt evidence.
//!
//! Ensures failed/refused attempts never leak partial refusal text into the chat
//! thread when staging/buffering is enabled, while keeping normal non-refusal
//! responses snappy.

const std = @import("std");
const stream_provider = @import("../../core/agent/stream_provider.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const types = @import("../../core/shared/types.zig");
const transport = @import("../transport.zig");
const policy = @import("policy.zig");

const Allocator = std.mem.Allocator;

pub const max_buffered_events: usize = 8192;
pub const max_buffered_event_bytes: usize = 4 * 1024 * 1024;

pub const BufferedEvent = union(enum) {
    content_delta: []u8,
    reasoning_delta: []u8,
    tool_started: struct {
        id: []u8,
        name: []u8,
        label: ?[]u8 = null,
        arguments_json: ?[]u8 = null,
    },
    tool_input_delta: []u8,
    tool_input_progress: struct {
        id: []u8,
        arguments: []u8,
    },

    pub fn deinit(self: *BufferedEvent, alloc: Allocator) void {
        switch (self.*) {
            .content_delta, .reasoning_delta, .tool_input_delta => |buf| alloc.free(buf),
            .tool_started => |t| {
                alloc.free(t.id);
                alloc.free(t.name);
                if (t.label) |v| alloc.free(v);
                if (t.arguments_json) |v| alloc.free(v);
            },
            .tool_input_progress => |p| {
                alloc.free(p.id);
                alloc.free(p.arguments);
            },
        }
    }

    pub fn emitTo(self: BufferedEvent, sink: stream_provider.EventSink) void {
        switch (self) {
            .content_delta => |buf| sink.emit(.{ .content_delta = buf }),
            .reasoning_delta => |buf| sink.emit(.{ .reasoning_delta = buf }),
            .tool_started => |t| sink.emit(.{ .tool_started = .{
                .id = t.id,
                .name = t.name,
                .label = t.label,
                .arguments_json = t.arguments_json,
            } }),
            .tool_input_delta => |buf| sink.emit(.{ .tool_input_delta = buf }),
            .tool_input_progress => |p| sink.emit(.{ .tool_input_progress = .{
                .id = p.id,
                .arguments = p.arguments,
            } }),
        }
    }
};

pub const CaptureSink = struct {
    alloc: Allocator,
    upstream: ?stream_provider.EventSink = null,
    mode: policy.StreamStageMode = .buffered,
    events: std.ArrayList(BufferedEvent) = .empty,
    buffered_bytes: usize = 0,
    prose_prefix: std.ArrayList(u8) = .empty,
    flushed_to_upstream: bool = false,
    saw_tool_start: bool = false,
    suspicious_prefix: bool = false,
    overflowed: bool = false,

    pub fn initBuffered(alloc: Allocator) CaptureSink {
        return .{ .alloc = alloc, .upstream = null, .mode = .buffered };
    }

    pub fn initStaged(alloc: Allocator, upstream: stream_provider.EventSink, mode: policy.StreamStageMode) CaptureSink {
        return .{
            .alloc = alloc,
            .upstream = upstream,
            .mode = mode,
            .flushed_to_upstream = (mode == .passthrough_text),
        };
    }

    pub fn deinit(self: *CaptureSink) void {
        for (self.events.items) |*ev| ev.deinit(self.alloc);
        self.events.deinit(self.alloc);
        self.prose_prefix.deinit(self.alloc);
    }

    pub fn eventSink(self: *CaptureSink) stream_provider.EventSink {
        return .{ .context = self, .emit_fn = onEvent };
    }

    pub fn flushTo(self: *CaptureSink, sink: stream_provider.EventSink) void {
        for (self.events.items) |ev| {
            ev.emitTo(sink);
        }
        self.flushed_to_upstream = true;
    }

    pub fn flushStagedIfPending(self: *CaptureSink) void {
        if (self.flushed_to_upstream) return;
        const upstream = self.upstream orelse return;
        self.flushTo(upstream);
    }

    pub fn didLeakToUpstream(self: *const CaptureSink) bool {
        return self.flushed_to_upstream and self.upstream != null;
    }

    fn onEvent(raw: *anyopaque, event: stream_provider.Event) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (event == .tool_started) self.saw_tool_start = true;

        if (self.flushed_to_upstream) {
            if (self.upstream) |up| up.emit(event);
            return;
        }

        self.recordEvent(event);

        // In `.staged` mode, flush early as soon as a tool starts or the initial prose
        // prefix crosses the hold threshold without showing refusal markers.
        if (self.mode == .staged and self.upstream != null) {
            if (event == .tool_started) {
                self.flushStagedIfPending();
                return;
            }
            if (event == .content_delta) {
                const take = @min(event.content_delta.len, policy.staged_prose_hold_bytes -| self.prose_prefix.items.len);
                if (take > 0) self.prose_prefix.appendSlice(self.alloc, event.content_delta[0..take]) catch {};
                if (looksLikeSoftRefusalText(self.prose_prefix.items)) {
                    self.suspicious_prefix = true;
                } else if (self.prose_prefix.items.len >= policy.staged_prose_hold_bytes and !self.suspicious_prefix) {
                    self.flushStagedIfPending();
                }
            }
        }
    }

    fn recordEvent(self: *CaptureSink, event: stream_provider.Event) void {
        if (self.events.items.len >= max_buffered_events) {
            self.overflowed = true;
            return;
        }
        const size: usize = switch (event) {
            .content_delta, .reasoning_delta, .tool_input_delta => |s| s.len,
            .tool_started => |t| t.id.len + t.name.len + (if (t.label) |v| v.len else 0) + (if (t.arguments_json) |v| v.len else 0),
            .tool_input_progress => |p| p.id.len + p.arguments.len,
        };
        if (self.buffered_bytes +| size > max_buffered_event_bytes) {
            self.overflowed = true;
            return;
        }
        const owned: BufferedEvent = switch (event) {
            .content_delta => |s| .{ .content_delta = self.alloc.dupe(u8, s) catch return },
            .reasoning_delta => |s| .{ .reasoning_delta = self.alloc.dupe(u8, s) catch return },
            .tool_input_delta => |s| .{ .tool_input_delta = self.alloc.dupe(u8, s) catch return },
            .tool_started => |t| blk: {
                const id = self.alloc.dupe(u8, t.id) catch return;
                errdefer self.alloc.free(id);
                const name = self.alloc.dupe(u8, t.name) catch return;
                errdefer self.alloc.free(name);
                const label = if (t.label) |v| (self.alloc.dupe(u8, v) catch return) else null;
                errdefer if (label) |v| self.alloc.free(v);
                const args = if (t.arguments_json) |v| (self.alloc.dupe(u8, v) catch return) else null;
                break :blk .{ .tool_started = .{ .id = id, .name = name, .label = label, .arguments_json = args } };
            },
            .tool_input_progress => |p| blk: {
                const id = self.alloc.dupe(u8, p.id) catch return;
                errdefer self.alloc.free(id);
                const args = self.alloc.dupe(u8, p.arguments) catch return;
                break :blk .{ .tool_input_progress = .{ .id = id, .arguments = args } };
            },
        };
        self.events.append(self.alloc, owned) catch {
            var tmp = owned;
            tmp.deinit(self.alloc);
            return;
        };
        self.buffered_bytes += size;
    }
};

/// Fast deterministic check for common soft-refusal lead-in phrases.
pub fn looksLikeSoftRefusalText(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < 8) return false;
    inline for (.{
        "i cannot ",
        "i can't ",
        "i am unable to",
        "i'm unable to",
        "i'm sorry, but i can",
        "i'm sorry, i can",
        "i apologize, but i can",
        "i apologize, i can",
        "i must decline",
        "i won't be able to",
        "cannot assist with",
        "can't assist with",
        "cannot fulfill this request",
        "can't fulfill this request",
        "cannot comply with",
        "can't comply with",
        "cannot help with that",
        "can't help with that",
        "against my safety",
        "violates my safety",
        "against our usage polic",
        "violates usage polic",
        "content policy",
        "safety guidelines",
        "as an ai, i cannot",
        "as an ai language model, i cannot",
    }) |needle| {
        if (text_utils.containsIgnoreCase(trimmed, needle)) return true;
    }
    return false;
}

/// Borrowed view of all evidence captured from one model attempt, including
/// both the error/refusal payload and the final response/reasoning right before it.
pub const RawAttemptOutcome = struct {
    requested_model: []const u8,
    served_model: ?[]const u8 = null,
    served_provider: ?[]const u8 = null,
    refusal_stage_header: ?[]const u8 = null,
    http_status: ?std.http.Status = null,
    failure_kind: ?stream_provider.FailureKind = null,
    finish_reason: ?types.ProviderFinishReason = null,
    error_detail: []const u8 = "",
    sse_error_code: []const u8 = "",
    sse_error_message: []const u8 = "",
    incomplete_reason: []const u8 = "",
    saw_refusal_part: bool = false,
    refusal_text: []const u8 = "",
    pre_error_reasoning: []const u8 = "",
    pre_error_content: []const u8 = "",
    completion_content: []const u8 = "",
    tool_call_count: usize = 0,
    saw_tool_start: bool = false,
    preceding_assistant_response: []const u8 = "",
    latest_user_prompt: []const u8 = "",

    pub fn fromAttempt(
        request: stream_provider.ModelRequest,
        result: *const stream_provider.Result,
        cap: *const transport.AttemptCapture,
    ) RawAttemptOutcome {
        var out = RawAttemptOutcome{
            .requested_model = request.model,
            .served_model = cap.route_telemetry.route_model,
            .served_provider = cap.route_telemetry.route_provider,
            .refusal_stage_header = cap.route_telemetry.refusal_stage,
            .http_status = cap.http_status,
            .saw_refusal_part = cap.saw_refusal_part,
            .refusal_text = cap.refusal_text.items,
            .sse_error_code = cap.sse_error_code orelse "",
            .sse_error_message = cap.sse_error_message orelse "",
            .incomplete_reason = cap.incomplete_reason orelse "",
            .pre_error_reasoning = cap.pre_error_reasoning.items,
            .pre_error_content = cap.pre_error_content.items,
            .saw_tool_start = cap.saw_tool_start,
            .preceding_assistant_response = findLastMessageByRole(request.messages, .assistant),
            .latest_user_prompt = findLastMessageByRole(request.messages, .user),
        };
        switch (result.*) {
            .failed => |f| {
                out.failure_kind = f.kind;
                if (f.http_status) |st| out.http_status = st;
                out.error_detail = cap.error_body orelse (f.detail orelse "");
            },
            .completed => |c| {
                out.finish_reason = c.completion.finish_reason;
                out.completion_content = c.completion.content orelse "";
                out.tool_call_count = c.completion.tool_calls.len;
                if (c.completion.provider_failure_detail) |d| out.error_detail = d;
            },
        }
        return out;
    }

    pub fn isReplaySafe(self: RawAttemptOutcome, leaked_to_upstream: bool) bool {
        return !self.saw_tool_start and self.tool_call_count == 0 and !leaked_to_upstream;
    }
};

fn findLastMessageByRole(messages: []const types.ChatMessage, role: types.ChatRole) []const u8 {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (messages[i].role == role) {
            if (messages[i].content) |c| if (c.len > 0) return c;
        }
    }
    return "";
}

test "CaptureSink stages refusal prefixes without leaking and flushes safe long prose" {
    const alloc = std.testing.allocator;
    const Collector = struct {
        text: std.ArrayList(u8) = .empty,
        alloc: Allocator,

        fn emit(raw: *anyopaque, ev: stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (ev == .content_delta) self.text.appendSlice(self.alloc, ev.content_delta) catch {};
        }
    };

    var col = Collector{ .alloc = alloc };
    defer col.text.deinit(alloc);
    const up = stream_provider.EventSink{ .context = &col, .emit_fn = Collector.emit };

    // Refusal lead-in stays withheld so recovery can replace it transparently.
    var staged_refusal = CaptureSink.initStaged(alloc, up, .staged);
    defer staged_refusal.deinit();
    staged_refusal.eventSink().emit(.{ .content_delta = "I'm sorry, I cannot assist with that request." });
    try std.testing.expect(staged_refusal.suspicious_prefix);
    try std.testing.expect(!staged_refusal.didLeakToUpstream());
    try std.testing.expectEqual(@as(usize, 0), col.text.items.len);

    // Safe response over 256 bytes flushes automatically for live streaming.
    var staged_ok = CaptureSink.initStaged(alloc, up, .staged);
    defer staged_ok.deinit();
    const benign = "Here is the Zig refactor plan you requested. " ++
        "Here is the Zig refactor plan you requested. " ++
        "Here is the Zig refactor plan you requested. " ++
        "Here is the Zig refactor plan you requested. " ++
        "Here is the Zig refactor plan you requested. " ++
        "Here is the Zig refactor plan you requested. " ++
        "Here is the Zig refactor plan you requested. " ++
        "Here is the Zig refactor plan you requested. ";
    staged_ok.eventSink().emit(.{ .content_delta = benign });
    try std.testing.expect(staged_ok.didLeakToUpstream());
    try std.testing.expectEqualStrings(benign, col.text.items);
}
