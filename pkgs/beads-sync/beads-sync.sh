#!/usr/bin/env bash
# beads-sync: keep every remote-backed beads database on this host in sync with
# its Dolt remote, and say so LOUDLY when one cannot sync.
#
# Why (bead eng-agent-platform-sdl.94): nothing synced beads automatically.
# dolt.auto-push is opt-in upstream, nothing pulls, and pushing relied on each
# agent remembering `bd dolt push`. Clones therefore drifted for days without
# anyone noticing: cloudbox's workstation clone held 22 unpushed commits
# (2026-11-25..27) while devbox pushed 65 more, and devbox's own clone had
# diverged 49 vs 206 with pushes being rejected (2026-11-27). Each divergence
# then had to be merged by hand, and one merge lost note text.
#
# What a run does, for each <root>/*/.beads/embeddeddolt with a Dolt remote:
#   bd sync --json  (pull; positive conflict check; recompute is_blocked; push
#                    with bounded retry). Its exit codes:
#     0 synced | 1 error (transport/auth/storage/schema) | 2 merge conflict,
#     halted | 3 retries exhausted (transient) | 4 stuck dirty working set
#   A run killed by the timeout counts as 3 (transient).
# Alerts go through opencode-drift-alert (pigeon /alert, deduped, backoff):
#   2 or 4 -> at once (an operator must act; no later run will fix it)
#   1 or 3 -> once it has failed BEADS_SYNC_ALERT_AFTER runs in a row
#   0      -> clears the repo's failure count and alert state
#
# Safety:
#   - BD_SMART_GATE=0: this job can never migrate a schema. During a bd upgrade
#     a remote at a newer schema makes sync fail (exit 1), which alerts if it
#     persists; it never auto-migrates (see the migrating-beads-schema skill).
#   - Pause everything: touch "$STATE_DIR/paused". Pause one repo: touch
#     <repo>/.beads/sync-paused. A repo carrying the cutover guard
#     (.beads/.env with BD_SMART_GATE=0) is skipped too.
#   - Git credentials are never prompted for: a git+https remote fails instead
#     of hanging on a terminal or Keychain prompt.
#   - Never exits non-zero because one repo failed; the alert is the signal.
set -u

BD="${BEADS_SYNC_BD:-bd}"
ALERT="${BEADS_SYNC_ALERT:-}"
STATE_DIR="${BEADS_SYNC_STATE_DIR:-$HOME/.local/state/beads-sync}"
ROOTS="${BEADS_SYNC_ROOTS:-$HOME/projects}"
TIMEOUT="${BEADS_SYNC_TIMEOUT:-300}"
ALERT_AFTER="${BEADS_SYNC_ALERT_AFTER:-8}"
HOST="${BEADS_SYNC_HOST:-$(uname -n 2>/dev/null | cut -d. -f1)}"

export BD_SMART_GATE=0
export BD_NO_REMOTE_ADOPT=1   # never publish a local-only DB to a git-derived remote
export GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=

mkdir -p "$STATE_DIR"

if [ -e "$STATE_DIR/paused" ]; then
  echo "beads-sync: paused ($STATE_DIR/paused exists); nothing done"
  exit 0
fi

has_remote() {
  # True when any Dolt database under .beads/embeddeddolt has a remote.
  local f
  for f in "$1"/.beads/embeddeddolt/*/.dolt/repo_state.json; do
    [ -f "$f" ] || continue
    # Only .remotes counts; .backups (bd's file:// backup_export) is not a remote.
    if [ "$(jq -r '(.remotes // {}) | length' "$f" 2>/dev/null)" != "0" ] \
      && [ -n "$(jq -r '(.remotes // {}) | length' "$f" 2>/dev/null)" ]; then return 0; fi
  done
  return 1
}

meaning() {
  case "$1" in
    1) echo "error (transport, auth, storage or schema)" ;;
    2) echo "merge conflict: halted, nothing pushed, resolve by hand" ;;
    3) echo "retries exhausted or timed out (transient)" ;;
    4) echo "dirty working set stuck: nothing will publish until an operator clears it" ;;
    *) echo "unexpected exit $1" ;;
  esac
}

ok=0; failed=0; skipped=0
for root in $ROOTS; do
  for beads in "$root"/*/.beads; do
    [ -d "$beads/embeddeddolt" ] || continue
    repo_dir="${beads%/.beads}"
    name="$(basename "$repo_dir")"
    has_remote "$repo_dir" || continue
    if [ -e "$beads/sync-paused" ] || grep -qx 'BD_SMART_GATE=0' "$beads/.env" 2>/dev/null; then
      echo "beads-sync: $name skipped (paused)"; skipped=$((skipped + 1)); continue
    fi

    out="$(cd "$repo_dir" && timeout "$TIMEOUT" "$BD" sync --json 2>&1)"
    rc=$?
    [ "$rc" -eq 124 ] && rc=3

    fails_file="$STATE_DIR/$name.fails"
    alert_file="$STATE_DIR/$name.alert"
    if [ "$rc" -eq 0 ]; then
      ok=$((ok + 1))
      rm -f "$fails_file" "$alert_file"
      continue
    fi

    failed=$((failed + 1))
    n=0
    [ -f "$fails_file" ] && read -r n < "$fails_file"
    case "$n" in ""|*[!0-9]*) n=0 ;; esac
    n=$((n + 1))
    echo "$n" > "$fails_file"
    tail_out="$(printf '%s' "$out" | tr '\n' ' ' | tail -c 400)"
    echo "beads-sync: $name FAILED rc=$rc (#$n in a row): $tail_out"

    if [ "$rc" -eq 2 ] || [ "$rc" -eq 4 ] || [ "$n" -ge "$ALERT_AFTER" ]; then
      msg="beads-sync on $HOST: $name's beads database cannot sync with its Dolt remote (bd sync exit $rc: $(meaning "$rc"); $n failed run(s) in a row). This host's copy and the remote are drifting apart until it is fixed. Last output: $tail_out. Check: cd $repo_dir && bd sync. Pause: touch $beads/sync-paused."
      if [ -n "$ALERT" ]; then
        "$ALERT" "$alert_file" "$name:rc$rc" "$msg" 900 14400
      else
        echo "beads-sync: ALERT (no alert helper configured): $msg"
      fi
    fi
  done
done

echo "beads-sync: ok=$ok failed=$failed skipped=$skipped"
exit 0
