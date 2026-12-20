const std = @import("std");
const io_mod = @import("../core/shared/io.zig");
const runtime = @import("runtime.zig");
const transport = @import("tunnel_transport.zig");

// Raw tunnel mode (docs/cxn/RAW-TUNNEL-MODE.md v2): cxn is the UI in
// front of the vendor runtime on a self-hosted appliance (D4/D6).
// This file owns selection, the co-location/capability gate, the
// three-model v1 allowlist, per-session sidecar state, and the turn
// runner. The runner executes no tools; it relays events and answers
// permission/question checkpoints through host callbacks.

const Allocator = std.mem.Allocator;

pub const transport_mod = transport;

pub const RuntimeKind = enum {
    off,
    claude_code,
    codex,
    muse_code,

    pub fn label(self: RuntimeKind) []const u8 {
        return switch (self) {
            .off => "off",
            .claude_code => "claude-code",
            .codex => "codex",
            .muse_code => "muse-code",
        };
    }

    pub fn parse(raw: []const u8) ?RuntimeKind {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "off")) return .off;
        if (std.ascii.eqlIgnoreCase(trimmed, "claude-code") or
            std.ascii.eqlIgnoreCase(trimmed, "claude") or
            std.ascii.eqlIgnoreCase(trimmed, "anthropic")) return .claude_code;
        if (std.ascii.eqlIgnoreCase(trimmed, "codex")) return .codex;
        if (std.ascii.eqlIgnoreCase(trimmed, "muse-code") or
            std.ascii.eqlIgnoreCase(trimmed, "muse")) return .muse_code;
        return null;
    }
};

pub const Offer = struct {
    model: []const u8,
    runtime_kind: RuntimeKind,
    provider_label: []const u8,
};

/// V1 tunnel allowlist: exactly the three models the operator asked
/// for. Model ids are router catalog ids (normalized form).
pub const offers = [_]Offer{
    .{ .model = "anthropic/claude-opus-5-5", .runtime_kind = .claude_code, .provider_label = "Anthropic" },
    .{ .model = "gpt-6.3-astra", .runtime_kind = .muse_code, .provider_label = "Muse" },
    .{ .model = "muse-ember-1.1", .runtime_kind = .muse_code, .provider_label = "Muse" },
};

pub fn normalizeTunnelModel(raw: []const u8) []const u8 {
    const trimmed = runtime.normalizeRequestedModel(raw);
    if (std.ascii.eqlIgnoreCase(trimmed, "claude-opus-5-5")) return "anthropic/claude-opus-5-5";
    return trimmed;
}

pub fn lookupOffer(raw_model: []const u8) ?Offer {
    const model = normalizeTunnelModel(raw_model);
    for (offers) |offer| {
        if (std.ascii.eqlIgnoreCase(model, offer.model)) return offer;
    }
    return null;
}

fn envRuntime() RuntimeKind {
    const raw = io_mod.getenv("CXN_TUNNEL") orelse return .off;
    return RuntimeKind.parse(raw) orelse .off;
}

var forced_runtime = std.atomic.Value(u8).init(0); // @intFromEnum(RuntimeKind), 0 stays unset sentinel via has_forced

var has_forced_runtime = std.atomic.Value(bool).init(false);

pub fn setForcedRuntime(kind: RuntimeKind) void {
    forced_runtime.store(@backingInt(kind), .seq_cst);
    has_forced_runtime.store(true, .seq_cst);
}

/// Process tunnel selection: --tunnel flag wins, then CXN_TUNNEL.
pub fn selectedRuntime() RuntimeKind {
    if (has_forced_runtime.load(.seq_cst)) {
        return @fromBackingInt(@intCast(forced_runtime.load(.seq_cst)));
    }
    return envRuntime();
}

pub fn isTunnelSelected() bool {
    return selectedRuntime() != .off;
}

/// True when the session model is a v1 tunnel offer whose runtime
/// matches the selected tunnel runtime (or selection is `auto`-less
/// exact). Unknown runtime strings select nothing.
pub fn activeOfferForModel(raw_model: []const u8) ?Offer {
    if (!isTunnelSelected()) return null;
    const offer = lookupOffer(raw_model) orelse return null;
    if (offer.runtime_kind != selectedRuntime()) return null;
    return offer;
}

var router_supports_tunnel = std.atomic.Value(bool).init(false);

pub fn setRouterSupportsTunnel(supported: bool) void {
    router_supports_tunnel.store(supported, .seq_cst);
}

pub fn routerSupportsTunnel() bool {
    return router_supports_tunnel.load(.seq_cst);
}

fn baseUrlHost(base_url: []const u8) []const u8 {
    const normalized = runtime.normalizeBaseUrl(base_url);
    var rest = normalized;
    if (std.mem.startsWith(u8, rest, "https://")) {
        rest = rest["https://".len..];
    } else if (std.mem.startsWith(u8, rest, "http://")) {
        rest = rest["http://".len..];
    }
    if (std.mem.findScalar(u8, rest, '/')) |slash| rest = rest[0..slash];
    if (std.mem.startsWith(u8, rest, "[")) {
        if (std.mem.findScalar(u8, rest, ']')) |end| return rest[0 .. end + 1];
    }
    if (std.mem.findScalar(u8, rest, ':')) |colon| return rest[0..colon];
    return rest;
}

fn isLoopbackHost(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "[::1]") or
        std.mem.eql(u8, host, "::1");
}

fn isSharedHost(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "infer.cxn.sh") or
        std.ascii.eqlIgnoreCase(host, "router.cxn.sh");
}

/// Co-location check 2 (section 4.1a): loopback, or exactly the
/// declared appliance host. Shared hosts never pass.
pub fn isLocalBaseUrl(base_url: []const u8) bool {
    const host = baseUrlHost(base_url);
    if (host.len == 0 or isSharedHost(host)) return false;
    if (isLoopbackHost(host)) return true;
    const declared = io_mod.getenv("CXN_TUNNEL_APPLIANCE") orelse return false;
    const normalized = runtime.normalizeBaseUrl(declared);
    return std.ascii.eqlIgnoreCase(host, baseUrlHost(normalized)) or
        std.ascii.eqlIgnoreCase(normalized, host);
}

/// Returns a refusal message when tunnel mode must not start, else
/// null. Check 1 (router capability) is only decidable after a
/// catalog fetch; before that it refuses with the same guidance so
/// tunnel mode never starts blind.
pub fn gateRefusal(alloc: Allocator) !?[]u8 {
    if (!isTunnelSelected()) return null;
    const base = runtime.resolveBaseUrl();
    if (!isLocalBaseUrl(base)) {
        const message = try alloc.print("Refusing tunnel mode: '{s}' is not a local appliance. Point CXN_ROUTER_URL at a self-hosted appliance on this machine or declare it with CXN_TUNNEL_APPLIANCE.", .{baseUrlHost(base)});
        return message;
    }
    if (!routerSupportsTunnel()) {
        const message = try alloc.dupe(u8, "Tunnel mode needs a self-hosted Constellation appliance with vendor runtimes. This router does not advertise raw-tunnel-v1.");
        return message;
    }
    return null;
}

pub const Binding = struct {
    runtime_session_id: ?[]u8 = null,
    state: []const u8 = "unknown",

    pub fn deinit(self: *Binding, alloc: Allocator) void {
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
        const bytes = io_mod.readFileToEnd(self.alloc, &file, 256 * 1024) catch return;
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
            w.writeAll("}") catch return;
        }
        w.writeAll("},\"transcript\":") catch return;
        std.json.Stringify.value(self.transcript.items, .{}, w) catch return;
        w.writeAll("}") catch return;

        const dir_path = std.fs.path.dirname(self.state_path) orelse return;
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
            gop.value_ptr.deinit(self.alloc);
        } else {
            // gop key is the caller's slice; keep ownership transferred.
        }
        if (gop.found_existing) self.alloc.free(key);
        gop.value_ptr.* = binding;
    }

    pub fn hasLiveBinding(self: *SessionState, runtime_id: []const u8, model: []const u8) bool {
        var key_buf: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}:{s}", .{ runtime_id, model }) catch return false;
        const found = self.bindings.get(key) orelse return false;
        return std.mem.eql(u8, found.state, "live") or std.mem.eql(u8, found.state, "completed");
    }

    pub fn appendTranscript(self: *SessionState, role: []const u8, text: []const u8) void {
        self.transcript.appendSlice(self.alloc, role) catch {};
        self.transcript.appendSlice(self.alloc, ": ") catch {};
        self.transcript.appendSlice(self.alloc, text) catch {};
        self.transcript.appendSlice(self.alloc, "\n\n") catch {};
        const cap: usize = 512 * 1024;
        if (self.transcript.items.len > cap) {
            const tail_start = self.transcript.items.len - cap / 2;
            const trimmed = self.alloc.dupe(u8, self.transcript.items[tail_start..]) catch return;
            self.transcript.clearRetainingCapacity();
            self.transcript.appendSlice(self.alloc, trimmed) catch {};
            self.alloc.free(trimmed);
        }
    }

    pub fn handoffText(self: *SessionState, alloc: Allocator) ![]u8 {
        const cap: usize = 64 * 1024;
        const items = self.transcript.items;
        if (items.len <= cap) return alloc.dupe(u8, items);
        const start = items.len - cap;
        const nl = std.mem.findScalarPos(u8, items, start, '\n') orelse items.len;
        return alloc.print("Continue this conversation. The transcript so far (older turns omitted):\n\n{s}", .{items[start + nl ..]});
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

pub const Callbacks = struct {
    ctx: *anyopaque,
    on_text: *const fn (*anyopaque, []const u8) anyerror!void,
    on_reasoning: *const fn (*anyopaque, []const u8) anyerror!void,
    on_notice: *const fn (*anyopaque, []const u8) anyerror!void,
    on_tool_start: *const fn (*anyopaque, id: []const u8, name: []const u8, kind: []const u8, summary: []const u8) anyerror!void,
    on_tool_output: *const fn (*anyopaque, id: []const u8, delta: []const u8, is_stderr: bool) anyerror!void,
    on_tool_end: *const fn (*anyopaque, id: []const u8, status: []const u8, summary: []const u8) anyerror!void,
    /// Returns true to allow. Targets are newline-joined summaries.
    request_permission: *const fn (*anyopaque, Allocator, tool_name: []const u8, summary: []const u8) anyerror!bool,
    /// Returns an owned answer (free text or a selected option id).
    /// Caller (runner) frees it with the passed allocator.
    request_question: *const fn (*anyopaque, Allocator, prompt: []const u8) anyerror![]u8,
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
    pending_question_prompt: ?[]u8 = null,
    runtime_session_id: ?[]u8 = null,
    binding_state: []const u8 = "live",
    failed_code: ?[]u8 = null,
    failed_message: ?[]u8 = null,
    usage_input: ?u64 = null,
    usage_output: ?u64 = null,
    // Owned across round-trips: the checkpoint answer must stay
    // alive until the next request is built (resetStream would
    // otherwise free the borrowed checkpoint id mid-loop).
    answer_id: ?[]u8 = null,
    answer_text: ?[]u8 = null,
    answer_decision: ?[]const u8 = null,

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
        if (self.answer_text) |v| self.alloc.free(v);
        self.answer_text = null;
    }

    fn dupeOrNull(self: *Runner, text: ?[]const u8) ?[]u8 {
        const value = text orelse return null;
        return self.alloc.dupe(u8, value) catch null;
    }

    fn onEvent(raw: *anyopaque, ev: transport.TunnelEvent) anyerror!void {
        const self: *Runner = @ptrCast(@alignCast(raw));
        const cb = self.callbacks;
        if (ev.runtime_session_id) |rsid| {
            if (self.runtime_session_id) |old| self.alloc.free(old);
            self.runtime_session_id = self.dupeOrNull(rsid);
        }
        const name = ev.name;
        if (std.mem.eql(u8, name, "constellation.completed")) {
            self.saw_terminal = true;
            self.terminal_kind = .completed;
            if (ev.binding_state) |bs| self.binding_state = bs;
            return;
        }
        if (std.mem.eql(u8, name, "constellation.failed")) {
            self.saw_terminal = true;
            self.terminal_kind = .failed;
            self.failed_code = self.dupeOrNull(ev.error_code);
            self.failed_message = self.dupeOrNull(ev.error_message);
            return;
        }
        if (std.mem.eql(u8, name, "constellation.checkpoint")) {
            self.saw_terminal = true;
            self.terminal_kind = .checkpoint;
            self.checkpoint_id = self.dupeOrNull(ev.checkpoint_id);
            self.checkpoint_kind = self.dupeOrNull(ev.checkpoint_kind);
            return;
        }
        if (std.mem.endsWith(u8, name, "permission_request")) {
            self.checkpoint_kind = self.dupeOrNull("permission");
            self.pending_permission_tool = self.dupeOrNull(ev.permission_tool_name);
            self.pending_permission_summary = self.dupeOrNull(ev.permission_summary);
            return;
        }
        if (std.mem.endsWith(u8, name, "user_question")) {
            self.checkpoint_kind = self.dupeOrNull("question");
            self.pending_question_prompt = self.dupeOrNull(ev.question_prompt);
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
            try cb.on_tool_start(cb.ctx, ev.tool_id orelse "", ev.tool_name orelse "tool", ev.tool_kind orelse "other", ev.tool_summary orelse "");
            return;
        }
        if (std.mem.endsWith(u8, name, "tool_output")) {
            try cb.on_tool_output(cb.ctx, ev.tool_id orelse "", ev.delta orelse "", std.mem.eql(u8, ev.tool_stream orelse "", "stderr"));
            return;
        }
        if (std.mem.endsWith(u8, name, "tool_end") or std.mem.endsWith(u8, name, "subagent_end")) {
            try cb.on_tool_end(cb.ctx, ev.tool_id orelse "", ev.tool_status orelse "success", ev.tool_summary orelse "");
            return;
        }
        if (std.mem.endsWith(u8, name, "notice")) {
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
    const runtime_id = offer.runtime_kind.label();
    if (gateRefusal(alloc)) |refusal| {
        if (refusal) |message| {
            callbacks.on_notice(callbacks.ctx, message) catch {};
            alloc.free(message);
            return error.TunnelRefused;
        }
    } else |err| return err;

    state.assistant_text.clearRetainingCapacity();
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

    const has_binding = state.hasLiveBinding(runtime_id, model);
    var handoff: transport.Handoff = if (has_binding) .resumed else if (state.transcript.items.len > user_text.len + 16) .transcript else .fresh;
    var reseeded = false;
    var pending_answer: ?transport.CheckpointAnswer = null;

    while (true) {
        if (callbacks.cancel_flag.load(.seq_cst)) {
            state.save();
            return .{ .cancelled = true, .assistant_text = state.assistant_text.toOwnedSlice(alloc) catch &.{} };
        }
        runner.resetStream();

        var handoff_text: ?[]u8 = null;
        if (handoff == .transcript) {
            handoff_text = state.handoffText(alloc) catch null;
            const note = alloc.print("Switching to {s}; sending a bounded handoff transcript to {s}.", .{ runtime_id, model }) catch null;
            if (note) |n| {
                defer alloc.free(n);
                callbacks.on_notice(callbacks.ctx, n) catch {};
            }
        }
        defer if (handoff_text) |t| alloc.free(t);

        const req: transport.TurnRequest = .{
            .model = model,
            .runtime_id = runtime_id,
            .tunnel_session_id = state.tunnel_session_id,
            .client_turn_id = client_turn_id,
            .user_text = if (pending_answer == null) user_text else null,
            .handoff = handoff,
            .handoff_transcript = handoff_text,
            .checkpoint_answer = pending_answer,
            .reasoning_effort = reasoning_effort,
        };

        var outcome: transport.StreamOutcome = .{};
        transport.streamTurn(alloc, req, callbacks.cancel_flag, &runner, Runner.onEvent, &outcome) catch |err| {
            outcome.deinit(alloc);
            if (err == error.Cancelled) {
                state.save();
                return .{ .cancelled = true, .assistant_text = state.assistant_text.toOwnedSlice(alloc) catch &.{} };
            }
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

        const http_failed = outcome.error_code != null;
        const failed_code = outcome.error_code;
        if (failed_code) |code| {
            const message = outcome.error_message orelse "";
            if (std.mem.eql(u8, code, "session_expired") and !reseeded and pending_answer == null) {
                reseeded = true;
                handoff = .transcript;
                callbacks.on_notice(callbacks.ctx, "Native session expired; reseeding with a handoff transcript.") catch {};
                outcome.deinit(alloc);
                continue;
            }
            const display = alloc.print("{s}: {s}", .{ code, message }) catch null;
            if (display) |d| {
                defer alloc.free(d);
                callbacks.on_notice(callbacks.ctx, d) catch {};
            }
            outcome.deinit(alloc);
            state.save();
            return error.TunnelFailed;
        }
        _ = http_failed;
        outcome.deinit(alloc);

        if (!runner.saw_terminal) {
            callbacks.on_notice(callbacks.ctx, "Tunnel stream ended without a terminal event.") catch {};
            state.save();
            return error.TunnelNoTerminal;
        }

        switch (runner.terminal_kind) {
            .completed => {
                if (runner.runtime_session_id) |rsid| {
                    state.rememberBinding(runtime_id, model, rsid, runner.binding_state) catch {};
                } else {
                    state.rememberBinding(runtime_id, model, null, runner.binding_state) catch {};
                }
                if (state.assistant_text.items.len > 0) {
                    state.appendTranscript("assistant", state.assistant_text.items);
                }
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
                    state.save();
                    return error.TunnelFailed;
                };
                const cp_kind = runner.checkpoint_kind orelse "permission";
                if (std.mem.eql(u8, cp_kind, "question")) {
                    const prompt = runner.pending_question_prompt orelse "";
                    const answer = callbacks.request_question(callbacks.ctx, alloc, prompt) catch |err| {
                        if (err == error.Cancelled) {
                            state.save();
                            return .{ .cancelled = true, .assistant_text = &.{} };
                        }
                        return error.TunnelFailed;
                    };
                    defer alloc.free(answer);
                    if (runner.answer_id) |old| alloc.free(old);
                    runner.answer_id = alloc.dupe(u8, cp_id) catch return error.OutOfMemory;
                    if (runner.answer_text) |old| alloc.free(old);
                    runner.answer_text = try alloc.dupe(u8, answer);
                    runner.answer_decision = null;
                    pending_answer = .{
                        .checkpoint_id = runner.answer_id.?,
                        .kind = .question,
                        .answer = runner.answer_text.?,
                    };
                } else {
                    const allowed = callbacks.request_permission(
                        callbacks.ctx,
                        alloc,
                        runner.pending_permission_tool orelse "tool",
                        runner.pending_permission_summary orelse "",
                    ) catch |err| {
                        if (err == error.Cancelled) {
                            state.save();
                            return .{ .cancelled = true, .assistant_text = &.{} };
                        }
                        return error.TunnelFailed;
                    };
                    if (runner.answer_id) |old| alloc.free(old);
                    runner.answer_id = alloc.dupe(u8, cp_id) catch return error.OutOfMemory;
                    if (runner.answer_text) |old| alloc.free(old);
                    runner.answer_text = null;
                    runner.answer_decision = if (allowed) "allow" else "deny";
                    pending_answer = .{
                        .checkpoint_id = runner.answer_id.?,
                        .kind = .permission,
                        .decision = runner.answer_decision,
                    };
                }
                if (runner.runtime_session_id) |rsid| {
                    state.rememberBinding(runtime_id, model, rsid, "live") catch {};
                }
                state.save();
                continue;
            },
            .failed => {
                const code = runner.failed_code orelse "runtime_failed";
                if (std.mem.eql(u8, code, "session_expired") and !reseeded and pending_answer == null) {
                    reseeded = true;
                    handoff = .transcript;
                    callbacks.on_notice(callbacks.ctx, "Native session expired; reseeding with a handoff transcript.") catch {};
                    continue;
                }
                const message = runner.failed_message orelse "";
                const display = alloc.print("{s}: {s}", .{ code, message }) catch null;
                if (display) |d| {
                    defer alloc.free(d);
                    callbacks.on_notice(callbacks.ctx, d) catch {};
                }
                state.save();
                return error.TunnelFailed;
            },
            .none => unreachable,
        }
    }
}

test "tunnel allowlist maps the three v1 models" {
    const opus = lookupOffer("claude-opus-5-5").?;
    try std.testing.expectEqual(RuntimeKind.claude_code, opus.runtime_kind);
    try std.testing.expectEqualStrings("anthropic/claude-opus-5-5", opus.model);
    try std.testing.expectEqual(RuntimeKind.muse_code, lookupOffer("gpt-6.3-astra").?.runtime_kind);
    try std.testing.expectEqual(RuntimeKind.muse_code, lookupOffer("muse-ember-1.1").?.runtime_kind);
    try std.testing.expect(lookupOffer("gpt-5.5") == null);
    try std.testing.expect(lookupOffer("constellation/auto") == null);
}

test "locality gate refuses shared hosts and allows loopback" {
    try std.testing.expect(!isLocalBaseUrl("https://infer.cxn.sh/api/v1"));
    try std.testing.expect(!isLocalBaseUrl("https://router.cxn.sh"));
    try std.testing.expect(isLocalBaseUrl("http://127.0.0.1:8080/api/v1"));
    try std.testing.expect(isLocalBaseUrl("http://localhost:9000"));
    try std.testing.expect(!isLocalBaseUrl("https://appliance.example.com"));
}

test "runtime selection parses aliases and off" {
    try std.testing.expectEqual(RuntimeKind.claude_code, RuntimeKind.parse("claude").?);
    try std.testing.expectEqual(RuntimeKind.muse_code, RuntimeKind.parse("muse-code").?);
    try std.testing.expectEqual(RuntimeKind.off, RuntimeKind.parse("").?);
    try std.testing.expect(RuntimeKind.parse("bogus") == null);
}
