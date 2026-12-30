# cfp-prefetch on the NixOS hosts (cloudbox, devbox, gamebox): keep the private
# claude-failover-proxy / cfp-shaper release assets, and the source trees of the
# private repos behind ask-question and teamclaude, seeded in the store so no
# nix-daemon needs a GitHub credential. See pkgs/cfp-prefetch/default.nix for
# why the token left the daemon and why seeding is sound.
#
# Every 15 minutes, as dev, the timer seeds from TWO trees:
#   - github:johnnymo87/workstation (origin/main; the repo is public). An
#     auto-bump PR that merged minutes ago is seeded before any worktree off
#     origin/main -- an agent's `nix flake check`, goose-cutover, a switch --
#     tries to build it;
#   - the root checkout ~/projects/workstation, which pull-workstation may hold
#     behind origin/main (it skips a dirty tree) and which is what a plain
#     `sudo nixos-rebuild switch` there builds.
# A tree carrying a bump that is on neither (an unmerged branch) still needs
# `nix run .#cfp-prefetch -- --flake .` by hand (rebuilding skill).
#
# gamebox does not depend on its GitHub token here: weekly-reboot seeds its source trees from
# devbox. It sets `services.cfp-prefetch.seededRemotely = true`, which passes
# --trees-seeded-remotely, so an unseeded TREE there is a logged warning rather
# than a unit that fails every 15 minutes. Without the option (cloudbox,
# devbox) an unseedable tree or asset still fails loudly.
#
# A failing run alerts through pigeon (once a day while it keeps failing),
# because otherwise the first sign is a 404 in somebody's build hours later.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.cfp-prefetch;
  seedFlags = lib.optionalString cfg.seededRemotely " --trees-seeded-remotely";
  cfpPrefetch = pkgs.callPackage ../pkgs/cfp-prefetch { };
  driftAlert = pkgs.callPackage ../pkgs/opencode-drift-alert { };
  run = pkgs.writeShellScript "cfp-prefetch-run" ''
    set -u
    rc=0
    for flake in github:johnnymo87/workstation /home/dev/projects/workstation; do
      if ! ${lib.getExe cfpPrefetch} --flake "$flake"${seedFlags}; then
        echo "cfp-prefetch: seeding from $flake failed" >&2
        rc=1
      fi
    done
    if [ "$rc" -ne 0 ]; then
      ${driftAlert} /var/lib/cfp-prefetch/alert.state \
        "cfp-prefetch-failed:$(date +%F)" \
        "cfp-prefetch on $(hostname) failed: a private release asset or source tree (claude-failover-proxy, cfp-shaper, ask-question, teamclaude) is not seeded, so system builds will 404 on api.github.com. journalctl -u cfp-prefetch -n 50" \
        0 || true
    fi
    exit "$rc"
  '';
in
{
  options.services.cfp-prefetch.seededRemotely = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = ''
      This host may lack a GitHub credential and its private source trees are
      seeded from another host (weekly-reboot does gamebox's from devbox). An
      unseeded tree with no credential then logs a warning and does not fail
      the unit. Release assets are unaffected: they still fail loudly.
    '';
  };

  config = {
    environment.systemPackages = [ cfpPrefetch ];

    systemd.services.cfp-prefetch = {
      description = "Seed the private claude-failover-proxy release assets and private source trees into the Nix store";
      after = [ "network-online.target" "nix-daemon.socket" ];
      wants = [ "network-online.target" ];
      # nix (the client), git (flake eval of a git checkout), hostname.
      path = [ config.nix.package pkgs.git pkgs.nettools pkgs.coreutils ];
      environment.HOME = "/home/dev";
      serviceConfig = {
        Type = "oneshot";
        User = "dev";
        Group = config.users.users.dev.group;
        # Holds the alert throttle state; owned by dev.
        StateDirectory = "cfp-prefetch";
        # Reads the dev-owned /run/secrets/github_api_token; holds it only in
        # gh's environment for the download.
        ExecStart = run;
        Nice = 10;
        IOSchedulingClass = "idle";
        TimeoutStartSec = "15min";
      };
    };

    systemd.timers.cfp-prefetch = {
      description = "cfp release-asset seed (every 15 min)";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "15min";
        RandomizedDelaySec = "1min";
      };
    };
  };
}
