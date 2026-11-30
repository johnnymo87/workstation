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
#   After a successful sync it opens the store once more (bd count), because
#   sync's pull has no schema check (see "Schema" below).
# Alerts go through opencode-drift-alert (pigeon /alert, deduped, backoff),
# one signature per repo and kind, so a flapping repo does not re-page:
#   schema   -> at once: local bd and the DB/remote are at different schemas
#   rc2/rc4  -> at once: a merge conflict or a stuck working set; no later run
#               fixes it, an operator must
#   transient-> exit 1 or 3 for BEADS_SYNC_ALERT_AFTER runs in a row (~2h)
#   paused   -> a pause file older than BEADS_SYNC_PAUSE_STALE_MIN (24h)
#   success  -> logs bd's JSON result, clears the repo's failure count and
#               alert state
#
# Schema (read before a bd upgrade): BD_SMART_GATE=0 means this job never
# MIGRATES anything; a local DB behind its binary is refused. But bd sync's
# pull does not check the remote's schema. If another host's newer bd has
# already migrated the remote, this host's job merges those commits and the
# next open of the store fails "schema version mismatch". This host then has
# no working bd until its bd is upgraded; nothing is corrupted, because old
# bd refuses the newer store. The post-sync open turns that into an immediate
# "schema" alert. beads bumps are deliberate cutovers (not auto-merged,
# workstation#984): touch $STATE_DIR/paused on EVERY host before the first
# migration and remove it after the last host is on the new bd (see the
# migrating-beads-schema skill).
#
# Other safety:
#   - Pause everything: touch "$STATE_DIR/paused". Pause one repo: touch
#     <repo>/.beads/sync-paused. A repo carrying the cutover guard
#     (.beads/.env with BD_SMART_GATE=0) is skipped too. bd itself loads
#     .beads/.env, so a clone that puts BD_ALLOW_REMOTE_MIGRATE=1 there (a
#     designated migrator) WOULD be migrated by this job; don't leave it there.
#   - Never adopts a git-derived remote for a local-only DB
#     (BD_NO_REMOTE_ADOPT=1); git credentials are never prompted for, so a
#     git+https remote fails instead of hanging on a terminal or Keychain.
#   - Last-write-wins: bd's pull settles concurrent edits of the same issue
#     cell (e.g. two hosts appending notes between runs) by keeping the later
#     one, exactly as a manual bd dolt pull does. Running every 15 min keeps
#     that window small; the logged JSON is the trail.
#   - Never exits non-zero because one repo failed; the alert is the signal.
set -u

BD="${BEADS_SYNC_BD:-bd}"
ALERT="${BEADS_SYNC_ALERT:-}"
STATE_DIR="${BEADS_SYNC_STATE_DIR:-$HOME/.local/state/beads-sync}"
ROOTS="${BEADS_SYNC_ROOTS:-$HOME/projects}"
TIMEOUT="${BEADS_SYNC_TIMEOUT:-180}"
PAUSE_STALE_MIN="${BEADS_SYNC_PAUSE_STALE_MIN:-1440}"
ALERT_AFTER="${BEADS_SYNC_ALERT_AFTER:-8}"
HOST="${BEADS_SYNC_HOST:-$(uname -n 2>/dev/null | cut -d. -f1)}"

export BD_SMART_GATE=0
export BD_NO_REMOTE_ADOPT=1   # never publish a local-only DB to a git-derived remote
export GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=

mkdir -p "$STATE_DIR"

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

alert() { # alert <name> <signature-suffix> <message>
  if [ -n "$ALERT" ]; then
    "$ALERT" "$STATE_DIR/$1.alert" "$1:$2" "$3" 900 14400
  else
    echo "beads-sync: ALERT (no alert helper configured): $3"
  fi
}

# A pause that is forgotten recreates the silent drift this job exists to stop.
stale_pause() { # stale_pause <name> <pause-file>
  if [ -n "$(find "$2" -maxdepth 0 -mmin +"$PAUSE_STALE_MIN" 2>/dev/null)" ]; then
    alert "$1" paused "beads-sync on $HOST: $1 has been paused for over $((PAUSE_STALE_MIN / 60))h ($2), so it is not syncing with its Dolt remote and nothing else will notice it drifting. Remove the file when the reason for the pause is over."
  fi
}

SCHEMA_RE='schema version mismatch|binary knows up to|pending schema migration|refusing to (auto-apply|migrate)|adopt it instead'

ok=0; failed=0; skipped=0
if [ -e "$STATE_DIR/paused" ]; then
  echo "beads-sync: paused ($STATE_DIR/paused exists); nothing synced"
  stale_pause all-repos "$STATE_DIR/paused"
  exit 0
fi

for root in $ROOTS; do
  for beads in "$root"/*/.beads; do
    [ -d "$beads/embeddeddolt" ] || continue
    repo_dir="${beads%/.beads}"
    name="$(basename "$repo_dir")"
    has_remote "$repo_dir" || continue
    if [ -e "$beads/sync-paused" ]; then
      echo "beads-sync: $name skipped (paused)"; skipped=$((skipped + 1))
      stale_pause "$name" "$beads/sync-paused"; continue
    fi
    if grep -Eq '^(export )?BD_SMART_GATE=["'"'"']?0' "$beads/.env" 2>/dev/null; then
      echo "beads-sync: $name skipped (cutover guard in .beads/.env)"; skipped=$((skipped + 1))
      stale_pause "$name" "$beads/.env"; continue
    fi

    out="$(cd "$repo_dir" && timeout "$TIMEOUT" "$BD" sync --json 2>&1)"
    rc=$?
    [ "$rc" -eq 124 ] && rc=3
    one_line="$(printf '%s' "$out" | tr '\n' ' ' | tail -c 400)"

    # bd sync's pull has no schema check: a remote already migrated by a newer
    # bd merges in, and only the NEXT open of the store fails. Open it now, so
    # that this host finds out on this run rather than an agent mid-turn.
    if [ "$rc" -eq 0 ]; then
      post="$(cd "$repo_dir" && timeout "$TIMEOUT" "$BD" count 2>&1)"
      if grep -Eq "$SCHEMA_RE" <<<"$post"; then
        rc=1; one_line="after sync: $(printf '%s' "$post" | tr '\n' ' ' | tail -c 300)"
      fi
    fi

    fails_file="$STATE_DIR/$name.fails"
    if [ "$rc" -eq 0 ]; then
      ok=$((ok + 1))
      echo "beads-sync: $name ok $one_line"
      rm -f "$fails_file" "$STATE_DIR/$name.alert"
      continue
    fi

    failed=$((failed + 1))
    n=0
    [ -f "$fails_file" ] && read -r n < "$fails_file"
    case "$n" in ""|*[!0-9]*) n=0 ;; esac
    n=$((n + 1))
    echo "$n" > "$fails_file"
    echo "beads-sync: $name FAILED rc=$rc (#$n in a row): $one_line"

    if grep -Eq "$SCHEMA_RE" <<<"$one_line"; then
      alert "$name" schema "beads-sync on $HOST: $name's beads database and this host's bd are at different schema versions, so bd cannot use or sync it (bd sync exit $rc). Usually this means another host upgraded bd and migrated the remote: upgrade bd here (home-manager switch / home-switch), or follow the migrating-beads-schema skill. Never run bd migrate on a hunch. Last output: $one_line"
    elif [ "$rc" -eq 2 ] || [ "$rc" -eq 4 ]; then
      alert "$name" "rc$rc" "beads-sync on $HOST: $name's beads database cannot sync with its Dolt remote (bd sync exit $rc: $(meaning "$rc")). No later run will fix this; an operator must. This host's copy and the remote drift apart until then. Last output: $one_line. Check: cd $repo_dir && bd sync. Pause: touch $beads/sync-paused."
    elif [ "$n" -ge "$ALERT_AFTER" ]; then
      alert "$name" transient "beads-sync on $HOST: $name's beads database has failed to sync with its Dolt remote $n runs in a row (latest bd sync exit $rc: $(meaning "$rc")). This host's copy and the remote drift apart until it is fixed. Last output: $one_line. Check: cd $repo_dir && bd sync. Pause: touch $beads/sync-paused."
    fi
  done
done

echo "beads-sync: ok=$ok failed=$failed skipped=$skipped"
exit 0
