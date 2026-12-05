# devbox's self-hosted runner for johnnymo87/my-podcasts (bead lgtm-0q1b.67).
# Implementation and rationale: modules/private-ci-runners.nix (the same
# module cloudbox's private-repo runners use). The workflow asks for
# `runs-on: [self-hosted, devbox-ci]` on pushes and same-repo PRs only.
#
# my-podcasts is PUBLIC. Jonathan, 2026-12-05: "my-podcasts should run on
# devbox not cloudbox". It is allowed by name in publicRepos, which makes the
# runner's guard require GitHub to hold every fork PR's workflow for approval
# (repo setting approval_policy = all_external_contributors) instead of
# requiring privacy; my-podcasts' ci.yaml sends fork PRs to ubuntu-latest.
# Its only collaborator is its owner; adding one with write access would
# defeat the approval lock (their pushes are not fork PRs).
#
# SIZING. devbox (16 CPUs) already runs the em-ci containers (em-ci.nix,
# unpinned, up to 10 CPUs / 14 GiB). This one container is pinned to CPUs
# 14-15 and capped at 3 GiB; the slice caps are the same, as it is alone.
{ pkgs, ... }:
{
  imports = [ ../../modules/private-ci-runners.nix ];

  # Reuses the github_api_token value (the owner's gh token on this host) as a
  # separate root-only file, as on cloudbox. Registration needs Administration
  # write on my-podcasts; the guard reads its fork-approval setting and its
  # collaborators. If the token lacks either, the runner never comes up and
  # my-podcasts' required `build` check queues: check
  #   gh api repos/johnnymo87/my-podcasts/actions/runners --jq '.runners[]|.name+" "+.status'
  # A fine-grained token scoped to my-podcasts alone would be tighter.
  sops.secrets.pci_runner_token.key = "github_api_token";

  services.private-ci-runners = {
    enable = true;
    namePrefix = "devbox";
    labels = [ "devbox-ci" ];
    # my-podcasts' audio tests skip without ffmpeg; GitHub's images have it.
    extraTools = [ pkgs.ffmpeg-headless ];
    publicRepos = [ "johnnymo87/my-podcasts" ];
    runners = {
      # 10.233.73.0/30: em-ci holds 10.233.71.x on this host.
      pci-mp = { repo = "johnnymo87/my-podcasts"; hostAddress = "10.233.73.1"; localAddress = "10.233.73.2"; allowedCPUs = "14-15"; };
    };
    cpus = 2;
    memoryMax = "3G";
    sliceCpus = 2;
    sliceAllowedCPUs = "14-15";
    sliceMemoryMax = "3G";
    tokenSecret = "pci_runner_token";
    externalInterface = "enp1s0";
    # One resolver per operator, Quad9 first, as devbox's own (hardware.nix,
    # workstation-dkts): Cloudflare's path from devbox has dropped for minutes.
    nameservers = [ "9.9.9.9" "8.8.8.8" "1.1.1.1" ];
    # em-ci's figure for this host (root also holds the nix store).
    watchdogMinFreeGiB = 10;
  };

  # Container roots go on em-ci's state Volume (mounted at
  # /var/lib/nixos-containers by em-ci-runners.nix, nofail). Without the
  # Volume, do not start on root.
  systemd.services."container@pci-mp".unitConfig.RequiresMountsFor = [ "/var/lib/nixos-containers" ];
}
