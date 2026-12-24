#!/usr/bin/env bash
# Hermetic unit tests for assets/gcloud-reauth/refresh.sh (local-first mac-adc
# refresh + dead-ADC self-heal + zero circular SSH dependency) and
# scripts/update-ssh-config.sh (ADC-backed cloudbox IAP ProxyCommand).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
REFRESH_SH="$REPO_ROOT/assets/gcloud-reauth/refresh.sh"
UPDATE_SSH_SH="$REPO_ROOT/scripts/update-ssh-config.sh"

PASS=0
FAIL=0

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    PASS=$((PASS + 1))
  else
    echo "FAIL: $label: expected '$expected', got '$actual'" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_contains() {
  local label="$1" needle="$2" haystack="$3"
  if grep -Fq -- "$needle" <<<"$haystack"; then
    PASS=$((PASS + 1))
  else
    echo "FAIL: $label: expected output to contain '$needle'" >&2
    FAIL=$((FAIL + 1))
  fi
}

# Build a fresh isolated sandbox with mock binaries for each test.
make_sandbox() {
  local sb
  sb="$(mktemp -d "${TMPDIR:-/tmp}/test-gcloud-reauth.XXXXXX")"
  mkdir -p "$sb/bin" "$sb/lib" "$sb/state" "$sb/home/.config/gcloud" "$sb/home/.ssh"

  # Initial local ADC file
  cat >"$sb/home/.config/gcloud/application_default_credentials.json" <<'JSON'
{
  "type": "authorized_user",
  "client_id": "test-client",
  "client_secret": "test-secret",
  "refresh_token": "old-mac-token",
  "quota_project_id": "test-proj-123"
}
JSON

  # Mock osascript (no GUI alerts; records invocations)
  # Use #!$BASH (not #!/usr/bin/env bash): Linux Nix sandboxes lack /usr/bin/env.
  {
    printf '#!%s\n' "$BASH"
    cat <<'SH'
[ -n "${MOCK_ALERT_LOG:-}" ] && echo "$*" >> "$MOCK_ALERT_LOG"
echo "OK"
SH
  } >"$sb/bin/osascript"
  chmod +x "$sb/bin/osascript"

  # Mock curl:
  #   - /json/version: CDP check always succeeds
  #   - /netcheck: fails first MOCK_NET_FAIL_COUNT calls, then succeeds
  #   - /token: controlled by MOCK_TOKEN_HTTP and MOCK_TOKEN_BODY
  {
    printf '#!%s\n' "$BASH"
    cat <<'SH'
set -euo pipefail
out=""
write_code=no
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -w) write_code=yes; shift 2 ;;
    -d|-m) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
if grep -Fq '/json/version' <<<"$url"; then
  [ -n "$out" ] && printf '{"Browser":"MockChrome"}\n' >"$out"
  exit 0
fi
if grep -Fq '/netcheck' <<<"$url"; then
  cnt_file="${MOCK_NET_COUNT_FILE:?}"
  n=0
  [ -f "$cnt_file" ] && n="$(cat "$cnt_file")"
  n=$((n + 1))
  printf '%s\n' "$n" >"$cnt_file"
  fail_n="${MOCK_NET_FAIL_COUNT:-0}"
  if [ "$n" -le "$fail_n" ]; then
    exit 7
  fi
  exit 0
fi
code="${MOCK_TOKEN_HTTP:-200}"
if [ -n "$out" ]; then
  if [ -n "${MOCK_TOKEN_BODY:-}" ]; then
    printf '%s\n' "$MOCK_TOKEN_BODY" >"$out"
  elif [ "$code" = "200" ]; then
    printf '{"access_token":"mock-access-tok"}\n' >"$out"
  elif [ "$code" = "400" ]; then
    printf '{"error":"invalid_grant","error_subtype":"invalid_rapt"}\n' >"$out"
  else
    printf '{"error":"transient_error"}\n' >"$out"
  fi
fi
if [ "$write_code" = yes ]; then
  printf '%s' "$code"
fi
[ "$code" = "000" ] && exit 7
exit 0
SH
  } >"$sb/bin/curl"
  chmod +x "$sb/bin/curl"

  # Mock gcloud: handles local config, application-default login, set-quota-project, print-access-token
  {
    printf '#!%s\n' "$BASH"
    cat <<'SH'
set -euo pipefail
adc="${LOCAL_ADC:-$HOME/.config/gcloud/application_default_credentials.json}"
cmd="$*"
case "$cmd" in
  "config get-value account")
    echo "tester@example.com"
    ;;
  "auth application-default login --no-launch-browser --disable-quota-project")
    echo "Go to the following link in your browser:"
    echo "https://accounts.google.com/o/oauth2/auth?client_id=764086051850-6qr4p6gpi6hn506pt8ejuq83di341hur.apps.googleusercontent.com&redirect_uri=https://sdk.cloud.google.com/applicationdefaultauthcode.html"
    echo "Enter authorization code:"
    IFS= read -r code
    [ -n "$code" ] || exit 1
    cat >"$adc" <<JSON
{
  "type": "authorized_user",
  "client_id": "test-client",
  "client_secret": "test-secret",
  "refresh_token": "${MOCK_NEW_MAC_TOKEN:-new-mac-token}"
}
JSON
    ;;
  "auth application-default set-quota-project "*)
    qp="${cmd##* }"
    tmp="$(mktemp "$adc.qp.XXXXXX")"
    jq --arg qp "$qp" '. + {quota_project_id: $qp}' "$adc" >"$tmp"
    mv "$tmp" "$adc"
    ;;
  "auth application-default print-access-token")
    jq -e '(.refresh_token // "") != ""' "$adc" >/dev/null
    echo "mock-adc-access-token"
    ;;
  *)
    echo "unexpected mock gcloud args: $cmd" >&2
    exit 99
    ;;
esac
SH
  } >"$sb/bin/gcloud"
  chmod +x "$sb/bin/gcloud"

  # Mock ssh: counts invocations; can fail until LOCAL_ADC is rotated or always fail
  {
    printf '#!%s\n' "$BASH"
    cat <<'SH'
set -euo pipefail
echo "call" >> "${MOCK_SSH_LOG:?}"
if [ "${MOCK_SSH_MODE:-ok}" = "always_fail" ]; then
  exit 255
fi
if [ "${MOCK_SSH_MODE:-ok}" = "require_new_mac_adc" ]; then
  tok="$(jq -r '.refresh_token // empty' "${MOCK_LOCAL_ADC:?}" 2>/dev/null || true)"
  if [ "$tok" != "new-mac-token" ]; then
    echo "IAP auth failed: stale local ADC ($tok)" >&2
    exit 255
  fi
fi
# Extract remote command (last argument)
remote_cmd="${!#}"
if grep -Fq 'gcloud config get-value account' <<<"$remote_cmd"; then
  echo "tester@example.com"
  exit 0
fi
if grep -Fq 'gcloud auth login --no-launch-browser' <<<"$remote_cmd"; then
  echo "You are running on a Google Compute Engine virtual machine. Do you want to continue (Y/n)?"
  IFS= read -r yn
  [ "$yn" = "Y" ] || exit 2
  echo "https://accounts.google.com/o/oauth2/auth?client_id=32555940559.apps.googleusercontent.com&redirect_uri=https://sdk.cloud.google.com/authcode.html"
  IFS= read -r code
  [ -n "$code" ] || exit 3
  exit 0
fi
if grep -Fq 'gcloud auth application-default login' <<<"$remote_cmd"; then
  echo "https://accounts.google.com/o/oauth2/auth?client_id=764086051850-6qr4p6gpi6hn506pt8ejuq83di341hur.apps.googleusercontent.com&redirect_uri=https://sdk.cloud.google.com/applicationdefaultauthcode.html"
  IFS= read -r code
  [ -n "$code" ] || exit 4
  echo "gcloud-reauth: rotated=yes"
  echo "gcloud-reauth: quota_project=kept"
  exit 0
fi
if grep -Fq 'print-access-token' <<<"$remote_cmd"; then
  echo "ok"
  exit 0
fi
echo "unexpected mock ssh command: $remote_cmd" >&2
exit 98
SH
  } >"$sb/bin/ssh"
  chmod +x "$sb/bin/ssh"

  # Mock node: simulates e2e.mjs and idp-session-probe.mjs
  {
    printf '#!%s\n' "$BASH"
    cat <<'SH'
set -euo pipefail
script="$1"
if grep -Fq 'idp-session-probe.mjs' <<<"$script"; then
  printf '{"has_session":%s,"error":null}\n' "${MOCK_IDP_HAS_SESSION:-true}"
  exit 0
fi
if grep -Fq 'e2e.mjs' <<<"$script"; then
  printf '%s %s\n' "${REAUTH_FLOW:-UNSET}" "${SPIKE_ACCOUNT:-UNSET}" >> "${MOCK_E2E_LOG:?}"
  case "${REAUTH_FLOW:-}" in
    cli|adc) ;;
    *) exit 4 ;;
  esac
  if [ "${MOCK_E2E_MODE:-ok}" = "idp_login_required" ]; then
    cat >"${REAUTH_WORKDIR}/e2e-result.json" <<'JSON'
{"outcome":"idp_login_required","fresh_signin":false,"awaiting_human":true}
JSON
    exit 0
  fi
  printf '4/mock-authcode-12345678901234567890\n' >"${REAUTH_WORKDIR}/authcode.txt"
  cat >"${REAUTH_WORKDIR}/e2e-result.json" <<'JSON'
{"outcome":"authcode_obtained","fresh_signin":true,"awaiting_human":false}
JSON
  exit 0
fi
echo "unexpected mock node script: $script" >&2
exit 97
SH
  } >"$sb/bin/node"
  chmod +x "$sb/bin/node"
  touch "$sb/lib/e2e.mjs"

  printf '%s\n' "$sb"
}

run_refresh() {
  local sb="$1"
  shift
  local rc=0
  env -i \
    HOME="$sb/home" \
    PATH="$sb/bin:$PATH" \
    REAUTH_REMOTE="cloudbox" \
    REAUTH_HARNESS_DIR="$sb/lib" \
    REAUTH_STATE_DIR="$sb/state" \
    REAUTH_NODE="$sb/bin/node" \
    REAUTH_OSASCRIPT="$sb/bin/osascript" \
    REAUTH_LOCAL_ADC="$sb/home/.config/gcloud/application_default_credentials.json" \
    REAUTH_TOKEN_URL="http://mock.invalid/token" \
    REAUTH_NET_CHECK_URL="http://mock.invalid/netcheck" \
    REAUTH_NET_RETRY_SLEEP="0" \
    REAUTH_HUMAN_WAIT_SECONDS="0" \
    REAUTH_SSH_RETRY_SLEEP="0" \
    MOCK_SSH_LOG="$sb/ssh.log" \
    MOCK_E2E_LOG="$sb/e2e.log" \
    MOCK_ALERT_LOG="$sb/alert.log" \
    MOCK_NET_COUNT_FILE="$sb/net.count" \
    MOCK_LOCAL_ADC="$sb/home/.config/gcloud/application_default_credentials.json" \
    "$@" \
    bash "$REFRESH_SH" >"$sb/run.out" 2>"$sb/run.err" || rc=$?
  return "$rc"
}

outcomes_of() {
  python3 - "$1" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]).read().splitlines() if l.strip()]
print(",".join(f"{r['credential']}:{r['outcome']}" for r in rows))
PY
}

# --- Test 1: Dead local ADC blocks SSH until mac-adc refreshes locally first ---
sb="$(make_sandbox)"
trap 'rm -rf "$sb"' EXIT
rc=0
run_refresh "$sb" MOCK_SSH_MODE=require_new_mac_adc || rc=$?
assert_eq "T1 exit 0 when mac-adc unblocks IAP SSH" "0" "$rc"
assert_eq "T1 outcomes order" "mac-adc:refreshed,cli:refreshed,adc:refreshed" "$(outcomes_of "$sb/state/refresh.jsonl")"
assert_eq "T1 e2e flows passed (mac-adc uses adc profile)" $'adc tester@example.com\ncli tester@example.com\nadc tester@example.com' "$(cat "$sb/e2e.log")"
assert_eq "T1 local ADC refresh_token rotated" "new-mac-token" "$(jq -r .refresh_token "$sb/home/.config/gcloud/application_default_credentials.json")"
assert_eq "T1 local ADC quota_project_id preserved" "test-proj-123" "$(jq -r .quota_project_id "$sb/home/.config/gcloud/application_default_credentials.json")"
assert_eq "T1 local quota project pin written" "test-proj-123" "$(cat "$sb/state/adc-quota-project")"
rm -rf "$sb"

# --- Test 2: Remote completely unreachable; mac-adc still succeeds, SSH failure cached ---
sb="$(make_sandbox)"
rc=0
run_refresh "$sb" MOCK_SSH_MODE=always_fail || rc=$?
assert_eq "T2 exit 1 when remote creds fail" "1" "$rc"
assert_eq "T2 outcomes (mac-adc succeeds, remote creds fail)" "mac-adc:refreshed,cli:error,adc:error" "$(outcomes_of "$sb/state/refresh.jsonl")"
assert_eq "T2 local ADC still rotated" "new-mac-token" "$(jq -r .refresh_token "$sb/home/.config/gcloud/application_default_credentials.json")"
assert_eq "T2 ssh retried 4x for cli then cached for adc" "4" "$(wc -l <"$sb/ssh.log" | tr -d ' ')"
rm -rf "$sb"

# --- Test 3: Historical mac-adc sync rows (synced/unreachable) do not trigger backoff ---
sb="$(make_sandbox)"
now_iso="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
cat >"$sb/state/refresh.jsonl" <<JSON
{"ts":"$now_iso","credential":"cli","outcome":"refreshed"}
{"ts":"$now_iso","credential":"adc","outcome":"refreshed"}
{"ts":"$now_iso","credential":"mac-adc","outcome":"synced"}
{"ts":"$now_iso","credential":"mac-adc","outcome":"unreachable"}
JSON
rc=0
run_refresh "$sb" MOCK_SSH_MODE=always_fail || rc=$?
assert_eq "T3 exit 0 with historical sync rows" "0" "$rc"
last3="$(tail -n 3 "$sb/state/refresh.jsonl" | python3 -c "import json,sys; print(','.join(r['credential']+':'+r['outcome'] for r in (json.loads(l) for l in sys.stdin)))")"
assert_eq "T3 mac-adc due (not backing_off), cli/adc not_due" "cli:not_due,adc:not_due,mac-adc:refreshed" "$last3"
assert_eq "T3 zero ssh calls when only mac-adc due" "0" "$([ -f "$sb/ssh.log" ] && wc -l <"$sb/ssh.log" | tr -d ' ' || echo 0)"
rm -rf "$sb"

# --- Test 4: Dead-ADC self-heal promotion when refresh.jsonl says mac-adc is fresh ---
# 200 -> live (not_due); 000/429/500 -> offline (not_due); 400 invalid_grant -> dead (refreshed)
for case_spec in "200:not_due:0" "000:not_due:0" "429:not_due:0" "500:not_due:0" "400:refreshed:1"; do
  IFS=: read -r http_code want_outcome want_e2e <<<"$case_spec"
  sb="$(make_sandbox)"
  now_iso="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
  cat >"$sb/state/refresh.jsonl" <<JSON
{"ts":"$now_iso","credential":"mac-adc","outcome":"refreshed"}
{"ts":"$now_iso","credential":"cli","outcome":"refreshed"}
{"ts":"$now_iso","credential":"adc","outcome":"refreshed"}
JSON
  rc=0
  run_refresh "$sb" MOCK_TOKEN_HTTP="$http_code" MOCK_SSH_MODE=always_fail || rc=$?
  assert_eq "T4($http_code) exit 0" "0" "$rc"
  got_mac="$(tail -n 3 "$sb/state/refresh.jsonl" | python3 -c 'import json,sys; print([json.loads(l)["outcome"] for l in sys.stdin if json.loads(l)["credential"]=="mac-adc"][-1])')"
  assert_eq "T4($http_code) mac-adc outcome" "$want_outcome" "$got_mac"
  got_e2e="$( [ -f "$sb/e2e.log" ] && wc -l <"$sb/e2e.log" | tr -d ' ' || echo 0 )"
  assert_eq "T4($http_code) e2e call count" "$want_e2e" "$got_e2e"
  rm -rf "$sb"
done

# --- Test 4b: "Fresh but dead" respects backoff and human-wait gate ---
sb="$(make_sandbox)"
now_iso="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
cat >"$sb/state/refresh.jsonl" <<JSON
{"ts":"$now_iso","credential":"mac-adc","outcome":"refreshed"}
{"ts":"$now_iso","credential":"mac-adc","outcome":"verify_failed"}
{"ts":"$now_iso","credential":"cli","outcome":"refreshed"}
{"ts":"$now_iso","credential":"adc","outcome":"refreshed"}
JSON
rc=0
run_refresh "$sb" MOCK_TOKEN_HTTP=400 MOCK_SSH_MODE=always_fail || rc=$?
assert_eq "T4b(backoff) exit 1" "1" "$rc"
got_mac="$(tail -n 3 "$sb/state/refresh.jsonl" | python3 -c 'import json,sys; print([json.loads(l)["outcome"] for l in sys.stdin if json.loads(l)["credential"]=="mac-adc"][-1])')"
assert_eq "T4b(backoff) mac-adc backs off instead of hourly retry" "backing_off" "$got_mac"
assert_eq "T4b(backoff) zero e2e calls" "0" "$([ -f "$sb/e2e.log" ] && wc -l <"$sb/e2e.log" | tr -d ' ' || echo 0)"
rm -rf "$sb"

sb="$(make_sandbox)"
now_iso="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
cat >"$sb/state/refresh.jsonl" <<JSON
{"ts":"$now_iso","credential":"mac-adc","outcome":"refreshed"}
{"ts":"$now_iso","credential":"mac-adc","outcome":"human_required"}
{"ts":"$now_iso","credential":"cli","outcome":"refreshed"}
{"ts":"$now_iso","credential":"adc","outcome":"refreshed"}
JSON
rc=0
run_refresh "$sb" MOCK_TOKEN_HTTP=400 MOCK_IDP_HAS_SESSION=false IDP_ORIGIN="https://idp.example" IDP_SESSION_PATH="/api/v1/sessions/me" MOCK_SSH_MODE=always_fail || rc=$?
assert_eq "T4b(human_wait) exit 1" "1" "$rc"
got_mac="$(tail -n 3 "$sb/state/refresh.jsonl" | python3 -c 'import json,sys; print([json.loads(l)["outcome"] for l in sys.stdin if json.loads(l)["credential"]=="mac-adc"][-1])')"
assert_eq "T4b(human_wait) mac-adc stays in waiting_for_human without closing IdP tab" "waiting_for_human" "$got_mac"
assert_eq "T4b(human_wait) zero e2e calls" "0" "$([ -f "$sb/e2e.log" ] && wc -l <"$sb/e2e.log" | tr -d ' ' || echo 0)"
rm -rf "$sb"

# --- Test 5: Human handoff on mac-adc skips cli/adc without touching SSH ---
sb="$(make_sandbox)"
rc=0
run_refresh "$sb" MOCK_E2E_MODE=idp_login_required MOCK_SSH_MODE=always_fail || rc=$?
assert_eq "T5 exit 1 on human_required" "1" "$rc"
assert_eq "T5 all three human_required" "mac-adc:human_required,cli:human_required,adc:human_required" "$(outcomes_of "$sb/state/refresh.jsonl")"
assert_eq "T5 zero ssh calls on mac-adc human handoff" "0" "$([ -f "$sb/ssh.log" ] && wc -l <"$sb/ssh.log" | tr -d ' ' || echo 0)"
rm -rf "$sb"

# --- Test 5b: Post-wake network wait (down then recovers, and stays down) ---
sb="$(make_sandbox)"
rc=0
run_refresh "$sb" MOCK_NET_FAIL_COUNT=2 MOCK_SSH_MODE=require_new_mac_adc || rc=$?
assert_eq "T5b(recover) exit 0 after transient offline wake" "0" "$rc"
assert_eq "T5b(recover) net probed 3 times before proceeding" "3" "$(cat "$sb/net.count")"
assert_eq "T5b(recover) all three refreshed" "mac-adc:refreshed,cli:refreshed,adc:refreshed" "$(outcomes_of "$sb/state/refresh.jsonl")"
rm -rf "$sb"

sb="$(make_sandbox)"
rc=0
run_refresh "$sb" MOCK_NET_FAIL_COUNT=10 MOCK_SSH_MODE=always_fail || rc=$?
assert_eq "T5b(stay_down) exit 1 when still offline" "1" "$rc"
assert_eq "T5b(stay_down) net probed 6 times" "6" "$(cat "$sb/net.count")"
assert_eq "T5b(stay_down) records quiet unreachable for all 3" "mac-adc:unreachable,cli:unreachable,adc:unreachable" "$(outcomes_of "$sb/state/refresh.jsonl")"
assert_eq "T5b(stay_down) zero e2e calls while offline" "0" "$([ -f "$sb/e2e.log" ] && wc -l <"$sb/e2e.log" | tr -d ' ' || echo 0)"
assert_eq "T5b(stay_down) zero alerts raised for unreachable" "0" "$([ -f "$sb/alert.log" ] && wc -l <"$sb/alert.log" | tr -d ' ' || echo 0)"
# Next run once network is back must NOT be in backoff:
rc=0
run_refresh "$sb" MOCK_NET_FAIL_COUNT=0 MOCK_SSH_MODE=require_new_mac_adc || rc=$?
assert_eq "T5b(next_run) exit 0 with no backoff after unreachable" "0" "$rc"
last3="$(tail -n 3 "$sb/state/refresh.jsonl" | python3 -c "import json,sys; print(','.join(r['credential']+':'+r['outcome'] for r in (json.loads(l) for l in sys.stdin)))")"
assert_eq "T5b(next_run) all three refreshed immediately" "mac-adc:refreshed,cli:refreshed,adc:refreshed" "$last3"
rm -rf "$sb"

# --- Test 6: scripts/update-ssh-config.sh emits ADC override on all cloudbox IAP blocks ---
sb="$(mktemp -d "${TMPDIR:-/tmp}/test-update-ssh.XXXXXX")"
mkdir -p "$sb/home/.ssh" "$sb/home/.config/gcloud-tunnel/config" "$sb/home/.nix-profile/bin" "$sb/bin"
cat >"$sb/home/.ssh/config" <<'SSH'
Host cloudbox 203.0.113.42
    HostName 203.0.113.42
SSH
printf '#!%s\nexit 1\n' "$BASH" >"$sb/home/.nix-profile/bin/gcloud"
chmod +x "$sb/home/.nix-profile/bin/gcloud"
# Mock hcloud/security so script runs hermetically without macOS Keychain or Hetzner
printf '#!%s\nexit 1\n' "$BASH" >"$sb/bin/hcloud"
chmod +x "$sb/bin/hcloud"

HOME="$sb/home" USER="tester" PATH="$sb/bin:$sb/home/.nix-profile/bin:$PATH" bash "$UPDATE_SSH_SH" >"$sb/update.out" 2>"$sb/update.err"
ssh_cfg="$(cat "$sb/home/.ssh/config")"
expected_proxy="ProxyCommand env CLOUDSDK_CONFIG=$sb/home/.config/gcloud-tunnel/config CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE=$sb/home/.config/gcloud/application_default_credentials.json $sb/home/.nix-profile/bin/gcloud compute start-iap-tunnel cloudbox 22 --listen-on-stdin --zone=us-east1-b"
assert_contains "T6 cloudbox SSH config carries ADC override ProxyCommand" "$expected_proxy" "$ssh_cfg"
proxy_count="$(grep -Fc -- "$expected_proxy" <<<"$ssh_cfg")"
assert_eq "T6 all 4 cloudbox blocks carry the ADC IAP ProxyCommand" "4" "$proxy_count"
rm -rf "$sb"

echo "PASS: $PASS assertions, FAIL: $FAIL"
[ "$FAIL" -eq 0 ]
