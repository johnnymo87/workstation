# cfp-prefetch on the NixOS hosts (cloudbox, devbox): keep the private
# claude-failover-proxy / cfp-shaper release assets seeded in the store so no
# nix-daemon needs a GitHub credential. See pkgs/cfp-prefetch/default.nix for
# why the token left the daemon and why seeding is sound.
#
# The timer covers the unattended case: an auto-bump PR merges, the next
# pull-workstation brings it into the root checkout, and within the hour the new
# asset is in the store before anyone builds it. For a worktree that carries a
# bump the root checkout has not seen, run `cfp-prefetch --flake .` by hand
# before building (the rebuilding skill says so).
{ config, lib, pkgs, ... }:

let
  cfpPrefetch = pkgs.callPackage ../pkgs/cfp-prefetch { };
in
{
  environment.systemPackages = [ cfpPrefetch ];

  systemd.services.cfp-prefetch = {
    description = "Seed the private claude-failover-proxy release assets into the Nix store";
    after = [ "network-online.target" "nix-daemon.socket" ];
    wants = [ "network-online.target" ];
    # nix (the client) and git (flake eval of a git checkout) from the system.
    path = [ config.nix.package pkgs.git ];
    environment.HOME = "/home/dev";
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      # Reads the dev-owned /run/secrets/github_api_token; holds it only in
      # gh's environment for the download.
      ExecStart = "${lib.getExe cfpPrefetch} --flake /home/dev/projects/workstation";
      Nice = 10;
      IOSchedulingClass = "idle";
    };
  };

  systemd.timers.cfp-prefetch = {
    description = "Hourly cfp release-asset seed";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "1h";
      RandomizedDelaySec = "5min";
    };
  };
}
