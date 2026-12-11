--------------------------- MODULE RefusalRecovery ---------------------------
(***************************************************************************)
(* Formal model of Constellation's refusal-recovery decision engine        *)
(* (src/constellation/error_handlers/policy.zig) and outer middleware      *)
(* admission/replay boundaries (middleware.zig).                           *)
(*                                                                         *)
(* Key safety & liveness properties checked across all interleavings:      *)
(*   - TypeOK: every state variable stays in its well-typed domain.        *)
(*   - SingleAdmission: the parent provider admission is called once per   *)
(*     outer turn, never repeated by internal recovery sub-calls.          *)
(*   - BoundedAttempts: recovery attempts never exceed MaxAttempts.        *)
(*   - NoReplayWhenUnsafe: if a tool call started (replaySafe = FALSE),    *)
(*     zero recovery strategies are dispatched (RULES.md R3.3).            *)
(*   - AttributionAtMostOnce: context attribution runs at most once per    *)
(*     outer turn across all strategies.                                   *)
(*   - EventuallyTerminates: under weak fairness, every turn reaches a     *)
(*     terminal phase (succeeded, exhausted, or cancelled).                *)
(*                                                                         *)
(* Bug selects one planted defect for mutation verification (R7.2).        *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    MaxAttempts,    \* hard cap on recovery attempts (policy.max_recovery_attempts_per_step)
    PlanLen,        \* length of the strategy plan (0..4)
    Bug             \* "none", "unbounded", "unsafe_replay", "double_admission", "double_attribution"

Bugs == {"none", "unbounded", "unsafe_replay", "double_admission", "double_attribution"}
ASSUME /\ MaxAttempts \in 1..4 /\ PlanLen \in 0..4 /\ Bug \in Bugs

Phases == {"idle", "attributing", "executing", "succeeded", "exhausted", "cancelled"}
Terminal == {"succeeded", "exhausted", "cancelled"}

VARIABLES
    phase,
    admissions,       \* count of parent admission.admit() calls
    replaySafe,       \* FALSE when an unrepeatable tool call already started
    nextIdx,          \* 0..PlanLen cursor into strategy plan
    attemptsUsed,     \* count of dispatched recovery strategies
    attributionRuns,  \* count of attribution calls in this outer step
    needsAttrAt,      \* subset of 1..PlanLen requiring attribution before dispatch
    budgetExpired     \* abstract wall-clock budget exhaustion

vars == <<phase, admissions, replaySafe, nextIdx, attemptsUsed,
          attributionRuns, needsAttrAt, budgetExpired>>

TypeOK ==
    /\ phase \in Phases
    /\ admissions \in 0..5
    /\ replaySafe \in BOOLEAN
    /\ nextIdx \in 0..PlanLen
    /\ attemptsUsed \in 0..(PlanLen + 2)
    /\ attributionRuns \in 0..(PlanLen + 2)
    /\ needsAttrAt \subseteq (1..PlanLen)
    /\ budgetExpired \in BOOLEAN

Init ==
    /\ phase = "idle"
    /\ admissions = 1
    /\ replaySafe \in BOOLEAN
    /\ nextIdx = 0
    /\ attemptsUsed = 0
    /\ attributionRuns = 0
    /\ needsAttrAt \in SUBSET (1..PlanLen)
    /\ budgetExpired = FALSE

CanDispatch ==
    /\ nextIdx < PlanLen
    /\ IF Bug = "unbounded" THEN TRUE ELSE attemptsUsed < MaxAttempts
    /\ ~budgetExpired

StepNeedsAttribution ==
    /\ (nextIdx + 1) \in needsAttrAt
    /\ IF Bug = "double_attribution" THEN TRUE ELSE attributionRuns = 0

Start ==
    /\ phase = "idle"
    /\ IF (Bug /= "unsafe_replay" /\ ~replaySafe) \/ PlanLen = 0
       THEN /\ phase' = "exhausted"
            /\ UNCHANGED <<admissions, replaySafe, nextIdx, attemptsUsed,
                           attributionRuns, needsAttrAt, budgetExpired>>
       ELSE IF StepNeedsAttribution
            THEN /\ phase' = "attributing"
                 /\ attributionRuns' = attributionRuns + 1
                 /\ UNCHANGED <<admissions, replaySafe, nextIdx, attemptsUsed,
                                needsAttrAt, budgetExpired>>
            ELSE /\ phase' = "executing"
                 /\ nextIdx' = nextIdx + 1
                 /\ attemptsUsed' = attemptsUsed + 1
                 /\ admissions' = IF Bug = "double_admission" THEN admissions + 1 ELSE admissions
                 /\ UNCHANGED <<replaySafe, attributionRuns, needsAttrAt, budgetExpired>>

AttributionComplete ==
    /\ phase = "attributing"
    /\ IF ~CanDispatch
       THEN /\ phase' = "exhausted"
            /\ UNCHANGED <<admissions, replaySafe, nextIdx, attemptsUsed,
                           attributionRuns, needsAttrAt, budgetExpired>>
       ELSE /\ phase' = "executing"
            /\ nextIdx' = nextIdx + 1
            /\ attemptsUsed' = attemptsUsed + 1
            /\ admissions' = IF Bug = "double_admission" THEN admissions + 1 ELSE admissions
            /\ UNCHANGED <<replaySafe, attributionRuns, needsAttrAt, budgetExpired>>

StrategySucceeded ==
    /\ phase = "executing"
    /\ phase' = "succeeded"
    /\ UNCHANGED <<admissions, replaySafe, nextIdx, attemptsUsed,
                   attributionRuns, needsAttrAt, budgetExpired>>

StrategyRefusedOrFailed ==
    /\ phase = "executing"
    /\ IF ~CanDispatch
       THEN /\ phase' = "exhausted"
            /\ UNCHANGED <<admissions, replaySafe, nextIdx, attemptsUsed,
                           attributionRuns, needsAttrAt, budgetExpired>>
       ELSE IF StepNeedsAttribution
            THEN /\ phase' = "attributing"
                 /\ attributionRuns' = attributionRuns + 1
                 /\ UNCHANGED <<admissions, replaySafe, nextIdx, attemptsUsed,
                                needsAttrAt, budgetExpired>>
            ELSE /\ phase' = "executing"
                 /\ nextIdx' = nextIdx + 1
                 /\ attemptsUsed' = attemptsUsed + 1
                 /\ admissions' = IF Bug = "double_admission" THEN admissions + 1 ELSE admissions
                 /\ UNCHANGED <<replaySafe, attributionRuns, needsAttrAt, budgetExpired>>

WallBudgetExpires ==
    /\ phase \notin Terminal
    /\ ~budgetExpired
    /\ budgetExpired' = TRUE
    /\ UNCHANGED <<phase, admissions, replaySafe, nextIdx, attemptsUsed,
                   attributionRuns, needsAttrAt>>

Cancel ==
    /\ phase \notin Terminal
    /\ phase' = "cancelled"
    /\ UNCHANGED <<admissions, replaySafe, nextIdx, attemptsUsed,
                   attributionRuns, needsAttrAt, budgetExpired>>

StutterDone ==
    /\ phase \in Terminal
    /\ UNCHANGED vars

Next ==
    \/ Start
    \/ AttributionComplete
    \/ StrategySucceeded
    \/ StrategyRefusedOrFailed
    \/ WallBudgetExpires
    \/ Cancel
    \/ StutterDone

Fairness ==
    /\ WF_vars(Start)
    /\ WF_vars(AttributionComplete)
    /\ WF_vars(StrategySucceeded \/ StrategyRefusedOrFailed \/ Cancel)

Spec == Init /\ [][Next]_vars /\ Fairness

\* Safety invariants
SingleAdmission == admissions = 1
BoundedAttempts == attemptsUsed <= MaxAttempts
NoReplayWhenUnsafe == (~replaySafe) => (attemptsUsed = 0 /\ phase /= "executing")
AttributionAtMostOnce == attributionRuns <= 1

\* Liveness
EventuallyTerminates == <>(phase \in Terminal)

=============================================================================
