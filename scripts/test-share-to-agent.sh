#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
HELPER="$ROOT/assets/scripts/share-to-agent.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

SECRET_PW="super-secret-password-987654321"
SECRET_TOTP_SEED="otpauth://totp/Example:user?secret=JBSWY3DPEHPK3PXP"

# Mock `op` CLI that records calls and stdin without ever needing 1Password
mkdir -p "$TMP/bin"
cat >"$TMP/bin/op" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
LOG="$MOCK_OP_LOG"
printf '%s\n' "$*" >>"$LOG"

case "${1:-} ${2:-}" in
  "item get")
    cat "$MOCK_OP_ITEM_JSON"
    ;;
  "item create")
    template_file=""
    shift 2
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --template)
          template_file="${2:-}"
          shift 2
          ;;
        --template=*)
          template_file="${1#--template=}"
          shift
          ;;
        *)
          shift
          ;;
      esac
    done
    if [ -z "$template_file" ] || [ ! -r "$template_file" ]; then
      echo "mock op item create: missing readable --template file" >&2
      exit 1
    fi
    cp "$template_file" "$MOCK_OP_CREATED_STDIN"
    printf '{"id":"new-item-id-42","title":"Example Login","vault":{"id":"v-agent","name":"Agent"}}\n'
    ;;
  "signout "*)
    exit 0
    ;;
  "signout")
    exit 0
    ;;
  *)
    echo "unexpected op call: $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$TMP/bin/op"

cat >"$TMP/item.json" <<EOF
{
  "id": "orig-id-1",
  "title": "Example Login",
  "version": 7,
  "vault": { "id": "v-personal", "name": "Personal" },
  "category": "LOGIN",
  "last_edited_by": "user-1",
  "created_at": "2026-01-01T00:00:00Z",
  "updated_at": "2026-06-01T00:00:00Z",
  "additional_information": "alice@example.com",
  "urls": [{ "primary": true, "href": "https://example.com/login" }],
  "fields": [
    { "id": "username", "type": "STRING", "purpose": "USERNAME", "label": "username", "value": "alice@example.com", "reference": "op://Personal/Example/username" },
    { "id": "password", "type": "CONCEALED", "purpose": "PASSWORD", "label": "password", "value": "$SECRET_PW", "password_details": { "strength": "FANTASTIC" }, "reference": "op://Personal/Example/password" },
    { "id": "totp", "type": "OTP", "label": "one-time password", "value": "$SECRET_TOTP_SEED", "totp": "123456" }
  ]
}
EOF

# 1. Normal copy: strips server/computed fields, preserves secrets in stdin to `op item create`,
#    never prints secrets to stdout/stderr, and signs out on exit.
: >"$TMP/op.log"
: >"$TMP/created.json"
out="$(PATH="$TMP/bin:$PATH" MOCK_OP_LOG="$TMP/op.log" MOCK_OP_ITEM_JSON="$TMP/item.json" MOCK_OP_CREATED_STDIN="$TMP/created.json" \
  bash "$HELPER" --vault Personal "Example Login" 2>&1)"
grep -q "copied 'Example Login' (LOGIN) from 'Personal' -> 'Agent' (id: new-item-id-42)" <<<"$out" || fail "unexpected copy output: $out"
if grep -qF "$SECRET_PW" <<<"$out"; then fail "secret password leaked to output"; fi
if grep -qF "JBSWY3DPEHPK3PXP" <<<"$out"; then fail "TOTP seed leaked to output"; fi
grep -q "^item get .*--account my\.1password\.com.*--reveal" "$TMP/op.log" || fail "op item get did not pass default --account and --reveal"
grep -q "^item create .*--account my\.1password\.com.*--template " "$TMP/op.log" || fail "op item create did not pass default --account and --template"
grep -q "^signout --account my\.1password\.com" "$TMP/op.log" || fail "op signout was not called with default --account"
jq -e 'has("id") | not' "$TMP/created.json" >/dev/null || fail ".id was not stripped"
jq -e 'has("vault") | not' "$TMP/created.json" >/dev/null || fail ".vault was not stripped"
jq -e 'has("version") | not' "$TMP/created.json" >/dev/null || fail ".version was not stripped"
jq -e '(.fields | map(has("totp") or has("reference") or has("password_details")) | any) | not' "$TMP/created.json" >/dev/null || fail "computed field keys not stripped"
jq -e --arg pw "$SECRET_PW" '.fields[] | select(.id=="password") | .value == $pw' "$TMP/created.json" >/dev/null || fail "password value not preserved in payload"
pass "copy strips metadata, preserves fields, prints no secrets, and signs out"

# 2. Dry-run: prints non-secret metadata only, does not call `op item create`, still signs out.
: >"$TMP/op.log"
: >"$TMP/created.json"
out="$(PATH="$TMP/bin:$PATH" MOCK_OP_LOG="$TMP/op.log" MOCK_OP_ITEM_JSON="$TMP/item.json" MOCK_OP_CREATED_STDIN="$TMP/created.json" \
  bash "$HELPER" --dry-run --vault Personal "Example Login" 2>&1)"
grep -q "dry-run" <<<"$out" || fail "dry-run output missing: $out"
if grep -qF "$SECRET_PW" <<<"$out"; then fail "secret leaked in dry-run"; fi
if grep -q "^item create" "$TMP/op.log"; then fail "dry-run invoked op item create"; fi
grep -q "^signout" "$TMP/op.log" || fail "op signout not called on dry-run"
pass "dry-run prints metadata only and skips item create"

# 3. Same-vault guard: refuses to duplicate when source vault == dest vault, still signs out.
: >"$TMP/op.log"
set +e
out="$(PATH="$TMP/bin:$PATH" MOCK_OP_LOG="$TMP/op.log" MOCK_OP_ITEM_JSON="$TMP/item.json" MOCK_OP_CREATED_STDIN="$TMP/created.json" \
  bash "$HELPER" --dest Personal "Example Login" 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "same-vault copy should have failed"
grep -q "already in vault 'Personal'" <<<"$out" || fail "missing same-vault error: $out"
grep -q "^signout" "$TMP/op.log" || fail "op signout not called on error exit"
pass "same-vault guard refuses duplication and signs out"

# 4. File attachment warning
jq '.files = [{"id":"f1","name":"cert.pem"}]' "$TMP/item.json" >"$TMP/item-files.json"
: >"$TMP/op.log"
out="$(PATH="$TMP/bin:$PATH" MOCK_OP_LOG="$TMP/op.log" MOCK_OP_ITEM_JSON="$TMP/item-files.json" MOCK_OP_CREATED_STDIN="$TMP/created.json" \
  bash "$HELPER" --vault Personal "Example Login" 2>&1)"
grep -q "1 file attachment(s)" <<<"$out" || fail "missing file attachment warning: $out"
jq -e 'has("files") | not' "$TMP/created.json" >/dev/null || fail ".files was not stripped"
pass "file attachment warning emitted and .files stripped"

# 5. --account override
: >"$TMP/op.log"
: >"$TMP/created.json"
out="$(PATH="$TMP/bin:$PATH" MOCK_OP_LOG="$TMP/op.log" MOCK_OP_ITEM_JSON="$TMP/item.json" MOCK_OP_CREATED_STDIN="$TMP/created.json" \
  bash "$HELPER" --account custom.1password.com --vault Personal "Example Login" 2>&1)"
grep -q "^item get .*--account custom\.1password\.com" "$TMP/op.log" || fail "op item get did not use overridden --account"
grep -q "^item create .*--account custom\.1password\.com" "$TMP/op.log" || fail "op item create did not use overridden --account"
grep -q "^signout --account custom\.1password\.com" "$TMP/op.log" || fail "op signout did not use overridden --account"
pass "--account override propagates to get, create, and signout"
