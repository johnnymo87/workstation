# cloudbox's self-hosted runners for the private johnnymo87 repos (bead
# lgtm-0q1b.55). Implementation and rationale: modules/private-ci-runners.nix.
# Workflows ask for `runs-on: [self-hosted, cloudbox-ci]`.
#
# SIZING. cloudbox (16 vCPU, 62 GiB) is the agents' host first. Each container
# gets 4 CPUs (a 4-CPU cpuset inside CPUs 10-15) / 6 GiB, and machine-pci.slice
# caps all of them together at 6 CPUs (10-15) / 10 GiB, so CI can never take
# more than 3/8 of the CPUs or ~1/6 of the RAM whatever runs at once (CPUs
# 0-9 never run private-ci; em-ci, hosts/cloudbox/em-ci.nix, has 2-9, so
# CPUs 0-1 never run any CI). machine.slice has CPUWeight 20 (em-ci.nix).
# Disk IO is not capped (see the module).
# Measured before choosing: eng-agent-platform's suites ran in a few minutes
# on the host.
#
# johnnymo87/lgtm had a runner (pci-lgtm, 10.233.72.1/.2) until lgtm-0q1b.67:
# that repo is deprecated for the version in mono and has no CI.
#
# Adding a repo: it must be PRIVATE. Mint a dedicated repo-scoped fine-grained
# PAT (Administration read/write, Metadata read-only) in cloudbox.yaml, add the
# repo to allowedRepos, and add a runner with tokenSecret and the next /30
# (10.233.72.17/.18, or the free 10.233.72.1/.2); name pci-*, <= 11 chars.
#
# REGISTRATION. One fine-grained PAT per repo in /var/lib/workstation-secrets/
# cloudbox.yaml (pci_eap_runner_pat for eng-agent-platform, pci_cfp_runner_pat
# for claude-failover-proxy), never the all-repos github_api_token. em-ci
# runners live in hosts/cloudbox/em-ci.nix under their own secret name.
{ ... }:
{
  imports = [ ../../modules/private-ci-runners.nix ];

  services.private-ci-runners = {
    enable = true;
    namePrefix = "cloudbox";
    allowedRepos = [
      "johnnymo87/eng-agent-platform"
      "johnnymo87/claude-failover-proxy"
    ];
    runners = {
      pci-eap = { repo = "johnnymo87/eng-agent-platform"; tokenSecret = "pci_eap_runner_pat"; hostAddress = "10.233.72.5"; localAddress = "10.233.72.6"; allowedCPUs = "10-13"; };
      # A second eap runner: its suites take ~20 min and the repo merges up to
      # ~20 PRs a day, so one runner would queue auto-merges for hours.
      pci-eap2 = { repo = "johnnymo87/eng-agent-platform"; tokenSecret = "pci_eap_runner_pat"; hostAddress = "10.233.72.13"; localAddress = "10.233.72.14"; allowedCPUs = "12-15"; };
      pci-cfp = { repo = "johnnymo87/claude-failover-proxy"; tokenSecret = "pci_cfp_runner_pat"; hostAddress = "10.233.72.9"; localAddress = "10.233.72.10"; allowedCPUs = "12-15"; };
    };
    cpus = 4;
    memoryMax = "6G";
    sliceCpus = 6;
    sliceAllowedCPUs = "10-15";
    sliceMemoryMax = "10G";
    # Stop runner containers before root gets critically tight (787 GiB root;
    # default 10 GiB is too close to host-service failure).
    watchdogMinFreeGiB = 20;
    externalInterface = "eth0";
  };
}
