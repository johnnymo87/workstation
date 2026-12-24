# Self-hosted GitHub Actions runners for johnnymo87's PRIVATE repos, on
# cloudbox (bead lgtm-0q1b.55). GitHub Actions minutes are not free on private
# repos; Jonathan, 2026-12-04: "I suppose we could do self-hosted runners on
# cloudbox, we did that for johnnymo87/eternal-machinery on gamebox and devbox."
#
# Modelled on modules/em-ci-runners.nix (read its header for the reasoning
# behind containers, the egress fence and the restart policy); this is the
# small, repo-generic cousin: no devenv, no Postgres, no failover.
#
# ONE CONTAINER PER REPO. A personal account has no account-level runners, so
# a runner registers against exactly one repo (`repo` below), and each
# container runs one EPHEMERAL runner (see "ONE JOB, THEN CLEAN"). Labels: the
# defaults (self-hosted, Linux, ARM64) plus `cloudbox-ci`, so a workflow asks
# for
#   runs-on: [self-hosted, cloudbox-ci]
#
# PRIVATE REPOS ONLY. Never register a runner here for a public repo (honk,
# my-podcasts, pigeon, workstation, ...): a fork PR's workflow would run its
# own code on cloudbox. `allowedRepos` is the allowlist the assertion below
# enforces, and flake check `ci-runners-wiring` pins it.
#
# WHY CONTAINERS. Same as em-ci: a private network namespace, so a test that
# talks to 127.0.0.1 reaches the container's loopback, not cloudbox's live
# services (pigeon, the opencode serves, stall-watch, aigateway's Postgres).
# The egress fence drops anything from a container to the host itself or to a
# private / link-local range -- which on GCP includes the metadata server
# (169.254.169.254, i.e. the VM's service-account tokens) and the VPC/VPN
# ranges. The job never runs as `dev`.
#
# ONE JOB, THEN CLEAN. claude-failover-proxy has outside
# collaborators with write access, who can push a branch whose workflow runs
# here. So nothing a job writes may reach the next job: the runner is
# ephemeral (it takes one job, exits, and the restart re-registers it), every
# start wipes HOME (= workDir) and the runner state, PrivateTmp gives each
# start a fresh /tmp and /var/tmp, and there is NO persistent cache dir (npm,
# uv and bun caches live under HOME). The job user owns nothing else on the
# container's disk. The cost is a cold dependency install per job.
#
# RESOURCES. Each container is capped (cpus / memoryMax) and pinned to a
# cpuset (allowedCPUs), and every container lives in machine-pci.slice, which
# caps them TOGETHER (sliceCpus / sliceMemoryMax / sliceAllowedCPUs), so CI as
# a whole cannot take more than that however many repos run at once. The
# cpuset also makes nproc / os.availableParallelism() inside a job report the
# container's share, not every host CPU. NOT covered: disk IO (cloudbox's NVMe
# scheduler is `none`, so IOWeight does nothing) and CPUWeight, which only
# competes with siblings under machine.slice; the hard caps are what protect
# the agents.
#
# THE HOST NIX DAEMON. Every NixOS container gets the host's nix-daemon socket
# bind-mounted. That daemon builds outside every pci cap and, until 2026-12,
# carried GITHUB_TOKEN (a fixed-output derivation sees impureEnvVars); a job
# that could reach it could run builds with the host's max-jobs, or leak any
# credential that ever comes back (flake.nix ci-runners-wiring forbids one). The
# runner service therefore has the socket in InaccessiblePaths; jobs inherit
# that mount namespace. Do not use nix in these workflows.
#
# PUBLIC REPOS. Before every runner start, and daily, a guard asks GitHub
# whether the repo is still private, and refuses to start (or stops) the
# runner if it is not. A repo made public later stops getting jobs here.
#
# RUNNER VERSION. GitHub deprecates old runner versions after a grace window
# (~63 days after a newer release becomes available) and stops queueing jobs,
# and these checks are REQUIRED with no hosted fallback, so a stale runner
# blocks every merge in these repos. The package is stable nixpkgs'
# (`pkgs.github-runner`), whose flake.lock pin is refreshed weekly by
# update-flake-lock.yml — a manual `nixos-rebuild switch` on cloudbox is still
# required to deploy it. If a release outruns stable nixpkgs, override only
# this package (same as em-ci-runners.nix). Check:
#   ver=$(nix eval --raw .#nixosConfigurations.cloudbox.config.containers.pci-cfp.config.services.github-runners.pci.package.version)
#   gh api "repos/johnnymo87/eng-agent-platform/actions/runners/deprecations/$ver"
#
# CREDENTIAL. Each repo gets its own fine-grained PAT (single-repo access,
# Administration read/write for runner registration, Metadata read-only for the
# visibility guard; never the all-repos github_api_token). tokenFile is passed
# by the runner's root-only ExecStartPre to config.sh (--pat), which mints a
# registration token. Because these runners are ephemeral, both the visibility
# guard and registration read the PAT before every job. The file is bind-mounted
# read-only into the container and is root-0400 there, and the upstream module
# also puts it in the runner's InaccessiblePaths; the job user cannot read it.
# ROTATION: a new value reaches a container only when the container restarts
# (restartUnits below restarts only the containers sharing that repo's secret on
# the next switch).
#
# VERIFY after a deploy:
#   for r in eng-agent-platform claude-failover-proxy; do
#     gh api repos/johnnymo87/$r/actions/runners --jq '.runners[]|.name+" "+.status'; done
#   sudo nixos-container run pci-cfp -- curl -sm3 http://169.254.169.254; echo $?   # non-zero (dropped)
#   sudo nixos-container run pci-cfp -- curl -sIm5 https://api.github.com | head -1 # HTTP/2 200
#   sudo nixos-container run pci-cfp -- runuser -u pci -- cat /run/pci/token       # denied
{ config, lib, pkgs, ... }:

let
  cfg = config.services.private-ci-runners;
  inherit (lib) mkOption mkEnableOption mkIf types;

  # Fixed, so files on the container roots keep a stable owner across rebuilds.
  # Distinct from em-ci's 2001; unused on cloudbox (getent at authoring time).
  ciUid = 2101;
  ciUser = "pci";

  tokenInContainer = "/run/pci/token";

  # Refuses unless the token is a fine-grained PAT (github_pat_*) and GitHub
  # says the repo is private. Runs as root in the container (it reads the
  # token). Fails closed: a classic PAT or missing/non-true answer is a refusal.
  # Defense in depth (upstream already sets ProtectProc=invisible on the runner):
  # Authorization goes via curl's stdin config (`-K -`, printf builtin) so the
  # PAT never appears in /proc/<pid>/cmdline.
  visibilityGuard = r: pkgs.writeShellScript "pci-visibility-guard" ''
    set -euo pipefail
    tok=$(<${tokenInContainer})
    case "$tok" in
      github_pat_*) ;;
      *)
        echo "pci: ${r.repo} token is not a fine-grained PAT (expected github_pat_*); refusing to run" >&2
        exit 1
        ;;
    esac
    priv=$(printf 'header = "Authorization: Bearer %s"\n' "$tok" |
      ${pkgs.curl}/bin/curl -fsS --max-time 20 -K - \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        https://api.github.com/repos/${r.repo} | ${pkgs.jq}/bin/jq -r .private)
    if [ "$priv" != true ]; then
      echo "pci: ${r.repo} is not private (private=$priv); refusing to run its CI here" >&2
      exit 1
    fi
  '';

  # The jobs' tools. On the runner's PATH, AND in the container's
  # /run/current-system/sw/bin, because the repos' scripts hardcode that path
  # the way cloudbox lays it out (lgtm's scripts/lgtm-review execs
  # /run/current-system/sw/bin/node; eng-agent-platform's lane sandbox shims
  # exec /run/current-system/sw/bin/git).
  ciTools = with pkgs; [
    bash gawk gnused gnugrep coreutils findutils diffutils procps
    util-linux which file less getent
    git gnutar gzip zstd xz unzip curl jq sqlite openssh
    nodejs python3 uv gh shellcheck
  ];

  preStart = pkgs.writeShellScript "pci-prestart" ''
    if [ -e /run/pci-runner-failed ]; then
      ${pkgs.coreutils}/bin/rm -f /run/pci-runner-failed
      ${pkgs.coreutils}/bin/sleep 45
    fi
    ${pkgs.findutils}/bin/find /var/log/github-runner/pci -mindepth 1 -delete 2>/dev/null || true
  '';

  containerConfig = name: r: { ... }: {
    system.stateVersion = "26.11";

    environment.systemPackages = ciTools;

    # Generic-Linux binaries fetched by actions (setup-bun, setup-node, uv's
    # managed Pythons) need a loader; nix-ld supplies it, as on em-ci.
    programs.nix-ld.enable = true;

    # Public resolvers, not GCP's 169.254.169.254: the fence drops link-local.
    networking.useHostResolvConf = false;
    networking.nameservers = cfg.nameservers;
    networking.resolvconf.extraOptions = [ "timeout:2" "attempts:3" ];

    users.groups.${ciUser}.gid = ciUid;
    users.users.${ciUser} = {
      isSystemUser = true;
      uid = ciUid;
      group = ciUser;
      home = "/var/lib/pci";
    };

    systemd.tmpfiles.rules = [
      "d /var/lib/pci       0750 ${ciUser} ${ciUser} -"
      "d /var/lib/pci/work  0750 ${ciUser} ${ciUser} -"
      # Gone since the runners went ephemeral; remove what earlier jobs left.
      "R /var/lib/pci/cache - - - -"
    ];

    services.github-runners.pci = {
      enable = true;
      package = pkgs.github-runner;
      nodeRuntimes = [ "node24" ];
      url = "https://github.com/${r.repo}";
      name = "${cfg.namePrefix}-${name}";
      extraLabels = cfg.labels;
      replace = true;
      ephemeral = true;
      tokenFile = tokenInContainer;
      tokenType = "access";
      user = ciUser;
      group = ciUser;
      # On the container root (disk), not the default tmpfs RuntimeDirectory,
      # so a checkout is not charged to the memory cap. Wiped on every start.
      workDir = "/var/lib/pci/work";

      extraEnvironment = {
        PCI_RUNNER = "1";
        # The container's CPU quota. nproc agrees (the cpuset), but a job can
        # read this rather than trust that.
        PCI_CPUS = toString cfg.cpus;
      };

      extraPackages = ciTools;

      serviceOverrides = {
        # Keep jobs off the host nix-daemon (see header). List options
        # concatenate, so the upstream entries stay.
        InaccessiblePaths = [ "/nix/var/nix/daemon-socket" ];
        # Always: an ephemeral runner exits 0 after its one job and must come
        # back for the next (upstream's on-success), AND the first
        # registration after a container start runs before the veth is up and
        # fails by construction (em-ci-runners.nix explains), so failures must
        # retry too. 15 s is the gap between jobs; the failing first attempt
        # still ends inside the 60 s container start timeout, so this cannot
        # loop the container itself.
        Restart = lib.mkForce "always";
        RestartSec = "15s";
        # ProtectHome=yes makes /home mode 000 (EACCES on lookups); tmpfs keeps
        # it hidden but answers ENOENT.
        ProtectHome = "tmpfs";
        # The container is the isolation boundary, as on em-ci. Upstream's
        # filter kills (SIGSYS) any capset -- eng-agent-platform's lane-push.sh
        # re-execs through `setpriv --pdeathsig`, which calls it -- and its
        # ~@mount / RestrictNamespaces stop the lane sandbox's bwrap/unshare
        # tests. Same list as upstream minus ~capset and ~@mount. The job has
        # no capabilities (empty bounding set), so capset can only drop.
        RestrictNamespaces = false;
        SystemCallFilter = lib.mkForce [
          "~@clock"
          "~@cpu-emulation"
          "~@module"
          "~@obsolete"
          "~@raw-io"
          "~@reboot"
          "~setdomainname"
          "~sethostname"
        ];
      };
    };

    # Before every start, as root: (1) after a FAILED run, wait, so a failure
    # loop (revoked token, stale runner) costs about one guard call and one
    # registration per minute from the shared PAT, not one per 15 s; (2) wipe
    # the runner's logs dir, the one job-writable path the ephemeral cleanup
    # misses (upstream links it into HOME as _diag); (3) the public-repo guard.
    # The failure mark lives in /run, which the job cannot write.
    systemd.services.github-runner-pci.serviceConfig.ExecStartPre =
      lib.mkBefore [ "+${preStart}" "+${visibilityGuard r}" ];
    systemd.services.github-runner-pci.serviceConfig.ExecStopPost =
      [ "+${pkgs.writeShellScript "pci-mark-failure" ''
        if [ "''${SERVICE_RESULT:-}" != success ]; then
          ${pkgs.coreutils}/bin/touch /run/pci-runner-failed
        fi
      ''}" ];
    # ... and daily, stopping the runner if the repo has gone public.
    systemd.services.pci-visibility-check = {
      serviceConfig.Type = "oneshot";
      path = [ pkgs.systemd ];
      script = ''
        if ! ${visibilityGuard r}; then
          systemctl stop github-runner-pci.service
          exit 1
        fi
      '';
    };
    systemd.timers.pci-visibility-check = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnBootSec = "1h"; OnUnitActiveSec = "1d"; };
    };
  };
in
{
  options.services.private-ci-runners = {
    enable = mkEnableOption "self-hosted runner containers for private johnnymo87 repos";
    runners = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          repo = mkOption {
            type = types.str;
            description = "owner/name of the repo this runner registers to. Must be in allowedRepos.";
          };
          tokenSecret = mkOption {
            type = types.str;
            description = "sops.secrets entry holding the repo-scoped fine-grained registration PAT (Administration read/write, Metadata read). Distinct repos must not share a tokenSecret.";
          };
          hostAddress = mkOption { type = types.str; description = "Host side of the veth pair."; };
          localAddress = mkOption { type = types.str; description = "Container side of the veth pair."; };
          allowedCPUs = mkOption { type = types.str; description = "cpuset for this container (AllowedCPUs), within sliceAllowedCPUs."; };
        };
      });
      description = "Container name -> repo, tokenSecret and addressing. Names must match pci-* (egress fence) and be <= 11 chars (ve-<name>).";
    };
    allowedRepos = mkOption {
      type = types.listOf types.str;
      description = "The PRIVATE repos a runner may register to. Never a public repo: fork PRs would run their code here.";
    };
    namePrefix = mkOption { type = types.str; description = "GitHub runner name prefix."; };
    labels = mkOption {
      type = types.listOf types.str;
      default = [ "cloudbox-ci" ];
      description = "Labels on top of self-hosted, Linux, <arch>.";
    };
    cpus = mkOption { type = types.ints.positive; description = "CPUs per container (CPUQuota)."; };
    memoryMax = mkOption { type = types.str; description = "MemoryMax per container."; };
    sliceCpus = mkOption { type = types.ints.positive; description = "CPUs for all containers together (machine-pci.slice CPUQuota)."; };
    sliceAllowedCPUs = mkOption { type = types.str; description = "cpuset for all containers together (machine-pci.slice AllowedCPUs)."; };
    sliceMemoryMax = mkOption { type = types.str; description = "MemoryMax for all containers together (machine-pci.slice)."; };
    nameservers = mkOption {
      type = types.listOf types.str;
      default = [ "1.1.1.1" "9.9.9.9" "1.0.0.1" ];
      description = "DNS servers inside each container.";
    };
    externalInterface = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "NAT egress interface; null masquerades on every out-interface.";
    };
    watchdogMinFreeGiB = mkOption {
      type = types.ints.positive;
      default = 20;
      description = "Stop every runner container when root has less than this free.";
    };
  };

  config = mkIf cfg.enable (let
    runnersBySecret = lib.foldlAttrs (acc: name: r:
      acc // { ${r.tokenSecret} = (acc.${r.tokenSecret} or [ ]) ++ [ name ]; }
    ) { } cfg.runners;
  in {
    assertions = [
      {
        assertion = cfg.runners != { };
        message = "services.private-ci-runners.runners must be non-empty when enabled.";
      }
    ] ++ lib.mapAttrsToList (name: r: {
      assertion = builtins.elem r.repo cfg.allowedRepos;
      message = "services.private-ci-runners.runners.${name}: ${r.repo} is not in allowedRepos (private repos only).";
    }) cfg.runners
      ++ lib.mapAttrsToList (name: _: {
      assertion = lib.hasPrefix "pci-" name && builtins.stringLength name <= 11;
      message = "services.private-ci-runners.runners.${name}: name must start with pci- (egress fence) and be <= 11 chars.";
    }) cfg.runners
      ++ lib.mapAttrsToList (secretName: runnerNames: let
        repos = lib.unique (map (n: cfg.runners.${n}.repo) runnerNames);
      in {
        assertion = builtins.length repos == 1;
        message = "services.private-ci-runners: tokenSecret '${secretName}' is shared across multiple repos (${lib.concatStringsSep ", " repos}); each repo must have its own fine-grained PAT.";
      }) runnersBySecret
      ++ lib.mapAttrsToList (secretName: _: {
        assertion = secretName != "github_api_token" && (config.sops.secrets.${secretName}.key or secretName) != "github_api_token";
        message = "services.private-ci-runners: tokenSecret '${secretName}' must not reuse github_api_token; use a repo-scoped fine-grained PAT.";
      }) runnersBySecret;

    # Per-repo registration credentials, root-only. Runners sharing a repo
    # share its secret; rotating one repo's PAT restarts only its containers.
    sops.secrets = lib.mapAttrs (_secretName: runnerNames: {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = map (name: "container@${name}.service") runnerNames;
    }) runnersBySecret;

    networking.nat = {
      enable = true;
      internalInterfaces = map (name: "ve-${name}") (lib.attrNames cfg.runners);
      externalInterface = cfg.externalInterface;
    };

    containers = lib.mapAttrs (name: r: {
      autoStart = true;
      privateNetwork = true;
      inherit (r) hostAddress localAddress;
      bindMounts.${tokenInContainer} = {
        hostPath = config.sops.secrets.${r.tokenSecret}.path;
        isReadOnly = true;
      };
      config = containerConfig name r;
    }) cfg.runners;

    systemd.slices.machine-pci = {
      description = "Self-hosted CI runner containers (aggregate cap)";
      sliceConfig = {
        CPUQuota = "${toString (cfg.sliceCpus * 100)}%";
        AllowedCPUs = cfg.sliceAllowedCPUs;
        MemoryMax = cfg.sliceMemoryMax;
        MemorySwapMax = "0";
        CPUWeight = 50;
        IOWeight = 20;
      };
    };

    systemd.services = (lib.mapAttrs' (name: r: lib.nameValuePair "container@${name}" {
      requires = [ "pci-egress-fence.service" ];
      after = [ "pci-egress-fence.service" ];
      # Keep /tmp on the container root, not a tmpfs charged to the memory cap.
      environment.SYSTEMD_NSPAWN_TMPFS_TMP = "0";
      serviceConfig = {
        Slice = lib.mkForce "machine-pci.slice";
        CPUQuota = "${toString (cfg.cpus * 100)}%";
        AllowedCPUs = r.allowedCPUs;
        MemoryMax = cfg.memoryMax;
        MemorySwapMax = "0";
        CPUWeight = 50;
        IOWeight = 20;
      };
    }) cfg.runners) // {
      # EGRESS FENCE, as em-ci-egress-fence (em-ci-runners.nix has the full
      # reasoning): in mangle PREROUTING, before docker's DNAT and any FORWARD
      # chain, drop every packet from a runner container to a local address or
      # a private / CGNAT / link-local / loopback range. Fail-closed: a blanket
      # DROP goes in first and comes out only after the fence is verified.
      pci-egress-fence = {
        description = "Egress fence for private-ci runner containers";
        wantedBy = [ "multi-user.target" ];
        after = [ "firewall.service" ];
        path = [ pkgs.iptables ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -euo pipefail
          ipt() { iptables -w -t mangle "$@"; }
          blanket=(PREROUTING -i ve-pci-+ -j DROP)
          hook=(PREROUTING -i ve-pci-+ -j pci-egress)

          ipt -C "''${blanket[@]}" 2>/dev/null || ipt -I "''${blanket[@]:0:1}" 1 "''${blanket[@]:1}"

          ipt -N pci-egress 2>/dev/null || true
          ipt -F pci-egress
          ipt -A pci-egress -m addrtype --dst-type LOCAL -j DROP
          for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 127.0.0.0/8; do
            ipt -A pci-egress -d "$net" -j DROP
          done
          ipt -C "''${hook[@]}" 2>/dev/null || ipt -I "''${hook[@]:0:1}" 2 "''${hook[@]:1}"

          rules=$(ipt -S pci-egress)
          [ "$(grep -c -- '-j DROP' <<<"$rules")" -eq 7 ]
          ipt -C "''${hook[@]}"
          ipt -D "''${blanket[@]}"
          echo "pci egress fence installed"
        '';
      };

      # Root-disk guard: stop every runner container when root runs low. They
      # stay stopped until started by hand:
      #   sudo systemctl start container@pci-{eap,eap2,cfp}
      pci-disk-watchdog = {
        description = "Stop private-ci runner containers when root disk is low";
        serviceConfig.Type = "oneshot";
        path = [ pkgs.coreutils pkgs.systemd ];
        script = ''
          avail_kib=$(df --output=avail -k / | tail -n 1 | tr -d ' ')
          min_kib=$(( ${toString cfg.watchdogMinFreeGiB} * 1024 * 1024 ))
          if [ "$avail_kib" -lt "$min_kib" ]; then
            echo "<2>pci watchdog: root free $(( avail_kib / 1024 / 1024 )) GiB < ${toString cfg.watchdogMinFreeGiB} GiB; stopping runner containers"
            systemctl stop ${lib.concatMapStringsSep " " (n: "container@${n}.service") (lib.attrNames cfg.runners)}
            exit 1
          fi
        '';
      };
    };

    systemd.timers.pci-disk-watchdog = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "5min";
      };
    };
  });
}
