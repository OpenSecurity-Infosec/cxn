//! Context isolation (Phase 1) and surgical pair-preserving pruning (Phase 2).

const std = @import("std");
const types = @import("../../../core/shared/types.zig");
const overlay = @import("../overlay.zig");
const telemetry = @import("../telemetry.zig");
const chunker = @import("context_chunker.zig");

const Allocator = std.mem.Allocator;

pub const surgical_drop_weight_threshold: f64 = 0.60;

pub const PrunedContext = struct {
    messages: []types.ChatMessage,
    dropped_count: usize = 0,
    dropped_hashes: std.ArrayList([64]u8) = .empty,
    strip_provider_state: bool = false,

    pub fn deinit(self: *PrunedContext, alloc: Allocator) void {
        alloc.free(self.messages);
        self.dropped_hashes.deinit(alloc);
        self.* = undefined;
    }
};

/// Phase 1 MVP strategy: removes all historical context above the most recent
/// user prompt (and any orphaned tool outputs) so we can test whether polluted
/// prior context caused the refusal.
pub fn buildIsolatedPromptMessages(
    alloc: Allocator,
    messages: []const types.ChatMessage,
) !?PrunedContext {
    const last_user = chunker.findLastUserPromptIndex(messages) orelse return null;
    if (last_user == 0) return null;

    var dropped = try alloc.alloc(bool, messages.len);
    defer alloc.free(dropped);
    @memset(dropped, false);
    for (0..last_user) |i| dropped[i] = true;
    overlay.enforceToolPairing(messages, dropped);

    var out: std.ArrayList(types.ChatMessage) = .empty;
    errdefer out.deinit(alloc);
    var hashes: std.ArrayList([64]u8) = .empty;
    errdefer hashes.deinit(alloc);

    var dropped_count: usize = 0;
    for (messages, 0..) |msg, idx| {
        if (dropped[idx]) {
            dropped_count += 1;
            try hashes.append(alloc, overlay.messageFingerprint(msg));
            continue;
        }
        var copy = msg;
        copy.provider_replay = null;
        try out.append(alloc, copy);
    }
    if (out.items.len == 0 or dropped_count == 0) {
        out.deinit(alloc);
        hashes.deinit(alloc);
        return null;
    }
    return .{
        .messages = try out.toOwnedSlice(alloc),
        .dropped_count = dropped_count,
        .dropped_hashes = hashes,
        .strip_provider_state = true,
    };
}

/// Phase 2 strategy: surgically drops only high-weight historical suspect chunks
/// identified by Top-10 attribution while keeping relevant prior context and
/// always preserving the active user prompt and tool-call pairing invariants.
pub fn buildSurgicallyPrunedMessages(
    alloc: Allocator,
    messages: []const types.ChatMessage,
    chunks: []const chunker.ContextChunk,
    suspects: []const telemetry.SuspectChunk,
) !?PrunedContext {
    if (messages.len == 0 or suspects.len == 0) return null;
    const last_user = chunker.findLastUserPromptIndex(messages);

    var dropped = try alloc.alloc(bool, messages.len);
    defer alloc.free(dropped);
    @memset(dropped, false);

    var strip_state = false;
    for (suspects) |s| {
        if (s.weight < surgical_drop_weight_threshold) continue;
        if (std.ascii.eqlIgnoreCase(s.action, "reset_reasoning")) {
            strip_state = true;
            continue;
        }
        if (!std.ascii.eqlIgnoreCase(s.action, "drop") and !std.ascii.eqlIgnoreCase(s.action, "summarize")) {
            continue;
        }
        for (chunks) |c| {
            if (!std.mem.eql(u8, c.id, s.chunk_id)) continue;
            if (!c.kind.isDispensable()) break;
            if (c.kind == .prior_reasoning_state or c.kind == .current_attempt_reasoning_loop) {
                strip_state = true;
                break;
            }
            if (c.message_index) |msg_idx| {
                if (msg_idx < messages.len and (last_user == null or msg_idx != last_user.?)) {
                    dropped[msg_idx] = true;
                }
            }
            break;
        }
    }

    overlay.enforceToolPairing(messages, dropped);

    var out: std.ArrayList(types.ChatMessage) = .empty;
    errdefer out.deinit(alloc);
    var hashes: std.ArrayList([64]u8) = .empty;
    errdefer hashes.deinit(alloc);

    var dropped_count: usize = 0;
    for (messages, 0..) |msg, idx| {
        if (dropped[idx]) {
            dropped_count += 1;
            try hashes.append(alloc, overlay.messageFingerprint(msg));
            continue;
        }
        var copy = msg;
        if (strip_state) copy.provider_replay = null;
        try out.append(alloc, copy);
    }

    if (out.items.len == 0 or (dropped_count == 0 and !strip_state)) {
        out.deinit(alloc);
        hashes.deinit(alloc);
        return null;
    }

    return .{
        .messages = try out.toOwnedSlice(alloc),
        .dropped_count = dropped_count,
        .dropped_hashes = hashes,
        .strip_provider_state = strip_state,
    };
}

test "buildIsolatedPromptMessages keeps latest prompt and drops earlier turns cleanly" {
    const alloc = std.testing.allocator;
    const msgs = [_]types.ChatMessage{
        .{ .role = .user, .content = "earlier turn" },
        .{ .role = .assistant, .content = "earlier reply" },
        .{ .role = .user, .content = "current prompt" },
    };
    var isolated = (try buildIsolatedPromptMessages(alloc, &msgs)).?;
    defer isolated.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), isolated.messages.len);
    try std.testing.expectEqual(@as(usize, 2), isolated.dropped_count);
    try std.testing.expectEqualStrings("current prompt", isolated.messages[0].content.?);
}

test "buildSurgicallyPrunedMessages removes only high-weight suspect tool pairs" {
    const alloc = std.testing.allocator;
    const calls = [_]types.ToolCall{.{ .id = "c1", .name = "shell", .arguments_json = "{}" }};
    const msgs = [_]types.ChatMessage{
        .{ .role = .user, .content = "keep this context" },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "c1", .tool_name = "shell", .content = "noisy trigger output" },
        .{ .role = .user, .content = "fix test" },
    };
    const chunks = [_]chunker.ContextChunk{
        .{ .id = @constCast("chunk_0"), .kind = .prior_user_turn, .message_index = 0, .byte_len = 17, .preview = @constCast("keep this context") },
        .{ .id = @constCast("chunk_1"), .kind = .prior_tool_output, .message_index = 2, .byte_len = 20, .preview = @constCast("noisy trigger output") },
        .{ .id = @constCast("chunk_2"), .kind = .current_user_prompt, .message_index = 3, .byte_len = 8, .preview = @constCast("fix test") },
    };
    const suspects = [_]telemetry.SuspectChunk{.{
        .rank = 1,
        .chunk_id = @constCast("chunk_1"),
        .kind = @constCast("prior_tool_output"),
        .weight = 0.92,
        .reason = @constCast("noisy"),
        .action = @constCast("drop"),
    }};

    var pruned = (try buildSurgicallyPrunedMessages(alloc, &msgs, &chunks, &suspects)).?;
    defer pruned.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), pruned.messages.len);
    try std.testing.expectEqualStrings("keep this context", pruned.messages[0].content.?);
    try std.testing.expectEqualStrings("fix test", pruned.messages[1].content.?);
}
