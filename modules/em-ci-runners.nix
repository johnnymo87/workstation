# Self-hosted GitHub Actions runners for johnnymo87/eternal-machinery.
#
# Declarative NixOS containers, each running one non-ephemeral runner (default
# labels: self-hosted, Linux, plus the host architecture, e.g. ARM64 on devbox,
# X64 on gamebox, plus em-ci). The eternal-machinery workflow
# (.github/workflows/ci.yml) routes its heavy jobs here when the repo variable
# HEAVY_RUNNER (or a PR label / dispatch input) says so; otherwise they stay on
# GitHub-hosted runners. ci.yml is moving to request ["self-hosted","em-ci"]
# (docs/plans/2026-10-11-em-ci-gamebox-design.md §5).
#
# Spec: eternal-machinery docs/plans/2026-10-07-ci-self-hosted-plan.md, "PR-2".
# Beads: eternal-machinery-0oycj (epic), -0oycj.4 (this module).
# Runbook: eternal-machinery docs/runbooks/ci-self-hosted.md. There is no hosted
# fallback (Jonathan, 2026-11-27: "no GitHub hosted runners, either gamebox or
# devbox"): every CI job, the required check included, needs one of these runners.
#
# WHY CONTAINERS. The CI suites start their own Postgres on 127.0.0.1:5434,
# which is exactly where devbox's live eternal-machinery stack listens. Each
# container has a private network namespace, so its loopback 5434 is its own
# and the host's is unreachable (the host's 127.0.0.1 is not routable from a
# veth). The isolation is against accidents, not hostile code: the repo is
# the owner's own, and the runner never runs as `dev`.
#
# DISK. Container roots live under /var/lib/nixos-containers. With stateDevice
# set (devbox's 30 GB Volume), container writes (workspace, caches, private
# /tmp) cannot fill root; only the host nix-daemon's store growth (devenv
# closures) lands on root, governed by nix.gc/min-free. With stateDevice = null
# (gamebox), container roots share the root filesystem, so both container
# writes and host store growth land on root. The watchdog below guards against
# root running out in either mode.
#
# RESOURCES. Each container is capped at `cpus` CPUs and `memoryMax` RAM, unless
# the runner sets its own (devbox's control-only em-ci-3 does), and at
# `memorySwapMax` swap where set (devbox: its swap is zram, i.e. host RAM).
# With `slice` set (cloudbox), all containers also share machine-emci.slice,
# which caps them together to a cpuset, a CPU quota and RAM, with no swap. Builds
# that the host nix-daemon performs on a container's behalf run in nix-daemon's
# cgroup and are NOT covered by these caps, nor by the container egress fence
# (a fixed-output derivation runs in the host network namespace as a nixbld
# user). So, on cloudbox and devbox (flake.nix ci-runners-wiring asserts all
# three): the daemon carries no credential (the private cfp assets are seeded by
# modules/cfp-prefetch.nix instead); nixbld-egress-fence (fenceBuilders) keeps
# builds off the host's own services, loopback, link-local and private ranges;
# and on cloudbox the daemon is capped itself (CPUQuota 800%, MemoryMax 16G).
# gamebox has neither the fence nor the daemon assertions yet.
# Accepted risk: the closures substitute from public caches.
#
# GC ROOTS. devenv registers indirect GC roots under the job's workspace
# (*/.devenv/...). Previously, /var/lib/em-ci/work/... only existed inside the
# container, so host collectors (nix-gc-floor, weekly nix.gc, min-free,
# home-manager autoExpire) treated those indirect roots as dangling and could
# delete a running job's closure mid-run (devbox 2026-12-27, run 52040880862).
# Each container now uses a distinct workDir = "/var/lib/em-ci/work/${name}"
# and the host exposes /var/lib/em-ci/work/${name} as a symlink
# (systemd.tmpfiles.rules L+) to
# /var/lib/nixos-containers/${name}/var/lib/em-ci/work/${name}, so indirect
# roots resolve on the host for every collector while a job runs.
# To prevent idle or stopped containers from pinning old 7+ GiB closures on
# disk indefinitely, ACTIONS_RUNNER_HOOK_JOB_COMPLETED (on job exit) and
# container@${name} postStop (on container stop) remove /nix/store/* symlinks
# directly under */.devenv/ and under */.devenv/gc/ in that container's
# workDir, leaving .devenv/state (e.g. venv python) and the rest of the warm
# workspace intact.
#
# RUNNER VERSION. GitHub deprecates old runner versions after a grace window
# (currently ~63 days after a newer version becomes available) and stops
# queueing jobs to them; the NixOS module disables auto-update. The package
# comes from stable nixpkgs (`pkgs.github-runner`, as in
# modules/private-ci-runners.nix), whose flake.lock pin is refreshed weekly by
# update-flake-lock.yml — a manual `nixos-rebuild switch` on each host is still
# required to deploy the newer runner. (nixpkgs-unstable is pinned for gamebox's
# CUDA Sunshine and excluded from weekly updates, so taking github-runner from
# it let the runner fall behind stable and hit GitHub's deprecation cutoff.)
# CHECK: inspect the evaluated version and ask GitHub for its cutoff date:
#   ver=$(nix eval --raw .#nixosConfigurations.cloudbox.config.containers.em-ci-1.config.services.github-runners.em-ci.package.version)
#   gh api "repos/johnnymo87/eternal-machinery/actions/runners/deprecations/$ver"
# If stable nixpkgs has not caught up yet, override only this package rather
# than bumping nixpkgs-unstable (which also rebuilds gamebox's CUDA Sunshine).
#
# VERIFY after a deploy (see the bead for the full list):
#   gh api repos/johnnymo87/eternal-machinery/actions/runners \
#     --jq '.runners[]|.name+" "+.status'                      # all online
#   sudo nixos-container run em-ci-1 -- curl -sm3 10.233.71.1:5434; echo $?  # must fail
#   sudo nixos-container run em-ci-1 -- runuser -u em-ci -- cat /run/em-ci/pat  # denied
{ config, lib, pkgs, devenvPkg, ... }:

let
  cfg = config.services.em-ci-runners;
  inherit (lib) mkOption mkEnableOption mkIf types;

  runnerPkg = pkgs.github-runner;

  # Fixed so files on the container state filesystem (stateDevice, else root)
  # keep a stable owner across rebuilds. Not used by anything on the host
  # (verified with getent at authoring time).
  ciUid = 2001;

  patInContainer = "/run/em-ci/pat";

  # Per-runner overrides fall back to the host-wide values.
  cpusOf = r: if r.cpus != null then r.cpus else cfg.cpus;
  memoryMaxOf = r: if r.memoryMax != null then r.memoryMax else cfg.memoryMax;

  # Remove /nix/store/* symlinks directly under .devenv/ (e.g. bash-bash,
  # profile) and under .devenv/gc/ (e.g. shell, task-config-*, procfilescript)
  # in a runner's workDir so idle or stopped containers do not pin old closures
  # forever. Never descends into .devenv/state (which holds the warm uv venv
  # python -> /nix/store/... symlink). Always exits 0 so cleanup never fails a
  # job or container stop. Uses find -H so passing a symlinked work_dir (e.g.
  # the host symlink) works without following symlinks inside the tree.
  # Optional arg 2 (expected_prefix): when set (host postStop), realpath of
  # work_dir must start with it so a container-controlled symlink cannot steer
  # cleanup outside the container root.
  cleanGcRootsScript = pkgs.writeShellScript "em-ci-clean-gc-roots" ''
    work_dir="''${1:-}"
    expected_prefix="''${2:-}"
    [ -n "$work_dir" ] && [ -d "$work_dir" ] || exit 0
    if [ -n "$expected_prefix" ]; then
      real_work=$(${pkgs.coreutils}/bin/realpath -- "$work_dir" 2>/dev/null || true)
      case "$real_work" in
        "$expected_prefix"*) ;;
        *) exit 0 ;;
      esac
    fi

    remove_store_links() {
      local link target
      while IFS= read -r -d "" link; do
        target=$(${pkgs.coreutils}/bin/readlink -- "$link" 2>/dev/null || true)
        case "$target" in
          /nix/store/*) ${pkgs.coreutils}/bin/rm -f -- "$link" ;;
        esac
      done
    }

    while IFS= read -r -d "" devenv_dir; do
      remove_store_links < <(${pkgs.findutils}/bin/find "$devenv_dir" -maxdepth 1 -type l -print0 2>/dev/null)
      if [ -d "$devenv_dir/gc" ] && [ ! -L "$devenv_dir/gc" ]; then
        remove_store_links < <(${pkgs.findutils}/bin/find "$devenv_dir/gc" -type l -print0 2>/dev/null)
      fi
    done < <(${pkgs.findutils}/bin/find -H "$work_dir" -maxdepth 6 \
      \( -type d \( -name .git -o -name _build -o -name deps -o -name node_modules \) -prune \) \
      -o \( -type d -name .devenv -print0 -prune \) 2>/dev/null)
    exit 0
  '';

  # ACTIONS_RUNNER_HOOK_JOB_COMPLETED takes a script path with no arguments and
  # must end in .sh/.ps1/.js (HostContext.GetDefaultShellForScript).
  jobCompletedHook = name: pkgs.writeShellScript "em-ci-job-completed-${name}.sh" ''
    exec ${cleanGcRootsScript} ${lib.escapeShellArg "/var/lib/em-ci/work/${name}"}
  '';

  egressFenceScript = ''
    set -euo pipefail
    ipt() { iptables -w -t mangle "$@"; }
    blanket=(PREROUTING -i ve-em-ci-+ -j DROP)
    hook=(PREROUTING -i ve-em-ci-+ -j em-ci-egress)

    # 1. Close everything while we work. Position 1, ahead of the hook.
    ipt -C "''${blanket[@]}" 2>/dev/null || ipt -I "''${blanket[@]:0:1}" 1 "''${blanket[@]:1}"

    # 2. (Re)build the fence chain; harmless while the blanket is first.
    ipt -N em-ci-egress 2>/dev/null || true
    ipt -F em-ci-egress
    ipt -A em-ci-egress -m addrtype --dst-type LOCAL -j DROP
    for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 127.0.0.0/8; do
      ipt -A em-ci-egress -d "$net" -j DROP
    done
    ipt -C "''${hook[@]}" 2>/dev/null || ipt -I "''${hook[@]:0:1}" 2 "''${hook[@]:1}"

    # 3. Verify, then open.
    [ "$(ipt -S em-ci-egress | grep -c -- '-j DROP')" -eq 7 ]
    ipt -C "''${hook[@]}"
    ipt -D "''${blanket[@]}"
    echo "em-ci egress fence installed"
  '';

  containerConfig = name: r: { ... }: {
    system.stateVersion = "25.11";

    # The host nix-daemon (bind-mounted socket) does the actual work; these
    # are client-side settings for `nix` and devenv inside the container.
    nix.settings.experimental-features = [ "nix-command" "flakes" ];

    # The devenv venv pip-installs generic-Linux wheels with native binaries
    # (ruff, for one). As on the devbox host, nix-ld supplies the loader;
    # without it they exit 127 "Could not start dynamically linked executable".
    programs.nix-ld.enable = true;

    # DNS. By default a container copies the host's resolv.conf, i.e. the
    # Hetzner resolvers 185.12.64.1/.2. Measured from devbox on 2026-10-08,
    # those dropped about half of all queries (dig: ~5/10 timeouts on each)
    # while 1.1.1.1 and 9.9.9.9 answered 10/10. glibc then waits its 5 s
    # retry timeout, and Erlang/Mix give up first: `mix deps.get` / hex
    # install failed with `{inet6,[inet6],nxdomain}` (httpc reports the
    # IPv6 error after the IPv4 fallback also failed). Bead
    # eternal-machinery-0oycj.11. CI makes many uncached lookups (nsncd does
    # not cache), so it also stops adding to the host's own resolver load.
    # Hetzner is left out entirely: as a third server with `rotate` it still
    # cost a 2 s timeout on about a third of lookups. The egress fence allows
    # public destinations, so no fence change.
    networking.useHostResolvConf = false;
    networking.nameservers = cfg.nameservers;
    networking.resolvconf.extraOptions = [ "timeout:2" "attempts:3" ];

    users.groups.em-ci.gid = ciUid;
    users.users.em-ci = {
      isSystemUser = true;
      uid = ciUid;
      group = "em-ci";
      home = "/var/lib/em-ci";
    };

    # /home stays empty: eternal-machinery's devenv.nix keys behaviour off
    # /home/dev existing, and prepare-workspace.sh refuses to run if it does.
    systemd.tmpfiles.rules = [
      "d /var/lib/em-ci              0750 em-ci em-ci -"
      "d /var/lib/em-ci/work         0750 em-ci em-ci -"
      "d /var/lib/em-ci/work/${name} 0750 em-ci em-ci -"
      "d /var/lib/em-ci/cache        0750 em-ci em-ci -"
    ];

    services.github-runners.em-ci = {
      enable = true;
      package = runnerPkg;
      # Upstream dropped node20; the NixOS module default may still ask for both.
      nodeRuntimes = [ "node24" ];
      url = "https://github.com/johnnymo87/eternal-machinery";
      # Explicit and distinct: the module defaults the name to the attr name,
      # which is the same in both containers and would collide.
      name = "${cfg.namePrefix}-em-ci-${toString r.n}";
      # Default labels (self-hosted, Linux, plus host arch: ARM64 on devbox,
      # X64 on gamebox) plus this one. ci.yml currently asks for
      # ["self-hosted","em-ci","ARM64"] and is moving to request
      # ["self-hosted","em-ci"] (docs/plans/2026-10-11-em-ci-gamebox-design.md §5).
      # em-ci-light (eternal-machinery bead bq50q): ci.yml's light jobs (lint,
      # conformance, agno, frontend) ask for it and the Elixir job for em-ci,
      # so devbox's failover reconciler (hosts/devbox/em-ci-failover.sh) can
      # give devbox the light jobs alone during overflow.
      #
      # Per-runner override (r.extraLabels): devbox's control-only runner
      # registers with em-ci-control alone (hosts/devbox/em-ci.nix).
      extraLabels = r.extraLabels;
      # A config or token change re-registers under the same name.
      replace = true;
      ephemeral = false;
      tokenFile = patInContainer;
      user = "em-ci";
      group = "em-ci";
      # On disk (container state filesystem: stateDevice, else root), not the
      # default tmpfs RuntimeDirectory. The module wipes workDir on every service
      # start: one cold job per restart.
      workDir = "/var/lib/em-ci/work/${name}";

      extraEnvironment = {
        EM_CI_RUNNER = "1";
        EM_CI_CACHE_DIR = "/var/lib/em-ci/cache";
        EM_CI_CPUS = toString (cpusOf r);
        ACTIONS_RUNNER_HOOK_JOB_COMPLETED = "${jobCompletedHook name}";
      };

      extraPackages = (with pkgs; [
        bash gawk gnused gnugrep coreutils findutils diffutils procps
        util-linux which file
        git gnutar gzip zstd xz curl jq
        python3
        # test/bin/test_shutdown-all.sh runs outside devenv shell and uses
        # real perl processes as daemon fixtures.
        perl
      ]) ++ [ devenvPkg ];

      serviceOverrides = {
        # Retry instead of staying dead. LOAD-BEARING, not a Wi-Fi workaround:
        # any container start that must (re-)register -- first boot, PAT
        # rotation via restartUnits -- fails its first attempt by construction.
        # The configure step (ExecStartPre) blocks the container's boot; the
        # container signals READY only when boot finishes; the host brings up
        # ve-em-ci-N (address, route) only after READY. So configure runs with
        # no network and fails ("Resource temporarily unavailable
        # (api.github.com:443)", first seen on gamebox). Upstream sets
        # Restart=no (hence mkForce), which left the runner offline until
        # restarted by hand. With the default RestartMode=normal the failure
        # ends the start job, boot completes, the veth comes up, and the retry
        # 60 s later succeeds.
        #
        # Two couplings: (1) configure must FAIL in under the host's 60 s
        # container@ start timeout (today ~37 s = timeout:2 x attempts:3 x 3
        # nameservers); adding nameservers/attempts can turn this into an
        # endless container restart loop. (2) RestartMode=direct would deadlock
        # (start job never ends, network never comes up).
        # Stops (watchdog, pause) are not failures and never trigger this.
        Restart = lib.mkForce "on-failure";
        RestartSec = "60s";
        # When a job process (e.g. beam.smp) hits the container's MemoryMax, the
        # kernel OOM-kills that process. systemd's default OOMPolicy=stop would
        # then stop github-runner-em-ci.service itself, making GitHub report the
        # job as Canceled instead of a failed step. Keep the container's MemoryMax
        # cap as-is; the host's container@em-ci-N unit already defaults to
        # OOMPolicy=continue.
        OOMPolicy = "continue";
        # Warm caches (ccache, pip, npm, mix/hex) live outside the workDir wipe.
        ReadWritePaths = [ "/var/lib/em-ci/cache" ];
        # The module's ProtectHome=yes makes /home mode 000, so eternal-
        # machinery's devenv.nix `builtins.pathExists "/home/dev"` gets EACCES,
        # which Nix throws on (only ENOENT reads as false) and devenv reports
        # as an unrelated "restricted setting" warning. tmpfs keeps /home
        # hidden but makes the lookup a clean ENOENT.
        ProtectHome = "tmpfs";
        # The container is the isolation boundary. Unprivileged user + mount
        # namespaces are needed by eternal-machinery's sandboxed shell test
        # (test/bin/test_prepare-workspace.sh) and by Chromium's sandbox in
        # the frontend tests. Same list as the module minus "~@mount".
        RestrictNamespaces = false;
        SystemCallFilter = lib.mkForce [
          "~@clock"
          "~@cpu-emulation"
          "~@module"
          "~@obsolete"
          "~@raw-io"
          "~@reboot"
          "~capset"
          "~setdomainname"
          "~sethostname"
        ];
      };
    };
  };
in
{
  options.services.em-ci-runners = {
    enable = mkEnableOption "eternal-machinery self-hosted runner containers";
    runners = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          n = mkOption {
            type = types.int;
            description = "Runner index number for container and runner naming (e.g. 1 -> <prefix>-em-ci-1).";
          };
          hostAddress = mkOption {
            type = types.str;
            description = "IPv4 address on the host side of the container veth pair.";
          };
          localAddress = mkOption {
            type = types.str;
            description = "IPv4 address on the container side of the veth pair.";
          };
          extraLabels = mkOption {
            type = types.listOf types.str;
            default = [ "em-ci" "em-ci-light" ];
            description = "Labels the runner registers with, on top of the defaults (self-hosted, Linux, host arch). A control-only runner uses [ \"em-ci-control\" ].";
          };
          cpus = mkOption {
            type = types.nullOr types.ints.positive;
            default = null;
            description = "CPU cores for this container (also EM_CI_CPUS); null uses the host-wide cpus.";
          };
          memoryMax = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "MemoryMax for this container; null uses the host-wide memoryMax.";
          };
        };
      });
      description = "Container name -> addressing. Names <= 11 chars (ve-<name>) and must match em-ci-* (egress fence pattern).";
    };
    namePrefix = mkOption {
      type = types.str;
      description = "GitHub runner name prefix, e.g. devbox -> devbox-em-ci-1.";
    };
    cpus = mkOption {
      type = types.ints.positive;
      description = "Number of CPU cores allocated to each container (systemd CPUQuota = cpus * 100%).";
    };
    memoryMax = mkOption {
      type = types.str;
      description = "Maximum memory allocated to each container (systemd MemoryMax, e.g. '6G').";
    };
    memorySwapMax = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "MemorySwapMax for every container, or null to leave swap uncapped. On a host whose swap is zram, swapped pages still occupy host RAM, so without this a container at MemoryMax keeps growing.";
    };
    slice = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          cpus = mkOption { type = types.ints.positive; description = "CPUs for all containers together (machine-emci.slice CPUQuota)."; };
          allowedCPUs = mkOption { type = types.str; description = "cpuset for all containers together (machine-emci.slice AllowedCPUs), e.g. \"6-13\"."; };
          memoryMax = mkOption { type = types.str; description = "MemoryMax for all containers together (machine-emci.slice)."; };
        };
      });
      default = null;
      description = "Aggregate cap: put every container in machine-emci.slice, capped together (no swap). null leaves them in machine.slice with per-container caps only (devbox, gamebox).";
    };
    stateDevice = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Block device path mounted at /var/lib/nixos-containers for container state, or null to share root.";
    };
    externalInterface = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "NAT egress interface; null masquerades on every out-interface.";
    };
    nameservers = mkOption {
      type = types.listOf types.str;
      default = [ "1.1.1.1" "9.9.9.9" "1.0.0.1" ];
      description = "DNS nameservers configured inside each runner container.";
    };
    patSecret = mkOption {
      type = types.str;
      default = "em_ci_runner_pat";
      description = "Name of sops.secrets entry holding the GitHub runner PAT (host must import sops-nix).";
    };
    watchdogMinFreeGiB = mkOption {
      type = types.ints.positive;
      default = 10;
      description = "Minimum free GiB on the host root filesystem before the disk watchdog stops all runner containers.";
    };
    fenceBuilders = mkOption {
      type = types.bool;
      default = false;
      description = "Install nixbld-egress-fence: the host nix-daemon's build users (group nixbld) may not reach the host itself, loopback, link-local (cloud metadata) or private ranges, DNS excepted. See the BUILDER FENCE comment.";
    };
    schedule = mkOption {
      default = null;
      description = ''
        Pressure switch (eternal-machinery beads evos1, stue2; cloudbox): every
        minute, em-ci-schedule.service reads the repo variable `variable`
        (auto | on | off [until T]; toggle: em-ci-cloudbox, pkgs/em-ci-schedule)
        and, under auto, measures the host. These runners carry their
        configured labels (on) while everything else on the host leaves room,
        and em-ci-off-until-<epoch|never> + em-ci-off-why-<signal|toggle>
        markers (off; devbox posts the switch to #em-alerts) once any
        `pressure` signal reaches its high mark, until every signal has been
        under its low mark for `pressure.cooldownSec`.
      '';
      type = types.nullOr (types.submodule {
        options = {
          variable = mkOption { type = types.str; default = "CLOUDBOX_CI"; description = "Repo variable holding auto | on | off [until <time>]."; };
          timeZone = mkOption { type = types.str; default = "America/New_York"; description = "Time zone the controller's log and the CLI show times in."; };
          ciCgroup = mkOption { type = types.str; default = "machine.slice/machine-emci.slice"; description = "These runners' cgroup (relative to /sys/fs/cgroup): its memory is not counted as pressure. Must be where the containers run (asserted)."; };
          cpuExcludeCgroup = mkOption { type = types.str; default = "machine.slice"; description = "Cgroup whose CPU time is not counted as pressure: both CI tenants (private-ci is pinned to CPUs em-ci never uses, so em-ci yielding cannot relieve it)."; };
          agentsCgroup = mkOption { type = types.str; default = "user.slice"; description = "The cgroup whose CPU stall is a signal: the agents' tool commands and builds (user.slice; the serves themselves are elsewhere and count through the core signal)."; };
          pressure = mkOption {
            default = { };
            description = "High/low marks. `cores`/`memGiB`: everything outside ciCgroup; `cpuPsi`: agentsCgroup's cpu.pressure some avg60 (%); `memPsi`: the host's memory pressure some avg60 (%).";
            type = types.submodule {
              options = lib.mapAttrs (n: d: mkOption { type = types.numbers.nonnegative; default = d; description = "pressure mark ${n}"; }) {
                coresHigh = 8; coresLow = 6;
                memGiBHigh = 30; memGiBLow = 26;
                cpuPsiHigh = 20; cpuPsiLow = 10;
                memPsiHigh = 10; memPsiLow = 5;
              } // {
                coresWindowSec = mkOption { type = types.ints.positive; default = 300; description = "What `cores` is averaged over, so that a one-minute burst does not turn CI off (sustained load does, in 3-5 min)."; };
                cooldownSec = mkOption { type = types.ints.positive; default = 900; description = "How long every signal must stay under its low mark before CI is taken again."; };
              };
            };
          };
        };
      });
    };
    pauseFlag = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "If set, container units carry ConditionPathExists=!<flag> (used by gamebox's streaming pause).";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.schedule == null || lib.length (lib.unique (map (r: r.extraLabels) (lib.attrValues cfg.runners))) == 1;
        message = "em-ci-runners.schedule: every runner must have the same extraLabels (they are its 'on' set).";
      }
      {
        # The controller subtracts this cgroup's memory as CI's own; a wrong
        # path would read 0 and count CI against itself (stue2).
        assertion = cfg.schedule == null
          || cfg.schedule.ciCgroup == (if cfg.slice != null then "machine.slice/machine-emci.slice" else "machine.slice");
        message = "em-ci-runners.schedule.ciCgroup must be the cgroup the containers run in.";
      }
      {
        assertion = cfg.runners != { };
        message = "services.em-ci-runners.runners must be non-empty when enabled.";
      }
    ];

    # Dedicated block device for container state (when configured, e.g. devbox's
    # 30 GB Volume). nofail so a missing device never blocks boot; the
    # RequiresMountsFor below keeps containers from starting on root then.
    fileSystems."/var/lib/nixos-containers" = lib.mkIf (cfg.stateDevice != null) {
      device = cfg.stateDevice;
      fsType = "ext4";
      options = [ "nofail" ];
    };

    # Runner registration PAT: fine-grained, eternal-machinery only,
    # Administration read/write, no expiry. root-only; bind-mounted read-only
    # into each container, where only the module's root ExecStartPre reads it.
    #
    # ROTATION. The bind mount pins the file the sops symlink pointed at when
    # the container started, so a new value only reaches a container that is
    # restarted (restarting just the runner service re-reads the OLD file).
    # PAT rotation changes the content hash recorded in `/run/em-ci-applied/<name>`,
    # so `em-ci-pending-restart` restarts each container once it is idle instead
    # of interrupting running jobs (and skips unnecessary restarts when sops-nix
    # bumps `/run/secrets.d/<gen>` with identical content).
    sops.secrets.${cfg.patSecret} = {
      owner = "root";
      group = "root";
      mode = "0400";
    };

    # Aggregate cap (cloudbox): whatever runs at once, CI as a whole stays inside
    # these CPUs and this much RAM, with no swap (zram is host RAM), and loses
    # CPU contention to the host's own work (CPUWeight 50).
    systemd.slices.machine-emci = lib.mkIf (cfg.slice != null) {
      description = "eternal-machinery em-ci runner containers (aggregate cap)";
      sliceConfig = {
        CPUQuota = "${toString (cfg.slice.cpus * 100)}%";
        AllowedCPUs = cfg.slice.allowedCPUs;
        MemoryMax = cfg.slice.memoryMax;
        MemorySwapMax = "0";
        CPUWeight = 50;
        IOWeight = 20;
      };
    };

    networking.nat = {
      enable = true;
      internalInterfaces = map (name: "ve-${name}") (lib.attrNames cfg.runners);
      externalInterface = cfg.externalInterface;
    };

    containers = lib.mapAttrs (name: r: {
      autoStart = true;
      restartIfChanged = false;
      privateNetwork = true;
      inherit (r) hostAddress localAddress;
      bindMounts.${patInContainer} = {
        hostPath = config.sops.secrets.${cfg.patSecret}.path;
        isReadOnly = true;
      };
      config = containerConfig name r;
    }) cfg.runners;

    # Expose each container's workDir on the host at the same path it uses
    # inside the container so devenv's indirect GC roots resolve for every host
    # Nix collector while a job is running.
    systemd.tmpfiles.rules = [
      "d /var/lib/em-ci      0755 root root -"
      "d /var/lib/em-ci/work 0755 root root -"
    ] ++ map (name:
      "L+ /var/lib/em-ci/work/${name} - - - - /var/lib/nixos-containers/${name}/var/lib/em-ci/work/${name}"
    ) (lib.attrNames cfg.runners);

    systemd.services = (lib.mapAttrs' (name: r: lib.nameValuePair "container@${name}" {
      unitConfig = lib.mkMerge [
        (lib.mkIf (cfg.stateDevice != null) {
          RequiresMountsFor = [ "/var/lib/nixos-containers" ];
        })
        (lib.mkIf (cfg.pauseFlag != null) {
          ConditionPathExists = "!${cfg.pauseFlag}";
        })
      ];
      requires = [ "em-ci-egress-fence.service" ];
      after = [ "em-ci-egress-fence.service" ];
      # systemd-nspawn mounts a tmpfs on the container's /tmp by default, which
      # would charge every job's temp files to the configured memory cap. Keep
      # /tmp on the container root, i.e. on the container state filesystem.
      environment.SYSTEMD_NSPAWN_TMPFS_TMP = "0";
      # Reclaim orphaned pre-migration siblings left behind when workDir moved
      # from /var/lib/em-ci/work to /var/lib/em-ci/work/${name}, and stamp the
      # unit + PAT applied by this container start for em-ci-pending-restart.
      preStart = lib.mkAfter ''
        work_parent=${lib.escapeShellArg "/var/lib/nixos-containers/${name}/var/lib/em-ci/work"}
        if [ -d "$work_parent" ] && [ ! -L "$work_parent" ]; then
          real_parent=$(${pkgs.coreutils}/bin/realpath -- "$work_parent" 2>/dev/null || true)
          case "$real_parent" in
            ${lib.escapeShellArg "/var/lib/nixos-containers/${name}/"}*)
              ${pkgs.findutils}/bin/find "$work_parent" -mindepth 1 -maxdepth 1 ! -name ${lib.escapeShellArg name} -exec ${pkgs.coreutils}/bin/rm -rf -- {} +
              ;;
          esac
        fi
        ${pkgs.coreutils}/bin/mkdir -p /run/em-ci-applied
        ${pkgs.coreutils}/bin/chmod 0700 /run/em-ci-applied
        unit_real="$(${pkgs.coreutils}/bin/readlink -f /etc/systemd/system/container@${name}.service 2>/dev/null || echo missing)"
        if [ -r ${lib.escapeShellArg config.sops.secrets.${cfg.patSecret}.path} ]; then
          pat_hash="$(${pkgs.coreutils}/bin/sha256sum < ${lib.escapeShellArg config.sops.secrets.${cfg.patSecret}.path} | ${pkgs.coreutils}/bin/cut -d' ' -f1)"
        else
          pat_hash=missing
        fi
        printf '%s %s\n' "$unit_real" "$pat_hash" > /run/em-ci-applied/${name}.tmp
        ${pkgs.coreutils}/bin/chmod 0600 /run/em-ci-applied/${name}.tmp
        ${pkgs.coreutils}/bin/mv -f /run/em-ci-applied/${name}.tmp /run/em-ci-applied/${name}
      '';
      postStop = lib.mkAfter ''
        ${cleanGcRootsScript} ${lib.escapeShellArg "/var/lib/nixos-containers/${name}/var/lib/em-ci/work/${name}"} ${lib.escapeShellArg "/var/lib/nixos-containers/${name}/"}
      '';
      serviceConfig = {
        CPUQuota = "${toString (cpusOf r * 100)}%";
        MemoryMax = memoryMaxOf r;
        CPUWeight = 50;
        IOWeight = 20;
        # When the HOST runs out of memory, kill CI first: a job can be re-run,
        # an agent turn or the live game cannot. Inherited by nspawn's payload
        # (no --oom-score-adjust is passed). cloudbox's earlyoom ranks agent
        # spawned work at 500-800; this puts CI above the bulk of it.
        OOMScoreAdjust = 800;
      } // lib.optionalAttrs (cfg.memorySwapMax != null) {
        MemorySwapMax = cfg.memorySwapMax;
      } // lib.optionalAttrs (cfg.slice != null) {
        Slice = lib.mkForce "machine-emci.slice";
      };
    }) cfg.runners) // {
      # EGRESS FENCE. NAT alone lets a container reach anything the host can
      # route to, and hosts often have more than loopback (e.g. on devbox: Docker
      # publishes ports on 0.0.0.0, such as the BoldCo Supabase stack on
      # 54321-54327, and DNATs traffic for ANY local address -- including this
      # veth's host side -- into its bridges via FORWARD, never touching the
      # INPUT firewall; Tailscale's ts-forward chain also ACCEPTs toward the
      # tailnet ahead of everything).
      #
      # So drop, in mangle PREROUTING (before Docker's nat DNAT and before any
      # FORWARD chain), every packet from a runner container addressed to the
      # host itself (any local address) or to a private/CGNAT/link-local/loopback
      # range. Public internet egress is all CI needs: GitHub, caches, the
      # Hetzner resolvers. IPv4 only; the containers have no IPv6 address.
      #
      # A dedicated service, NOT networking.firewall.extraCommands: the NixOS
      # firewall runs its stop commands on every reload and on a failed start,
      # which would open a window (or leave it open). Nothing else touches this
      # chain (the firewall manages only nixos-fw-rpfilter in mangle; Docker and
      # Tailscale manage their own chains). The service never removes the fence.
      #
      # Fail-closed: a blanket DROP for the container interfaces goes in FIRST
      # and comes out only after the fence is rebuilt, hooked and verified. Any
      # failure leaves the blanket DROP (no egress at all) and the containers,
      # which Require this unit, do not start.
      #
      # Verify after any edit:
      #   sudo iptables -t mangle -S PREROUTING | grep em-ci
      #   sudo nixos-container run em-ci-1 -- curl -sm3 http://10.233.71.1:54321; echo $?   # 28 (dropped)
      #   sudo nixos-container run em-ci-1 -- curl -sIm5 https://api.github.com | head -1     # HTTP/2 200
      em-ci-egress-fence = {
        description = "Egress fence for em-ci runner containers";
        wantedBy = [ "multi-user.target" ];
        after = [ "firewall.service" ];
        path = [ pkgs.iptables ];
        reloadIfChanged = true;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = egressFenceScript;
        reload = egressFenceScript;
      };

      # BUILDER FENCE (fenceBuilders; bead eternal-machinery-9zwwd). The
      # containers reach the host nix-daemon (devenv). A fixed-output derivation
      # a job submits is built by a nixbld user in the HOST network namespace:
      # outside the container's fence, with the host's loopback and link-local
      # in reach (on cloudbox: the opencode front door and serves, which run
      # anything as dev; GCE metadata tokens; cfp, aigateway, goose, pigeon).
      # Taking credentials out of the daemon does not close that. This does:
      # in filter OUTPUT, traffic from group nixbld to any local address,
      # 127/8, 169.254/16, RFC1918, CGNAT (and v6 loopback/ULA/link-local) is
      # rejected; DNS (port 53) is let through, since the build's resolv.conf
      # may point at a local or link-local resolver (GCE: 169.254.169.254).
      # Public internet stays open: FODs fetch from GitHub, crates, npm.
      # Substitution is done by the daemon itself (root), not nixbld, so caches
      # are unaffected whatever their address.
      #
      # Fail-closed like the container fence: a blanket REJECT for nixbld goes
      # in first and comes out only after the chain is built, hooked and
      # verified, so a failure leaves FODs with no network rather than an open
      # one. PartOf/WantedBy firewall.service re-applies it after a firewall
      # restart. Verify after a switch:
      #   sudo iptables -S OUTPUT | grep nixbld
      #   nix build --impure --expr 'with import <nixpkgs> {}; runCommand "probe-$RANDOM" { outputHashMode = "flat"; outputHashAlgo = "sha256"; outputHash = lib.fakeSha256; nativeBuildInputs = [ curl ]; } "curl -sm3 http://127.0.0.1:4731/ && echo REACHED; exit 1"'
      #   # the log must not say REACHED
      nixbld-egress-fence = mkIf cfg.fenceBuilders {
        description = "Egress fence for nix-daemon build users (FODs from em-ci jobs)";
        wantedBy = [ "multi-user.target" "firewall.service" ];
        partOf = [ "firewall.service" ];
        after = [ "firewall.service" ];
        path = [ pkgs.iptables ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -euo pipefail
          blanket=(OUTPUT -m owner --gid-owner nixbld -j REJECT)
          hook=(OUTPUT -m owner --gid-owner nixbld -j nixbld-egress)
          for t in iptables ip6tables; do
            ipt() { "$t" -w "$@"; }
            ipt -C "''${blanket[@]}" 2>/dev/null || ipt -I "''${blanket[@]:0:1}" 1 "''${blanket[@]:1}"
            ipt -N nixbld-egress 2>/dev/null || true
            ipt -F nixbld-egress
            ipt -A nixbld-egress -p udp --dport 53 -j RETURN
            ipt -A nixbld-egress -p tcp --dport 53 -j RETURN
            ipt -A nixbld-egress -m addrtype --dst-type LOCAL -j REJECT
            if [ "$t" = iptables ]; then
              nets="127.0.0.0/8 169.254.0.0/16 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10"
            else
              nets="::1/128 fe80::/10 fc00::/7"
            fi
            for net in $nets; do ipt -A nixbld-egress -d "$net" -j REJECT; done
            ipt -C "''${hook[@]}" 2>/dev/null || ipt -I "''${hook[@]:0:1}" 2 "''${hook[@]:1}"
            rules=$(ipt -S nixbld-egress)
            [ "$(grep -c -- '-j REJECT' <<<"$rules")" -ge 4 ]
            ipt -C "''${hook[@]}"
            ipt -D "''${blanket[@]}"
          done
          echo "nixbld egress fence installed"
        '';
      };

      em-ci-schedule = mkIf (cfg.schedule != null) {
        description = "em-ci: runner labels yield to host pressure (${cfg.schedule.variable})";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        environment = let p = cfg.schedule.pressure; in {
          EMCI_REPO = "johnnymo87/eternal-machinery";
          EMCI_VARIABLE = cfg.schedule.variable;
          EMCI_RUNNER_PREFIX = "${cfg.namePrefix}-em-ci-";
          # Every scheduled runner gets the same on-set; the module asserts they share one.
          EMCI_ON_LABELS = lib.concatStringsSep " " (lib.head (lib.unique (map (r: r.extraLabels) (lib.attrValues cfg.runners))));
          EMCI_TZ = cfg.schedule.timeZone;
          EMCI_CI_CGROUP = cfg.schedule.ciCgroup;
          EMCI_AGENTS_CGROUP = cfg.schedule.agentsCgroup;
          EMCI_CPU_EXCLUDE_CGROUP = cfg.schedule.cpuExcludeCgroup;
          EMCI_P_CORES_HI = toString p.coresHigh;   EMCI_P_CORES_LO = toString p.coresLow;
          EMCI_P_MEM_HI = toString p.memGiBHigh;    EMCI_P_MEM_LO = toString p.memGiBLow;
          EMCI_P_CPU_PSI_HI = toString p.cpuPsiHigh; EMCI_P_CPU_PSI_LO = toString p.cpuPsiLow;
          EMCI_P_MEM_PSI_HI = toString p.memPsiHigh; EMCI_P_MEM_PSI_LO = toString p.memPsiLow;
          EMCI_P_CORES_WINDOW_S = toString p.coresWindowSec;
          EMCI_P_COOLDOWN_S = toString p.cooldownSec;
        };
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe (pkgs.callPackage ../pkgs/em-ci-schedule { }).controller;
          TimeoutStartSec = "5min";
          DynamicUser = true;
          # usage (the last five minutes' CPU counters) and decision (the pressure memory).
          StateDirectory = "em-ci-schedule";
          # The registration PAT (root 0400); it can edit runner labels and read variables.
          LoadCredential = [ "gh_token:${config.sops.secrets.${cfg.patSecret}.path}" ];
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          NoNewPrivileges = true;
          CapabilityBoundingSet = "";
          RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        };
      };

      # Hard disk guard for the host's ROOT filesystem. With stateDevice set
      # (e.g. devbox's 30 GB Volume), container writes cannot fill root, but
      # host nix store growth for CI closures can. With stateDevice = null
      # (e.g. gamebox), container roots share the root filesystem and the
      # watchdog guards against both container writes and host nix store growth.
      # Stops all containers, which fails their in-flight jobs; GitHub shows
      # them failed or queued. They stay stopped until someone starts them again:
      #   sudo systemctl start container@em-ci-{1,2,3}   # devbox
      #   sudo systemctl start container@em-ci-{1,2,3}   # gamebox
      # Exits non-zero when it fires so the unit shows failed. Chat
      # alerting hooks in with bead eternal-machinery-0oycj.5.
      em-ci-pending-restart = {
        description = "Restart stale em-ci runner containers once idle";
        path = [ pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.systemd pkgs.util-linux ];
        environment = {
          EM_CI_CONTAINERS = lib.concatStringsSep " " (lib.attrNames cfg.runners);
          EM_CI_PAT_PATH = config.sops.secrets.${cfg.patSecret}.path;
          EM_CI_PAUSE_FLAG = lib.optionalString (cfg.pauseFlag != null) cfg.pauseFlag;
          EM_CI_STALE_WARN_SEC = "5400";
        };
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "em-ci-pending-restart";
        };
        script = builtins.readFile ./em-ci-pending-restart.sh;
      };

      em-ci-disk-watchdog = {
        description = "Stop em-ci runner containers when root disk is low";
        serviceConfig.Type = "oneshot";
        path = [ pkgs.coreutils pkgs.systemd ];
        script = ''
          avail_kib=$(df --output=avail -k / | tail -n 1 | tr -d ' ')
          min_kib=$(( ${toString cfg.watchdogMinFreeGiB} * 1024 * 1024 ))
          if [ "$avail_kib" -lt "$min_kib" ]; then
            echo "<2>em-ci watchdog: root free $(( avail_kib / 1024 / 1024 )) GiB < ${toString cfg.watchdogMinFreeGiB} GiB; stopping em-ci runner containers"
            systemctl stop ${lib.concatMapStringsSep " " (n: "container@${n}.service") (lib.attrNames cfg.runners)}
            exit 1
          fi
        '';
      };
    };

    systemd.timers.em-ci-schedule = mkIf (cfg.schedule != null) {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnBootSec = "1min"; OnUnitActiveSec = "1min"; AccuracySec = "5s"; };
    };

    systemd.timers.em-ci-pending-restart = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitInactiveSec = "1min";
        AccuracySec = "5s";
      };
    };

    systemd.timers.em-ci-disk-watchdog = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "5min";
      };
    };
  };
}
