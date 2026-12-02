#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034
# The em-ci monitor's GitHub API error wording (eternal-machinery bead bq50q):
# a REST rate limit is reported as one, with its reset time, and not as a token
# problem. Only the gh:* lines are asserted there; the host checks (containers,
# systemctl, disk) are whatever the sandbox gives.
#
# The control-only runner devbox-em-ci-3 (em-ci.nix: label em-ci-control alone)
# is watched like the others (online, container active) but is not em-ci
# capacity: an idle one must not shorten the queued-job limit for em-ci jobs.
# Those cases fake the runners/jobs answers and systemctl.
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
      case "\$url" in
        *runners*) cat "$S/x_runners" ;;
        *jobs*) cat "$S/x_jobs" ;;
        *) cat "$S/x_runs" ;;
      esac >"\$o"; printf 200 ;;
  ratelimit-header) printf 'HTTP/2 403\r\nx-ratelimit-remaining: 0\r\nx-ratelimit-reset: 1796095201\r\n\r\n' >"\$d"; echo '{"message":"forbidden"}' >"\$o"; printf 403 ;;
  ratelimit-body) printf 'HTTP/2 429\r\n\r\n' >"\$d"; echo '{"message":"API rate limit exceeded for user ID 1."}' >"\$o"; printf 429 ;;
  forbidden) printf 'HTTP/2 403\r\nx-ratelimit-remaining: 4000\r\n\r\n' >"\$d"; echo '{"message":"Resource not accessible"}' >"\$o"; printf 403 ;;
  down) exit 6 ;;
esac
STUB
  chmod +x "$S/curl"
  # Per-case answers (globals set by the caller; defaults are an empty world).
  echo "${x_runners:-{\"runners\":[]\}}" >"$S/x_runners"
  echo "${x_jobs:-{\"jobs\":[]\}}" >"$S/x_jobs"
  echo "${x_runs:-{\"workflow_runs\":[]\}}" >"$S/x_runs"
  # systemctl stub: container@<name> is active unless named in $x_inactive.
  mkdir -p "$S/bin"
  cat >"$S/bin/systemctl" <<STUB
#!$bash_bin
case "\$1" in
  is-active) c=\${2#container@}; c=\${c%.service}
             case " ${x_inactive:-} " in *" \$c "*) echo inactive; exit 3 ;; *) echo active ;; esac ;;
  is-failed) exit 1 ;;
  show) date -u '+%a %Y-%m-%d %H:%M:%S UTC' ;;
esac
STUB
  chmod +x "$S/bin/systemctl"
  out=$(PATH="$S/bin:$PATH" EM_CI_CURL_STUB=$S/curl EM_CI_MONITOR_DRY_RUN=1 STATE_DIRECTORY=$S/state CREDENTIALS_DIRECTORY=$S/cred \
        EM_CI_REPO=o/r EM_CI_RUNNERS="${x_names:-}" EM_CI_CONTAINERS="${x_containers:-}" EM_CI_LABEL=em-ci EM_CI_LIGHT_LABEL=em-ci-light \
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

# --- The control-only runner, devbox-em-ci-3 --------------------------------------
rj() { # $1: em-ci-3 status, $2: em-ci-1 busy, $3: em-ci-1 labels json array
  jq -nc --arg s "$1" --argjson b "$2" --argjson l "$3" '{runners:[
    {id:11,name:"devbox-em-ci-1",status:"online",busy:$b,labels:($l|map({name:.}))},
    {id:13,name:"devbox-em-ci-3",status:$s,busy:false,labels:[{name:"self-hosted"},{name:"em-ci-control"}]}]}'
}
x_names="devbox-em-ci-1 devbox-em-ci-3"; x_containers="em-ci-1 em-ci-3"
x_runners=$(rj online false '["em-ci","em-ci-light"]'); run ok
check "em-ci-3: online runner and active container raise nothing" '! grep -qE "runner devbox-em-ci-3|container em-ci-3" <<<"$out"'
x_runners=$(rj offline false '["em-ci"]'); run ok
check "em-ci-3: an offline runner is reported" 'grep -q "runner devbox-em-ci-3 is offline" <<<"$out"'
x_runners=$(jq -c '.runners |= map(select(.id != 13))' <<<"$(rj online false '["em-ci"]')"); run ok
check "em-ci-3: an unregistered runner is reported" 'grep -q "runner devbox-em-ci-3 is missing" <<<"$out"'
x_runners=$(rj online false '["em-ci"]'); x_inactive="em-ci-3"; run ok
check "em-ci-3: a stopped container is reported" 'grep -q "container em-ci-3 is inactive" <<<"$out"'
check "em-ci-3: the running containers are not" '! grep -q "container em-ci-1 is" <<<"$out"'
unset x_inactive

# A queued em-ci job 30 min old; queue limit 20 min with an idle em-ci runner, backlog limit 60 without.
created=$(date -u -d '-30 min' +%Y-%m-%dT%H:%M:%SZ)
x_runs='{"workflow_runs":[{"id":5}]}'
x_jobs=$(jq -nc --arg c "$created" '{jobs:[{name:"Elixir",html_url:"u",status:"queued",created_at:$c,labels:["self-hosted","em-ci"]}]}')
x_runners=$(rj online false '["em-ci"]'); run ok
check "queue: an idle em-ci runner makes a 30-min-old em-ci job stuck" 'grep -q "em-ci job(s) queued >= 20 min" <<<"$out"'
x_runners=$(rj online true '["em-ci"]'); run ok
check "queue: an idle control-only runner is not em-ci capacity" '! grep -q "job(s) queued" <<<"$out"'
unset x_runs x_jobs x_runners x_names x_containers

if [ "$fail" -eq 0 ]; then echo "ALL PASS ($pass assertions)"; else echo "$fail FAILED, $pass passed"; exit 1; fi
