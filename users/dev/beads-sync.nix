# beads-sync: every 15 minutes, `bd sync` each remote-backed beads database on
# this host and alert (pigeon /alert -> chat) when one cannot sync. Bead
# eng-agent-platform-sdl.94.
#
# Why: beads clones drifted from their DoltHub remotes for days without anyone
# noticing, because nothing pulled or pushed unless an agent remembered to
# (dolt.auto-push is opt-in upstream). cloudbox's workstation clone sat on 22
# unpushed commits (2026-11-25..27) while devbox pushed 65; devbox's clone
# diverged 49 vs 206 with its pushes rejected (2026-11-27). Merging those by
# hand lost note text. A regular sync keeps the divergence window to minutes,
# and a clone that cannot sync now raises an alert instead of a silent journal
# line. Details and safety rules: pkgs/beads-sync/beads-sync.sh.
#
# Operate:
#   pause all:  touch ~/.local/state/beads-sync/paused   (do this for a bd
#               schema cutover; the job never migrates, BD_SMART_GATE=0)
#   pause one:  touch <repo>/.beads/sync-paused
#   logs:       journalctl --user -u beads-sync          (Linux)
#               ~/Library/Logs/beads-sync.log             (macOS)
#   run now:    systemctl --user start beads-sync         (Linux)
{ config, pkgs, lib, localPkgs, isDarwin, isDevbox, isCloudbox, isGamebox, ... }:

let
  beadsSync = pkgs.callPackage ../../pkgs/beads-sync {
    beads = localPkgs.beads;
    driftAlert = pkgs.callPackage ../../pkgs/opencode-drift-alert { };
  };
  home = config.home.homeDirectory;
in
lib.mkMerge [
  (lib.mkIf (isDevbox || isCloudbox || isGamebox) {
    systemd.user.services.beads-sync = {
      Unit.Description = "Sync remote-backed beads databases with their Dolt remotes (alerts on failure)";
      Service = {
        Type = "oneshot";
        ExecStart = "${beadsSync}/bin/beads-sync";
        Environment = [
          "HOME=%h"
          "BEADS_SYNC_ROOTS=%h/projects"
        ];
        Nice = 10;
        TimeoutStartSec = "90min";
        MemoryMax = "2G";
        MemorySwapMax = 0;
      } // lib.optionalAttrs isGamebox {
        # Nice only ranks dev's own processes: this is what keeps it from
        # competing with gamer's stream.
        CPUQuota = "100%";
      };
    };
    systemd.user.timers.beads-sync = {
      Unit.Description = "Sync beads databases every 15 minutes";
      Timer = {
        OnCalendar = "*:0/15";
        RandomizedDelaySec = "60";
      };
      Install.WantedBy = [ "timers.target" ];
    };
  })

  (lib.mkIf isDarwin {
    launchd.agents.beads-sync = {
      enable = true;
      config = {
        ProgramArguments = [ "${beadsSync}/bin/beads-sync" ];
        EnvironmentVariables = {
          HOME = home;
          BEADS_SYNC_ROOTS = "${home}/Code";
        };
        StartInterval = 900;
        RunAtLoad = false;
        ProcessType = "Background";
        StandardOutPath = "${home}/Library/Logs/beads-sync.log";
        StandardErrorPath = "${home}/Library/Logs/beads-sync.log";
      };
    };
  })
]
