# cloudbox's em-ci runners for johnnymo87/eternal-machinery (bead
# eternal-machinery-9zwwd). Implementation and rationale: modules/em-ci-runners.nix.
#
# ROLE. Primary capacity next to gamebox (Jonathan, 2026-12-07: "If we have
# spare capacity, I wouldn't mind running some builds on cloudbox too", then
# "Let's invite EM to run heavy jobs too, this box is beefy"). Unlike devbox's
# runners these carry their labels permanently: em-ci (the Elixir job),
# em-ci-light (lint, conformance, agno, frontend) and em-ci-control (Detect
# changes, Docs guard, CI Passed). ci.yml asks for labels only, never an arch,
# so GitHub spreads jobs over gamebox's and cloudbox's runners by itself.
# devbox's em-ci-failover counts these as primary runners (prefix cloudbox-):
# devbox overflow starts only when every gamebox AND cloudbox runner is busy,
# and devbox failover only when all of them are offline.
#
# SIZING. cloudbox (16 vCPU aarch64, 62 GiB, zram swap) is the agents' host
# first, and already runs 3 private-ci runners (hosts/cloudbox/private-ci.nix:
# machine-pci.slice, CPUs 10-15, 6 CPUs / 10 GiB together). Here:
# - each container 4 CPUs / 6 GiB, as on devbox, which runs the same aarch64
#   jobs heavy and light in failover. Measured peaks (container anon+shmem,
#   bead eternal-machinery-3tv22): Conformance 4.2 GiB, Elixir 3.2, Agno 1.4,
#   Linters 1.5 (gamebox's lint job has reached 2.9).
# - machine-emci.slice caps both together at 6 CPUs on cpuset 4-9 and
#   12 GiB with no swap. private-ci has 10-15, so the two CI tenants never
#   share a CPU, and CPUs 0-3 never run CI. CI as a whole (both slices) can
#   hold at most 22 GiB of RAM (40 GiB left to the agents) and 12 CPUs.
# - machine.slice CPUWeight 20 (set here; it holds both CI slices): under
#   contention the agents (user.slice) and system services (100 each) get
#   ~5x CI's share on every CPU. A CI slice's own CPUWeight only competes with
#   its siblings under machine.slice.
# - GROWTH: the slice is sized for 2 runners at their caps. gamebox measured a
#   busy runner averaging 0.9 cores, so 3-4 runners fit the same 6-CPU slice;
#   raise the slice's memoryMax by 6G per runner past 2 (each runner needs a
#   /30 below). Disk is the real limit (next).
#
# DISK. No stateDevice: container roots share cloudbox's root filesystem. Per
# runner, measured on devbox's identical containers: 3.2-3.7 GiB (checkout and
# devenv state incl. the per-job Postgres data under work/ ~1.6 GiB, warm
# caches ~0.2 GiB, container root rest); work/ is wiped on every container
# start. The devenv closure lands once in the host's nix store (shared, a few
# GiB, collected by the host's GC). The disk watchdog stops these containers
# when root has under watchdogMinFreeGiB free, well before the agents run out.
#
# AARCH64. Same arch as devbox, whose runners have run every job (heavy and
# light) in failover; no known gap. The Elixir job ran ~38 min there vs ~25 on
# gamebox's x86 (em-ci-failover.sh, LIGHT LABEL); cloudbox's cores are
# untested.
#
# HOST NIX-DAEMON. The containers reach it (devenv). It carries no credential,
# its build users cannot reach the host's own services, loopback, metadata or
# private ranges (fenceBuilders), and it is capped at 8 CPUs / 16 GiB
# (hosts/cloudbox/configuration.nix); builds it does for a job count there, not
# in machine-emci.slice.
#
# REGISTRATION. Reuses the github_api_token value (johnnymo87's PAT, repo
# scope, which includes runner registration on his repos), as its own root-only
# file, the way private-ci.nix registers cloudbox's other runners.
#
# Adding a runner: next free /30 is 10.233.71.9/.10; names must match em-ci-*
# (egress fence) and stay <= 11 chars. Postgres on 127.0.0.1:5434 is per
# container (private network namespace), so it can never meet the host's.
{ ... }:
{
  imports = [ ../../modules/em-ci-runners.nix ];

  sops.secrets.em_ci_runner_token.key = "github_api_token";

  # Both CI tenants (machine-emci, machine-pci) live under machine.slice.
  systemd.slices.machine.sliceConfig.CPUWeight = 20;

  services.em-ci-runners = {
    enable = true;
    namePrefix = "cloudbox";
    runners = {
      em-ci-1 = { n = 1; hostAddress = "10.233.71.1"; localAddress = "10.233.71.2"; extraLabels = [ "em-ci" "em-ci-light" "em-ci-control" ]; };
      em-ci-2 = { n = 2; hostAddress = "10.233.71.5"; localAddress = "10.233.71.6"; extraLabels = [ "em-ci" "em-ci-light" "em-ci-control" ]; };
    };
    cpus = 4;
    memoryMax = "6G";
    slice = { cpus = 6; allowedCPUs = "4-9"; memoryMax = "12G"; };
    stateDevice = null;
    externalInterface = "eth0";
    fenceBuilders = true;   # FODs from jobs cannot reach host-local services (modules/em-ci-runners.nix)
    patSecret = "em_ci_runner_token";
    watchdogMinFreeGiB = 25;
  };
}
