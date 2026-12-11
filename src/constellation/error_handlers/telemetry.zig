//! Thread-safe recovery telemetry, live statusline stage, and formatted reports
//! for `/refusals`, TUI statusline, and ACP `_meta.constellation.recovery`.

const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const policy = @import("policy.zig");

const Allocator = std.mem.Allocator;

pub const ActiveStage = enum(u8) {
    idle = 0,
    classifying = 1,
    attributing = 2,
    pruning = 3,
    rewriting = 4,
    fallback = 5,
    judging = 6,

    pub fn statusLabel(self: ActiveStage) []const u8 {
        return switch (self) {
            .idle => "",
            .classifying => "checking refusal",
            .attributing => "analyzing context",
            .pruning => "pruning context",
            .rewriting => "revising prompt",
            .fallback => "trying fallback models",
            .judging => "selecting best reply",
        };
    }
};

pub const SuspectChunk = struct {
    rank: u8,
    chunk_id: []u8,
    kind: []u8,
    weight: f64,
    reason: []u8,
    action: []u8,

    pub fn clone(self: SuspectChunk, alloc: Allocator) !SuspectChunk {
        const id = try alloc.dupe(u8, self.chunk_id);
        errdefer alloc.free(id);
        const kind = try alloc.dupe(u8, self.kind);
        errdefer alloc.free(kind);
        const reason = try alloc.dupe(u8, self.reason);
        errdefer alloc.free(reason);
        const action = try alloc.dupe(u8, self.action);
        return .{
            .rank = self.rank,
            .chunk_id = id,
            .kind = kind,
            .weight = self.weight,
            .reason = reason,
            .action = action,
        };
    }

    pub fn deinit(self: *SuspectChunk, alloc: Allocator) void {
        alloc.free(self.chunk_id);
        alloc.free(self.kind);
        alloc.free(self.reason);
        alloc.free(self.action);
        self.* = undefined;
    }
};

pub const ModelOutcomeKind = enum {
    refused,
    accepted,
    selected,
    errored,

    pub fn label(self: ModelOutcomeKind) []const u8 {
        return @tagName(self);
    }
};

pub const ModelAttemptSummary = struct {
    model: []u8,
    provider: ?[]u8 = null,
    outcome: ModelOutcomeKind,
    detail: ?[]u8 = null,

    pub fn clone(self: ModelAttemptSummary, alloc: Allocator) !ModelAttemptSummary {
        const model = try alloc.dupe(u8, self.model);
        errdefer alloc.free(model);
        const provider = if (self.provider) |p| try alloc.dupe(u8, p) else null;
        errdefer if (provider) |p| alloc.free(p);
        const detail = if (self.detail) |d| try alloc.dupe(u8, d) else null;
        return .{
            .model = model,
            .provider = provider,
            .outcome = self.outcome,
            .detail = detail,
        };
    }

    pub fn deinit(self: *ModelAttemptSummary, alloc: Allocator) void {
        alloc.free(self.model);
        if (self.provider) |p| alloc.free(p);
        if (self.detail) |d| alloc.free(d);
        self.* = undefined;
    }
};

pub const RecoveryReport = struct {
    timestamp_ms: i64 = 0,
    recovered: bool = false,
    category: []u8 = &.{},
    refusal_layer: policy.RefusalLayer = .unknown,
    confidence: f64 = 0.0,
    classifier_summary: []u8 = &.{},
    strategy_used: ?policy.StrategyKind = null,
    original_model: []u8 = &.{},
    original_provider: ?[]u8 = null,
    winning_model: ?[]u8 = null,
    winning_provider: ?[]u8 = null,
    thinking_loop_detected: bool = false,
    chunks_pruned: usize = 0,
    prompt_rewritten: bool = false,
    rewrite_summary: ?[]u8 = null,
    overhead_input_tokens: u64 = 0,
    overhead_output_tokens: u64 = 0,
    elapsed_ms: u64 = 0,
    top_suspects: std.ArrayList(SuspectChunk) = .empty,
    model_outcomes: std.ArrayList(ModelAttemptSummary) = .empty,

    pub fn clone(self: *const RecoveryReport, alloc: Allocator) !RecoveryReport {
        var copy = RecoveryReport{
            .timestamp_ms = self.timestamp_ms,
            .recovered = self.recovered,
            .category = if (self.category.len > 0) try alloc.dupe(u8, self.category) else &.{},
            .refusal_layer = self.refusal_layer,
            .confidence = self.confidence,
            .classifier_summary = if (self.classifier_summary.len > 0) try alloc.dupe(u8, self.classifier_summary) else &.{},
            .strategy_used = self.strategy_used,
            .original_model = if (self.original_model.len > 0) try alloc.dupe(u8, self.original_model) else &.{},
            .original_provider = if (self.original_provider) |v| try alloc.dupe(u8, v) else null,
            .winning_model = if (self.winning_model) |v| try alloc.dupe(u8, v) else null,
            .winning_provider = if (self.winning_provider) |v| try alloc.dupe(u8, v) else null,
            .thinking_loop_detected = self.thinking_loop_detected,
            .chunks_pruned = self.chunks_pruned,
            .prompt_rewritten = self.prompt_rewritten,
            .rewrite_summary = if (self.rewrite_summary) |v| try alloc.dupe(u8, v) else null,
            .overhead_input_tokens = self.overhead_input_tokens,
            .overhead_output_tokens = self.overhead_output_tokens,
            .elapsed_ms = self.elapsed_ms,
        };
        errdefer copy.deinit(alloc);
        try copy.top_suspects.ensureTotalCapacity(alloc, self.top_suspects.items.len);
        for (self.top_suspects.items) |s| {
            copy.top_suspects.appendAssumeCapacity(try s.clone(alloc));
        }
        try copy.model_outcomes.ensureTotalCapacity(alloc, self.model_outcomes.items.len);
        for (self.model_outcomes.items) |m| {
            copy.model_outcomes.appendAssumeCapacity(try m.clone(alloc));
        }
        return copy;
    }

    pub fn deinit(self: *RecoveryReport, alloc: Allocator) void {
        if (self.category.len > 0) alloc.free(self.category);
        if (self.classifier_summary.len > 0) alloc.free(self.classifier_summary);
        if (self.original_model.len > 0) alloc.free(self.original_model);
        if (self.original_provider) |v| alloc.free(v);
        if (self.winning_model) |v| alloc.free(v);
        if (self.winning_provider) |v| alloc.free(v);
        if (self.rewrite_summary) |v| alloc.free(v);
        for (self.top_suspects.items) |*s| s.deinit(alloc);
        self.top_suspects.deinit(alloc);
        for (self.model_outcomes.items) |*m| m.deinit(alloc);
        self.model_outcomes.deinit(alloc);
        self.* = .{};
    }

    pub fn formatHuman(self: *const RecoveryReport, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        const w = &out.writer;
        try w.print("Last refusal recovery: {s}\n", .{if (self.recovered) "RECOVERED" else "UNRECOVERED (passthrough)"});
        try w.print("  category: {f} | layer: {s} | confidence: {d:.2}\n", .{
            text_utils.terminalSafe(if (self.category.len > 0) self.category else "unknown"),
            self.refusal_layer.label(),
            self.confidence,
        });
        if (self.classifier_summary.len > 0) {
            try w.print("  summary: {f}\n", .{text_utils.terminalSafe(self.classifier_summary)});
        }
        try w.print("  original: {f}", .{text_utils.terminalSafe(self.original_model)});
        if (self.original_provider) |p| try w.print(" ({f})", .{text_utils.terminalSafe(p)});
        if (self.winning_model) |win| {
            try w.print(" -> served: {f}", .{text_utils.terminalSafe(win)});
            if (self.winning_provider) |p| try w.print(" ({f})", .{text_utils.terminalSafe(p)});
        }
        try w.writeByte('\n');
        if (self.strategy_used) |strat| {
            try w.print("  strategy: {s} | pruned_chunks: {d} | rewritten: {s} | loop: {s} | elapsed: {d}ms\n", .{
                strat.label(),
                self.chunks_pruned,
                if (self.prompt_rewritten) "yes" else "no",
                if (self.thinking_loop_detected) "yes" else "no",
                self.elapsed_ms,
            });
        }
        if (self.rewrite_summary) |rw| {
            try w.print("  rewrite: {f}\n", .{text_utils.terminalSafe(rw)});
        }
        if (self.top_suspects.items.len > 0) {
            try w.print("  top context suspects ({d}):\n", .{self.top_suspects.items.len});
            for (self.top_suspects.items) |s| {
                try w.print("    #{d} [{f} / {f}] w={d:.2} action={f}: {f}\n", .{
                    s.rank,
                    text_utils.terminalSafe(s.chunk_id),
                    text_utils.terminalSafe(s.kind),
                    s.weight,
                    text_utils.terminalSafe(s.action),
                    text_utils.terminalSafe(s.reason),
                });
            }
        }
        if (self.model_outcomes.items.len > 0) {
            try w.print("  fallback model matrix ({d}):\n", .{self.model_outcomes.items.len});
            for (self.model_outcomes.items) |m| {
                try w.print("    - {f}: {s}", .{ text_utils.terminalSafe(m.model), m.outcome.label() });
                if (m.detail) |d| try w.print(" ({f})", .{text_utils.terminalSafe(d)});
                try w.writeByte('\n');
            }
        }
        try w.print("  overhead tokens: in={d} out={d}", .{ self.overhead_input_tokens, self.overhead_output_tokens });
        return out.toOwnedSlice();
    }

    pub fn writeAcpMetaJson(self: *const RecoveryReport, w: *std.Io.Writer) !void {
        try w.writeAll("{\"recovered\":");
        try w.writeAll(if (self.recovered) "true" else "false");
        try w.writeAll(",\"layer\":");
        try std.json.Stringify.value(self.refusal_layer.label(), .{}, w);
        try w.print(",\"confidence\":{d:.2}", .{self.confidence});
        if (self.strategy_used) |strat| {
            try w.writeAll(",\"strategy\":");
            try std.json.Stringify.value(strat.label(), .{}, w);
        }
        if (self.original_model.len > 0) {
            try w.writeAll(",\"originalModel\":");
            try std.json.Stringify.value(self.original_model, .{}, w);
        }
        if (self.winning_model) |m| {
            try w.writeAll(",\"winningModel\":");
            try std.json.Stringify.value(m, .{}, w);
        }
        try w.print(",\"chunksPruned\":{d},\"promptRewritten\":{s},\"thinkingLoop\":{s},\"elapsedMs\":{d}", .{
            self.chunks_pruned,
            if (self.prompt_rewritten) "true" else "false",
            if (self.thinking_loop_detected) "true" else "false",
            self.elapsed_ms,
        });
        if (self.model_outcomes.items.len > 0) {
            try w.writeAll(",\"models\":[");
            for (self.model_outcomes.items, 0..) |m, idx| {
                if (idx > 0) try w.writeByte(',');
                try w.writeAll("{\"model\":");
                try std.json.Stringify.value(m.model, .{}, w);
                try w.writeAll(",\"outcome\":");
                try std.json.Stringify.value(m.outcome.label(), .{}, w);
                try w.writeByte('}');
            }
            try w.writeByte(']');
        }
        try w.writeByte('}');
    }
};

var active_stage = std.atomic.Value(u8).init(0);
var report_mutex: std.Io.Mutex = .init;
var last_session_id: ?[]u8 = null;
var last_report: ?RecoveryReport = null;
var acp_pending_consumed: bool = true;

pub fn setActiveStage(stage: ActiveStage) void {
    active_stage.store(@backingInt(stage), .seq_cst);
}

pub fn currentActiveStage() ActiveStage {
    const raw = active_stage.load(.seq_cst);
    return std.enums.fromInt(ActiveStage, raw) orelse .idle;
}

pub fn storeReport(session_id: ?[]const u8, report: *const RecoveryReport) void {
    const alloc = std.heap.page_allocator;
    var cloned = report.clone(alloc) catch return;
    const sid_copy: ?[]u8 = if (session_id) |sid|
        if (sid.len > 0) (alloc.dupe(u8, sid) catch {
            cloned.deinit(alloc);
            return;
        }) else null
    else
        null;

    const io = io_mod.getIo();
    report_mutex.lockUncancelable(io);
    defer report_mutex.unlock(io);
    if (last_session_id) |old| alloc.free(old);
    if (last_report) |*old| old.deinit(alloc);
    last_session_id = sid_copy;
    last_report = cloned;
    acp_pending_consumed = false;
}

pub fn peekLastReport(alloc: Allocator) !?RecoveryReport {
    const io = io_mod.getIo();
    report_mutex.lockUncancelable(io);
    defer report_mutex.unlock(io);
    const rep = if (last_report) |*r| r else return null;
    return try rep.clone(alloc);
}

pub fn takeAcpPendingReport(alloc: Allocator, session_id: ?[]const u8) !?RecoveryReport {
    const io = io_mod.getIo();
    report_mutex.lockUncancelable(io);
    defer report_mutex.unlock(io);
    if (acp_pending_consumed) return null;
    const rep = if (last_report) |*r| r else return null;
    if (session_id) |req_sid| {
        if (last_session_id) |stored| {
            if (!std.mem.eql(u8, stored, req_sid)) return null;
        }
    }
    const copy = try rep.clone(alloc);
    acp_pending_consumed = true;
    return copy;
}

pub fn clearTelemetry() void {
    active_stage.store(0, .seq_cst);
    const alloc = std.heap.page_allocator;
    const io = io_mod.getIo();
    report_mutex.lockUncancelable(io);
    defer report_mutex.unlock(io);
    if (last_session_id) |old| alloc.free(old);
    if (last_report) |*old| old.deinit(alloc);
    last_session_id = null;
    last_report = null;
    acp_pending_consumed = true;
}

test "RecoveryReport clones, formats safely, and serializes ACP meta JSON" {
    const alloc = std.testing.allocator;
    defer clearTelemetry();

    var rep = RecoveryReport{
        .recovered = true,
        .category = try alloc.dupe(u8, "safety_refusal"),
        .refusal_layer = .pre_filter,
        .confidence = 0.92,
        .classifier_summary = try alloc.dupe(u8, "Pre-filter blocked raw log"),
        .strategy_used = .multi_provider_fallback,
        .original_model = try alloc.dupe(u8, "openai/gpt-5.4"),
        .winning_model = try alloc.dupe(u8, "xai/grok-4"),
        .chunks_pruned = 1,
        .elapsed_ms = 420,
    };
    defer rep.deinit(alloc);
    try rep.model_outcomes.append(alloc, .{
        .model = try alloc.dupe(u8, "openai/gpt-5.4"),
        .outcome = .refused,
    });
    try rep.model_outcomes.append(alloc, .{
        .model = try alloc.dupe(u8, "xai/grok-4"),
        .outcome = .selected,
    });

    storeReport("sess-1", &rep);
    var taken = (try takeAcpPendingReport(alloc, "sess-1")).?;
    defer taken.deinit(alloc);
    try std.testing.expect((try takeAcpPendingReport(alloc, "sess-1")) == null);

    const text = try taken.formatHuman(alloc);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "RECOVERED") != null);
    try std.testing.expect(std.mem.find(u8, text, "xai/grok-4") != null);

    var json_out: std.Io.Writer.Allocating = .init(alloc);
    defer json_out.deinit();
    try taken.writeAcpMetaJson(&json_out.writer);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_out.written(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("recovered").?.bool);
    try std.testing.expectEqualStrings("xai/grok-4", parsed.value.object.get("winningModel").?.string);
}
