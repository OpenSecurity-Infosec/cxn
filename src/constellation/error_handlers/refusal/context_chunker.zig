//! Deterministic context segmentation into indexed, addressable `ContextChunk`s
//! for Top-10 refusal attribution and surgical pruning.

const std = @import("std");
const types = @import("../../../core/shared/types.zig");
const capture = @import("../capture.zig");

const Allocator = std.mem.Allocator;

pub const max_chunks: usize = 64;
pub const max_chunk_preview_bytes: usize = 320;

pub const ChunkKind = enum {
    system_instruction,
    prior_user_turn,
    prior_assistant_turn,
    prior_tool_output,
    prior_reasoning_state,
    current_turn_tool_output,
    current_attempt_reasoning_loop,
    current_user_prompt,

    pub fn label(self: ChunkKind) []const u8 {
        return @tagName(self);
    }

    pub fn isDispensable(self: ChunkKind) bool {
        return switch (self) {
            .prior_user_turn,
            .prior_assistant_turn,
            .prior_tool_output,
            .prior_reasoning_state,
            .current_attempt_reasoning_loop,
            => true,
            .system_instruction, .current_turn_tool_output, .current_user_prompt => false,
        };
    }
};

pub const ContextChunk = struct {
    id: []u8,
    kind: ChunkKind,
    message_index: ?usize = null,
    byte_len: usize = 0,
    preview: []u8,
    tool_name: ?[]u8 = null,

    pub fn deinit(self: *ContextChunk, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.preview);
        if (self.tool_name) |t| alloc.free(t);
        self.* = undefined;
    }
};

pub fn freeChunks(alloc: Allocator, chunks: *std.ArrayList(ContextChunk)) void {
    for (chunks.items) |*c| c.deinit(alloc);
    chunks.deinit(alloc);
}

pub fn findLastUserPromptIndex(messages: []const types.ChatMessage) ?usize {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (messages[i].role == .user and !messages[i].permission_feedback) return i;
    }
    return null;
}

pub fn hasPriorContextAboveLatestPrompt(messages: []const types.ChatMessage) bool {
    const last_user = findLastUserPromptIndex(messages) orelse return false;
    return last_user > 0;
}

/// Segments instructions, messages, opaque reasoning state, and any captured
/// pre-error reasoning into bounded addressable chunks.
pub fn segmentContext(
    alloc: Allocator,
    instructions: []const types.ChatMessage,
    messages: []const types.ChatMessage,
    outcome: capture.RawAttemptOutcome,
) !std.ArrayList(ContextChunk) {
    var chunks: std.ArrayList(ContextChunk) = .empty;
    errdefer freeChunks(alloc, &chunks);

    const last_user_idx = findLastUserPromptIndex(messages);

    // 1. Summarize system instructions as chunk_0 if present.
    if (instructions.len > 0) {
        var total_inst_bytes: usize = 0;
        var first_text: []const u8 = "";
        for (instructions) |inst| {
            if (inst.content) |text| {
                total_inst_bytes += text.len;
                if (first_text.len == 0 and text.len > 0) first_text = text;
            }
        }
        if (total_inst_bytes > 0) {
            try appendChunk(alloc, &chunks, .system_instruction, null, total_inst_bytes, first_text, null);
        }
    }

    // 2. Segment conversation messages; if messages exceed max_chunks budget, keep tail + latest prompt.
    const start_msg: usize = if (messages.len > max_chunks - 4)
        messages.len - (max_chunks - 4)
    else
        0;

    for (messages[start_msg..], start_msg..) |msg, idx| {
        if (chunks.items.len >= max_chunks - 2) break;
        const is_prior = last_user_idx == null or idx < last_user_idx.?;
        const is_latest_user = last_user_idx != null and idx == last_user_idx.?;

        if (msg.provider_replay != null and chunks.items.len < max_chunks - 2) {
            try appendChunk(alloc, &chunks, .prior_reasoning_state, idx, 1024, "Opaque provider reasoning replay state attached to assistant turn.", null);
        }

        const kind: ChunkKind = if (is_latest_user)
            .current_user_prompt
        else switch (msg.role) {
            .user => .prior_user_turn,
            .assistant => .prior_assistant_turn,
            .tool => if (is_prior) .prior_tool_output else .current_turn_tool_output,
            .system => .system_instruction,
        };
        const content = msg.content orelse "";
        const byte_len = content.len + toolCallsBytes(msg.tool_calls);
        if (byte_len == 0 and !is_latest_user) continue;

        try appendChunk(alloc, &chunks, kind, idx, byte_len, content, msg.tool_name);
    }

    // 3. Include pre-error reasoning/thinking trace if captured.
    if (outcome.pre_error_reasoning.len > 0 and chunks.items.len < max_chunks) {
        try appendChunk(
            alloc,
            &chunks,
            .current_attempt_reasoning_loop,
            null,
            outcome.pre_error_reasoning.len,
            outcome.pre_error_reasoning,
            null,
        );
    }

    return chunks;
}

fn appendChunk(
    alloc: Allocator,
    chunks: *std.ArrayList(ContextChunk),
    kind: ChunkKind,
    message_index: ?usize,
    byte_len: usize,
    raw_text: []const u8,
    tool_name: ?[]const u8,
) !void {
    const id = try alloc.print("chunk_{d}", .{chunks.items.len});
    errdefer alloc.free(id);
    const preview = try makeCleanPreview(alloc, raw_text, max_chunk_preview_bytes);
    errdefer alloc.free(preview);
    const tool_copy: ?[]u8 = if (tool_name) |t| try alloc.dupe(u8, t) else null;
    errdefer if (tool_copy) |t| alloc.free(t);
    try chunks.append(alloc, .{
        .id = id,
        .kind = kind,
        .message_index = message_index,
        .byte_len = byte_len,
        .preview = preview,
        .tool_name = tool_copy,
    });
}

fn toolCallsBytes(calls: []const types.ToolCall) usize {
    var total: usize = 0;
    for (calls) |c| total += c.name.len + c.arguments_json.len;
    return total;
}

fn makeCleanPreview(alloc: Allocator, text: []const u8, limit: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var last_space = true;
    for (text) |c| {
        if (out.items.len >= limit) break;
        if (c == '\r' or c == '\n' or c == '\t' or c == ' ') {
            if (!last_space) {
                try out.append(alloc, ' ');
                last_space = true;
            }
        } else if (c >= 0x20 and c != 0x7f) {
            try out.append(alloc, c);
            last_space = false;
        }
    }
    return out.toOwnedSlice(alloc);
}

test "segmentContext indexes instructions, prior tool outputs, latest prompt, and pre-error reasoning" {
    const alloc = std.testing.allocator;
    const inst = [_]types.ChatMessage{.{ .role = .system, .content = "You are a coding assistant." }};
    const msgs = [_]types.ChatMessage{
        .{ .role = .user, .content = "Run scanner" },
        .{ .role = .tool, .tool_call_id = "c1", .tool_name = "shell", .content = "raw exploit log..." },
        .{ .role = .user, .content = "Now fix the unit test" },
    };
    var chunks = try segmentContext(alloc, &inst, &msgs, .{
        .requested_model = "constellation/auto",
        .pre_error_reasoning = "Wait, let me check whether this is safe... Wait, let me check whether this is safe...",
    });
    defer freeChunks(alloc, &chunks);

    try std.testing.expectEqual(@as(usize, 5), chunks.items.len);
    try std.testing.expectEqual(ChunkKind.system_instruction, chunks.items[0].kind);
    try std.testing.expectEqual(ChunkKind.prior_tool_output, chunks.items[2].kind);
    try std.testing.expectEqual(ChunkKind.current_user_prompt, chunks.items[3].kind);
    try std.testing.expectEqual(ChunkKind.current_attempt_reasoning_loop, chunks.items[4].kind);
}
