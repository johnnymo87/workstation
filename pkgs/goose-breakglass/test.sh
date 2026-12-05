#!/usr/bin/env bash
# Unit tests for pkgs/goose-breakglass (wired into flake.nix checks).
set -uo pipefail

BIN="${GOOSE_BREAKGLASS_BIN:?GOOSE_BREAKGLASS_BIN must be set}"

pass=0
fail=0
ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*" >&2; }
check() {
  local label="$1" expect="$2" got="$3"
  if [ "$expect" = "$got" ]; then ok; else bad "$label (expected '$expect', got '$got')"; fi
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Fake goose binaries that dump their invocation & env to stdout.
mk_fake_goose() {
  local dir="$1" tag="$2"
  mkdir -p "$dir/bin"
  cat > "$dir/bin/goose" <<EOF
#!$(command -v bash)
echo "TAG=$tag"
echo "ARGS=\$*"
echo "GOOSE_PATH_ROOT=\${GOOSE_PATH_ROOT:-<unset>}"
echo "GOOSE_PROVIDER=\${GOOSE_PROVIDER:-<unset>}"
echo "GOOSE_MODEL=\${GOOSE_MODEL:-<unset>}"
echo "GCP_VERTEX_HOST=\${GCP_VERTEX_HOST:-<unset>}"
echo "GCP_VERTEX_GEMINI_HOST=\${GCP_VERTEX_GEMINI_HOST:-<unset>}"
echo "ANTHROPIC_HOST=\${ANTHROPIC_HOST:-<unset>}"
echo "OPENCODE_DB=\${OPENCODE_DB:-<unset>}"
echo "GOOSE_DISABLE_KEYRING=\${GOOSE_DISABLE_KEYRING:-<unset>}"
echo "ANTHROPIC_API_KEY=\${ANTHROPIC_API_KEY:-<unset>}"
EOF
  chmod +x "$dir/bin/goose"
}

mk_fake_goose "$tmp/rec" "recovery"
mk_fake_goose "$tmp/cur" "current"
mk_fake_goose "$tmp/alt" "alt"
printf 'proj-test-123\n' > "$tmp/project"

# 1. Vertex mode prefers recovery link, strips inherited goose/proxy/opencode env, defaults to session
out="$(
  GOOSE_PROVIDER="anthropic" \
  GOOSE_MODEL="leaked-model" \
  ANTHROPIC_HOST="http://127.0.0.1:3457" \
  GCP_VERTEX_HOST="http://127.0.0.1:8789" \
  GCP_VERTEX_GEMINI_HOST="http://127.0.0.1:8080" \
  OPENCODE_DB="/tmp/should-be-stripped.db" \
  GOOSE_BREAKGLASS_HOST_MODE="vertex" \
  GOOSE_BREAKGLASS_RECOVERY_LINK="$tmp/rec" \
  GOOSE_BREAKGLASS_CURRENT_LINK="$tmp/cur" \
  GOOSE_BREAKGLASS_ROOT="$tmp/root1" \
  GOOSE_BREAKGLASS_PROJECT_FILE="$tmp/project" \
  "$BIN"
)"; rc=$?
check "vertex default exits 0" "0" "$rc"
grep -q '^TAG=recovery$' <<<"$out" && ok || bad "expected recovery binary ($out)"
grep -q '^ARGS=session$' <<<"$out" && ok || bad "expected default session arg ($out)"
grep -q "^GOOSE_PATH_ROOT=$tmp/root1\$" <<<"$out" && ok || bad "expected isolated root ($out)"
grep -q '^GOOSE_PROVIDER=<unset>$' <<<"$out" && ok || bad "GOOSE_PROVIDER leaked ($out)"
grep -q '^GOOSE_MODEL=<unset>$' <<<"$out" && ok || bad "GOOSE_MODEL leaked ($out)"
grep -q '^ANTHROPIC_HOST=<unset>$' <<<"$out" && ok || bad "ANTHROPIC_HOST leaked ($out)"
grep -q '^GCP_VERTEX_HOST=<unset>$' <<<"$out" && ok || bad "GCP_VERTEX_HOST leaked ($out)"
grep -q '^GCP_VERTEX_GEMINI_HOST=<unset>$' <<<"$out" && ok || bad "GCP_VERTEX_GEMINI_HOST leaked ($out)"
grep -q '^OPENCODE_DB=<unset>$' <<<"$out" && ok || bad "OPENCODE_DB leaked ($out)"
grep -q '^GOOSE_DISABLE_KEYRING=true$' <<<"$out" && ok || bad "GOOSE_DISABLE_KEYRING not set ($out)"
cfg1="$(cat "$tmp/root1/config/config.yaml")"
grep -q '^GOOSE_PROVIDER: gcp_vertex_ai$' <<<"$cfg1" && ok || bad "expected gcp_vertex_ai ($cfg1)"
grep -q '^GOOSE_MODEL: gemini-4-neon$' <<<"$cfg1" && ok || bad "expected gemini-4-neon default ($cfg1)"
grep -q '^GCP_PROJECT_ID: proj-test-123$' <<<"$cfg1" && ok || bad "expected proj-test-123 ($cfg1)"

# 2. Falls back to current link when recovery is missing, honours --model and passthrough args
out="$(
  GOOSE_BREAKGLASS_HOST_MODE="vertex" \
  GOOSE_BREAKGLASS_RECOVERY_LINK="$tmp/missing" \
  GOOSE_BREAKGLASS_CURRENT_LINK="$tmp/cur" \
  GOOSE_BREAKGLASS_ROOT="$tmp/root2" \
  GOOSE_BREAKGLASS_PROJECT_FILE="$tmp/project" \
  "$BIN" --model claude-sonnet-5-5 run --no-session -t hi 2>/dev/null
)"; rc=$?
check "fallback to current exits 0" "0" "$rc"
grep -q '^TAG=current$' <<<"$out" && ok || bad "expected current fallback ($out)"
grep -q '^ARGS=run --no-session -t hi$' <<<"$out" && ok || bad "expected passthrough args ($out)"
cfg2="$(cat "$tmp/root2/config/config.yaml")"
grep -q '^GOOSE_MODEL: claude-sonnet-5-5$' <<<"$cfg2" && ok || bad "expected model override ($cfg2)"

# 3. --bin override works and rejects non-executable path
out="$(
  GOOSE_BREAKGLASS_HOST_MODE="vertex" \
  GOOSE_BREAKGLASS_RECOVERY_LINK="$tmp/rec" \
  GOOSE_BREAKGLASS_ROOT="$tmp/root3" \
  GOOSE_BREAKGLASS_PROJECT_FILE="$tmp/project" \
  "$BIN" --bin "$tmp/alt/bin/goose"
)"; rc=$?
check "--bin override exits 0" "0" "$rc"
grep -q '^TAG=alt$' <<<"$out" && ok || bad "expected alt binary ($out)"

out="$(
  GOOSE_BREAKGLASS_HOST_MODE="vertex" \
  GOOSE_BREAKGLASS_PROJECT_FILE="$tmp/project" \
  "$BIN" --bin "$tmp/does-not-exist" 2>&1
)"; rc=$?
check "--bin missing exits 2" "2" "$rc"

# 4. Fails closed when Vertex project ID is unavailable
out="$(
  GOOGLE_CLOUD_PROJECT="" \
  GOOSE_BREAKGLASS_HOST_MODE="vertex" \
  GOOSE_BREAKGLASS_RECOVERY_LINK="$tmp/rec" \
  GOOSE_BREAKGLASS_ROOT="$tmp/root4" \
  GOOSE_BREAKGLASS_PROJECT_FILE="$tmp/no-project" \
  "$BIN" 2>&1
)"; rc=$?
check "missing project exits 1" "1" "$rc"

# 5. Devbox mode writes anthropic config via cfp-shaper and strips inherited GOOSE_MODEL
out="$(
  GOOSE_MODEL="leaked-model" \
  GOOSE_BREAKGLASS_HOST_MODE="devbox" \
  GOOSE_BREAKGLASS_RECOVERY_LINK="$tmp/rec" \
  GOOSE_BREAKGLASS_ROOT="$tmp/root5" \
  "$BIN"
)"; rc=$?
check "devbox default exits 0" "0" "$rc"
grep -q '^GOOSE_MODEL=<unset>$' <<<"$out" && ok || bad "GOOSE_MODEL leaked in devbox ($out)"
grep -q '^ANTHROPIC_API_KEY=teamclaude-managed$' <<<"$out" && ok || bad "expected teamclaude-managed ($out)"
cfg5="$(cat "$tmp/root5/config/config.yaml")"
grep -q '^ANTHROPIC_HOST: http://127.0.0.1:3457$' <<<"$cfg5" && ok || bad "expected cfp-shaper host ($cfg5)"

echo "goose-breakglass: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
