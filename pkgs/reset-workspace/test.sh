#!/usr/bin/env bash
# unwired-test(workstation-3g4j): 150 assertions, incl. two LINE-ORDER invariants S2 rests on. Registering it was TRIED AND BACKED OUT: two SIGPIPE assertions pass outside the nix sandbox and fail inside (rc 141 / disposition), and a `trap - PIPE` in the derivation did NOT fix it -- suspected process-substitution or /dev/fd behaviour. See 3g4j before retrying.
# Unit + source-guard tests for reset-workspace.
#
# Tests pure helpers (sentinel formatting/verdict, timestamp comparison,
# detach decisions) and greps default.nix so source-level regressions trip
# before deploy.
#
# Run: bash test.sh
set -o errexit -o nounset -o pipefail

fail=0
check() { # check <desc> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "ok: $1"; else
    echo "FAIL: $1"; echo "  expected: [$2]"; echo "  actual:   [$3]"; fail=1; fi
}

# ---- pure helpers under test -------------------------------------------------
should_detach_destructive() {
  local no_detach="$1"
  if [ "$no_detach" = "1" ]; then
    return 1
  fi
  return 0
}

is_timestamp_increased() {
  local old="$1" new="$2"
  [[ "$old" =~ ^[0-9]+$ ]] || old=0
  [[ "$new" =~ ^[0-9]+$ ]] || new=0
  [ "$new" -gt "$old" ]
}

format_sentinel() {
  local status="$1" ts="$2" pid="$3" phase="${4:-}"
  if [ "$status" = "ok" ]; then
    printf 'ok %s pid=%s\n' "$ts" "$pid"
  elif [ "$status" = "failed" ]; then
    printf 'failed %s pid=%s phase=%s\n' "$ts" "$pid" "$phase"
  else
    printf 'started %s pid=%s phase=%s\n' "$ts" "$pid" "$phase"
  fi
}

check "detach decision: NO_DETACH unset -> detach" \
  "0" "$(should_detach_destructive 0 && echo 0 || echo 1)"
check "detach decision: NO_DETACH=1 -> suppress" \
  "1" "$(should_detach_destructive 1 && echo 0 || echo 1)"

# F1(b) test: prove log() shape writing to broken pipe exits 141 without trap and 0 with trap.
# Uses $! (PID of process-substitution reader >(exit 0)) in a bounded loop to wait deterministically
# for reader death without relying on fixed timing.
code_without_trap='log() { printf "[test] %s\n" "$*" >&2 || true; }; exec 2> >(exit 0); pid=$!; for i in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.01; done; log "hello"'
code_with_trap='trap "" PIPE; log() { printf "[test] %s\n" "$*" >&2 || true; }; exec 2> >(exit 0); pid=$!; for i in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.01; done; log "hello"'

rc_without=$(bash -c "$code_without_trap" 2>/dev/null; echo $?)
rc_with=$(bash -c "$code_with_trap" 2>/dev/null; echo $?)

check "broken pipe log() without trap PIPE -> exits 141" "141" "$rc_without"
check "broken pipe log() with trap PIPE -> exits 0" "0" "$rc_with"

# Behavioral test: child inherits SIGPIPE ignored unless restored via ( trap - PIPE; exec ... )
if [ -f /proc/self/status ]; then
  get_sigpipe_ign() {
    local hex
    hex="$(grep "^SigIgn:" /proc/self/status | awk '{print $2}')"
    echo "$(( (16#$hex >> 12) & 1 ))"
  }
  export -f get_sigpipe_ign

  plain_child_ign=$(bash -c 'trap "" PIPE; exec bash -c get_sigpipe_ign' 2>/dev/null || echo "?")
  restored_child_ign=$(bash -c 'trap "" PIPE; ( trap - PIPE; exec bash -c get_sigpipe_ign )' 2>/dev/null || echo "?")

  check "plain child inherits SIGPIPE ignored (1)" "1" "$plain_child_ign"
  check "restored child sees SIGPIPE default (0)" "0" "$restored_child_ign"
fi

# sentinel_verdict: mirror of default.nix (tested against the built script by
# test-sentinel-pid.sh, eng-agent-platform-q61r).
sentinel_verdict() {
  local expected="$1" line="$2"
  case "$line" in
    ok*" pid=$expected") echo ok ;;
    ok*) echo stale ;;
    *) echo failed ;;
  esac
}

# Behavioral test for Item 1: post-tail decision when tail exits before vs after child finishes
check_post_tail_status() { # check_post_tail_status <tail_pid> <sentinel_file> <log_file>
  local TAIL_PID="$1" SENTINEL_PATH="$2" LOG_FILE="$3"
  log() { :; }
  die() { exit 1; }
  if kill -0 "$TAIL_PID" 2>/dev/null; then
    log "destructive phase still running in background (PID $TAIL_PID)"
    return 0
  fi

  if [ -f "$SENTINEL_PATH" ]; then
    status_line="$(cat "$SENTINEL_PATH" 2>/dev/null || true)"
    case "$(sentinel_verdict "$TAIL_PID" "$status_line")" in
      ok) log "reset-workspace finished successfully"; return 0 ;;
      stale) die "destructive phase sentinel OK status belongs to stale PID (expected pid=$TAIL_PID; status: $status_line)" ;;
      *) die "destructive phase finished with status: $status_line" ;;
    esac
  else
    die "destructive phase PID $TAIL_PID exited without writing sentinel status"
  fi
}

item1_dir="$(mktemp -d)"
item1_sentinel="$item1_dir/status.txt"
item1_logfile="$item1_dir/run.log"

# Case 1: child is still alive when log-follow exits (e.g. Ctrl+C) -> success 0
sleep 10 & alive_pid=$!
check_post_tail_status "$alive_pid" "$item1_sentinel" "$item1_logfile" >/dev/null 2>&1
check "post-tail check: child still running -> success 0" "0" "$?"
kill -9 "$alive_pid" 2>/dev/null || true
wait "$alive_pid" 2>/dev/null || true

# Case 2: child dead, ok sentinel -> success 0
sleep 0.001 & dead_pid1=$!
wait "$dead_pid1" 2>/dev/null || true
echo "ok 2026-07-25T00:00:00Z pid=$dead_pid1" > "$item1_sentinel"
check_post_tail_status "$dead_pid1" "$item1_sentinel" "$item1_logfile" >/dev/null 2>&1
check "post-tail check: dead child, ok sentinel -> success 0" "0" "$?"

# Case 3: child dead, started sentinel -> failure non-zero
sleep 0.001 & dead_pid2=$!
wait "$dead_pid2" 2>/dev/null || true
echo "started 2026-07-25T00:00:00Z pid=$dead_pid2 phase=kill-nvim" > "$item1_sentinel"
rc_started=0
( check_post_tail_status "$dead_pid2" "$item1_sentinel" "$item1_logfile" ) >/dev/null 2>&1 || rc_started=$?
check "post-tail check: dead child, started sentinel -> non-zero failure" "1" "$([ "$rc_started" -ne 0 ] && echo 1 || echo 0)"

rm -rf "$item1_dir"

check "timestamp increased: 100 -> 200 -> true" \
  "0" "$(is_timestamp_increased 100 200 && echo 0 || echo 1)"
check "timestamp increased: 200 -> 100 -> false" \
  "1" "$(is_timestamp_increased 200 100 && echo 0 || echo 1)"
check "timestamp increased: 100 -> 100 -> false" \
  "1" "$(is_timestamp_increased 100 100 && echo 0 || echo 1)"
check "timestamp increased: 0 -> 50 -> true" \
  "0" "$(is_timestamp_increased 0 50 && echo 0 || echo 1)"

# Health-poll pause idiom test: prove read -t 0.5 < <(:) does not pause (< 50ms) while sleep 0.1 genuinely pauses (>= 80ms)
t0=$(date +%s%N)
read -t 0.5 -r _ < <(:) 2>/dev/null || true
t1=$(date +%s%N)
dt_read_ms=$(( (t1 - t0) / 1000000 ))

t2=$(date +%s%N)
sleep 0.1
t3=$(date +%s%N)
dt_sleep_ms=$(( (t3 - t2) / 1000000 ))

check "non-pausing read idiom returns immediately (< 50ms)" "1" "$([ "$dt_read_ms" -lt 50 ] && echo 1 || echo 0)"
check "sleep 0.1 genuinely pauses (>= 80ms)" "1" "$([ "$dt_sleep_ms" -ge 80 ] && echo 1 || echo 0)"

check "sentinel format: started" \
  "started 2026-07-24T12:00:00Z pid=1234 phase=kill-nvim" \
  "$(format_sentinel started 2026-07-24T12:00:00Z 1234 kill-nvim)"
check "sentinel format: ok" \
  "ok 2026-07-24T12:00:00Z pid=1234" \
  "$(format_sentinel ok 2026-07-24T12:00:00Z 1234)"
check "sentinel format: failed" \
  "failed 2026-07-24T12:00:00Z pid=1234 phase=restart-goose" \
  "$(format_sentinel failed 2026-07-24T12:00:00Z 1234 restart-goose)"

# ---- source guards (default.nix) --------------------------------------------
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
default_nix="$script_dir/default.nix"
want_grep() { # want_grep <desc> <fixed-string>
  if grep -qF -- "$2" "$default_nix"; then echo "ok: $1"; else
    echo "FAIL: $1"; echo "  not found in default.nix: $2"; fail=1; fi
}
refuse_grep() { # refuse_grep <desc> <fixed-string> — string must NOT appear
  if grep -qF -- "$2" "$default_nix"; then
    echo "FAIL: $1"; echo "  found in default.nix (must be absent): $2"; fail=1
  else echo "ok: $1"; fi
}
if [ -f "$default_nix" ]; then
  want_grep_func_content() { # want_grep_func_content <desc> <func_name> <string>
    local desc="$1" func="$2" pattern="$3"
    local body
    body=$(sed -n "/^    ${func}() {/,/^    }/p" "$default_nix")
    if grep -qF -- "$pattern" <<<"$body"; then
      echo "ok: $desc"
    else
      echo "FAIL: $desc"; echo "  pattern '$pattern' not found in $func body"; fail=1
    fi
  }

  want_grep "log helper is EIO proof"                     'printf '\''[reset-workspace] %s\n'\'' "$*" >&2 || true'
  want_grep "clears sentinel before setsid re-exec"       'rm -f "$SENTINEL_PATH"'
  want_grep "atomic sentinel write via mktemp and mv"     'mktemp "/tmp/reset-workspace-status.XXXXXX"'
  refuse_grep "source omits pool_ports_from_wants"       'pool_ports_from_wants() {'
  refuse_grep "source omits get_pool_wants"               'get_pool_wants() {'
  refuse_grep "source omits pool_health_urls_from_wants" 'pool_health_urls_from_wants() {'
  refuse_grep "source omits pool target Wants"           'show -p Wants --value opencode-serve-pool.target'
  refuse_grep "source omits pool_scope"                  'pool_scope() {'
  refuse_grep "source omits discover_pool_urls"          'discover_pool_urls() {'
  refuse_grep "source omits discover_pool_ports"         'discover_pool_ports() {'
  refuse_grep "source omits get_unit_monotonic_ts"       'get_unit_monotonic_ts() {'
  refuse_grep "source omits restart_pool_target"         'restart_pool_target() {'
  refuse_grep "source omits opencode-serve-auth-sh"      'opencode-serve-auth-sh'
  refuse_grep "source omits serve_auth_load"             'serve_auth_load'
  refuse_grep "source omits OPENCODE_URL"                'OPENCODE_URL'
  refuse_grep "no non-pausing read in health poll"        '< <(:)'
  want_grep "health poll pauses via sleep"               'sleep 0.5'
  # workstation-px2p & workstation-3smg: process detachment & sentinel status
  want_grep "source ignores SIGPIPE via trap"            'trap "" PIPE'
  want_grep "destructive phase detaches via setsid"      'setsid'
  want_grep "destructive phase uses guard var"            'RESET_WORKSPACE_DESTRUCTIVE_DETACHED'
  want_grep "destructive detach checks RESET_WORKSPACE_NO_DETACH" 'RESET_WORKSPACE_NO_DETACH'
  want_grep "post-tail checks if detached child is still running" 'kill -0 "$TAIL_PID"'
  refuse_grep "get_tty_nr is removed"                     'get_tty_nr() {'
  refuse_grep "false session leader comment is gone"     'Has its own session leader'
  refuse_grep "false no controlling TTY comment is gone" 'no controlling TTY → no PTY-collapse SIGHUP'
  want_grep "sentinel ok match is pid anchored"          'ok*" pid=$expected")'
  want_grep "detach block judges via sentinel_verdict"   'sentinel_verdict "$TAIL_PID" "$status_line"'
  want_grep "log notes Ctrl+C behavior on detach"        'stops following this log view'
  want_grep "references bead workstation-px2p"            'workstation-px2p'
  want_grep "sentinel status path is defined"            '/tmp/reset-workspace-last-status.txt'
  want_grep "uses ExecMainStartTimestampMonotonic"       'ExecMainStartTimestampMonotonic'
  refuse_grep "PID-based restart comparison not used"     'MainPID'
  want_grep_func_content "cleanup_trap checks OWNS_SENTINEL" "cleanup_trap" "OWNS_SENTINEL"
  want_grep_func_content "update_sentinel checks OWNS_SENTINEL" "update_sentinel" "OWNS_SENTINEL"
  want_grep "source defines is_timestamp_increased"      'is_timestamp_increased() {'
  refuse_grep "source omits evaluate_restart_outcome"     'evaluate_restart_outcome() {'
  refuse_grep "does not retry on unverifiable"            'pool restart assertion failed or unverified'

  # The sentinel must be written before pkill
  sentinel_line=$(grep -n 'update_sentinel "started" "kill-nvim"' "$default_nix" | head -1 | cut -d: -f1)
  pkill_line=$(grep -n 'pkill -9 -u dev -x nvim' "$default_nix" | grep -v '#' | head -1 | cut -d: -f1)
  if [ -n "$sentinel_line" ] && [ -n "$pkill_line" ] && [ "$sentinel_line" -lt "$pkill_line" ]; then
    echo "ok: sentinel is written before pkill"
  else
    echo "FAIL: sentinel write must precede pkill (sentinel at ${sentinel_line:-?}, pkill at ${pkill_line:-?})"; fail=1
  fi

  # A corrupt main.shada makes nvim refuse the tmp->main rename forever (E136),
  # warning on every start/save and stranding a temp each exit. The reset must
  # repair the master file, not just sweep the temps: quarantine the corrupt
  # file (never delete it), promote a parseable temp, then reap. All of it must
  # run AFTER the kill, so no live nvim owns the files.
  want_grep "source assesses the shada file"             'shada_verdict() {'
  want_grep "corrupt shada is quarantined"               'main.shada.corrupt'
  want_grep "source reaps orphaned shada temps"          "-name 'main.shada.tmp.*' -o"
  refuse_grep "corrupt shada is never deleted"           'rm -f "$SHADA_MAIN"'

  # workstation-wro4: five ways this repair used to fail OPEN -- declaring a bad
  # file healthy, or installing an unvalidated one. Each line below pins one.
  #
  # 1. The probe asks nvim whether it would REFUSE the rename, rather than
  #    grepping read-error codes (E575/E576/E886 are three classes and only some
  #    cause the refusal). Bare `E136` is NOT enough: five messages share that
  #    code, and "errors during writing it" fires on a HEALTHY file when the
  #    disk is full -- which would quarantine good history.
  want_grep "probe keys on the rename refusal phrase" \
    "grep -q 'E136.*does not look like a ShaDa file'"
  refuse_grep "probe does not key on read-error codes alone"  "grep -q 'E576'"
  # 2. `wshada!` skips the check nvim is being asked about.
  refuse_grep "probe never uses the checkless wshada bang"     "wshada!"
  # 3. The probe runs on a COPY: `-i <file>` makes nvim write shada on exit, so
  #    probing the real file mutates it and strands fresh temps.
  want_grep "probe runs against a scratch copy"          '-i "$scratch/probe.shada"'
  # 4. Exit status is read BEFORE grepping. In a pipeline the status is grep's,
  #    so a hung or missing nvim yields no match and reads as healthy.
  want_grep "probe treats a timeout as unknown"          '[ "$rc" -ge 124 ]'
  want_grep "probe verdict is three-state"               'echo unknown'
  # 5. Promotion installs via a same-dir temp + rename, so a reset dying
  #    mid-write cannot leave a torn main.shada.
  want_grep "promotion is atomic"                        'mv "$promote_tmp" "$SHADA_MAIN"'
  refuse_grep "promotion never cps onto the live path"   'cp "$promoted" "$SHADA_MAIN"'
  # The temps are the only recovery material, so the reap is gated on a verdict.
  want_grep "reap is gated on the verdict"               'if [ "$shada_reap_ok" -eq 1 ]; then'
  want_grep "promote leftovers are reaped too"           "-name 'main.shada.promote.*'"

  # The gate must be CLEARED on every path that leaves recovery material behind,
  # and set once at the top. Counting keeps a new early-return from skipping one.
  gate_clears=$(grep -c 'shada_reap_ok=0' "$default_nix" || true)
  if [ "$gate_clears" -eq 5 ]; then
    echo "ok: reap gate is cleared on all 5 recovery paths"
  else
    echo "FAIL: expected 5 'shada_reap_ok=0' (not-regular-file, unknown verdict,"
    echo "      quarantine failed, promotion failed, main-absent-with-unusable-temps);"
    echo "      found $gate_clears"; fail=1
  fi
  quarantine_line=$(grep -n 'quarantining ->' "$default_nix" | head -1 | cut -d: -f1)
  reap_line=$(grep -n "main.shada.promote.\*' \\\\) -delete" "$default_nix" | head -1 | cut -d: -f1)
  if [ -n "$quarantine_line" ] && [ -n "$reap_line" ] && [ "$quarantine_line" -lt "$reap_line" ]; then
    echo "ok: shada repair runs before the temp reap"
  else
    echo "FAIL: repair must precede reap (repair at ${quarantine_line:-?}, reap at ${reap_line:-?})"; fail=1
  fi
  if [ -n "$reap_line" ] && [ -n "$pkill_line" ] && [ "$pkill_line" -lt "$reap_line" ]; then
    echo "ok: shada temp reap runs after the nvim kill"
  else
    echo "FAIL: shada reap must follow pkill (pkill at ${pkill_line:-?}, reap at ${reap_line:-?})"; fail=1
  fi

  # ---- Step 3: serialized graceful nvim exits (workstation-zv0l) ----------
  # The walk's behaviour is proven in test-nvim-walk.sh (it RUNS the extracted
  # code against a lab of throwaway nvims). These are the invariants that are
  # cheap to assert statically and expensive to discover in production.
  want_grep "writers are exited with SIGTERM"        'kill -TERM "$w_pid"'
  want_grep "stragglers escalate to SIGKILL"         'kill -9 "$w_pid"'
  want_grep "a zombie counts as gone"                '[ "$state" = Z ] && return 1'
  want_grep "pid reuse is guarded by starttime"      '[ "$start" = "$want_start" ] || return 1'
  want_grep "the walk re-checks liveness per writer" 'nvim_writer_live "$w_pid" "$w_start" || continue'
  want_grep "self-ancestors are deferred"            'is an ANCESTOR of this reset'
  want_grep "socket reap skips live listeners"       'grep -qxF "$sock" <<<"$sock_live" && continue'
  # The RPC path is absent BY DECISION (a successful :qa! and a stale socket both
  # exit 2; an unresponsive socket blocks forever; a /tmp glob misses
  # default-address nvims). If someone "restores" it, this fails and they must
  # read the roadmap first.
  refuse_grep "no RPC --remote-expr exit path"       '--remote-expr'
  refuse_grep "the walk never talks to a socket"     'nvim --server'
  # Every signal must tolerate a pid that vanished between snapshot and kill --
  # the process set demonstrably moves mid-walk, and a bare `kill` on a dead pid
  # returns 1, which under errexit would abort the reset and skip the pool restart.
  bare_kills=$( { grep -nE '^\s*kill (-[A-Z0-9]+ )?"\$[a-z_]+"\s*$' "$default_nix" || true; } | wc -l)
  if [ "$bare_kills" -eq 0 ]; then
    echo "ok: no unguarded kill (errexit would abort the reset on a vanished pid)"
  else
    echo "FAIL: $bare_kills kill(s) lack '|| true'; a vanished pid would abort the reset"
    { grep -nE '^\s*kill (-[A-Z0-9]+ )?"\$[a-z_]+"\s*$' "$default_nix" || true; } | head -5; fail=1
  fi
  # Sweep order is load-bearing: SIGKILLing leftover WRITERS must precede the
  # client pkill, because killing a low-pid client first is exactly what makes
  # its server start the graceful write this whole step exists to serialize.
  sweep_writer_line=$(grep -n 'sweep: SIGKILL leftover writer' "$default_nix" | head -1 | cut -d: -f1)
  if [ -n "$sweep_writer_line" ] && [ -n "$pkill_line" ] && [ "$sweep_writer_line" -lt "$pkill_line" ]; then
    echo "ok: leftover writers are SIGKILLed before the client sweep"
  else
    echo "FAIL: writer sweep must precede the client pkill (writers at ${sweep_writer_line:-?}, pkill at ${pkill_line:-?})"; fail=1
  fi
  # A corrupt main.shada entering the walk makes every serialized writer fail its
  # rename, so the quarantine has to happen BEFORE the exits, not only after.
  prewalk_line=$(grep -n 'quarantined corrupt ShaDa BEFORE the walk' "$default_nix" | head -1 | cut -d: -f1)
  first_term_line=$(grep -n 'kill -TERM "$w_pid"' "$default_nix" | head -1 | cut -d: -f1)
  if [ -n "$prewalk_line" ] && [ -n "$first_term_line" ] && [ "$prewalk_line" -lt "$first_term_line" ]; then
    echo "ok: a corrupt shada is quarantined before the walk, not just after"
  else
    echo "FAIL: pre-walk quarantine must precede the exits (quarantine at ${prewalk_line:-?}, first TERM at ${first_term_line:-?})"; fail=1
  fi
  want_grep "good shada is snapshotted pre-reset"    'cp -a "$SHADA_MAIN" "$SHADA_MAIN.pre-reset"'
  # ...and that snapshot must not itself abort the reset when there is no file.
  if grep -q 'if \[ -f "$SHADA_MAIN" \]; then\s*$' "$default_nix" && \
     grep -B 2 'cp -a "$SHADA_MAIN" "$SHADA_MAIN.pre-reset"' "$default_nix" | grep -q '\[ -f "$SHADA_MAIN" \]'; then
    echo "ok: the pre-reset snapshot is guarded by a file test"
  else
    echo "FAIL: cp -a must be guarded by [ -f ] or errexit aborts when shada is absent"; fail=1
  fi
  # main.shada absent + temps present is the state a straggler SIGKILL between
  # unlink and rename produces. Reaping there destroys the only copy.
  want_grep "absent main.shada promotes a temp"      'main.shada was absent; promoted'
  want_grep "absent main.shada is a real branch"     'elif [ ! -e "$SHADA_MAIN" ]; then'
  want_grep "straggler kill notes a missing main"    'main.shada is absent after that SIGKILL'

  # workstation-n0yh.1: the lgtm junk-drawer teardown is a shada writer trigger.
  # `tmux kill-session` tears down every pane AT ONCE, and each pane's embed
  # server graceful-writes when its client dies -- the identical mechanism to the
  # old `pkill -9` storm. Measured 2026-08-04: 3 concurrent writers at 03:00:03,
  # two seconds before the walk. So the teardown must happen where no nvim is
  # left alive, i.e. AFTER the walk's client sweep. These guards pin that
  # ordering; without them a future refactor moves it back into the head phase
  # and silently restores the burst.
  lgtm_kill_line=$(grep -n "tmux kill-session -t '=lgtm'" "$default_nix" | head -1 | cut -d: -f1)
  if [ -n "$lgtm_kill_line" ] && [ -n "$pkill_line" ] && [ "$lgtm_kill_line" -gt "$pkill_line" ]; then
    echo "ok: the lgtm teardown runs after the nvim sweep (no live writers to burst)"
  else
    echo "FAIL: lgtm teardown must follow the client sweep (teardown at ${lgtm_kill_line:-?}, pkill at ${pkill_line:-?})"; fail=1
  fi
  # It must still precede Step 3.5, so that a write from any nvim that appeared
  # mid-walk lands where the repair can still see and fix it.
  repair_line=$(grep -n '^    # ---- Step 3.5' "$default_nix" | head -1 | cut -d: -f1)
  if [ -n "$lgtm_kill_line" ] && [ -n "$repair_line" ] && [ "$lgtm_kill_line" -lt "$repair_line" ]; then
    echo "ok: the lgtm teardown precedes the shada repair"
  else
    echo "FAIL: lgtm teardown must precede Step 3.5 (teardown at ${lgtm_kill_line:-?}, repair at ${repair_line:-?})"; fail=1
  fi
  # ...and precede the socket reap, so a straggler SIGKILLed by the drain below
  # (a SIGKILL does not unlink its own socket) does not leak an orphan socket.
  reap_line=$(grep -n 'reaped %s orphaned pane socket\|orphaned pane socket(s)' "$default_nix" | head -1 | cut -d: -f1)
  if [ -n "$lgtm_kill_line" ] && [ -n "$reap_line" ] && [ "$lgtm_kill_line" -lt "$reap_line" ]; then
    echo "ok: the lgtm teardown precedes the socket reap"
  else
    echo "FAIL: lgtm teardown must precede the socket reap (teardown at ${lgtm_kill_line:-?}, reap at ${reap_line:-?})"; fail=1
  fi
  # The teardown must be in the destructive tail, not the interactive head:
  # it is a destructive act and belongs behind the [y/N] confirmation.
  confirm_line=$(grep -n 'Continue? \[y/N\]' "$default_nix" | head -1 | cut -d: -f1)
  if [ -n "$lgtm_kill_line" ] && [ -n "$confirm_line" ] && [ "$lgtm_kill_line" -gt "$confirm_line" ]; then
    echo "ok: the lgtm teardown is gated behind the confirmation prompt"
  else
    echo "FAIL: lgtm teardown must follow the confirm (teardown at ${lgtm_kill_line:-?}, confirm at ${confirm_line:-?})"; fail=1
  fi
  # The lgtm-run timer fires `*:0/10`, i.e. at 03:00:00 -- the same second the
  # nightly reset starts (verified: lgtm-run began 03:00:03.461, 113ms before
  # the teardown logged at 03:00:03.574). It dispatches FRESH nvims into the
  # lgtm session, so the window between the sweep and the teardown can acquire
  # new writers. Draining them serially first is what keeps max-concurrent == 1;
  # a log-only check would merely observe the burst it is meant to prevent.
  drain_line=$(grep -n 'draining .* writer' "$default_nix" | head -1 | cut -d: -f1 || true)
  if [ -n "$drain_line" ] && [ -n "$lgtm_kill_line" ] && [ "$drain_line" -lt "$lgtm_kill_line" ]; then
    echo "ok: late-arriving writers are drained serially before the teardown"
  else
    echo "FAIL: a serialized drain must precede the lgtm teardown (drain at ${drain_line:-?}, teardown at ${lgtm_kill_line:-?})"; fail=1
  fi
  # workstation-y3fq: the reset asserts its OWN invariant every night. The
  # external inotify watch that verified S0-S2b was a hand-started transient unit
  # that dies on reboot -- and worse, `inotifywait -m` goes DEAF when its watched
  # directory is replaced (verified: the process stays alive and healthy-looking,
  # so no Restart= and no liveness probe can catch it). A permanent daemon is
  # therefore an instrument that cannot be calibrated. Self-reporting can be
  # calibrated, because the walk already knows how many writers it exited: if it
  # exited some and the watcher saw nothing, the instrument is dead and must say
  # UNKNOWN loudly rather than report a clean max of 1.
  want_grep "the reset measures its own writer concurrency" 'max concurrent shada writers'
  want_grep "a dead instrument reports unknown, not clean"  'shada concurrency: unknown'
  want_grep "inotify is a declared dependency"              'inotify-tools'
  # The watcher has to be running BEFORE the first thing that can make an nvim
  # write, and must not stop until after the last one (the Step 3.4 teardown).
  wstart_line=$(grep -n 'shada_watch_start' "$default_nix" | head -1 | cut -d: -f1 || true)
  wstop_line=$(grep -n 'shada_watch_report' "$default_nix" | tail -1 | cut -d: -f1 || true)
  first_term_line2=$(grep -n 'kill -TERM "$w_pid"' "$default_nix" | head -1 | cut -d: -f1 || true)
  if [ -n "$wstart_line" ] && [ -n "$first_term_line2" ] && [ "$wstart_line" -lt "$first_term_line2" ]; then
    echo "ok: the watcher starts before the first nvim exit"
  else
    echo "FAIL: watcher must start before the walk (start at ${wstart_line:-?}, first TERM at ${first_term_line2:-?})"; fail=1
  fi
  if [ -n "$wstop_line" ] && [ -n "$lgtm_kill_line" ] && [ "$wstop_line" -gt "$lgtm_kill_line" ]; then
    echo "ok: the watcher is still running through the lgtm teardown"
  else
    echo "FAIL: watcher must outlast the teardown (report at ${wstop_line:-?}, teardown at ${lgtm_kill_line:-?})"; fail=1
  fi
  # The claim is "max concurrent == 1 across the WHOLE reset", so the measurement
  # has to cover the whole reset. It did not at first: the report closed right
  # after the walk, and on 2026-08-10 the retiring external watch caught a write
  # at 03:00:57 -- during the prune/restart steps, 53s past the report -- that the
  # in-band instrument could not see. A measurement that stops before the run does
  # cannot substantiate a claim about the run.
  restart_line2=$(grep -n 'sudo -n systemctl restart "$GOOSE_UNIT"' "$default_nix" | head -1 | cut -d: -f1 || true)
  if [ -n "$wstop_line" ] && [ -n "$restart_line2" ] && [ "$wstop_line" -gt "$restart_line2" ]; then
    echo "ok: the measurement window covers the goose restart too"
  else
    echo "FAIL: the report must outlast the goose restart (report at ${wstop_line:-?}, restart at ${restart_line2:-?})"; fail=1
  fi
  # It must start AFTER the re-exec dance, or a manual run started from a serve
  # cgroup loses its watcher to the pool restart mid-reset and under-reports.
  tail_line=$(grep -n '^    # ---- Destructive Tail Phase' "$default_nix" | head -1 | cut -d: -f1 || true)
  if [ -n "$wstart_line" ] && [ -n "$tail_line" ] && [ "$wstart_line" -gt "$tail_line" ]; then
    echo "ok: the watcher starts inside the destructive tail (survives the re-exec)"
  else
    echo "FAIL: watcher must start after the re-exec (start at ${wstart_line:-?}, tail at ${tail_line:-?})"; fail=1
  fi

  # Exact-match target: `lgtm-foo` is somebody else's session, not ours.
  if [ "$(grep -c "kill-session -t '=lgtm'" "$default_nix" || true)" -eq 1 ]; then
    echo "ok: exactly one exact-match lgtm kill-session"
  else
    echo "FAIL: expected exactly one \`kill-session -t '=lgtm'\`"; fail=1
  fi

  # Phase 3.5 (workstation-v03j.5): reset-workspace is the pruning owner (M1c)
  # for opencode-launch --worktree leftovers. It must sweep merged worktrees in
  # the mono root via `work --prune-merged`, guarded by command -v work, and it
  # must NOT abort the reset on failure (best-effort).
  want_grep "source prunes merged launch worktrees"     'work --prune-merged'
  want_grep "prune resets SIGPIPE disposition"          '( trap - PIPE; cd "$MONO_ROOT"'
  want_grep "prune targets the mono primary root"        '/projects/mono'
  want_grep "prune is guarded by command -v work"        'command -v work >/dev/null 2>&1 && [ -e "$MONO_ROOT/.git" ]'
  want_grep "prune failure is non-fatal to the reset"    'work --prune-merged failed (non-fatal)'
  # workstation-i0hi.6 (T5 soak): opencode-serve-pool restart removed; prune
  # runs before goose-serve restart.
  prune_line=$(grep -n 'work --prune-merged' "$default_nix" | head -1 | cut -d: -f1)
  goose_line=$(grep -n 'sudo -n systemctl restart "$GOOSE_UNIT"' "$default_nix" | head -1 | cut -d: -f1)
  if [ -n "$prune_line" ] && [ -n "$goose_line" ] && [ "$prune_line" -lt "$goose_line" ]; then
    echo "ok: worktree prune runs before goose restart"
  else
    echo "FAIL: prune must precede goose restart (prune at ${prune_line:-?}, goose at ${goose_line:-?})"; fail=1
  fi

  # workstation-mrfu: goose-serve is bounced with non-interactive sudo (the
  # destructive phase has stdin=/dev/null), and its failure is raised only
  # after the ShaDa report. honkd must never be restarted by the reset.
  want_grep "goose-serve is restarted"                   'sudo -n systemctl restart "$GOOSE_UNIT"'
  want_grep "goose restart skipped when unit absent"     '[ "$goose_load" != "loaded" ]'
  want_grep "goose health is polled with a bounded curl" 'curl -sf --max-time 3 "$GOOSE_STATUS_URL"'
  report_line=$(grep -n 'shada_watch_report "$nvim_exited"' "$default_nix" | head -1 | cut -d: -f1)
  raise_line=$(grep -n '\[ -z "$GOOSE_FAILED" \] || die' "$default_nix" | head -1 | cut -d: -f1)
  if grep -qF 'restart_pool_target "$POOL_SCOPE"' "$default_nix"; then
    echo "FAIL: opencode-serve-pool restart should be removed (workstation-i0hi.6)"; fail=1
  else
    echo "ok: opencode-serve-pool restart is removed"
  fi
  if [ -n "$raise_line" ] && [ -n "$report_line" ] && [ "$raise_line" -gt "$report_line" ]; then
    echo "ok: goose failure is raised after the ShaDa report"
  else
    echo "FAIL: goose failure must be raised after the ShaDa report (raise at ${raise_line:-?}, report at ${report_line:-?})"; fail=1
  fi
  if grep -qE 'systemctl --user (restart|stop|kill) honkd' "$default_nix"; then
    echo "FAIL: reset-workspace must not restart honkd"; fail=1
  else
    echo "ok: honkd is not restarted"
  fi
else
  echo "SKIP: source guards (default.nix not next to test)"
fi

[ "$fail" -eq 0 ] && { echo "ALL PASS"; exit 0; } || { echo "SOME TESTS FAILED"; exit 1; }
