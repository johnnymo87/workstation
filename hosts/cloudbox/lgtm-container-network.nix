# Builder for an lgtm container network on cloudbox: a Docker bridge network
# with a fixed bridge name, IPv6 off, and the host firewall rules that make it
# safe to run untrusted PR-head code on it. Used by lgtm-sample-network.nix
# (the replay shadow's live bazel sample) and lgtm-mono-network.nix (the mono
# version of lgtm-run, the P2c-lgtm cutover container). The full reasoning for
# each rule, and the rule set's known limits, are in the header comment of
# lgtm-sample-network.nix; every network built here gets the same rules.
#
# mkNetworkService { network, bridge, description, after ? [ ], icc ? true }
# returns a systemd service definition for systemd.services."<network>-network".
#
# The bridge name must be matched by networking.dhcpcd.denyInterfaces in
# configuration.nix (dhcpcd must never run a DHCP client on it), and is at
# most 15 characters (IFNAMSIZ).
{ config, pkgs, lib }:

let
  docker = config.virtualisation.docker.package;
  iptables = pkgs.iptables;
  metadata = "169.254.169.254";
in
{
  mkNetworkService = { network, bridge, description, after ? [ ], icc ? true }:
    let
      # icc = false: containers on this network cannot reach each other
      # either (docker's com.docker.network.bridge.enable_icc). Both strings
      # are empty when icc is true, so a network that keeps the default builds
      # the same script as before the option existed.
      iccOpt = lib.optionalString (!icc) " -o com.docker.network.bridge.enable_icc=false";
      iccCheck = lib.optionalString (!icc) (lib.concatMapStrings (l: "\n  " + l) [
        "got_icc=$(\"$dk\" network inspect ${network} \\"
        "  --format '{{index .Options \"com.docker.network.bridge.enable_icc\"}}')"
        "if [ \"$got_icc\" != false ]; then"
        "  echo \"network ${network} exists with enable_icc='$got_icc'; expected\" \\"
        "    \"false. Not recreating it (containers may be attached): remove it by\" \\"
        "    \"hand and restart this unit.\" >&2"
        "  exit 1"
        "fi"
      ]);
      script = pkgs.writeShellScript "${network}-network" ''
        set -euo pipefail
        ipt=${iptables}/bin/iptables
        ip6t=${iptables}/bin/ip6tables
        dk=${docker}/bin/docker

        # ensure <tool> <chain> <rule...>: insert at the top unless already present.
        ensure() {
          local tool=$1 chain=$2
          shift 2
          if "$tool" -w -C "$chain" "$@" 2>/dev/null; then
            echo "present: $chain $*"
          else
            "$tool" -w -I "$chain" 1 "$@"
            echo "inserted: $chain $*"
          fi
        }

        # 1. Host services: drop everything that enters the host from the bridge.
        ensure "$ipt" INPUT -i ${bridge} -j DROP
        ensure "$ip6t" INPUT -i ${bridge} -j DROP

        # 2. Metadata HTTP, for all forwarded container traffic. Check that
        #    FORWARD actually jumps to DOCKER-USER (not merely that the chain
        #    exists, since firewall-start may pre-create it before dockerd).
        if ! "$ipt" -w -C FORWARD -j DOCKER-USER >/dev/null 2>&1; then
          echo "FORWARD -> DOCKER-USER jump missing; is dockerd running with iptables on?" >&2
          exit 1
        fi
        ensure "$ipt" DOCKER-USER -d ${metadata}/32 -p tcp ! --dport 53 \
          -j REJECT --reject-with tcp-reset
        ensure "$ipt" DOCKER-USER -d ${metadata}/32 -p udp ! --dport 53 \
          -j REJECT --reject-with icmp-port-unreachable

        # 3. Private and shared ranges (the VPC, the VPN routes, other docker
        #    networks), for traffic ENTERING from this network only: `-i` scopes
        #    it to ${network}, and `! -o` keeps traffic between two containers on
        #    the same bridge alone (br_netfilter sends it through FORWARD too).
        #    DNS is untouched: 169.254.169.254 is link-local, in none of these.
        for range in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10; do
          ensure "$ipt" DOCKER-USER -i ${bridge} ! -o ${bridge} -d "$range" \
            -j REJECT --reject-with icmp-port-unreachable
        done

        # 4. The network.
        if "$dk" network inspect ${network} >/dev/null 2>&1; then
          got_bridge=$("$dk" network inspect ${network} \
            --format '{{index .Options "com.docker.network.bridge.name"}}')
          got_v6=$("$dk" network inspect ${network} --format '{{.EnableIPv6}}')
          if [ "$got_bridge" != ${bridge} ] || [ "$got_v6" != false ]; then
            echo "network ${network} exists with bridge='$got_bridge' ipv6=$got_v6;" \
              "expected bridge=${bridge} ipv6=false. Not recreating it (containers" \
              "may be attached): remove it by hand and restart this unit." >&2
            exit 1
          fi${iccCheck}
          echo "present: network ${network} (bridge ${bridge}, ipv6 off)"
        else
          "$dk" network create --driver bridge --ipv6=false \
            -o com.docker.network.bridge.name=${bridge}${iccOpt} ${network}
          echo "created: network ${network} (bridge ${bridge}, ipv6 off)"
        fi
      '';
    in
    {
      inherit description;
      after = [ "docker.service" ] ++ after;
      requires = [ "docker.service" ];
      partOf = [ "docker.service" ];
      wantedBy = [ "docker.service" "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # A oneshot has no start timeout by default, and a wedged dockerd would
        # hang `docker network inspect`, and with it multi-user.target and a
        # nixos-rebuild switch.
        TimeoutStartSec = "2min";
        ExecStart = script;
      };
    };
}
