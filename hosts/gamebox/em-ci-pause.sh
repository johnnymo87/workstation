# shellcheck shell=bash
# gamebox's em-ci pause, driven by whether gamebox is really in use
# (hosts/gamebox/em-ci-pause.nix; bead workstation-42pr).
#
#   em-ci-pause hold       ExecStart of em-ci-pause.service: returns once nobody
#                          uses gamebox; the unit's ExecStopPost then resumes
#                          the runners.
#   em-ci-pause watch      em-ci-stream-watch.service: starts the pause when a
#                          client is connected and no pause is on.
#   em-ci-pause reconcile  em-ci-reconcile.timer: backs up both.
#
# "In use" = a Moonlight client is connected. Sunshine binds its video UDP port
# with the first session and closes it with the last (src/stream.cpp,
# start_broadcast/end_broadcast), and it ends the session of a client that has
# gone silent for 10 s, so the bound port IS the connection: no hook or log line
# to miss, and a Sunshine that crashed or restarted reads as nobody connected.
# Sunshine's own hooks are not enough. Its undo command runs when the client
# QUITS the app, not when it disconnects (2026-12-29: six hours of idle
# runners), and its do command does not run when a client resumes an app.
set -euo pipefail

: "${EM_CI_FLAG:?}"          # the containers' ConditionPathExists=!<flag>
: "${EM_CI_UNITS:?}"         # the container units, space-separated
: "${EM_CI_RESUME:?}"        # what ExecStopPost runs: clear the flag, start the units
: "${EM_CI_VIDEO_PORT:?}"    # Sunshine's video port (its base port + 9)
: "${EM_CI_GRACE_S:?}"       # nobody connected and no game running this long: resume
: "${EM_CI_GAME_GRACE_S:?}"  # nobody connected this long: resume, game or not
: "${EM_CI_GAME_USER:?}"
: "${EM_CI_GAME_PATTERN:?}"  # pgrep -f pattern of a running game
POLL_S="${EM_CI_POLL_S:-5}"
PROC_NET="${EM_CI_PROC_NET:-/proc/net}"
PAUSE=em-ci-pause.service

port_hex=$(printf '%04X' "$EM_CI_VIDEO_PORT")

streaming() {
  local rc=0
  # udp6 does not exist with IPv6 off; -s keeps that quiet.
  grep -qsE "^ *[0-9]+: [0-9A-F]+:$port_hex " "$PROC_NET/udp" "$PROC_NET/udp6" || rc=$?
  [ "$rc" = 0 ] && return 0
  [ -r "$PROC_NET/udp" ] || echo "<3>em-ci-pause: cannot read $PROC_NET/udp; taking it as nobody connected" >&2
  return 1
}

game_running() { pgrep -u "$EM_CI_GAME_USER" -f -- "$EM_CI_GAME_PATTERN" >/dev/null 2>&1; }

# "activating" counts: ExecStartPre has already touched the flag.
paused() {
  case "$(systemctl is-active "$PAUSE" || true)" in
    active|activating|reloading) return 0 ;;
    *) return 1 ;;
  esac
}

hold() {
  # Time is counted in polls, so a clock step cannot cut a grace short.
  # idle: since a client was connected; quiet: since a client or a game was
  # there, so quitting a left game to start another gets the grace too.
  local idle=0 quiet=0 connected=0 game=0
  while :; do
    if streaming; then
      if [ "$connected" = 0 ]; then echo "client connected"; fi
      connected=1 idle=0 quiet=0 game=0
    else
      if [ "$connected" = 1 ]; then echo "client disconnected"; fi
      connected=0
      if game_running; then
        if [ "$game" = 0 ]; then
          echo "a game is running with nobody connected; holding up to ${EM_CI_GAME_GRACE_S}s"
        fi
        game=1 quiet=0
      else
        game=0
      fi
      if [ "$quiet" -ge "$EM_CI_GRACE_S" ] || [ "$idle" -ge "$EM_CI_GAME_GRACE_S" ]; then
        echo "nobody connected for ${idle}s, no game for ${quiet}s; resuming the runners"
        return 0
      fi
      idle=$((idle + POLL_S)) quiet=$((quiet + POLL_S))
    fi
    sleep "$POLL_S"
  done
}

pause_missing() { streaming && ! paused; }

start_pause() {
  echo "a client is connected and the runners are not paused; pausing them"
  systemctl --no-block start "$PAUSE"
}

watch() {
  while :; do
    if pause_missing; then
      # A failed start is retried on the next poll.
      start_pause || echo "<4>em-ci-pause: could not start $PAUSE; retrying" >&2
    fi
    sleep "$POLL_S"
  done
}

# Belt and braces: while paused, keep the flag present and the containers
# stopped; while not paused, remove a stale flag. It does not start containers
# (but see the last step): one stopped outside a pause, by the disk watchdog or
# by an admin, stays stopped until someone starts it, as
# modules/em-ci-runners.nix documents.
reconcile() {
  local u
  if pause_missing; then
    start_pause   # it touches the flag and stops the containers itself
    return
  fi
  if ! paused; then
    rm -f "$EM_CI_FLAG"
    return 0
  fi
  # Re-touch: a pass that read "inactive" just before ExecStartPre may have
  # removed the flag mid-pause.
  touch "$EM_CI_FLAG"
  for u in $EM_CI_UNITS; do
    if systemctl is-active --quiet "$u"; then systemctl --no-block stop "$u"; fi
  done
  # The pause ended while this pass ran: its resume may have come before the
  # touch and the stops above, which would leave the runners off for good.
  if ! paused; then "$EM_CI_RESUME"; fi
}

case "${1:-}" in
  hold|watch|reconcile) "$1" ;;
  *) echo "usage: em-ci-pause hold|watch|reconcile" >&2; exit 2 ;;
esac
