#!/usr/bin/env bash
# Tests for the em-ci schedule (eternal-machinery bead evos1): lib.sh's
# evaluator at fixed instants, and one controller pass against a stubbed API.
# Run: bash pkgs/em-ci-schedule/test.sh   (flake check em-ci-schedule-tests
# pins the count).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
t() { TZ=America/New_York date -d "$1" +%s; }

# expect <value> <now-string> <state> [<marker-string>|-|never] <desc>
expect() {
  local out st mk
  out=$(emci_sched_eval "$1" "$(t "$2")")
  st=${out%% *}; mk=${out#* }; mk=${mk%% *}
  if [ "$st" != "$3" ]; then bad "$5: got '$out'"; return; fi
  case "$4" in
    -|never) [ "$mk" = "$4" ] || { bad "$5: marker '$mk' != '$4' ($out)"; return; } ;;
    *) [ "$mk" = "$(t "$4")" ] || { bad "$5: marker $mk != $(t "$4") ($out)"; return; } ;;
  esac
  ok
}

# 2026-12-07 is a Monday; 12-12 a Saturday.
expect ""     "2026-12-07 07:59" on  -                  "auto: Monday 07:59 is before work -> on"
expect ""     "2026-12-07 08:00" off "2026-12-07 18:00" "auto: Monday 08:00 -> off until 18:00"
expect "auto" "2026-12-07 17:59" off "2026-12-07 18:00" "auto: Monday 17:59 -> off"
expect "auto" "2026-12-07 18:00" on  -                  "auto: Monday 18:00 -> on"
expect "auto" "2026-12-11 12:00" off "2026-12-11 18:00" "auto: Friday noon -> off"
expect "auto" "2026-12-12 12:00" on  -                  "auto: Saturday noon -> on"
expect "auto" "2026-12-13 12:00" on  -                  "auto: Sunday noon -> on"
expect " auto  " "2026-12-07 12:00" off "2026-12-07 18:00" "whitespace around auto"
expect "on"   "2026-12-07 12:00" on  -                  "forced on in working hours"
expect "off"  "2026-12-12 12:00" off never              "forced off at the weekend, no end"
expect "on until 2026-12-07T23:59:59-05:00"  "2026-12-07 12:00" on - "on until tonight, before it"
expect "on until 2026-12-07T23:59:59-05:00"  "2026-12-08 09:00" off "2026-12-08 18:00" "on until last night lapses -> auto (Tue working)"
expect "off until 2026-12-14T08:00:00-05:00" "2026-12-12 12:00" off "2026-12-14 08:00" "off for the weekend -> marker Mon 08:00"
expect "off until 2026-12-14T08:00:00-05:00" "2026-12-14 08:00" off "2026-12-14 18:00" "weekend off lapses into Monday's working hours"
expect "off until 2026-12-07T20:00:00-05:00" "2026-12-07 21:00" on - "off until 20:00 lapsed at 21:00 -> auto on"
expect "sideways" "2026-12-07 12:00" off "2026-12-07 18:00" "garbage -> auto"
expect "on until never-ever" "2026-12-12 12:00" on - "unparseable until -> auto (weekend on)"
expect "on whenever" "2026-12-07 12:00" off "2026-12-07 18:00" "on without until keyword -> auto"
# DST: 2026-03-09 is the Monday after US spring-forward; 18:00 EDT.
expect "auto" "2026-03-09 12:00" off "2026-03-09 18:00" "DST Monday: window end is 18:00 local"
EMCI_WORK_START=09:30 EMCI_WORK_END=17:00 expect "auto" "2026-12-07 09:00" on - "configurable start: 09:00 before 09:30"
EMCI_WORK_DAYS=1-4 expect "auto" "2026-12-11 12:00" on - "configurable days: Friday off-work"
reason=$(emci_sched_eval "on until 2026-12-07T23:59:59-05:00" "$(t '2026-12-07 12:00')")
[[ $reason == *"forced on until Mon 2026-12-07 23:59"* ]] && ok || bad "reason names the end in local time: $reason"

# ---- controller pass against a stub -------------------------------------
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# Absolute shebang: the flake-check sandbox has no /usr/bin/env.
{ echo "#!$(command -v bash)"; cat; } >"$tmp/stub" <<'EOF'
echo "$*" >>"$STUB_LOG"
case "$1 $2" in
  "GET /repos/o/r/actions/variables/CLOUDBOX_CI")
    [ -n "${STUB_VAR+x}" ] || exit 22
    jq -cn --arg v "$STUB_VAR" '{name:"CLOUDBOX_CI",value:$v}' ;;
  "GET /repos/o/r/actions/runners?per_page=100") cat "$STUB_RUNNERS" ;;
  PUT*) [ -z "${STUB_PUT_FAIL:-}" ] || exit 22; echo '{}' ;;
  *) echo "unexpected $*" >&2; exit 99 ;;
esac
EOF
chmod +x "$tmp/stub"
runners() { # name:labels(comma) ...
  local items="" n l
  for r in "$@"; do
    n=${r%%:*}; l=${r#*:}
    items="$items$(jq -cn --arg n "$n" --arg l "$l" --argjson id "${#items}" \
      '{id: $id, name: $n, status: "online", busy: false,
        labels: ([{name:"self-hosted",type:"read-only"}] + ($l | split(",") | map(select(. != "")) | map({name: ., type: "custom"})))}'),"
  done
  echo "{\"runners\":[${items%,}]}" >"$tmp/runners.json"
}
pass_at() { # $1 now string; rest env via caller
  : >"$tmp/log"
  EMCI_NOW=$(t "$1") EMCI_GH_API_STUB="$tmp/stub" STUB_LOG="$tmp/log" STUB_RUNNERS="$tmp/runners.json" \
    EMCI_REPO=o/r EMCI_VARIABLE=CLOUDBOX_CI EMCI_RUNNER_PREFIX=cloudbox-em-ci- \
    EMCI_ON_LABELS="em-ci em-ci-light em-ci-control" \
    bash -c ". '$here/lib.sh'; . '$here/controller.sh'" >"$tmp/out" 2>&1
}
puts() { grep -c '^PUT' "$tmp/log" || true; }

runners cloudbox-em-ci-1:em-ci,em-ci-light,em-ci-control cloudbox-em-ci-2:em-ci,em-ci-light,em-ci-control gamebox-em-ci-1:em-ci
STUB_VAR=auto pass_at "2026-12-07 12:00"
[ "$(puts)" = 2 ] && ok || bad "working hours: both cloudbox runners relabelled ($(cat "$tmp/log"))"
grep -q "^PUT /repos/o/r/actions/runners/[0-9]*/labels {\"labels\":\[\"em-ci-off-until-$(t '2026-12-07 18:00')\"\]}" "$tmp/log" && ok || bad "off label carries the 18:00 marker ($(cat "$tmp/log"))"
! grep -q 'gamebox' "$tmp/log" && ok || bad "gamebox untouched"

runners "cloudbox-em-ci-1:em-ci-off-until-$(t '2026-12-07 18:00')" cloudbox-em-ci-2:em-ci-control,em-ci-light,em-ci
STUB_VAR=auto pass_at "2026-12-07 12:00"
[ "$(puts)" = 1 ] && ok || bad "only the drifted runner is written ($(cat "$tmp/log"))"

STUB_VAR=auto pass_at "2026-12-07 19:00"
[ "$(puts)" = 1 ] && ok || bad "evening: the off runner is turned on, the on one left ($(cat "$tmp/log"))"
grep -q '"em-ci","em-ci-control","em-ci-light"' "$tmp/log" && ok || bad "on labels written sorted ($(cat "$tmp/log"))"

runners cloudbox-em-ci-1:em-ci,em-ci-light,em-ci-control
unset STUB_VAR
pass_at "2026-12-07 12:00"
[ "$(puts)" = 1 ] && grep -q 'em-ci-off-until' "$tmp/log" && ok || bad "unreadable variable -> auto (off in working hours) ($(cat "$tmp/out"))"

STUB_VAR="on until 2026-12-07T23:59:59-05:00" pass_at "2026-12-07 12:00"
[ "$(puts)" = 0 ] && ok || bad "forced on in working hours leaves on labels ($(cat "$tmp/log"))"

STUB_VAR="off" pass_at "2026-12-12 12:00"
grep -q 'em-ci-off-until-never' "$tmp/log" && ok || bad "forced off -> marker never ($(cat "$tmp/log"))"

STUB_VAR=auto STUB_PUT_FAIL=1 pass_at "2026-12-07 12:00"; rc=$?
[ "$rc" != 0 ] && ok || bad "failed PUT exits non-zero"

echo "em-ci-schedule tests: $pass passed, $fail failed"
[ "$fail" = 0 ]
