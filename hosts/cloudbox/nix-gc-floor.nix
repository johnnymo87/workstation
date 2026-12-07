# nix-gc-floor (cloudbox): disk-triggered garbage collection of DEAD store paths.
#
# Reuses ../devbox/nix-gc-floor.sh with thresholds sized for cloudbox's 787 GiB
# root filesystem and NVMe throughput (bead workstation-cvau).
#
# WHY. Cloudbox hosts both agent sessions (running `nix flake check`, builds)
# and self-hosted CI runners (private-ci + upcoming eternal-machinery heavy
# jobs using Nix/devenv closures via the host nix-daemon). Between the nightly
# 03:00 disk-cleanup runs, dead Nix store paths can accumulate tens of GiB
# intraday. This unit collects only ALREADY-DEAD paths, never touches any
# generation or GC root, and runs inside a memory- and I/O-capped cgroup so it
# cannot starve sshd or live agent sessions.
#
# THRESHOLDS against cloudbox's other lines (787 GiB root, ~755 GiB non-reserved):
#   160 GiB  target (~79% used): room for another heavy CI / flake-check burst
#   120 GiB  trigger (~84% used): acts right around disk-watch's 85% warn line
#    40 GiB  nix.settings.min-free (in-build backstop)
#    25 GiB  em-ci-disk-watchdog stops em-ci runner containers
#    20 GiB  pci-disk-watchdog stops private-ci runner containers
{ config, pkgs, lib, ... }:

let
  floor = pkgs.writeShellApplication {
    name = "nix-gc-floor";
    runtimeInputs = [ pkgs.coreutils config.nix.package ];
    text = builtins.readFile ../devbox/nix-gc-floor.sh;
  };
in
{
  systemd.services.nix-gc-floor = {
    description = "Collect dead nix store paths when root free space is low";
    environment = {
      GC_FLOOR_TRIGGER_GIB = "120";
      GC_FLOOR_TARGET_GIB = "160";
      GC_FLOOR_BACKOFF_MIN = "30";
      GC_FLOOR_BACKOFF_BYPASS_GIB = "5";
      GC_FLOOR_MIN_USEFUL_GIB = "2";
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe floor;
      StateDirectory = "nix-gc-floor";
      # Cloudbox's NVMe runs the `none` scheduler, so blk-throttle io.max is
      # what actually bounds GC I/O rather than ionice classes.
      IOReadBandwidthMax = "/nix/store 80M";
      IOWriteBandwidthMax = "/nix/store 80M";
      IOReadIOPSMax = "/nix/store 500";
      IOWriteIOPSMax = "/nix/store 500";
      MemoryHigh = "1536M";
      MemoryMax = "2G";
      MemorySwapMax = "0";
      Nice = 19;
      CPUSchedulingPolicy = "idle";
    };
  };

  systemd.timers.nix-gc-floor = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "15min";
    };
  };
}
