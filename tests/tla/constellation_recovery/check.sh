#!/bin/sh
# Model-check Constellation's refusal-recovery policy state machine with TLC
# and verify each planted mutation is caught by its target invariant (R7.2).
set -eu

cd "$(dirname "$0")"
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'EOF'
RefusalRecovery refusal-recovery -
RefusalRecovery refusal-recovery-mutation-unbounded BoundedAttempts
RefusalRecovery refusal-recovery-mutation-unsafe-replay NoReplayWhenUnsafe
RefusalRecovery refusal-recovery-mutation-double-admission SingleAdmission
EOF
