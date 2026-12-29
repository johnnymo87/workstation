#!/usr/bin/env bash
# Tests hosts/gamebox/em-ci-pause.sh against a fake /proc/net/udp, a fake
# process list and a fake systemctl. `sleep` is a stub that moves a virtual
# clock and plays the scenario, so minutes pass in milliseconds.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
script="${EM_CI_PAUSE_SH:-$here/em-ci-pause.sh}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     /' "$T/out" 2>/dev/null; }
check() { local n="$1"; shift; if "$@"; then ok "$n"; else bad "$n"; fi; }

mkdir -p "$T/bin" "$T/net"
export T
PATH="$T/bin:$PATH"
export EM_CI_PROC_NET="$T/net" EM_CI_FLAG="$T/flag" EM_CI_UNITS="container@a.service container@b.service"
export EM_CI_RESUME="$T/bin/resume" EM_CI_VIDEO_PORT=47998 EM_CI_GRACE_S=180 EM_CI_GAME_GRACE_S=900
export EM_CI_GAME_USER=gamer EM_CI_GAME_PATTERN='SteamLaunch AppId=|[Rr]yujinx|[Cc]emu' EM_CI_POLL_S=20

stub() { { echo "#!$BASH"; cat; } > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
# Lines captured from gamebox; BB7E = 47998, Sunshine's video port.
stub net <<'S'
h='  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops'
base=" 1316: 00000000:14E9 00000000:0000 07 00000000:00000000 00:00000000 00000000   995        0 10930 2 0 0
 4836: 00000000:BB7F 00000000:0000 07 00000000:00000000 00:00000000 00000000  1001        0 10931 2 0 0
 4837: 0100007F:1234 0100007F:BB7E 01 00000000:00000000 00:00000000 00000000  1001        0 10932 2 0 0"
v4=" 4838: 00000000:BB7E 00000000:0000 07 00000000:00000000 00:00000000 00000000  1001        0 10933 2 0 0"
v6=" 4838: 00000000000000000000000000000000:BB7E 00000000000000000000000000000000:0000 07 00000000:00000000 00:00000000 00000000  1001        0 10933 2 0 0"
{ echo "$h"; echo "$base"; [ "$1" = on ] && echo "$v4"; } > "$T/net/udp"
{ echo "$h"; [ "$1" = on6 ] && echo "$v6"; } > "$T/net/udp6"
exit 0
S
# sleep: advance the clock, apply the events that are due, stop runaway loops.
stub sleep <<'S'
now=$(( $(cat "$T/now") + $1 )); echo "$now" > "$T/now"
while read -r at what; do
  if [ -n "$at" ] && [ "$at" -gt $((now - $1)) ] && [ "$at" -le "$now" ]; then eval "$what"; fi
done < "$T/events"
[ "$now" -lt "$(cat "$T/end")" ] || kill "$PPID"
S
stub pgrep <<'S'
[ "$1 $2 $3 $4" = "-u gamer -f --" ] || { echo "bad pgrep: $*" >> "$T/calls"; exit 2; }
grep -qE -- "$5" "$T/procs"
S
stub systemctl <<'S'
echo "systemctl $*" >> "$T/calls"
case "$*" in
  "is-active em-ci-pause.service")
    s=$(head -n1 "$T/pause"); echo "$s"
    [ "$(wc -l < "$T/pause")" -gt 1 ] && sed -i 1d "$T/pause"   # next answer
    [ "$s" = active ] ;;
  "is-active --quiet container@a.service") [ -e "$T/a-up" ] ;;
  "is-active --quiet "*) exit 3 ;;
  "--no-block start em-ci-pause.service")
    [ -e "$T/start-fails" ] && { rm "$T/start-fails"; exit 1; }
    echo active > "$T/pause" ;;
esac
S
stub resume <<'S'
echo resume >> "$T/calls"; rm -f "$T/flag"
S

# scenario <end> [<<events]: reset. Events are "<second> <command>".
scenario() {
  rm -f "$T/flag" "$T/a-up" "$T/start-fails"; : > "$T/calls"; : > "$T/out"
  echo 0 > "$T/now"; echo "$1" > "$T/end"; cat > "$T/events"
  echo inactive > "$T/pause"
  echo "/home/gamer/.local/share/Steam/steamrt64/steam -steam-lifetime-fd=3" > "$T/procs"
  net off
}
run() { { bash "$script" "$1" > "$T/out" 2>&1; rc=$?; } 2>/dev/null; }
ended_at() { [ "$rc" = 0 ] && [ "$(cat "$T/now")" = "$1" ]; }
still_on() { [ "$rc" != 0 ] && [ "$(cat "$T/now")" -ge "$(cat "$T/end")" ]; }
starts() { [ "$(grep -c -- '--no-block start em-ci-pause' "$T/calls")" = "$1" ]; }
called() { grep -qF -- "$1" "$T/calls"; }
not() { ! "$@"; }
GAME='echo "/x/ubuntu12_32/reaper SteamLaunch AppId=8930 -- /x/proton" >> "$T/procs"'
NOGAME='echo "/home/gamer/.local/share/Steam/steamrt64/steam" > "$T/procs"'

# --- hold: when the pause ends ---
scenario 40000 <<<"500 net off"; net on; run hold
check "plain disconnect with Steam idle: runners back 3 min later" ended_at 680
scenario 40000 <<<""; run hold
check "launch whose client never connects ends after the grace" ended_at 180
scenario 40000 <<<$'5 net on\n1000 net off'; run hold
check "the client connects just after the do hook" ended_at 1180
scenario 40000 <<<$'1000 net off\n1160 net on\n2000 net off'; net on; run hold
check "a drop shorter than the grace does not end the pause" ended_at 2180
scenario 40000 <<<$'1000 net off\n1100 net on\n1200 net off\n1300 net on\n1400 net off'; net on; run hold
check "repeated drops do not add up" ended_at 1580
scenario 36000 <<<""; net on; EM_CI_POLL_S=300 run hold
check "a 10 h stream stays paused (no 8 h cap)" still_on
scenario 36000 <<<""; net on6; EM_CI_POLL_S=300 run hold
check "a client on the IPv6 socket counts" still_on
scenario 40000 <<<"1000 net off"; net on; eval "$GAME"; run hold
check "a game left running holds the pause 15 min" ended_at 1900
scenario 40000 <<<"1000 net off"$'\n'"1400 $NOGAME"; net on; eval "$GAME"; run hold
check "the left game exits: runners back 3 min later" ended_at 1560
scenario 40000 <<<"1000 net off"$'\n'"1400 $NOGAME"$'\n1440 net on\n2000 net off'; net on; eval "$GAME"; run hold
check "quitting the left game to start another does not flap" ended_at 2180
scenario 40000 <<<"1000 net off"$'\n'"1840 $NOGAME"; net on; eval "$GAME"; run hold
check "15 min stays the limit when the game exits late" ended_at 1900
scenario 40000 <<<$'1000 net off\n1600 net on\n3000 net off'; net on; eval "$GAME"; run hold
check "returning to the left game restarts its 15 min" ended_at 3900
scenario 40000 <<<"1000 net off"; net on; echo "/nix/store/x-ryubing-1.3.3/lib/ryubing/Ryujinx -f" >> "$T/procs"; run hold
check "Ryujinx counts as a game" ended_at 1900
scenario 40000 <<<'1000 rm "$T/net/udp" "$T/net/udp6"'; net on; run hold
check "unreadable socket table ends the pause, not holds it" ended_at 1180
check "... and says so" grep -q "cannot read" "$T/out"
scenario 40000 <<<""; rm "$T/net/udp6"; run hold
check "IPv6 switched off is not an error" not grep -q "cannot read" "$T/out"

# --- watch: when a pause starts without the do hook ---
scenario 100 <<<"50 net on"; run watch
check "a client that resumes an app starts the pause, once" starts 1
check "... at the first poll that sees it" grep -q "pausing them" "$T/out"
scenario 100 <<<""; run watch
check "nobody connected: watch starts nothing" starts 0
scenario 100 <<<""; net on; echo activating > "$T/pause"; run watch
check "a pause that is starting is left alone" starts 0
scenario 100 <<<""; net on; touch "$T/start-fails"; run watch
check "a failed start is retried" starts 2

# --- reconcile ---
scenario 9 <<<""; touch "$T/flag"; run reconcile
check "no pause: the stale flag goes" [ ! -e "$T/flag" ]
check "... and no container is started or stopped" not called "container@"
scenario 9 <<<""; echo active > "$T/pause"; touch "$T/a-up"; run reconcile
check "paused: the flag is put back" [ -e "$T/flag" ]
check "paused: a running container is stopped" called "--no-block stop container@a.service"
check "paused: a stopped one is left alone" not called "stop container@b.service"
check "paused: no resume" not called resume
scenario 9 <<<""; net on; touch "$T/flag"; run reconcile
check "client connected without a pause: reconcile starts it" starts 1
check "... and leaves the flag to it" [ -e "$T/flag" ]
scenario 9 <<<""; printf 'active\ninactive\n' > "$T/pause"; touch "$T/a-up"; run reconcile
check "the pause ends under a reconcile pass: it resumes the runners" called resume
check "... and leaves no flag behind" [ ! -e "$T/flag" ]
scenario 9 <<<""; printf 'active\ndeactivating\n' > "$T/pause"; touch "$T/a-up"; run reconcile
check "... also while the pause is still stopping" called resume
run bogus
check "an unknown verb fails" [ "$rc" = 2 ]

echo "em-ci-pause tests: $pass passed, $fail failed"
[ "$fail" = 0 ]
