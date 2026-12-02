# cf-route-monitor (devbox only): detect and record outages on devbox's route
# to api.anthropic.com (Cloudflare-fronted), bead workstation-dkts.2.
#
# On 2026-12-02 the route went dark in 20-70 s clusters while served from
# Cloudflare's Moscow colo (DME). This is DETECTION ONLY: a user timer probes
# /cdn-cgi/trace every 30 s over v4 (and v6 once a v6 route exists), logs one
# JSON line per run to ~/.local/state/cf-route-monitor/log.jsonl, and sends a
# pigeon alert when 2 consecutive probes fail (and again after 10 consecutive
# successes). The warning alert is the trigger for the manual upstreamProxy
# stopgap (runbook: bd show workstation-dkts.3).
#
# An outage is not a unit failure: the script exits 0 on failed probes, so
# there is deliberately no OnFailure unit. Alert delivery is retried on every
# run until it succeeds. The script and its state machine are in
# cf-route-monitor.sh; tests in test-cf-route-monitor.sh
# (checks.cf-route-monitor-tests).
#
# Budget: at most one request per 30 s per family to api.anthropic.com, no
# credentials. TimeoutStartSec=40s fits v4 (10 s) + v6 (10 s) + alert (12 s). Runs cannot
# overlap (a oneshot is not restarted while active), so this is safe.
{ pkgs, lib, isDevbox, ... }:

lib.mkIf isDevbox {
  systemd.user.services.cf-route-monitor = {
    Unit.Description = "cf-route-monitor: probe the route to api.anthropic.com, log, alert on outages";
    Service = {
      Type = "oneshot";
      ExecStart = "${pkgs.bash}/bin/bash ${./cf-route-monitor.sh}";
      Environment = [
        "HOME=%h"
        "PATH=${lib.makeBinPath [ pkgs.curl pkgs.jq pkgs.iproute2 pkgs.coreutils pkgs.gawk pkgs.gnused ]}"
      ];
      TimeoutStartSec = "40s";
      MemoryMax = "128M";
      MemorySwapMax = "0";
      Nice = 10;
    };
  };

  systemd.user.timers.cf-route-monitor = {
    Unit.Description = "cf-route-monitor every 30 s";
    Timer = {
      OnBootSec = "2min";
      OnUnitActiveSec = "30s";
      AccuracySec = "1s";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
