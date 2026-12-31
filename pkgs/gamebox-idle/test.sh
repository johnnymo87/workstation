#!/usr/bin/env bash
# Unit tests for pkgs/gamebox-idle (wired into flake.nix checks).
# Runs gamebox-idle.sh against a fixture /proc/net and a fake pgrep.
set -uo pipefail

SCRIPT="${GAMEBOX_IDLE_SCRIPT:?GAMEBOX_IDLE_SCRIPT must be set}"

pass=0
fail=0
ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*" >&2; }
check() {
  local label="$1" expect="$2" got="$3"
  if [ "$expect" = "$got" ]; then ok; else bad "$label (expected '$expect', got '$got')"; fi
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

net="$tmp/net"
fake="$tmp/fake"
mkdir -p "$net" "$fake/bin"

# Fake pgrep: `-u USER ...` is the game probe, anything else the CI probe. Each
# call takes the first line of $fake/game or $fake/ci as its exit status (the
# last line stays; 0 = a match = busy) and records its arguments in
# $fake/<kind>.args.
cat > "$fake/bin/pgrep" <<EOF2
#!$(command -v bash)
if [ "\${1:-}" = "-u" ]; then kind=game; else kind=ci; fi
printf '%s\n' "\$*" > "$fake/\$kind.args"
rc=\$(head -n 1 "$fake/\$kind")
if [ "\$(wc -l < "$fake/\$kind")" -gt 1 ]; then tail -n +2 "$fake/\$kind" > "$fake/\$kind.new"; mv "$fake/\$kind.new" "$fake/\$kind"; fi
exit "\$rc"
EOF2
chmod +x "$fake/bin/pgrep"

# 47999 = 0xBB7F
export GAMEBOX_IDLE_VIDEO_PORT=47999
export GAMEBOX_IDLE_GAME_USER=gamer
export GAMEBOX_IDLE_GAME_PATTERN='SteamLaunch AppId='
export GAMEBOX_IDLE_PROC_NET="$net"
export GAMEBOX_IDLE_POLL_S=1
export PATH="$fake/bin:$PATH"

header='   sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops'
udp_other='  101: 00000000:0044 00000000:0000 07 00000000:00000000 00:00000000 00000000     0        0 12345 2 0000000000000000 0'
udp_video='  102: 0100007F:BB7F 00000000:0000 07 00000000:00000000 00:00000000 00000000  1000        0 12346 2 0000000000000000 0'
udp_noise='  103: 0100007F:BB7E 00000000:0000 07 00000000:00000000 00:00000000 00000000  1000        0 12347 2 0000000000000000 0'

reset() {
  printf '%s\n%s\n%s\n' "$header" "$udp_other" "$udp_noise" > "$net/udp"
  rm -f "$net/udp6"
  echo 1 > "$fake/game"
  echo 1 > "$fake/ci"
}

run() { out="$(bash "$SCRIPT" "$@" 2>&1)"; rc=$?; }

# idle
reset; run
check "idle: exit" 0 "$rc"
check "idle: silent" "" "$out"
check "game probe arguments" "-u gamer -f -- SteamLaunch AppId=" "$(cat "$fake/game.args")"
check "CI probe arguments" '-f -- ^/nix/store/[^ ]*/Runner\.Worker ' "$(cat "$fake/ci.args")"

# stream, in udp and in udp6
reset; printf '%s\n' "$udp_video" >> "$net/udp"; run
check "stream: exit" 1 "$rc"
check "stream: line" "busy: stream (UDP 47999 bound)" "$out"
reset; printf '%s\n%s\n' "$header" "$udp_video" > "$net/udp6"; run
check "stream in udp6: exit" 1 "$rc"
check "stream in udp6: line" "busy: stream (UDP 47999 bound)" "$out"

# game
reset; echo 0 > "$fake/game"; run
check "game: exit" 1 "$rc"
check "game: line" "busy: game (gamer)" "$out"

# CI job
reset; echo 0 > "$fake/ci"; run
check "CI job: exit" 1 "$rc"
check "CI job: line" "busy: CI job (Runner.Worker)" "$out"

# several reasons in one line
reset; printf '%s\n' "$udp_video" >> "$net/udp"; echo 0 > "$fake/game"; echo 0 > "$fake/ci"; run
check "all reasons: exit" 1 "$rc"
check "all reasons: line" "busy: stream (UDP 47999 bound), game (gamer), CI job (Runner.Worker)" "$out"

# cannot tell
reset; rm "$net/udp"; run
check "no udp: exit" 2 "$rc"
check "no udp: line" "cannot tell: cannot read $net/udp" "$out"
reset; echo 2 > "$fake/game"; run
check "game pgrep error: exit" 2 "$rc"
reset; echo 3 > "$fake/ci"; run
check "CI pgrep error: exit" 2 "$rc"
check "CI pgrep error: line" "cannot tell: pgrep for CI jobs failed (exit 3)" "$out"
# busy wins over cannot tell
reset; rm "$net/udp"; echo 0 > "$fake/ci"; run
check "busy and unsure: exit" 1 "$rc"

# usage
reset; run --bogus
check "unknown option: exit" 2 "$rc"
run --wait
check "--wait without a number: exit" 2 "$rc"
run --wait soon
check "--wait with text: exit" 2 "$rc"
run --wait 1 2
check "--wait with extra arguments: exit" 2 "$rc"
run extra
check "stray argument: exit" 2 "$rc"

# --wait
reset; run --wait 5
check "--wait, idle at once: exit" 0 "$rc"
reset; printf '0\n0\n1\n' > "$fake/ci"; start=$SECONDS; run --wait 10
check "--wait, busy twice then idle: exit" 0 "$rc"
elapsed=$((SECONDS - start))
check "--wait, busy twice then idle: two polls" 1 "$([ "$elapsed" -ge 2 ] && [ "$elapsed" -le 4 ] && echo 1 || echo 0)"
reset; echo 0 > "$fake/game"; start=$SECONDS; run --wait 2
check "--wait, stays busy: exit" 1 "$rc"
check "--wait, stays busy: last line only" "busy: game (gamer)" "$out"
elapsed=$((SECONDS - start))
check "--wait, stays busy: gave up after the time" 1 "$([ "$elapsed" -ge 2 ] && [ "$elapsed" -le 4 ] && echo 1 || echo 0)"
reset; rm "$net/udp"; run --wait 2
check "--wait, cannot tell throughout: exit" 2 "$rc"
reset; echo 0 > "$fake/game"; run --wait 0
check "--wait 0, busy: exit" 1 "$rc"

echo "gamebox-idle: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
