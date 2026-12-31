# Pause gamebox's em-ci runners while a Sunshine client is connected
# (em-ci-pause.sh decides; bead workstation-42pr).
# Design: docs/plans/2026-10-11-em-ci-gamebox-design.md §4.
# The pause is the flag file; container units carry
# ConditionPathExists=!<flag> (modules/em-ci-runners.nix), so any start while
# paused is skipped, whoever asks. No Conflicts=: it is bidirectional, and a
# container start would end the pause mid-stream.
{ config, lib, pkgs, ... }:
let
  flag = config.services.em-ci-runners.pauseFlag;
  units = map (n: "container@${n}.service") (lib.attrNames config.services.em-ci-runners.runners);
  systemctl = "${pkgs.systemd}/bin/systemctl";
  resume = pkgs.writeShellScript "em-ci-resume" ''
    rm -f ${flag}
    ${systemctl} is-failed --quiet em-ci-disk-watchdog.service && exit 0
    ${systemctl} --no-block start ${lib.concatStringsSep " " units}
  '';
  # Decides when a pause starts and ends, from whether a client is really
  # connected; what counts as "in use" is explained in the script.
  pause = pkgs.writeShellApplication {
    name = "em-ci-pause";
    runtimeInputs = [ pkgs.coreutils pkgs.gnugrep pkgs.procps pkgs.systemd ];
    text = builtins.readFile ./em-ci-pause.sh;
  };
  pauseBin = lib.getExe pause;
  # What "a stream" and "a game" are; gamebox-idle (below) decides by the same.
  # Sunshine's video stream port is its base port + 9.
  videoPort = config.services.sunshine.settings.port + 9;
  gameUser = "gamer";
  # Steam starts every game under `reaper SteamLaunch AppId=N`; an idle Steam
  # client has no such process.
  gamePattern = "SteamLaunch AppId=|[Rr]yujinx|[Cc]emu";
  environment = {
    EM_CI_FLAG = flag;
    EM_CI_UNITS = lib.concatStringsSep " " units;
    EM_CI_RESUME = "${resume}";
    EM_CI_VIDEO_PORT = toString videoPort;
    # Long enough to ride out a network drop and reconnect, or quitting one
    # game and starting another (12 s and 43 s in the journal), each of which
    # would otherwise start the runners only to cancel whatever they picked up.
    EM_CI_GRACE_S = "180";
    # A game left running after a disconnect: time to come back to it or switch
    # device. After that CI runs beside the game, which is never touched.
    EM_CI_GAME_GRACE_S = "900";
    EM_CI_GAME_USER = gameUser;
    EM_CI_GAME_PATTERN = gamePattern;
  };
  # Sunshine's global_prep_cmd calls this STABLE path (hosts/gamebox/
  # streaming.nix). A store path would go stale: Sunshine keeps the conf it
  # started with, and GC can delete that conf's paths, after which every launch
  # aborts. Always exits 0: Sunshine ABORTS a launch when a `do` command exits
  # non-zero, so a polkit denial or a dead bus must cost the pause, never the
  # game. `stop` (Sunshine's undo) does nothing on purpose: the pause ends by
  # itself once nobody is connected, and ending it at once made the runners flap
  # when one game was quit to start another.
  hook = pkgs.writeShellScript "em-ci-pause-hook" ''
    case "''${1:-}" in
      start) ${systemctl} --no-block start em-ci-pause.service ||
        echo "em-ci-pause: start failed; the stream continues without it" >&2 ;;
      stop) ;;
      *) echo "usage: $0 start|stop" >&2 ;;
    esac
    exit 0
  '';
in {
  # Exit 0 when nothing is streaming, running a game or running a CI job: the
  # gate of the unattended home-manager switch (users/dev/home.gamebox.nix).
  environment.systemPackages = [
    (pkgs.callPackage ../../pkgs/gamebox-idle { inherit videoPort gameUser gamePattern; })
  ];

  environment.etc."em-ci/pause-hook".source = hook;

  systemd.services.em-ci-pause = {
    description = "Pause em-ci runners (Sunshine stream active)";
    inherit environment;
    # A switch mid-stream must not bounce this unit: stop would run the resume
    # (containers start mid-game, may claim a job) and the new start would stop
    # them again. The new definition applies at the next stream.
    restartIfChanged = false;
    serviceConfig = {
      Type = "exec";
      ExecStartPre = "${pkgs.coreutils}/bin/touch ${flag}";
      # Runs until nobody has been connected for the grace, with no ceiling: a
      # long stream stays paused, and only a connected client can hold it.
      ExecStart = "${pauseBin} hold";
      ExecStartPost = "${systemctl} --no-block stop ${lib.concatStringsSep " " units}";
      # Runs however the unit ends. '-': a start refused during shutdown must
      # not fail the stop.
      ExecStopPost = "-${resume}";
    };
  };

  # Sunshine's ports lie in the ephemeral range. Reserved, so that no other
  # process is handed the video port and read as a client (or keeps Sunshine
  # from binding it).
  boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports" = "47984-48010";

  # Sunshine's do command does not run when a client resumes a running app, so
  # this starts the pause for a client that comes back after it ended.
  systemd.services.em-ci-stream-watch = {
    description = "Pause em-ci runners when a Sunshine client is connected";
    inherit environment;
    wantedBy = [ "multi-user.target" ];
    startLimitIntervalSec = 0;
    serviceConfig = {
      ExecStart = "${pauseBin} watch";
      Restart = "always";
      RestartSec = 5;
    };
  };

  systemd.services.em-ci-reconcile = {
    description = "Reconcile em-ci containers with the pause flag";
    inherit environment;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pauseBin} reconcile";
    };
  };
  systemd.timers.em-ci-reconcile = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "5min"; OnUnitActiveSec = "5min"; };
  };

  # `gamer` (Sunshine's user) may start the pause unit and nothing else.
  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (action.id == "org.freedesktop.systemd1.manage-units" &&
          action.lookup("unit") == "em-ci-pause.service" &&
          action.lookup("verb") == "start" &&
          subject.user == "gamer") {
        return polkit.Result.YES;
      }
    });
  '';
}
