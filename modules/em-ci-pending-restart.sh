# Restart stale em-ci runner containers once they are idle.
# Sourced via builtins.readFile in modules/em-ci-runners.nix (set -euo pipefail active).

: "${EM_CI_CONTAINERS:?EM_CI_CONTAINERS is required}"
: "${EM_CI_PAT_PATH:?EM_CI_PAT_PATH is required}"

pause_flag="${EM_CI_PAUSE_FLAG:-}"
stale_warn_sec="${EM_CI_STALE_WARN_SEC:-5400}"
unit_dir="${EM_CI_UNIT_DIR:-/etc/systemd/system}"
applied_dir="${EM_CI_APPLIED_DIR:-/run/em-ci-applied}"
state_dir="${EM_CI_STATE_DIR:-${STATE_DIRECTORY:-/var/lib/em-ci-pending-restart}}"
cgroup_root="${EM_CI_CGROUP_ROOT:-/sys/fs/cgroup}"
proc_root="${EM_CI_PROC_ROOT:-/proc}"
now="${EM_CI_NOW:-$(date +%s)}"
freeze_poll_max="${EM_CI_FREEZE_POLL_MAX:-50}"
freeze_poll_sleep="${EM_CI_FREEZE_POLL_SLEEP:-0.02}"
switch_lock="${EM_CI_SWITCH_LOCK:-/run/nixos/switch-to-configuration.lock}"

read -r -a containers <<<"$EM_CI_CONTAINERS"
read -r -a kill_cmd <<<"${EM_CI_KILL_CMD:-kill -KILL}"

frozen_cg=""
trap 'if [ -n "$frozen_cg" ]; then echo 0 >"$frozen_cg" 2>/dev/null || true; fi' EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

mkdir -p "$state_dir"

# Avoid racing a live nixos-rebuild / switch-to-configuration run.
if [ -e "$switch_lock" ] && { exec 9<"$switch_lock"; } 2>/dev/null; then
  if ! flock -n 9; then
    echo "em-ci-pending-restart: nixos switch in progress; skipping pass"
    exit 0
  fi
fi

in_containers() {
  local target=$1 c
  for c in "${containers[@]}"; do
    [ "$c" = "$target" ] && return 0
  done
  return 1
}

# Remove stamps and stale markers for containers no longer configured.
shopt -s nullglob
for f in "$applied_dir"/*; do
  [ -e "$f" ] || [ -L "$f" ] || continue
  base=$(basename "$f")
  case "$base" in
    *.tmp) continue ;;
  esac
  if ! in_containers "$base"; then
    rm -f "$f"
  fi
done
for f in "$state_dir"/stale-*; do
  [ -e "$f" ] || [ -L "$f" ] || continue
  base=$(basename "$f")
  cname="${base#stale-}"
  if ! in_containers "$cname"; then
    rm -f "$f"
  fi
done
shopt -u nullglob

# Do not fight gamebox's streaming pause.
if [ -n "$pause_flag" ] && [ -e "$pause_flag" ]; then
  exit 0
fi

# Do not fight the disk watchdog.
if systemctl is-failed --quiet em-ci-disk-watchdog.service 2>/dev/null; then
  exit 0
fi

has_worker() {
  local cg_dir=$1
  [ -d "$cg_dir" ] || return 1
  local procs pid comm
  while IFS= read -r procs; do
    [ -r "$procs" ] || continue
    {
      while IFS= read -r pid; do
        [ -n "$pid" ] || continue
        comm=$(cat "$proc_root/$pid/comm" 2>/dev/null || true)
        if [ "$comm" = "Runner.Worker" ]; then
          return 0
        fi
      done <"$procs"
    } 2>/dev/null || continue
  done < <(find "$cg_dir" -name cgroup.procs 2>/dev/null)
  return 1
}

failed=0

record_stale() {
  local name=$1
  local reason=${2:-busy}
  local stale_file="$state_dir/stale-${name}"
  local first_seen age
  if [ -f "$stale_file" ]; then
    first_seen=$(cat "$stale_file" 2>/dev/null || echo "$now")
  else
    first_seen=$now
    printf '%s\n' "$first_seen" >"$stale_file"
  fi
  case "$first_seen" in
    ''|*[!0-9]*)
      first_seen=$now
      printf '%s\n' "$first_seen" >"$stale_file"
      ;;
  esac
  age=$(( 10#$now - 10#$first_seen ))
  if [ "$age" -ge "$stale_warn_sec" ]; then
    echo "<3>em-ci-pending-restart: container@${name} has been on old config for $(( age / 60 )) min (${reason}); manual drain may be needed"
    failed=1
  fi
}

for name in "${containers[@]}"; do
  if ! systemctl is-active --quiet "container@${name}.service"; then
    rm -f "$state_dir/stale-${name}"
    continue
  fi

  cg=$(systemctl show -p ControlGroup --value "container@${name}.service" 2>/dev/null || true)
  payload_cg=""
  runner_cg=""
  if [ -n "$cg" ]; then
    payload_cg="${cgroup_root}${cg}/payload"
    runner_cg="${payload_cg}/system.slice/github-runner-em-ci.service"
    # Clean up any leftover freeze from a previous abnormal exit, even if up-to-date.
    if [ -w "$runner_cg/cgroup.freeze" ] && grep -q '^1$' "$runner_cg/cgroup.freeze" 2>/dev/null; then
      echo "<4>em-ci-pending-restart: container@${name} had leftover cgroup.freeze=1; unfreezing"
      echo 0 >"$runner_cg/cgroup.freeze" 2>/dev/null || true
    fi
  fi

  unit_real=$(readlink -f "$unit_dir/container@${name}.service" 2>/dev/null || echo missing)
  if [ -r "$EM_CI_PAT_PATH" ]; then
    pat_hash=$(sha256sum <"$EM_CI_PAT_PATH" 2>/dev/null | cut -d' ' -f1 || true)
  else
    pat_hash=""
  fi

  if [ -z "$unit_real" ] || [ "$unit_real" = "missing" ] || [ -z "$pat_hash" ]; then
    echo "<4>em-ci-pending-restart: container@${name} has unreadable config or PAT; deferring"
    record_stale "$name" "unreadable config/PAT"
    continue
  fi

  desired="$unit_real $pat_hash"
  applied=$(cat "$applied_dir/${name}" 2>/dev/null || true)

  if [ "$applied" = "$desired" ]; then
    rm -f "$state_dir/stale-${name}"
    continue
  fi

  if [ -z "$cg" ]; then
    echo "<4>em-ci-pending-restart: container@${name} has empty ControlGroup; deferring"
    record_stale "$name" "empty ControlGroup"
    continue
  fi

  if [ ! -d "$payload_cg" ]; then
    echo "<4>em-ci-pending-restart: container@${name} has missing payload cgroup ($payload_cg); deferring"
    record_stale "$name" "missing payload cgroup"
    continue
  fi

  if has_worker "$payload_cg"; then
    echo "em-ci-pending-restart: container@${name} is stale but busy (Runner.Worker active); deferring"
    record_stale "$name" "busy"
    continue
  fi

  # Narrow the TOCTOU idle-check-to-restart race with cgroup v2 freeze.
  if [ -w "$runner_cg/cgroup.freeze" ]; then
    frozen_cg="$runner_cg/cgroup.freeze"
    if ! echo 1 >"$frozen_cg"; then
      frozen_cg=""
      echo "<4>em-ci-pending-restart: container@${name} failed to write cgroup.freeze; deferring"
      record_stale "$name" "freeze-write-failed"
      continue
    fi
    frozen=0
    i=0
    while [ "$i" -lt "$freeze_poll_max" ]; do
      if grep -q '^frozen 1$' "$runner_cg/cgroup.events" 2>/dev/null; then
        frozen=1
        break
      fi
      sleep "$freeze_poll_sleep"
      i=$(( i + 1 ))
    done
    if [ "$frozen" -ne 1 ]; then
      echo 0 >"$runner_cg/cgroup.freeze" 2>/dev/null || true
      frozen_cg=""
      echo "em-ci-pending-restart: container@${name} did not freeze in time; deferring"
      record_stale "$name" "freeze-timeout"
      continue
    fi
    if has_worker "$payload_cg"; then
      echo 0 >"$runner_cg/cgroup.freeze" 2>/dev/null || true
      frozen_cg=""
      echo "em-ci-pending-restart: container@${name} started a job before freeze completed; unfrozen and deferring"
      record_stale "$name" "busy"
      continue
    fi
    if [ -r "$runner_cg/cgroup.procs" ]; then
      while IFS= read -r pid; do
        [ -n "$pid" ] || continue
        "${kill_cmd[@]}" "$pid" 2>/dev/null || true
      done <"$runner_cg/cgroup.procs"
    fi
    echo 0 >"$runner_cg/cgroup.freeze" 2>/dev/null || true
    frozen_cg=""
  fi

  echo "em-ci-pending-restart: restarting idle stale container@${name}"
  if systemctl try-restart "container@${name}.service"; then
    rm -f "$state_dir/stale-${name}"
  else
    echo "<3>em-ci-pending-restart: failed to restart container@${name}"
    failed=1
  fi
done

exit "$failed"
