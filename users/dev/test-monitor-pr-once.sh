#!/usr/bin/env bash
# Guard: `monitor-pr.py --once` performs exactly ONE evaluation pass and never
# sleeps. The watchdog in the shepherding skill depends on this -- a wake that
# blocks for a full budget defeats the point of sleeping in the first place.
set -euo pipefail

SCRIPT="assets/opencode/skills/shepherding-pull-requests/monitor-pr.py"
[ -f "$SCRIPT" ] || { echo "FAIL: $SCRIPT not found (run from repo root)"; exit 1; }

stub=$(mktemp -d)
trap 'rm -rf "$stub"' EXIT

# Helper to generate a `gh` stub for a given CI payload and PR state.
# GraphQL reviewThreads returns empty nodes with pageInfo to satisfy pagination check.
make_stub() {
  local ci_json="$1"
  local pr_state="$2"

  printf '#!%s\n' "$(command -v bash)" > "$stub/gh"
  cat >> "$stub/gh" <<STUB
case "\$*" in
  *"pr checks"*) cat <<'CI_EOF'
$ci_json
CI_EOF
  ;;
  *"pr view"*) cat <<'PR_EOF'
{"number":1,"url":"https://github.com/o/r/pull/1","state":"$pr_state","baseRefName":"main","headRefName":"topic","author":{"login":"someone"}}
PR_EOF
  ;;
  *graphql*) echo '{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}' ;;
  *) echo '[]' ;;
esac
STUB
  chmod +x "$stub/gh"
}

fail=0

# Case 1: CI pending, PR open, no reviews -> exit 4 (CI moving / not yet settled)
make_stub '[{"name":"build","state":"IN_PROGRESS","bucket":"pending"}]' "OPEN"
start=$(date +%s)
set +e
out=$(PATH="$stub:$PATH" python3 "$SCRIPT" --once --lgtm-bound no 1 2>&1)
code=$?
set -e
elapsed=$(( $(date +%s) - start ))

if ! grep -q -- "--- iteration 1 ---" <<<"$out"; then
  echo "FAIL [case 1]: no iteration ran"; fail=1
fi

if grep -q -- "--- iteration 2 ---" <<<"$out"; then
  echo "FAIL [case 1]: --once ran more than one iteration"; fail=1
fi

if [ "$elapsed" -ge 10 ]; then
  echo "FAIL [case 1]: --once slept (${elapsed}s); it must not"; fail=1
fi

if [ "$code" -ne 4 ]; then
  echo "FAIL [case 1]: expected exit 4 (CI moving) on pending CI, got $code"; fail=1
fi

if grep -q "Re-invoke this script to keep polling" <<<"$out"; then
  echo "FAIL [case 1]: --once printed the polling-loop guidance"; fail=1
fi

# Case 2: CI green, PR open, no reviews, --lgtm-bound yes -> exit 3 (waiting on reviewer approval)
make_stub '[{"name":"build","state":"SUCCESS","bucket":"pass"}]' "OPEN"
start=$(date +%s)
set +e
out=$(PATH="$stub:$PATH" python3 "$SCRIPT" --once --lgtm-bound yes 1 2>&1)
code=$?
set -e
elapsed=$(( $(date +%s) - start ))

if ! grep -q -- "--- iteration 1 ---" <<<"$out"; then
  echo "FAIL [case 2]: no iteration ran"; fail=1
fi

if grep -q -- "--- iteration 2 ---" <<<"$out"; then
  echo "FAIL [case 2]: --once ran more than one iteration"; fail=1
fi

if [ "$elapsed" -ge 10 ]; then
  echo "FAIL [case 2]: --once slept (${elapsed}s); it must not"; fail=1
fi

if [ "$code" -ne 3 ]; then
  echo "FAIL [case 2]: expected exit 3 (waiting on reviewer) on green CI with lgtm-bound yes, got $code"; fail=1
fi

if grep -q "Re-invoke this script to keep polling" <<<"$out"; then
  echo "FAIL [case 2]: --once printed the polling-loop guidance"; fail=1
fi

# Case 3: PR state CLOSED -> exit 2, stdout/stderr mentions closed without merging
make_stub '[{"name":"build","state":"SUCCESS","bucket":"pass"}]' "CLOSED"
start=$(date +%s)
set +e
out=$(PATH="$stub:$PATH" python3 "$SCRIPT" --once --lgtm-bound no 1 2>&1)
code=$?
set -e
elapsed=$(( $(date +%s) - start ))

if [ "$code" -ne 2 ]; then
  echo "FAIL [case 3]: expected exit 2 on closed PR, got $code"; fail=1
fi

if ! grep -qi "closed without merging" <<<"$out"; then
  echo "FAIL [case 3]: expected output to mention 'closed without merging', got: $out"; fail=1
fi

# Case 4: PR state MERGED -> exit 0, stdout/stderr mentions merged / complete
make_stub '[{"name":"build","state":"SUCCESS","bucket":"pass"}]' "MERGED"
start=$(date +%s)
set +e
out=$(PATH="$stub:$PATH" python3 "$SCRIPT" --once --lgtm-bound no 1 2>&1)
code=$?
set -e
elapsed=$(( $(date +%s) - start ))

if [ "$code" -ne 0 ]; then
  echo "FAIL [case 4]: expected exit 0 on merged PR, got $code"; fail=1
fi

if ! grep -qi "merged" <<<"$out"; then
  echo "FAIL [case 4]: expected output to mention 'merged', got: $out"; fail=1
fi

[ "$fail" -eq 0 ] || { echo "--- output ---"; echo "$out"; exit 1; }

# --- Default mode is ONE pass (lgtm-0q1b.50) --------------------------------
# The skill no longer polls CI: lgtm-shepherd wakes the author on ci_red,
# needs_reply, conflicted and base_merged. So a bare invocation must behave
# like --once, and only an explicit --loop may sleep, under a cap.

export XDG_STATE_HOME="$stub/state"
pending='[{"name":"build","state":"IN_PROGRESS","bucket":"pending"}]'

# Case 5: no flags, CI pending -> one pass, no sleep, exit 4, end-the-turn guidance
make_stub "$pending" "OPEN"
start=$(date +%s)
set +e
out=$(PATH="$stub:$PATH" python3 "$SCRIPT" --lgtm-bound no 1 2>&1)
code=$?
set -e
elapsed=$(( $(date +%s) - start ))
if grep -q -- "--- iteration 2 ---" <<<"$out"; then
  echo "FAIL [case 5]: default mode ran more than one iteration"; fail=1
fi
if [ "$elapsed" -ge 10 ]; then
  echo "FAIL [case 5]: default mode slept (${elapsed}s)"; fail=1
fi
if [ "$code" -ne 4 ]; then
  echo "FAIL [case 5]: expected exit 4 on pending CI, got $code"; fail=1
fi
if ! grep -q "END THE TURN" <<<"$out"; then
  echo "FAIL [case 5]: default mode did not tell the agent to end the turn"; fail=1
fi
if grep -q "Re-invoke this script to keep polling" <<<"$out"; then
  echo "FAIL [case 5]: default mode printed polling-loop guidance"; fail=1
fi
if [ -e "$XDG_STATE_HOME/monitor-pr" ]; then
  echo "FAIL [case 5]: a single pass wrote the loop ledger"; fail=1
fi

# Case 6: --loop polls more than once within its budget
make_stub "$pending" "OPEN"
start=$(date +%s)
set +e
out=$(PATH="$stub:$PATH" python3 "$SCRIPT" --loop --budget-seconds 11 --interval 10 --lgtm-bound no 1 2>&1)
code=$?
set -e
elapsed=$(( $(date +%s) - start ))
if ! grep -q -- "--- iteration 2 ---" <<<"$out"; then
  echo "FAIL [case 6]: --loop did not poll a second time"; fail=1
fi
if [ "$elapsed" -ge 20 ]; then
  echo "FAIL [case 6]: --loop overran its 11s budget (${elapsed}s)"; fail=1
fi
if [ "$code" -ne 4 ]; then
  echo "FAIL [case 6]: expected exit 4 on pending CI, got $code"; fail=1
fi
if grep -q "Re-invoke this script to keep polling" <<<"$out"; then
  echo "FAIL [case 6]: --loop told the agent to re-invoke"; fail=1
fi

# Case 7: --budget-seconds alone (old callers) still loops, under the same cap
rm -rf "$XDG_STATE_HOME"
make_stub "$pending" "OPEN"
set +e
out=$(PATH="$stub:$PATH" python3 "$SCRIPT" --budget-seconds 11 --interval 10 --lgtm-bound no 1 2>&1)
set -e
if ! grep -q -- "--- iteration 2 ---" <<<"$out"; then
  echo "FAIL [case 7]: --budget-seconds without --loop did not loop"; fail=1
fi

# Case 8: the per-head loop cap. Spend it, then --loop must refuse to sleep.
rm -rf "$XDG_STATE_HOME"
make_stub "$pending" "OPEN"
cap=$(python3 - "$SCRIPT" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("m", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m.MAX_LOOP_PER_HEAD_SEC)
PY
)
mkdir -p "$XDG_STATE_HOME/monitor-pr"
printf '{"o/r#1@unknown": %s}\n' "$cap" > "$XDG_STATE_HOME/monitor-pr/loop-ledger.json"
start=$(date +%s)
set +e
out=$(PATH="$stub:$PATH" python3 "$SCRIPT" --loop --interval 10 --lgtm-bound no 1 2>&1)
code=$?
set -e
elapsed=$(( $(date +%s) - start ))
if grep -q -- "--- iteration 2 ---" <<<"$out"; then
  echo "FAIL [case 8]: --loop polled again after the per-head cap was spent"; fail=1
fi
if [ "$elapsed" -ge 10 ]; then
  echo "FAIL [case 8]: --loop slept after the cap was spent (${elapsed}s)"; fail=1
fi
if ! grep -qi "loop cap" <<<"$out"; then
  echo "FAIL [case 8]: no loop-cap message"; fail=1
fi
if [ "$code" -ne 4 ]; then
  echo "FAIL [case 8]: expected exit 4 on pending CI, got $code"; fail=1
fi

# Case 8b: --interval below the floor is raised (the ledger caps time, not calls)
rm -rf "$XDG_STATE_HOME"
make_stub "$pending" "OPEN"
set +e
out=$(PATH="$stub:$PATH" python3 "$SCRIPT" --loop --budget-seconds 11 --interval 1 --lgtm-bound no 1 2>&1)
set -e
if grep -q -- "--- iteration 3 ---" <<<"$out"; then
  echo "FAIL [case 8b]: --interval 1 was not raised to the floor"; fail=1
fi

# Case 8c: --loop --budget-seconds 0 is one pass, not a spent cap
rm -rf "$XDG_STATE_HOME"
make_stub "$pending" "OPEN"
set +e
out=$(PATH="$stub:$PATH" python3 "$SCRIPT" --loop --budget-seconds 0 --lgtm-bound no 1 2>&1)
set -e
if grep -qi "loop cap" <<<"$out"; then
  echo "FAIL [case 8c]: a zero budget reported a spent loop cap"; fail=1
fi

# Case 9: budget arithmetic (pure function): per-call cap, and what is left of the per-head cap
if ! python3 - "$SCRIPT" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("m", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
C, H = m.MAX_LOOP_BUDGET_SEC, m.MAX_LOOP_PER_HEAD_SEC
assert C < 300, "a single call must return inside the 5-minute prompt-cache TTL"
assert m.effective_budget(9999, 0) == C, m.effective_budget(9999, 0)
assert m.effective_budget(60, 0) == 60
assert m.effective_budget(60, H - 5) == 5
assert m.effective_budget(60, H) == 0
assert m.effective_budget(60, H + 100) == 0
PY
then
  echo "FAIL [case 9]: effective_budget arithmetic"; fail=1
fi

[ "$fail" -eq 0 ] || { echo "--- output ---"; echo "$out"; exit 1; }
echo "PASS: monitor-pr.py: one pass by default and with --once (moving CI 4, reviewer wait 3, closed 2, merged 0); --loop polls under a per-call and per-head cap"
