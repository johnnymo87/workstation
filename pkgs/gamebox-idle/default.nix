# gamebox-idle: exit 0 when gamebox has no stream, game or CI job running
# (bead workstation-oro9). Installed by hosts/gamebox/em-ci-pause.nix, which
# owns the port, user and pattern that decide "stream" and "game".
{ lib, writeShellApplication, coreutils, gnugrep, procps
, videoPort, gameUser, gamePattern }:

writeShellApplication {
  name = "gamebox-idle";
  runtimeInputs = [ coreutils gnugrep procps ];
  # The script reads these from the environment; the defaults here are what
  # em-ci-pause uses, and tests override them.
  text = ''
    [ -n "''${GAMEBOX_IDLE_VIDEO_PORT+x}" ] || GAMEBOX_IDLE_VIDEO_PORT=${toString videoPort}
    [ -n "''${GAMEBOX_IDLE_GAME_USER+x}" ] || GAMEBOX_IDLE_GAME_USER=${lib.escapeShellArg gameUser}
    [ -n "''${GAMEBOX_IDLE_GAME_PATTERN+x}" ] || GAMEBOX_IDLE_GAME_PATTERN=${lib.escapeShellArg gamePattern}
    export GAMEBOX_IDLE_VIDEO_PORT GAMEBOX_IDLE_GAME_USER GAMEBOX_IDLE_GAME_PATTERN
  '' + builtins.readFile ./gamebox-idle.sh;
}
