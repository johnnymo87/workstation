#!/usr/bin/env bash
# em-journal-curator keeps out of devbox's weekly reboot (Tuesdays 08:30Z).
# Run: bash users/dev/test-em-journal-curator-reboot-slot.sh
#
# WHY. `bin/host-reboot pre` looks once for the curator's lock at 08:30Z and skips
# the reboot for a week when it is held. The wrapper is run whole, with its clock
# shifted, a stub curator, and a listener where the stack would be.

set -o errexit -o nounset -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmpdir="$(mktemp -d)"
pids=()
cleanup() {
  for p in "${pids[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null || true; done
  rm -rf "$tmpdir"
}
trap cleanup EXIT

passes=0
failures=0
check() { # name, got, wanted substring ("" = nothing at all)
  if { [ -n "$3" ] && [[ "$2" == *"$3"* ]]; } || { [ -z "$3" ] && [ -z "$2" ]; }; then
    printf 'PASS  %s\n' "$1"; passes=$((passes + 1))
  else
    printf 'FAIL  %s\n      wanted: %s\n      got: %s\n' "$1" "${3:-nothing}" "$2"; failures=$((failures + 1))
  fi
}

script="$tmpdir/em-journal-curator"
if [ -n "${EM_JOURNAL_CURATOR_SRC:-}" ]; then
  cp "$EM_JOURNAL_CURATOR_SRC" "$script"
else
  nix --extra-experimental-features 'nix-command flakes dynamic-derivations' \
    eval --raw "git+file:$repo_root#homeConfigurations.dev.config.home.file.\".local/bin/em-journal-curator\".text" \
    > "$script"
fi
[ -s "$script" ] || { echo "FAIL: empty em-journal-curator source"; exit 1; }
chmod +x "$script"

export HOME="$tmpdir/home"
unset XDG_DATA_HOME
tree="$HOME/tree"
venv="$HOME/projects/eternal-machinery/.devenv/state/agentos-venv/bin"
state="$HOME/.local/state/em-journal-curator"
calls="$HOME/calls"
bash_bin="$(command -v bash)"
mkdir -p "$HOME/.local/bin" "$tree/bin" "$venv" "$state"
stub() { { echo "#!$bash_bin"; cat; } > "$1"; chmod +x "$1"; }
stub "$venv/python" <<< ':'
stub "$HOME/.local/bin/em-curator-tree" <<< "echo $tree"
stub "$HOME/.local/bin/em-curator-held-alert" <<< ':'
stub "$tree/bin/journal-curator" <<'EOF'
echo "$*" >> "$HOME/calls"
[ "$1" = due ] && echo tarvinia-corvella && exit 0
exit "$(cat "$HOME/code" 2>/dev/null || echo 0)"
EOF
python3 - "$tmpdir" <<'EOF' &
import os, socket, sys, time
tcp = socket.socket(); tcp.bind(("127.0.0.1", 0)); tcp.listen(50)
unix = socket.socket(socket.AF_UNIX); unix.bind(sys.argv[1] + "/sock")
with open(sys.argv[1] + "/port.tmp", "w") as f: f.write(str(tcp.getsockname()[1]))
os.rename(sys.argv[1] + "/port.tmp", sys.argv[1] + "/port")
time.sleep(600)
EOF
pids+=("$!")
for _ in $(seq 1 100); do [ -e "$tmpdir/port" ] && break; sleep 0.1; done
addr="127.0.0.1:$(cat "$tmpdir/port")"
export EM_JOURNAL_CURATOR_DB_ADDR="$addr" EM_JOURNAL_CURATOR_PROXY_ADDR="$addr"
export EM_JOURNAL_CURATOR_GOOSE_PROXY_ADDR="$addr" AGENTOS_HISTORY_SHELL_SOCKET="$tmpdir/sock"

# 2027-01-05 is a Tuesday.
run_at() { # mode, UTC time
  rm -f "$calls" "$state/last-due-run"
  EM_JOURNAL_CURATOR_MODE="$1" \
    EM_JOURNAL_CURATOR_CLOCK_OFFSET_S=$(($(date -u -d "$2" +%s) - $(date +%s))) \
    "$script" > "$tmpdir/out" 2>&1 || true
}
called() { cat "$calls" 2>/dev/null || true; }

run_at due "2027-01-05 07:14:00"; check "due, Tuesday 07:14Z: runs" "$(called)" "--due"
run_at due "2027-01-05 07:15:00"; check "due, Tuesday 07:15Z: does not even look" "$(called)" ""
check "due, in the slot: says why" "$(cat "$state/status-due.json")" "reboot-slot"
run_at due "2027-01-05 08:30:00"; check "due, Tuesday 08:30Z: does not even look" "$(called)" ""
run_at due "2027-01-05 09:15:05"; check "due, Tuesday 09:15Z: runs again" "$(called)" "--due"
run_at due "2027-01-06 08:30:00"; check "due, Wednesday 08:30Z: runs" "$(called)" "--due"

# The slot exits before the lock: the lock file is not even opened.
rm -f "$state/lock"
run_at due "2027-01-05 08:30:00"
check "due, in the slot: the lock is not taken" "$(ls "$state/lock" 2>/dev/null || true)" ""

run_at night "2027-01-05 03:00:00"; check "night, Tuesday 03:00Z: the default budget" "$(called | tr -d '\n')X" "warrior_fX"
run_at night "2027-01-06 07:00:00"; check "night, Wednesday 07:00Z: the default budget" "$(called | tr -d '\n')X" "warrior_fX"
run_at night "2027-01-05 06:15:20"; check "night, Tuesday 06:15Z: 90 minutes at most" "$(called)" "--budget 89m"
check "night, Tuesday 06:15Z: stopped before 08:15Z" "$(cat "$tmpdir/out")" "(timeout 71"
run_at night "2027-01-05 07:01:00"; check "night, Tuesday 07:01Z: does not start" "$(called)" ""
run_at night "2027-01-05 08:30:00"; check "night, Tuesday 08:30Z: does not start" "$(called)" ""
run_at night "2027-01-05 09:15:05"; check "night, Tuesday 09:15Z: runs" "$(called)" "run"

# The waits end in time too. The lock held elsewhere, with 20 s of waiting left.
flock -o "$state/lock" sleep 60 & holder=$!; pids+=("$holder")
sleep 1
began=$(date +%s)
run_at night "2027-01-05 06:59:40"
[ $(($(date +%s) - began)) -lt 60 ] && gave=up || gave=late
check "night, the lock is held at 06:59:40Z: gives up at once" "$gave $(cat "$tmpdir/out")" "up [em-journal-curator night]"
check "night, the lock is held at 06:59:40Z: BUSY" "$(cat "$tmpdir/out")" "BUSY"
kill "$holder"; wait "$holder" 2>/dev/null || true
for _ in $(seq 1 700); do flock -n "$state/lock" true && break; sleep 0.1; done

echo 3 > "$HOME/code"
run_at night "2027-01-05 06:55:00"
check "night, an open PR at 06:55Z: not waited for" "$(cat "$tmpdir/out")" "not waiting for it"
check "night, an open PR at 06:55Z: asked once" "$(called | grep -c .)" "1"

# A run the slot cut short never trips the breaker; the same failure with a whole night does.
for code in 4 124; do
  echo "$code" > "$HOME/code"
  run_at night "2027-01-05 06:30:00"
  check "night, cut short, exit $code: no hold" "$(cat "$state/hold" 2>/dev/null || true)$(called)" "--budget"
  check "night, cut short, exit $code: no hold file" "$(ls "$state/hold" 2>/dev/null || true)" ""
  run_at night "2027-01-06 06:30:00"
  check "night, not cut, exit $code: holds" "$(cat "$state/hold" 2>/dev/null || true)" "exit_code=$code"
  rm -f "$state/hold"
done

[ "$failures" = 0 ] || { echo "$failures of $((passes + failures)) failed"; exit 1; }
echo "all em-journal-curator reboot-slot tests passed ($passes)"
