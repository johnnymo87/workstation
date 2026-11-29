# lgtm-mono: the Docker network for the mono version of lgtm-run, the P2c-lgtm
# cutover container (bead lgtm-oqw2.39 in johnnymo87/lgtm; plan
# wonder/ai/lgtm/docs/plans/2026-11-18-lgtm-on-kubernetes.md §4 phase 2c and
# §5.7 in food-truck/mono; network gate accepted by Jonathan 2026-11-18).
#
# That container runs review turns, which run PR-head code next to the reviewer
# PATs and a Vertex access token. It needs general egress (GitHub, Vertex,
# Slack, BuildBuddy), but must not reach the host's own services (sshd, pigeon,
# the opencode serves, cfp, ...), the GCE metadata server's token endpoint, or
# anything over IPv6. The rules are lgtm-sample's (see the header of
# lgtm-sample-network.nix for why each exists), built by the same code
# (lgtm-container-network.nix):
#
#   - INPUT drop (IPv4 and IPv6) for everything arriving on br-lgtm-mono;
#   - metadata REJECT in DOCKER-USER, for all forwarded container traffic
#     (shared with lgtm-sample: the rule is idempotent and already present);
#   - REJECT to 10/8, 172.16/12, 192.168/16 and 100.64/10 for traffic entering
#     from this network (it does not apply to traffic from lgtm-sample, the
#     default bridge or the VPC);
#   - the network created with IPv6 off;
#   - re-applied on every docker start and restart.
#
# One rule lgtm-sample does not have: icc is off, so containers on lgtm-mono
# cannot reach each other either. It costs nothing with one container, and it
# keeps the credentials apart if review turns are ever split into sibling
# containers. It is set at network creation, so it is decided here, once.
#
# Why a network of its own, not lgtm-sample: containers on one bridge can
# reach each other, and lgtm-sample runs untrusted PR-head code with no
# credentials at all. Keeping the credentialed container off that bridge means
# a sample container cannot reach it, and the two can be changed apart.
#
# The bridge is named br-lgtm-mono so that the existing `br-*` entry in
# networking.dhcpcd.denyInterfaces covers it (configuration.nix): adding a new
# pattern there would restart dhcpcd on the switch. Docker's own bridges are
# br-<12 hex digits>, so the name cannot collide with one.
#
# Contract for the container that uses this network (the cutover's unit):
#   - Run it from a systemd unit with `requires` and `after` on
#     lgtm-mono-network.service, and with NO docker restart policy. After a
#     reboot the iptables rules are empty until this unit runs, and dockerd
#     starts restart-policy containers before it does.
#   - Attach it to this existing network (`--network lgtm-mono`), never to one
#     that compose or anything else creates: the rules key on the bridge name.
#   - The host's own services are unreachable from it by design: pigeon,
#     cfp (the goose config's 127.0.0.1 Vertex host), the opencode serves, and
#     loopback inside the container is the container itself. Alerts go out over
#     Slack and Vertex is called directly. If host access ever seems needed,
#     use a bind-mounted unix socket, never an INPUT exception.
#   - The host cannot open connections to it either (its replies hit the INPUT
#     drop), so no host-side health checks or metrics: use `docker exec` or a
#     bind mount.
#   - It cannot publish a port.
#
# Verifying it: johnnymo87/lgtm's live-sample preflight, run on this network
# (`npx tsx src/replayShadowMain.ts sample-preflight --image <sample image>
# --network lgtm-mono --expect pass`), must pass, and must FAIL after deleting
# the INPUT drop for br-lgtm-mono; `systemctl restart lgtm-mono-network` puts it
# back. The preflight's own IPv6 check proves little here (it disables IPv6 in
# its container itself); `docker network inspect lgtm-mono` showing
# EnableIPv6=false, and the ip6tables INPUT drop, are what hold it.
{ config, pkgs, lib, ... }:

let
  lgtmNet = import ./lgtm-container-network.nix { inherit config pkgs lib; };
in
{
  systemd.services.lgtm-mono-network = lgtmNet.mkNetworkService {
    network = "lgtm-mono";
    bridge = "br-lgtm-mono";
    description = "lgtm-mono docker network and its host firewall rules";
    # Both units ensure the shared metadata rule in DOCKER-USER; ordering them
    # keeps the check-then-insert from racing into a duplicate rule.
    after = [ "lgtm-sample-network.service" ];
    icc = false;
  };
}
