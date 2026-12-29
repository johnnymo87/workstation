#!/usr/bin/env bash
# Hermetic tests for modules/em-ci-pending-restart.sh.
# systemctl, sleep, and EM_CI_KILL_CMD are stubbed; no real systemd or cgroups touched.
# shellcheck disable=SC2016,SC2034  # check() evals its single-quoted assertions
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
pass=0; fail=0
check() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }

# Absolute shebangs: the flake-check sandbox has no /usr/bin/env.
bash_bin=$(command -v bash)
bin=$(mktemp)
tmp_list=$(mktemp)
cleanup() {
  rm -f "$bin"
  while IFS= read -r d; do
    [ -n "$d" ] && rm -rf "$d"
  done <"$tmp_list"
  rm -f "$tmp_list"
}
trap cleanup EXIT

{ echo "#!$bash_bin"; echo 'set -euo pipefail'; cat "$here/em-ci-pending-restart.sh"; } >"$bin"
chmod +x "$bin"

setup() {
  S=$(mktemp -d)
  echo "$S" >>"$tmp_list"
  mkdir -p "$S/bin" "$S/units" "$S/applied" "$S/state" "$S/cg" "$S/proc" "$S/store" "$S/secrets"
  echo unit-v1 >"$S/store/unit-v1"
  echo unit-v2 >"$S/store/unit-v2"
  echo pat-v1 >"$S/store/pat-v1"
  echo pat-v2 >"$S/store/pat-v2"
  ln -s "$S/store/unit-v1" "$S/units/container@em-ci-1.service"
  ln -s "$S/store/pat-v1" "$S/secrets/pat"

  runner_cg="$S/cg/machine.slice/container@em-ci-1.service/payload/system.slice/github-runner-em-ci.service"
  payload_cg="$S/cg/machine.slice/container@em-ci-1.service/payload"
  mkdir -p "$runner_cg" "$payload_cg/work"
  echo 0 >"$runner_cg/cgroup.freeze"
  echo "frozen 1" >"$runner_cg/cgroup.events"
  echo 101 >"$runner_cg/cgroup.procs"
  mkdir -p "$S/proc/101"
  echo "Runner.Listener" >"$S/proc/101/comm"

  export EM_CI_CONTAINERS="em-ci-1"
  export EM_CI_PAT_PATH="$S/secrets/pat"
  export EM_CI_PAUSE_FLAG="$S/pause"
  export EM_CI_STALE_WARN_SEC="5400"
  export EM_CI_UNIT_DIR="$S/units"
  export EM_CI_APPLIED_DIR="$S/applied"
  export EM_CI_STATE_DIR="$S/state"
  export EM_CI_CGROUP_ROOT="$S/cg"
  export EM_CI_PROC_ROOT="$S/proc"
  export EM_CI_NOW="1000000"
  export EM_CI_FREEZE_POLL_MAX="10"
  export EM_CI_FREEZE_POLL_SLEEP="0.01"
  export EM_CI_KILL_CMD="$S/bin/kill-stub"

  # Default kill stub records "<freeze_val> <pid>".
  cat >"$S/bin/kill-stub" <<EOF
#!$bash_bin
echo "\$(cat "$runner_cg/cgroup.freeze") \$1" >>"$S/kills"
EOF
  chmod +x "$S/bin/kill-stub"

  # systemctl stub.
  cat >"$S/bin/systemctl" <<EOF
#!$bash_bin
echo "\$*" >>"$S/systemctl.log"
case "\$1" in
  is-failed)
    [ -e "$S/watchdog-failed" ] && exit 0 || exit 1
    ;;
  is-active)
    unit="\$3"
    [ -e "$S/inactive.\$unit" ] && exit 3 || exit 0
    ;;
  show)
    unit="\$5"
    name="\${unit#container@}"
    name="\${name%.service}"
    echo "/machine.slice/container@\${name}.service"
    ;;
  try-restart)
    unit="\$2"
    echo "\$(cat "$runner_cg/cgroup.freeze" 2>/dev/null || echo missing) \$unit" >>"$S/restarts"
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
EOF
  chmod +x "$S/bin/systemctl"

  PATH_SAVED=$PATH
}

stamp_applied() {
  local name=$1 unit_file=$2 pat_file=$3
  printf '%s %s\n' "$(readlink -f "$unit_file")" "$(readlink -f "$pat_file")" >"$S/applied/$name"
}

run_script() {
  if PATH="$S/bin:$PATH_SAVED" "$bin" >"$S/out" 2>&1; then
    rc=0
  else
    rc=$?
  fi
}

restarts() { [ -e "$S/restarts" ] && wc -l <"$S/restarts" | tr -d ' ' || echo 0; }
kills() { [ -e "$S/kills" ] && wc -l <"$S/kills" | tr -d ' ' || echo 0; }

# 1. Up-to-date active container: no restart, clears stale file.
setup
stamp_applied em-ci-1 "$S/store/unit-v1" "$S/store/pat-v1"
echo 999000 >"$S/state/stale-em-ci-1"
run_script
check "up-to-date: exit 0" '[ "$rc" -eq 0 ]'
check "up-to-date: no restart" '[ "$(restarts)" -eq 0 ]'
check "up-to-date: no kill" '[ "$(kills)" -eq 0 ]'
check "up-to-date: stale file cleared" '[ ! -e "$S/state/stale-em-ci-1" ]'

# 2. Stale + idle active container: freeze -> kill while frozen -> unfreeze -> try-restart.
setup
stamp_applied em-ci-1 "$S/store/unit-v1" "$S/store/pat-v1"
ln -sf "$S/store/unit-v2" "$S/units/container@em-ci-1.service"
echo 999000 >"$S/state/stale-em-ci-1"
run_script
check "stale+idle: exit 0" '[ "$rc" -eq 0 ]'
check "stale+idle: listener killed while frozen" 'grep -qx "1 101" "$S/kills"'
check "stale+idle: cgroup unfrozen before restart" 'grep -qx "0 container@em-ci-1.service" "$S/restarts"'
check "stale+idle: final cgroup.freeze is 0" '[ "$(cat "$runner_cg/cgroup.freeze")" = "0" ]'
check "stale+idle: stale file cleared" '[ ! -e "$S/state/stale-em-ci-1" ]'

# 3. Stale + busy (Runner.Worker in payload_cg): defer, record stale timestamp, exit 0.
setup
stamp_applied em-ci-1 "$S/store/unit-v1" "$S/store/pat-v1"
ln -sf "$S/store/unit-v2" "$S/units/container@em-ci-1.service"
echo 202 >"$payload_cg/work/cgroup.procs"
mkdir -p "$S/proc/202"
echo "Runner.Worker" >"$S/proc/202/comm"
run_script
check "stale+busy: exit 0 below warn threshold" '[ "$rc" -eq 0 ]'
check "stale+busy: no restart" '[ "$(restarts)" -eq 0 ]'
check "stale+busy: no kill" '[ "$(kills)" -eq 0 ]'
check "stale+busy: stale timestamp recorded" '[ "$(cat "$S/state/stale-em-ci-1")" = "1000000" ]'

# 4. Stale + busy beyond EM_CI_STALE_WARN_SEC: log <3> warning and exit 1.
setup
stamp_applied em-ci-1 "$S/store/unit-v1" "$S/store/pat-v1"
ln -sf "$S/store/unit-v2" "$S/units/container@em-ci-1.service"
echo 202 >"$payload_cg/work/cgroup.procs"
mkdir -p "$S/proc/202"
echo "Runner.Worker" >"$S/proc/202/comm"
echo "$(( 1000000 - 5400 ))" >"$S/state/stale-em-ci-1"
run_script
check "stale+busy overdue: exit 1" '[ "$rc" -eq 1 ]'
check "stale+busy overdue: logs <3> warning" 'grep -q "^<3>em-ci-pending-restart: container@em-ci-1 has been on old config for 90 min" "$S/out"'
check "stale+busy overdue: no restart" '[ "$(restarts)" -eq 0 ]'

# 5. TOCTOU race: Runner.Worker appears during freeze poll before freeze completes.
setup
stamp_applied em-ci-1 "$S/store/unit-v1" "$S/store/pat-v1"
ln -sf "$S/store/unit-v2" "$S/units/container@em-ci-1.service"
echo "frozen 0" >"$runner_cg/cgroup.events"
cat >"$S/bin/sleep" <<EOF
#!$bash_bin
echo 303 >"$payload_cg/work/cgroup.procs"
mkdir -p "$S/proc/303"
echo "Runner.Worker" >"$S/proc/303/comm"
echo "frozen 1" >"$runner_cg/cgroup.events"
EOF
chmod +x "$S/bin/sleep"
run_script
check "toctou race: exit 0 below warn threshold" '[ "$rc" -eq 0 ]'
check "toctou race: cgroup unfrozen back to 0" '[ "$(cat "$runner_cg/cgroup.freeze")" = "0" ]'
check "toctou race: listener not killed" '[ "$(kills)" -eq 0 ]'
check "toctou race: no restart" '[ "$(restarts)" -eq 0 ]'
check "toctou race: logs deferral" 'grep -q "started a job before freeze completed" "$S/out"'
check "toctou race: stale timestamp recorded" '[ "$(cat "$S/state/stale-em-ci-1")" = "1000000" ]'

# 6. Stopped container: skipped, never started/restarted, stale cleared.
setup
ln -sf "$S/store/unit-v2" "$S/units/container@em-ci-1.service"
touch "$S/inactive.container@em-ci-1.service"
echo 999000 >"$S/state/stale-em-ci-1"
run_script
check "stopped: exit 0" '[ "$rc" -eq 0 ]'
check "stopped: no restart" '[ "$(restarts)" -eq 0 ]'
check "stopped: no kill" '[ "$(kills)" -eq 0 ]'
check "stopped: stale file cleared" '[ ! -e "$S/state/stale-em-ci-1" ]'

# 7. Pause flag present: exit 0 immediately, no restarts.
setup
ln -sf "$S/store/unit-v2" "$S/units/container@em-ci-1.service"
touch "$S/pause"
run_script
check "pause flag: exit 0" '[ "$rc" -eq 0 ]'
check "pause flag: no restart" '[ "$(restarts)" -eq 0 ]'
check "pause flag: no kill" '[ "$(kills)" -eq 0 ]'

# 8. em-ci-disk-watchdog.service failed: exit 0 immediately, no restarts.
setup
ln -sf "$S/store/unit-v2" "$S/units/container@em-ci-1.service"
touch "$S/watchdog-failed"
run_script
check "watchdog failed: exit 0" '[ "$rc" -eq 0 ]'
check "watchdog failed: no restart" '[ "$(restarts)" -eq 0 ]'
check "watchdog failed: no kill" '[ "$(kills)" -eq 0 ]'

# 9. Removed container cleanup: orphaned applied and stale files removed.
setup
stamp_applied em-ci-1 "$S/store/unit-v1" "$S/store/pat-v1"
echo "old" >"$S/applied/em-ci-old"
echo "999000" >"$S/state/stale-em-ci-old"
run_script
check "cleanup: exit 0" '[ "$rc" -eq 0 ]'
check "cleanup: orphaned applied removed" '[ ! -e "$S/applied/em-ci-old" ]'
check "cleanup: orphaned stale removed" '[ ! -e "$S/state/stale-em-ci-old" ]'
check "cleanup: active container stamp kept" '[ -e "$S/applied/em-ci-1" ]'

# 10. PAT rotation (PAT symlink target changed, unit unchanged): triggers idle restart.
setup
stamp_applied em-ci-1 "$S/store/unit-v1" "$S/store/pat-v1"
ln -sf "$S/store/pat-v2" "$S/secrets/pat"
run_script
check "pat rotation: exit 0" '[ "$rc" -eq 0 ]'
check "pat rotation: restarts container" 'grep -qx "0 container@em-ci-1.service" "$S/restarts"'
check "pat rotation: listener killed while frozen" 'grep -qx "1 101" "$S/kills"'

# 11. Missing applied stamp: treated as stale and restarted once idle.
setup
rm -f "$S/applied/em-ci-1"
run_script
check "missing stamp: exit 0" '[ "$rc" -eq 0 ]'
check "missing stamp: restarts container" 'grep -qx "0 container@em-ci-1.service" "$S/restarts"'
check "missing stamp: listener killed while frozen" 'grep -qx "1 101" "$S/kills"'

total=$((pass + fail))
if [ "$fail" -eq 0 ]; then echo "ALL PASS ($total assertions)"; else echo "$fail of $total FAILED"; exit 1; fi
