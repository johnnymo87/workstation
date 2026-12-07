# devbox's em-ci runners. Implementation and rationale:
# modules/em-ci-runners.nix. Design: docs/plans/2026-10-11-em-ci-gamebox-design.md.
{ ... }:
{
  imports = [ ../../modules/em-ci-runners.nix ];

  services.em-ci-runners = {
    fenceBuilders = true;   # FODs from jobs cannot reach host-local services (modules/em-ci-runners.nix)
    enable = true;
    namePrefix = "devbox";
    # One /30 per container: host side .1/.5/.9, container side .2/.6/.10.
    runners = {
      em-ci-1 = { n = 1; hostAddress = "10.233.71.1"; localAddress = "10.233.71.2"; };
      em-ci-2 = { n = 2; hostAddress = "10.233.71.5"; localAddress = "10.233.71.6"; };
      # Control-only runner (eternal-machinery bead bq50q). ci.yml's tiny control
      # jobs (Detect changes, Docs guard, CI Passed) ask for em-ci-control. em-ci-1/2
      # also carry em-ci-light in overflow and spend it on 12-min Linters runs, so
      # control jobs queued 15-25 min. This one is registered with em-ci-control
      # ONLY, and em-ci-failover (em-ci-failover.nix) holds em-ci and em-ci-light
      # off it in every mode. Docs guard is a full-history checkout plus python3
      # (no devenv shell), hence the small cap.
      em-ci-3 = {
        n = 3;
        hostAddress = "10.233.71.9";
        localAddress = "10.233.71.10";
        extraLabels = [ "em-ci-control" ];
        cpus = 2;
        memoryMax = "2G";
      };
    };
    cpus = 4;
    memoryMax = "6G";
    # devbox swaps to zram, whose pages live in host RAM: uncapped, a job at
    # MemoryMax kept growing into it. With this cap a container's real ceiling
    # is MemoryMax + at most ~0.5G (1G at zram's 2:1 or better), which
    # em-ci-failover's overflow memory gate budgets for (bead 3tv22).
    memorySwapMax = "1G";
    stateDevice = "/dev/disk/by-id/scsi-0HC_Volume_107073920";
    externalInterface = "enp1s0";
  };

  # /tmp/credo-diff-<ts> checkouts left by local `mix credo diff` runs are
  # removed by hosts/devbox/credo-diff-sweep.nix (it replaced a tmpfiles rule
  # here that atime kept from firing).
}
