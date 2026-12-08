#!/usr/bin/env bash
# shellcheck disable=SC2016
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
pass=0; fail=0
check() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }

# Build a runnable copy the way writeShellApplication would.
# Absolute shebangs: the flake-check sandbox has no /usr/bin/env
# (same trap as users/dev/test-disk-watch.sh:121-125).
bash_bin=$(command -v bash)
bin=$(mktemp)
trap 'rm -f "$bin"' EXIT
{ echo "#!$bash_bin"; echo 'set -euo pipefail'; cat "$here/em-slack.sh" "$here/em-ci-failover.sh"; } >"$bin"; chmod +x "$bin"

setup() { # fresh sandbox per case
  S=$(mktemp -d); export STATE_DIRECTORY=$S/state CREDENTIALS_DIRECTORY=$S/cred
  mkdir -p "$STATE_DIRECTORY" "$CREDENTIALS_DIRECTORY"
  echo tok >"$CREDENTIALS_DIRECTORY/gh_token"; echo https://hooks.slack.com/services/T0/B0/x >"$CREDENTIALS_DIRECTORY/slack_webhook"
  export EM_CI_REPO=o/r EM_CI_PRIMARY_PREFIX=gamebox- EM_CI_FALLBACK_RUNNERS="devbox-em-ci-1 devbox-em-ci-2" \
         EM_CI_LABEL=em-ci EM_CI_TICKS=3 EM_CI_ERROR_ALERT=10 EM_CI_PRIMARY_OFFLINE_ALERT_H=6 EM_CI_NOW=1000000 \
         EM_CI_OVERFLOW_TICKS=2 EM_CI_OVERFLOW_FLOOR_GB=6 EM_CI_OVERFLOW_JOB_GB=6 EM_CI_MEMINFO=$S/meminfo
  echo "MemAvailable:   20000000 kB" >"$S/meminfo"
  # Stub: GET answers from $S/runners.json (or fails if $S/api_down exists);
  # writes are appended to $S/writes.
  cat >"$S/gh" <<EOF
#!$bash_bin
[ -e "$S/api_down" ] && exit 22
[ -e "$S/write_down" ] && [ "\$1" != GET ] && exit 22
case "\$1" in GET) cat "$S/runners.json" ;; *) echo "\$*" >>"$S/writes" ;; esac
EOF
  # Slack stub fails (sends nothing) while $S/tg_down exists.
  printf '#!%s\n[ -e "%s/tg_down" ] && exit 7\necho "$1" >>"%s/tg"\n' "$bash_bin" "$S" "$S" >"$S/tgs"
  chmod +x "$S/gh" "$S/tgs"; export EM_CI_GH_API_STUB=$S/gh EM_CI_SLACK_STUB=$S/tgs
}
runners() { # $1: gamebox status, $2: devbox labels json array (e.g. '["em-ci"]' or '[]'), [$3: gamebox busy]
  jq -n --arg g "$1" --argjson d "$2" --argjson b "${3:-false}" '{runners:[
    {id:1,name:"gamebox-em-ci-1",status:$g,busy:$b,labels:[{name:"em-ci"}]},
    {id:11,name:"devbox-em-ci-1",status:"online",busy:false,labels:($d|map({name:.}))},
    {id:12,name:"devbox-em-ci-2",status:"online",busy:false,labels:($d|map({name:.}))}]}' >"$S/runners.json"
}
tick() { "$bin"; }
writes() { cat "$S/writes" 2>/dev/null || true; }

# 1. Empty state, gamebox online once: desired stays present; label already present -> no writes.
setup; runners online '["em-ci"]'; tick
check "initial desired present" '[ "$(cat $STATE_DIRECTORY/desired)" = present ]'
check "no writes when no drift" '[ -z "$(writes)" ]'

# 2. Online for 3 ticks -> desired absent -> DELETE on both devbox runners, one Slack message.
setup; runners online '["em-ci"]'; tick; tick; tick
check "absent after 3 online" '[ "$(cat $STATE_DIRECTORY/desired)" = absent ]'
check "deleted label on runner 11" 'grep -q "DELETE /repos/o/r/actions/runners/11/labels/em-ci" <<<"$(writes)"'
check "deleted label on runner 12" 'grep -q "DELETE /repos/o/r/actions/runners/12/labels/em-ci" <<<"$(writes)"'
check "one transition message" '[ "$(wc -l <"$S/tg")" -eq 1 ]'

# 3. Absent, label already gone -> next tick no writes.
: >"$S/writes"; runners online '[]'; tick
check "no writes once converged" '[ -z "$(writes)" ]'

# 4. Then offline for 2 ticks -> unchanged; 3rd -> present, POST on both.
runners offline '[]'; tick; tick
check "hysteresis holds at 2" '[ "$(cat $STATE_DIRECTORY/desired)" = absent ]'
tick
check "present after 3 offline" '[ "$(cat $STATE_DIRECTORY/desired)" = present ]'
check "posted label on 11" 'grep -q "POST /repos/o/r/actions/runners/11/labels" <<<"$(writes)"'

# 5. Mixed sequence resets the streak.
setup; runners online '["em-ci"]'; tick; tick; runners offline '["em-ci"]'; tick; runners online '["em-ci"]'; tick; tick
check "streak reset by an offline tick" '[ "$(cat $STATE_DIRECTORY/desired)" = present ]'

# 6. Drift: desired absent but a re-registration put the label back -> DELETE again.
setup; runners online '["em-ci"]'; tick; tick; tick; : >"$S/writes"; tick
check "re-asserts after drift" 'grep -q "DELETE /repos/o/r/actions/runners/11/labels/em-ci" <<<"$(writes)"'

# 7. API down: no state change, no writes; alert exactly once at 10 errors.
setup; runners online '["em-ci"]'; tick; touch "$S/api_down"
for _ in 1 2 3 4 5 6 7 8 9; do tick; done
check "no alert before 10 errors" '[ ! -e "$S/tg" ]'
tick
check "alert at 10 errors" '[ "$(grep -c "cannot reach the GitHub API" "$S/tg")" -eq 1 ]'
tick
check "not repeated at 11" '[ "$(grep -c "cannot reach the GitHub API" "$S/tg")" -eq 1 ]'
check "desired unchanged while API down" '[ "$(cat $STATE_DIRECTORY/desired)" = present ]'

# 8. Primary offline > 6 h -> one alert; clears when back online.
setup; runners offline '["em-ci"]'; tick
EM_CI_NOW=$((1000000 + 6*3600)) tick
check "offline-6h alert" '[ "$(grep -c "offline for" "$S/tg")" -eq 1 ]'
EM_CI_NOW=$((1000000 + 7*3600)) tick
check "offline-6h alert not repeated" '[ "$(grep -c "offline for" "$S/tg")" -eq 1 ]'

# 9. Missing fallback runner: skipped, no crash.
setup; jq -n '{runners:[{id:1,name:"gamebox-em-ci-1",status:"online",busy:false,labels:[]}]}' >"$S/runners.json"
check "missing fallback runner tolerated" 'tick; tick; tick'

# 10. Empty state files (crash mid-write) read as defaults, not "".
setup; runners online '["em-ci"]'; : >"$STATE_DIRECTORY/desired"; : >"$STATE_DIRECTORY/on"; tick
check "empty state file reads as default" '[ "$(cat $STATE_DIRECTORY/desired)" = present ] && [ "$(cat $STATE_DIRECTORY/on)" = 1 ]'

# 11. gamebox online but WITHOUT the em-ci label is not primary capacity.
setup; jq -n '{runners:[
  {id:1,name:"gamebox-em-ci-1",status:"online",busy:false,labels:[{name:"self-hosted"}]},
  {id:11,name:"devbox-em-ci-1",status:"online",busy:false,labels:[{name:"em-ci"}]}]}' >"$S/runners.json"
tick; tick; tick
check "label-less gamebox does not strip devbox" '[ "$(cat $STATE_DIRECTORY/desired)" = present ] && [ -z "$(writes)" ]'

# 12. Persistent label-write failures alert once, at EM_CI_ERROR_ALERT passes.
setup; runners online '["em-ci"]'; tick; tick; tick; touch "$S/write_down"; : >"$S/tg"
for _ in 1 2 3 4 5 6 7 8 9; do tick; done
check "no write alert before 10 failed passes" '[ "$(grep -c "label writes" "$S/tg")" -eq 0 ]'
tick
check "write alert at 10 failed passes" '[ "$(grep -c "label writes" "$S/tg")" -eq 1 ]'
tick
check "write alert not repeated" '[ "$(grep -c "label writes" "$S/tg")" -eq 1 ]'

# 13. A failed send of the offline alert is retried next pass, not lost.
setup; runners offline '["em-ci"]'; tick; touch "$S/tg_down"
EM_CI_NOW=$((1000000 + 6*3600)) tick
check "offline alert not latched when send fails" '[ "$(cat $STATE_DIRECTORY/offline_alerted.gamebox-)" = 0 ]'
rm -f "$S/tg_down"; EM_CI_NOW=$((1000000 + 6*3600 + 60)) tick
check "offline alert sent on retry" '[ "$(grep -c "offline for" "$S/tg")" -eq 1 ]'

# 14. Overflow (kdubj.102): every gamebox runner busy for EM_CI_OVERFLOW_TICKS -> devbox
#     takes em-ci jobs too; gamebox not saturated for EM_CI_TICKS -> stripped again.
setup; runners online '["em-ci"]'; tick; tick; tick; : >"$S/writes"; : >"$S/tg"
runners online '[]' true; tick
check "overflow waits at 1 saturated tick" '[ -z "$(writes)" ]'
tick
check "overflow adds label on 11" 'grep -q "POST /repos/o/r/actions/runners/11/labels" <<<"$(writes)"'
check "overflow adds label on 12" 'grep -q "POST /repos/o/r/actions/runners/12/labels" <<<"$(writes)"'
check "failover state stays absent in overflow" '[ "$(cat $STATE_DIRECTORY/desired)" = absent ]'
check "overflow sends no Slack message" '[ ! -s "$S/tg" ]'
: >"$S/writes"; runners online '["em-ci"]' true; tick
check "no writes while overflow holds" '[ -z "$(writes)" ]'
runners online '["em-ci"]' false; tick; tick
check "overflow holds through 2 unsaturated ticks" '[ -z "$(writes)" ]'
tick
check "overflow ends after 3 unsaturated ticks" 'grep -q "DELETE /repos/o/r/actions/runners/11/labels/em-ci" <<<"$(writes)"'

# 15. Saturation streak resets on an unsaturated tick.
setup; runners online '[]'; tick; tick; tick; : >"$S/writes"
runners online '[]' true; tick; runners online '[]' false; tick; runners online '[]' true; tick
check "saturation streak reset" '[ -z "$(writes)" ]'

# 16. One busy and one idle gamebox runner is not saturation.
setup; jq -n '{runners:[
  {id:1,name:"gamebox-em-ci-1",status:"online",busy:true,labels:[{name:"em-ci"}]},
  {id:2,name:"gamebox-em-ci-2",status:"online",busy:false,labels:[{name:"em-ci"}]},
  {id:11,name:"devbox-em-ci-1",status:"online",busy:false,labels:[]}]}' >"$S/runners.json"
tick; tick; tick; : >"$S/writes"; tick; tick; tick
check "partly busy gamebox is not saturated" '[ -z "$(writes)" ]'

# 17. Busy-but-offline primaries (all offline) are failover, not overflow: still present.
setup; runners offline '["em-ci"]' true; tick; tick; tick
check "offline busy primary stays failover present" '[ "$(cat $STATE_DIRECTORY/desired)" = present ] && [ -z "$(writes)" ]'

# 18. Overflow holds back while devbox memory is short; failover is unaffected.
setup; runners online '["em-ci"]'; tick; tick; tick; : >"$S/writes"
echo "MemAvailable:   8000000 kB" >"$S/meminfo"
runners online '[]' true; tick; tick; tick
check "overflow held back on low memory" '[ -z "$(writes)" ] && [ "$(cat $STATE_DIRECTORY/overflow)" = 1 ]'
echo "MemAvailable:   20000000 kB" >"$S/meminfo"; tick
check "overflow resumes when memory is back" 'grep -q "POST /repos/o/r/actions/runners/11/labels" <<<"$(writes)"'
setup; echo "MemAvailable:   8000000 kB" >"$S/meminfo"; runners offline '[]'; tick
check "failover ignores the memory guard" 'grep -q "POST /repos/o/r/actions/runners/11/labels" <<<"$(writes)"'

# 20. A light label (eternal-machinery bead bq50q): overflow gives devbox ONLY the light label (lint,
#     conformance, agno: under 3 min slower on aarch64, where Elixir is 13 min slower); failover gives
#     both; normal operation strips both.
lightpost() { grep -q "POST /repos/o/r/actions/runners/$1/labels {\"labels\":\[\"em-ci-light\"\]}" <<<"$(writes)"; }
heavypost() { grep -q "POST /repos/o/r/actions/runners/$1/labels {\"labels\":\[\"em-ci\"\]}" <<<"$(writes)"; }
setup; export EM_CI_LIGHT_LABEL=em-ci-light
runners online '["em-ci","em-ci-light"]'; tick; tick; tick
check "light: normal strips em-ci" 'grep -q "DELETE /repos/o/r/actions/runners/11/labels/em-ci$" <<<"$(writes)"'
check "light: normal strips em-ci-light" 'grep -q "DELETE /repos/o/r/actions/runners/11/labels/em-ci-light$" <<<"$(writes)"'
: >"$S/writes"; runners online '[]' true; tick; tick
check "light: overflow adds the light label on 11 and 12" 'lightpost 11 && lightpost 12'
check "light: overflow does not add em-ci" '! heavypost 11 && ! heavypost 12'
: >"$S/writes"; runners online '["em-ci-light"]' true; tick
check "light: no writes once converged in overflow" '[ -z "$(writes)" ]'
runners online '["em-ci-light"]' false; tick; tick; tick
check "light: overflow end strips the light label" 'grep -q "DELETE /repos/o/r/actions/runners/11/labels/em-ci-light$" <<<"$(writes)"'
setup; export EM_CI_LIGHT_LABEL=em-ci-light; runners offline '[]'; tick
check "light: failover adds both labels" 'heavypost 11 && lightpost 11 && heavypost 12 && lightpost 12'
setup; export EM_CI_LIGHT_LABEL=em-ci-light; runners online '[]'; tick; tick; tick; : >"$S/writes"
echo "MemAvailable:   8000000 kB" >"$S/meminfo"; runners online '[]' true; tick; tick
check "light: overflow light label held back on low memory" '[ -z "$(writes)" ]'
unset EM_CI_LIGHT_LABEL

# 21. Control label (eternal-machinery bead bq50q): em-ci-control is added, never removed, on both devbox
#     runners and every ONLINE gamebox runner, on every pass in every mode; one POST per runner missing it.
ctlpost() { grep -q "POST /repos/o/r/actions/runners/$1/labels {\"labels\":\[\"em-ci-control\"\]}" <<<"$(writes)"; }
ctlcount() { grep -c 'em-ci-control' <<<"$(writes)" || true; }
# $1 gamebox status, $2 gamebox labels json, $3 devbox labels json, [$4 gamebox busy]; gamebox-em-ci-2 is always offline
cruns() {
  jq -n --arg g "$1" --argjson gl "$2" --argjson d "$3" --argjson b "${4:-false}" '{runners:[
    {id:1,name:"gamebox-em-ci-1",status:$g,busy:$b,labels:($gl|map({name:.}))},
    {id:2,name:"gamebox-em-ci-2",status:"offline",busy:false,labels:[{name:"em-ci"}]},
    {id:11,name:"devbox-em-ci-1",status:"online",busy:false,labels:($d|map({name:.}))},
    {id:12,name:"devbox-em-ci-2",status:"online",busy:false,labels:($d|map({name:.}))}]}' >"$S/runners.json"
}
setup; export EM_CI_CONTROL_LABEL=em-ci-control
cruns online '["em-ci"]' '["em-ci"]'; tick
check "control: normal mode adds it on both devbox runners" 'ctlpost 11 && ctlpost 12'
check "control: normal mode adds it on the online gamebox runner" 'ctlpost 1'
check "control: not added on an offline gamebox runner" '! ctlpost 2'
check "control: exactly one POST per runner missing it" '[ "$(ctlcount)" -eq 3 ]'
: >"$S/writes"; cruns online '["em-ci","em-ci-control"]' '["em-ci","em-ci-control"]'; tick
check "control: no write when already present" '[ -z "$(writes)" ]'
tick; tick; : >"$S/writes"; cruns online '["em-ci","em-ci-control"]' '["em-ci-control"]'; tick
check "control: stripping em-ci never touches the control label" '[ -z "$(writes)" ]'
check "control: state converged to absent for em-ci" '[ "$(cat $STATE_DIRECTORY/desired)" = absent ]'
# Overflow: em-ci arrives on devbox but control is still only ever added.
: >"$S/writes"; cruns online '["em-ci","em-ci-control"]' '["em-ci-control"]' true; tick; tick
check "control: overflow adds em-ci without removing or re-adding control" 'heavypost 11 && [ "$(ctlcount)" -eq 0 ]'
setup; export EM_CI_CONTROL_LABEL=em-ci-control; cruns online '["em-ci","em-ci-control"]' '[]' true; tick; tick
check "control: added on devbox runners in overflow" 'ctlpost 11 && ctlpost 12 && ! ctlpost 1'
setup; export EM_CI_CONTROL_LABEL=em-ci-control; cruns offline '["em-ci"]' '[]'; tick
check "control: failover adds it on devbox runners" 'ctlpost 11 && ctlpost 12'
check "control: failover leaves an offline gamebox runner alone" '! ctlpost 1'
# A re-registered gamebox runner (labels reset) gets it back within one pass.
: >"$S/writes"; cruns online '["em-ci"]' '["em-ci","em-ci-control"]'; tick
check "control: a re-registered gamebox runner regains it in one pass" 'ctlpost 1 && [ "$(ctlcount)" -eq 1 ]'
# Failed control writes count as write errors.
setup; export EM_CI_CONTROL_LABEL=em-ci-control; cruns online '["em-ci"]' '["em-ci"]'; touch "$S/write_down"; tick
check "control: failed write is counted" '[ "$(cat $STATE_DIRECTORY/write_errors)" = 1 ]'
rm -f "$S/write_down"; tick
check "control: failed write is retried next pass" 'ctlpost 1 && ctlpost 11 && ctlpost 12'
# Unset or empty variable: feature off, no writes.
setup; unset EM_CI_CONTROL_LABEL; cruns online '["em-ci"]' '["em-ci"]'; tick
check "control: unset means no writes" '[ -z "$(writes)" ]'
setup; export EM_CI_CONTROL_LABEL=""; cruns online '["em-ci"]' '["em-ci"]'; tick
check "control: empty means no writes" '[ -z "$(writes)" ]'
unset EM_CI_CONTROL_LABEL

# 22. Control-only runner (devbox-em-ci-3, id 13): registered with em-ci-control and nothing else. The
#     reconciler adds control on it in every mode, never adds em-ci or em-ci-light, strips either if it
#     ever appears (drift), and never removes control. em-ci-1/2 behave exactly as in section 21.
c3post() { grep -q "POST /repos/o/r/actions/runners/13/labels {\"labels\":\[\"$1\"\]}" <<<"$(writes)"; }
c3writes() { grep -c '/runners/13/' <<<"$(writes)" || true; }
c3del() { grep -q "DELETE /repos/o/r/actions/runners/13/labels/$1\$" <<<"$(writes)"; }
# $1 gamebox status, $2 devbox-em-ci-1/2 labels json, $3 devbox-em-ci-3 labels json, [$4 gamebox busy]
c3runs() {
  jq -n --arg g "$1" --argjson d "$2" --argjson c "$3" --argjson b "${4:-false}" '{runners:[
    {id:1,name:"gamebox-em-ci-1",status:$g,busy:$b,labels:[{name:"em-ci"},{name:"em-ci-control"}]},
    {id:11,name:"devbox-em-ci-1",status:"online",busy:false,labels:($d|map({name:.}))},
    {id:12,name:"devbox-em-ci-2",status:"online",busy:false,labels:($d|map({name:.}))},
    {id:13,name:"devbox-em-ci-3",status:"online",busy:false,labels:($c|map({name:.}))}]}' >"$S/runners.json"
}
c3setup() { setup; export EM_CI_LIGHT_LABEL=em-ci-light EM_CI_CONTROL_LABEL=em-ci-control EM_CI_CONTROL_ONLY_RUNNERS=devbox-em-ci-3; }
# normal mode (gamebox online 3 passes -> em-ci/light stripped on 11/12)
c3setup; c3runs online '["em-ci","em-ci-light","em-ci-control"]' '[]'; tick; tick; tick
check "control-only: normal mode adds control on em-ci-3" 'c3post em-ci-control'
check "control-only: normal mode adds nothing else on em-ci-3" '[ "$(c3writes)" -eq "$(grep -c "POST /repos/o/r/actions/runners/13/labels {\"labels\":\[\"em-ci-control\"\]}" <<<"$(writes)")" ]'
check "control-only: em-ci-1/2 still stripped in normal mode" 'grep -q "DELETE /repos/o/r/actions/runners/11/labels/em-ci$" <<<"$(writes)"'
: >"$S/writes"; c3runs online '[]' '["em-ci-control"]'; tick
check "control-only: normal mode converged, no writes on em-ci-3" '[ "$(c3writes)" -eq 0 ]'
c3runs online '[]' '["em-ci","em-ci-light","em-ci-control"]'; tick
check "control-only: normal mode strips a stray em-ci" 'c3del em-ci'
check "control-only: normal mode strips a stray em-ci-light" 'c3del em-ci-light'
check "control-only: normal mode never removes control" '! c3del em-ci-control'
# overflow (every gamebox runner busy 2 passes -> em-ci-light added on 11/12 only)
: >"$S/writes"; c3runs online '[]' '["em-ci-control"]' true; tick; tick
check "control-only: overflow adds light on em-ci-1/2" 'lightpost 11 && lightpost 12'
check "control-only: overflow never adds em-ci or em-ci-light on em-ci-3" '! c3post em-ci && ! c3post em-ci-light'
check "control-only: overflow leaves em-ci-3 alone when it has control" '[ "$(c3writes)" -eq 0 ]'
: >"$S/writes"; c3runs online '[]' '[]' true; tick
check "control-only: overflow adds control on em-ci-3 if missing" 'c3post em-ci-control && [ "$(c3writes)" -eq 1 ]'
: >"$S/writes"; c3runs online '["em-ci-light"]' '["em-ci","em-ci-light","em-ci-control"]' true; tick
check "control-only: overflow strips stray em-ci and light from em-ci-3" 'c3del em-ci && c3del em-ci-light && ! c3del em-ci-control'
# failover (gamebox offline 3 passes -> em-ci + light on 11/12)
c3setup; c3runs offline '[]' '[]'; tick
check "control-only: failover gives em-ci-1/2 both labels" 'heavypost 11 && lightpost 11 && heavypost 12 && lightpost 12'
check "control-only: failover never adds em-ci or em-ci-light on em-ci-3" '! c3post em-ci && ! c3post em-ci-light'
check "control-only: failover adds control on em-ci-3" 'c3post em-ci-control && [ "$(c3writes)" -eq 1 ]'
: >"$S/writes"; c3runs offline '["em-ci","em-ci-light","em-ci-control"]' '["em-ci-control"]'; tick
check "control-only: failover converged, no writes on em-ci-3" '[ "$(c3writes)" -eq 0 ]'
c3runs offline '["em-ci","em-ci-light","em-ci-control"]' '["em-ci","em-ci-light","em-ci-control"]'; tick
check "control-only: failover strips a stray em-ci and light from em-ci-3, keeps control" 'c3del em-ci && c3del em-ci-light && ! c3del em-ci-control'
# a control-only runner that is not registered yet is tolerated
c3setup; jq 'del(.runners[] | select(.id==13))' <<<"$(c3runs online '[]' '[]'; cat "$S/runners.json")" >"$S/r2.json"; mv "$S/r2.json" "$S/runners.json"
check "control-only: missing runner tolerated" 'tick'
# control label unset: the control-only runner is still never given em-ci or light
c3setup; unset EM_CI_CONTROL_LABEL; c3runs online '[]' '[]'; tick; tick; tick
check "control-only: control feature off, em-ci-3 untouched" '[ "$(c3writes)" -eq 0 ]'
# a failed control write on em-ci-3 is counted and retried
c3setup; c3runs online '[]' '[]'; touch "$S/write_down"; tick
check "control-only: failed write is counted" '[ "$(cat $STATE_DIRECTORY/write_errors)" = 1 ]'
rm -f "$S/write_down"; tick
check "control-only: failed write is retried next pass" 'c3post em-ci-control'
unset EM_CI_LIGHT_LABEL EM_CI_CONTROL_LABEL EM_CI_CONTROL_ONLY_RUNNERS

# 23. Per-runner overflow memory gate (eternal-machinery bead 3tv22): with floor 6 GB and 6 GB a job,
#     room = (MemAvailable - 6 GB) / 6 GB, minus busy devbox runners; the label goes to that many IDLE
#     runners in EM_CI_FALLBACK_RUNNERS order. 13540956 kB (12-07, game window up) = room for 1.
# $1 dev1 status, $2 dev1 busy, $3 dev1 labels, $4 dev2 busy, $5 dev2 labels; gamebox is always busy+online
gruns() {
  jq -n --arg s1 "$1" --argjson b1 "$2" --argjson l1 "$3" --argjson b2 "$4" --argjson l2 "$5" '{runners:[
    {id:1,name:"gamebox-em-ci-1",status:"online",busy:true,labels:[{name:"em-ci"}]},
    {id:11,name:"devbox-em-ci-1",status:$s1,busy:$b1,labels:($l1|map({name:.}))},
    {id:12,name:"devbox-em-ci-2",status:"online",busy:$b2,labels:($l2|map({name:.}))}]}' >"$S/runners.json"
}
lightdel() { grep -q "DELETE /repos/o/r/actions/runners/$1/labels/em-ci-light$" <<<"$(writes)"; }
gsetup() { # normal mode converged (labels stripped), then $1 kB MemAvailable
  setup; export EM_CI_LIGHT_LABEL=em-ci-light; runners online '[]'; tick; tick; tick; : >"$S/writes"
  echo "MemAvailable:   $1 kB" >"$S/meminfo"
}
gsetup 13540956; gruns online false '[]' false '[]'; tick; tick
check "gate: room for one -> light label on the first idle runner only" 'lightpost 11 && ! lightpost 12'
check "gate: never em-ci in light overflow" '! heavypost 11 && ! heavypost 12'
check "gate: overflow state is on" '[ "$(cat $STATE_DIRECTORY/overflow)" = 1 ]'
: >"$S/writes"; gruns online true '["em-ci-light"]' false '[]'; tick
check "gate: a busy runner counts against room; nothing new granted" '! lightpost 12'
check "gate: the busy runner loses the label (its job is untouched)" 'lightdel 11'
: >"$S/writes"; gruns online false '[]' false '[]'; tick
check "gate: it finishes -> re-granted next pass" 'lightpost 11 && ! lightpost 12'
gsetup 20000000; gruns online false '[]' false '[]'; tick; tick
check "gate: room for two -> both idle runners" 'lightpost 11 && lightpost 12'
gsetup 20000000; gruns online true '[]' false '[]'; tick; tick
check "gate: room 2, one busy -> the idle one only" 'lightpost 12 && ! lightpost 11'
gsetup 13540956; gruns offline false '[]' false '[]'; tick; tick
check "gate: an offline runner is skipped; the next idle one gets it" 'lightpost 12 && ! lightpost 11'
gsetup 12000000; gruns online false '[]' false '[]'; tick; tick
check "gate: under floor + one job -> nothing" '[ -z "$(writes)" ] && [ "$(cat $STATE_DIRECTORY/overflow)" = 1 ]'
gsetup 4000000; gruns online false '["em-ci-light"]' false '["em-ci-light"]'; tick; tick
check "gate: under the floor -> stray light labels stripped" 'lightdel 11 && lightdel 12'
gsetup 13540956; gruns online false '[]' false '[]'
check "gate: the pass logs the decision" '"$bin" >/dev/null && "$bin" | grep -q "room for 1 job(s) of 6 GiB above the 6 GiB floor, 0 devbox runner(s) busy; overflow label on: devbox-em-ci-1\.$"'
gsetup 20000000; rm -f "$S/meminfo"; gruns online false '["em-ci-light"]' false '[]'; tick; tick
check "gate: unreadable MemAvailable fails closed" 'lightdel 11 && ! lightpost 12 && [ "$(cat $STATE_DIRECTORY/overflow)" = 1 ]'
gsetup 13540956; gruns online false '[]' true '["em-ci-control"]'; tick; tick
check "gate: a runner busy with any job (e.g. control) is charged a full job" '! lightpost 11 && ! lightpost 12'
# Failover ignores the gate and busy-ness: both labels on both runners.
setup; export EM_CI_LIGHT_LABEL=em-ci-light; echo "MemAvailable:   1000000 kB" >"$S/meminfo"
jq -n '{runners:[{id:1,name:"gamebox-em-ci-1",status:"offline",busy:false,labels:[{name:"em-ci"}]},
  {id:11,name:"devbox-em-ci-1",status:"online",busy:true,labels:[]},
  {id:12,name:"devbox-em-ci-2",status:"online",busy:false,labels:[]}]}' >"$S/runners.json"; tick
check "gate: failover ignores memory and busy" 'heavypost 11 && lightpost 11 && heavypost 12 && lightpost 12'
unset EM_CI_LIGHT_LABEL

# 24. Two primary hosts (bead eternal-machinery-9zwwd): EM_CI_PRIMARY_PREFIX="gamebox- cloudbox-".
# $1 gamebox status, $2 gamebox busy, $3 cloudbox status, $4 cloudbox busy
pruns() {
  jq -n --arg g "$1" --argjson gb "$2" --arg c "$3" --argjson cb "$4" '{runners:[
    {id:1,name:"gamebox-em-ci-1",status:$g,busy:$gb,labels:[{name:"em-ci"},{name:"em-ci-light"}]},
    {id:21,name:"cloudbox-em-ci-1",status:$c,busy:$cb,labels:[{name:"em-ci"},{name:"em-ci-light"}]},
    {id:11,name:"devbox-em-ci-1",status:"online",busy:false,labels:[]},
    {id:12,name:"devbox-em-ci-2",status:"online",busy:false,labels:[]}]}' >"$S/runners.json"
}
psetup() { setup; export EM_CI_LIGHT_LABEL=em-ci-light EM_CI_PRIMARY_PREFIX="gamebox- cloudbox-"; }
psetup; pruns offline false online false; tick; tick; tick; : >"$S/writes"; tick; tick; tick
check "two primaries: gamebox offline, cloudbox online -> devbox stays out of failover" '[ "$(cat $STATE_DIRECTORY/desired)" = absent ] && [ -z "$(writes)" ]'
psetup; pruns online false online false; tick; tick; tick; : >"$S/writes"; pruns online true online false; tick; tick; tick
check "two primaries: gamebox busy, cloudbox idle -> no overflow" '[ "$(cat $STATE_DIRECTORY/overflow)" = 0 ] && [ -z "$(writes)" ]'
pruns online true online true; tick; tick
check "two primaries: both busy -> overflow, light only" 'lightpost 11 && ! heavypost 11'
psetup; pruns offline false offline false; tick; tick; tick
check "two primaries: both offline -> failover" '[ "$(cat $STATE_DIRECTORY/desired)" = present ] && heavypost 11'
psetup; export EM_CI_CONTROL_LABEL=em-ci-control; pruns online false online false; tick
check "two primaries: control label added on both hosts' online runners" 'ctlpost 1 && ctlpost 21'
unset EM_CI_CONTROL_LABEL
psetup; pruns offline false online false; tick; : >"$S/tg"
EM_CI_NOW=$((1000000 + 6*3600)) tick
check "two primaries: gamebox alone offline 6 h still alerts, naming it" '[ "$(grep -c "gamebox runners offline for" "$S/tg")" -eq 1 ] && ! grep -q cloudbox "$S/tg"'
EM_CI_NOW=$((1000000 + 7*3600)) tick
check "two primaries: per-host alert not repeated" '[ "$(grep -c "offline for" "$S/tg")" -eq 1 ]'
pruns online false online false; EM_CI_NOW=$((1000000 + 8*3600)) tick
check "two primaries: back online resets the latch" '[ "$(cat $STATE_DIRECTORY/offline_alerted.gamebox-)" = 0 ]'
# Migration from the single-host state files: an already-alerted outage is not re-alerted.
psetup; echo 999000 >"$STATE_DIRECTORY/offline_since"; echo 1 >"$STATE_DIRECTORY/offline_alerted"
pruns offline false online false; : >"$S/tg"; EM_CI_NOW=$((1000000 + 20*3600)) tick
check "two primaries: old latch carried to gamebox-, no duplicate alert" '[ ! -s "$S/tg" ] && [ "$(cat $STATE_DIRECTORY/offline_alerted.gamebox-)" = 1 ] && [ "$(cat $STATE_DIRECTORY/offline_since.gamebox-)" = 999000 ] && [ ! -e "$STATE_DIRECTORY/offline_since" ]'
unset EM_CI_LIGHT_LABEL; export EM_CI_PRIMARY_PREFIX=gamebox-

# 25. Scheduled-off cloudbox (bead eternal-machinery-evos1) and per-host alert
# thresholds (bead eternal-machinery-cdufi). $1 gamebox status, $2 gamebox busy,
# $3 cloudbox status, $4 cloudbox custom labels (json array).
sruns() {
  jq -n --arg g "$1" --argjson gb "$2" --arg c "$3" --argjson cl "$4" '{runners:[
    {id:1,name:"gamebox-em-ci-1",status:$g,busy:$gb,labels:[{name:"em-ci"},{name:"em-ci-light"}]},
    {id:21,name:"cloudbox-em-ci-1",status:$c,busy:false,labels:($cl|map({name:.}))},
    {id:11,name:"devbox-em-ci-1",status:"online",busy:false,labels:[]},
    {id:12,name:"devbox-em-ci-2",status:"online",busy:false,labels:[]}]}' >"$S/runners.json"
}
ssetup() { setup; export EM_CI_LIGHT_LABEL=em-ci-light EM_CI_PRIMARY_PREFIX="gamebox- cloudbox-" \
  EM_CI_OFFLINE_ALERT_MIN="gamebox-:540 cloudbox-:30" EM_CI_SCHEDULE_GRACE_S=900; }
off_until() { echo "[\"em-ci-off-until-$1\"]"; }
# Scheduled off (marker in the future): no alert however long, no capacity.
ssetup; sruns online false online "$(off_until $((1000000 + 10*3600)))"; tick; : >"$S/tg"
EM_CI_NOW=$((1000000 + 3*3600)) tick
check "schedule: scheduled-off cloudbox raises no alert" '[ ! -s "$S/tg" ] && [ -z "$(cat $STATE_DIRECTORY/offline_since.cloudbox- 2>/dev/null)" ]'
ssetup; export EM_CI_CONTROL_LABEL=em-ci-control; sruns online false online "$(off_until $((1000000 + 3600)))"; tick
check "schedule: no control label put back on a scheduled-off runner" '! ctlpost 21 && ctlpost 1'
unset EM_CI_CONTROL_LABEL
ssetup; sruns online false online '["em-ci-off-until-never"]'; tick; : >"$S/tg"; EM_CI_NOW=$((1000000 + 48*3600)) tick
check "schedule: forced off (never) raises no alert" '[ ! -s "$S/tg" ]'
# Gamebox busy + cloudbox scheduled off -> gamebox alone is saturated -> overflow.
ssetup; sruns online true online "$(off_until $((1000000 + 3600)))"; tick; tick
check "schedule: scheduled-off cloudbox is not capacity (overflow on a busy gamebox)" '[ "$(cat $STATE_DIRECTORY/overflow)" = 1 ] && lightpost 11'
# Gamebox offline + cloudbox scheduled off -> devbox fails over.
ssetup; sruns offline false online "$(off_until $((1000000 + 3600)))"; tick; tick; tick
check "schedule: gamebox offline while cloudbox is scheduled off -> failover" '[ "$(cat $STATE_DIRECTORY/desired)" = present ] && heavypost 11'
# Stale marker (controller stopped): counts as down; alert after cloudbox's 30 min.
ssetup; sruns online false online "$(off_until 999000)"; tick; : >"$S/tg"
EM_CI_NOW=$((1000000 + 29*60)) tick
check "schedule: stale marker, 29 min -> no alert yet" '[ ! -s "$S/tg" ]'
EM_CI_NOW=$((1000000 + 30*60)) tick
check "schedule: stale marker, 30 min -> cloudbox alert in minutes" 'grep -q "cloudbox runners offline for 30 min" "$S/tg" && ! grep -q "gamebox runners" "$S/tg"'
# Marker within grace is still fine.
ssetup; sruns online false online "$(off_until $((1000000 - 600)))"; tick; : >"$S/tg"; EM_CI_NOW=$((1000000 + 200)) tick
check "schedule: a marker 10 min past its epoch is within grace" '[ -z "$(cat $STATE_DIRECTORY/offline_since.cloudbox- 2>/dev/null)" ]'
# Cloudbox online with no work labels and no marker (controller broken) -> down.
ssetup; sruns online false online '[]'; tick; : >"$S/tg"; EM_CI_NOW=$((1000000 + 31*60)) tick
check "schedule: online without labels or marker alerts at 30 min" 'grep -q "cloudbox runners offline for 31 min" "$S/tg"'
# Cloudbox offline (scheduled on): 30 min; gamebox keeps 9 h.
ssetup; sruns offline false offline '["em-ci"]'; tick; : >"$S/tg"; EM_CI_NOW=$((1000000 + 31*60)) tick
check "thresholds: cloudbox alerts at 30 min, gamebox not yet" 'grep -q "cloudbox runners offline" "$S/tg" && ! grep -q "gamebox runners" "$S/tg"'
EM_CI_NOW=$((1000000 + 9*3600)) tick
check "thresholds: gamebox alerts at 9 h, in hours" 'grep -q "gamebox runners offline for 9 h" "$S/tg"'
# Offline with a live marker is still an outage (containers should always run).
ssetup; sruns online false offline "$(off_until $((1000000 + 10*3600)))"; tick; : >"$S/tg"; EM_CI_NOW=$((1000000 + 31*60)) tick
check "schedule: offline counts even when scheduled off" 'grep -q "cloudbox runners offline" "$S/tg"'
# On, with a live on-marker: up; a stale on-marker (controller stopped while on,
# so cloudbox would no longer yield to pressure): down -> alert at 30 min.
ssetup; sruns online false online "[\"em-ci\",\"em-ci-light\",\"em-ci-on-until-$((1000000 + 3600))\"]"; tick; : >"$S/tg"; EM_CI_NOW=$((1000000 + 1800)) tick
check "schedule: on with a live on-marker is up" '[ ! -s "$S/tg" ] && [ -z "$(cat $STATE_DIRECTORY/offline_since.cloudbox- 2>/dev/null)" ]'
ssetup; sruns online false online "[\"em-ci\",\"em-ci-light\",\"em-ci-on-until-999000\"]"; tick; : >"$S/tg"; EM_CI_NOW=$((1000000 + 31*60)) tick
check "schedule: stale on-marker (controller stopped) alerts at 30 min" 'grep -q "cloudbox runners offline for 31 min.*schedule controller has stopped" "$S/tg"'
ssetup; sruns offline false online "[\"em-ci\",\"em-ci-light\",\"em-ci-on-until-999000\"]"; tick; tick; tick; tick
check "schedule: a stale on-marker runner is still capacity (no devbox failover)" '[ "$(cat $STATE_DIRECTORY/desired)" = absent ]'
# 26. Switch posts (bead stue2): cloudbox's CI turning off and on is posted
# once per switch. A pressure off must hold EM_CI_SWITCH_OFF_TICKS passes, a
# toggle or an on 2; the first pass records silently.
on_m() { echo "[\"em-ci\",\"em-ci-light\",\"em-ci-control\",\"em-ci-on-until-$((1000000 + 9*3600))\"]"; }
off_m() { echo "[\"em-ci-off-until-$1\",\"em-ci-off-why-$2\"]"; }
swsetup() { ssetup; export EM_CI_SWITCH_TICKS=2 EM_CI_SWITCH_OFF_TICKS=30; }
swc() { touch "$S/tg"; grep -c "cloudbox CI" "$S/tg" || true; }
at() { EM_CI_NOW=$((1000000 + $1 * 60)) tick; }   # $1: minutes
swsetup; sruns online false online "$(on_m)"; at 0; : >"$S/tg"
check "switch: first pass records silently" '[ "$(swc)" = 0 ] && [ "$(cat $STATE_DIRECTORY/switch.cloudbox-)" = on ]'
sruns online false online "$(off_m $((1000000 + 40*60)) cpu-psi)"; for m in $(seq 10 38); do at "$m"; done
check "switch: a pressure off under 30 min posts nothing" '[ "$(swc)" = 0 ]'
at 39
check "switch: at 30 min it is posted once, with the reason and the earliest return" \
  'grep -q "em-ci: cloudbox CI has been off for 29 min: the agents are waiting for CPU; back on no earlier than $(date -d @$((1000000 + 40*60)) "+%H:%M %Z")\." "$S/tg" && [ "$(swc)" = 1 ]'
at 40; at 41
check "switch: and not again while it stays off" '[ "$(swc)" = 1 ]'
check "switch: gamebox (no markers) never posts" '! grep -q "gamebox CI" "$S/tg" && [ ! -e $STATE_DIRECTORY/switch.gamebox- ]'
sruns online false online "$(on_m)"; at 200; at 201
check "switch: back on is posted with how long it was off, from when it went off" 'grep -q "em-ci: cloudbox CI is back on after 3 h off\.$" "$S/tg" && [ "$(swc)" = 2 ]'
sruns online false online "$(off_m $((1000000 + 600*60)) mem)"; for m in $(seq 300 330); do at "$m"; done
check "switch: the next off says how long it was on before" 'grep -q "cloudbox CI has been off for 29 min (on for 100 min before that): memory use on the rest of the host is high;" "$S/tg"'
# A short pressure off: neither it nor the on after it is posted.
swsetup; sruns online false online "$(on_m)"; at 0; : >"$S/tg"
sruns online false online "$(off_m $((1000000 + 20*60)) cores)"; for m in $(seq 1 16); do at "$m"; done
sruns online false online "$(on_m)"; at 17; at 18; at 19
check "switch: a short off and the on after it post nothing" '[ "$(swc)" = 0 ] && [ "$(cat $STATE_DIRECTORY/switch.cloudbox-)" = on ]'
# Mid-relabel: one runner already off, one still on -> off wins, so with switch=off nothing posts.
swsetup; jq -n --argjson o "$(off_m $((1000000 + 1200)) mem)" --argjson n "$(on_m)" '{runners:[
  {id:1,name:"gamebox-em-ci-1",status:"online",busy:false,labels:[{name:"em-ci"}]},
  {id:21,name:"cloudbox-em-ci-1",status:"online",busy:false,labels:($o|map({name:.}))},
  {id:22,name:"cloudbox-em-ci-2",status:"online",busy:false,labels:($n|map({name:.}))}]}' >"$S/runners.json"
echo off >"$STATE_DIRECTORY/switch.cloudbox-"; at 0; at 1; at 2
check "switch: off wins over on mid-relabel" '[ "$(swc)" = 0 ] && [ -z "$(cat $STATE_DIRECTORY/switch_cand.cloudbox-)" ]'
# Toggle off with no end posts within 2 passes; a lost post is retried.
swsetup; sruns online false online "$(on_m)"; at 0; touch "$S/tg_down"
sruns online false online '["em-ci-off-until-never","em-ci-off-why-toggle"]'; at 1; at 2
check "switch: a failed post does not latch" '[ "$(cat $STATE_DIRECTORY/switch.cloudbox-)" = on ] && [ "$(swc)" = 0 ]'
rm "$S/tg_down"; at 3
check "switch: retried next pass; toggle with no end" 'grep -q "cloudbox CI is off: turned off by toggle (em-ci-cloudbox); until it is turned back on\." "$S/tg"'
# A controller from before em-ci-off-why (marker only): generic reason.
swsetup; sruns online false online "$(on_m)"; at 0
sruns online false online "$(off_until $((1000000 + 60*60)))"; for m in $(seq 1 30); do at "$m"; done
check "switch: no why label -> pressure on the rest of the host" 'grep -q "cloudbox CI has been off for 29 min: pressure on the rest of the host;" "$S/tg"'
# A stale off marker (controller stopped) has no say: no switch post, the offline alert covers it.
swsetup; sruns online false online "$(on_m)"; at 0
sruns online false online "$(off_until 999000)"; for m in $(seq 1 31); do at "$m"; done
check "switch: a stale marker is not a switch" '[ "$(swc)" = 0 ]'
unset EM_CI_SWITCH_TICKS EM_CI_SWITCH_OFF_TICKS
unset -f swsetup swc at
unset -f on_m off_m
unset EM_CI_LIGHT_LABEL EM_CI_OFFLINE_ALERT_MIN EM_CI_SCHEDULE_GRACE_S; export EM_CI_PRIMARY_PREFIX=gamebox-

# 19. Without the stub, an alert goes through em-slack.sh's slack_send (fake curl).
setup; unset EM_CI_SLACK_STUB; export EM_SLACK_OWNER_ID=U0OWNER1
mkdir -p "$S/bin"; printf '#!%s\nprintf "%%s\\n" "$*" >>"%s/curl.args"\ncat >>"%s/curl.in"\n' "$bash_bin" "$S" "$S" >"$S/bin/curl"
chmod +x "$S/bin/curl"; touch "$S/api_down"
for _ in 1 2 3 4 5 6 7 8 9 10; do PATH="$S/bin:$PATH" tick; done
check "real path: the alert reaches the webhook via slack_send" \
  'grep -qx "url = \"https://hooks.slack.com/services/T0/B0/x\"" "$S/curl.in" && grep -qF "\"text\":\"em-ci failover (devbox): cannot reach the GitHub API" "$S/curl.args"'
unset EM_SLACK_OWNER_ID

[ "$fail" -eq 0 ] || { echo "FAILED $fail"; exit 1; }
echo "ALL PASS ($pass assertions)"
