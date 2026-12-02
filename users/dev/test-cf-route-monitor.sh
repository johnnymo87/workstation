#!/usr/bin/env bash
# Hermetic tests for users/dev/cf-route-monitor.sh (bead workstation-dkts.2).
# curl and ip are stubs on PATH; no network, no pigeon, no real clock.
# Run: bash users/dev/test-cf-route-monitor.sh
# Pinned in flake.nix as checks.cf-route-monitor-tests ("ALL PASS (N assertions)").
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=${CF_ROUTE_MONITOR_BIN:-$HERE/cf-route-monitor.sh}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
STUB=$T/stub
mkdir -p "$STUB/bin"

pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1" >&2; }
eq() { # eq DESC EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then ok; else bad "$1: expected [$2] got [$3]"; fi
}

# --- stubs --------------------------------------------------------------------
# curl stub. Probe calls (URL contains cdn-cgi) read $STUB/v4 or $STUB/v6, one
# line "RC|NAMELOOKUP CONNECT TOTAL HTTP|COLO"; alert calls (URL ends /alert)
# append the -d body (and any Authorization header) to $STUB/alerts.log and
# succeed unless $STUB/alert_fail exists. Every call is counted per kind.
cat >"$STUB/bin/curl" <<'STUBEOF'
#!/usr/bin/env bash
out="" ; data="" ; fam="" ; url="" ; auth="" ; noproxy=0
while [ $# -gt 0 ]; do
  case "$1" in
    -4) fam=4 ;; -6) fam=6 ;;
    --noproxy) [ "$2" = '*' ] && noproxy=1; shift ;;
    -o) out=$2; shift ;;
    -d) data=$2; shift ;;
    -H) case "$2" in Authorization:*) auth=$2 ;; esac; shift ;;
    -w|-m|--connect-timeout) shift ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
case "$url" in
  */alert)
    echo x >>"$STUB/alert_calls"
    if [ -e "$STUB/alert_timeout" ]; then exit 28; fi
    if [ -e "$STUB/alert_fail" ]; then exit 22; fi
    printf '%s\n' "$data" >>"$STUB/alerts.log"
    [ -n "$auth" ] && printf '%s\n' "$auth" >>"$STUB/auth.log"
    exit 0 ;;
  *cdn-cgi*)
    echo "$fam" >>"$STUB/probe_calls"
    [ "$noproxy" = 1 ] || echo "$fam" >>"$STUB/proxied_probes"
    IFS='|' read -r rc timing colo <"$STUB/v$fam"
    if [ -n "$out" ]; then
      if [ "$rc" = 0 ]; then printf 'fl=1\nip=1.2.3.4\ncolo=%s\nhttp=2\n' "$colo" >"$out"; else : >"$out"; fi
    fi
    printf '%s' "$timing"
    exit "$rc" ;;
esac
exit 99
STUBEOF
cat >"$STUB/bin/ip" <<'STUBEOF'
#!/usr/bin/env bash
# ip -6 route get ADDR
[ -e "$STUB/has_v6" ]
STUBEOF
# No /usr/bin/env in the nix sandbox: point the stubs at this bash.
sed -i "1s|.*|#!$BASH|" "$STUB/bin/curl" "$STUB/bin/ip"
chmod +x "$STUB/bin/curl" "$STUB/bin/ip"

export STUB
export CF_ROUTE_ALERT_URL=http://127.0.0.1:4731/alert
export CF_ROUTE_PROBE_URL=https://api.anthropic.com/cdn-cgi/trace
export CF_ROUTE_TOKEN_FILE=$T/no-token
export STATE_DIR=$T/state

OK_V4='0|0.010000 0.050000 0.120000 200|AMS'
FAIL_V4='28|0.010000 0.000000 10.000000 000|'

# run_once TS V4SPEC [V6SPEC]
run_once() {
  local ts=$1
  echo "$2" >"$STUB/v4"
  [ -n "${3:-}" ] && echo "$3" >"$STUB/v6"
  CF_ROUTE_NOW=$ts PATH="$STUB/bin:$PATH" bash "$SCRIPT" 2>>"$T/stderr"
  LAST_RC=$?
}
reset() { rm -rf "$STATE_DIR" "$STUB/alerts.log" "$STUB/alert_calls" "$STUB/probe_calls" "$STUB/alert_fail" "$STUB/alert_timeout" "$STUB/proxied_probes" "$STUB/has_v6" "$STUB/auth.log"; }
alerts() { [ -f "$STUB/alerts.log" ] && wc -l <"$STUB/alerts.log" | tr -d ' ' || echo 0; }
alert_calls() { [ -f "$STUB/alert_calls" ] && wc -l <"$STUB/alert_calls" | tr -d ' ' || echo 0; }
last_log() { tail -n 1 "$STATE_DIR/log.jsonl"; }
st() { jq -r "$1" "$STATE_DIR/state.json"; }

# --- 1. one healthy probe -------------------------------------------------------
reset
run_once 2026-12-02T10:00:00Z "$OK_V4"
eq "healthy run exits 0" 0 "$LAST_RC"
eq "log has one line" 1 "$(wc -l <"$STATE_DIR/log.jsonl" | tr -d ' ')"
eq "log ts" 2026-12-02T10:00:00Z "$(last_log | jq -r .ts)"
eq "v4 ok" true "$(last_log | jq -r .v4.ok)"
eq "v4 connect_ms excludes DNS" 40 "$(last_log | jq -r .v4.connect_ms)"
eq "v4 total_ms" 120 "$(last_log | jq -r .v4.total_ms)"
eq "v4 colo" AMS "$(last_log | jq -r .v4.colo)"
eq "v4 curl_rc" 0 "$(last_log | jq -r .v4.curl_rc)"
eq "v4 http" 200 "$(last_log | jq -r .v4.http)"
eq "v6 null without a v6 route" null "$(last_log | jq -c .v6)"
eq "v6 never probed without a route" "4" "$(tr -d '\n' <"$STUB/probe_calls")"
eq "healthy: no alert" 0 "$(alerts)"
eq "last_ok_colo kept" AMS "$(st .last_ok_colo)"

# --- 2. failure shapes ----------------------------------------------------------
run_once 2026-12-02T10:00:30Z "$FAIL_V4"
eq "failed probe exits 0" 0 "$LAST_RC"
eq "fail: ok false" false "$(last_log | jq -r .v4.ok)"
eq "fail: curl_rc recorded" 28 "$(last_log | jq -r .v4.curl_rc)"
eq "fail: colo empty" "" "$(last_log | jq -r .v4.colo)"
eq "fail: connect_ms null when never connected" null "$(last_log | jq -c .v4.connect_ms)"
eq "one failure: no alert" 0 "$(alerts)"
eq "one failure: not in episode" false "$(st .in_episode)"

reset
run_once 2026-12-02T10:00:00Z '0|0.010000 0.050000 0.120000 503|'
eq "http 503 is not ok" false "$(last_log | jq -r .v4.ok)"
eq "http 503 recorded" 503 "$(last_log | jq -r .v4.http)"
eq "http 503 curl_rc 0" 0 "$(last_log | jq -r .v4.curl_rc)"

# --- 3. a lone failure between oks never opens an episode ----------------------------
reset
run_once 2026-12-02T10:00:00Z "$OK_V4"
run_once 2026-12-02T10:00:30Z "$FAIL_V4"
run_once 2026-12-02T10:01:00Z "$OK_V4"
run_once 2026-12-02T10:01:30Z "$FAIL_V4"
eq "non-consecutive failures: no alert" 0 "$(alerts)"
eq "non-consecutive failures: no episode" false "$(st .in_episode)"
eq "consecutive_fail restarts at 1" 1 "$(st .consecutive_fail)"

# --- 4. episode opens on 2 consecutive failures, once --------------------------------
reset
run_once 2026-12-02T10:00:00Z "$OK_V4"
run_once 2026-12-02T10:00:30Z "$FAIL_V4"
run_once 2026-12-02T10:01:00Z "$FAIL_V4"
eq "two failures: one alert" 1 "$(alerts)"
eq "two failures: in episode" true "$(st .in_episode)"
eq "episode_start is the FIRST failure" 2026-12-02T10:00:30Z "$(st .episode_start)"
eq "alert severity warning" warning "$(jq -r .severity "$STUB/alerts.log")"
eq "alert body has only text+severity" "severity,text" "$(jq -r 'keys | join(",")' "$STUB/alerts.log")"
want='devbox: api.anthropic.com unreachable (2 consecutive failed connects; colo before failure: AMS). Runbook: bd show workstation-dkts.3'
eq "alert text" "$want" "$(jq -r .text "$STUB/alerts.log")"
eq "delivered alert cleared from state" null "$(st .alert_pending)"
run_once 2026-12-02T10:01:30Z "$FAIL_V4"
run_once 2026-12-02T10:02:00Z "$FAIL_V4"
eq "more failures: still one alert" 1 "$(alerts)"
eq "episode fail count" 4 "$(st .episode_fail_count)"

# --- 5. recovery needs 10 consecutive oks --------------------------------------------
for i in 0 1 2 3 4 5 6 7 8; do
  run_once "2026-12-02T10:0$((3 + i / 2)):$((i % 2 * 3))0Z" "0|0.01 0.05 0.12 200|DME"
done
eq "9 oks: still in episode" true "$(st .in_episode)"
eq "9 oks: no recovery alert yet" 1 "$(alerts)"
run_once 2026-12-02T10:07:30Z '0|0.01 0.05 0.12 200|FRA'
eq "10th ok: recovered" false "$(st .in_episode)"
eq "recovery alert sent" 2 "$(alerts)"
eq "recovery severity info" info "$(tail -n 1 "$STUB/alerts.log" | jq -r .severity)"
want='devbox: api.anthropic.com route recovered; episode 2026-12-02T10:00:30Z-2026-12-02T10:07:30Z (7m0s), 4 failed probes, colos seen: DME, FRA'
eq "recovery text" "$want" "$(tail -n 1 "$STUB/alerts.log" | jq -r .text)"
eq "episode fields reset" "0 0" "$(st '"\(.episode_fail_count) \(.colos_seen | length)"')"

# A failure inside the recovery window restarts the ok count (stays in episode).
reset
run_once 2026-12-02T11:00:00Z "$FAIL_V4"
run_once 2026-12-02T11:00:30Z "$FAIL_V4"
for i in 1 2 3 4 5 6 7 8 9; do run_once 2026-12-02T11:01:00Z "$OK_V4"; done
run_once 2026-12-02T11:05:00Z "$FAIL_V4"
for i in 1 2 3 4 5 6 7 8 9; do run_once 2026-12-02T11:06:00Z "$OK_V4"; done
eq "fail resets ok streak: still in episode" true "$(st .in_episode)"
eq "fail resets ok streak: only the start alert" 1 "$(alerts)"
eq "failure with no earlier ok: colo before failure unknown" "unknown" \
  "$(head -n 1 "$STUB/alerts.log" | jq -r '.text | capture("colo before failure: (?<c>[^)]*)\\)").c')"

# --- 6. undelivered alerts are retried until sent ------------------------------------
reset
touch "$STUB/alert_fail"
run_once 2026-12-02T12:00:00Z "$OK_V4"
run_once 2026-12-02T12:00:30Z "$FAIL_V4"
run_once 2026-12-02T12:01:00Z "$FAIL_V4"
eq "undelivered: exit 0" 0 "$LAST_RC"
eq "undelivered: kept pending" warning "$(st .alert_pending.severity)"
eq "undelivered: one attempt so far" 1 "$(alert_calls)"
run_once 2026-12-02T12:01:30Z "$FAIL_V4"
eq "undelivered: retried on next run" 2 "$(alert_calls)"
eq "undelivered: still pending" warning "$(st .alert_pending.severity)"
rm "$STUB/alert_fail"
run_once 2026-12-02T12:02:00Z "$FAIL_V4"
eq "retry delivered" 1 "$(alerts)"
eq "delivered text is the original start alert" "warning" "$(jq -r .severity "$STUB/alerts.log")"
eq "pending cleared after delivery" null "$(st .alert_pending)"
run_once 2026-12-02T12:02:30Z "$FAIL_V4"
eq "no resend after delivery" 1 "$(alerts)"

# --- 7. newer alert replaces an undelivered older one --------------------------------
reset
touch "$STUB/alert_fail"
run_once 2026-12-02T13:00:00Z "$OK_V4"
run_once 2026-12-02T13:00:30Z "$FAIL_V4"
run_once 2026-12-02T13:01:00Z "$FAIL_V4"
for i in 1 2 3 4 5 6 7 8 9 10; do run_once 2026-12-02T13:05:00Z "$OK_V4"; done
eq "replaced: pending is the recovery" info "$(st .alert_pending.severity)"
want='devbox: api.anthropic.com route recovered; episode 2026-12-02T13:00:30Z-2026-12-02T13:05:00Z (4m30s), 2 failed probes, colos seen: AMS (start alert was not delivered)'
eq "replaced: recovery notes undelivered start" "$want" "$(st .alert_pending.text)"
rm "$STUB/alert_fail"
run_once 2026-12-02T13:05:30Z "$OK_V4"
eq "replaced: only the recovery is ever sent" 1 "$(alerts)"
eq "replaced: delivered one is the recovery" info "$(jq -r .severity "$STUB/alerts.log")"

# A delivered start alert yields a plain recovery text (no note).
reset
run_once 2026-12-02T14:00:00Z "$FAIL_V4"
run_once 2026-12-02T14:00:30Z "$FAIL_V4"
touch "$STUB/alert_fail"
for i in 1 2 3 4 5 6 7 8 9 10; do run_once 2026-12-02T14:01:00Z "$OK_V4"; done
eq "delivered start: recovery has no note" 0 \
  "$(st .alert_pending.text | grep -c 'not delivered')"

# --- 8. bearer token --------------------------------------------------------------------
reset
echo s3cret >"$T/token"
CF_ROUTE_TOKEN_FILE=$T/token run_once 2026-12-02T15:00:00Z "$FAIL_V4"
CF_ROUTE_TOKEN_FILE=$T/token run_once 2026-12-02T15:00:30Z "$FAIL_V4"
eq "alert carries the bearer token" "Authorization: Bearer s3cret" "$(cat "$STUB/auth.log")"
eq "token never lands in the log or state" 0 "$(cat "$STATE_DIR"/* | grep -c s3cret)"

# --- 9. v6 only with a v6 route ---------------------------------------------------------
reset
touch "$STUB/has_v6"
run_once 2026-12-02T16:00:00Z "$OK_V4" '0|0.001000 0.021000 0.050000 200|LHR'
eq "v6 probed when routable" "4 6" "$(tr '\n' ' ' <"$STUB/probe_calls" | sed 's/ $//')"
eq "v6 ok" true "$(last_log | jq -r .v6.ok)"
eq "v6 connect_ms" 20 "$(last_log | jq -r .v6.connect_ms)"
eq "v6 colo" LHR "$(last_log | jq -r .v6.colo)"
run_once 2026-12-02T16:00:30Z "$OK_V4" '28|0.001000 0.000000 10.000000 000|'
eq "v6 failure recorded" false "$(last_log | jq -r .v6.ok)"
run_once 2026-12-02T16:01:00Z "$OK_V4" '28|0.001000 0.000000 10.000000 000|'
eq "v6 failures never open an episode" false "$(st .in_episode)"
eq "v6 failures never alert" 0 "$(alerts)"

# --- 10. rotation -------------------------------------------------------------------------
reset
mkdir -p "$STATE_DIR"
truncate -s 21M "$STATE_DIR/log.jsonl"
echo old >"$STATE_DIR/log.jsonl.1"
run_once 2026-12-02T17:00:00Z "$OK_V4"
eq "rotated: .1 holds the big log" 22020 "$(( $(stat -c %s "$STATE_DIR/log.jsonl.1") / 1000 ))"
eq "rotated: old .1 overwritten" 0 "$(grep -c '^old$' "$STATE_DIR/log.jsonl.1")"
eq "rotated: fresh log has one line" 1 "$(wc -l <"$STATE_DIR/log.jsonl" | tr -d ' ')"
run_once 2026-12-02T17:00:30Z "$OK_V4"
eq "no rotation under the limit" 2 "$(wc -l <"$STATE_DIR/log.jsonl" | tr -d ' ')"

# --- 11. robustness -----------------------------------------------------------------------
reset
mkdir -p "$STATE_DIR"
echo 'not json{' >"$STATE_DIR/state.json"
run_once 2026-12-02T18:00:00Z "$FAIL_V4"
eq "corrupt state: recovers, exit 0" 0 "$LAST_RC"
eq "corrupt state: restarted counters" 1 "$(st .consecutive_fail)"

reset
echo file >"$T/afile"
STATE_DIR=$T/afile/sub run_once 2026-12-02T18:00:00Z "$OK_V4"
eq "unwritable state dir: exit 1" 1 "$LAST_RC"

reset
mkdir -p "$STATE_DIR"
# Real clock when CF_ROUTE_NOW is unset.
echo "$OK_V4" >"$STUB/v4"
PATH="$STUB/bin:$PATH" bash "$SCRIPT" 2>>"$T/stderr"
eq "real timestamp is ISO UTC" 1 "$(last_log | jq -r '.ts | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$") | if . then 1 else 0 end')"
eq "no body temp files left behind" 0 "$(find "$STATE_DIR" -name 'body.*' | wc -l | tr -d ' ')"

# --- 12. probes always bypass any proxy ------------------------------------------------
reset
touch "$STUB/has_v6"
run_once 2026-12-02T19:00:00Z "$OK_V4" "$OK_V4"
eq "both probes ran" 2 "$(wc -l <"$STUB/probe_calls" | tr -d ' ')"
eq "no probe without --noproxy '*'" 0 "$( [ -f "$STUB/proxied_probes" ] && wc -l <"$STUB/proxied_probes" | tr -d ' ' || echo 0)"

# --- 13. stale counters do not carry over a gap -----------------------------------------
reset
run_once 2026-12-02T20:00:00Z "$OK_V4"
run_once 2026-12-02T20:00:30Z "$FAIL_V4"
# Six minutes later (reboot): one more failure is NOT "2 consecutive".
run_once 2026-12-02T20:06:30Z "$FAIL_V4"
eq "gap: no episode from a stale failure" false "$(st .in_episode)"
eq "gap: counter restarted" 1 "$(st .consecutive_fail)"
eq "gap: first_fail_ts is the post-gap failure" 2026-12-02T20:06:30Z "$(st .first_fail_ts)"
eq "gap: no alert" 0 "$(alerts)"
run_once 2026-12-02T20:07:00Z "$FAIL_V4"
eq "gap: episode starts at the post-gap failure" 2026-12-02T20:06:30Z "$(st .episode_start)"
# An open episode survives a gap and still needs 10 OKs to close.
run_once 2026-12-02T20:20:00Z "$OK_V4"
eq "gap: open episode kept" true "$(st .in_episode)"

# --- 14. alert timeout = outcome unknown: back off 5 minutes --------------------------
reset
touch "$STUB/alert_timeout"
run_once 2026-12-02T21:00:00Z "$FAIL_V4"
run_once 2026-12-02T21:00:30Z "$FAIL_V4"
eq "timeout: one attempt" 1 "$(alert_calls)"
eq "timeout: still pending" warning "$(st .alert_pending.severity)"
eq "timeout: next try in 5 min" "$(( $(date -u -d 2026-12-02T21:00:30Z +%s) + 300 ))" "$(st .alert_pending.next_try_s)"
run_once 2026-12-02T21:01:00Z "$FAIL_V4"
run_once 2026-12-02T21:04:00Z "$FAIL_V4"
eq "timeout: no re-post inside the backoff" 1 "$(alert_calls)"
rm "$STUB/alert_timeout"
run_once 2026-12-02T21:05:30Z "$FAIL_V4"
eq "timeout: retried after the backoff" 2 "$(alert_calls)"
eq "timeout: delivered, pending cleared" null "$(st .alert_pending)"
# A plain failure (refused) still retries on the very next run.
reset
touch "$STUB/alert_fail"
run_once 2026-12-02T22:00:00Z "$FAIL_V4"
run_once 2026-12-02T22:00:30Z "$FAIL_V4"
run_once 2026-12-02T22:01:00Z "$FAIL_V4"
eq "refused: retried next run (no backoff)" 2 "$(alert_calls)"
eq "refused: no next_try_s" null "$(st .alert_pending.next_try_s)"

if [ "$fail" -eq 0 ]; then
  echo "ALL PASS ($pass assertions)"
else
  echo "FAILED: $fail of $((pass + fail)) assertions" >&2
  exit 1
fi
