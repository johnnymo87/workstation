#!/usr/bin/env bash
# Mint a one-hour Google access token for the lgtm-mono container's review turns (lgtm-oqw2.20,
# port plan §12: "a one-hour Vertex access token minted per cycle, never the refresh token").
#
# Runs on the HOST, as dev, from a timer more often than the token's hour. It exchanges the host
# ADC refresh token (never copied anywhere) for an access token with the cloud-platform scope and
# writes {access_token, expires_at} atomically into the directory the container mounts read-only
# at /run/lgtm-mono/vertex. The container's token-stub.mjs serves it to goose.
#
# On failure the previous token stays until it expires; turns then fail closed. A failure pages
# through pigeon (the host can reach it; the container cannot).
set -euo pipefail

SERVICE_DIR="${LGTM_MONO_SERVICE_DIR:-$HOME/.local/state/lgtm-mono-service}"
ADC="${LGTM_MONO_ADC:-$HOME/.config/gcloud/application_default_credentials.json}"
OUT_DIR="$SERVICE_DIR/vertex"
PIGEON="${PIGEON_DAEMON_URL:-http://127.0.0.1:4731}"

alert() {
  local text="lgtm-mono: could not mint the Vertex access token for review turns: $1. Turns fail once the current token expires (within the hour)."
  echo "LGTM-ALERT: $text" >&2
  curl -s -m 10 -o /dev/null -X POST -H 'content-type: application/json' \
    --data "$(jq -n --arg t "$text" '{text:$t, severity:"error"}')" "$PIGEON/alert" || true
}

fail() { alert "$1"; exit 1; }

if [[ -e "$SERVICE_DIR/kill-switch.json" ]]; then
  echo "lgtm-mono mint: the kill switch is on ($SERVICE_DIR/kill-switch.json); not minting" >&2
  exit 0
fi

umask 077
mkdir -p "$OUT_DIR"
chmod 0700 "$SERVICE_DIR" "$OUT_DIR"

[[ -r "$ADC" ]] || fail "ADC file $ADC is not readable"
[[ "$(jq -r .type "$ADC")" == "authorized_user" ]] || fail "ADC file $ADC is not an authorized_user credential"

resp="$(jq -j '"client_id=\(.client_id|@uri)&client_secret=\(.client_secret|@uri)&refresh_token=\(.refresh_token|@uri)&grant_type=refresh_token&scope=\("https://www.googleapis.com/auth/cloud-platform"|@uri)"' "$ADC" \
  | curl -sS -m 30 --fail-with-body -X POST -H 'content-type: application/x-www-form-urlencoded' \
      --data-binary @- https://oauth2.googleapis.com/token)" || fail "token endpoint refused: $(jq -r ".error // empty" <<<"$resp" 2>/dev/null)"

now="$(date +%s)"
doc="$(jq -c --argjson now "$now" 'select(.access_token and .expires_in) | {access_token, expires_at: ($now + .expires_in), minted_at: $now}' <<<"$resp")"
[[ -n "$doc" ]] || fail "token endpoint answered without access_token/expires_in"

tmp="$(mktemp "$OUT_DIR/.token.XXXXXX")"
printf '%s\n' "$doc" >"$tmp"
chmod 0600 "$tmp"
mv -f "$tmp" "$OUT_DIR/token.json"
echo "mint-vertex-token: minted, expires_at=$(jq -r .expires_at <<<"$doc")"
