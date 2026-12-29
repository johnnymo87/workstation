# cloudbox's em-ci runners for johnnymo87/eternal-machinery (bead
# eternal-machinery-9zwwd). Implementation and rationale: modules/em-ci-runners.nix.
#
# ROLE. Primary capacity next to gamebox (Jonathan, 2026-12-07: "If we have
# spare capacity, I wouldn't mind running some builds on cloudbox too", then
# "Let's invite EM to run heavy jobs too, this box is beefy"). Unlike devbox's
# runners these carry their labels whenever the SCHEDULE (below) has them on:
# em-ci (the Elixir job),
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
# - machine-emci.slice caps all four together at 8 CPUs on cpuset 2-9 and
#   24 GiB with no swap (Jonathan 2026-12-08: "3-4 runners would be nice").
#   private-ci has 10-15, so the two CI tenants never share a CPU, and CPUs
#   0-1 never run CI. CI as a whole (both slices) can hold at most 34 GiB of
#   RAM and 14 CPUs; with the nix-daemon's own 16 GiB cap the worst case
#   leaves the agents ~12 GiB of 62, but that needs four jobs at their 6 GiB
#   caps at once (the largest measured peak is 4.2 GiB; typical 1.5-3).
# - Why 8 CPUs and not 6: the Elixir job took ~38 min on devbox's aarch64 at
#   4 CPUs against a 55-min timeout and is CPU-bound in bursts, so four of
#   them at once on 6 CPUs looked too tight. 8 is a guess, not a measurement:
#   four concurrent Elixir jobs on cloudbox are untested, agents outweigh CI
#   5:1 on 2-9 under contention, and builds the nix-daemon runs for jobs are
#   outside this slice (unpinned, 8-CPU cap). If Elixir times out here, send it
#   to fewer cloudbox runners (drop em-ci from some) rather than add CPUs.
# - Every em-ci container runs at OOMScoreAdjust 800: when the host runs out
#   of memory, CI is killed before agent work.
# - machine.slice CPUWeight 20 (set here; it holds both CI slices): under
#   contention the agents (user.slice) and system services (100 each) get
#   ~5x CI's share on every CPU, including 2-9. A CI slice's own CPUWeight
#   only competes with its siblings under machine.slice.
# - GROWTH: 4 is the ceiling here without taking CPUs 0-1 or private-ci's
#   10-15; a fifth runner would need +6G memoryMax and another /30.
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
# SWITCH (beads eternal-machinery-evos1, stue2). Jonathan 2026-12-08: "make
# this smarter and it only switches off based on pressure from other things on
# cloudbox, not based on time". em-ci-schedule.timer (every minute) keeps the
# runners' labels at em-ci/em-ci-light/em-ci-control while everything on
# cloudbox outside machine-emci.slice (his sessions, their builds, private-ci,
# the nix-daemon) leaves room, and at em-ci-off-until-<epoch> + em-ci-off-why-<signal>
# markers once it does not, so no new job matches; a job already running
# finishes. devbox's em-ci-failover posts each switch to #em-alerts.
# Signals, marks and their measurement: `schedule.pressure` (module defaults)
# and pkgs/em-ci-schedule/lib.sh; the marks' calibration (a 90-min sample of
# cloudbox in working hours, 12-08) and the audit that made the CPU signal a
# five-minute mean (12-29, bead nca33) are in the runbook. The containers stay up either way (idle runners
# cost ~0.1 GiB each).
# Runbook (toggle, variable forms): docs/runbooks/em-ci-runners.md.
# Toggle, from any host with gh: em-ci-cloudbox status | on | off | auto
# (on/off lapse at midnight unless --until/--forever; pkgs/em-ci-schedule).
# devbox's failover reads the marker: a yielding cloudbox is neither capacity
# nor an outage.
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
# Adding a runner: next free /30 is 10.233.71.17/.18; names must match em-ci-*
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
      em-ci-3 = { n = 3; hostAddress = "10.233.71.9"; localAddress = "10.233.71.10"; extraLabels = [ "em-ci" "em-ci-light" "em-ci-control" ]; };
      em-ci-4 = { n = 4; hostAddress = "10.233.71.13"; localAddress = "10.233.71.14"; extraLabels = [ "em-ci" "em-ci-light" "em-ci-control" ]; };
    };
    cpus = 4;
    memoryMax = "6G";
    slice = { cpus = 8; allowedCPUs = "2-9"; memoryMax = "24G"; };
    stateDevice = null;
    externalInterface = "eth0";
    fenceBuilders = true;   # FODs from jobs cannot reach host-local services (modules/em-ci-runners.nix)
    patSecret = "em_ci_runner_token";
    watchdogMinFreeGiB = 25;
    # Yields to pressure from the rest of cloudbox; toggle with em-ci-cloudbox
    # (beads eternal-machinery-evos1, stue2). See SWITCH above.
    schedule = { };
  };
}
