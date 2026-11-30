#!/usr/bin/env bash
# Tests for beads-sync.sh, using a fake bd and a fake alert helper.
# Usage: BEADS_SYNC_BIN=<path to beads-sync> bash test.sh
set -u
BIN="${BEADS_SYNC_BIN:-$(dirname "$0")/beads-sync.sh}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
check() { if eval "$2"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1"; fi; }

mkrepo() { # mkrepo <name> <with-remote:0|1>
  local d="$T/root/$1/.beads/embeddeddolt/db/.dolt"; mkdir -p "$d"
  if [ "$2" = 1 ]; then
    echo '{"remotes":{"origin":{"url":"https://doltremoteapi.dolthub.com/x/'"$1"'"}}}' > "$d/repo_state.json"
  else
    echo '{"remotes":{},"backups":{"backup_export":{"url":"file:///x/.beads/backup"}}}' > "$d/repo_state.json"
  fi
}
mkrepo good 1; mkrepo conflict 1; mkrepo flaky 1; mkrepo localonly 0; mkrepo paused 1; mkrepo guarded 1; mkrepo drifted 1; mkrepo stale 1
touch "$T/root/paused/.beads/sync-paused"
printf 'export BD_SMART_GATE="0"\n' > "$T/root/guarded/.beads/.env"
touch "$T/root/stale/.beads/sync-paused"; touch -d '2 days ago' "$T/root/stale/.beads/sync-paused"
mkdir -p "$T/root/legacy/.beads"   # no embeddeddolt: ignored

{ echo "#!$BASH"; cat <<'EOF'
name="$(basename "$PWD")"
echo "$name gate=$BD_SMART_GATE prompt=$GIT_TERMINAL_PROMPT adopt=$BD_NO_REMOTE_ADOPT args=$*" >> "$FAKE_LOG"
if [ "$1" = count ]; then
  [ "$name" = drifted ] && { echo 'schema version mismatch: database is at v70, binary knows up to v66'; exit 1; }
  echo 3; exit 0
fi
case "$name" in
  good) echo '{"status":"ok","pulled":true}'; exit 0 ;;
  drifted) echo '{"status":"ok"}'; exit 0 ;;
  conflict) echo 'merge conflict in issues'; exit 2 ;;
  flaky) [ -e "$FAKE_FLAKY_OK" ] && exit 0; echo 'transport error'; exit 1 ;;
  *) echo "unexpected repo $name"; exit 9 ;;
esac
EOF
} > "$T/bd"
{ echo "#!$BASH"; cat <<'EOF'
echo "$1|$2|$3|$4|$5" >> "$FAKE_ALERTS"
EOF
} > "$T/alert"
chmod +x "$T/bd" "$T/alert"

export FAKE_LOG="$T/bd.log" FAKE_ALERTS="$T/alerts" FAKE_FLAKY_OK="$T/flaky-ok"
run() {
  BEADS_SYNC_BD="$T/bd" BEADS_SYNC_ALERT="$T/alert" BEADS_SYNC_STATE_DIR="$T/state" \
  BEADS_SYNC_ROOTS="$T/root" BEADS_SYNC_ALERT_AFTER=3 BEADS_SYNC_HOST=testhost \
  BEADS_SYNC_TIMEOUT=10 bash "$BIN" > "$T/out" 2>&1
}

run; rc=$?
check "exit 0 even with failures" '[ "$rc" -eq 0 ]'
check "good synced" 'grep -q "^good .*args=sync --json" "$T/bd.log"'
check "store reopened after sync" 'grep -q "^good .*args=count" "$T/bd.log"'
check "success logs bd json" 'grep -q "good ok .*\"pulled\":true" "$T/out"'
check "smart gate off for bd" 'grep -q "^good gate=0 " "$T/bd.log"'
check "git prompts off for bd" 'grep -q "^good gate=0 prompt=0 " "$T/bd.log"'
check "remote adoption off for bd" 'grep -q "^good .* adopt=1 " "$T/bd.log"'
check "local-only repo not synced" '! grep -q "^localonly" "$T/bd.log"'
check "paused repo not synced" '! grep -q "^paused " "$T/bd.log"'
check "guarded repo not synced" '! grep -q "^guarded " "$T/bd.log"'
check "legacy dir ignored" '! grep -q "^legacy" "$T/bd.log"'
check "conflict alerts at once" 'grep -q "conflict.alert|conflict:rc2|.*bd sync exit 2" "$T/alerts"'
check "schema skew after sync alerts at once" 'grep -q "drifted.alert|drifted:schema|.*different schema versions" "$T/alerts"'
check "stale pause alerts" 'grep -q "stale.alert|stale:paused|.*paused for over 24h" "$T/alerts"'
check "fresh pause does not alert" '! grep -q "|paused:paused|" "$T/alerts"'
check "alert names host" 'grep -q "beads-sync on testhost" "$T/alerts"'
check "alert uses backoff 900/14400" 'grep -q "|900|14400$" "$T/alerts"'
check "flaky not alerted on first failure" '! grep -q "flaky" "$T/alerts"'
check "summary line" 'grep -q "ok=1 failed=3 skipped=3" "$T/out"'

run; run
check "flaky alerts after 3 in a row" 'grep -q "flaky.alert|flaky:transient|.*3 runs in a row" "$T/alerts"'
check "fail count recorded" '[ "$(cat "$T/state/flaky.fails")" = 3 ]'

touch "$FAKE_FLAKY_OK"; run
check "success clears fail count" '[ ! -e "$T/state/flaky.fails" ]'

: > "$T/bd.log"; touch "$T/state/paused"; run
check "global pause runs nothing" '[ ! -s "$T/bd.log" ]'
check "global pause says so" 'grep -q "paused" "$T/out"'
rm "$T/state/paused"

{ echo "#!$BASH"; cat <<'EOF'
sleep 5
EOF
} > "$T/bd"
chmod +x "$T/bd"; rm -rf "$T/state"; : > "$T/alerts"
BEADS_SYNC_BD="$T/bd" BEADS_SYNC_ALERT="$T/alert" BEADS_SYNC_STATE_DIR="$T/state" \
  BEADS_SYNC_ROOTS="$T/root" BEADS_SYNC_ALERT_AFTER=1 BEADS_SYNC_TIMEOUT=1 bash "$BIN" > "$T/out" 2>&1
check "timeout counts as transient" 'grep -q "good:transient|.*exit 3" "$T/alerts"'

echo "beads-sync: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
