#!/usr/bin/env bash
# Unit tests for pkgs/claude-breakglass (wired into flake.nix checks).
set -uo pipefail

BIN="${CLAUDE_BREAKGLASS_BIN:?CLAUDE_BREAKGLASS_BIN must be set}"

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

cat > "$tmp/fake-claude" <<EOF
#!$(command -v bash)
echo "ARGS=\$*"
echo "CLAUDE_CODE_USE_VERTEX=\${CLAUDE_CODE_USE_VERTEX:-<unset>}"
echo "ANTHROPIC_VERTEX_PROJECT_ID=\${ANTHROPIC_VERTEX_PROJECT_ID:-<unset>}"
echo "CLOUD_ML_REGION=\${CLOUD_ML_REGION:-<unset>}"
echo "ANTHROPIC_MODEL=\${ANTHROPIC_MODEL:-<unset>}"
echo "ANTHROPIC_DEFAULT_OPUS_MODEL=\${ANTHROPIC_DEFAULT_OPUS_MODEL:-<unset>}"
echo "ANTHROPIC_DEFAULT_SONNET_MODEL=\${ANTHROPIC_DEFAULT_SONNET_MODEL:-<unset>}"
echo "ANTHROPIC_DEFAULT_HAIKU_MODEL=\${ANTHROPIC_DEFAULT_HAIKU_MODEL:-<unset>}"
echo "ANTHROPIC_SMALL_FAST_MODEL=\${ANTHROPIC_SMALL_FAST_MODEL:-<unset>}"
echo "CLAUDE_CODE_SUBAGENT_MODEL=\${CLAUDE_CODE_SUBAGENT_MODEL:-<unset>}"
echo "DISABLE_AUTOUPDATER=\${DISABLE_AUTOUPDATER:-<unset>}"
echo "ANTHROPIC_BASE_URL=\${ANTHROPIC_BASE_URL:-<unset>}"
echo "ANTHROPIC_API_KEY=\${ANTHROPIC_API_KEY:-<unset>}"
echo "OPENCODE_DB=\${OPENCODE_DB:-<unset>}"
EOF
chmod +x "$tmp/fake-claude"
printf 'proj-vertex-99\n' > "$tmp/project"

# 1. Vertex mode sets Vertex env, pins non-deprecated models, strips proxy/API-key/OPENCODE_DB, passes args
out="$(
  ANTHROPIC_BASE_URL="http://127.0.0.1:8789" \
  ANTHROPIC_API_KEY="sk-should-not-leak" \
  ANTHROPIC_MODEL="legacy-should-be-overridden" \
  OPENCODE_DB="/tmp/old.db" \
  CLAUDE_BREAKGLASS_HOST_MODE="vertex" \
  CLAUDE_BREAKGLASS_BIN="$tmp/fake-claude" \
  CLAUDE_BREAKGLASS_PROJECT_FILE="$tmp/project" \
  "$BIN" -p "hello"
)"; rc=$?
check "vertex mode exits 0" "0" "$rc"
grep -q '^ARGS=-p hello$' <<<"$out" && ok || bad "expected passthrough args ($out)"
grep -q '^CLAUDE_CODE_USE_VERTEX=1$' <<<"$out" && ok || bad "expected vertex=1 ($out)"
grep -q '^ANTHROPIC_VERTEX_PROJECT_ID=proj-vertex-99$' <<<"$out" && ok || bad "expected project ($out)"
grep -q '^CLOUD_ML_REGION=global$' <<<"$out" && ok || bad "expected global region ($out)"
grep -q '^ANTHROPIC_MODEL=claude-opus-5-5$' <<<"$out" && ok || bad "expected ANTHROPIC_MODEL=claude-opus-5-5 ($out)"
grep -q '^ANTHROPIC_DEFAULT_OPUS_MODEL=claude-opus-5-5$' <<<"$out" && ok || bad "expected ANTHROPIC_DEFAULT_OPUS_MODEL=claude-opus-5-5 ($out)"
grep -q '^ANTHROPIC_DEFAULT_SONNET_MODEL=claude-sonnet-5-5$' <<<"$out" && ok || bad "expected ANTHROPIC_DEFAULT_SONNET_MODEL=claude-sonnet-5-5 ($out)"
grep -q '^ANTHROPIC_DEFAULT_HAIKU_MODEL=claude-haiku-5-5$' <<<"$out" && ok || bad "expected ANTHROPIC_DEFAULT_HAIKU_MODEL=claude-haiku-5-5 ($out)"
grep -q '^ANTHROPIC_SMALL_FAST_MODEL=claude-haiku-5-5$' <<<"$out" && ok || bad "expected ANTHROPIC_SMALL_FAST_MODEL=claude-haiku-5-5 ($out)"
grep -q '^CLAUDE_CODE_SUBAGENT_MODEL=claude-sonnet-5-5$' <<<"$out" && ok || bad "expected CLAUDE_CODE_SUBAGENT_MODEL=claude-sonnet-5-5 ($out)"
grep -q '^DISABLE_AUTOUPDATER=1$' <<<"$out" && ok || bad "expected DISABLE_AUTOUPDATER=1 ($out)"
grep -q '^ANTHROPIC_BASE_URL=<unset>$' <<<"$out" && ok || bad "ANTHROPIC_BASE_URL leaked ($out)"
grep -q '^ANTHROPIC_API_KEY=<unset>$' <<<"$out" && ok || bad "ANTHROPIC_API_KEY leaked ($out)"
grep -q '^OPENCODE_DB=<unset>$' <<<"$out" && ok || bad "OPENCODE_DB leaked ($out)"

# 2. Vertex mode fails closed when project ID is unavailable
out="$(
  GOOGLE_CLOUD_PROJECT="" \
  CLAUDE_BREAKGLASS_HOST_MODE="vertex" \
  CLAUDE_BREAKGLASS_BIN="$tmp/fake-claude" \
  CLAUDE_BREAKGLASS_PROJECT_FILE="$tmp/missing" \
  "$BIN" 2>&1
)"; rc=$?
check "vertex missing project exits 1" "1" "$rc"

# 3. Max mode (devbox) clears Vertex + proxy + API key + model pin env so direct Max OAuth uses Anthropic defaults
out="$(
  CLAUDE_CODE_USE_VERTEX="1" \
  ANTHROPIC_VERTEX_PROJECT_ID="leak" \
  ANTHROPIC_BASE_URL="http://127.0.0.1:3457" \
  ANTHROPIC_API_KEY="teamclaude-managed" \
  ANTHROPIC_MODEL="vertex-leak" \
  ANTHROPIC_DEFAULT_SONNET_MODEL="vertex-leak" \
  CLAUDE_CODE_SUBAGENT_MODEL="vertex-leak" \
  OPENCODE_DB="/tmp/old.db" \
  CLAUDE_BREAKGLASS_HOST_MODE="max" \
  CLAUDE_BREAKGLASS_BIN="$tmp/fake-claude" \
  "$BIN" --version
)"; rc=$?
check "max mode exits 0" "0" "$rc"
grep -q '^CLAUDE_CODE_USE_VERTEX=<unset>$' <<<"$out" && ok || bad "vertex leaked in max mode ($out)"
grep -q '^ANTHROPIC_VERTEX_PROJECT_ID=<unset>$' <<<"$out" && ok || bad "project leaked in max mode ($out)"
grep -q '^ANTHROPIC_BASE_URL=<unset>$' <<<"$out" && ok || bad "base url leaked in max mode ($out)"
grep -q '^ANTHROPIC_API_KEY=<unset>$' <<<"$out" && ok || bad "api key leaked in max mode ($out)"
grep -q '^OPENCODE_DB=<unset>$' <<<"$out" && ok || bad "OPENCODE_DB leaked in max mode ($out)"
grep -q '^ANTHROPIC_MODEL=<unset>$' <<<"$out" && ok || bad "ANTHROPIC_MODEL leaked in max mode ($out)"
grep -q '^ANTHROPIC_DEFAULT_SONNET_MODEL=<unset>$' <<<"$out" && ok || bad "ANTHROPIC_DEFAULT_SONNET_MODEL leaked in max mode ($out)"
grep -q '^CLAUDE_CODE_SUBAGENT_MODEL=<unset>$' <<<"$out" && ok || bad "CLAUDE_CODE_SUBAGENT_MODEL leaked in max mode ($out)"
grep -q '^DISABLE_AUTOUPDATER=1$' <<<"$out" && ok || bad "DISABLE_AUTOUPDATER not set in max mode ($out)"

echo "claude-breakglass: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
