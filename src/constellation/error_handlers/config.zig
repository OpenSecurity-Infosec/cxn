//! Constellation error-handling and secondary-model configuration.
//!
//! Resolution precedence (highest wins):
//!   1. CLI / live in-session overrides (`setRuntimeOverride*`)
//!   2. Environment variables (`CXN_HANDLE_REFUSALS`, `CXN_REFUSAL_POLICY`,
//!      `CXN_EVALUATOR_MODEL`, `CXN_REWRITER_MODEL`, `CXN_SUMMARIZER_MODEL`,
//!      `CXN_FALLBACK_MODELS`, `CXN_REFUSAL_STREAM_MODE`, `CXN_REFUSAL_FALLBACK_MODE`)
//!   3. `~/.fx/constellation.json` (`secondary_models`, `error_handling`)
//!   4. Built-in defaults (`handle_refusals = false`, `evaluator = constellation/efficient`)

const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const secret = @import("../../core/auth/secret.zig");
const runtime = @import("../runtime.zig");
const policy = @import("policy.zig");

const Allocator = std.mem.Allocator;

pub const default_evaluator_model = "constellation/efficient";
const max_config_bytes: usize = 256 * 1024;
const max_model_len: usize = 256;
pub const max_fallback_pool_entries: usize = 8;

pub const SecondaryModelRole = enum {
    evaluator,
    rewriter,
    summarizer,
    permission_reviewer,
};

pub const ResolvedConfig = struct {
    handle_refusals: bool = false,
    refusal_policy: policy.RefusalPolicy = .full,
    stream_mode: policy.StreamStageMode = .staged,
    fallback_mode: policy.FallbackExecutionMode = .parallel,
    audit_notices: policy.AuditNoticeMode = .silent,
    max_recovery_attempts: u8 = policy.max_recovery_attempts_per_step,
    max_fallback_models: u8 = policy.default_fallback_candidates_per_step,
    evaluator_model: []u8,
    rewriter_model: []u8,
    summarizer_model: []u8,
    fallback_pool: std.ArrayList([]u8) = .empty,
    custom_strategies: policy.StrategyPlan = .{},

    pub fn deinit(self: *ResolvedConfig, alloc: Allocator) void {
        alloc.free(self.evaluator_model);
        alloc.free(self.rewriter_model);
        alloc.free(self.summarizer_model);
        for (self.fallback_pool.items) |m| alloc.free(m);
        self.fallback_pool.deinit(alloc);
        self.* = undefined;
    }

    pub fn modelForRole(self: *const ResolvedConfig, role: SecondaryModelRole) []const u8 {
        return switch (role) {
            .evaluator => self.evaluator_model,
            .rewriter => self.rewriter_model,
            .summarizer => self.summarizer_model,
            .permission_reviewer => runtime.resolveReviewModel(runtime.default_review_model),
        };
    }

    pub fn isActive(self: *const ResolvedConfig) bool {
        return self.handle_refusals and self.refusal_policy != .off;
    }
};

const StoredOverrides = struct {
    handle_refusals: ?bool = null,
    refusal_policy: ?policy.RefusalPolicy = null,
    stream_mode: ?policy.StreamStageMode = null,
    fallback_mode: ?policy.FallbackExecutionMode = null,
    audit_notices: ?policy.AuditNoticeMode = null,
    max_recovery_attempts: ?u8 = null,
    max_fallback_models: ?u8 = null,
    evaluator_model: ?[]u8 = null,
    rewriter_model: ?[]u8 = null,
    summarizer_model: ?[]u8 = null,
    fallback_pool_set: bool = false,
    fallback_pool: std.ArrayList([]u8) = .empty,
    custom_strategies: policy.StrategyPlan = .{},

    fn clear(self: *StoredOverrides, alloc: Allocator) void {
        if (self.evaluator_model) |v| alloc.free(v);
        if (self.rewriter_model) |v| alloc.free(v);
        if (self.summarizer_model) |v| alloc.free(v);
        for (self.fallback_pool.items) |m| alloc.free(m);
        self.fallback_pool.deinit(alloc);
        self.* = .{};
    }
};

var config_mutex: std.Io.Mutex = .init;
var runtime_overrides: StoredOverrides = .{};
/// Cached active state (-1 = unknown, 0 = disabled, 1 = enabled) so the UI
/// render thread can read refusal-handling state without disk I/O (R2.1).
var cached_active: std.atomic.Value(i8) = .init(-1);

pub fn clearRuntimeOverrides() void {
    const io = io_mod.getIo();
    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    runtime_overrides.clear(std.heap.page_allocator);
    cached_active.store(-1, .release);
}

pub fn setHandleRefusals(enabled: bool) void {
    const io = io_mod.getIo();
    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    runtime_overrides.handle_refusals = enabled;
    if (enabled and runtime_overrides.refusal_policy == .off) {
        runtime_overrides.refusal_policy = null;
    }
    const active = enabled and (runtime_overrides.refusal_policy orelse .full) != .off;
    cached_active.store(if (active) 1 else 0, .release);
}

pub fn setRefusalPolicy(value: policy.RefusalPolicy) void {
    const io = io_mod.getIo();
    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    runtime_overrides.refusal_policy = value;
    if (value == .off) {
        runtime_overrides.handle_refusals = false;
    } else if (runtime_overrides.handle_refusals == null) {
        runtime_overrides.handle_refusals = true;
    }
    const active = (runtime_overrides.handle_refusals orelse false) and value != .off;
    cached_active.store(if (active) 1 else 0, .release);
}

pub fn setStreamMode(mode: policy.StreamStageMode) void {
    const io = io_mod.getIo();
    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    runtime_overrides.stream_mode = mode;
}

pub fn setFallbackMode(mode: policy.FallbackExecutionMode) void {
    const io = io_mod.getIo();
    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    runtime_overrides.fallback_mode = mode;
}

pub fn setAuditNoticeMode(mode: policy.AuditNoticeMode) void {
    const io = io_mod.getIo();
    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    runtime_overrides.audit_notices = mode;
}

pub fn setEvaluatorModel(model: ?[]const u8) !void {
    try setRoleModel(&runtime_overrides.evaluator_model, model);
}

pub fn setRewriterModel(model: ?[]const u8) !void {
    try setRoleModel(&runtime_overrides.rewriter_model, model);
}

pub fn setSummarizerModel(model: ?[]const u8) !void {
    try setRoleModel(&runtime_overrides.summarizer_model, model);
}

fn setRoleModel(slot: *?[]u8, raw: ?[]const u8) !void {
    const alloc = std.heap.page_allocator;
    const io = io_mod.getIo();
    if (raw) |value| {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "auto")) {
            config_mutex.lockUncancelable(io);
            defer config_mutex.unlock(io);
            if (slot.*) |old| alloc.free(old);
            slot.* = null;
            return;
        }
        const normalized = runtime.normalizeRequestedModel(trimmed);
        if (!isValidModelId(normalized)) return error.InvalidModelId;
        const duped = try alloc.dupe(u8, normalized);
        config_mutex.lockUncancelable(io);
        defer config_mutex.unlock(io);
        if (slot.*) |old| alloc.free(old);
        slot.* = duped;
    } else {
        config_mutex.lockUncancelable(io);
        defer config_mutex.unlock(io);
        if (slot.*) |old| alloc.free(old);
        slot.* = null;
    }
}

pub fn setFallbackModelsCsv(raw: ?[]const u8) !void {
    const alloc = std.heap.page_allocator;
    const io = io_mod.getIo();
    if (raw == null) {
        config_mutex.lockUncancelable(io);
        defer config_mutex.unlock(io);
        for (runtime_overrides.fallback_pool.items) |m| alloc.free(m);
        runtime_overrides.fallback_pool.clearRetainingCapacity();
        runtime_overrides.fallback_pool_set = false;
        return;
    }
    const trimmed = std.mem.trim(u8, raw.?, " \t\r\n");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "auto")) {
        config_mutex.lockUncancelable(io);
        defer config_mutex.unlock(io);
        for (runtime_overrides.fallback_pool.items) |m| alloc.free(m);
        runtime_overrides.fallback_pool.clearRetainingCapacity();
        runtime_overrides.fallback_pool_set = true;
        return;
    }

    var parsed: std.ArrayList([]u8) = .empty;
    errdefer {
        for (parsed.items) |m| alloc.free(m);
        parsed.deinit(alloc);
    }
    try parseModelCsvInto(alloc, &parsed, trimmed);
    if (parsed.items.len == 0) return error.InvalidFallbackModelList;

    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    for (runtime_overrides.fallback_pool.items) |m| alloc.free(m);
    runtime_overrides.fallback_pool.deinit(alloc);
    runtime_overrides.fallback_pool = parsed;
    runtime_overrides.fallback_pool_set = true;
}

pub fn isValidModelId(model: []const u8) bool {
    if (model.len == 0 or model.len > max_model_len) return false;
    for (model) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    return true;
}

fn parseModelCsvInto(alloc: Allocator, list: *std.ArrayList([]u8), csv: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, csv, ", \t\r\n");
    while (it.next()) |token| {
        if (list.items.len >= max_fallback_pool_entries) break;
        const normalized = runtime.normalizeRequestedModel(token);
        if (!isValidModelId(normalized)) return error.InvalidModelId;
        var dup = false;
        for (list.items) |existing| {
            if (std.ascii.eqlIgnoreCase(existing, normalized)) {
                dup = true;
                break;
            }
        }
        if (!dup) try list.append(alloc, try alloc.dupe(u8, normalized));
    }
}

/// Zero-I/O, lock-free check safe to call on the UI render thread (RULES.md R2.1).
/// Reflects CLI flags, `/refusals`, ACP updates, env vars, and the last resolved
/// `~/.fx/constellation.json` state without touching the filesystem.
pub fn isHandlingEnabled() bool {
    const cached = cached_active.load(.acquire);
    if (cached >= 0) return cached == 1;
    if (nonEmptyEnv("CXN_REFUSAL_POLICY")) |val| {
        if (policy.RefusalPolicy.parse(val)) |p| {
            if (p == .off) return false;
            if (nonEmptyEnv("CXN_HANDLE_REFUSALS")) |b| {
                return parseBool(b) orelse true;
            }
            return true;
        }
    }
    if (nonEmptyEnv("CXN_HANDLE_REFUSALS")) |val| {
        return parseBool(val) orelse false;
    }
    return false;
}

pub fn resolve(alloc: Allocator) !ResolvedConfig {
    return resolveWithHome(alloc, io_mod.getenv("HOME"));
}

pub fn resolveWithHome(alloc: Allocator, home: ?[]const u8) !ResolvedConfig {
    var out = ResolvedConfig{
        .evaluator_model = try alloc.dupe(u8, default_evaluator_model),
        .rewriter_model = try alloc.dupe(u8, default_evaluator_model),
        .summarizer_model = try alloc.dupe(u8, default_evaluator_model),
    };
    errdefer out.deinit(alloc);
    var explicit_rewriter = false;
    var explicit_summarizer = false;

    // Layer 3: ~/.fx/constellation.json
    if (home) |h| if (h.len > 0) {
        const path = try std.Io.Dir.path.join(alloc, &.{ h, ".fx", "constellation.json" });
        defer alloc.free(path);
        if (readFileOptional(alloc, path)) |bytes| {
            defer alloc.free(bytes);
            applyConstellationJson(alloc, bytes, &out, &explicit_rewriter, &explicit_summarizer);
        }
    };

    // Layer 2: Environment variables
    if (nonEmptyEnv("CXN_HANDLE_REFUSALS")) |val| {
        if (parseBool(val)) |b| out.handle_refusals = b;
    }
    if (nonEmptyEnv("CXN_REFUSAL_POLICY")) |val| {
        if (policy.RefusalPolicy.parse(val)) |p| {
            out.refusal_policy = p;
            if (p == .off) {
                out.handle_refusals = false;
            } else if (nonEmptyEnv("CXN_HANDLE_REFUSALS") == null) {
                out.handle_refusals = true;
            }
        }
    }
    if (nonEmptyEnv("CXN_REFUSAL_STREAM_MODE")) |val| {
        if (policy.StreamStageMode.parse(val)) |m| out.stream_mode = m;
    }
    if (nonEmptyEnv("CXN_REFUSAL_FALLBACK_MODE")) |val| {
        if (policy.FallbackExecutionMode.parse(val)) |m| out.fallback_mode = m;
    }
    if (nonEmptyEnv("CXN_REFUSAL_NOTICES")) |val| {
        if (policy.AuditNoticeMode.parse(val)) |m| out.audit_notices = m;
    }
    if (nonEmptyEnv("CXN_EVALUATOR_MODEL")) |val| {
        const norm = runtime.normalizeRequestedModel(val);
        if (isValidModelId(norm)) try replaceString(alloc, &out.evaluator_model, norm);
    }
    if (nonEmptyEnv("CXN_REWRITER_MODEL")) |val| {
        const norm = runtime.normalizeRequestedModel(val);
        if (isValidModelId(norm)) {
            try replaceString(alloc, &out.rewriter_model, norm);
            explicit_rewriter = true;
        }
    }
    if (nonEmptyEnv("CXN_SUMMARIZER_MODEL")) |val| {
        const norm = runtime.normalizeRequestedModel(val);
        if (isValidModelId(norm)) {
            try replaceString(alloc, &out.summarizer_model, norm);
            explicit_summarizer = true;
        }
    }
    if (nonEmptyEnv("CXN_FALLBACK_MODELS")) |val| {
        for (out.fallback_pool.items) |m| alloc.free(m);
        out.fallback_pool.clearRetainingCapacity();
        parseModelCsvInto(alloc, &out.fallback_pool, val) catch {};
    }

    // Layer 1: CLI / live in-session runtime overrides
    {
        const io = io_mod.getIo();
        config_mutex.lockUncancelable(io);
        defer config_mutex.unlock(io);
        if (runtime_overrides.handle_refusals) |b| out.handle_refusals = b;
        if (runtime_overrides.refusal_policy) |p| out.refusal_policy = p;
        if (runtime_overrides.stream_mode) |m| out.stream_mode = m;
        if (runtime_overrides.fallback_mode) |m| out.fallback_mode = m;
        if (runtime_overrides.audit_notices) |m| out.audit_notices = m;
        if (runtime_overrides.max_recovery_attempts) |n| out.max_recovery_attempts = @min(@max(n, 1), policy.max_recovery_attempts_per_step);
        if (runtime_overrides.max_fallback_models) |n| out.max_fallback_models = @min(@max(n, 1), policy.max_fallback_candidates_per_step);
        if (runtime_overrides.evaluator_model) |m| try replaceString(alloc, &out.evaluator_model, m);
        if (runtime_overrides.rewriter_model) |m| {
            try replaceString(alloc, &out.rewriter_model, m);
            explicit_rewriter = true;
        }
        if (runtime_overrides.summarizer_model) |m| {
            try replaceString(alloc, &out.summarizer_model, m);
            explicit_summarizer = true;
        }
        if (runtime_overrides.fallback_pool_set) {
            for (out.fallback_pool.items) |m| alloc.free(m);
            out.fallback_pool.clearRetainingCapacity();
            for (runtime_overrides.fallback_pool.items) |m| {
                try out.fallback_pool.append(alloc, try alloc.dupe(u8, m));
            }
        }
        if (runtime_overrides.custom_strategies.len > 0) {
            out.custom_strategies = runtime_overrides.custom_strategies;
        }
    }

    // Rewriter & summarizer inherit evaluator model when not explicitly pinned.
    if (!explicit_rewriter) {
        try replaceString(alloc, &out.rewriter_model, out.evaluator_model);
    }
    if (!explicit_summarizer) {
        try replaceString(alloc, &out.summarizer_model, out.evaluator_model);
    }
    cached_active.store(if (out.isActive()) 1 else 0, .release);
    return out;
}

/// Fuzz-safe parser for the `secondary_models` and `error_handling` objects
/// inside `~/.fx/constellation.json`. Never crashes on malformed inputs (R3.2).
pub fn parseConstellationConfigJson(
    alloc: Allocator,
    bytes: []const u8,
) !ResolvedConfig {
    var out = ResolvedConfig{
        .evaluator_model = try alloc.dupe(u8, default_evaluator_model),
        .rewriter_model = try alloc.dupe(u8, default_evaluator_model),
        .summarizer_model = try alloc.dupe(u8, default_evaluator_model),
    };
    errdefer out.deinit(alloc);
    var explicit_rewriter = false;
    var explicit_summarizer = false;
    applyConstellationJson(alloc, bytes, &out, &explicit_rewriter, &explicit_summarizer);
    if (!explicit_rewriter) try replaceString(alloc, &out.rewriter_model, out.evaluator_model);
    if (!explicit_summarizer) try replaceString(alloc, &out.summarizer_model, out.evaluator_model);
    return out;
}

fn applyConstellationJson(
    alloc: Allocator,
    bytes: []const u8,
    out: *ResolvedConfig,
    explicit_rewriter: *bool,
    explicit_summarizer: *bool,
) void {
    if (bytes.len == 0 or bytes.len > max_config_bytes) return;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const root = parsed.value.object;

    if (root.get("secondary_models")) |sm_val| if (sm_val == .object) {
        const sm = sm_val.object;
        if (sm.get("evaluator")) |v| if (v == .string) {
            const norm = runtime.normalizeRequestedModel(v.string);
            if (isValidModelId(norm)) replaceString(alloc, &out.evaluator_model, norm) catch {};
        };
        if (sm.get("rewriter")) |v| if (v == .string) {
            const norm = runtime.normalizeRequestedModel(v.string);
            if (isValidModelId(norm)) {
                replaceString(alloc, &out.rewriter_model, norm) catch {};
                explicit_rewriter.* = true;
            }
        };
        if (sm.get("summarizer")) |v| if (v == .string) {
            const norm = runtime.normalizeRequestedModel(v.string);
            if (isValidModelId(norm)) {
                replaceString(alloc, &out.summarizer_model, norm) catch {};
                explicit_summarizer.* = true;
            }
        };
        if (sm.get("fallback_pool")) |v| if (v == .array) {
            for (out.fallback_pool.items) |m| alloc.free(m);
            out.fallback_pool.clearRetainingCapacity();
            for (v.array.items) |entry| {
                if (out.fallback_pool.items.len >= max_fallback_pool_entries) break;
                if (entry != .string) continue;
                const norm = runtime.normalizeRequestedModel(entry.string);
                if (!isValidModelId(norm)) continue;
                const duped = alloc.dupe(u8, norm) catch break;
                out.fallback_pool.append(alloc, duped) catch {
                    alloc.free(duped);
                    break;
                };
            }
        };
    };

    if (root.get("error_handling")) |eh_val| if (eh_val == .object) {
        const eh = eh_val.object;
        if (eh.get("handle_refusals")) |v| if (v == .bool) {
            out.handle_refusals = v.bool;
        };
        if (eh.get("refusal_policy")) |v| if (v == .string) {
            if (policy.RefusalPolicy.parse(v.string)) |p| out.refusal_policy = p;
        };
        if (eh.get("stream_mode")) |v| if (v == .string) {
            if (policy.StreamStageMode.parse(v.string)) |m| out.stream_mode = m;
        };
        if (eh.get("fallback_mode")) |v| if (v == .string) {
            if (policy.FallbackExecutionMode.parse(v.string)) |m| out.fallback_mode = m;
        };
        if (eh.get("audit_notices")) |v| if (v == .string) {
            if (policy.AuditNoticeMode.parse(v.string)) |m| out.audit_notices = m;
        };
        if (eh.get("max_recovery_attempts")) |v| if (v == .integer and v.integer >= 1) {
            const capped: u8 = @intCast(@min(v.integer, policy.max_recovery_attempts_per_step));
            out.max_recovery_attempts = capped;
        };
        if (eh.get("max_fallback_models")) |v| if (v == .integer and v.integer >= 1) {
            const capped: u8 = @intCast(@min(v.integer, policy.max_fallback_candidates_per_step));
            out.max_fallback_models = capped;
        };
        if (eh.get("strategy_order")) |v| if (v == .array) {
            var custom: policy.StrategyPlan = .{};
            for (v.array.items) |item| {
                if (item != .string) continue;
                if (policy.StrategyKind.parse(item.string)) |kind| custom.append(kind);
            }
            if (custom.len > 0) out.custom_strategies = custom;
        };
    };
}

/// Atomically persists the active `secondary_models` and `error_handling`
/// sections into `<home>/.fx/constellation.json`, preserving existing fields
/// such as `api_key` (R3.4).
pub fn saveCurrentConfigToHome(alloc: Allocator, home: []const u8) !void {
    if (home.len == 0) return error.MissingHomeDirectory;
    var resolved = try resolveWithHome(alloc, home);
    defer resolved.deinit(alloc);

    var existing_api_key: ?[]u8 = null;
    defer if (existing_api_key) |k| secret.zeroAndFree(alloc, k);
    if (try runtime.readConstellationConfigAlloc(alloc, home)) |bytes| {
        defer secret.zeroAndFree(alloc, bytes);
        if (std.json.parseFromSlice(std.json.Value, alloc, bytes, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                // A key saved under the legacy `apiKey` name moves to `api_key`.
                inline for (.{ "api_key", "apiKey" }) |field| {
                    if (existing_api_key == null) if (parsed.value.object.get(field)) |v| if (v == .string and v.string.len > 0) {
                        existing_api_key = try alloc.dupe(u8, v.string);
                    };
                }
            }
        } else |_| {}
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer secret.zeroAndFree(alloc, out.writer.buffer);
    const w = &out.writer;
    try w.writeAll("{\n");
    if (existing_api_key) |k| {
        try w.writeAll("  \"api_key\": ");
        try std.json.Stringify.value(k, .{}, w);
        try w.writeAll(",\n");
    }
    try w.writeAll("  \"secondary_models\": {\n    \"evaluator\": ");
    try std.json.Stringify.value(resolved.evaluator_model, .{}, w);
    try w.writeAll(",\n    \"rewriter\": ");
    try std.json.Stringify.value(resolved.rewriter_model, .{}, w);
    try w.writeAll(",\n    \"summarizer\": ");
    try std.json.Stringify.value(resolved.summarizer_model, .{}, w);
    try w.writeAll(",\n    \"fallback_pool\": [");
    for (resolved.fallback_pool.items, 0..) |m, idx| {
        if (idx > 0) try w.writeAll(", ");
        try std.json.Stringify.value(m, .{}, w);
    }
    try w.writeAll("]\n  },\n  \"error_handling\": {\n");
    try w.print("    \"handle_refusals\": {s},\n", .{if (resolved.handle_refusals) "true" else "false"});
    try w.writeAll("    \"refusal_policy\": ");
    try std.json.Stringify.value(resolved.refusal_policy.label(), .{}, w);
    try w.writeAll(",\n    \"stream_mode\": ");
    try std.json.Stringify.value(resolved.stream_mode.label(), .{}, w);
    try w.writeAll(",\n    \"fallback_mode\": ");
    try std.json.Stringify.value(resolved.fallback_mode.label(), .{}, w);
    try w.writeAll(",\n    \"audit_notices\": ");
    try std.json.Stringify.value(resolved.audit_notices.label(), .{}, w);
    try w.print(",\n    \"max_recovery_attempts\": {d},\n    \"max_fallback_models\": {d}\n  }}\n}}\n", .{
        resolved.max_recovery_attempts,
        resolved.max_fallback_models,
    });

    // The file holds the API key: written 0600 through an atomic rename (R3.4).
    try runtime.writeConstellationConfig(alloc, home, out.written());
}

/// Returns the active effective refusal policy for ACP/UI selectors (`.off`
/// whenever refusal handling is disabled).
pub fn activeRefusalPolicy(alloc: Allocator) policy.RefusalPolicy {
    var cfg = resolve(alloc) catch return .off;
    defer cfg.deinit(alloc);
    return if (cfg.isActive()) cfg.refusal_policy else .off;
}

pub fn replaceString(alloc: Allocator, slot: *[]u8, value: []const u8) !void {
    const duped = try alloc.dupe(u8, value);
    alloc.free(slot.*);
    slot.* = duped;
}

fn readFileOptional(alloc: Allocator, path: []const u8) ?[]u8 {
    const io = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    return io_mod.readFileToEnd(alloc, &file, max_config_bytes) catch null;
}

fn nonEmptyEnv(name: []const u8) ?[]const u8 {
    const raw = io_mod.getenv(name) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

fn parseBool(raw: []const u8) ?bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "1") or std.ascii.eqlIgnoreCase(trimmed, "true") or std.ascii.eqlIgnoreCase(trimmed, "yes") or std.ascii.eqlIgnoreCase(trimmed, "on")) return true;
    if (std.ascii.eqlIgnoreCase(trimmed, "0") or std.ascii.eqlIgnoreCase(trimmed, "false") or std.ascii.eqlIgnoreCase(trimmed, "no") or std.ascii.eqlIgnoreCase(trimmed, "off")) return false;
    return null;
}

test "constellation config parses secondary models, error handling, and preserves api_key on atomic save" {
    const alloc = std.testing.allocator;
    defer clearRuntimeOverrides();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const fx_dir = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(fx_dir);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), fx_dir);
    const cfg_path = try std.Io.Dir.path.join(alloc, &.{ fx_dir, "constellation.json" });
    defer alloc.free(cfg_path);
    {
        var f = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), cfg_path, .{ .truncate = true });
        defer f.close(io_mod.getIo());
        try f.writeStreamingAll(io_mod.getIo(),
            \\{"api_key":"cxn-secret","secondary_models":{"evaluator":"openai/gpt-5-mini","fallback_pool":["xai/grok-4","anthropic/claude-sonnet-4.6"]},"error_handling":{"handle_refusals":true,"refusal_policy":"full","fallback_mode":"sequential","max_recovery_attempts":3}}
        );
    }

    var loaded = try resolveWithHome(alloc, home);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.isActive());
    try std.testing.expectEqual(policy.RefusalPolicy.full, loaded.refusal_policy);
    try std.testing.expectEqual(policy.FallbackExecutionMode.sequential, loaded.fallback_mode);
    try std.testing.expectEqualStrings("openai/gpt-5-mini", loaded.evaluator_model);
    try std.testing.expectEqualStrings("openai/gpt-5-mini", loaded.rewriter_model);
    try std.testing.expectEqual(@as(usize, 2), loaded.fallback_pool.items.len);

    // Runtime overrides beat file values and persist cleanly while preserving api_key.
    try setEvaluatorModel("constellation/smart");
    try setFallbackModelsCsv("xai/grok-4, openai/gpt-5.4");
    try saveCurrentConfigToHome(alloc, home);
    clearRuntimeOverrides();

    var reloaded = try resolveWithHome(alloc, home);
    defer reloaded.deinit(alloc);
    try std.testing.expectEqualStrings("constellation/smart", reloaded.evaluator_model);
    try std.testing.expectEqual(@as(usize, 2), reloaded.fallback_pool.items.len);
    const raw = readFileOptional(alloc, cfg_path).?;
    defer alloc.free(raw);
    try std.testing.expect(std.mem.find(u8, raw, "cxn-secret") != null);
}

test "constellation config save keeps the key file private and migrates a legacy apiKey" {
    const alloc = std.testing.allocator;
    defer clearRuntimeOverrides();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, ".fx");
    {
        var f = try tmp.dir.createFile(io, ".fx/constellation.json", .{
            .truncate = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\{"apiKey":"legacy-secret","error_handling":{"handle_refusals":true}}
        );
    }

    try saveCurrentConfigToHome(alloc, home);

    var file = try tmp.dir.openFile(io, ".fx/constellation.json", .{});
    defer file.close(io);
    const stat = try file.stat(io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    const raw = try io_mod.readFileToEnd(alloc, &file, max_config_bytes);
    defer alloc.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("legacy-secret", parsed.value.object.get("api_key").?.string);
    try std.testing.expect(parsed.value.object.get("apiKey") == null);
}
