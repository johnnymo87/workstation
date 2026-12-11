#!/usr/bin/env bash
# Integration and unit test runner for oc-session-list (goose-only standalone CLI).
# Run: bash pkgs/oc-session-list/test.sh
set -o errexit -o nounset -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$REPO_ROOT"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

if [ -n "${OC_SESSION_LIST_BIN:-}" ]; then
  BIN="$OC_SESSION_LIST_BIN"
  echo "== 1-2. SKIPPED -- testing caller-supplied binary: $BIN =="
  [ -x "$BIN" ] || fail "OC_SESSION_LIST_BIN=$BIN is not executable"
else
  echo "== 1. Running bun unit tests =="
  bun test pkgs/oc-session-list/test/oc-session-list-goose.spec.ts || fail "unit tests failed"
  pass "unit tests passed"

  echo "== 2. Building nix derivation .#oc-session-list =="
  OUT_PATH="$(nix build .#oc-session-list --no-link --print-out-paths)" || fail "nix build failed"
  BIN="$OUT_PATH/bin/oc-session-list"
  [ -x "$BIN" ] || fail "binary $BIN not found or not executable"
  pass "built derivation at $OUT_PATH"
fi

echo "== 3. Testing --help output =="
HELP_OUT="$("$BIN" --help)" || fail "--help exited non-zero"
grep -q "Usage: oc-session-list" <<<"$HELP_OUT" || fail "--help missing usage text"
pass "--help works"

echo "== 4. Testing binary against fake honk + fixture routing DB =="
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fake_honk() { # fake_honk <path> <bash body>
  printf '#!%s\n%s\n' "$(command -v bash)" "$2" >"$1"
  chmod +x "$1"
}

ROUTING_DB="$TMP_DIR/pigeon-daemon.db"
bun -e '
import { Database } from "bun:sqlite";
const db = new Database("'"$ROUTING_DB"'");
db.exec(`
  CREATE TABLE sessions (
    session_id TEXT PRIMARY KEY,
    backend_kind TEXT,
    backend_session_id TEXT,
    updated_at INTEGER NOT NULL
  );
  CREATE TABLE session_events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id TEXT NOT NULL,
    notification_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    sent_at INTEGER NOT NULL
  );
  CREATE TABLE session_reads (
    session_id TEXT PRIMARY KEY,
    last_read_id INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
  );
  INSERT INTO sessions VALUES ("gse_live_1", "goose-acp", "20261211_1", 100);
  INSERT INTO session_events VALUES (1, "gse_live_1", "n1", "stop", 100);
  INSERT INTO session_events VALUES (2, "gse_live_1", "n2", "stop", 200);
  INSERT INTO session_reads VALUES ("gse_live_1", 1, 150);
`);
db.close();
'

LIVE_DIR="$TMP_DIR/live-project"
mkdir -p "$LIVE_DIR"

fake_honk "$TMP_DIR/honk-live" "cat <<'JSON'
[
  {\"sessionId\":\"20261211_1\",\"title\":\"Active chat\",\"cwd\":\"$LIVE_DIR\",\"held\":true,\"running\":true,\"updatedAt\":\"2026-12-11T19:00:00Z\",\"lastMessageAt\":\"2026-12-11T19:00:00Z\",\"archivedAt\":null,\"sessionType\":\"acp\",\"hasRecipe\":false,\"pendingRequests\":0,\"lastError\":null},
  {\"sessionId\":\"20261211_2\",\"title\":\"Errored chat\",\"cwd\":\"$LIVE_DIR\",\"held\":false,\"running\":false,\"updatedAt\":\"2026-12-11T18:00:00Z\",\"lastMessageAt\":\"2026-12-11T18:00:00Z\",\"archivedAt\":null,\"sessionType\":\"acp\",\"hasRecipe\":false,\"pendingRequests\":0,\"lastError\":{\"kind\":\"provider\",\"message\":\"500\",\"at\":1797012000}},
  {\"sessionId\":\"20261211_3\",\"title\":\"Lane recipe\",\"cwd\":\"$LIVE_DIR\",\"held\":false,\"running\":false,\"updatedAt\":\"2026-12-11T18:30:00Z\",\"lastMessageAt\":\"2026-12-11T18:30:00Z\",\"archivedAt\":null,\"sessionType\":\"acp\",\"hasRecipe\":true,\"pendingRequests\":0,\"lastError\":null},
  {\"sessionId\":\"20261211_4\",\"title\":\"Gone dir\",\"cwd\":\"$TMP_DIR/missing\",\"held\":false,\"running\":false,\"updatedAt\":\"2026-12-11T18:45:00Z\",\"lastMessageAt\":\"2026-12-11T18:45:00Z\",\"archivedAt\":null,\"sessionType\":\"acp\",\"hasRecipe\":false,\"pendingRequests\":1,\"lastError\":null},
  {\"sessionId\":\"20261211_5\",\"title\":\"Archived chat\",\"cwd\":\"$LIVE_DIR\",\"held\":false,\"running\":false,\"updatedAt\":\"2026-12-11T19:05:00Z\",\"lastMessageAt\":\"2026-12-11T19:05:00Z\",\"archivedAt\":\"2026-12-11T19:06:00Z\",\"sessionType\":\"acp\",\"hasRecipe\":false,\"pendingRequests\":0,\"lastError\":null}
]
JSON"

export OC_SESSION_LIST_HONK="$TMP_DIR/honk-live"

FOLD_OUT="$("$BIN" --with-state --fold --limit 10 --routing-db "$ROUTING_DB" 2>"$TMP_DIR/fold.err")" \
  || fail "oc-session-list --with-state --fold failed"
[ ! -s "$TMP_DIR/fold.err" ] || fail "unexpected stderr on healthy run: $(cat "$TMP_DIR/fold.err")"

bun -e '
const rows = JSON.parse(process.argv[1]);
if (rows.length !== 4) { console.error("expected 4 live rows, got", rows.length); process.exit(1); }
// Errored chat is attention=true so it must sort first despite older timestamp.
if (rows[0].id !== "goose:20261211_2" || rows[0].effective_state !== "error" || rows[0].attention !== true) {
  console.error("row[0] mismatch:", rows[0]); process.exit(1);
}
const active = rows.find((r) => r.id === "goose:20261211_1");
if (!active || active.effective_state !== "working" || active.unread !== 1 || active.unread_state !== "counted" || active.pigeon_session_id !== "gse_live_1") {
  console.error("active row mismatch:", active); process.exit(1);
}
const recipe = rows.find((r) => r.id === "goose:20261211_3");
if (!recipe || recipe.automated !== true || recipe.origin !== "goose-recipe") {
  console.error("recipe row mismatch:", recipe); process.exit(1);
}
const gone = rows.find((r) => r.id === "goose:20261211_4");
if (!gone || gone.dir_missing !== true || gone.effective_state !== "blocked" || gone.attention !== false) {
  console.error("gone-dir row mismatch:", gone); process.exit(1);
}
if (rows.some((r) => r.id === "goose:20261211_5")) {
  console.error("archived row leaked"); process.exit(1);
}
' "$FOLD_OUT" || fail "browse --fold assertions failed"
pass "--with-state --fold lists goose sessions with unread, recipe, and dir_missing"

IDS_OUT="$("$BIN" --with-state --fold --ids goose:20261211_3,ses_legacy --routing-db "$ROUTING_DB" 2>"$TMP_DIR/ids.err")" \
  || fail "oc-session-list --ids failed"
bun -e '
const rows = JSON.parse(process.argv[1]);
if (rows.length !== 1 || rows[0].id !== "goose:20261211_3" || rows[0].matched_ids?.[0] !== "goose:20261211_3") {
  console.error("ids mismatch:", rows); process.exit(1);
}
' "$IDS_OUT" || fail "--ids assertions failed"
pass "--ids resolves explicit goose:<id> rows and drops non-goose ids"

EMPTY_IDS_OUT="$("$BIN" --with-state --fold --ids= --routing-db "$ROUTING_DB" 2>/dev/null)" \
  || fail "oc-session-list --ids= failed"
[ "$(tr -d ' \n' <<<"$EMPTY_IDS_OUT")" = "[]" ] || fail "--ids= must return []"
pass "--ids= returns empty array"

# Failing honk must warn on stderr and still exit 0 with [].
fake_honk "$TMP_DIR/honk-fail" "echo 'honkd down' >&2; exit 1"
export OC_SESSION_LIST_HONK="$TMP_DIR/honk-fail"
FAIL_OUT="$("$BIN" --with-state --fold --routing-db "$ROUTING_DB" 2>"$TMP_DIR/fail.err")" \
  || fail "a failing honk must not fail oc-session-list"
[ "$(tr -d ' \n' <<<"$FAIL_OUT")" = "[]" ] || fail "failing honk must return []"
grep -q "honkd down" "$TMP_DIR/fail.err" || fail "failing honk must warn on stderr"
pass "failing honk degrades cleanly with stderr warning"

echo "ALL PASS (oc-session-list)"
