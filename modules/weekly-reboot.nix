# Weekly unattended NixOS system switch and reboot (bead workstation-aty9.10).
#
# Design: docs/plans/2026-12-29-weekly-auto-reboot-design.md
# Runbook: docs/runbooks/weekly-reboot.md
#
# All services set `restartIfChanged = false; stopIfChanged = false;` so a
# `nixos-rebuild switch` never kills the runner mid-switch. All weekly timers
# set `Persistent = false;` so a host never reboots mid-day after downtime.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.weeklyReboot;
  isDriver = cfg.role == "cloudbox" || cfg.role == "devbox";

  turnCutNotice = pkgs.callPackage ../pkgs/turn-cut-notice { };
  cfpPrefetch = pkgs.callPackage ../pkgs/cfp-prefetch { };
  weeklyRebootPkg = pkgs.callPackage ../pkgs/weekly-reboot {
    turn-cut-notice = turnCutNotice;
    cfp-prefetch = cfpPrefetch;
  };

  # Include /run/wrappers first (setuid sudo), explicit tool derivations,
  # /run/current-system/sw, and /home/dev/.nix-profile so `runuser -u dev`
  # finds honk, nix, cfp-prefetch, turn-cut-notice, docker, ss, and systemctl.
  servicePath = [
    "/run/wrappers"
    config.nix.package
    pkgs.git
    pkgs.gh
    pkgs.curl
    pkgs.coreutils
    pkgs.util-linux
    pkgs.openssh
    pkgs.iproute2
    pkgs.procps
    pkgs.docker
    pkgs.systemd
    turnCutNotice
    cfpPrefetch
    "/run/current-system/sw"
    "/home/dev/.nix-profile"
  ];

  mkService =
    { description
    , execStart
    , timeoutStartSec
    , memoryMax ? null
    , wantedBy ? [ ]
    , conditionPathExists ? null
    , execStopPost ? null
    }:
    {
      inherit description wantedBy;
      restartIfChanged = false;
      stopIfChanged = false;
      path = servicePath;
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig = lib.optionalAttrs (conditionPathExists != null) {
        ConditionPathExists = conditionPathExists;
      };
      serviceConfig =
        {
          Type = "oneshot";
          ExecStart = execStart;
          TimeoutStartSec = timeoutStartSec;
          WorkingDirectory = "/var/lib/weekly-reboot";
        }
        // lib.optionalAttrs (memoryMax != null) {
          MemoryMax = memoryMax;
          MemorySwapMax = "0";
        }
        // lib.optionalAttrs (execStopPost != null) {
          ExecStopPost = execStopPost;
        };
    };

  mkWeeklyTimer = { description, onCalendar, unit }: {
    inherit description;
    wantedBy = lib.optionals cfg.timersEnable [ "timers.target" ];
    timerConfig = {
      OnCalendar = onCalendar;
      Persistent = false;
      Unit = unit;
    };
  };
in
{
  options.services.weeklyReboot = {
    enable = lib.mkEnableOption "Weekly unattended NixOS system switch and reboot";

    timersEnable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable the weekly systemd timers (keep false for initial deploy + dry-run).";
    };

    role = lib.mkOption {
      type = lib.types.enum [ "cloudbox" "devbox" "gamebox" ];
      description = "Host role for the weekly unattended switch and reboot schedule.";
    };

    emHookEnabled = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "On devbox, enable calling /home/dev/projects/eternal-machinery/bin/host-reboot pre|post (keep false until eternal-machinery-m1pip merges).";
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      systemd.tmpfiles.rules =
        [
          "d /var/lib/weekly-reboot 0755 root root - -"
          # Writable by dev so `turn-cut-notice snapshot-goose` can save
          # goose-snap-<week>.json without making the parent dir dev-writable.
          "d /var/lib/weekly-reboot/snapshots 0755 dev users - -"
        ]
        ++ lib.optionals (cfg.role == "gamebox") [
          "d /var/lib/weekly-reboot/cfp-prefetch 0755 root root - -"
        ];
    }

    (lib.mkIf isDriver {
      environment.systemPackages = [ weeklyRebootPkg ];
    })

    (lib.mkIf (cfg.role == "gamebox") {
      environment.systemPackages = [
        turnCutNotice
        pkgs.sqlite
      ];
    })

    (lib.mkIf (cfg.role == "devbox") {
      systemd.services = {
        weekly-reboot-prepin = mkService {
          description = "Weekly reboot: pin origin/main SHA and check flake.lock PR";
          execStart = "${weeklyRebootPkg}/bin/weekly-reboot pre-pin";
          timeoutStartSec = "10min";
        };

        weekly-reboot-prebuild-gamebox = mkService {
          description = "Weekly reboot: pre-build pinned NixOS closure for gamebox";
          execStart = "${weeklyRebootPkg}/bin/weekly-reboot pre-build --host gamebox";
          timeoutStartSec = "60min";
          memoryMax = "8G";
        };

        weekly-reboot-prebuild-devbox = mkService {
          description = "Weekly reboot: pre-build pinned NixOS closure for devbox";
          execStart = "${weeklyRebootPkg}/bin/weekly-reboot pre-build --host devbox";
          timeoutStartSec = "60min";
          memoryMax = "8G";
        };

        weekly-reboot-gamebox = mkService {
          description = "Weekly reboot: switch, reboot, and verify gamebox over SSH";
          execStart = "${weeklyRebootPkg}/bin/weekly-reboot run --host gamebox";
          timeoutStartSec = "90min";
          memoryMax = "8G";
        };

        weekly-reboot = mkService {
          description = "Weekly reboot: switch and reboot devbox";
          execStart = "${weeklyRebootPkg}/bin/weekly-reboot run --host devbox${lib.optionalString cfg.emHookEnabled " --em-hook-enabled"}";
          timeoutStartSec = "90min";
          memoryMax = "8G";
        };

        weekly-reboot-verify = mkService {
          description = "Weekly reboot: post-boot verification and reconcile on devbox";
          execStart = "${weeklyRebootPkg}/bin/weekly-reboot verify --host devbox";
          timeoutStartSec = "20min";
          wantedBy = [ "multi-user.target" ];
          conditionPathExists = "/var/lib/weekly-reboot/pending-devbox.json";
        };

        weekly-reboot-watch-cloudbox = mkService {
          description = "Weekly reboot: watch cloudbox slot and check peer staleness";
          execStart = "${weeklyRebootPkg}/bin/weekly-reboot watch-peer --peer cloudbox";
          timeoutStartSec = "60min";
        };
      };

      systemd.timers = {
        weekly-reboot-prepin = mkWeeklyTimer {
          description = "Weekly reboot pre-pin (Tue 07:30 UTC)";
          onCalendar = "Tue *-*-* 07:30:00 UTC";
          unit = "weekly-reboot-prepin.service";
        };

        weekly-reboot-prebuild-gamebox = mkWeeklyTimer {
          description = "Weekly reboot pre-build for gamebox (Tue 07:35 UTC)";
          onCalendar = "Tue *-*-* 07:35:00 UTC";
          unit = "weekly-reboot-prebuild-gamebox.service";
        };

        weekly-reboot-prebuild-devbox = mkWeeklyTimer {
          description = "Weekly reboot pre-build for devbox (Tue 07:35 UTC)";
          onCalendar = "Tue *-*-* 07:35:00 UTC";
          unit = "weekly-reboot-prebuild-devbox.service";
        };

        weekly-reboot-gamebox = mkWeeklyTimer {
          description = "Weekly reboot slot 1: gamebox (Tue 08:10 UTC)";
          onCalendar = "Tue *-*-* 08:10:00 UTC";
          unit = "weekly-reboot-gamebox.service";
        };

        weekly-reboot = mkWeeklyTimer {
          description = "Weekly reboot slot 2: devbox (Tue 08:30 UTC)";
          onCalendar = "Tue *-*-* 08:30:00 UTC";
          unit = "weekly-reboot.service";
        };

        weekly-reboot-watch-cloudbox = mkWeeklyTimer {
          description = "Weekly reboot peer watch for cloudbox (Tue 09:35 UTC)";
          onCalendar = "Tue *-*-* 09:35:00 UTC";
          unit = "weekly-reboot-watch-cloudbox.service";
        };
      };
    })

    (lib.mkIf (cfg.role == "cloudbox") {
      systemd.services = {
        weekly-reboot-prebuild = mkService {
          description = "Weekly reboot: pre-build pinned NixOS closure for cloudbox";
          execStart = "${weeklyRebootPkg}/bin/weekly-reboot pre-build --host cloudbox";
          timeoutStartSec = "60min";
          memoryMax = "8G";
        };

        weekly-reboot = mkService {
          description = "Weekly reboot: switch and reboot cloudbox";
          execStart = "${weeklyRebootPkg}/bin/weekly-reboot run --host cloudbox";
          timeoutStartSec = "90min";
          memoryMax = "8G";
          execStopPost = pkgs.writeShellScript "weekly-reboot-cloudbox-stop-post" ''
            set -u
            if [ -e /run/weekly-reboot-lgtm-hold ] && [ ! -e /var/lib/weekly-reboot/pending-cloudbox.json ]; then
              ${pkgs.coreutils}/bin/rm -f /run/weekly-reboot-lgtm-hold
              ${pkgs.systemd}/bin/systemctl start --no-block lgtm-mono.service || true
            fi
          '';
        };

        weekly-reboot-verify = mkService {
          description = "Weekly reboot: post-boot verification and reconcile on cloudbox";
          execStart = "${weeklyRebootPkg}/bin/weekly-reboot verify --host cloudbox";
          timeoutStartSec = "20min";
          wantedBy = [ "multi-user.target" ];
          conditionPathExists = "/var/lib/weekly-reboot/pending-cloudbox.json";
        };
      };

      systemd.timers = {
        weekly-reboot-prebuild = mkWeeklyTimer {
          description = "Weekly reboot pre-build for cloudbox (Tue 07:35 UTC)";
          onCalendar = "Tue *-*-* 07:35:00 UTC";
          unit = "weekly-reboot-prebuild.service";
        };

        weekly-reboot = mkWeeklyTimer {
          description = "Weekly reboot slot 3: cloudbox (Tue 09:05 UTC)";
          onCalendar = "Tue *-*-* 09:05:00 UTC";
          unit = "weekly-reboot.service";
        };
      };
    })
  ]);
}
