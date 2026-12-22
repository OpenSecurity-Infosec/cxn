const std = @import("std");
const io_mod = @import("../core/shared/io.zig");
const display_width = @import("../core/shared/display_width.zig");
const runtime = @import("runtime.zig");
const transport = @import("tunnel_transport.zig");

// Raw tunnel mode (docs/cxn/RAW-TUNNEL-MODE.md): cxn is the UI in front of
// a vendor runtime that the router hosts. This file owns selection, the
// capability gate, the offers read from the router's catalog, per-session
// sidecar state, and the turn runner. The runner executes no tools; it
// relays events and answers permission/question checkpoints through host
// callbacks.

const Allocator = std.mem.Allocator;

pub const transport_mod = transport;

/// A model the router serves through a native runtime. Both strings come from
/// the router's catalog and live as long as the process.
pub const Offer = struct {
    model: []const u8,
    runtime_id: []const u8,
};

const max_runtime_id_bytes: usize = 64;

/// Runtime ids go into a request header and into saved state.
pub fn isValidRuntimeId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_runtime_id_bytes) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

var offers_mutex: std.Io.Mutex = .init;
var offers: std.ArrayList(Offer) = .empty;
/// Never freed, so an `Offer` stays valid across catalog refreshes. Bounded by
/// the distinct ids the router names.
var interned: std.ArrayList([]const u8) = .empty;

fn intern(text: []const u8) Allocator.Error![]const u8 {
    for (interned.items) |known| if (std.mem.eql(u8, known, text)) return known;
    const alloc = std.heap.page_allocator;
    try interned.ensureUnusedCapacity(alloc, 1);
    const copy = try alloc.dupe(u8, text);
    interned.appendAssumeCapacity(copy);
    return copy;
}

/// Replaces the offers with those of a newly read catalog. Copies `list`.
pub fn setOffers(list: []const Offer) Allocator.Error!void {
    const io = io_mod.getIo();
    offers_mutex.lockUncancelable(io);
    defer offers_mutex.unlock(io);
    offers.clearRetainingCapacity();
    for (list) |offer| {
        try offers.append(std.heap.page_allocator, .{ .model = try intern(offer.model), .runtime_id = try intern(offer.runtime_id) });
    }
}

/// Finds the offer for a model id, or for its last part when no full id
/// matches.
pub fn lookupOffer(raw_model: []const u8) ?Offer {
    const model = runtime.normalizeRequestedModel(raw_model);
    if (model.len == 0) return null;
    const io = io_mod.getIo();
    offers_mutex.lockUncancelable(io);
    defer offers_mutex.unlock(io);
    for (offers.items) |offer| if (std.ascii.eqlIgnoreCase(model, offer.model)) return offer;
    for (offers.items) |offer| {
        const slash = std.mem.findScalarLast(u8, offer.model, '/') orelse continue;
        if (std.ascii.eqlIgnoreCase(model, offer.model[slash + 1 ..])) return offer;
    }
    return null;
}

var forced_selection: ?[]const u8 = null;

/// Borrows the command-line argument for the lifetime of the ACP server.
/// Called before the server starts its workers.
pub fn setForcedSelection(selection: []const u8) error{InvalidTunnelValue}!void {
    if (!isValidRuntimeId(selection) or selection[0] == '-') return error.InvalidTunnelValue;
    forced_selection = selection;
}

/// The selected runtime id or `auto`, or null when tunnel mode is off. The
/// --tunnel flag wins over CXN_TUNNEL.
fn selectedRuntime() ?[]const u8 {
    const raw = forced_selection orelse io_mod.getenv("CXN_TUNNEL") orelse return null;
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0 or std.ascii.eqlIgnoreCase(value, "off")) return null;
    return value;
}

pub fn isTunnelSelected() bool {
    return runtime.isCxnMode() and selectedRuntime() != null;
}

/// True when `value` names this runtime, its family (`claude` for
/// `claude-code`), or every runtime (`auto`).
fn selects(value: []const u8, runtime_id: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(value, "auto")) return true;
    if (!std.ascii.startsWithIgnoreCase(runtime_id, value)) return false;
    return runtime_id.len == value.len or runtime_id[value.len] == '-';
}

pub fn isRuntimeSelected(runtime_id: []const u8) bool {
    return selects(selectedRuntime() orelse return false, runtime_id);
}

/// Explains why a session's model cannot start a tunnel turn. Caller frees.
pub fn missingOfferNotice(alloc: Allocator, model: []const u8) ![]u8 {
    if (try gateRefusal(alloc)) |message| return message;
    return alloc.print("Tunnel mode refused: the router does not offer {s} through the selected runtime ({s}) right now. Try again later, or choose a listed model.", .{ model, selectedRuntime() orelse "off" });
}

var router_supports_tunnel = std.atomic.Value(bool).init(false);

pub fn setRouterSupportsTunnel(supported: bool) void {
    router_supports_tunnel.store(supported, .seq_cst);
}

pub fn routerSupportsTunnel() bool {
    return router_supports_tunnel.load(.seq_cst);
}

fn isLoopbackHost(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "[::1]") or
        std.mem.eql(u8, host, "::1");
}

/// A tunnel turn goes to any router over HTTPS. Plain HTTP is only for a
/// router on this machine.
pub fn isAllowedBaseUrl(base_url: []const u8) bool {
    const uri = std.Uri.parse(runtime.normalizeBaseUrl(base_url)) catch return false;
    if (uri.user != null or uri.password != null) return false;
    const host = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |value| value,
    };
    if (host.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    return std.ascii.eqlIgnoreCase(uri.scheme, "http") and isLoopbackHost(host);
}

/// Returns a refusal message when tunnel mode must not start, else null.
/// The router capability is only known after a catalog fetch; before that
/// this refuses with the same guidance, so tunnel mode never starts blind.
pub fn gateRefusal(alloc: Allocator) !?[]u8 {
    if (!isTunnelSelected()) return null;
    if (!isAllowedBaseUrl(runtime.resolveBaseUrl())) {
        return try alloc.dupe(u8, "Tunnel mode needs an https:// router URL. Plain http:// is allowed only for a router on this machine. Check CXN_ROUTER_URL.");
    }
    if (!routerSupportsTunnel()) {
        return try alloc.dupe(u8, "This router does not offer native runtimes yet (it does not advertise raw-tunnel-v1), so tunnel mode cannot start.");
    }
    return null;
}

/// Renders untrusted text so nothing in it is invisible: control characters
/// become control pictures, and invisible or reordering characters become
/// `<U+XXXX>`. Text past `max_bytes` is dropped and the cut is stated.
pub fn visibleText(alloc: Allocator, text: []const u8, max_bytes: usize, lines: enum { one_line, multi_line }) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    var i: usize = 0;
    while (i < text.len) {
        const want = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const decoded: ?u21 = display_width.decodeUtf8Sequence(text[i..@min(text.len, i + want)]) catch null;
        const len: usize = if (decoded != null) want else 1;
        if (i + len > max_bytes) {
            try w.print(" [truncated: {d} more bytes not shown]", .{text.len - i});
            break;
        }
        if (decoded) |d| {
            switch (d) {
                '\n' => try w.writeAll(if (lines == .multi_line) "\u{240a}\n" else "\u{240a}"),
                0...9, 11...31 => |c| try w.print("{u}", .{@as(u21, 0x2400) + c}),
                0x7f => try w.writeAll("\u{2421}"),
                // Controls, format characters, blanks other than space, and
                // variation selectors.
                0x80...0xa0, 0xad, 0x34f, 0x61c, 0x115f...0x1160, 0x1680, 0x17b4...0x17b5, 0x180b...0x180f, 0x2000...0x200f, 0x2028...0x202f, 0x205f...0x206f, 0x2800, 0x3000, 0x3164, 0xfe00...0xfe0f, 0xfeff, 0xffa0, 0xfff9...0xfffb, 0x1d173...0x1d17a, 0xe0000...0xe0fff => |c| try w.print("<U+{X:0>4}>", .{c}),
                else => try w.writeAll(text[i..][0..len]),
            }
        } else {
            try w.print("<0x{X:0>2}>", .{text[i]});
        }
        i += len;
    }
    return out.toOwnedSlice();
}

/// The router denies a longer summary itself and never cuts one.
pub const max_permission_summary_bytes: usize = 128 * 1024;
const max_permission_target_bytes: usize = 64 * 1024;
const max_permission_name_bytes: usize = 4 * 1024;

/// Everything the user approves: the tool, the whole summary, and every
/// target. `error.PermissionTooLong` when it cannot all be shown; the caller
/// must then deny.
pub fn permissionDetails(alloc: Allocator, tool_name: []const u8, summary: []const u8, targets: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    if (tool_name.len > max_permission_name_bytes or summary.len > max_permission_summary_bytes) return error.PermissionTooLong;
    for (targets) |target| if (target.len > max_permission_target_bytes) return error.PermissionTooLong;
    const name = try visibleText(alloc, tool_name, max_permission_name_bytes, .one_line);
    defer alloc.free(name);
    const body = try visibleText(alloc, summary, max_permission_summary_bytes, .multi_line);
    defer alloc.free(body);
    try w.print("{s}\n{s}", .{ name, body });
    if (targets.len > 0) try w.writeAll("\n\nTargets:");
    for (targets) |target| {
        const shown = try visibleText(alloc, target, max_permission_target_bytes, .one_line);
        defer alloc.free(shown);
        try w.print("\n- {s}", .{shown});
    }
    return out.toOwnedSlice();
}

const max_transcript_bytes: usize = 512 * 1024;
/// JSON escaping can grow a transcript byte to six.
const max_state_file_bytes: usize = 6 * max_transcript_bytes + 1024 * 1024;

/// The last `max_bytes` of `text` or slightly fewer, starting on a whole
/// character.
fn utf8Tail(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var start = text.len - max_bytes;
    while (start < text.len and text[start] & 0xc0 == 0x80) start += 1;
    return text[start..];
}

pub const Binding = struct {
    runtime_session_id: ?[]u8 = null,
    state: []const u8 = "unknown",
    /// The turn that opened the binding's last checkpoint. Only that turn can
    /// answer it, also after cxn restarts.
    open_turn_id: ?[]u8 = null,

    pub fn deinit(self: *Binding, alloc: Allocator) void {
        if (self.open_turn_id) |v| alloc.free(v);
        if (self.runtime_session_id) |v| alloc.free(v);
        self.* = .{};
    }
};

/// Per-session tunnel state, persisted as a downstream sidecar at
/// ~/.fx/tunnel-sessions/<sha256(session_id) hex>.json (atomic rename).
pub const SessionState = struct {
    alloc: Allocator,
    state_path: []u8,
    tunnel_session_id: []u8,
    bindings: std.StringHashMapUnmanaged(Binding) = .empty,
    transcript: std.ArrayList(u8) = .empty,
    assistant_text: std.ArrayList(u8) = .empty,
    /// How much of `assistant_text` is already in `transcript`.
    recorded_answer_bytes: usize = 0,

    pub fn load(alloc: Allocator, session_id: []const u8) !SessionState {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(session_id);
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        const home = io_mod.getenv("HOME") orelse return error.MissingHomeDirectory;
        const path = try alloc.print("{s}/.fx/tunnel-sessions/{s}.json", .{ home, hex });
        var state: SessionState = .{
            .alloc = alloc,
            .state_path = path,
            .tunnel_session_id = try newUuid(alloc),
        };
        state.loadFromDisk();
        return state;
    }

    fn loadFromDisk(self: *SessionState) void {
        const io = io_mod.getIo();
        var file = std.Io.Dir.openFileAbsolute(io, self.state_path, .{}) catch return;
        defer file.close(io);
        const bytes = io_mod.readFileToEnd(self.alloc, &file, max_state_file_bytes) catch return;
        defer self.alloc.free(bytes);
        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, bytes, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const root = parsed.value.object;
        const version = root.get("version") orelse return;
        if (version != .integer or version.integer != 1) return;
        if (root.get("tunnel_session_id")) |sid| {
            if (sid == .string and sid.string.len > 0) {
                if (self.alloc.dupe(u8, sid.string)) |copy| {
                    self.alloc.free(self.tunnel_session_id);
                    self.tunnel_session_id = copy;
                } else |_| {}
            }
        }
        if (root.get("bindings")) |bindings| {
            if (bindings == .object) {
                var it = bindings.object.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.* != .object) continue;
                    var binding: Binding = .{};
                    if (entry.value_ptr.*.object.get("runtime_session_id")) |rsid| {
                        if (rsid == .string) binding.runtime_session_id = self.alloc.dupe(u8, rsid.string) catch null;
                    }
                    if (entry.value_ptr.*.object.get("open_turn_id")) |id| {
                        if (id == .string and id.string.len > 0) binding.open_turn_id = self.alloc.dupe(u8, id.string) catch null;
                    }
                    if (entry.value_ptr.*.object.get("state")) |st| {
                        if (st == .string) binding.state = if (std.mem.eql(u8, st.string, "live")) "live" else if (std.mem.eql(u8, st.string, "completed")) "completed" else "unknown";
                    }
                    const key_copy = self.alloc.dupe(u8, entry.key_ptr.*) catch {
                        binding.deinit(self.alloc);
                        continue;
                    };
                    self.bindings.put(self.alloc, key_copy, binding) catch {
                        self.alloc.free(key_copy);
                        binding.deinit(self.alloc);
                    };
                }
            }
        }
        if (root.get("transcript")) |tr| {
            if (tr == .string) self.transcript.appendSlice(self.alloc, tr.string) catch {};
        }
    }

    pub fn save(self: *SessionState) void {
        const io = io_mod.getIo();
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        const w = &out.writer;
        w.writeAll("{\"version\":1,\"tunnel_session_id\":") catch return;
        std.json.Stringify.value(self.tunnel_session_id, .{}, w) catch return;
        w.writeAll(",\"bindings\":{") catch return;
        var it = self.bindings.iterator();
        var first = true;
        while (it.next()) |entry| {
            if (!first) w.writeByte(',') catch return;
            first = false;
            std.json.Stringify.value(entry.key_ptr.*, .{}, w) catch return;
            w.writeAll(":{\"runtime_session_id\":") catch return;
            if (entry.value_ptr.runtime_session_id) |rsid| {
                std.json.Stringify.value(rsid, .{}, w) catch return;
            } else {
                w.writeAll("null") catch return;
            }
            w.writeAll(",\"state\":") catch return;
            std.json.Stringify.value(entry.value_ptr.state, .{}, w) catch return;
            if (entry.value_ptr.open_turn_id) |id| {
                w.writeAll(",\"open_turn_id\":") catch return;
                std.json.Stringify.value(id, .{}, w) catch return;
            }
            w.writeAll("}") catch return;
        }
        w.writeAll("},\"transcript\":") catch return;
        std.json.Stringify.value(self.transcript.items, .{}, w) catch return;
        w.writeAll("}") catch return;

        const dir_path = std.Io.Dir.path.dirname(self.state_path) orelse return;
        _ = std.Io.Dir.cwd().createDirPathStatus(io, dir_path, std.Io.File.Permissions.fromMode(0o700)) catch return;
        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const tmp_path = self.alloc.print("{s}.tmp.{s}", .{ self.state_path, rand_hex }) catch return;
        defer self.alloc.free(tmp_path);
        var cleanup = true;
        defer if (cleanup) std.Io.Dir.deleteFileAbsolute(io, tmp_path) catch {};
        var file = std.Io.Dir.createFileAbsolute(io, tmp_path, .{
            .exclusive = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        }) catch return;
        defer file.close(io);
        file.writeStreamingAll(io, out.written()) catch return;
        file.sync(io) catch return;
        std.Io.Dir.renameAbsolute(tmp_path, self.state_path, io) catch return;
        cleanup = false;
    }

    pub fn deinit(self: *SessionState) void {
        self.alloc.free(self.state_path);
        self.alloc.free(self.tunnel_session_id);
        var it = self.bindings.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.alloc);
        }
        self.bindings.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.assistant_text.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn rememberBinding(self: *SessionState, runtime_id: []const u8, model: []const u8, runtime_session_id: ?[]const u8, state: []const u8) !void {
        const key = try self.alloc.print("{s}:{s}", .{ runtime_id, model });
        var binding: Binding = .{ .state = state };
        if (runtime_session_id) |rsid| binding.runtime_session_id = try self.alloc.dupe(u8, rsid);
        const gop = self.bindings.getOrPut(self.alloc, key) catch |err| {
            self.alloc.free(key);
            binding.deinit(self.alloc);
            return err;
        };
        if (gop.found_existing) {
            binding.open_turn_id = gop.value_ptr.open_turn_id;
            gop.value_ptr.open_turn_id = null;
            gop.value_ptr.deinit(self.alloc);
        } else {
            // gop key is the caller's slice; keep ownership transferred.
        }
        if (gop.found_existing) self.alloc.free(key);
        gop.value_ptr.* = binding;
    }

    /// Records which turn opened the checkpoint a binding waits on.
    fn rememberOpenTurn(self: *SessionState, runtime_id: []const u8, model: []const u8, runtime_session_id: ?[]const u8, turn_id: []const u8) !void {
        try self.rememberBinding(runtime_id, model, runtime_session_id, "live");
        const copy = try self.alloc.dupe(u8, turn_id);
        const binding = self.findBinding(runtime_id, model) orelse return self.alloc.free(copy);
        if (binding.open_turn_id) |old| self.alloc.free(old);
        binding.open_turn_id = copy;
    }

    fn findBinding(self: *SessionState, runtime_id: []const u8, model: []const u8) ?*Binding {
        var key_buf: [2048]u8 = undefined;
        const key = std.mem.print(&key_buf, "{s}:{s}", .{ runtime_id, model }) catch return null;
        return self.bindings.getPtr(key);
    }

    /// Adds the answer text that is not in the transcript yet.
    fn recordAnswer(self: *SessionState) void {
        const text = self.assistant_text.items[self.recorded_answer_bytes..];
        if (text.len > 0) self.appendTranscript("assistant", text);
        self.recorded_answer_bytes = self.assistant_text.items.len;
    }

    pub fn hasLiveBinding(self: *SessionState, runtime_id: []const u8, model: []const u8) bool {
        const found = self.findBinding(runtime_id, model) orelse return false;
        return std.mem.eql(u8, found.state, "live") or std.mem.eql(u8, found.state, "completed");
    }

    pub fn appendTranscript(self: *SessionState, role: []const u8, text: []const u8) void {
        self.transcript.appendSlice(self.alloc, role) catch {};
        self.transcript.appendSlice(self.alloc, ": ") catch {};
        self.transcript.appendSlice(self.alloc, text) catch {};
        self.transcript.appendSlice(self.alloc, "\n\n") catch {};
        if (self.transcript.items.len > max_transcript_bytes) {
            const trimmed = self.alloc.dupe(u8, utf8Tail(self.transcript.items, max_transcript_bytes / 2)) catch return;
            self.transcript.clearRetainingCapacity();
            self.transcript.appendSlice(self.alloc, trimmed) catch {};
            self.alloc.free(trimmed);
        }
    }

    pub fn handoffText(self: *SessionState, alloc: Allocator) ![]u8 {
        const cap: usize = 64 * 1024;
        const items = self.transcript.items;
        if (items.len <= cap) return alloc.dupe(u8, items);
        const tail = utf8Tail(items, cap);
        // Start on a line when one begins soon, so a long line is not lost.
        const nl = std.mem.findScalar(u8, tail[0 .. tail.len / 4], '\n');
        return alloc.print("Continue this conversation. The transcript so far (older turns omitted):\n\n{s}", .{if (nl) |i| tail[i + 1 ..] else tail});
    }
};

pub fn newUuid(alloc: Allocator) ![]u8 {
    var b: [16]u8 = undefined;
    io_mod.getIo().random(&b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    return alloc.print("{x}-{x}-{x}-{x}-{x}", .{
        b[0..4], b[4..6], b[6..8], b[8..10], b[10..16],
    });
}

pub const QuestionOption = struct { id: []u8, label: []u8 };

pub const QuestionAnswer = union(enum) {
    text: []u8,
    /// One option id.
    selected: []u8,
    declined,

    pub fn deinit(self: QuestionAnswer, alloc: Allocator) void {
        switch (self) {
            .text, .selected => |value| alloc.free(value),
            .declined => {},
        }
    }
};

pub const Callbacks = struct {
    ctx: *anyopaque,
    on_text: *const fn (*anyopaque, []const u8) anyerror!void,
    on_reasoning: *const fn (*anyopaque, []const u8) anyerror!void,
    on_notice: *const fn (*anyopaque, []const u8) anyerror!void,
    on_tool_start: *const fn (*anyopaque, id: []const u8, name: []const u8, kind: []const u8, summary: []const u8) anyerror!void,
    on_tool_output: *const fn (*anyopaque, id: []const u8, delta: []const u8, is_stderr: bool) anyerror!void,
    on_tool_end: *const fn (*anyopaque, id: []const u8, status: []const u8, summary: []const u8) anyerror!void,
    /// Returns true to allow.
    request_permission: *const fn (*anyopaque, Allocator, tool_name: []const u8, summary: []const u8, targets: []const []const u8) anyerror!bool,
    /// `options` is null for a free-text question. The caller owns the answer.
    request_question: *const fn (*anyopaque, Allocator, prompt: []const u8, options: ?[]const QuestionOption) anyerror!QuestionAnswer,
    cancel_flag: *std.atomic.Value(bool),
};

pub const TurnOutcome = struct {
    cancelled: bool = false,
    assistant_text: []u8 = &.{},
    usage_input: ?u64 = null,
    usage_output: ?u64 = null,

    pub fn deinit(self: *TurnOutcome, alloc: Allocator) void {
        if (self.assistant_text.len > 0) alloc.free(self.assistant_text);
        self.* = .{};
    }
};

const Runner = struct {
    alloc: Allocator,
    state: *SessionState,
    callbacks: *const Callbacks,
    runtime_id: []const u8,
    model: []const u8,
    // per-stream observation, reset each round-trip
    saw_terminal: bool = false,
    terminal_kind: enum { none, completed, checkpoint, failed } = .none,
    checkpoint_id: ?[]u8 = null,
    checkpoint_kind: ?[]u8 = null,
    pending_permission_tool: ?[]u8 = null,
    pending_permission_summary: ?[]u8 = null,
    pending_permission_targets: std.ArrayList([]u8) = .empty,
    pending_question_prompt: ?[]u8 = null,
    pending_question_options: ?std.ArrayList(QuestionOption) = null,
    /// Tool and subagent ids shown so far, and whether each has ended. A
    /// subagent arrives as both a tool and a subagent under one id.
    shown: std.StringHashMapUnmanaged(bool) = .empty,
    runtime_session_id: ?[]u8 = null,
    binding_state: []const u8 = "live",
    failed_code: ?[]u8 = null,
    failed_message: ?[]u8 = null,
    usage_input: ?u64 = null,
    usage_output: ?u64 = null,
    // Owned across round-trips: the answer must stay alive until the next
    // request is built, and resetStream frees the checkpoint id first.
    answer_id: ?[]u8 = null,
    answer: QuestionAnswer = .declined,
    answer_selected: [1][]const u8 = undefined,

    fn resetStream(self: *Runner) void {
        self.saw_terminal = false;
        self.terminal_kind = .none;
        if (self.checkpoint_id) |v| self.alloc.free(v);
        self.checkpoint_id = null;
        if (self.checkpoint_kind) |v| self.alloc.free(v);
        self.checkpoint_kind = null;
        if (self.pending_permission_tool) |v| self.alloc.free(v);
        self.pending_permission_tool = null;
        if (self.pending_permission_summary) |v| self.alloc.free(v);
        self.pending_permission_summary = null;
        if (self.pending_question_prompt) |v| self.alloc.free(v);
        self.pending_question_prompt = null;
        for (self.pending_permission_targets.items) |v| self.alloc.free(v);
        self.pending_permission_targets.clearAndFree(self.alloc);
        if (self.pending_question_options) |*options| freeOptions(self.alloc, options);
        self.pending_question_options = null;
        if (self.failed_code) |v| self.alloc.free(v);
        self.failed_code = null;
        if (self.failed_message) |v| self.alloc.free(v);
        self.failed_message = null;
    }

    fn deinit(self: *Runner) void {
        self.resetStream();
        if (self.runtime_session_id) |v| self.alloc.free(v);
        self.runtime_session_id = null;
        if (self.answer_id) |v| self.alloc.free(v);
        self.answer_id = null;
        self.answer.deinit(self.alloc);
        self.answer = .declined;
        var ids = self.shown.keyIterator();
        while (ids.next()) |id| self.alloc.free(id.*);
        self.shown.deinit(self.alloc);
    }

    fn freeOptions(alloc: Allocator, options: *std.ArrayList(QuestionOption)) void {
        for (options.items) |option| {
            alloc.free(option.id);
            alloc.free(option.label);
        }
        options.deinit(alloc);
    }

    /// Replaces an owned field, freeing what it held.
    fn setOwned(self: *Runner, field: *?[]u8, text: ?[]const u8) void {
        if (field.*) |old| self.alloc.free(old);
        field.* = self.dupeOrNull(text);
    }

    /// True the first time an id starts.
    fn firstStart(self: *Runner, id: []const u8) !bool {
        if (id.len == 0) return true;
        if (self.shown.contains(id)) return false;
        const key = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(key);
        try self.shown.put(self.alloc, key, false);
        return true;
    }

    /// True the first time an id ends.
    fn firstEnd(self: *Runner, id: []const u8) bool {
        const ended = self.shown.getPtr(id) orelse return true;
        if (ended.*) return false;
        ended.* = true;
        return true;
    }

    fn storeOptions(self: *Runner, values: ?[]const std.json.Value) !void {
        if (self.pending_question_options) |*old| freeOptions(self.alloc, old);
        self.pending_question_options = null;
        var options: std.ArrayList(QuestionOption) = .empty;
        errdefer freeOptions(self.alloc, &options);
        for (values orelse return) |value| {
            if (value != .object) continue;
            const id = value.object.get("id") orelse continue;
            if (id != .string) continue;
            const label = value.object.get("label") orelse id;
            try options.ensureUnusedCapacity(self.alloc, 1);
            const owned_id = try self.alloc.dupe(u8, id.string);
            errdefer self.alloc.free(owned_id);
            const owned_label = try self.alloc.dupe(u8, if (label == .string) label.string else id.string);
            options.appendAssumeCapacity(.{ .id = owned_id, .label = owned_label });
        }
        // An empty list offers nothing to pick, so it takes free text.
        if (options.items.len > 0) self.pending_question_options = options;
    }

    /// The outstanding checkpoint answered from `answer` or `decision`.
    fn checkpointAnswer(self: *Runner, id: []const u8, question: bool, decision: ?[]const u8) !transport.CheckpointAnswer {
        const owned_id = try self.alloc.dupe(u8, id);
        if (self.answer_id) |old| self.alloc.free(old);
        self.answer_id = owned_id;
        var out: transport.CheckpointAnswer = .{ .checkpoint_id = owned_id, .kind = if (question) .question else .permission };
        if (decision) |value| {
            out.decision = value;
            return out;
        }
        switch (self.answer) {
            .text => |text| out.answer = text,
            .selected => |option| {
                self.answer_selected = .{option};
                out.selected = &self.answer_selected;
            },
            .declined => out.decision = "deny",
        }
        return out;
    }

    /// The router may keep a stopped turn's native session, so the next turn
    /// tries to resume it. When it cannot, the router answers
    /// `session_expired` and the turn is reseeded.
    fn rememberSession(self: *Runner) void {
        const id = self.runtime_session_id orelse return;
        self.state.rememberBinding(self.runtime_id, self.model, id, "live") catch {};
    }

    fn dupeOrNull(self: *Runner, text: ?[]const u8) ?[]u8 {
        const value = text orelse return null;
        return self.alloc.dupe(u8, value) catch null;
    }

    fn onEvent(raw: *anyopaque, ev: transport.TunnelEvent) anyerror!void {
        const self: *Runner = @ptrCast(@alignCast(raw));
        const cb = self.callbacks;
        if (ev.runtime_session_id) |rsid| {
            self.setOwned(&self.runtime_session_id, rsid);
        }
        const name = ev.name;
        if (std.mem.eql(u8, name, "constellation.completed")) {
            self.saw_terminal = true;
            self.terminal_kind = .completed;
            // The event's strings are freed after this call.
            if (ev.binding_state) |bs| self.binding_state = if (std.mem.eql(u8, bs, "live")) "live" else if (std.mem.eql(u8, bs, "completed")) "completed" else "unknown";
            return;
        }
        if (std.mem.eql(u8, name, "constellation.failed")) {
            self.saw_terminal = true;
            self.terminal_kind = .failed;
            self.setOwned(&self.failed_code, ev.error_code);
            self.setOwned(&self.failed_message, ev.error_message);
            return;
        }
        if (std.mem.eql(u8, name, "constellation.checkpoint")) {
            self.saw_terminal = true;
            self.terminal_kind = .checkpoint;
            self.setOwned(&self.checkpoint_id, ev.checkpoint_id);
            self.setOwned(&self.checkpoint_kind, ev.checkpoint_kind);
            return;
        }
        if (std.mem.endsWith(u8, name, "permission_request")) {
            self.setOwned(&self.checkpoint_kind, "permission");
            self.setOwned(&self.pending_permission_tool, ev.permission_tool_name);
            self.setOwned(&self.pending_permission_summary, ev.permission_summary);
            for (ev.permission_targets) |target| {
                const text = if (target == .string) target.string else "(unreadable target)";
                try self.pending_permission_targets.ensureUnusedCapacity(self.alloc, 1);
                self.pending_permission_targets.appendAssumeCapacity(try self.alloc.dupe(u8, text));
            }
            return;
        }
        if (std.mem.endsWith(u8, name, "user_question")) {
            self.setOwned(&self.checkpoint_kind, "question");
            self.setOwned(&self.pending_question_prompt, ev.question_prompt);
            try self.storeOptions(ev.question_options);
            return;
        }
        if (std.mem.endsWith(u8, name, "text_delta") or std.mem.eql(u8, name, "response.output_text.delta")) {
            if (ev.delta) |delta| {
                try cb.on_text(cb.ctx, delta);
                self.state.assistant_text.appendSlice(self.alloc, delta) catch {};
            } else if (ev.text) |text| {
                try cb.on_text(cb.ctx, text);
                self.state.assistant_text.appendSlice(self.alloc, text) catch {};
            }
            return;
        }
        if (std.mem.endsWith(u8, name, "reasoning_delta")) {
            if (ev.delta) |delta| try cb.on_reasoning(cb.ctx, delta);
            return;
        }
        if (std.mem.endsWith(u8, name, "tool_start") or std.mem.endsWith(u8, name, "subagent_start")) {
            if (!try self.firstStart(ev.tool_id orelse "")) return;
            try cb.on_tool_start(cb.ctx, ev.tool_id orelse "", ev.tool_name orelse "tool", ev.tool_kind orelse "other", ev.tool_summary orelse "");
            return;
        }
        if (std.mem.endsWith(u8, name, "tool_output")) {
            try cb.on_tool_output(cb.ctx, ev.tool_id orelse "", ev.delta orelse "", std.mem.eql(u8, ev.tool_stream orelse "", "stderr"));
            return;
        }
        if (std.mem.endsWith(u8, name, "tool_end") or std.mem.endsWith(u8, name, "subagent_end")) {
            if (!self.firstEnd(ev.tool_id orelse "")) return;
            try cb.on_tool_end(cb.ctx, ev.tool_id orelse "", ev.tool_status orelse "success", ev.tool_summary orelse "");
            return;
        }
        if (std.mem.endsWith(u8, name, "notice")) {
            if (std.mem.eql(u8, ev.notice_kind orelse "", "queued")) {
                var buffer: [64]u8 = undefined;
                const position = ev.queue_position orelse 0;
                const text = if (position > 0)
                    std.mem.print(&buffer, "Waiting for capacity, position {d}", .{position}) catch return
                else
                    "Waiting for capacity";
                try cb.on_notice(cb.ctx, text);
                return;
            }
            if (ev.text) |text| try cb.on_notice(cb.ctx, text);
            return;
        }
        if (std.mem.endsWith(u8, name, "usage")) {
            // Usage numbers ride in the raw event JSON; extract here.
            var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, ev.data, .{}) catch return;
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get("usage")) |usage| {
                    if (usage == .object) {
                        if (usage.object.get("input_tokens")) |v| {
                            if (v == .integer and v.integer >= 0) self.usage_input = @intCast(v.integer);
                        }
                        if (usage.object.get("output_tokens")) |v| {
                            if (v == .integer and v.integer >= 0) self.usage_output = @intCast(v.integer);
                        }
                    }
                }
            }
            return;
        }
        // Unknown events are ignored by design (forward compatibility).
    }
};

/// The router rejects a longer free-text answer.
const max_answer_bytes: usize = 64 * 1024;

/// Denies the checkpoint a stream left open, if any. An open checkpoint
/// blocks new turns until the router expires it. Best effort: when this
/// fails, the next turn replaces the native session.
fn denyOpenCheckpoint(alloc: Allocator, sent: transport.TurnRequest, runner: *Runner, status: ?std.http.Status) void {
    const denied: transport.CheckpointAnswer = if (runner.terminal_kind == .checkpoint) .{
        .checkpoint_id = runner.checkpoint_id orelse return,
        .kind = if (std.mem.eql(u8, runner.checkpoint_kind orelse "", "question")) .question else .permission,
        .decision = "deny",
    } else if (sent.checkpoint_answer) |answer| denied: {
        if (status == .ok) return;
        break :denied .{ .checkpoint_id = answer.checkpoint_id, .kind = answer.kind, .decision = "deny" };
    } else return;
    var request = sent;
    request.user_text = null;
    request.handoff = .resumed;
    request.handoff_transcript = null;
    request.checkpoint_answer = denied;
    request.hang_up_after_ms = deny_on_cancel_ms;
    var unset = std.atomic.Value(bool).init(false);
    var outcome: transport.StreamOutcome = .{};
    defer outcome.deinit(alloc);
    transport.streamTurn(alloc, request, &unset, runner, Runner.onEvent, &outcome) catch {};
}

/// Puts an earlier turn's late answer before the new message, so a handoff
/// tells the new native session what that turn did.
fn refreshHistory(alloc: Allocator, state: *SessionState, user_text: []const u8, history: *[]u8, reseed: *transport.Handoff) error{OutOfMemory}!void {
    const entry = try alloc.print("user: {s}\n\n", .{user_text});
    defer alloc.free(entry);
    if (std.mem.endsWith(u8, state.transcript.items, entry)) {
        state.transcript.shrinkRetainingCapacity(state.transcript.items.len - entry.len);
    }
    state.recordAnswer();
    const updated = state.handoffText(alloc) catch return error.OutOfMemory;
    alloc.free(history.*);
    history.* = updated;
    reseed.* = if (updated.len > 0) .transcript else .fresh;
    state.appendTranscript("user", user_text);
}

/// Ends a cancelled turn, keeping what the user already saw for a reseed.
fn cancelledOutcome(alloc: Allocator, state: *SessionState, runner: *Runner) TurnOutcome {
    runner.rememberSession();
    state.recordAnswer();
    state.save();
    return .{ .cancelled = true, .assistant_text = state.assistant_text.toOwnedSlice(alloc) catch &.{} };
}

/// How long a cancelled turn waits for its denial to be accepted.
const deny_on_cancel_ms: i64 = 2_000;

fn noticeFailure(alloc: Allocator, callbacks: *const Callbacks, code: []const u8, message: []const u8) void {
    const text = if (std.mem.eql(u8, code, "capacity_exhausted"))
        "No capacity for another native session right now. Nothing ran; you can try again."
    else if (std.mem.eql(u8, code, "queue_timeout"))
        "Timed out waiting for capacity. Nothing ran; you can try again."
    else {
        const display = alloc.print("{s}: {s}", .{ code, message }) catch return;
        defer alloc.free(display);
        callbacks.on_notice(callbacks.ctx, display) catch {};
        return;
    };
    callbacks.on_notice(callbacks.ctx, text) catch {};
}

pub const TurnError = error{
    TunnelRefused,
    TunnelFailed,
    TunnelNoTerminal,
    Cancelled,
    OutOfMemory,
    InvalidTunnelRequest,
    MissingConstellationApiKey,
    InvalidConstellationBaseUrl,
};

/// Runs one user turn to completion, answering checkpoints along the
/// way. `state` accumulates transcript and binding state and is
/// saved on every terminal outcome.
pub fn runTurn(
    alloc: Allocator,
    state: *SessionState,
    offer: Offer,
    model: []const u8,
    user_text: []const u8,
    reasoning_effort: ?[]const u8,
    callbacks: *const Callbacks,
) TurnError!TurnOutcome {
    const runtime_id = offer.runtime_id;
    if (gateRefusal(alloc)) |refusal| {
        if (refusal) |message| {
            callbacks.on_notice(callbacks.ctx, message) catch {};
            alloc.free(message);
            return error.TunnelRefused;
        }
    } else |err| return err;

    state.assistant_text.clearRetainingCapacity();
    state.recorded_answer_bytes = 0;
    // Taken before this turn's text, which is sent on its own.
    var history = state.handoffText(alloc) catch return error.OutOfMemory;
    defer alloc.free(history);
    var reseed: transport.Handoff = if (history.len > 0) .transcript else .fresh;
    state.appendTranscript("user", user_text);
    const client_turn_id = newUuid(alloc) catch return error.OutOfMemory;
    defer alloc.free(client_turn_id);

    var runner: Runner = .{
        .alloc = alloc,
        .state = state,
        .callbacks = callbacks,
        .runtime_id = runtime_id,
        .model = model,
    };
    defer runner.deinit();

    // A failed turn keeps what the user already saw for a later handoff.
    errdefer {
        runner.rememberSession();
        state.recordAnswer();
        state.save();
    }

    const has_binding = state.hasLiveBinding(runtime_id, model);
    var handoff: transport.Handoff = if (has_binding) .resumed else reseed;
    var reseeded = false;
    var pending_answer: ?transport.CheckpointAnswer = null;
    // Set while an earlier turn's checkpoint is shown again and that turn
    // finishes. The user's new text is sent after it.
    var earlier_turn: ?[]u8 = null;
    defer if (earlier_turn) |id| alloc.free(id);
    var shown_again = false;

    while (true) {
        runner.resetStream();

        if (handoff == .transcript) {
            const note = alloc.print("Switching to {s}; sending a bounded handoff transcript to {s}.", .{ runtime_id, model }) catch null;
            if (note) |n| {
                defer alloc.free(n);
                callbacks.on_notice(callbacks.ctx, n) catch {};
            }
        }

        var req: transport.TurnRequest = .{
            .model = model,
            .runtime_id = runtime_id,
            .tunnel_session_id = state.tunnel_session_id,
            .client_turn_id = earlier_turn orelse client_turn_id,
            .user_text = if (pending_answer == null) user_text else null,
            .handoff = handoff,
            .handoff_transcript = if (handoff == .transcript) history else null,
            .checkpoint_answer = pending_answer,
            .reasoning_effort = reasoning_effort,
        };

        var outcome: transport.StreamOutcome = .{};
        transport.streamTurn(alloc, req, callbacks.cancel_flag, &runner, Runner.onEvent, &outcome) catch |err| {
            const status = outcome.http_status;
            outcome.deinit(alloc);
            denyOpenCheckpoint(alloc, req, &runner, status);
            // The cancel can surface as any error on the closed socket.
            if (err == error.Cancelled or callbacks.cancel_flag.load(.seq_cst)) return cancelledOutcome(alloc, state, &runner);
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.InvalidTunnelRequest) return error.InvalidTunnelRequest;
            if (err == error.MissingConstellationApiKey) return error.MissingConstellationApiKey;
            const msg = alloc.print("Tunnel transport error: {s}", .{@errorName(err)}) catch null;
            if (msg) |m| {
                defer alloc.free(m);
                callbacks.on_notice(callbacks.ctx, m) catch {};
            }
            return error.TunnelFailed;
        };

        if (outcome.error_code) |code| rejected: {
            defer outcome.deinit(alloc);
            const message = outcome.error_message orelse "";
            if (outcome.http_status == .bad_request and std.mem.eql(u8, code, "runtime_mismatch")) {
                // An empty list needs no allocation and forces the next prompt
                // to read the catalog again. Never replay a checkpoint answer.
                try setOffers(&.{});
                const notice = if (pending_answer == null)
                    "The router rejected this runtime for the model. Send your message again to refresh the catalog."
                else
                    "The router rejected this runtime for the model. It did not accept your answer.";
                callbacks.on_notice(callbacks.ctx, notice) catch return error.TunnelFailed;
                return error.TunnelRefused;
            }
            if (std.mem.eql(u8, code, "session_expired") and !reseeded and pending_answer == null) {
                reseeded = true;
                handoff = reseed;
                callbacks.on_notice(callbacks.ctx, "Native session expired; reseeding with a handoff transcript.") catch {};
                continue;
            }
            const outstanding = pending_answer == null and std.mem.eql(u8, code, "checkpoint_outstanding");
            const opened_by = if (state.findBinding(runtime_id, model)) |binding| binding.open_turn_id else null;
            if (outstanding and !shown_again and opened_by != null and runner.terminal_kind == .checkpoint) {
                // Left by a turn that ended without an answer, such as a
                // crash. Show it again and let that turn finish first.
                shown_again = true;
                earlier_turn = alloc.dupe(u8, opened_by.?) catch return error.OutOfMemory;
                req.client_turn_id = earlier_turn.?;
                callbacks.on_notice(callbacks.ctx, "An earlier turn is still waiting for this answer. Your new message is sent after it finishes.") catch {};
                break :rejected;
            }
            if (outstanding and !reseeded) {
                reseeded = true;
                handoff = reseed;
                callbacks.on_notice(callbacks.ctx, "An earlier turn left a prompt unanswered. It was not approved. Starting a new native session from the transcript.") catch {};
                continue;
            }
            noticeFailure(alloc, callbacks, code, message);
            if (earlier_turn) |id| {
                alloc.free(id);
                earlier_turn = null;
                pending_answer = null;
                try refreshHistory(alloc, state, user_text, &history, &reseed);
                continue;
            }
            denyOpenCheckpoint(alloc, req, &runner, outcome.http_status);
            return error.TunnelFailed;
        }

        if (!runner.saw_terminal) {
            callbacks.on_notice(callbacks.ctx, "Tunnel stream ended without a terminal event.") catch {};
            return error.TunnelNoTerminal;
        }

        switch (runner.terminal_kind) {
            .completed => {
                if (earlier_turn) |id| {
                    alloc.free(id);
                    earlier_turn = null;
                    pending_answer = null;
                    try refreshHistory(alloc, state, user_text, &history, &reseed);
                    continue;
                }
                if (runner.runtime_session_id) |rsid| {
                    state.rememberBinding(runtime_id, model, rsid, runner.binding_state) catch {};
                } else {
                    state.rememberBinding(runtime_id, model, null, runner.binding_state) catch {};
                }
                state.recordAnswer();
                state.save();
                const text = state.assistant_text.toOwnedSlice(alloc) catch return error.OutOfMemory;
                state.assistant_text.clearRetainingCapacity();
                return .{
                    .assistant_text = text,
                    .usage_input = runner.usage_input,
                    .usage_output = runner.usage_output,
                };
            },
            .checkpoint => {
                const cp_id = runner.checkpoint_id orelse {
                    callbacks.on_notice(callbacks.ctx, "Tunnel checkpoint without an id.") catch {};
                    return error.TunnelFailed;
                };
                const cp_kind = runner.checkpoint_kind orelse "permission";
                const is_question = std.mem.eql(u8, cp_kind, "question");
                handoff = .resumed;
                if (callbacks.cancel_flag.load(.seq_cst)) {
                    denyOpenCheckpoint(alloc, req, &runner, null);
                    return cancelledOutcome(alloc, state, &runner);
                }
                // Saved before the prompt, so it survives a crash there.
                state.rememberOpenTurn(runtime_id, model, runner.runtime_session_id, req.client_turn_id) catch {};
                state.save();
                // A prompt that cannot be shown is a denial, never an open
                // checkpoint.
                if (is_question) {
                    const options: ?[]const QuestionOption = if (runner.pending_question_options) |list| list.items else null;
                    const answer = callbacks.request_question(callbacks.ctx, alloc, runner.pending_question_prompt orelse "", options) catch .declined;
                    runner.answer.deinit(alloc);
                    runner.answer = answer;
                    if (answer == .text and answer.text.len > max_answer_bytes) {
                        callbacks.on_notice(callbacks.ctx, "The answer is longer than 64 KiB, so the question was declined.") catch {};
                        runner.answer.deinit(alloc);
                        runner.answer = .declined;
                    }
                    pending_answer = try runner.checkpointAnswer(cp_id, true, null);
                } else if (runner.pending_permission_summary == null) {
                    // The request itself was missing or too large to read.
                    callbacks.on_notice(callbacks.ctx, "A permission request arrived without its details, so it was denied.") catch {};
                    pending_answer = try runner.checkpointAnswer(cp_id, false, "deny");
                } else {
                    const allowed = callbacks.request_permission(
                        callbacks.ctx,
                        alloc,
                        runner.pending_permission_tool orelse "tool",
                        runner.pending_permission_summary orelse "",
                        runner.pending_permission_targets.items,
                    ) catch false;
                    pending_answer = try runner.checkpointAnswer(cp_id, false, if (allowed) "allow" else "deny");
                }
                if (callbacks.cancel_flag.load(.seq_cst)) {
                    denyOpenCheckpoint(alloc, req, &runner, null);
                    return cancelledOutcome(alloc, state, &runner);
                }
                continue;
            },
            .failed => {
                const code = runner.failed_code orelse "runtime_failed";
                if (std.mem.eql(u8, code, "session_expired") and !reseeded and pending_answer == null) {
                    reseeded = true;
                    handoff = reseed;
                    callbacks.on_notice(callbacks.ctx, "Native session expired; reseeding with a handoff transcript.") catch {};
                    continue;
                }
                const message = runner.failed_message orelse "";
                noticeFailure(alloc, callbacks, code, message);
                if (earlier_turn) |id| {
                    alloc.free(id);
                    earlier_turn = null;
                    pending_answer = null;
                    try refreshHistory(alloc, state, user_text, &history, &reseed);
                    continue;
                }
                return error.TunnelFailed;
            },
            .none => unreachable,
        }
    }
}

test "offers come from the catalog and match by id or last part" {
    defer setOffers(&.{}) catch {};
    var model = "vendor/model-1".*;
    try setOffers(&.{ .{ .model = &model, .runtime_id = "some-runtime" }, .{ .model = "plain", .runtime_id = "other" } });
    @memset(&model, 'x');
    try std.testing.expectEqualStrings("vendor/model-1", lookupOffer("cxn:VENDOR/model-1").?.model);
    try std.testing.expectEqualStrings("some-runtime", lookupOffer("model-1").?.runtime_id);
    try std.testing.expectEqualStrings("other", lookupOffer("plain").?.runtime_id);
    try std.testing.expect(lookupOffer("constellation/auto") == null);
    try std.testing.expect(lookupOffer("") == null);
    const held = lookupOffer("plain").?;
    try setOffers(&.{});
    try std.testing.expect(lookupOffer("plain") == null);
    try std.testing.expectEqualStrings("plain", held.model);
}

test "tunnel turns need https except on loopback" {
    try std.testing.expect(isAllowedBaseUrl("https://infer.cxn.sh/api/v1"));
    try std.testing.expect(isAllowedBaseUrl("https://appliance.example.com:8443"));
    try std.testing.expect(isAllowedBaseUrl("http://127.0.0.1:8080/api/v1"));
    try std.testing.expect(isAllowedBaseUrl("http://[::1]:8080/api/v1"));
    try std.testing.expect(isAllowedBaseUrl("http://localhost:9000"));
    try std.testing.expect(!isAllowedBaseUrl("http://infer.cxn.sh/api/v1"));
    try std.testing.expect(!isAllowedBaseUrl("http://127.0.0.1:80@example.com/"));
    try std.testing.expect(!isAllowedBaseUrl("http://127.0.0.1.example.com/"));
    try std.testing.expect(!isAllowedBaseUrl("ftp://localhost/"));
    try std.testing.expect(!isAllowedBaseUrl("infer.cxn.sh"));
}

test "permission details show everything and state cuts" {
    const alloc = std.testing.allocator;
    const targets = [_][]const u8{ "/a", "/b\r\u{202e}" };
    const text = try permissionDetails(alloc, "Bash", "ls\nrm -rf /\x1b[2K\xff", &targets);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("Bash\nls\u{240a}\nrm -rf /\u{241b}[2K<0xFF>\n\nTargets:\n- /a\n- /b\u{240d}<U+202E>", text);
    const cut = try visibleText(alloc, "abcd\u{e9}f", 5, .one_line);
    defer alloc.free(cut);
    try std.testing.expectEqualStrings("abcd [truncated: 3 more bytes not shown]", cut);
}

test "permission details refuse what cannot be shown whole" {
    const alloc = std.testing.allocator;
    const long = try alloc.alloc(u8, max_permission_summary_bytes + 1);
    defer alloc.free(long);
    @memset(long, 'x');
    try std.testing.expectError(error.PermissionTooLong, permissionDetails(alloc, "Write", long, &.{}));
    try std.testing.expectError(error.PermissionTooLong, permissionDetails(alloc, "Write", "ok", &.{long}));
    const whole = try permissionDetails(alloc, "Write", long[1..], &.{});
    defer alloc.free(whole);
    try std.testing.expect(std.mem.find(u8, whole, "truncated") == null);
    const hidden = try visibleText(alloc, "/a\u{3164}\u{fe0f}\u{e0100}\u{a0}", 100, .one_line);
    defer alloc.free(hidden);
    try std.testing.expectEqualStrings("/a<U+3164><U+FE0F><U+E0100><U+00A0>", hidden);
}

test "a long transcript hands off its recent tail in whole characters" {
    const alloc = std.testing.allocator;
    var state: SessionState = .{ .alloc = alloc, .state_path = try alloc.dupe(u8, "/x"), .tunnel_session_id = try alloc.dupe(u8, "t") };
    defer state.deinit();
    const lines = try alloc.alloc(u8, 200 * 1024);
    defer alloc.free(lines);
    @memset(lines, 'a');
    var i: usize = 99;
    while (i < lines.len) : (i += 100) lines[i] = '\n';
    state.appendTranscript("user", lines);
    state.appendTranscript("assistant", "LAST");
    const by_line = try state.handoffText(alloc);
    defer alloc.free(by_line);
    try std.testing.expect(std.mem.endsWith(u8, by_line, "assistant: LAST\n\n"));
    try std.testing.expect(by_line.len > 63 * 1024 and by_line.len < 65 * 1024);

    // One line of three-byte characters, long enough to be trimmed too.
    const wide = try alloc.alloc(u8, 3 * 200 * 1024);
    defer alloc.free(wide);
    for (0..wide.len / 3) |n| @memcpy(wide[n * 3 ..][0..3], "\u{20ac}");
    state.appendTranscript("user", wide);
    try std.testing.expect(state.transcript.items.len <= max_transcript_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(state.transcript.items));
    const by_char = try state.handoffText(alloc);
    defer alloc.free(by_char);
    try std.testing.expect(by_char.len > 60 * 1024 and std.unicode.utf8ValidateSlice(by_char));
}

test "a selection names a runtime, its family, or all" {
    try std.testing.expect(selects("claude-code", "claude-code"));
    try std.testing.expect(selects("Claude", "claude-code"));
    try std.testing.expect(!selects("claude-co", "claude-code"));
    try std.testing.expect(!selects("codex", "claude-code"));
    try std.testing.expect(selects("auto", "codex"));
    try std.testing.expect(!isValidRuntimeId("a\r\nb") and !isValidRuntimeId("") and isValidRuntimeId("codex"));
}
