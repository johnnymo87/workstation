#!/usr/bin/env bash
# Tests for agent-secret-env.sh. Sources the production file (default.nix is
# writeText of the same file), runs under the same `set -euo pipefail` the
# goose-serve start script uses, and pins the secret table to a snapshot.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=agent-secret-env.sh
source "$script_dir/agent-secret-env.sh"

fail=0
pass() { printf 'PASS  %s\n' "$1"; }
bad() { printf 'FAIL  %s\n' "$1"; fail=1; }
assert_eq() {
  if [ "$1" = "$2" ]; then pass "$3"; else
    printf 'FAIL  %s\n        expected: %q\n        got:      %q\n' "$3" "$1" "$2"; fail=1
  fi
}

# --- 1. Table snapshot ------------------------------------------------------
# Until workstation-i0hi.8 this table was checked row for row against
# opencode's shell-env.ts plugin. opencode is retired; the snapshot below is
# that table as of the retirement, so an accidental drop or rename still fails
# here. Adding or removing a secret means editing this snapshot too.
expected_rows="$(sort <<'ROWS'
atlassian_api_token ATLASSIAN_API_TOKEN
atlassian_cloud_id ATLASSIAN_CLOUD_ID
atlassian_email ATLASSIAN_EMAIL
atlassian_site ATLASSIAN_SITE
ba_cli_repo BA_CLI_REPO
buildbuddy_api_key BUILDBUDDY_API_KEY
buildbuddy_host BUILDBUDDY_HOST
bundle_enterprise_contribsys_com BUNDLE_ENTERPRISE__CONTRIBSYS__COM
bundle_gem_fury_io BUNDLE_GEM__FURY__IO
bundle_gems_graphql_pro BUNDLE_GEMS__GRAPHQL__PRO
claude_personal_oauth_token CLAUDE_CODE_OAUTH_TOKEN
cloudflare_api_token CLOUDFLARE_API_TOKEN
dd_pat DD_PAT
dolthub_api_token DOLTHUB_API_TOKEN
gemini_api_key GEMINI_API_KEY
gemini_api_key GOOGLE_GENERATIVE_AI_API_KEY
github_api_token GH_TOKEN
github_api_token GITHUB_API_TOKEN
google_cloud_project GOOGLE_CLOUD_PROJECT
hcloud_token HCLOUD_TOKEN
jenkins_api_token JENKINS_API_TOKEN
jenkins_host JENKINS_HOST
jenkins_user JENKINS_USER
lichess_pat LICHESS_PAT
typesafe_api_key TYPESAFE_API_KEY
ROWS
)"
sh_rows="$(printf '%s\n' "${AGENT_SECRET_ENV_TABLE[@]}" | sort)"
if [ "$expected_rows" = "$sh_rows" ]; then
  pass "snapshot: table matches the frozen snapshot ($(grep -c . <<<"$sh_rows") rows)"
else
  bad "snapshot: table differs from the frozen snapshot"
  diff <(printf '%s\n' "$expected_rows") <(printf '%s\n' "$sh_rows") | sed 's/^/        /' || true
fi
# The special cases must still be handled.
for marker in azure_devops_pat bundle_source_host bundle_source_token; do
  if grep -q "/$marker\"" "$script_dir/agent-secret-env.sh"; then
    pass "special case $marker handled"
  else
    bad "special case $marker missing"
  fi
done

# --- 2. Behaviour against a fixture secrets dir -----------------------------
fx="$(mktemp -d)"
trap 'rm -rf "$fx"' EXIT
printf 'gh-value\n' >"$fx/github_api_token"
printf '  padded-site \n\n' >"$fx/atlassian_site"
printf '\n' >"$fx/dd_pat"                       # empty after trim
printf 'oauth\n' >"$fx/claude_personal_oauth_token"
printf 'gem\n' >"$fx/gemini_api_key"
printf 'ado\n' >"$fx/azure_devops_pat"
printf 'pkgs.example.com\n' >"$fx/bundle_source_host"
printf 'bundle-tok\n' >"$fx/bundle_source_token"
printf 'unreadable\n' >"$fx/jenkins_user"; chmod 000 "$fx/jenkins_user"

run() {
  # Fresh subshell with a clean slate for every name the script can export.
  env -i PATH="$PATH" AGENT_SECRET_ENV_SKIP="${1:-}" bash -c '
    set -euo pipefail
    source "$0"
    agent_secret_env_export "$1"
    env
  ' "$script_dir/agent-secret-env.sh" "$fx"
}

out="$(run "")"
get() { sed -n "s/^$1=//p" <<<"$out"; }
assert_eq "gh-value" "$(get GH_TOKEN)" "exports GH_TOKEN"
assert_eq "gh-value" "$(get GITHUB_API_TOKEN)" "same file exports GITHUB_API_TOKEN"
assert_eq "padded-site" "$(get ATLASSIAN_SITE)" "trims surrounding whitespace"
grep -q '^DD_PAT=' <<<"$out" && bad "empty file must export nothing" || pass "empty file exports nothing"
if [ "$(id -u)" -ne 0 ]; then
  grep -q '^JENKINS_USER=' <<<"$out" && bad "unreadable file must export nothing" || pass "unreadable file exports nothing"
fi
grep -q '^HCLOUD_TOKEN=' <<<"$out" && bad "missing file must export nothing" || pass "missing file exports nothing"
assert_eq "ado" "$(get SYSTEM_ACCESSTOKEN)" "exports SYSTEM_ACCESSTOKEN"
assert_eq "$(printf ado | base64 -w0)" "$(get ADO_NPM_PAT_B64)" "exports ADO_NPM_PAT_B64"
assert_eq "bundle-tok" "$(get BUNDLE_PKGS__EXAMPLE__COM)" "composes bundler var name from host"
assert_eq "oauth" "$(get CLAUDE_CODE_OAUTH_TOKEN)" "no skip list: model creds exported"

out="$(run "CLAUDE_CODE_OAUTH_TOKEN GOOGLE_GENERATIVE_AI_API_KEY GEMINI_API_KEY")"
for n in CLAUDE_CODE_OAUTH_TOKEN GOOGLE_GENERATIVE_AI_API_KEY GEMINI_API_KEY; do
  grep -q "^$n=" <<<"$out" && bad "skip list must suppress $n" || pass "skip list suppresses $n"
done
assert_eq "gh-value" "$(get GH_TOKEN)" "skip list leaves other names alone"

# Hostile host: must not produce a non-identifier export.
printf 'evil host;x\n' >"$fx/bundle_source_host"
out="$(run "")"
grep -q '^BUNDLE_EVIL' <<<"$out" && bad "non-identifier bundler host must be refused" || pass "non-identifier bundler host refused"

# Missing root entirely: exports nothing, does not fail under set -e.
if env -i PATH="$PATH" bash -c 'set -euo pipefail; source "$0"; agent_secret_env_export /nonexistent; env' \
    "$script_dir/agent-secret-env.sh" >"$fx/none.txt"; then
  grep -qE '^(GH_TOKEN|SYSTEM_ACCESSTOKEN)=' "$fx/none.txt" && bad "missing root exported something" || pass "missing root: exits 0, exports nothing"
else
  bad "missing root: failed under set -euo pipefail"
fi

# Silence: sourcing + exporting prints nothing (values must never reach a journal).
chmod 600 "$fx/jenkins_user"
noise="$(env -i PATH="$PATH" bash -c 'set -euo pipefail; source "$0"; agent_secret_env_export "$1"' \
  "$script_dir/agent-secret-env.sh" "$fx" 2>&1)"
assert_eq "" "$noise" "prints nothing on stdout or stderr"

if [ "$fail" -ne 0 ]; then
  echo "agent-secret-env-sh tests FAILED"
  exit 1
fi
echo "all agent-secret-env-sh tests passed"
