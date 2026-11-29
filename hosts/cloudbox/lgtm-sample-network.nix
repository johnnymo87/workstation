# lgtm-sample: a Docker network for running untrusted PR-head code, and the two
# host firewall rules that make it safe to run (bead lgtm-oqw2.11.33; port plan
# docs/plans/2026-11-11-lgtm-mono-port-plan.md §8 "Live bazel sample" in
# johnnymo87/lgtm; approved by Jonathan 2026-11-18).
#
# The lgtm mono port's live bazel sample runs `bazel query` at a PR's head, so it
# executes code the PR chose (.bazelversion, tools/bazel, repository rules). It
# needs general egress (BuildBuddy and the package registries), but it must not
# reach either of two things that a plain container on cloudbox can reach today:
#
#   1. The host's own services. cloudbox runs NO host firewall (GCP's ingress
#      firewall only filters traffic from outside the VM), and a container can
#      connect to anything listening on the bridge gateway or on the VM's
#      internal IP: sshd, pigeon, the opencode serve pool, cfp, redis, ...
#      DOCKER-USER cannot stop that, because it sits in FORWARD and traffic to
#      the host itself goes through INPUT. So: INPUT drop for everything that
#      arrives on this network's bridge, which is why the bridge has a fixed
#      name. IPv6 is off on the network, and the same drop is installed for
#      IPv6 anyway, because the bridge still gets a link-local address.
#
#   2. The GCE metadata server (169.254.169.254, HTTP on port 80), which hands
#      out tokens for the VM's default compute service account. This rule is
#      for ALL forwarded container traffic, not just this network: `docker
#      build` steps and testcontainers run on the default bridge and have the
#      same reach. Every port but 53 is refused (80 is the one that matters):
#      53 stays open because the same address is also cloudbox's DNS resolver
#      (/etc/resolv.conf), which containers use, directly on the default bridge
#      and through docker's embedded resolver on user-defined networks (it
#      forwards from the container's namespace, so it takes this path too).
#      REJECT, not DROP: a client library probing for default credentials then
#      fails at once instead of hanging for the connect timeout. Containers on
#      `--network host` are the host and are not covered; nothing here uses
#      that for untrusted code.
#
# Checked before this landed (2026-11-18): no container on cloudbox used the
# metadata server. The aigateway forwards its caller's own Authorization header
# to Vertex rather than using ADC, and a conntrack snapshot showed no container flow to
# 169.254.169.254 other than DNS.
#
# Shape of the unit:
#   - Rules first, network second, so there is no moment at which the network
#     exists without its INPUT drop (iptables matches `-i` by name, so the rule
#     can exist before the bridge does).
#   - Idempotent: every rule is checked with -C before it is inserted, and the
#     network is created only when absent.
#   - An existing `lgtm-sample` network with the wrong bridge name or IPv6 on
#     FAILS the unit rather than being recreated: containers may be attached,
#     and the INPUT drop keys on the bridge name.
#   - No ExecStop. Stopping the unit (or docker) leaves the rules in place: a
#     firewall that comes down with a service restart fails open.
#   - Re-run on every docker start: `wantedBy = docker.service` pulls it in
#     whenever docker starts, including the stop+start pair that
#     switch-to-configuration issues for a changed docker.service (see the
#     aigateway unit's comment for why PartOf alone misses that case), and
#     `partOf` re-runs it on a plain `systemctl restart docker`. dockerd
#     recreates DOCKER-USER on start, but does not promise to keep its rules.
#
# Known limits (state them in the preflight, too):
#   - No rule here stops a container from answering the host's DHCP requests:
#     dhcpcd uses a raw packet socket, which sees frames before netfilter. That
#     is closed in configuration.nix instead, by networking.dhcpcd.denyInterfaces
#     (veth*, br-*, lgtm-sample*; bead lgtm-oqw2.11.35 in johnnymo87/lgtm), so a
#     new network's bridge must match one of those patterns.
#   - iptables rules do not survive a reboot, and dockerd starts containers
#     with restart policies before this unit runs. Sample containers have no
#     restart policy, and the per-run preflight gates them.
#   - Containers on lgtm-sample can reach each other, and cannot publish a
#     port (the host's replies on lgtm-sample0 hit the INPUT drop).
#   - Private and shared address space is refused from this network
#     (rule 3 below), so cloudbox's position in the VPC and on the VPN routes
#     it carries is not reachable from it either. Approved by Jonathan
#     2026-11-18.
#
# Verifying it by hand: food-truck/mono's live-sample preflight, run from a
# container on lgtm-sample, must pass, and must FAIL after deleting any one of
# these rules; `systemctl restart lgtm-sample-network` puts it back.
#
# The script and unit are built by lgtm-container-network.nix, which
# lgtm-mono-network.nix shares: a rule changed there changes both networks.
{ config, pkgs, lib, ... }:

let
  lgtmNet = import ./lgtm-container-network.nix { inherit config pkgs lib; };
in
{
  systemd.services.lgtm-sample-network = lgtmNet.mkNetworkService {
    network = "lgtm-sample";
    bridge = "lgtm-sample0";
    description = "lgtm-sample docker network and its host firewall rules";
  };
}
