//! `/refusals` interactive slash-command handler kept inside
//! `src/constellation/error_handlers/` so `app_commands.zig` stays minimal.

const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const config = @import("config.zig");
const error_handlers = @import("error_handlers.zig");
const overlay = @import("overlay.zig");
const policy = @import("policy.zig");
const telemetry = @import("telemetry.zig");

const Allocator = std.mem.Allocator;

pub const NoticeTone = enum { neutral, warning, @"error" };

pub const SlashOutcome = struct {
    tone: NoticeTone = .neutral,
    body: []u8,
    refresh_footer: bool = false,

    pub fn deinit(self: *SlashOutcome, alloc: Allocator) void {
        alloc.free(self.body);
        self.* = undefined;
    }
};

pub fn executeSlashCommand(
    alloc: Allocator,
    rest: []const u8,
    session_id: ?[]const u8,
) !SlashOutcome {
    const trimmed = std.mem.trim(u8, rest, " \t\r\n");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "status")) {
        return .{ .body = try error_handlers.formatStatusSummary(alloc, session_id) };
    }

    var tokens = std.mem.tokenizeAny(u8, trimmed, " \t");
    const sub = tokens.next() orelse return .{ .body = try error_handlers.formatStatusSummary(alloc, session_id) };
    const remainder = std.mem.trim(u8, tokens.rest(), " \t");

    if (std.ascii.eqlIgnoreCase(sub, "on") or std.ascii.eqlIgnoreCase(sub, "enable")) {
        config.setHandleRefusals(true);
        return .{
            .body = try alloc.dupe(u8, "Refusal handling enabled for this session. Run `/refusals save` to persist."),
            .refresh_footer = true,
        };
    }
    if (std.ascii.eqlIgnoreCase(sub, "off") or std.ascii.eqlIgnoreCase(sub, "disable")) {
        config.setHandleRefusals(false);
        return .{
            .body = try alloc.dupe(u8, "Refusal handling disabled for this session."),
            .refresh_footer = true,
        };
    }
    if (std.ascii.eqlIgnoreCase(sub, "policy")) {
        if (remainder.len == 0) {
            return .{
                .tone = .warning,
                .body = try alloc.dupe(u8, "Usage: /refusals policy <off|detect|prune|rewrite|fallback|full>"),
            };
        }
        const parsed = policy.RefusalPolicy.parse(remainder) orelse return .{
            .tone = .@"error",
            .body = try alloc.print("Unknown refusal policy \"{f}\". Choose off, detect, prune, rewrite, fallback, or full.", .{text_utils.terminalSafe(remainder)}),
        };
        config.setRefusalPolicy(parsed);
        return .{
            .body = try alloc.print("Refusal policy set to {s} (handling {s}).", .{
                parsed.label(),
                if (parsed == .off) "off" else "on",
            }),
            .refresh_footer = true,
        };
    }
    if (std.ascii.eqlIgnoreCase(sub, "evaluator")) {
        if (remainder.len == 0) {
            return .{
                .tone = .warning,
                .body = try alloc.dupe(u8, "Usage: /refusals evaluator <model-id|auto>"),
            };
        }
        config.setEvaluatorModel(remainder) catch return .{
            .tone = .@"error",
            .body = try alloc.print("Invalid evaluator model \"{f}\".", .{text_utils.terminalSafe(remainder)}),
        };
        return .{
            .body = try alloc.print("Secondary evaluator model set to {f}.", .{text_utils.terminalSafe(remainder)}),
        };
    }
    if (std.ascii.eqlIgnoreCase(sub, "rewriter")) {
        if (remainder.len == 0) {
            return .{
                .tone = .warning,
                .body = try alloc.dupe(u8, "Usage: /refusals rewriter <model-id|auto>"),
            };
        }
        config.setRewriterModel(remainder) catch return .{
            .tone = .@"error",
            .body = try alloc.print("Invalid rewriter model \"{f}\".", .{text_utils.terminalSafe(remainder)}),
        };
        return .{
            .body = try alloc.print("Secondary rewriter model set to {f}.", .{text_utils.terminalSafe(remainder)}),
        };
    }
    if (std.ascii.eqlIgnoreCase(sub, "fallbacks") or std.ascii.eqlIgnoreCase(sub, "fallback")) {
        if (remainder.len == 0 or std.ascii.eqlIgnoreCase(remainder, "list")) {
            return .{ .body = try error_handlers.formatStatusSummary(alloc, session_id) };
        }
        const csv = if (std.ascii.startsWithIgnoreCase(remainder, "set "))
            std.mem.trim(u8, remainder["set ".len..], " \t")
        else
            remainder;
        config.setFallbackModelsCsv(csv) catch return .{
            .tone = .@"error",
            .body = try alloc.print("Invalid fallback model list \"{f}\".", .{text_utils.terminalSafe(csv)}),
        };
        return .{
            .body = try alloc.print("Fallback model pool updated: {f}.", .{text_utils.terminalSafe(csv)}),
        };
    }
    if (std.ascii.eqlIgnoreCase(sub, "mode")) {
        const mode = policy.FallbackExecutionMode.parse(remainder) orelse return .{
            .tone = .@"error",
            .body = try alloc.dupe(u8, "Usage: /refusals mode <parallel|sequential>"),
        };
        config.setFallbackMode(mode);
        return .{
            .body = try alloc.print("Multi-provider fallback mode set to {s}.", .{mode.label()}),
        };
    }
    if (std.ascii.eqlIgnoreCase(sub, "stream")) {
        const mode = policy.StreamStageMode.parse(remainder) orelse return .{
            .tone = .@"error",
            .body = try alloc.dupe(u8, "Usage: /refusals stream <staged|buffered|passthrough>"),
        };
        config.setStreamMode(mode);
        return .{
            .body = try alloc.print("Refusal stream staging mode set to {s}.", .{mode.label()}),
        };
    }
    if (std.ascii.eqlIgnoreCase(sub, "last") or std.ascii.eqlIgnoreCase(sub, "history")) {
        var rep = (try telemetry.peekLastReport(alloc)) orelse return .{
            .body = try alloc.dupe(u8, "No refusal recovery events recorded yet in this process."),
        };
        defer rep.deinit(alloc);
        return .{ .body = try rep.formatHuman(alloc) };
    }
    if (std.ascii.eqlIgnoreCase(sub, "clear") or std.ascii.eqlIgnoreCase(sub, "clear-exclusions")) {
        const cleared = overlay.clearSession(session_id);
        return .{
            .body = try alloc.print("Cleared {d} session context exclusion(s).", .{cleared}),
        };
    }
    if (std.ascii.eqlIgnoreCase(sub, "save")) {
        const home = io_mod.getenv("HOME") orelse return .{
            .tone = .@"error",
            .body = try alloc.dupe(u8, "Cannot save: HOME is not set."),
        };
        config.saveCurrentConfigToHome(alloc, home) catch |err| return .{
            .tone = .@"error",
            .body = try alloc.print("Failed to save ~/.fx/constellation.json: {s}", .{@errorName(err)}),
        };
        return .{
            .body = try alloc.dupe(u8, "Saved refusal-handling and secondary-model settings to ~/.fx/constellation.json."),
        };
    }

    return .{
        .tone = .@"error",
        .body = try alloc.print("Unknown /refusals subcommand \"{f}\". Run `/refusals` for usage.", .{text_utils.terminalSafe(sub)}),
    };
}

test "slash command toggles refusal handling, sets evaluator, and formats status" {
    const alloc = std.testing.allocator;
    defer config.clearRuntimeOverrides();

    var on = try executeSlashCommand(alloc, "on", null);
    defer on.deinit(alloc);
    try std.testing.expect(on.refresh_footer);
    try std.testing.expect(config.isHandlingEnabled());

    var eval = try executeSlashCommand(alloc, "evaluator openai/gpt-5-mini", null);
    defer eval.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, eval.body, "openai/gpt-5-mini") != null);

    var status = try executeSlashCommand(alloc, "", null);
    defer status.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, status.body, "Refusal handling: ON") != null);
    try std.testing.expect(std.mem.find(u8, status.body, "openai/gpt-5-mini") != null);
}
