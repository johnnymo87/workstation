#!/usr/bin/env bash
# Unit tests for pkgs/agy-breakglass (wired into flake.nix checks).
set -uo pipefail

BIN="${AGY_BREAKGLASS_BIN:?AGY_BREAKGLASS_BIN must be set}"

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

fake_agy="$tmp/fake-agy"
cat > "$fake_agy" <<EOF
#!$(command -v bash)
echo "ARGS=\$*"
echo "AGY_ADC_AUTH=\${AGY_ADC_AUTH:-<unset>}"
echo "AGY_LLM_GATEWAY_URL=\${AGY_LLM_GATEWAY_URL:-<unset>}"
echo "AGY_LLM_GATEWAY_MODELS=\${AGY_LLM_GATEWAY_MODELS:-<unset>}"
echo "GCP_VERTEX_HOST=\${GCP_VERTEX_HOST:-<unset>}"
echo "GCP_VERTEX_GEMINI_HOST=\${GCP_VERTEX_GEMINI_HOST:-<unset>}"
echo "ANTHROPIC_BASE_URL=\${ANTHROPIC_BASE_URL:-<unset>}"
echo "ANTHROPIC_HOST=\${ANTHROPIC_HOST:-<unset>}"
echo "ANTHROPIC_API_KEY=\${ANTHROPIC_API_KEY:-<unset>}"
echo "ANTHROPIC_AUTH_TOKEN=\${ANTHROPIC_AUTH_TOKEN:-<unset>}"
echo "OPENCODE_DB=\${OPENCODE_DB:-<unset>}"
EOF
chmod +x "$fake_agy"

# 1. Default interactive call injects default model, strips proxy/gateway/harness vars, leaves AGY_ADC_AUTH unset
out="$(
  env -u AGY_ADC_AUTH \
  AGY_LLM_GATEWAY_URL="http://127.0.0.1:8080" \
  AGY_LLM_GATEWAY_MODELS="foo" \
  GCP_VERTEX_HOST="http://127.0.0.1:8789" \
  GCP_VERTEX_GEMINI_HOST="http://127.0.0.1:8789" \
  ANTHROPIC_BASE_URL="http://127.0.0.1:8789" \
  ANTHROPIC_HOST="http://127.0.0.1:3457" \
  ANTHROPIC_API_KEY="sk-leaked" \
  ANTHROPIC_AUTH_TOKEN="tok-leaked" \
  OPENCODE_DB="/tmp/leaked.db" \
  AGY_BREAKGLASS_BIN="$fake_agy" \
  "$BIN"
)"; rc=$?
check "default exits 0" "0" "$rc"
grep -q '^ARGS=--model gemini-4-neon-medium$' <<<"$out" && ok || bad "expected default model ($out)"
grep -q '^AGY_ADC_AUTH=<unset>$' <<<"$out" && ok || bad "AGY_ADC_AUTH should stay unset ($out)"
grep -q '^AGY_LLM_GATEWAY_URL=<unset>$' <<<"$out" && ok || bad "AGY_LLM_GATEWAY_URL leaked ($out)"
grep -q '^AGY_LLM_GATEWAY_MODELS=<unset>$' <<<"$out" && ok || bad "AGY_LLM_GATEWAY_MODELS leaked ($out)"
grep -q '^GCP_VERTEX_HOST=<unset>$' <<<"$out" && ok || bad "GCP_VERTEX_HOST leaked ($out)"
grep -q '^GCP_VERTEX_GEMINI_HOST=<unset>$' <<<"$out" && ok || bad "GCP_VERTEX_GEMINI_HOST leaked ($out)"
grep -q '^ANTHROPIC_BASE_URL=<unset>$' <<<"$out" && ok || bad "ANTHROPIC_BASE_URL leaked ($out)"
grep -q '^ANTHROPIC_HOST=<unset>$' <<<"$out" && ok || bad "ANTHROPIC_HOST leaked ($out)"
grep -q '^ANTHROPIC_API_KEY=<unset>$' <<<"$out" && ok || bad "ANTHROPIC_API_KEY leaked ($out)"
grep -q '^ANTHROPIC_AUTH_TOKEN=<unset>$' <<<"$out" && ok || bad "ANTHROPIC_AUTH_TOKEN leaked ($out)"
grep -q '^OPENCODE_DB=<unset>$' <<<"$out" && ok || bad "OPENCODE_DB leaked ($out)"

# 2. Emergency fallback: AGY_ADC_AUTH=true is preserved
out="$(
  AGY_ADC_AUTH="true" \
  AGY_BREAKGLASS_BIN="$fake_agy" \
  "$BIN" -p "hi"
)"; rc=$?
check "adc fallback exits 0" "0" "$rc"
grep -q '^AGY_ADC_AUTH=true$' <<<"$out" && ok || bad "AGY_ADC_AUTH not preserved ($out)"
grep -q '^ARGS=--model gemini-4-neon-medium -p hi$' <<<"$out" && ok || bad "expected default model + -p hi ($out)"

# 3. Explicit --model or --model=... suppresses default model injection
out="$(AGY_BREAKGLASS_BIN="$fake_agy" "$BIN" -p "hi" --model gemini-4-carbon-high)"; rc=$?
check "explicit --model exits 0" "0" "$rc"
grep -q '^ARGS=-p hi --model gemini-4-carbon-high$' <<<"$out" && ok || bad "unexpected args with --model ($out)"

out="$(AGY_BREAKGLASS_BIN="$fake_agy" "$BIN" --model=gemini-4-carbon-high -p "hi")"; rc=$?
check "explicit --model= exits 0" "0" "$rc"
grep -q '^ARGS=--model=gemini-4-carbon-high -p hi$' <<<"$out" && ok || bad "unexpected args with --model= ($out)"

# 4. Subcommands and --help/--version do not get --model injected
out="$(AGY_BREAKGLASS_BIN="$fake_agy" "$BIN" models)"; rc=$?
check "subcommand models exits 0" "0" "$rc"
grep -q '^ARGS=models$' <<<"$out" && ok || bad "model injected before subcommand ($out)"

out="$(AGY_BREAKGLASS_BIN="$fake_agy" "$BIN" --help)"; rc=$?
check "--help exits 0" "0" "$rc"
grep -q '^ARGS=--help$' <<<"$out" && ok || bad "model injected before --help ($out)"

# 5. Non-executable AGY_BREAKGLASS_BIN fails closed with exit 2
out="$(AGY_BREAKGLASS_BIN="$tmp/missing" "$BIN" 2>&1)"; rc=$?
check "missing bin exits 2" "2" "$rc"

echo "agy-breakglass: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
