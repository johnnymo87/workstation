#!/usr/bin/env bash
# The kill switch for lgtm-mono (lgtm-oqw2.35): stop every review, revoke what the reviews could
# use, and prove nothing still holds a live credential. The runbook that orders these steps, and
# says what each environment needs, is docs/kill-switch.md in the lgtm tree of the mono repo; this script is
# its host half. Run it on the host, as dev (not through sudo: the paths are dev's).
#
#   lgtm-mono-kill-switch stop [--reason TEXT]
#       Immediate. First writes $SERVICE_DIR/kill-switch.json (run.sh and the token mint then exit
#       0 without doing anything, so no restart, docker restart, switch, deploy or reboot brings
#       the container back), then stops lgtm-mono.service and kills its container (in-flight turns
#       die with it), stops the token timer, writes mono's goose-review-disabled.json if absent,
#       and deletes the minted Vertex token and the container's Slack token copy.
#   lgtm-mono-kill-switch resume
#       Undoes stop: removes only the flag stop wrote, starts the token timer and lgtm-mono.
#   lgtm-mono-kill-switch revoke-github [--execute] FILE...
#       Revokes GitHub tokens through GitHub's credential revocation API (POST /credentials/revoke,
#       which needs no auth and revokes classic and fine-grained PATs). Without --execute it only
#       says whose each token is. The owner is emailed. Irreversible: a revoked token is gone.
#   lgtm-mono-kill-switch revoke-slack [--execute] FILE
#       Revokes a Slack token with auth.revoke (test mode without --execute).
#   lgtm-mono-kill-switch probe [--github FILE]... [--slack FILE] [--feed NETRC]
#       A harmless read with every credential and a check of every review path. Exit 0 only if
#       everything is dead; "?" (could not tell) counts as not dead. Defaults: every PAT in the
#       tokens dir, the Slack bot token secret, the package-feed netrc.
#
# The package-feed PAT (Azure DevOps, Packaging Read, in $FEED_NETRC; bazel reads it through
# NETRC to fetch the private Maven artifacts) has no revocation API a PAT can call: revoke it in
# Azure DevOps, User settings > Personal access tokens, then probe.
#   lgtm-mono-kill-switch status
#       Prints kill-switch.json, or says the switch is off.
set -euo pipefail

SERVICE_DIR="${LGTM_MONO_SERVICE_DIR:-$HOME/.local/state/lgtm-mono-service}"
STATE_DIR="${LGTM_STATE_DIR:-$HOME/.local/state/lgtm}"
TOKENS_DIR="${LGTM_TOKENS_DIR:-$HOME/.config/lgtm/tokens}"
SLACK_SECRET="${LGTM_MONO_SLACK_SECRET:-/run/secrets/lgtm_slack_bot_token}"
GITHUB_API="${LGTM_KILL_GITHUB_API:-https://api.github.com}"
SLACK_API="${LGTM_KILL_SLACK_API:-https://slack.com/api}"
FEED_NETRC="${LGTM_MONO_FEED_NETRC:-$HOME/.config/lgtm/mono-feed/netrc}"
# The org config secret (JSON); only `probe` reads it, for lgtm_feed_url, inside cmd_probe.
ORG_CONFIG="${WORKSTATION_ORG_CONFIG:-/run/secrets/org_config}"
SUDO="${LGTM_KILL_SUDO-sudo -n}"   # set it empty to run without sudo
KILL_FILE="$SERVICE_DIR/kill-switch.json"
MONO_FLAG="$STATE_DIR/mono/goose-review-disabled.json"
TOKEN_FILE="$SERVICE_DIR/vertex/token.json"
MARK="lgtm-mono-kill-switch"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

die() { echo "kill-switch: $*" >&2; exit 1; }
say() { echo "kill-switch: $*"; }
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

[[ "$(id -u)" != 0 || -n "${LGTM_KILL_ALLOW_ROOT:-}" ]] || die "run as the service user, not root (the paths are under its HOME)"

# Prints a token file's expires_at if it is a number, else nothing.
token_expiry() { jq -er '.expires_at | numbers | floor' "$1" 2>/dev/null || true; }

# The unit's state; anything but inactive/failed (activating, an auto-restart wait, deactivating)
# is alive.
unit_state() { systemctl show -p ActiveState --value "$1" 2>/dev/null || echo unknown; }
unit_alive() { case "$(unit_state "$1")" in inactive|failed) return 1 ;; *) return 0 ;; esac; }

# Running lgtm-mono containers by name, or "?" if docker could not answer.
running_containers() {
  local out
  if out="$(docker ps --filter label=lgtm-mono=1 --format '{{.Names}}' 2>/dev/null)"; then
    echo "$out" | tr '\n' ' ' | sed 's/ *$//'
  else
    echo "?"
  fi
}

cmd_stop() {
  local reason="manual stop"
  while (( $# )); do
    case "$1" in
      --reason) reason="${2:?--reason needs text}"; shift ;;
      *) die "stop: unknown argument $1" ;;
    esac
    shift
  done
  umask 077
  mkdir -p "$SERVICE_DIR" || true
  # 1. The switch itself, before anything that can fail: run.sh only tests that it exists, and an
  #    empty file can usually be created even on a full disk. The record is written at the end.
  local prev='{}'
  if [[ -s "$KILL_FILE" ]] && jq -e 'type == "object"' "$KILL_FILE" >/dev/null 2>&1; then prev="$(cat "$KILL_FILE")"; fi
  [[ -e "$KILL_FILE" ]] || : >"$KILL_FILE" || say "WARNING: could not create $KILL_FILE; a restart would start reviews again"

  set +e
  # 2. The container. The unit's own stop drains for up to 40 minutes, so queue the stop (which
  #    suppresses Restart=) and kill the container under it, again until the unit is down, in case
  #    a start was in flight.
  $SUDO systemctl stop --no-block lgtm-mono.service || say "WARNING: could not ask systemd to stop lgtm-mono"
  local i c running warned=false
  for i in $(seq 1 60); do
    running="$(running_containers)"
    [[ "$running" == "?" && "$warned" == false ]] && { say "WARNING: docker ps failed"; warned=true; }
    for c in lgtm-mono lgtm-mono-dryrun; do
      if [[ " $running " == *" $c "* ]]; then
        docker kill "$c" >/dev/null 2>&1 && say "killed container $c"
      fi
    done
    if ! unit_alive lgtm-mono.service && [[ -z "$running" ]]; then break; fi
    sleep 1
  done
  unit_alive lgtm-mono.service && say "WARNING: lgtm-mono.service is still $(unit_state lgtm-mono.service)"
  running="$(running_containers)"
  [[ -n "$running" ]] && say "WARNING: still running: $running"

  # 3. Minting, then the credential copies.
  $SUDO systemctl stop lgtm-mono-token.timer lgtm-mono-token.service || say "WARNING: could not stop the token timer"
  local expiry prev_expiry
  expiry="$(token_expiry "$TOKEN_FILE")"
  prev_expiry="$(jq -er '.vertexTokenValidUntilEpoch | numbers' <<<"$prev" 2>/dev/null)"
  [[ -n "$prev_expiry" && ( -z "$expiry" || "$prev_expiry" -gt "$expiry" ) ]] && expiry="$prev_expiry"
  if [[ -e "$TOKEN_FILE" && -z "$(token_expiry "$TOKEN_FILE")" ]]; then
    say "WARNING: $TOKEN_FILE has no readable expiry; counting a token as live for an hour from its mtime"
    local m; m="$(stat -c %Y "$TOKEN_FILE" 2>/dev/null)"
    [[ -n "$m" ]] && (( m + 3600 > ${expiry:-0} )) && expiry=$((m + 3600))
  fi
  rm -f "$TOKEN_FILE" "$SERVICE_DIR/run/slack/token" || say "WARNING: could not delete the token copies"
  say "deleted the minted Vertex token and the container's Slack token copy"
  [[ -n "$expiry" ]] && say "the last Vertex token stays valid at Google until $(date -u -d "@$expiry" +%Y-%m-%dT%H:%M:%SZ); only revoking the host grant ends it sooner (runbook step 3)"

  # 4. Mono's own flag (belt and braces: launches refuse even if something starts the service by
  #    another route), then the record.
  mkdir -p "$(dirname "$MONO_FLAG")"
  local created_mono=false
  if ( set -o noclobber; jq -n --arg r "kill switch: $reason" --arg at "$(now_iso)" --arg by "$MARK" \
         '{reason:$r, at:$at, by:$by}' >"$MONO_FLAG" ) 2>/dev/null; then
    created_mono=true
  fi
  local mono_by
  mono_by="$(jq -r '.by // empty' "$MONO_FLAG" 2>/dev/null || true)"
  if [[ "$mono_by" == "kill-switch.sh" || "$mono_by" == "$MARK" ]]; then
    created_mono=true
  fi
  [[ "$(jq -r '.createdMonoFlag // false' <<<"$prev" 2>/dev/null)" == true ]] && created_mono=true
  jq -n --arg at "$(now_iso)" --arg r "$reason" --arg by "$MARK" --argjson cm "$created_mono" \
    --arg vu "${expiry:+$(date -u -d "@$expiry" +%Y-%m-%dT%H:%M:%SZ)}" --arg vue "$expiry" \
    '{at:$at, reason:$r, by:$by, createdMonoFlag:$cm,
      vertexTokenValidUntil:(if $vu == "" then null else $vu end),
      vertexTokenValidUntilEpoch:(if $vue == "" then null else ($vue|tonumber) end)}' >"$KILL_FILE.tmp" \
    && mv -f "$KILL_FILE.tmp" "$KILL_FILE" && say "wrote $KILL_FILE" \
    || say "WARNING: could not write the record into $KILL_FILE (the switch is still on while it exists)"
  set -e

  local next="lgtm-mono-kill-switch probe"
  say "stopped. Next: revoke the credentials (runbook steps 2-4; the package-feed PAT in Azure DevOps, User settings > Personal access tokens), then: $next"
}

cmd_resume() {
  [[ -e "$KILL_FILE" ]] || die "the kill switch is not on ($KILL_FILE absent)"
  local legacy created_mono
  legacy="$(jq -r '.legacy // false' "$KILL_FILE" 2>/dev/null || echo unknown)"
  created_mono="$(jq -r '.createdMonoFlag // false' "$KILL_FILE" 2>/dev/null || echo false)"
  [[ "$legacy" == unknown ]] && die "$KILL_FILE is unreadable; read it, then remove it and start the units by hand"
  [[ -s "$KILL_FILE" ]] || say "WARNING: the record is empty"
  if [[ "$legacy" == true ]]; then
    say "note: kill-switch.json had legacy: true, but lgtm-run no longer exists"
  fi
  local mono_by
  mono_by="$(jq -r '.by // empty' "$MONO_FLAG" 2>/dev/null || true)"
  if [[ "$created_mono" == true && ( "$mono_by" == "kill-switch.sh" || "$mono_by" == "$MARK" ) ]]; then
    rm -f "$MONO_FLAG"; say "removed $MONO_FLAG"
  elif [[ -e "$MONO_FLAG" ]]; then
    say "leaving $MONO_FLAG (stop did not write it, or it was rewritten since; read it before deleting it by hand)"
  fi
  rm -f "$KILL_FILE"
  say "removed $KILL_FILE"
  $SUDO systemctl start lgtm-mono-token.timer || say "WARNING: could not start the token timer"
  $SUDO systemctl start --no-block lgtm-mono.service || say "WARNING: could not start lgtm-mono"
  say "resumed (lgtm-mono mints a token if needed and starts; check: journalctl -u lgtm-mono -f)"
}

# Reads a token file into the named variable without echoing it.
read_token() { local -n _out="$1"; _out="$(tr -d '[:space:]' <"$2")"; [[ -n "$_out" ]] || die "$2 is empty"; }

# GET /user; prints the body, a newline and the HTTP code (000 if curl failed).
github_user() {
  local tok="$1"
  # The header goes in on stdin so the token never sits in curl's argv.
  printf 'Authorization: token %s\n' "$tok" \
    | curl -sS -m 20 -w '\n%{http_code}' -H @- -H 'Accept: application/vnd.github+json' "$GITHUB_API/user" 2>/dev/null \
    || printf '\n000'
}

# A Slack Web API call; extra curl arguments follow the path.
slack_call() {
  local tok="$1" path="$2"; shift 2
  printf 'Authorization: Bearer %s\n' "$tok" \
    | curl -sS -m 20 -X POST -H @- "$@" "$SLACK_API/$path" 2>/dev/null || echo '{}'
}

cmd_revoke_github() {
  local execute=false files=()
  while (( $# )); do
    case "$1" in
      --execute) execute=true ;;
      *) files+=("$1") ;;
    esac
    shift
  done
  (( ${#files[@]} )) || die "revoke-github: name the token files"
  local f tok out code toks=()
  for f in "${files[@]}"; do
    read_token tok "$f"
    out="$(github_user "$tok")"; code="${out##*$'\n'}"
    if [[ "$code" == 200 ]]; then
      say "$f: live, login $(jq -r .login <<<"${out%$'\n'*}")"
    else
      say "$f: GET /user answered $code"
    fi
    toks+=("$tok")
  done
  if [[ "$execute" != true ]]; then
    say "dry run: nothing revoked (pass --execute to revoke ${#toks[@]} token(s))"
    return 0
  fi
  code="$(printf '%s\n' "${toks[@]}" | jq -R . | jq -sc '{credentials: .}' \
    | curl -sS -m 30 -o /dev/null -w '%{http_code}' -X POST -H 'Accept: application/vnd.github+json' \
        -H 'Content-Type: application/json' -H 'X-GitHub-Api-Version: 2022-11-28' \
        --data-binary @- "$GITHUB_API/credentials/revoke" 2>/dev/null || true)"
  [[ "$code" == 202 ]] || die "POST /credentials/revoke answered ${code:-nothing (curl failed)}; nothing is known to be revoked"
  say "revocation accepted (202) for ${#toks[@]} token(s); GitHub revokes asynchronously, so probe after a minute"
}

cmd_revoke_slack() {
  local execute=false file=""
  while (( $# )); do
    case "$1" in
      --execute) execute=true ;;
      *) file="$1" ;;
    esac
    shift
  done
  [[ -n "$file" ]] || die "revoke-slack: name the token file"
  local tok resp
  read_token tok "$file"
  if [[ "$execute" == true ]]; then
    resp="$(slack_call "$tok" auth.revoke)"
  else
    resp="$(slack_call "$tok" auth.revoke --data test=1)"
  fi
  say "auth.revoke$([[ "$execute" == true ]] || echo ' (test mode)'): $(jq -c '{ok, revoked, error}' <<<"$resp" 2>/dev/null || echo "$resp")"
  [[ "$(jq -r .ok <<<"$resp" 2>/dev/null)" == true ]] || die "auth.revoke failed"
  if [[ "$execute" != true && "$(jq -r .revoked <<<"$resp")" != false ]]; then
    die "test mode answered revoked=$(jq -r .revoked <<<"$resp"); check the token"
  fi
}

# --- probe -----------------------------------------------------------------------------------
fails=0
row() { printf '%-6s %s\n' "$1" "$2"; [[ "$1" == dead ]] || fails=$((fails + 1)); }

# Prints the URL of a harmless authenticated read on the private Maven feed (the artifact whose fetch
# needs it): LGTM_KILL_FEED_URL, else lgtm_feed_url from the org config secret. Fails, printing
# nothing, if neither gives one. Never call it at top level: stop and resume must not need the secret.
feed_probe_url() {
  if [[ -n "${LGTM_KILL_FEED_URL:-}" ]]; then printf '%s' "$LGTM_KILL_FEED_URL"; return 0; fi
  jq -er '.lgtm_feed_url | strings | select(length > 0)' "$ORG_CONFIG" 2>/dev/null
}

cmd_probe() {
  local gh_files=() slack_file="$SLACK_SECRET" feed_file="$FEED_NETRC"
  while (( $# )); do
    case "$1" in
      --github) gh_files+=("${2:?--github needs a file}"); shift ;;
      --slack) slack_file="${2:?--slack needs a file}"; shift ;;
      --feed) feed_file="${2:?--feed needs a netrc file}"; shift ;;
      *) die "probe: unknown argument $1" ;;
    esac
    shift
  done
  if (( ${#gh_files[@]} == 0 )); then
    shopt -s nullglob; gh_files=("$TOKENS_DIR"/*.pat); shopt -u nullglob
  fi

  if [[ ! -e "$KILL_FILE" ]]; then
    row LIVE "kill switch off: any restart starts reviews again"
  elif jq -e 'type == "object"' "$KILL_FILE" >/dev/null 2>&1; then
    row dead "kill switch on ($KILL_FILE)"
  else
    row "?" "kill switch on but its record is unreadable, so the last Vertex token's expiry is unknown"
  fi
  local running u st
  running="$(running_containers)"
  case "$running" in
    "") row dead "no lgtm-mono container running" ;;
    "?") row "?" "docker ps failed" ;;
    *) row LIVE "containers running: $running" ;;
  esac
  for u in lgtm-mono.service lgtm-mono-token.timer; do
    st="$(unit_state "$u")"
    case "$st" in inactive|failed) row dead "$u is $st" ;; unknown) row "?" "$u: systemctl failed" ;; *) row LIVE "$u is $st" ;; esac
  done
  [[ -e "$MONO_FLAG" ]] && row dead "mono goose reviews disabled ($MONO_FLAG)" || row LIVE "no $MONO_FLAG"

  # Vertex: the minted token, and the last one stop deleted, are valid at Google until they expire.
  local now exp="" e
  now="$(date +%s)"
  if [[ -e "$TOKEN_FILE" ]]; then
    e="$(token_expiry "$TOKEN_FILE")"
    [[ -n "$e" ]] && exp="$e" || row "?" "Vertex: $TOKEN_FILE has no readable expiry"
  fi
  e="$(jq -er '.vertexTokenValidUntilEpoch | numbers' "$KILL_FILE" 2>/dev/null || true)"
  [[ -n "$e" && ( -z "$exp" || "$e" -gt "$exp" ) ]] && exp="$e"
  if [[ -n "$exp" && "$exp" -gt "$now" ]]; then
    row LIVE "Vertex: the last minted token is valid at Google until $(date -u -d "@$exp" +%Y-%m-%dT%H:%M:%SZ)"
  else
    row dead "Vertex: no unexpired minted token"
  fi

  local f tok out code
  (( ${#gh_files[@]} )) || row "?" "GitHub: no token file probed (pass --github FILE for each revoked token)"
  for f in "${gh_files[@]}"; do
    read_token tok "$f"
    out="$(github_user "$tok")"; code="${out##*$'\n'}"
    case "$code" in
      401) row dead "GitHub $f: 401 $(jq -r '.message // empty' <<<"${out%$'\n'*}" 2>/dev/null)" ;;
      200) row LIVE "GitHub $f: live, login $(jq -r .login <<<"${out%$'\n'*}")" ;;
      *) row "?" "GitHub $f: GET /user answered $code" ;;
    esac
  done

  if [[ -r "$slack_file" ]]; then
    read_token tok "$slack_file"
    out="$(slack_call "$tok" auth.test)"
    case "$(jq -r 'if .ok == true then "ok" else (.error // "none") end' <<<"$out" 2>/dev/null)" in
      ok) row LIVE "Slack $slack_file: live" ;;
      invalid_auth|token_revoked|account_inactive|not_authed|token_expired) row dead "Slack $slack_file: $(jq -r .error <<<"$out")" ;;
      *) row "?" "Slack $slack_file: auth.test answered $(jq -c . <<<"$out" 2>/dev/null || echo "$out")" ;;
    esac
  else
    row "?" "Slack: $slack_file is not readable"
  fi

  # The PAT goes as an explicit Basic header on stdin (never argv), so a credential that was
  # never sent cannot pass for a revoked one: ADO answers an anonymous request 401 too. Only a
  # 401 to a presented credential is dead; 203 (ADO's anonymous sign-in page) is not an answer.
  local feed_url=""
  if ! feed_url="$(feed_probe_url)"; then
    feed_url=""
    row "?" "package feed: no feed URL (lgtm_feed_url in $ORG_CONFIG is missing, unreadable or invalid, and LGTM_KILL_FEED_URL is not set); the feed request was skipped"
  fi
  if [[ -z "$feed_url" ]]; then
    :
  elif [[ -r "$feed_file" ]]; then
    local feed_host feed_login feed_pass
    feed_host="${feed_url#https://}"; feed_host="${feed_host%%/*}"
    read -r feed_login feed_pass < <(awk -v h="$feed_host" '
      { for (i = 1; i <= NF; i++) {
          if ($i == "machine") { m = ($(i+1) == h) }
          else if (m && $i == "login") l = $(i+1)
          else if (m && $i == "password") p = $(i+1) } }
      END { if (p != "") print (l == "" ? "x" : l), p }' "$feed_file" 2>/dev/null) || true
    if [[ -z "${feed_pass:-}" ]]; then
      row "?" "package feed $feed_file: no password for $feed_host"
    else
      code="$(printf 'Authorization: Basic %s\n' "$(printf '%s:%s' "$feed_login" "$feed_pass" | base64 -w0)" \
        | curl -sS -m 20 -o /dev/null -w '%{http_code}' -H @- "$feed_url" 2>/dev/null || true)"
      case "${code:-000}" in
        200) row LIVE "package feed $feed_file: live" ;;
        401) row dead "package feed $feed_file: 401" ;;
        *) row "?" "package feed $feed_file: answered ${code:-nothing}" ;;
      esac
    fi
    feed_login=; feed_pass=
  else
    row "?" "package feed: $feed_file is not readable"
  fi

  if (( fails )); then
    say "$fails check(s) not dead"
    return 1
  fi
  say "every check dead"
}

cmd_status() {
  if [[ -e "$KILL_FILE" ]]; then jq . "$KILL_FILE" 2>/dev/null || say "on ($KILL_FILE exists, unreadable)"; else say "off ($KILL_FILE absent)"; fi
}

sub="${1:-}"; shift || true
case "$sub" in
  stop) cmd_stop "$@" ;;
  resume) cmd_resume "$@" ;;
  revoke-github) cmd_revoke_github "$@" ;;
  revoke-slack) cmd_revoke_slack "$@" ;;
  probe) cmd_probe "$@" ;;
  status) cmd_status "$@" ;;
  *) die "usage: lgtm-mono-kill-switch stop [--reason TEXT] | resume | revoke-github [--execute] FILE... | revoke-slack [--execute] FILE | probe [--github FILE]... [--slack FILE] [--feed NETRC] | status" ;;
esac
