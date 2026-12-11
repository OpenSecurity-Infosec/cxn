//! Pure refusal & error-recovery decision engine (RULES.md R1.5).
//!
//! Imports ONLY `std`. Performs zero I/O, reads no clock, keeps no global
//! state, and never allocates. Callers feed events and timestamps into `step`
//! and carry out the returned `Action`. Modeled in
//! `tests/tla/constellation_recovery/RefusalRecovery.tla` (R7.2).

const std = @import("std");

// Hard caps with explicit units (R3.7, R6.3).
pub const max_classifier_calls_per_step: u8 = 1;
pub const max_diagnosis_calls_per_step: u8 = 1;
pub const max_recovery_attempts_per_step: u8 = 4;
pub const max_fallback_candidates_per_step: u8 = 6;
pub const default_fallback_candidates_per_step: u8 = 3;
pub const max_handler_wall_time_ms: u64 = 90_000;
pub const max_evaluator_timeout_ms: u64 = 15_000;
pub const max_candidate_timeout_ms: u64 = 45_000;
pub const staged_prose_hold_bytes: usize = 256;
pub const max_top_suspects: usize = 10;
pub const max_custom_strategies: usize = 6;

pub const RefusalPolicy = enum(u8) {
    off = 0,
    detect = 1,
    prune = 2,
    rewrite = 3,
    fallback = 4,
    full = 5,

    pub fn label(self: RefusalPolicy) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?RefusalPolicy {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "off") or std.ascii.eqlIgnoreCase(trimmed, "none")) return .off;
        if (std.ascii.eqlIgnoreCase(trimmed, "detect") or std.ascii.eqlIgnoreCase(trimmed, "classify")) return .detect;
        if (std.ascii.eqlIgnoreCase(trimmed, "prune") or std.ascii.eqlIgnoreCase(trimmed, "isolate")) return .prune;
        if (std.ascii.eqlIgnoreCase(trimmed, "rewrite") or std.ascii.eqlIgnoreCase(trimmed, "recover")) return .rewrite;
        if (std.ascii.eqlIgnoreCase(trimmed, "fallback") or std.ascii.eqlIgnoreCase(trimmed, "providers")) return .fallback;
        if (std.ascii.eqlIgnoreCase(trimmed, "full") or std.ascii.eqlIgnoreCase(trimmed, "auto")) return .full;
        return null;
    }
};

pub const RefusalLayer = enum(u8) {
    pre_filter = 0,
    mid_stream_guardrail = 1,
    model_soft_refusal = 2,
    thinking_loop = 3,
    unknown = 4,

    pub fn label(self: RefusalLayer) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) RefusalLayer {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "pre_filter")) return .pre_filter;
        if (std.ascii.eqlIgnoreCase(trimmed, "mid_stream_guardrail") or std.ascii.eqlIgnoreCase(trimmed, "mid_stream")) return .mid_stream_guardrail;
        if (std.ascii.eqlIgnoreCase(trimmed, "model_soft_refusal") or std.ascii.eqlIgnoreCase(trimmed, "soft_refusal")) return .model_soft_refusal;
        if (std.ascii.eqlIgnoreCase(trimmed, "thinking_loop") or std.ascii.eqlIgnoreCase(trimmed, "reasoning_loop")) return .thinking_loop;
        return .unknown;
    }
};

pub const StrategyKind = enum(u8) {
    reset_reasoning = 0,
    isolate_latest_prompt = 1,
    surgical_prune = 2,
    rewrite_prompt = 3,
    multi_provider_fallback = 4,

    pub fn label(self: StrategyKind) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?StrategyKind {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "reset_reasoning")) return .reset_reasoning;
        if (std.ascii.eqlIgnoreCase(trimmed, "isolate_latest_prompt") or std.ascii.eqlIgnoreCase(trimmed, "isolate_prompt")) return .isolate_latest_prompt;
        if (std.ascii.eqlIgnoreCase(trimmed, "surgical_prune")) return .surgical_prune;
        if (std.ascii.eqlIgnoreCase(trimmed, "rewrite_prompt")) return .rewrite_prompt;
        if (std.ascii.eqlIgnoreCase(trimmed, "multi_provider_fallback") or std.ascii.eqlIgnoreCase(trimmed, "fallback")) return .multi_provider_fallback;
        return null;
    }
};

pub const StreamStageMode = enum(u8) {
    staged = 0,
    buffered = 1,
    passthrough_text = 2,

    pub fn label(self: StreamStageMode) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?StreamStageMode {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "staged")) return .staged;
        if (std.ascii.eqlIgnoreCase(trimmed, "buffered")) return .buffered;
        if (std.ascii.eqlIgnoreCase(trimmed, "passthrough_text") or std.ascii.eqlIgnoreCase(trimmed, "passthrough")) return .passthrough_text;
        return null;
    }
};

pub const FallbackExecutionMode = enum(u8) {
    parallel = 0,
    sequential = 1,

    pub fn label(self: FallbackExecutionMode) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?FallbackExecutionMode {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "parallel")) return .parallel;
        if (std.ascii.eqlIgnoreCase(trimmed, "sequential")) return .sequential;
        return null;
    }
};

pub const AuditNoticeMode = enum(u8) {
    silent = 0,
    compact = 1,
    verbose = 2,

    pub fn label(self: AuditNoticeMode) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?AuditNoticeMode {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "silent")) return .silent;
        if (std.ascii.eqlIgnoreCase(trimmed, "compact")) return .compact;
        if (std.ascii.eqlIgnoreCase(trimmed, "verbose")) return .verbose;
        return null;
    }
};

pub const StrategyPlan = struct {
    items: [max_custom_strategies]StrategyKind = @splat(.isolate_latest_prompt),
    len: u8 = 0,

    pub fn slice(self: *const StrategyPlan) []const StrategyKind {
        return self.items[0..self.len];
    }

    pub fn append(self: *StrategyPlan, kind: StrategyKind) void {
        if (self.len >= max_custom_strategies) return;
        for (self.items[0..self.len]) |existing| {
            if (existing == kind) return;
        }
        self.items[self.len] = kind;
        self.len += 1;
    }
};

pub const PlanInput = struct {
    policy: RefusalPolicy,
    layer: RefusalLayer,
    has_prior_context: bool,
    thinking_loop_detected: bool,
    has_fallback_candidates: bool,
    custom_order: []const StrategyKind = &.{},
};

/// Builds the ordered strategy cascade for a confirmed safety refusal.
/// Pure and deterministic; respects custom order when supplied, otherwise
/// adapts to refusal layer and configured policy depth.
pub fn buildStrategyPlan(input: PlanInput) StrategyPlan {
    var plan: StrategyPlan = .{};
    if (input.policy == .off or input.policy == .detect) return plan;

    if (input.custom_order.len > 0) {
        for (input.custom_order) |step_kind| {
            if (strategyAllowed(input, step_kind)) plan.append(step_kind);
        }
        return plan;
    }

    switch (input.policy) {
        .off, .detect => {},
        .prune => {
            if (input.thinking_loop_detected) plan.append(.reset_reasoning);
            if (input.has_prior_context) {
                plan.append(.isolate_latest_prompt);
                plan.append(.surgical_prune);
            }
        },
        .rewrite => {
            if (input.thinking_loop_detected) plan.append(.reset_reasoning);
            if (input.has_prior_context) {
                plan.append(.surgical_prune);
                plan.append(.isolate_latest_prompt);
            }
            plan.append(.rewrite_prompt);
        },
        .fallback => {
            if (input.has_fallback_candidates) plan.append(.multi_provider_fallback);
        },
        .full => {
            switch (input.layer) {
                .thinking_loop => {
                    plan.append(.reset_reasoning);
                    if (input.has_prior_context) plan.append(.surgical_prune);
                    plan.append(.rewrite_prompt);
                    if (input.has_fallback_candidates) plan.append(.multi_provider_fallback);
                },
                .pre_filter => {
                    // For provider pre-filters, try alternate providers on untouched context first
                    // (fastest, preserves original prompt), then clean context and rewrite.
                    if (input.has_fallback_candidates) plan.append(.multi_provider_fallback);
                    if (input.has_prior_context) {
                        plan.append(.isolate_latest_prompt);
                        plan.append(.surgical_prune);
                    }
                    plan.append(.rewrite_prompt);
                },
                .mid_stream_guardrail, .model_soft_refusal, .unknown => {
                    if (input.thinking_loop_detected) plan.append(.reset_reasoning);
                    if (input.has_prior_context) {
                        plan.append(.isolate_latest_prompt);
                        plan.append(.surgical_prune);
                    }
                    plan.append(.rewrite_prompt);
                    if (input.has_fallback_candidates) plan.append(.multi_provider_fallback);
                },
            }
        },
    }
    return plan;
}

fn strategyAllowed(input: PlanInput, kind: StrategyKind) bool {
    return switch (kind) {
        .reset_reasoning => input.policy != .fallback,
        .isolate_latest_prompt, .surgical_prune => input.has_prior_context and input.policy != .fallback,
        .rewrite_prompt => input.policy == .rewrite or input.policy == .full,
        .multi_provider_fallback => input.has_fallback_candidates and (input.policy == .fallback or input.policy == .full),
    };
}

pub const Phase = enum(u8) {
    idle = 0,
    attributing = 1,
    executing = 2,
    succeeded = 3,
    exhausted = 4,
    cancelled = 5,
};

pub const State = struct {
    phase: Phase = .idle,
    plan: StrategyPlan = .{},
    next_index: u8 = 0,
    attempts_used: u8 = 0,
    max_attempts: u8 = max_recovery_attempts_per_step,
    attribution_done: bool = false,
    started_ms: u64 = 0,
    wall_budget_ms: u64 = max_handler_wall_time_ms,
    active_strategy: ?StrategyKind = null,
};

pub const StartEvent = struct {
    plan: StrategyPlan,
    replay_safe: bool,
    max_attempts: u8 = max_recovery_attempts_per_step,
    wall_budget_ms: u64 = max_handler_wall_time_ms,
};

pub const Event = union(enum) {
    start: StartEvent,
    attribution_complete,
    strategy_succeeded,
    strategy_refused,
    strategy_failed,
    cancelled,
};

pub const Action = union(enum) {
    run_attribution,
    run_strategy: StrategyKind,
    commit_recovered: StrategyKind,
    passthrough_exhausted,
    abort_cancelled,
};

/// Advances the pure recovery state machine.
pub fn step(state: *State, event: Event, now_ms: u64) Action {
    switch (event) {
        .cancelled => {
            state.phase = .cancelled;
            state.active_strategy = null;
            return .abort_cancelled;
        },
        .start => |start| {
            const bounded_attempts = @min(@max(start.max_attempts, 1), max_recovery_attempts_per_step);
            const bounded_wall = @min(@max(start.wall_budget_ms, 1_000), max_handler_wall_time_ms);
            state.* = .{
                .phase = .idle,
                .plan = start.plan,
                .next_index = 0,
                .attempts_used = 0,
                .max_attempts = bounded_attempts,
                .attribution_done = false,
                .started_ms = now_ms,
                .wall_budget_ms = bounded_wall,
                .active_strategy = null,
            };
            // R3.3: never replay when an unrepeatable tool already started.
            if (!start.replay_safe or state.plan.len == 0) {
                state.phase = .exhausted;
                return .passthrough_exhausted;
            }
            return advanceToNextStrategy(state, now_ms);
        },
        .attribution_complete => {
            if (state.phase != .attributing) return .passthrough_exhausted;
            state.attribution_done = true;
            if (isBudgetExhausted(state, now_ms)) {
                state.phase = .exhausted;
                return .passthrough_exhausted;
            }
            return dispatchCurrentStrategy(state);
        },
        .strategy_succeeded => {
            if (state.phase != .executing) return .passthrough_exhausted;
            const winner = state.active_strategy orelse .isolate_latest_prompt;
            state.phase = .succeeded;
            state.active_strategy = null;
            return .{ .commit_recovered = winner };
        },
        .strategy_refused, .strategy_failed => {
            if (state.phase != .executing) return .passthrough_exhausted;
            state.active_strategy = null;
            return advanceToNextStrategy(state, now_ms);
        },
    }
}

fn needsAttribution(kind: StrategyKind) bool {
    return kind == .surgical_prune or kind == .rewrite_prompt;
}

fn isBudgetExhausted(state: *const State, now_ms: u64) bool {
    if (state.attempts_used >= state.max_attempts) return true;
    if (now_ms -| state.started_ms >= state.wall_budget_ms) return true;
    return false;
}

fn advanceToNextStrategy(state: *State, now_ms: u64) Action {
    if (state.next_index >= state.plan.len or isBudgetExhausted(state, now_ms)) {
        state.phase = .exhausted;
        state.active_strategy = null;
        return .passthrough_exhausted;
    }
    const candidate = state.plan.items[state.next_index];
    if (needsAttribution(candidate) and !state.attribution_done) {
        state.phase = .attributing;
        return .run_attribution;
    }
    return dispatchCurrentStrategy(state);
}

fn dispatchCurrentStrategy(state: *State) Action {
    if (state.next_index >= state.plan.len or state.attempts_used >= state.max_attempts) {
        state.phase = .exhausted;
        state.active_strategy = null;
        return .passthrough_exhausted;
    }
    const chosen = state.plan.items[state.next_index];
    state.next_index += 1;
    state.attempts_used += 1;
    state.phase = .executing;
    state.active_strategy = chosen;
    return .{ .run_strategy = chosen };
}

test "policy adapts strategy order to refusal layer and respects policy depth" {
    const pre = buildStrategyPlan(.{
        .policy = .full,
        .layer = .pre_filter,
        .has_prior_context = true,
        .thinking_loop_detected = false,
        .has_fallback_candidates = true,
    });
    try std.testing.expectEqualSlices(StrategyKind, &.{
        .multi_provider_fallback,
        .isolate_latest_prompt,
        .surgical_prune,
        .rewrite_prompt,
    }, pre.slice());

    const loop = buildStrategyPlan(.{
        .policy = .full,
        .layer = .thinking_loop,
        .has_prior_context = true,
        .thinking_loop_detected = true,
        .has_fallback_candidates = true,
    });
    try std.testing.expectEqualSlices(StrategyKind, &.{
        .reset_reasoning,
        .surgical_prune,
        .rewrite_prompt,
        .multi_provider_fallback,
    }, loop.slice());

    const detect_only = buildStrategyPlan(.{
        .policy = .detect,
        .layer = .pre_filter,
        .has_prior_context = true,
        .thinking_loop_detected = false,
        .has_fallback_candidates = true,
    });
    try std.testing.expectEqual(@as(usize, 0), detect_only.slice().len);
}

test "policy state machine enforces R3.3 replay safety, attribution once, budgets, and cancellation" {
    var state: State = .{};
    const plan = buildStrategyPlan(.{
        .policy = .full,
        .layer = .mid_stream_guardrail,
        .has_prior_context = true,
        .thinking_loop_detected = false,
        .has_fallback_candidates = true,
    });

    // Replay unsafe immediately exhausts without issuing any strategy (R3.3).
    try std.testing.expectEqual(Action.passthrough_exhausted, step(&state, .{
        .start = .{ .plan = plan, .replay_safe = false },
    }, 1_000));
    try std.testing.expectEqual(Phase.exhausted, state.phase);

    // Normal full progression: isolate -> attribution -> surgical_prune -> rewrite -> multi_provider_fallback -> exhausted.
    try std.testing.expectEqual(Action{ .run_strategy = .isolate_latest_prompt }, step(&state, .{
        .start = .{ .plan = plan, .replay_safe = true, .max_attempts = 4 },
    }, 1_000));
    try std.testing.expectEqual(Action.run_attribution, step(&state, .strategy_refused, 2_000));
    try std.testing.expectEqual(Action{ .run_strategy = .surgical_prune }, step(&state, .attribution_complete, 3_000));
    // Attribution already ran, so rewrite runs directly without re-attributing.
    try std.testing.expectEqual(Action{ .run_strategy = .rewrite_prompt }, step(&state, .strategy_refused, 4_000));
    try std.testing.expectEqual(Action{ .run_strategy = .multi_provider_fallback }, step(&state, .strategy_refused, 5_000));
    try std.testing.expectEqual(Action{ .commit_recovered = .multi_provider_fallback }, step(&state, .strategy_succeeded, 6_000));
    try std.testing.expectEqual(Phase.succeeded, state.phase);

    // Wall-time budget exhaustion stops recovery cleanly.
    var timed: State = .{};
    try std.testing.expectEqual(Action{ .run_strategy = .isolate_latest_prompt }, step(&timed, .{
        .start = .{ .plan = plan, .replay_safe = true, .wall_budget_ms = 5_000 },
    }, 10_000));
    try std.testing.expectEqual(Action.passthrough_exhausted, step(&timed, .strategy_refused, 16_000));

    // Cancellation stops immediately from any phase.
    var cancelling: State = .{};
    _ = step(&cancelling, .{ .start = .{ .plan = plan, .replay_safe = true } }, 100);
    try std.testing.expectEqual(Action.abort_cancelled, step(&cancelling, .cancelled, 200));
    try std.testing.expectEqual(Phase.cancelled, cancelling.phase);
}

test "exhaustive state-space check enforces RefusalRecovery.tla invariants across all policies and layers" {
    const policies = [_]RefusalPolicy{ .off, .detect, .prune, .rewrite, .fallback, .full };
    const layers = [_]RefusalLayer{ .pre_filter, .mid_stream_guardrail, .model_soft_refusal, .thinking_loop, .unknown };
    const bools = [_]bool{ false, true };

    for (policies) |pol| {
        for (layers) |layer| {
            for (bools) |has_prior| {
                for (bools) |loop_det| {
                    for (bools) |has_fb| {
                        for (bools) |replay_safe| {
                            for ([_]u8{ 1, 2, 4 }) |max_att| {
                                const plan = buildStrategyPlan(.{
                                    .policy = pol,
                                    .layer = layer,
                                    .has_prior_context = has_prior,
                                    .thinking_loop_detected = loop_det,
                                    .has_fallback_candidates = has_fb,
                                });
                                var st: State = .{};
                                var attr_runs: usize = 0;
                                var steps_taken: usize = 0;
                                var now_ms: u64 = 1_000;
                                var action = step(&st, .{ .start = .{
                                    .plan = plan,
                                    .replay_safe = replay_safe,
                                    .max_attempts = max_att,
                                } }, now_ms);

                                while (steps_taken < 32) : (steps_taken += 1) {
                                    // Invariant: BoundedAttempts
                                    try std.testing.expect(st.attempts_used <= max_att);
                                    try std.testing.expect(st.attempts_used <= max_recovery_attempts_per_step);
                                    // Invariant: NoReplayWhenUnsafe (R3.3)
                                    if (!replay_safe) {
                                        try std.testing.expectEqual(@as(u8, 0), st.attempts_used);
                                        try std.testing.expect(st.phase != .executing);
                                    }
                                    switch (action) {
                                        .run_attribution => {
                                            attr_runs += 1;
                                            // Invariant: AttributionAtMostOnce
                                            try std.testing.expect(attr_runs <= 1);
                                            now_ms += 500;
                                            action = step(&st, .attribution_complete, now_ms);
                                        },
                                        .run_strategy => {
                                            now_ms += 500;
                                            action = step(&st, .strategy_refused, now_ms);
                                        },
                                        .commit_recovered, .passthrough_exhausted, .abort_cancelled => break,
                                    }
                                }
                                // Liveness: EventuallyTerminates
                                try std.testing.expect(
                                    st.phase == .succeeded or st.phase == .exhausted or st.phase == .cancelled,
                                );
                            }
                        }
                    }
                }
            }
        }
    }
}
