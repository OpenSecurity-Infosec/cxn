//! Non-destructive per-session context sanitization overlay (R3.4, R3.5).
//!
//! When surgical pruning identifies historical context chunks that triggered a
//! provider refusal, their fingerprints are stored in this overlay (and
//! optionally in `~/.fx/sessions/<session-id>/constellation-recovery.json` via
//! atomic rename) so future turns avoid re-sending the same triggering history
//! without ever modifying or deleting the user's canonical `session.json`.

const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");

const Allocator = std.mem.Allocator;

const max_exclusions_per_session: usize = 64;
const max_sessions_in_memory: usize = 32;
const max_overlay_file_bytes: usize = 64 * 1024;

pub const SessionOverlayEntry = struct {
    session_id: []u8,
    excluded_hashes: std.ArrayList([64]u8) = .empty,
    strip_provider_state: bool = false,

    fn deinit(self: *SessionOverlayEntry, alloc: Allocator) void {
        alloc.free(self.session_id);
        self.excluded_hashes.deinit(alloc);
        self.* = undefined;
    }

    fn containsHash(self: *const SessionOverlayEntry, hash: [64]u8) bool {
        for (self.excluded_hashes.items) |h| {
            if (std.mem.eql(u8, &h, &hash)) return true;
        }
        return false;
    }
};

var overlay_mutex: std.Io.Mutex = .init;
var overlays: std.ArrayList(SessionOverlayEntry) = .empty;

pub fn messageFingerprint(msg: types.ChatMessage) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(@tagName(msg.role));
    hasher.update("\x00");
    if (msg.tool_call_id) |id| {
        hasher.update(id);
        hasher.update("\x00");
    }
    if (msg.tool_name) |name| {
        hasher.update(name);
        hasher.update("\x00");
    }
    if (msg.content) |content| {
        const prefix_len = @min(content.len, 2048);
        hasher.update(content[0..prefix_len]);
        var len_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_buf, content.len, .little);
        hasher.update(&len_buf);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn recordExclusions(
    session_id: ?[]const u8,
    hashes: []const [64]u8,
    strip_provider_state: bool,
) void {
    const sid = session_id orelse return;
    if (sid.len == 0 or (hashes.len == 0 and !strip_provider_state)) return;
    const alloc = std.heap.page_allocator;
    const io = io_mod.getIo();
    overlay_mutex.lockUncancelable(io);
    defer overlay_mutex.unlock(io);

    const entry = findOrCreateLocked(alloc, sid) catch return;
    if (strip_provider_state) entry.strip_provider_state = true;
    for (hashes) |h| {
        if (entry.excluded_hashes.items.len >= max_exclusions_per_session) break;
        if (!entry.containsHash(h)) {
            entry.excluded_hashes.append(alloc, h) catch break;
        }
    }
    saveSidecarBestEffort(alloc, entry);
}

pub fn clearSession(session_id: ?[]const u8) usize {
    const alloc = std.heap.page_allocator;
    const io = io_mod.getIo();
    overlay_mutex.lockUncancelable(io);
    defer overlay_mutex.unlock(io);

    if (session_id) |sid| {
        for (overlays.items, 0..) |*entry, idx| {
            if (std.mem.eql(u8, entry.session_id, sid)) {
                const count = entry.excluded_hashes.items.len;
                entry.deinit(alloc);
                _ = overlays.orderedRemove(idx);
                deleteSidecarBestEffort(alloc, sid);
                return count;
            }
        }
        return 0;
    }
    var total: usize = 0;
    for (overlays.items) |*entry| {
        total += entry.excluded_hashes.items.len;
        entry.deinit(alloc);
    }
    overlays.deinit(alloc);
    overlays = .empty;
    return total;
}

pub fn exclusionCount(session_id: ?[]const u8) usize {
    const io = io_mod.getIo();
    overlay_mutex.lockUncancelable(io);
    defer overlay_mutex.unlock(io);
    if (session_id) |sid| {
        for (overlays.items) |*entry| {
            if (std.mem.eql(u8, entry.session_id, sid)) return entry.excluded_hashes.items.len;
        }
        return 0;
    }
    var total: usize = 0;
    for (overlays.items) |*entry| total += entry.excluded_hashes.items.len;
    return total;
}

pub const ProjectedMessages = struct {
    messages: []types.ChatMessage,
    excluded_count: usize = 0,
    strip_provider_state: bool = false,

    pub fn deinit(self: *ProjectedMessages, alloc: Allocator) void {
        alloc.free(self.messages);
        self.* = undefined;
    }
};

/// Projects `messages` through any active session overlay. Always preserves the
/// final user message and maintains valid assistant tool_call / tool result pairs.
pub fn applyToMessages(
    alloc: Allocator,
    session_id: ?[]const u8,
    messages: []const types.ChatMessage,
) !?ProjectedMessages {
    const sid = session_id orelse return null;
    if (sid.len == 0 or messages.len == 0) return null;

    var local_hashes: std.ArrayList([64]u8) = .empty;
    defer local_hashes.deinit(alloc);
    var strip_state = false;

    {
        const io = io_mod.getIo();
        overlay_mutex.lockUncancelable(io);
        defer overlay_mutex.unlock(io);

        var found: ?*SessionOverlayEntry = null;
        for (overlays.items) |*entry| {
            if (std.mem.eql(u8, entry.session_id, sid)) {
                found = entry;
                break;
            }
        }
        if (found == null) {
            if (loadSidecarLocked(std.heap.page_allocator, sid)) |loaded| {
                found = loaded;
            }
        }
        if (found) |entry| {
            strip_state = entry.strip_provider_state;
            try local_hashes.appendSlice(alloc, entry.excluded_hashes.items);
        }
    }

    if (local_hashes.items.len == 0 and !strip_state) return null;

    const last_user_idx = findLastUserIndex(messages);
    var dropped = try alloc.alloc(bool, messages.len);
    defer alloc.free(dropped);
    @memset(dropped, false);

    var excluded_count: usize = 0;
    for (messages, 0..) |msg, idx| {
        if (last_user_idx != null and idx == last_user_idx.?) continue;
        const fp = messageFingerprint(msg);
        for (local_hashes.items) |h| {
            if (std.mem.eql(u8, &h, &fp)) {
                dropped[idx] = true;
                excluded_count += 1;
                break;
            }
        }
    }

    // Preserve Responses tool_call / tool output pairing invariants.
    enforceToolPairing(messages, dropped);

    var out: std.ArrayList(types.ChatMessage) = .empty;
    errdefer out.deinit(alloc);
    for (messages, 0..) |msg, idx| {
        if (dropped[idx]) continue;
        var copy = msg;
        if (strip_state) copy.provider_replay = null;
        try out.append(alloc, copy);
    }
    if (out.items.len == 0) {
        out.deinit(alloc);
        return null;
    }
    return .{
        .messages = try out.toOwnedSlice(alloc),
        .excluded_count = excluded_count,
        .strip_provider_state = strip_state,
    };
}

pub fn enforceToolPairing(messages: []const types.ChatMessage, dropped: []bool) void {
    var changed = true;
    while (changed) {
        changed = false;
        for (messages, 0..) |msg, idx| {
            if (dropped[idx]) continue;
            if (msg.role == .tool) {
                const call_id = msg.tool_call_id orelse continue;
                var owner_alive = false;
                for (messages, 0..) |cand, cidx| {
                    if (dropped[cidx] or cand.role != .assistant) continue;
                    for (cand.tool_calls) |tc| {
                        if (std.mem.eql(u8, tc.id, call_id)) {
                            owner_alive = true;
                            break;
                        }
                    }
                    if (owner_alive) break;
                }
                if (!owner_alive) {
                    dropped[idx] = true;
                    changed = true;
                }
            } else if (msg.role == .assistant and msg.tool_calls.len > 0) {
                // If any corresponding tool result was dropped, drop this assistant tool step too.
                for (msg.tool_calls) |tc| {
                    for (messages, 0..) |cand, cidx| {
                        if (cand.role == .tool and cand.tool_call_id != null and std.mem.eql(u8, cand.tool_call_id.?, tc.id)) {
                            if (dropped[cidx]) {
                                dropped[idx] = true;
                                changed = true;
                                break;
                            }
                        }
                    }
                    if (dropped[idx]) break;
                }
            }
        }
    }
}

fn findLastUserIndex(messages: []const types.ChatMessage) ?usize {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (messages[i].role == .user and !messages[i].permission_feedback) return i;
    }
    return null;
}

fn findOrCreateLocked(alloc: Allocator, sid: []const u8) !*SessionOverlayEntry {
    for (overlays.items) |*entry| {
        if (std.mem.eql(u8, entry.session_id, sid)) return entry;
    }
    if (overlays.items.len >= max_sessions_in_memory) {
        overlays.items[0].deinit(alloc);
        _ = overlays.orderedRemove(0);
    }
    const sid_copy = try alloc.dupe(u8, sid);
    errdefer alloc.free(sid_copy);
    try overlays.append(alloc, .{ .session_id = sid_copy });
    return &overlays.items[overlays.items.len - 1];
}

fn sidecarPath(alloc: Allocator, sid: []const u8) ?[]u8 {
    // Only allow safe session id characters to prevent path traversal.
    if (sid.len == 0 or sid.len > 128) return null;
    for (sid) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
    }
    const home = io_mod.getenv("HOME") orelse return null;
    if (home.len == 0) return null;
    return std.Io.Dir.path.join(alloc, &.{ home, ".fx", "sessions", sid, "constellation-recovery.json" }) catch null;
}

fn saveSidecarBestEffort(alloc: Allocator, entry: *const SessionOverlayEntry) void {
    const path = sidecarPath(alloc, entry.session_id) orelse return;
    defer alloc.free(path);
    const parent = std.Io.Dir.path.dirname(path) orelse return;
    const io = io_mod.getIo();
    // Only persist sidecar if the session directory already exists (never create orphan dirs).
    var dir = std.Io.Dir.openDirAbsolute(io, parent, .{}) catch return;
    dir.close(io);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    w.print("{{\"version\":1,\"strip_provider_state\":{s},\"excluded\":[", .{
        if (entry.strip_provider_state) "true" else "false",
    }) catch return;
    for (entry.excluded_hashes.items, 0..) |h, idx| {
        if (idx > 0) w.writeByte(',') catch return;
        std.json.Stringify.value(&h, .{}, w) catch return;
    }
    w.writeAll("]}\n") catch return;

    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = alloc.print("{s}.tmp.{s}", .{ path, rand_hex }) catch return;
    defer alloc.free(tmp_path);
    {
        var file = std.Io.Dir.createFileAbsolute(io, tmp_path, .{ .truncate = true }) catch return;
        defer file.close(io);
        file.writeStreamingAll(io, out.written()) catch {
            std.Io.Dir.deleteFileAbsolute(io, tmp_path) catch {};
            return;
        };
    }
    std.Io.Dir.renameAbsolute(tmp_path, path, io) catch {
        std.Io.Dir.deleteFileAbsolute(io, tmp_path) catch {};
    };
}

fn deleteSidecarBestEffort(alloc: Allocator, sid: []const u8) void {
    const path = sidecarPath(alloc, sid) orelse return;
    defer alloc.free(path);
    std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch {};
}

fn loadSidecarLocked(alloc: Allocator, sid: []const u8) ?*SessionOverlayEntry {
    const path = sidecarPath(alloc, sid) orelse return null;
    defer alloc.free(path);
    const io = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    const bytes = io_mod.readFileToEnd(alloc, &file, max_overlay_file_bytes) catch return null;
    defer alloc.free(bytes);

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    const entry = findOrCreateLocked(alloc, sid) catch return null;
    if (obj.get("strip_provider_state")) |v| if (v == .bool) {
        entry.strip_provider_state = v.bool;
    };
    if (obj.get("excluded")) |v| if (v == .array) {
        for (v.array.items) |item| {
            if (entry.excluded_hashes.items.len >= max_exclusions_per_session) break;
            if (item == .string and item.string.len == 64) {
                var hash: [64]u8 = undefined;
                @memcpy(&hash, item.string);
                if (!entry.containsHash(hash)) {
                    entry.excluded_hashes.append(alloc, hash) catch break;
                }
            }
        }
    };
    return entry;
}

test "session overlay drops excluded tool pairs cleanly while preserving latest user prompt" {
    const alloc = std.testing.allocator;
    defer _ = clearSession(null);

    const calls = [_]types.ToolCall{.{ .id = "call_1", .name = "shell", .arguments_json = "{}" }};
    const msgs = [_]types.ChatMessage{
        .{ .role = .user, .content = "old question" },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "shell", .content = "polluted output" },
        .{ .role = .user, .content = "latest prompt" },
    };

    const polluted_fp = messageFingerprint(msgs[2]);
    const latest_fp = messageFingerprint(msgs[3]);
    recordExclusions("test_sess_overlay", &.{ polluted_fp, latest_fp }, true);

    var projected = (try applyToMessages(alloc, "test_sess_overlay", &msgs)).?;
    defer projected.deinit(alloc);
    // Both msgs[2] (polluted tool output) and msgs[1] (its paired tool call) are dropped,
    // while msgs[3] (latest user prompt) is ALWAYS preserved.
    try std.testing.expectEqual(@as(usize, 2), projected.messages.len);
    try std.testing.expectEqualStrings("old question", projected.messages[0].content.?);
    try std.testing.expectEqualStrings("latest prompt", projected.messages[1].content.?);
    try std.testing.expect(projected.strip_provider_state);
}
