#!/usr/bin/env bash
# Mint a one-hour cut-down GitHub App installation token for lgtm-mono.
#
# Opt-in: exits 0 without minting when $CONFIG_FILE does not exist.
# When gcpProject and keySecret are configured in $CONFIG_FILE, reads secrets via gcloud and pipes
# the private key directly into node --key-stdin so it never touches disk.
# When keyFile is configured instead, invokes the minter directly.
#
# On failure the previous token stays until it expires; a failure pages through pigeon.
set -euo pipefail

SERVICE_DIR="${LGTM_MONO_SERVICE_DIR:-$HOME/.local/state/lgtm-mono-service}"
CONFIG_FILE="${LGTM_MONO_GITHUB_APP_CONFIG:-$HOME/.config/lgtm/github-app.json}"
PIGEON="${PIGEON_DAEMON_URL:-http://127.0.0.1:4731}"
TOOLING="${LGTM_MONO_TOOLING:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)}"
MINTER_JS="${LGTM_MONO_GITHUB_APP_MINTER_JS:-$TOOLING/libexec/lgtm-mono/dist/mintGithubAppToken.js}"
GCLOUD="${LGTM_MONO_GCLOUD_BIN:-gcloud}"

alert() {
  local text="lgtm-mono: could not mint the GitHub App installation token: $1. Reviews using this App token fail once the current token expires (within the hour)."
  echo "LGTM-ALERT: $text" >&2
  curl -s -m 10 -o /dev/null -X POST -H 'content-type: application/json' \
    --data "$(jq -n --arg t "$text" '{text:$t, severity:"error"}')" "$PIGEON/alert" || true
}

fail() { alert "$1"; exit 1; }

if [[ -e "$SERVICE_DIR/kill-switch.json" ]]; then
  echo "lgtm-mono mint-github-app: the kill switch is on ($SERVICE_DIR/kill-switch.json); not minting" >&2
  exit 0
fi

if [[ ! -e "$CONFIG_FILE" ]]; then
  echo "lgtm-mono mint-github-app: no config at $CONFIG_FILE; skipping" >&2
  exit 0
fi

umask 077

[[ -r "$CONFIG_FILE" ]] || fail "config file $CONFIG_FILE is not readable"
jq -e 'type == "object" and .version == 1' "$CONFIG_FILE" >/dev/null 2>&1 \
  || fail "config file $CONFIG_FILE is not a valid version 1 JSON object"
[[ -r "$MINTER_JS" ]] || fail "minter script $MINTER_JS is not readable"

gcp_project="$(jq -r '.gcpProject // empty' "$CONFIG_FILE")"
gcloud_account="$(jq -r '.gcloudAccount // empty' "$CONFIG_FILE")"
app_id_secret="$(jq -r '.appIdSecret // empty' "$CONFIG_FILE")"
key_secret="$(jq -r '.keySecret // empty' "$CONFIG_FILE")"
installation_id_secret="$(jq -r '.installationIdSecret // empty' "$CONFIG_FILE")"

if [[ -n "$gcp_project" && -n "$key_secret" ]]; then
  gcloud_args=(--project="$gcp_project")
  if [[ -n "$gcloud_account" ]]; then
    if [[ ! "$gcloud_account" =~ ^[[:graph:]]+$ ]]; then
      fail "gcloudAccount must be a non-empty printable string with no whitespace"
    fi
    gcloud_args+=(--account="$gcloud_account")
  fi
  extra_args=()
  if [[ -n "$app_id_secret" ]]; then
    if ! app_id="$("$GCLOUD" secrets versions access latest "${gcloud_args[@]}" --secret="$app_id_secret" | tr -d '[:space:]')"; then
      fail "failed to read appIdSecret from GCP Secret Manager"
    fi
    [[ -n "$app_id" ]] || fail "appIdSecret from GCP Secret Manager was empty"
    extra_args+=(--app-id "$app_id")
  fi
  if [[ -n "$installation_id_secret" ]]; then
    if ! inst_id="$("$GCLOUD" secrets versions access latest "${gcloud_args[@]}" --secret="$installation_id_secret" | tr -d '[:space:]')"; then
      fail "failed to read installationIdSecret from GCP Secret Manager"
    fi
    [[ -n "$inst_id" ]] || fail "installationIdSecret from GCP Secret Manager was empty"
    extra_args+=(--installation-id "$inst_id")
  fi
  if ! "$GCLOUD" secrets versions access latest "${gcloud_args[@]}" --secret="$key_secret" \
    | node "$MINTER_JS" --config "$CONFIG_FILE" --key-stdin "${extra_args[@]}" "$@"; then
    fail "gcloud secret access or token minting failed"
  fi
elif [[ -n "$gcp_project" || -n "$key_secret" ]]; then
  fail "gcpProject and keySecret must both be set when using GCP Secret Manager"
else
  if ! node "$MINTER_JS" --config "$CONFIG_FILE" "$@"; then
    fail "token minting failed"
  fi
fi
