#!/usr/bin/env bash
# Tests for the em-ci cloudbox switch (eternal-machinery beads evos1, stue2):
# lib.sh's variable evaluator, pressure decision and host measurement, and
# controller passes against a stubbed API and a fake host.
# Run: bash pkgs/em-ci-schedule/test.sh   (flake check em-ci-schedule-tests
# pins the count).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
t() { TZ=America/New_York date -d "$1" +%s; }   # "@<epoch>" passes through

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

# ---- the variable --------------------------------------------------------
expect ""     "2026-12-07 12:00" auto - "unset -> auto"
expect "auto" "2026-12-12 03:00" auto - "auto -> auto, any day, any hour"
expect " auto  " "2026-12-07 12:00" auto - "whitespace around auto"
expect "on"   "2026-12-07 12:00" on  never              "forced on, no end"
expect "off"  "2026-12-12 12:00" off never              "forced off, no end"
expect "on until 2026-12-07T23:59:59-05:00"  "2026-12-07 12:00" on "2026-12-07 23:59:59" "on until tonight, before it"
expect "on until 2026-12-07T23:59:59-05:00"  "2026-12-08 09:00" auto - "on until last night lapses -> auto"
expect "off until 2026-12-14T08:00:00-05:00" "2026-12-12 12:00" off "2026-12-14 08:00" "off for the weekend -> marker Mon 08:00"
expect "sideways" "2026-12-07 12:00" auto - "garbage -> auto"
expect "on until never-ever" "2026-12-12 12:00" auto - "unparseable until -> auto"
expect "on whenever" "2026-12-07 12:00" auto - "on without until keyword -> auto"
# Relative or zone-less untils never lapse if re-read each pass: refused (auto).
expect "off until tomorrow" "2026-12-12 12:00" auto - "relative until refused -> auto"
expect "off until 2026-12-12T17:00:00" "2026-12-12 12:00" auto - "zone-less until refused -> auto"
expect "off until @1797300000" "2026-12-12 12:00" off "@1797300000" "@epoch until accepted"
expect "off until 2026-12-12T23:00:00Z" "2026-12-12 12:00" off "2026-12-12 18:00" "Z until accepted (23:00Z = 18:00 EST)"
reason=$(emci_sched_eval "on until 2026-12-07T23:59:59-05:00" "$(t '2026-12-07 12:00')")
[[ $reason == *"forced on until Mon 2026-12-07 23:59"* ]] && ok || bad "reason names the end in New York time: $reason"
reason=$(emci_sched_eval "On" 0)
[[ $reason == *"unrecognised value 'On'"* ]] && ok || bad "an unrecognised value says so: $reason"

# ---- the pressure decision -----------------------------------------------
N=1796760000   # 2026-12-08 12:00 EST, a multiple of 1800
# decide <prev> <last> <cores> <mem> <cpsi> <mpsi> -> sets d_state d_marker d_last d_reason
decide() { read -r d_state d_marker d_last d_reason < <(emci_pressure_decide "$N" "$@"); }
# dexpect <state> <marker> <last> <reason-substring> <desc>
dexpect() {
  [ "$d_state $d_marker $d_last" = "$1 $2 $3" ] && [[ $d_reason == *"$4"* ]] && ok ||
    bad "$5: got '$d_state $d_marker $d_last $d_reason'"
}
decide on 0 2.0 12.0 1.00 0.00;  dexpect on $((N + 1800)) 0 "room (others 2.0 cores" "quiet box: on, lease to the half hour 30 min out"
decide on 0 2.0 12.0 1.00 0.00;  N=$((N + 60)) decide on 0 2.0 12.0 1.00 0.00; dexpect on $((1796760000 + 3600)) 0 "room" "lease rounds up to the next half hour"
decide on 0 8.0 12.0 1.00 0.00;  dexpect off $((N + 900)) $N "cores>=8" "others at 8 cores: off, marker = end of cooldown"
decide on 0 2.0 30.0 1.00 0.00;  dexpect off $((N + 900)) $N "mem>=30" "others at 30 GiB: off"
decide on 0 2.0 12.0 20.0 0.00;  dexpect off $((N + 900)) $N "cpu_psi>=20" "agents stalled on CPU 20%: off"
decide on 0 2.0 12.0 1.00 10.0;  dexpect off $((N + 900)) $N "mem_psi>=10" "host memory pressure 10%: off"
decide off $((N - 900)) 2.0 12.0 1.00 4.00; dexpect on $((N + 1800)) $((N - 900)) "room" "host memory pressure of a busy day (p99 4.4%) lets CI back on"
decide on 0 9.5 31.0 1.00 0.00;  dexpect off $((N + 900)) $N "cores>=8 mem>=30" "every high signal is named"
decide on $((N - 120)) 6.0 12.0 1.00 0.00; dexpect on $((N + 1800)) $((N - 120)) "room" "on, in the band: stays on"
decide off $((N - 120)) 6.0 12.0 1.00 0.00; dexpect off $((N + 900)) $N "easing" "off, in the band: the cooldown restarts"
decide off $((N - 600)) 2.0 12.0 1.00 0.00; dexpect off $((N + 300)) $((N - 600)) "quiet for 10 of 15 min" "off, quiet 10 min: still off"
decide off $((N - 900)) 2.0 12.0 1.00 0.00; dexpect on $((N + 1800)) $((N - 900)) "room" "off, quiet 15 min: on"
decide off $((N - 610)) 2.0 12.0 1.00 0.00; dexpect off $((N + 300)) $((N - 610)) "quiet" "off marker rounds up to 5 min"
decide on 0 NA 12.0 1.00 0.00;   dexpect on $((N + 1800)) 0 "room" "first pass (no cores yet), quiet: on"
decide off $((N - 900)) NA NA NA NA; dexpect on $((N + 1800)) $((N - 900)) "room" "unmeasured signals have no say: fails open to on"
decide on 0 NA 31.0 NA NA;       dexpect off $((N + 900)) $N "mem>=30" "a measured high still counts beside unmeasured ones"
EMCI_P_CORES_HI=12 decide on 0 9.0 12.0 1.00 0.00; dexpect on $((N + 1800)) 0 "room" "thresholds come from the environment"
EMCI_P_COOLDOWN_S=300 decide off $((N - 300)) 2.0 12.0 1.00 0.00; dexpect on $((N + 1800)) $((N - 300)) "room" "cooldown from the environment"

# ---- measuring the host --------------------------------------------------
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fake_host() { # $1 root usage_usec, $2 machine.slice (both CI tenants) usage_usec, $3 MemAvailable kB, $4 ci anon bytes, $5 agents cpu avg60, $6 mem avg60
  mkdir -p "$tmp/cg/machine.slice/machine-emci.slice" "$tmp/cg/user.slice" "$tmp/proc/pressure"
  printf 'usage_usec %s\nuser_usec 1\n' "$1" >"$tmp/cg/cpu.stat"
  printf 'usage_usec %s\n' "$2" >"$tmp/cg/machine.slice/cpu.stat"
  printf 'anon %s\nfile 999999999\nshmem 0\n' "$4" >"$tmp/cg/machine.slice/machine-emci.slice/memory.stat"
  printf 'some avg10=0.00 avg60=%s avg300=0.00 total=1\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=1\n' "$5" >"$tmp/cg/user.slice/cpu.pressure"
  printf 'some avg10=0.00 avg60=%s avg300=0.00 total=1\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=1\n' "$6" >"$tmp/proc/pressure/memory"
  printf 'MemTotal:       65011712 kB\nMemFree:  1 kB\nMemAvailable:   %s kB\n' "$3" >"$tmp/proc/meminfo"
}
measure() { EMCI_NOW=$1 EMCI_CGROOT="$tmp/cg" EMCI_PROC="$tmp/proc" emci_measure "$tmp/usage"; }
rm -f "$tmp/usage"
fake_host 1000000000 400000000 33554432 2147483648 3.50 0.25
[ "$(measure 1000)" = "NA 28.0 3.50 0.25 NA" ] && ok || bad "first pass: cores NA; 62-32-2 = 28.0 GiB others ($(measure 1000))"
fake_host 1600000000 640000000 33554432 2147483648 3.50 0.25
[ "$(measure 1060)" = "6.0 28.0 3.50 0.25 6.0" ] && ok || bad "60 s later: (600-240) s of CPU outside machine.slice / 60 s = 6.0 cores ($(measure 1060))"
fake_host 100 0 33554432 0 3.50 0.25
[ "$(measure 1120 | cut -d' ' -f1)" = NA ] && ok || bad "a counter reset gives NA, not a negative"
# Cores are a 5-minute mean: one busy minute does not read as eight cores.
# (cores used by others in each successive minute -> "mean last")
minutes() { # $1 start epoch, rest: cores per minute; prints the last pass
  local ts=$1 u=1000000000 c out; shift
  rm -f "$tmp/usage"; fake_host "$u" 0 33554432 0 1.00 0.00; measure "$ts" >/dev/null
  for c in "$@"; do
    ts=$((ts + 61)); u=$((u + c * 61000000))
    fake_host "$u" 0 33554432 0 1.00 0.00; out=$(measure "$ts")
  done
  cut -d' ' -f1,5 <<<"$out"
}
[ "$(minutes 5000 2 2 2 2 12)" = "4.0 12.0" ] && ok || bad "a one-minute burst of 12 cores reads 4.0 ($(minutes 5000 2 2 2 2 12))"
[ "$(minutes 5000 2 2 9 9 9 9 9)" = "9.0 9.0" ] && ok || bad "five minutes at 9 cores read 9.0: older passes have left the window ($(minutes 5000 2 2 9 9 9 9 9))"
[ "$(wc -l <"$tmp/usage")" = 6 ] && ok || bad "the state file keeps the window, not everything ($(cat "$tmp/usage"))"
[ "$(EMCI_P_CORES_WINDOW_S=60 minutes 5000 2 2 2 2 12)" = "12.0 12.0" ] && ok || bad "the window comes from the environment"
cp "$tmp/usage" "$tmp/usage.before"; : >"$tmp/cg/machine.slice/cpu.stat"
[[ "$(measure 8000)" == NA* ]] && cmp -s "$tmp/usage" "$tmp/usage.before" && ok || bad "an unreadable machine.slice counter: NA, and the pass is not kept"
fake_host 9000000000 0 33554432 0 1.00 0.00
[[ "$(measure 9000)" != NA* ]] && ok || bad "after a gap longer than the window: the mean since the last pass, not a fault"
printf 'usage 9000 1000000000 0\n' >"$tmp/usage"; fake_host 1300000000 0 33554432 0 1.00 0.00
[ "$(measure 9060 | cut -d' ' -f1)" = 5.0 ] && ok || bad "the one-line state file of the old version still reads"
fake_host 100 0 33554432 0 3.50 0.25; rm -rf "$tmp/cg/machine.slice" "$tmp/cg/user.slice"
[ "$(measure 9120)" = "NA 30.0 NA 0.25 NA" ] && ok || bad "a reset after a full window: NA"
[ "$(measure 9180)" = "0.0 30.0 NA 0.25 0.0" ] && ok || bad "no CI slices, no agents cgroup: CI counts 0, agents' psi NA ($(measure 9180))"
rm -f "$tmp/cg/cpu.stat"
measure 9240 >/dev/null 2>&1 && bad "an unreadable root cpu.stat fails the measurement" || ok

# ---- controller pass against a stub -------------------------------------
# Absolute shebang: the flake-check sandbox has no /usr/bin/env.
{ echo "#!$(command -v bash)"; cat; } >"$tmp/stub" <<'EOF'
echo "$*" >>"$STUB_LOG"
case "$1 $2" in
  "GETCODE /repos/o/r/actions/variables/CLOUDBOX_CI")
    if [ -n "${STUB_VAR_CODE:-}" ]; then echo "$STUB_VAR_CODE"; exit 0; fi
    [ -n "${STUB_VAR+x}" ] || { echo 404; echo '{"message":"Not Found"}'; exit 0; }
    echo 200; jq -cn --arg v "$STUB_VAR" '{name:"CLOUDBOX_CI",value:$v}' ;;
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
    EMCI_STATE_DIR="$tmp/state" EMCI_CGROOT="$tmp/cg" EMCI_PROC="$tmp/proc" \
    run_controller >"$tmp/out" 2>&1
}
# EMCI_CONTROLLER_BIN (the flake check sets it): the packaged controller, run
# with PATH emptied, so a tool missing from its runtimeInputs fails here.
run_controller() {
  if [ -n "${EMCI_CONTROLLER_BIN:-}" ]; then PATH=/var/empty "$EMCI_CONTROLLER_BIN"
  else bash -c "set -euo pipefail; . '$here/lib.sh'; . '$here/controller.sh'"; fi
}
puts() { grep -c '^PUT' "$tmp/log" || true; }
quiet() { fake_host 1000000000 0 50331648 0 1.00 0.00; }   # others: 14 GiB, psi low
busy()  { fake_host 1000000000 0 16777216 0 1.00 0.00; }   # others: 46 GiB
mkdir -p "$tmp/state"; rm -f "$tmp/state/"*

runners cloudbox-em-ci-1:em-ci,em-ci-light,em-ci-control cloudbox-em-ci-2:em-ci,em-ci-light,em-ci-control gamebox-em-ci-1:em-ci
quiet; STUB_VAR=auto pass_at "2026-12-08 12:00"
[ "$(puts)" = 2 ] && grep -q "\"em-ci\",\"em-ci-control\",\"em-ci-light\",\"em-ci-on-until-$(t '2026-12-08 12:30')\"" "$tmp/log" &&
  ok || bad "auto, quiet box at noon on a weekday: on, sorted labels + lease ($(cat "$tmp/log") $(cat "$tmp/out"))"
! grep -q 'gamebox' "$tmp/log" && ok || bad "gamebox untouched"
[ "$(cat "$tmp/state/decision")" = "on 0" ] && ok || bad "decision remembered ($(cat "$tmp/state/decision"))"

runners "cloudbox-em-ci-1:em-ci,em-ci-light,em-ci-control,em-ci-on-until-$(t '2026-12-08 12:30')"
quiet; STUB_VAR=auto pass_at "2026-12-08 12:01"
[ "$(puts)" = 1 ] && ok || bad "past the half hour the lease moves on once ($(cat "$tmp/log"))"
runners "cloudbox-em-ci-1:em-ci,em-ci-light,em-ci-control,em-ci-on-until-$(t '2026-12-08 13:00')"
quiet; STUB_VAR=auto pass_at "2026-12-08 12:29"
[ "$(puts)" = 0 ] && ok || bad "and is not rewritten every minute ($(cat "$tmp/log"))"

busy; STUB_VAR=auto pass_at "2026-12-08 12:02"
grep -q "\"em-ci-off-until-$(t '2026-12-08 12:20')\"" "$tmp/log" && grep -q 'mem>=30' "$tmp/out" &&
  ok || bad "others at 46 GiB: off until the cooldown ends, reason logged ($(cat "$tmp/log") $(cat "$tmp/out"))"
grep -q "\"em-ci-off-until-$(t '2026-12-08 12:20')\",\"em-ci-off-why-mem\"" "$tmp/log" &&
  ok || bad "off names the signal that turned it off ($(cat "$tmp/log"))"
[ "$(cat "$tmp/state/decision")" = "off $(t '2026-12-08 12:02') mem" ] && ok || bad "off remembered with its last loud pass and why ($(cat "$tmp/state/decision"))"

runners "cloudbox-em-ci-1:em-ci-off-until-$(t '2026-12-08 12:20'),em-ci-off-why-mem"
quiet; STUB_VAR=auto pass_at "2026-12-08 12:10"
[ "$(puts)" = 0 ] && grep -q 'quiet for 8 of 15 min' "$tmp/out" && ok || bad "quiet 8 min: stays off, same marker ($(cat "$tmp/log") $(cat "$tmp/out"))"
quiet; STUB_VAR=auto pass_at "2026-12-08 12:17"
grep -q "em-ci-on-until-$(t '2026-12-08 13:00')" "$tmp/log" && ok || bad "quiet 15 min: on again ($(cat "$tmp/log") $(cat "$tmp/out"))"

busy; STUB_VAR="on until 2026-12-08T23:59:59-05:00" pass_at "2026-12-08 12:30"
grep -q "em-ci-on-until-$(t '2026-12-08 23:59:59')" "$tmp/log" && grep -q 'others' "$tmp/out" &&
  ok || bad "forced on holds through pressure, the reason still shows the box ($(cat "$tmp/log") $(cat "$tmp/out"))"
[ "$(cat "$tmp/state/decision")" = "on 0" ] && ok || bad "a forced pass resets the pressure memory"

quiet; STUB_VAR="off" pass_at "2026-12-12 12:00"
grep -q '"em-ci-off-until-never","em-ci-off-why-toggle"' "$tmp/log" && ok || bad "forced off -> marker never, why toggle ($(cat "$tmp/log"))"

# The controller turns CI off on the five-minute mean, not on one busy minute.
rm -f "$tmp/state/"*; runners cloudbox-em-ci-1:em-ci
u=1000000000; st=""
for m in 0 1 2 3 4 5 6 7 8; do
  case "$m" in 0) c=0 ;; 1|2|3) c=1 ;; *) c=11 ;; esac
  u=$((u + c * 60000000)); fake_host "$u" 0 50331648 0 1.00 0.00
  STUB_VAR=auto pass_at "2026-12-08 14:0$m"; st="$st $(cut -d' ' -f1 "$tmp/state/decision")"
done
[ "$st" = " on on on on on on on off off" ] && ok || bad "11 cores from minute 4: off once the mean reaches 8 ($st; $(cat "$tmp/out"))"
grep -q 'last pass 11.0 cores' "$tmp/out" && ok || bad "the log line also has the last minute ($(cat "$tmp/out"))"

# why is sticky while off: a different signal crossing later does not relabel.
rm -f "$tmp/state/"*; echo "off $(t '2026-12-08 12:00') cpu-psi" >"$tmp/state/decision"
runners "cloudbox-em-ci-1:em-ci-off-until-$(t '2026-12-08 12:20'),em-ci-off-why-cpu-psi"
busy; STUB_VAR=auto pass_at "2026-12-08 12:05"
[ "$(puts)" = 0 ] && grep -q 'mem>=30' "$tmp/out" &&
  [ "$(cat "$tmp/state/decision")" = "off $(t '2026-12-08 12:05') cpu-psi" ] &&
  ok || bad "why sticks while off ($(cat "$tmp/log") $(cat "$tmp/state/decision"))"
# A decision file from before why existed (two fields) still reads.
echo "off $(t '2026-12-08 12:00')" >"$tmp/state/decision"
quiet; STUB_VAR=auto pass_at "2026-12-08 12:06"
grep -q 'em-ci-off-why-pressure' "$tmp/log" && ok || bad "old two-field decision, still off: why pressure ($(cat "$tmp/log") $(cat "$tmp/out"))"
quiet; STUB_VAR=auto pass_at "2026-12-08 12:30"
grep -q 'em-ci-on-until' "$tmp/log" && [ "$(cat "$tmp/state/decision")" = "on $(t '2026-12-08 12:00')" ] &&
  ok || bad "back on: no why in the decision ($(cat "$tmp/state/decision"))"
# A toggle off that lapses into a pressure off: why becomes the signal.
rm -f "$tmp/state/"*; echo "off 0 toggle" >"$tmp/state/decision"
runners "cloudbox-em-ci-1:em-ci-off-until-never,em-ci-off-why-toggle"
busy; STUB_VAR=auto pass_at "2026-12-09 00:01"
grep -q 'em-ci-off-why-mem' "$tmp/log" && ok || bad "lapsed toggle held off by pressure: why mem ($(cat "$tmp/log"))"

rm -f "$tmp/state/"*; runners cloudbox-em-ci-1:em-ci,em-ci-light,em-ci-control
busy; STUB_VAR="on" STUB_VAR_CODE=403 pass_at "2026-12-08 12:00"; rc=$?
[ "$rc" != 0 ] && grep -q 'em-ci-off-until' "$tmp/log" && grep -q 'HTTP 403' "$tmp/out" &&
  ok || bad "unreadable variable (403): auto applied (off, busy), logged, exit non-zero ($(cat "$tmp/out"))"
quiet; STUB_VAR=auto STUB_PUT_FAIL=1 pass_at "2026-12-08 13:00"; rc=$?
[ "$rc" != 0 ] && ok || bad "failed PUT exits non-zero"
rm -f "$tmp/state/"*; unset STUB_VAR; quiet; pass_at "2026-12-08 12:00"; rc=$?
[ "$rc" = 0 ] && ok || bad "unset variable (404) is not a failure ($(cat "$tmp/out"))"

runners cloudbox-em-ci-1:em-ci-off-until-never
rm -f "$tmp/state/"*; echo "off 0" >"$tmp/state/decision"; quiet; rm "$tmp/cg/user.slice/cpu.pressure"
STUB_VAR=auto pass_at "2026-12-08 12:00"; rc=$?
[ "$rc" != 0 ] && grep -q 'cannot measure: cpu_psi;' "$tmp/out" && grep -q 'em-ci-on-until' "$tmp/log" &&
  ok || bad "an unreadable signal fails the unit and has no say: on ($rc $(cat "$tmp/out"))"
quiet; rm -rf "$tmp/cg/machine.slice"
STUB_VAR=auto pass_at "2026-12-08 12:01"; rc=$?
[ "$rc" != 0 ] && grep -q 'no CI cgroup machine.slice/machine-emci.slice' "$tmp/out" && ok || bad "a missing CI cgroup fails the unit ($(cat "$tmp/out"))"

echo "em-ci-schedule tests: $pass passed, $fail failed"
[ "$fail" = 0 ]
