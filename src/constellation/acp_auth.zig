//! ACP authentication for `cxn`: the `authMethods` it advertises, the
//! `authenticate` method, and which requests need a Constellation Router API
//! key. The server in `src/acp/` calls these through downstream hooks; fx mode
//! never reaches them and keeps advertising `"authMethods":[]`.
const std = @import("std");
const runtime = @import("runtime.zig");

const Allocator = std.mem.Allocator;

pub const method_id = "cxn-login";

/// ACP's "Authentication required" error code. T3 Code and other clients read
/// it as "show the sign-in methods from initialize".
pub const auth_required_code: i64 = -32000;
pub const auth_required_message =
    "Authentication required: cxn needs a Constellation Router API key. Run `cxn login`, set CXN_API_KEY, or write ~/.fx/constellation.json.";
pub const unknown_method_message = "Unknown authentication method";

/// The terminal method: the client relaunches `cxn` with `args` appended (or,
/// per the ACP registry, in place of the launch args) in an interactive
/// terminal, and treats exit code 0 as signed in. `cxn acp login`,
/// `cxn login`, and `cxn --login` all run `src/constellation/login.zig`.
const terminal_methods_json =
    \\[{"id":"cxn-login","name":"Constellation API key","description":"Paste a Constellation Router API key; cxn saves it to ~/.fx/constellation.json","type":"terminal","args":["login"],"env":{}}]
;
const no_methods_json = "[]";

/// True when `clientCapabilities` says the client can run a terminal sign-in:
/// `auth.terminal` is `true` (ACP v1) or an object (v2), or
/// `_meta["terminal-auth"]` is `true`, the legacy form the ACP Registry
/// validator still sends.
pub fn clientSupportsTerminalAuth(capabilities: std.json.Value) bool {
    if (capabilities != .object) return false;
    if (capabilities.object.get("auth")) |auth| if (auth == .object) {
        if (auth.object.get("terminal")) |terminal| switch (terminal) {
            .bool => |enabled| if (enabled) return true,
            .object => return true,
            else => {},
        };
    };
    if (capabilities.object.get("_meta")) |meta| if (meta == .object) {
        if (meta.object.get("terminal-auth")) |value| {
            if (value == .bool and value.bool) return true;
        }
    };
    return false;
}

/// The `authMethods` JSON array for `initialize`. The ACP auth spec lets an
/// agent offer a terminal method only to a client that declared terminal
/// auth, and cxn has no other kind of sign-in (no browser flow and no
/// agent-run `authenticate` that could collect a key), so every other client
/// gets `[]` and relies on CXN_API_KEY or ~/.fx/constellation.json. The
/// method is offered even when a key already resolves, so a person can sign in
/// again with another key. A host-managed process never needs a key, and a
/// legacy backend probe (`runtime.isNonConstellationBackendProbe`) can never
/// use one, so neither is offered a sign-in.
pub fn authMethodsJson(cxn_mode: bool, host_managed: bool, client_terminal_auth: bool) []const u8 {
    return authMethodsFor(cxn_mode, host_managed, client_terminal_auth, runtime.isNonConstellationBackendProbe());
}

fn authMethodsFor(cxn_mode: bool, host_managed: bool, client_terminal_auth: bool, backend_probe: bool) []const u8 {
    if (!cxn_mode or host_managed or !client_terminal_auth or backend_probe) return no_methods_json;
    return terminal_methods_json;
}

/// True when `initialize` may succeed without a credential so the client can
/// read `authMethods`. A legacy backend probe (`FX_PROVIDER=codex` or `grok`)
/// resolves no credential however a person signs in, so its `initialize`
/// keeps failing with the missing-credential error, as before sign-in existed.
pub fn keylessInitializeAllowed() bool {
    return keylessInitializeAllowedFor(runtime.isCxnMode(), runtime.isNonConstellationBackendProbe());
}

fn keylessInitializeAllowedFor(cxn_mode: bool, backend_probe: bool) bool {
    return cxn_mode and !backend_probe;
}

/// ACP requests that run or restore a session, which cannot work without a
/// key. `session/list` and `session/close` stay available signed out.
pub fn gatesMethod(method: []const u8) bool {
    inline for (.{
        "session/new",
        "session/load",
        "session/resume",
        "session/prompt",
        "session/set_config_option",
    }) |gated| {
        if (std.mem.eql(u8, method, gated)) return true;
    }
    return false;
}

/// True when this cxn process has to find a Constellation Router API key
/// itself: not fx mode, not host-managed, and no key passed on the command
/// line.
pub fn keyRequired(host_managed: bool, credential_override: ?[]const u8) bool {
    return runtime.isCxnMode() and !host_managed and credential_override == null;
}

/// True when a key is required and none resolves now. It reads the key file
/// on every call, so while the process has no key, the first `cxn login` that
/// another process runs, such as the terminal T3 Code opens, takes effect
/// without a restart. Once a key is adopted, a later login with another key
/// needs an `authenticate` call or a reconnect. A legacy backend probe never
/// gets a Constellation credential, so its key always counts as missing.
pub fn keyMissing(alloc: Allocator, host_managed: bool, credential_override: ?[]const u8) bool {
    if (!keyRequired(host_managed, credential_override)) return false;
    return runtime.isNonConstellationBackendProbe() or !runtime.hasConfiguredApiKey(alloc);
}

pub const AuthenticateRequest = union(enum) {
    cxn_login,
    unknown_method,
};

/// Reads `methodId` from `authenticate` params. Anything but the method cxn
/// advertises, including missing or malformed params, is unknown.
pub fn parseAuthenticateRequest(alloc: Allocator, params: ?[]const u8) Allocator.Error!AuthenticateRequest {
    const raw = params orelse return .unknown_method;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unknown_method,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return .unknown_method;
    const value = parsed.value.object.get("methodId") orelse return .unknown_method;
    if (value != .string) return .unknown_method;
    return if (std.mem.eql(u8, value.string, method_id)) .cxn_login else .unknown_method;
}

fn parseCapabilities(alloc: Allocator, json: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, json, .{});
}

test "constellation.acp_auth detects terminal auth in every client form" {
    const alloc = std.testing.allocator;
    const supported = [_][]const u8{
        \\{"auth":{"terminal":true}}
        ,
        \\{"auth":{"terminal":{}}}
        ,
        \\{"terminal":true,"fs":{"readTextFile":true,"writeTextFile":true},"_meta":{"terminal_output":true,"terminal-auth":true}}
        ,
        \\{"auth":{"terminal":false},"_meta":{"terminal-auth":true}}
        ,
    };
    for (supported) |json| {
        var parsed = try parseCapabilities(alloc, json);
        defer parsed.deinit();
        try std.testing.expect(clientSupportsTerminalAuth(parsed.value));
    }
    const unsupported = [_][]const u8{
        \\{}
        ,
        \\{"terminal":true}
        ,
        \\{"auth":{"terminal":false}}
        ,
        \\{"auth":{"terminal":"yes"}}
        ,
        \\{"auth":true}
        ,
        \\{"_meta":{"terminal-auth":"true"}}
        ,
        \\{"_meta":{"terminal_auth":true}}
        ,
        \\[]
        ,
    };
    for (unsupported) |json| {
        var parsed = try parseCapabilities(alloc, json);
        defer parsed.deinit();
        try std.testing.expect(!clientSupportsTerminalAuth(parsed.value));
    }
}

test "constellation.acp_auth advertises the terminal method only in cxn mode to capable clients" {
    try std.testing.expectEqualStrings("[]", authMethodsJson(false, false, true));
    try std.testing.expectEqualStrings("[]", authMethodsJson(true, true, true));
    try std.testing.expectEqualStrings("[]", authMethodsJson(true, false, false));
    try std.testing.expectEqualStrings("[]", authMethodsFor(true, false, true, true));
    try std.testing.expectEqualStrings(terminal_methods_json, authMethodsFor(true, false, true, false));
    const methods = authMethodsFor(true, false, true, false);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, methods, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.array.items.len);
    const method = parsed.value.array.items[0].object;
    try std.testing.expectEqualStrings(method_id, method.get("id").?.string);
    try std.testing.expectEqualStrings("terminal", method.get("type").?.string);
    try std.testing.expectEqualStrings("login", method.get("args").?.array.items[0].string);
    try std.testing.expect(method.get("name").?.string.len > 0);
    try std.testing.expectEqual(@as(usize, 0), method.get("env").?.object.count());
}

test "constellation.acp_auth keeps the missing-credential error for legacy backend probes" {
    try std.testing.expect(keylessInitializeAllowedFor(true, false));
    try std.testing.expect(!keylessInitializeAllowedFor(true, true));
    try std.testing.expect(!keylessInitializeAllowedFor(false, false));
    try std.testing.expect(!keylessInitializeAllowedFor(false, true));
}

test "constellation.acp_auth gates only session-running requests" {
    for ([_][]const u8{ "session/new", "session/load", "session/resume", "session/prompt", "session/set_config_option" }) |method| {
        try std.testing.expect(gatesMethod(method));
    }
    for ([_][]const u8{ "initialize", "authenticate", "session/list", "session/close", "session/cancel", "session/set_mode", "session/newer" }) |method| {
        try std.testing.expect(!gatesMethod(method));
    }
}

test "constellation.acp_auth parses authenticate method ids" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(AuthenticateRequest.cxn_login, try parseAuthenticateRequest(alloc,
        \\{"methodId":"cxn-login"}
    ));
    try std.testing.expectEqual(AuthenticateRequest.unknown_method, try parseAuthenticateRequest(alloc,
        \\{"methodId":"other"}
    ));
    try std.testing.expectEqual(AuthenticateRequest.unknown_method, try parseAuthenticateRequest(alloc,
        \\{"methodId":7}
    ));
    try std.testing.expectEqual(AuthenticateRequest.unknown_method, try parseAuthenticateRequest(alloc, "{}"));
    try std.testing.expectEqual(AuthenticateRequest.unknown_method, try parseAuthenticateRequest(alloc, "not json"));
    try std.testing.expectEqual(AuthenticateRequest.unknown_method, try parseAuthenticateRequest(alloc, null));
}
