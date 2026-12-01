#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034
# The em-ci monitor's GitHub API error wording (eternal-machinery bead bq50q):
# a REST rate limit is reported as one, with its reset time, and not as a token
# problem. Only the gh:* lines are asserted; the host checks (containers,
# systemctl, disk) are whatever the sandbox gives.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
pass=0; fail=0
check() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }

bash_bin=$(command -v bash)
bin=$(mktemp)
trap 'rm -f "$bin"' EXIT
{ echo "#!$bash_bin"; echo 'set -euo pipefail'; cat "$here/em-slack.sh" "$here/em-ci-monitor.sh"; } >"$bin"; chmod +x "$bin"

run() { # $1: mode for the curl stub: ok | ratelimit-header | ratelimit-body | forbidden | down
  S=$(mktemp -d)
  mkdir -p "$S/state" "$S/cred"
  echo tok >"$S/cred/gh_token"; echo https://hooks.slack.com/services/T0/B0/x >"$S/cred/slack_webhook"; echo https://hc/x >"$S/cred/hc_ping_url"
  # curl stub: honours -o, -D and -w '%{http_code}' the way gh_api uses them.
  cat >"$S/curl" <<STUB
#!$bash_bin
o=""; d=""; url=""
while [ \$# -gt 0 ]; do case "\$1" in -o) o=\$2; shift 2 ;; -D) d=\$2; shift 2 ;; -w|-m|--retry|-H|-K) shift 2 ;; -*) shift ;; *) url=\$1; shift ;; esac; done
cat >/dev/null
case "$1" in
  ok) printf 'HTTP/2 200\r\n\r\n' >"\$d"
      case "\$url" in *runners*) echo '{"runners":[]}' ;; *jobs*) echo '{"jobs":[]}' ;; *) echo '{"workflow_runs":[]}' ;; esac >"\$o"; printf 200 ;;
  ratelimit-header) printf 'HTTP/2 403\r\nx-ratelimit-remaining: 0\r\nx-ratelimit-reset: 1796095201\r\n\r\n' >"\$d"; echo '{"message":"forbidden"}' >"\$o"; printf 403 ;;
  ratelimit-body) printf 'HTTP/2 429\r\n\r\n' >"\$d"; echo '{"message":"API rate limit exceeded for user ID 1."}' >"\$o"; printf 429 ;;
  forbidden) printf 'HTTP/2 403\r\nx-ratelimit-remaining: 4000\r\n\r\n' >"\$d"; echo '{"message":"Resource not accessible"}' >"\$o"; printf 403 ;;
  down) exit 6 ;;
esac
STUB
  chmod +x "$S/curl"
  out=$(EM_CI_CURL_STUB=$S/curl EM_CI_MONITOR_DRY_RUN=1 STATE_DIRECTORY=$S/state CREDENTIALS_DIRECTORY=$S/cred \
        EM_CI_REPO=o/r EM_CI_RUNNERS="" EM_CI_CONTAINERS="" EM_CI_LABEL=em-ci EM_CI_LIGHT_LABEL=em-ci-light \
        EM_CI_FAILOVER_STALE_MIN=5 EM_CI_QUEUE_MAX_MIN=20 EM_CI_BACKLOG_MAX_MIN=60 EM_CI_SETUP_WINDOW_MIN=30 \
        EM_CI_ROOT_MIN_GB=0 EM_CI_VOLUME=/ EM_CI_VOLUME_MIN_GB=0 EM_CI_REMIND_H=6 EM_CI_RUNBOOK=rb \
        PIGEON_SLACK_NOTIFY_OWNER=0 EM_SLACK_OWNER_ID=U0 "$bin" 2>&1) || true
  rm -rf "$S"
}

run ratelimit-header
check "header rate limit is named, with its reset" 'grep -q "GitHub REST rate limit exhausted, resets at 03:20Z" <<<"$out"'
check "header rate limit: no token guess" '! grep -q "token expired\|token lacks" <<<"$out"'
check "header rate limit: one problem line (Slack body + dry-run list)" '[ "$(grep -c "^- GitHub REST rate limit" <<<"$out")" = 2 ]'

run ratelimit-body
check "body rate limit is named" 'grep -q "GitHub REST rate limit exhausted, resets at an unknown time" <<<"$out"'
check "body rate limit: no token guess" '! grep -q "token expired\|token lacks" <<<"$out"'

run forbidden
check "a plain 403 still points at the token (runners)" 'grep -q "cannot list runners via the GitHub API" <<<"$out"'
check "a plain 403 still points at the token (jobs)" 'grep -q "cannot read workflow runs/jobs via the GitHub API" <<<"$out"'
check "a plain 403 is not a rate limit" '! grep -q "rate limit exhausted" <<<"$out"'

run down
check "unreachable API keeps the old wording" 'grep -q "cannot list runners via the GitHub API" <<<"$out"'

run ok
check "a healthy API reports no gh problem" '! grep -qE "cannot (list|read)|rate limit" <<<"$out"'

if [ "$fail" -eq 0 ]; then echo "ALL PASS ($pass assertions)"; else echo "$fail FAILED, $pass passed"; exit 1; fi
