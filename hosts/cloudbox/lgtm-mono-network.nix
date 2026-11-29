# lgtm-mono: the Docker network for the mono version of lgtm-run, the P2c-lgtm
# cutover container (bead lgtm-oqw2.39 in johnnymo87/lgtm; plan
# wonder/ai/lgtm/docs/plans/2026-11-18-lgtm-on-kubernetes.md §4 phase 2c and
# §5.7 in food-truck/mono; network gate accepted by Jonathan 2026-11-18).
#
# That container runs review turns, which run PR-head code next to the reviewer
# PATs and a Vertex access token. It needs general egress (GitHub, Vertex,
# Slack, BuildBuddy), but must not reach the host's own services (sshd, pigeon,
# the opencode serves, cfp, ...), the GCE metadata server's token endpoint, or
# anything over IPv6. The rules are exactly lgtm-sample's (see the header of
# lgtm-sample-network.nix for why each exists, and the rule set's known limits),
# built by the same code (lgtm-container-network.nix):
#
#   - INPUT drop (IPv4 and IPv6) for everything arriving on br-lgtm-mono;
#   - metadata REJECT in DOCKER-USER, for all forwarded container traffic
#     (shared with lgtm-sample: the rule is idempotent and already present);
#   - REJECT to 10/8, 172.16/12, 192.168/16, 100.64/10 for traffic entering
#     from this network (so not lgtm-sample, the default bridge or the VPC);
#   - the network created with IPv6 off;
#   - re-applied on every docker start and restart.
#
# Why a network of its own, not lgtm-sample: containers on one bridge can
# reach each other, and lgtm-sample runs untrusted PR-head code with no
# credentials at all. Keeping the credentialed container off that bridge means
# a sample container cannot reach it, and the two can be changed apart.
#
# The bridge is named br-lgtm-mono so that the existing `br-*` entry in
# networking.dhcpcd.denyInterfaces covers it (configuration.nix): adding a new
# pattern there would restart dhcpcd on the switch.
#
# Verifying it: johnnymo87/lgtm's live-sample preflight, run on this network
# (`npx tsx src/replayShadowMain.ts sample-preflight --image <sample image>
# --network lgtm-mono --expect pass`), must pass, and must FAIL after deleting
# the INPUT drop for br-lgtm-mono; `systemctl restart lgtm-mono-network` puts it
# back.
{ config, pkgs, lib, ... }:

let
  lgtmNet = import ./lgtm-container-network.nix { inherit config pkgs; };
in
{
  systemd.services.lgtm-mono-network = lgtmNet.mkNetworkService {
    network = "lgtm-mono";
    bridge = "br-lgtm-mono";
    description = "lgtm-mono docker network and its host firewall rules";
    # Both units ensure the shared metadata rule in DOCKER-USER; ordering them
    # keeps the check-then-insert from racing into a duplicate rule.
    after = [ "lgtm-sample-network.service" ];
  };
}
