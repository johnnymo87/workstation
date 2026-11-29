#!/usr/bin/env bash
#
# Tests reset-workspace's detach-and-check-sentinel handshake
# (eng-agent-platform-q61r).
#
# On the detach path the parent re-execs the destructive phase with
# `setsid "$0" ... &`, remembers TAIL_PID=$!, follows the log, and then reads
# the sentinel the child wrote. It accepts the run only if the sentinel says
# "ok ... pid=$TAIL_PID". The child used to stamp the line with $BASHPID
# *inside* "$(format_sentinel ...)", i.e. the PID of a throwaway
# command-substitution subshell, so every successful detached reset exited 1
# with "sentinel OK status belongs to stale PID".
#
# This drives the REAL helpers (format_sentinel, update_sentinel, cleanup_trap,
# sentinel_verdict), extracted from the BUILT reset-workspace (same seam as
# test-turn-cut.sh), through the same setsid-child handshake, and -- when a
# user systemd manager is reachable -- again from inside a fresh
# `systemd-run --user --scope`, the scope the script re-execs into first.
set -uo pipefail

fail=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; fail=1; }

LAB="$(mktemp -d "${TMPDIR:-/tmp}/reset-sentinel-pid-test.XXXXXX")"
trap 'rm -rf "$LAB"' EXIT

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
if [ -n "${RESET_WORKSPACE_BIN:-}" ]; then
  src="$RESET_WORKSPACE_BIN"
else
  built="$(nix build --no-link --print-out-paths "$repo_root#reset-workspace" 2>/dev/null | tail -1)"
  [ -n "$built" ] || { echo "FAIL: could not build reset-workspace"; exit 1; }
  src="$built/bin/reset-workspace"
fi
[ -r "$src" ] || { echo "FAIL: reset-workspace not readable: $src"; exit 1; }

# ---- extract the helpers -----------------------------------------------------
extract() { # extract <fn>: the function body, 4-space indented as built
  awk -v fn="$1" '
    $0 ~ "^    " fn "\\(\\) \\{" { on=1 }
    on { print }
    on && /^    \}$/ { exit }
  ' "$src"
}
FNS="$LAB/fns.sh"
: > "$FNS"
for f in format_sentinel update_sentinel cleanup_trap sentinel_verdict; do
  body="$(extract "$f")"
  if [ -z "$body" ]; then bad "could not extract $f -- source drifted"; continue; fi
  printf '%s\n' "$body" >> "$FNS"
done
[ "$fail" -eq 0 ] || exit 1
ok "extracted the four sentinel helpers from $src"

# ---- the child: the destructive phase, reduced to its sentinel writes --------
# <mode> ok: finish like a good reset; fail: die mid-phase like a bad one.
CHILD="$LAB/child.sh"
cat > "$CHILD" <<'EOF'
#!/usr/bin/env bash
fns="$1" SENTINEL_PATH="$2" mode="$3"
# shellcheck disable=SC1090
source "$fns"
log() { :; }
CURRENT_PHASE="init" FINISHED=0 OWNS_SENTINEL=1
trap cleanup_trap EXIT
update_sentinel "started" "kill-nvim"
# A subshell, like the pipelines the real tail runs, must not change the PID.
( update_sentinel "started" "prune" )
if [ "$mode" = fail ]; then exit 1; fi
FINISHED=1
update_sentinel "ok"
EOF
chmod +x "$CHILD"

# ---- the parent: the detach block of default.nix, reduced --------------------
# Prints the verdict and the line it was based on; exits like the real parent.
PARENT="$LAB/parent.sh"
cat > "$PARENT" <<'EOF'
#!/usr/bin/env bash
fns="$1" sentinel="$2" mode="$3" child="$4"
# shellcheck disable=SC1090
source "$fns"
rm -f "$sentinel"
setsid bash "$child" "$fns" "$sentinel" "$mode" < /dev/null > /dev/null 2>&1 &
TAIL_PID=$!
tail --pid="$TAIL_PID" -f /dev/null 2>/dev/null || true
wait "$TAIL_PID" 2>/dev/null || true
status_line="$(cat "$sentinel" 2>/dev/null || true)"
v="$(sentinel_verdict "$TAIL_PID" "$status_line")"
echo "$v|$TAIL_PID|$status_line"
case "$v" in ok) exit 0 ;; *) exit 1 ;; esac
EOF
chmod +x "$PARENT"

run_case() { # run_case <label> <mode> <expect-verdict> <expect-rc> [wrapper...]
  local label="$1" mode="$2" want_v="$3" want_rc="$4"; shift 4
  local out rc v pid line
  out="$("$@" bash "$PARENT" "$FNS" "$LAB/sentinel-$label" "$mode" "$CHILD")"; rc=$?
  IFS='|' read -r v pid line <<<"$out"
  if [ "$v" = "$want_v" ] && [ "$rc" -eq "$want_rc" ]; then
    ok "$label: verdict=$v rc=$rc (child pid=$pid, sentinel: $line)"
  else
    bad "$label: want verdict=$want_v rc=$want_rc, got verdict=$v rc=$rc (child pid=$pid, sentinel: $line)"
  fi
}

run_case "setsid child, good reset" ok ok 0 env
run_case "setsid child, failed reset" fail failed 1 env

# The re-exec into a fresh user scope (the first thing a manual run does).
if systemd-run --user --scope --collect --quiet -- true 2>/dev/null; then
  run_case "user scope + setsid child, good reset" ok ok 0 \
    systemd-run --user --scope --collect --quiet --expand-environment=no --
  run_case "user scope + setsid child, failed reset" fail failed 1 \
    systemd-run --user --scope --collect --quiet --expand-environment=no --
else
  echo "skip: no user systemd manager here (nix sandbox); the scope cases run on a host"
fi

# ---- sentinel_verdict, directly ----------------------------------------------
# shellcheck disable=SC1090
source "$FNS"
check_v() { # check_v <desc> <expected> <pid> <line>
  local got; got="$(sentinel_verdict "$3" "$4")"
  if [ "$got" = "$2" ]; then ok "verdict: $1"; else bad "verdict: $1 (want $2, got $got)"; fi
}
check_v "ok for this pid"            ok     123 "ok 2026-11-27T00:46:00Z pid=123"
check_v "ok for another pid"         stale  123 "ok 2026-11-27T00:46:00Z pid=456"
check_v "ok for a pid it prefixes"   stale  123 "ok 2026-11-27T00:46:00Z pid=1234"
check_v "failed"                     failed 123 "failed 2026-11-27T00:46:00Z pid=123 phase=prune"
check_v "still started"              failed 123 "started 2026-11-27T00:46:00Z pid=123 phase=prune"
check_v "empty"                      failed 123 ""

# ---- source pins ---------------------------------------------------------------
if grep -q 'format_sentinel [^)]*BASHPID' "$src"; then
  bad "a format_sentinel call is stamped with BASHPID again"
else
  ok "no format_sentinel call is stamped with BASHPID"
fi
if grep -q 'sentinel_verdict "$TAIL_PID" "$status_line"' "$src"; then
  ok "the detach block judges the sentinel with sentinel_verdict"
else
  bad "the detach block no longer calls sentinel_verdict -- the tested verdict is not the shipped one"
fi

# The handshake the reduced parent stands in for: $! must be the setsid child
# itself (no subshell wrapper, no `setsid -f`), taken on the very next line.
if grep -A1 -E '^ +setsid "\$0" .*&$' "$src" | grep -qE '^ +TAIL_PID=\$!$'; then
  ok "the detach block takes TAIL_PID=\$! straight from setsid \"\$0\" &"
else
  bad "the setsid \"\$0\" & / TAIL_PID=\$! pair changed -- the reduced parent no longer models it"
fi

if [ "$fail" -eq 0 ]; then
  echo "all reset-workspace sentinel-pid tests passed"
else
  exit 1
fi
