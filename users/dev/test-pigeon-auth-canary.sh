#!/usr/bin/env bash
# unwired-test(workstation-k7t4): genuinely live host state -- curls the running pigeon daemon on 127.0.0.1 and asserts endpoints are protected. Belongs to workstation-4ze8 as ALERTING, keeping this marker as the coverage claim
# Runtime regression guard for Pigeon Auth (dx8p Stage 1, Task 8)
#
# Asserts live-service property:
#   Pigeon anonymous endpoint protection (GET /sessions, GET /swarm/inbox, GET /route -> 401; GET /health -> 200).
#
# Usage:
#   bash users/dev/test-pigeon-auth-canary.sh
# Options via env:
#   PIGEON_URL (default: http://127.0.0.1:4731)
#   STRICT_AUTH (default: 1 if token present, or 1 if set; if no token and STRICT_AUTH=0, skips auth probes)

set -o errexit -o nounset -o pipefail

pigeon_url="${PIGEON_URL:-http://127.0.0.1:4731}"

fail=0
note() { printf 'ok: %s\n' "$1"; }
bad() { printf 'FAIL: %s\n' "$1"; fail=1; }

# Token / Back-compat detection
token_file="/run/secrets/pigeon_daemon_auth_token"
token_present=false
if [ -n "${PIGEON_DAEMON_AUTH_TOKEN:-}" ] || [ -f "$token_file" ]; then
  token_present=true
fi

# By default, run strict auth assertions if token is present or if STRICT_AUTH=1.
# If STRICT_AUTH is unset: default to 1 so explicit calls assert auth, but allow STRICT_AUTH=0 to skip on devbox/darwin.
strict_auth="${STRICT_AUTH:-1}"

echo "--- Pigeon Auth Runtime Guard ---"
echo "Target Pigeon:    $pigeon_url"

# -----------------------------------------------------------------------------
# Assertion Set: Pigeon Anonymous Auth Enforcement
# -----------------------------------------------------------------------------
echo "--- Assertion Set: Pigeon anonymous endpoint auth"

if [ "$token_present" = false ] && [ "$strict_auth" = "0" ]; then
  echo "SKIP: pigeon auth token not present (/run/secrets/pigeon_daemon_auth_token absent) and STRICT_AUTH=0."
  echo "      Skipping pigeon 401 auth assertion (unauthenticated back-compat mode)."
else
  probe_pigeon() {
    local path="$1"
    # Read-only GET request without Authorization header
    curl -s -o /dev/null -w "%{http_code}" --max-time 5 "${pigeon_url}${path}" || echo "000"
  }

  # (1a) Anonymous GET /sessions -> 401
  code="$(probe_pigeon "/sessions")"
  if [ "$code" = "401" ]; then
    note "anonymous GET /sessions returned 401 Unauthorized"
  else
    bad "anonymous GET /sessions returned $code, expected 401 (pigeon auth unauthenticated or regressed)"
  fi

  # (1b) Anonymous GET /swarm/inbox -> 401
  code="$(probe_pigeon "/swarm/inbox")"
  if [ "$code" = "401" ]; then
    note "anonymous GET /swarm/inbox returned 401 Unauthorized"
  else
    bad "anonymous GET /swarm/inbox returned $code, expected 401 (route left unprotected)"
  fi

  # (1c) Anonymous GET /route -> 401
  code="$(probe_pigeon "/route")"
  if [ "$code" = "401" ]; then
    note "anonymous GET /route returned 401 Unauthorized"
  else
    bad "anonymous GET /route returned $code, expected 401 (route left unprotected)"
  fi

  # (1d) Anonymous GET /health -> 200 (allowlist entry must stay open)
  code="$(probe_pigeon "/health")"
  if [ "$code" = "200" ]; then
    note "anonymous GET /health returned 200 OK (liveness probe open)"
  else
    bad "anonymous GET /health returned $code, expected 200 (liveness allowlist blocked or broken)"
  fi
fi

if [ "$fail" -eq 0 ]; then
  echo "ALL PASS"
  exit 0
else
  echo "SOME TESTS FAILED"
  exit 1
fi
