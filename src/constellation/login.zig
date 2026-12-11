//! `cxn login` and `cxn logout`: save or remove the Constellation Router API
//! key in `~/.fx/constellation.json`. This is the program ACP's terminal auth
//! method runs (`acp_auth.zig`), so it exits 0 only when a key was saved.
const std = @import("std");
const io_mod = @import("../core/shared/io.zig");
const secret = @import("../core/auth/secret.zig");
const runtime = @import("runtime.zig");
const catalog = @import("catalog.zig");

const Allocator = std.mem.Allocator;

/// Longest key accepted, matching the masked paste prompt's limit.
const max_key_bytes: usize = 8 * 1024;
/// How long `cxn login` waits for the router to answer the key check.
const verify_timeout_ms: i64 = 10_000;

pub const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;
pub const ReadMaskedKeyFn = *const fn (?*anyopaque, Allocator, WriteFn, ?*anyopaque) anyerror![]u8;
pub const TerminalAvailableFn = *const fn (?*anyopaque) bool;

/// The CLI's output and terminal services. The CLI owns the masked prompt, so
/// this module reads hidden input through it instead of a copy.
pub const Deps = struct {
    stdout_ctx: ?*anyopaque = null,
    stderr_ctx: ?*anyopaque = null,
    setup_ctx: ?*anyopaque = null,
    write_stdout: WriteFn,
    write_stderr: WriteFn,
    read_masked_key: ReadMaskedKeyFn,
    terminal_available: TerminalAvailableFn,
};

pub const Outcome = enum { success, failure, usage };

pub const login_help =
    \\cxn login
    \\
    \\Save a Constellation Router API key to ~/.fx/constellation.json
    \\
    \\Usage:
    \\  cxn login [--stdin]
    \\
    \\Options:
    \\  --stdin  Read the key from the first line of standard input instead of a hidden prompt
    \\
    \\cxn checks the key with Constellation Router before it saves it. A key the
    \\router rejects is not saved; if the router cannot be reached, the key is
    \\saved with a warning. CXN_API_KEY and CONSTELLATION_API_KEY take precedence
    \\over the saved key. `cxn --login` and `cxn acp login` run the same command.
    \\
;

pub const logout_help =
    \\cxn logout
    \\
    \\Remove the saved Constellation Router API key
    \\
    \\Usage:
    \\  cxn logout
    \\
    \\Removes "api_key" from ~/.fx/constellation.json and keeps every other setting.
    \\
;

const login_usage = "usage: cxn login [--stdin]\n";
const logout_usage = "usage: cxn logout\n";

fn isLoginToken(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "login") or std.mem.eql(u8, arg, "--login");
}

/// Routes cxn's other spellings of login to `login`. The terminal method in
/// `acp_auth.zig` advertises args `["login"]`, so the ACP Registry, which runs
/// them in place of the launch args, runs `cxn login`, and T3 Code, which
/// appends them to `cxn acp`, runs `cxn acp login`, routed here. `--login ...`
/// and `acp ... --login` are extra aliases no client generates. Returns `args`
/// unchanged otherwise, or when the routed list does not fit in `buf`, where
/// the result lives.
pub fn routeLoginArgs(args: []const [:0]const u8, buf: [][:0]const u8) []const [:0]const u8 {
    if (args.len == 0) return args;
    const token_index: usize = if (std.mem.eql(u8, args[0], "--login"))
        0
    else if (std.mem.eql(u8, args[0], "acp") and args.len > 1 and isLoginToken(args[1]))
        1
    else if (std.mem.eql(u8, args[0], "acp") and isLoginToken(args[args.len - 1]))
        args.len - 1
    else
        return args;
    const rest = args[token_index + 1 ..];
    if (rest.len + 1 > buf.len) return args;
    buf[0] = "login";
    @memcpy(buf[1 .. rest.len + 1], rest);
    return buf[0 .. rest.len + 1];
}

pub const MergeError = Allocator.Error || error{ExistingConfigNotObject};

/// The new `constellation.json` text: `existing` with `api_key` set to
/// `api_key`, or removed when it is null, the legacy `apiKey` dropped, and
/// every other field kept in order with its numbers as written. A missing or
/// empty file starts from `{}`. Caller owns the returned bytes, which can hold
/// the key, and frees them with `secret.zeroAndFree`.
pub fn mergeApiKey(alloc: Allocator, existing: ?[]const u8, api_key: ?[]const u8) MergeError![]u8 {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var merged: std.json.ObjectMap = .empty;
    if (api_key) |key| try merged.put(a, "api_key", .{ .string = key });
    const text = std.mem.trim(u8, existing orelse "", " \t\r\n");
    if (text.len > 0) {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{
            .parse_numbers = false,
            // Strings without escapes point into `existing`, which the
            // caller wipes, instead of into unwiped arena copies.
            .allocate = .alloc_if_needed,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ExistingConfigNotObject,
        };
        if (parsed != .object) return error.ExistingConfigNotObject;
        var it = parsed.object.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            if (std.mem.eql(u8, name, "api_key") or std.mem.eql(u8, name, "apiKey")) continue;
            try merged.put(a, name, entry.value_ptr.*);
        }
    }

    // Sized so the text rarely outgrows it: a grown buffer frees the old one
    // without wiping it.
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, 2 * text.len + (if (api_key) |key| key.len else 0) + 256);
    errdefer secret.zeroAndFree(alloc, out.writer.buffer);
    std.json.Stringify.value(std.json.Value{ .object = merged }, .{ .whitespace = .indent_2 }, &out.writer) catch
        return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    // toOwnedSlice can move the buffer and free the old one unwiped.
    const owned = try alloc.dupe(u8, out.written());
    secret.zeroAndFree(alloc, out.writer.buffer);
    return owned;
}

/// A trimmed key that fits in an HTTP header, or null.
fn cleanKey(raw: []const u8) ?[]const u8 {
    const key = std.mem.trim(u8, raw, " \t\r\n");
    if (key.len == 0) return null;
    for (key) |byte| if (byte < 0x21 or byte > 0x7e) return null;
    return key;
}

fn writeOut(deps: Deps, text: []const u8) !void {
    try deps.write_stdout(deps.stdout_ctx, text);
}

fn writeErr(deps: Deps, text: []const u8) !void {
    try deps.write_stderr(deps.stderr_ctx, text);
}

fn writeErrFmt(alloc: Allocator, deps: Deps, comptime fmt: []const u8, args: anytype) !void {
    const text = try alloc.print(fmt, args);
    defer alloc.free(text);
    try writeErr(deps, text);
}

fn warnIfEnvKeyWins(alloc: Allocator, deps: Deps) !void {
    const name = runtime.primaryEnvApiKeyName() orelse return;
    try writeErrFmt(alloc, deps, "cxn login: warning: {s} is set and takes precedence over " ++ runtime.config_file_display_path ++ "\n", .{name});
}

/// After logout the file holds no key, so a primary key variable or the
/// `CONSTELLATION_ROUTER_API_KEY` fallback still signs cxn in.
fn warnIfEnvKeyRemains(alloc: Allocator, deps: Deps) !void {
    const name = runtime.primaryEnvApiKeyName() orelse runtime.fallbackEnvApiKeyName() orelse return;
    try writeErrFmt(alloc, deps, "cxn logout: warning: {s} is set, so cxn still has a Constellation Router API key; unset it to sign out\n", .{name});
}

/// Reads one line from standard input. Caller owns the bytes and frees them
/// with `secret.zeroAndFree`.
fn readStdinLine(alloc: Allocator) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    defer if (line.capacity > 0) secret.zeroAndFree(alloc, line.allocatedSlice());
    while (true) {
        var byte: [1]u8 = undefined;
        if (try std.posix.read(std.posix.STDIN_FILENO, &byte) == 0) break;
        if (byte[0] == '\n') break;
        if (line.items.len >= max_key_bytes) return error.KeyTooLong;
        try line.append(alloc, byte[0]);
    }
    return alloc.dupe(u8, line.items);
}

fn homeDir() ?[]const u8 {
    const home = io_mod.getenv("HOME") orelse return null;
    return if (home.len > 0) home else null;
}

pub fn runLogin(alloc: Allocator, args: []const [:0]const u8, deps: Deps) !Outcome {
    var from_stdin = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--stdin")) {
            from_stdin = true;
        } else {
            // The value is never printed: a mistaken `cxn login "$KEY"` would
            // copy the key into a log.
            try writeErr(deps, "cxn login: unexpected argument; the key is read from a hidden prompt or `--stdin`\n" ++ login_usage);
            return .usage;
        }
    }
    const home = homeDir() orelse {
        try writeErr(deps, "cxn login: HOME is not set, so there is nowhere to save the key\n");
        return .failure;
    };
    // Fail before asking for a key that could not be saved. `saveKey` reads
    // the file again and refuses the same way.
    if (!try configRewritable(alloc, deps, home, "cxn login")) return .failure;

    const raw_key = if (from_stdin)
        readStdinLine(alloc) catch |err| {
            try writeErrFmt(alloc, deps, "cxn login: could not read the key from standard input ({s})\n", .{@errorName(err)});
            return .failure;
        }
    else blk: {
        if (!deps.terminal_available(deps.setup_ctx)) {
            try writeErr(deps, "cxn login: an interactive terminal is required; pipe the key with `cxn login --stdin`\n");
            return .failure;
        }
        try writeErr(deps, "Paste Constellation Router API key (input hidden): ");
        const typed = deps.read_masked_key(deps.setup_ctx, alloc, deps.write_stderr, deps.stderr_ctx) catch {
            try writeErr(deps, "\ncxn login: no key was entered; nothing was saved\n");
            return .failure;
        };
        try writeErr(deps, "\n");
        break :blk typed;
    };
    defer secret.zeroAndFree(alloc, raw_key);
    const key = cleanKey(raw_key) orelse {
        try writeErr(deps, "cxn login: the key is empty or contains spaces or control characters; nothing was saved\n");
        return .failure;
    };

    const base_url = runtime.resolveBaseUrl();
    const host = runtime.shortRouterHost(base_url);
    switch (try catalog.checkApiKey(alloc, base_url, key, verify_timeout_ms)) {
        .accepted => {},
        .rejected => |status| {
            try writeErrFmt(alloc, deps, "cxn login: Constellation Router at {s} rejected the key (HTTP {d}); nothing was saved\n", .{ host, @backingInt(status) });
            return .failure;
        },
        .unverified => |category| {
            try writeErrFmt(alloc, deps, "cxn login: warning: could not check the key with Constellation Router at {s} ({s}); saving it anyway\n", .{ host, @tagName(category) });
        },
    }

    if (!try saveKey(alloc, deps, home, key, "cxn login")) return .failure;
    try writeOut(deps, "Saved the Constellation Router API key to " ++ runtime.config_file_display_path ++ ".\n");
    try warnIfEnvKeyWins(alloc, deps);
    return .success;
}

pub fn runLogout(alloc: Allocator, args: []const [:0]const u8, deps: Deps) !Outcome {
    if (args.len > 0) {
        try writeErr(deps, "cxn logout: takes no arguments\n" ++ logout_usage);
        return .usage;
    }
    const home = homeDir() orelse {
        try writeErr(deps, "cxn logout: HOME is not set\n");
        return .failure;
    };
    return logoutAt(alloc, deps, home);
}

fn logoutAt(alloc: Allocator, deps: Deps, home: []const u8) !Outcome {
    const read = try runtime.readConstellationConfigStrictAlloc(alloc, home);
    const has_key = switch (read) {
        .missing => false,
        .unreadable, .too_large => {
            try reportUnreadableConfig(alloc, deps, read, "cxn logout");
            return .failure;
        },
        .bytes => |bytes| has: {
            defer secret.zeroAndFree(alloc, bytes);
            break :has hasSavedKey(alloc, bytes);
        },
    };
    if (!has_key) {
        try writeOut(deps, "No Constellation Router API key is saved in " ++ runtime.config_file_display_path ++ ".\n");
        try warnIfEnvKeyRemains(alloc, deps);
        return .success;
    }
    if (!try saveKey(alloc, deps, home, null, "cxn logout")) return .failure;
    try writeOut(deps, "Removed the Constellation Router API key from " ++ runtime.config_file_display_path ++ ".\n");
    try warnIfEnvKeyRemains(alloc, deps);
    return .success;
}

/// False, after reporting why, when the config file exists but cannot be read.
fn configRewritable(alloc: Allocator, deps: Deps, home: []const u8, command: []const u8) !bool {
    const read = try runtime.readConstellationConfigStrictAlloc(alloc, home);
    switch (read) {
        .missing => return true,
        .unreadable, .too_large => {
            try reportUnreadableConfig(alloc, deps, read, command);
            return false;
        },
        .bytes => |bytes| {
            secret.zeroAndFree(alloc, bytes);
            return true;
        },
    }
}

/// Reports a config file that exists but that `read` could not load.
fn reportUnreadableConfig(alloc: Allocator, deps: Deps, read: runtime.ConfigFileRead, command: []const u8) !void {
    const reason = switch (read) {
        .too_large => "is 256 KiB or larger",
        else => "cannot be read",
    };
    try writeErrFmt(alloc, deps, "{s}: " ++ runtime.config_file_display_path ++ " exists but {s}; nothing was changed. Fix or remove it first\n", .{ command, reason });
}

fn hasSavedKey(alloc: Allocator, bytes: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    return parsed.value.object.get("api_key") != null or parsed.value.object.get("apiKey") != null;
}

/// Writes `key` (or removes the saved key when null) into the config file,
/// keeping its other fields. Reports a failure and returns false, leaving a
/// file it cannot read or parse untouched.
fn saveKey(alloc: Allocator, deps: Deps, home: []const u8, key: ?[]const u8, command: []const u8) !bool {
    const read = try runtime.readConstellationConfigStrictAlloc(alloc, home);
    const existing: ?[]u8 = switch (read) {
        .missing => null,
        .unreadable, .too_large => {
            try reportUnreadableConfig(alloc, deps, read, command);
            return false;
        },
        .bytes => |bytes| bytes,
    };
    defer if (existing) |bytes| secret.zeroAndFree(alloc, bytes);
    const merged = mergeApiKey(alloc, existing, key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ExistingConfigNotObject => {
            try writeErrFmt(alloc, deps, "{s}: " ++ runtime.config_file_display_path ++ " is not a JSON object; fix or remove it first\n", .{command});
            return false;
        },
    };
    defer secret.zeroAndFree(alloc, merged);
    runtime.writeConstellationConfig(alloc, home, merged) catch |err| {
        try writeErrFmt(alloc, deps, "{s}: could not write " ++ runtime.config_file_display_path ++ " ({s})\n", .{ command, @errorName(err) });
        return false;
    };
    return true;
}

test "constellation.login merge sets api_key, drops apiKey, and keeps other fields" {
    const alloc = std.testing.allocator;
    const existing =
        \\{"apiKey":"old","secondary_models":{"evaluator":"constellation/smart","fallback_pool":["a","b"]},"error_handling":{"max_recovery_attempts":3,"ratio":1.50},"api_key":"older"}
    ;
    const merged = try mergeApiKey(alloc, existing, "new-key");
    defer secret.zeroAndFree(alloc, merged);
    try std.testing.expectEqualStrings(
        \\{
        \\  "api_key": "new-key",
        \\  "secondary_models": {
        \\    "evaluator": "constellation/smart",
        \\    "fallback_pool": [
        \\      "a",
        \\      "b"
        \\    ]
        \\  },
        \\  "error_handling": {
        \\    "max_recovery_attempts": 3,
        \\    "ratio": 1.50
        \\  }
        \\}
        \\
    , merged);
}

test "constellation.login merge starts empty files and removes the key on logout" {
    const alloc = std.testing.allocator;
    {
        const merged = try mergeApiKey(alloc, null, "k");
        defer secret.zeroAndFree(alloc, merged);
        try std.testing.expectEqualStrings("{\n  \"api_key\": \"k\"\n}\n", merged);
    }
    {
        const merged = try mergeApiKey(alloc, "  \n", "k\"q");
        defer secret.zeroAndFree(alloc, merged);
        try std.testing.expectEqualStrings("{\n  \"api_key\": \"k\\\"q\"\n}\n", merged);
    }
    {
        const merged = try mergeApiKey(alloc,
            \\{"api_key":"k","apiKey":"j","error_handling":{"handle_refusals":true}}
        , null);
        defer secret.zeroAndFree(alloc, merged);
        try std.testing.expectEqualStrings("{\n  \"error_handling\": {\n    \"handle_refusals\": true\n  }\n}\n", merged);
    }
    try std.testing.expectError(error.ExistingConfigNotObject, mergeApiKey(alloc, "[1]", "k"));
    try std.testing.expectError(error.ExistingConfigNotObject, mergeApiKey(alloc, "{not json", "k"));
}

test "constellation.login routes every login spelling to the login command" {
    var buf: [8][:0]const u8 = undefined;
    const cases = [_]struct { in: []const [:0]const u8, out: []const [:0]const u8 }{
        .{ .in = &.{"--login"}, .out = &.{"login"} },
        .{ .in = &.{ "--login", "--stdin" }, .out = &.{ "login", "--stdin" } },
        .{ .in = &.{ "acp", "login" }, .out = &.{"login"} },
        .{ .in = &.{ "acp", "--login" }, .out = &.{"login"} },
        .{ .in = &.{ "acp", "login", "--stdin" }, .out = &.{ "login", "--stdin" } },
        .{ .in = &.{ "acp", "--model", "constellation/auto", "login" }, .out = &.{"login"} },
        .{ .in = &.{ "login", "--stdin" }, .out = &.{ "login", "--stdin" } },
        .{ .in = &.{"acp"}, .out = &.{"acp"} },
        .{ .in = &.{ "acp", "--model", "login", "x" }, .out = &.{ "acp", "--model", "login", "x" } },
        .{ .in = &.{ "ask", "--login" }, .out = &.{ "ask", "--login" } },
        .{ .in = &.{}, .out = &.{} },
    };
    for (cases) |case| {
        const routed = routeLoginArgs(case.in, &buf);
        try std.testing.expectEqual(case.out.len, routed.len);
        for (case.out, routed) |want, got| try std.testing.expectEqualStrings(want, got);
    }
}

test "constellation.login rejects keys that cannot go in a header" {
    try std.testing.expectEqualStrings("abc", cleanKey("  abc\r\n").?);
    try std.testing.expect(cleanKey("") == null);
    try std.testing.expect(cleanKey(" \n") == null);
    try std.testing.expect(cleanKey("a b") == null);
    try std.testing.expect(cleanKey("a\x1bb") == null);
}

test "constellation.login writes a private config file and keeps other fields" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const first = try mergeApiKey(alloc, null, "first");
    defer secret.zeroAndFree(alloc, first);
    try runtime.writeConstellationConfig(alloc, home, first);

    const existing = (try runtime.readConstellationConfigAlloc(alloc, home)).?;
    defer secret.zeroAndFree(alloc, existing);
    try std.testing.expectEqualStrings(first, existing);

    const io = io_mod.getIo();
    var file = try tmp.dir.openFile(io, ".fx/constellation.json", .{});
    defer file.close(io);
    const stat = try file.stat(io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

const TestOutput = struct {
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,

    fn deinit(self: *TestOutput) void {
        self.stdout.deinit(std.testing.allocator);
        self.stderr.deinit(std.testing.allocator);
    }

    fn deps(self: *TestOutput) Deps {
        return .{
            .stdout_ctx = &self.stdout,
            .stderr_ctx = &self.stderr,
            .write_stdout = append,
            .write_stderr = append,
            .read_masked_key = noMaskedKey,
            .terminal_available = noTerminal,
        };
    }

    fn append(ctx: ?*anyopaque, text: []const u8) anyerror!void {
        const list: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx.?));
        try list.appendSlice(std.testing.allocator, text);
    }

    fn noMaskedKey(_: ?*anyopaque, _: Allocator, _: WriteFn, _: ?*anyopaque) anyerror![]u8 {
        return error.NoTerminal;
    }

    fn noTerminal(_: ?*anyopaque) bool {
        return false;
    }
};

fn expectConfigBytes(dir: std.Io.Dir, want: []const u8) !void {
    const io = io_mod.getIo();
    var file = try dir.openFile(io, ".fx/constellation.json", .{});
    defer file.close(io);
    const got = try io_mod.readFileToEnd(std.testing.allocator, &file, 1024 * 1024);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "constellation.login never echoes an argument, which can be a key" {
    var out: TestOutput = .{};
    defer out.deinit();
    try std.testing.expectEqual(Outcome.usage, try runLogin(std.testing.allocator, &.{"sk-live-secret"}, out.deps()));
    try std.testing.expectEqual(Outcome.usage, try runLogout(std.testing.allocator, &.{"sk-live-secret"}, out.deps()));
    try std.testing.expect(std.mem.find(u8, out.stderr.items, "sk-live-secret") == null);
    try std.testing.expect(std.mem.find(u8, out.stderr.items, login_usage) != null);
    try std.testing.expect(std.mem.find(u8, out.stderr.items, logout_usage) != null);
    try std.testing.expectEqual(@as(usize, 0), out.stdout.items.len);
}

test "constellation.login refuses to rewrite a config file it cannot read" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    // Too large: the key and other settings past the limit stay as written.
    const oversized = try alloc.alloc(u8, 300 * 1024);
    defer alloc.free(oversized);
    @memset(oversized, ' ');
    const head = "{\"api_key\":\"old\",\"error_handling\":{\"max_recovery_attempts\":5}";
    @memcpy(oversized[0..head.len], head);
    oversized[oversized.len - 1] = '}';
    try tmp.dir.createDirPath(io, ".fx");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/constellation.json", .data = oversized });
    {
        var out: TestOutput = .{};
        defer out.deinit();
        try std.testing.expect(!try saveKey(alloc, out.deps(), home, "new", "cxn login"));
        try std.testing.expectEqual(Outcome.failure, try logoutAt(alloc, out.deps(), home));
        try std.testing.expect(std.mem.find(u8, out.stderr.items, "cxn login: ~/.fx/constellation.json exists but is 256 KiB or larger; nothing was changed") != null);
        try std.testing.expect(std.mem.find(u8, out.stderr.items, "cxn logout: ~/.fx/constellation.json exists but is 256 KiB or larger; nothing was changed") != null);
        try std.testing.expectEqual(@as(usize, 0), out.stdout.items.len);
    }
    try expectConfigBytes(tmp.dir, oversized);

    // Unreadable: a directory where the file should be.
    try tmp.dir.deleteFile(io, ".fx/constellation.json");
    try tmp.dir.createDirPath(io, ".fx/constellation.json");
    {
        var out: TestOutput = .{};
        defer out.deinit();
        try std.testing.expect(!try configRewritable(alloc, out.deps(), home, "cxn login"));
        try std.testing.expect(!try saveKey(alloc, out.deps(), home, "new", "cxn login"));
        try std.testing.expectEqual(Outcome.failure, try logoutAt(alloc, out.deps(), home));
        try std.testing.expect(std.mem.find(u8, out.stderr.items, "cxn logout: ~/.fx/constellation.json exists but cannot be read; nothing was changed") != null);
    }
    try tmp.dir.deleteDir(io, ".fx/constellation.json");

    // Unreadable: a file with no read permission, which root can still read.
    if (comptime @import("builtin").target.os.tag == .windows) return;
    const settings = "{\"api_key\":\"old\",\"error_handling\":{\"max_recovery_attempts\":5}}";
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/constellation.json", .data = settings });
    try tmp.dir.setFilePermissions(io, ".fx/constellation.json", .fromMode(0o000), .{});
    const still_readable = switch (try runtime.readConstellationConfigStrictAlloc(alloc, home)) {
        .bytes => |bytes| readable: {
            secret.zeroAndFree(alloc, bytes);
            break :readable true;
        },
        else => false,
    };
    if (!still_readable) {
        var out: TestOutput = .{};
        defer out.deinit();
        try std.testing.expect(!try saveKey(alloc, out.deps(), home, "new", "cxn login"));
        try std.testing.expectEqual(Outcome.failure, try logoutAt(alloc, out.deps(), home));
        try std.testing.expect(std.mem.find(u8, out.stderr.items, "cxn login: ~/.fx/constellation.json exists but cannot be read; nothing was changed") != null);
    }
    try tmp.dir.setFilePermissions(io, ".fx/constellation.json", .fromMode(0o600), .{});
    try expectConfigBytes(tmp.dir, settings);
}

test "constellation.login logout removes only the key" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    {
        var out: TestOutput = .{};
        defer out.deinit();
        try std.testing.expectEqual(Outcome.success, try logoutAt(alloc, out.deps(), home));
        try std.testing.expectEqualStrings("No Constellation Router API key is saved in ~/.fx/constellation.json.\n", out.stdout.items);
    }
    try tmp.dir.createDirPath(io, ".fx");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/constellation.json", .data = "{\"api_key\":\"old\",\"error_handling\":{\"max_recovery_attempts\":5}}" });
    {
        var out: TestOutput = .{};
        defer out.deinit();
        try std.testing.expectEqual(Outcome.success, try logoutAt(alloc, out.deps(), home));
        try std.testing.expectEqualStrings("Removed the Constellation Router API key from ~/.fx/constellation.json.\n", out.stdout.items);
        try std.testing.expect(try configRewritable(alloc, out.deps(), home, "cxn login"));
    }
    try expectConfigBytes(tmp.dir, "{\n  \"error_handling\": {\n    \"max_recovery_attempts\": 5\n  }\n}\n");
}
