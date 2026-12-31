# shellcheck shell=bash
# Whether gamebox is idle: no Moonlight stream, no game, no CI job. Gates the
# unattended home-manager switch (users/dev/home.gamebox.nix, bead
# workstation-oro9).
#
#   gamebox-idle              0 idle; 1 busy, printing one `busy: <reasons>` line;
#                             2 cannot tell, printing why
#   gamebox-idle --wait SECS  poll until idle (0) or SECS have passed (the last
#                             probe's 1 or 2); time is counted in polls
#
# Callers treat any non-zero as busy. How a stream and a game are detected is
# explained in hosts/gamebox/em-ci-pause.sh; the port, user and pattern come
# from hosts/gamebox/em-ci-pause.nix (defaults added by default.nix).
set -euo pipefail

: "${GAMEBOX_IDLE_VIDEO_PORT:?}"   # Sunshine's video UDP port
: "${GAMEBOX_IDLE_GAME_USER:?}"
: "${GAMEBOX_IDLE_GAME_PATTERN:?}" # pgrep -f pattern of a running game
POLL_S="${GAMEBOX_IDLE_POLL_S:-15}"
PROC_NET="${GAMEBOX_IDLE_PROC_NET:-/proc/net}"
# The em-ci containers share this kernel, so their jobs show up here. Anchored:
# a shell that only mentions the word is not a runner.
CI_PATTERN='^/nix/store/[^ ]*/Runner\.Worker '

port_hex=$(printf '%04X' "$GAMEBOX_IDLE_VIDEO_PORT")

usage() { echo "usage: gamebox-idle [--wait SECONDS]" >&2; exit 2; }

wait_s=""
case "${1:-}" in
  "") [ "$#" -eq 0 ] || usage ;;
  --wait)
    [ "$#" -eq 2 ] || usage
    case "$2" in ''|*[!0-9]*) usage ;; esac
    wait_s="$2"
    ;;
  *) usage ;;
esac

# Sets $busy (reasons, comma-separated) and $unsure (why it cannot tell).
probe() {
  busy="" unsure=""
  local rc

  if [ ! -r "$PROC_NET/udp" ]; then
    unsure="cannot read $PROC_NET/udp"
  else
    rc=0
    # udp6 does not exist with IPv6 off; -s keeps that quiet.
    grep -qsE "^ *[0-9]+: [0-9A-F]+:$port_hex " "$PROC_NET/udp" "$PROC_NET/udp6" || rc=$?
    if [ "$rc" = 0 ]; then busy="stream (UDP $GAMEBOX_IDLE_VIDEO_PORT bound)"; fi
  fi

  rc=0
  pgrep -u "$GAMEBOX_IDLE_GAME_USER" -f -- "$GAMEBOX_IDLE_GAME_PATTERN" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) busy="${busy:+$busy, }game ($GAMEBOX_IDLE_GAME_USER)" ;;
    1) ;;
    *) unsure="${unsure:+$unsure; }pgrep for the game failed (exit $rc)" ;;
  esac

  rc=0
  pgrep -f -- "$CI_PATTERN" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) busy="${busy:+$busy, }CI job (Runner.Worker)" ;;
    1) ;;
    *) unsure="${unsure:+$unsure; }pgrep for CI jobs failed (exit $rc)" ;;
  esac
}

# Sets $msg and returns 0 idle, 1 busy, 2 cannot tell. Busy wins.
verdict() {
  probe
  msg=""
  if [ -n "$busy" ]; then msg="busy: $busy"; return 1; fi
  if [ -n "$unsure" ]; then msg="cannot tell: $unsure"; return 2; fi
  return 0
}

elapsed=0
while :; do
  rc=0
  verdict || rc=$?
  [ "$rc" = 0 ] && exit 0
  # Only the last probe's line is printed.
  if [ -z "$wait_s" ] || [ "$elapsed" -ge "$wait_s" ]; then
    echo "$msg"
    exit "$rc"
  fi
  sleep "$POLL_S"
  elapsed=$((elapsed + POLL_S))
done
