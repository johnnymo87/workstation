# Fallback egress for devbox's TeamClaude: a CONNECT-only proxy that devbox can
# use (TeamClaude "upstreamProxy") when its own route to Cloudflare-fronted
# api.anthropic.com is broken. On 2026-12-02 devbox's (Hetzner HEL1) traffic to
# Cloudflare anycast landed on Cloudflare's Moscow site and went dark in
# 20-70 s clusters for two hours; gamebox egresses from the US and reaches a
# different Cloudflare site (EWR), so it is a path that fails independently.
# Bead workstation-dkts.3.
#
# Exposure: only devbox may use it, and only for the two hosts TeamClaude needs
# (the API, and platform.claude.com for OAuth token refresh), only on 443.
#   - Listen is the wildcard on purpose: binding the tailnet address races
#     tailscaled at boot and a failed bind wedges the unit. Reachability is
#     instead bounded by the firewall: port 8888 is NOT in allowedTCPPorts, and
#     only tailscale0 is a trusted interface (configuration.nix), so the guest
#     Wi-Fi cannot reach it.
#   - Allow: devbox's tailnet address only. Everything else gets 403.
#   - Filter + FilterDefaultDeny: an anchored allowlist (domain match; for
#     CONNECT tinyproxy matches the requested host).
# The tunnel is end-to-end TLS (TeamClaude speaks TLS to Anthropic through the
# CONNECT), so this box never sees tokens or prompts.
{ pkgs, ... }:

let
  devboxTailnetIp = "100.73.94.25";
  filter = pkgs.writeText "tc-fallback-proxy-filter" ''
    ^api\.anthropic\.com$
    ^platform\.claude\.com$
  '';
in
{
  services.tinyproxy = {
    enable = true;
    settings = {
      Listen = null; # wildcard; see the exposure note above
      Port = 8888;
      Allow = devboxTailnetIp;
      ConnectPort = 443;
      Filter = "${filter}";
      FilterType = "ere";
      FilterDefaultDeny = true;
      # TeamClaude streams long responses; an idle tunnel must survive a slow
      # model turn.
      Timeout = 900;
      MaxClients = 64;
      DisableViaHeader = true;
      LogLevel = "Connect";
    };
  };

  # Restart=on-failure with the default 100 ms delay can trip the start-limit
  # on a transient error and leave the proxy dead; back off instead.
  systemd.services.tinyproxy.serviceConfig.RestartSec = "5s";
  systemd.services.tinyproxy.unitConfig.StartLimitIntervalSec = 0;
}
