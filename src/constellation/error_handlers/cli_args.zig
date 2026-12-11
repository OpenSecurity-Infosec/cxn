//! CLI argument parser for Constellation refusal-handling and secondary-model
//! flags (`--handle-refusals`, `--no-handle-refusals`, `--refusal-policy`,
//! `--evaluator-model`, `--fallback-models`), kept cleanly inside
//! `src/constellation/error_handlers/` so `src/main.zig` stays a thin hook.

const std = @import("std");
const config = @import("config.zig");
const policy = @import("policy.zig");

const Allocator = std.mem.Allocator;

pub const ParseError = error{
    MissingRefusalPolicyValue,
    InvalidRefusalPolicyValue,
    MissingEvaluatorModelValue,
    InvalidEvaluatorModelValue,
    MissingFallbackModelsValue,
    InvalidFallbackModelsValue,
    OutOfMemory,
};

pub fn hasRefusalFlags(args: []const [:0]const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--")) break;
        if (isRefusalFlag(arg)) return true;
    }
    return false;
}

fn isRefusalFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--handle-refusals") or
        std.mem.eql(u8, arg, "--no-handle-refusals") or
        std.mem.eql(u8, arg, "--refusal-policy") or
        std.mem.startsWith(u8, arg, "--refusal-policy=") or
        std.mem.eql(u8, arg, "--evaluator-model") or
        std.mem.startsWith(u8, arg, "--evaluator-model=") or
        std.mem.eql(u8, arg, "--fallback-models") or
        std.mem.startsWith(u8, arg, "--fallback-models=");
}

pub fn parseAndStripArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
    stack_buf: [][:0]const u8,
) ParseError![]const [:0]const u8 {
    if (!hasRefusalFlags(args)) return args;

    const out = if (args.len <= stack_buf.len) stack_buf else try alloc.alloc([:0]const u8, args.len);
    var out_len: usize = 0;
    var i: usize = 0;
    var stop_flags = false;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!stop_flags and std.mem.eql(u8, arg, "--")) {
            stop_flags = true;
            out[out_len] = arg;
            out_len += 1;
            continue;
        }
        if (!stop_flags) {
            if (std.mem.eql(u8, arg, "--handle-refusals")) {
                config.setHandleRefusals(true);
                continue;
            }
            if (std.mem.eql(u8, arg, "--no-handle-refusals")) {
                config.setHandleRefusals(false);
                continue;
            }
            if (std.mem.eql(u8, arg, "--refusal-policy")) {
                if (i + 1 >= args.len) return error.MissingRefusalPolicyValue;
                i += 1;
                const p = policy.RefusalPolicy.parse(args[i]) orelse return error.InvalidRefusalPolicyValue;
                config.setRefusalPolicy(p);
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--refusal-policy=")) {
                const val = arg["--refusal-policy=".len..];
                if (val.len == 0) return error.MissingRefusalPolicyValue;
                const p = policy.RefusalPolicy.parse(val) orelse return error.InvalidRefusalPolicyValue;
                config.setRefusalPolicy(p);
                continue;
            }
            if (std.mem.eql(u8, arg, "--evaluator-model")) {
                if (i + 1 >= args.len) return error.MissingEvaluatorModelValue;
                i += 1;
                config.setEvaluatorModel(args[i]) catch return error.InvalidEvaluatorModelValue;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--evaluator-model=")) {
                const val = arg["--evaluator-model=".len..];
                if (val.len == 0) return error.MissingEvaluatorModelValue;
                config.setEvaluatorModel(val) catch return error.InvalidEvaluatorModelValue;
                continue;
            }
            if (std.mem.eql(u8, arg, "--fallback-models")) {
                if (i + 1 >= args.len) return error.MissingFallbackModelsValue;
                i += 1;
                config.setFallbackModelsCsv(args[i]) catch return error.InvalidFallbackModelsValue;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--fallback-models=")) {
                const val = arg["--fallback-models=".len..];
                if (val.len == 0) return error.MissingFallbackModelsValue;
                config.setFallbackModelsCsv(val) catch return error.InvalidFallbackModelsValue;
                continue;
            }
        }
        out[out_len] = arg;
        out_len += 1;
    }
    return out[0..out_len];
}

pub fn formatErrorMessage(err: ParseError) []const u8 {
    return switch (err) {
        error.MissingRefusalPolicyValue => "cxn: --refusal-policy requires a value (off, detect, prune, rewrite, fallback, full)\n",
        error.InvalidRefusalPolicyValue => "cxn: invalid --refusal-policy (expected off, detect, prune, rewrite, fallback, or full)\n",
        error.MissingEvaluatorModelValue => "cxn: --evaluator-model requires a model id (or auto)\n",
        error.InvalidEvaluatorModelValue => "cxn: invalid --evaluator-model value\n",
        error.MissingFallbackModelsValue => "cxn: --fallback-models requires a comma-separated model list (or auto)\n",
        error.InvalidFallbackModelsValue => "cxn: invalid --fallback-models list\n",
        error.OutOfMemory => "cxn: out of memory while parsing refusal-handling flags\n",
    };
}

test "parseAndStripArgs applies refusal flags and strips them cleanly for downstream CLI" {
    const alloc = std.testing.allocator;
    defer config.clearRuntimeOverrides();

    var buf: [16][:0]const u8 = undefined;
    const raw = [_][:0]const u8{
        "ask",
        "--handle-refusals",
        "--refusal-policy=rewrite",
        "--evaluator-model",
        "openai/gpt-5-mini",
        "--fallback-models=xai/grok-4,anthropic/claude-sonnet-4.6",
        "hello",
    };
    const stripped = try parseAndStripArgs(alloc, &raw, &buf);
    try std.testing.expectEqual(@as(usize, 2), stripped.len);
    try std.testing.expectEqualStrings("ask", stripped[0]);
    try std.testing.expectEqualStrings("hello", stripped[1]);

    var cfg = try config.resolveWithHome(alloc, null);
    defer cfg.deinit(alloc);
    try std.testing.expect(cfg.isActive());
    try std.testing.expectEqual(policy.RefusalPolicy.rewrite, cfg.refusal_policy);
    try std.testing.expectEqualStrings("openai/gpt-5-mini", cfg.evaluator_model);
    try std.testing.expectEqual(@as(usize, 2), cfg.fallback_pool.items.len);
}
