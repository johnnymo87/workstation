# Monitoring for the em-ci runner containers (em-ci.nix).
#
# Every 10 minutes a hardened oneshot checks, for johnnymo87/eternal-machinery:
#   - all three runners online (GitHub's view);
#   - no em-ci job queued 20+ min while a runner is idle, or 120+ min at all;
#   - no em-ci job failed in ./.github/ci/setup in the last 20 min (runner
#     dirty, a disk admission floor, or devenv failing to evaluate);
#   - all three containers active, and the disk watchdog not in a failed state;
#   - root disk >= 20 GB free, the em-ci Volume >= 8 GB free (jobs refuse to
#     start below 5 GB, so this warns first).
# Problems go to #em-alerts in the devbox Slack workspace through the em-alerts
# app's incoming webhook (em-alerts.nix). A standing problem is announced once, repeated every
# 6 h, and followed by a "resolved" message when it clears.
#
# Dead-man's switch: each pass pings a healthchecks.io check (period 10 m,
# grace 20 m) whose own integrations (email and Slack #em-alerts, as set in
# healthchecks.io) reach the human. The check
# measures the MONITOR, not runner health: a pass that observed everything and
# delivered its alerts pings success; one that could not deliver, or exited
# non-zero, pings /fail; one that never ran pings nothing. So devbox being
# down, the monitor dying, and Slack delivery breaking all reach the human;
# em-ci-monitor.sh has the exact contract.
#
# Secrets (devbox sops, root 0400): em_ci_monitor_gh_token (fine-grained,
# eternal-machinery only, Actions: read + Administration: read) and
# em_ci_hc_ping_url; the Slack webhook is em-alerts.nix's. All via LoadCredential.
#
# Run a pass now:  sudo systemctl start em-ci-monitor; journalctl -u em-ci-monitor -n 30
# Dry run (prints what it would send; sends, pings and records nothing):
#   sudo systemctl start em-ci-monitor-dry-run; journalctl -u em-ci-monitor-dry-run -n 30
#
# Spec: eternal-machinery docs/plans/2026-10-07-ci-self-hosted-plan.md, PR-2,
# "Monitoring that survives the loss of devbox". Bead eternal-machinery-0oycj.5.
{ config, lib, pkgs, ... }:

let
  runbook = "eternal-machinery docs/runbooks/ci-self-hosted.md";
  containers = lib.attrNames config.services.em-ci-runners.runners;  # em-ci-1/2/3 (em-ci-3 is control-only; em-ci.nix)

  monitor = pkgs.writeShellApplication {
    name = "em-ci-monitor";
    runtimeInputs = with pkgs; [ coreutils curl jq gnused systemd ];
    text = config.devbox.emAlerts.script + builtins.readFile ./em-ci-monitor.sh;
  };

  unit = extraEnv: {
    description = "em-ci runner monitor (Slack #em-alerts + healthchecks.io heartbeat)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment = {
      EM_CI_REPO = "johnnymo87/eternal-machinery";
      # Devbox runners only (em-ci-3 included: offline means control jobs lose a runner): gamebox runners are not added (offline = normal pause; the 6 h alert lives in em-ci-failover).
      EM_CI_RUNNERS = lib.concatMapStringsSep " " (c: "devbox-${c}") containers;
      EM_CI_CONTAINERS = lib.concatStringsSep " " containers;
      EM_CI_LABEL = "em-ci";
      EM_CI_LIGHT_LABEL = "em-ci-light";  # bq50q: ci.yml light jobs ask for this one
      EM_CI_FAILOVER_STALE_MIN = "5";
      EM_CI_QUEUE_MAX_MIN = "20";
      EM_CI_SETUP_WINDOW_MIN = "20";
      EM_CI_BACKLOG_MAX_MIN = "120";
      EM_CI_ROOT_MIN_GB = "20";
      EM_CI_VOLUME = "/var/lib/nixos-containers";
      EM_CI_VOLUME_MIN_GB = "8";
      EM_CI_REMIND_H = "6";
      EM_CI_RUNBOOK = runbook;
    } // config.devbox.emAlerts.env // extraEnv;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe monitor;
      TimeoutStartSec = "5min";
      # A STATIC user, not DynamicUser. The monitor's systemctl queries go over
      # the system D-Bus, and dbus-daemon must resolve the caller's uid. Its
      # NSS lookup bypasses io.systemd.DynamicUser (deadlock avoidance) and
      # asks only io.systemd.Machine, which answers NoRecordFound, so the
      # daemon dropped every DynamicUser client at Hello ("Transport endpoint
      # is not connected"). Every check then read blank: "container em-ci-1
      # is ", "cannot inspect em-ci-failover.timer". It first showed on the
      # 2026-10-28 reboot (the previous dbus-daemon dated from Oct 11, on an
      # older systemd). A uid in /etc/passwd always resolves. systemd moves
      # the old /var/lib/private/em-ci-monitor state into place itself.
      User = "em-ci-monitor";
      Group = "em-ci-monitor";
      StateDirectory = "em-ci-monitor";
      LoadCredential = [
        "gh_token:${config.sops.secrets.em_ci_monitor_gh_token.path}"
        "hc_ping_url:${config.sops.secrets.em_ci_hc_ping_url.path}"
        "slack_webhook:${config.sops.secrets.em_alerts_slack_webhook.path}"
      ];
      # Read-only checks plus outbound HTTPS; nothing else.
      ProtectSystem = "strict";
      ProtectHome = "tmpfs";
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      SystemCallArchitectures = "native";
    };
  };

  secret = {
    owner = "root";
    group = "root";
    mode = "0400";
  };
in
{
  sops.secrets.em_ci_monitor_gh_token = secret;
  sops.secrets.em_ci_hc_ping_url = secret;

  users.users.em-ci-monitor = { isSystemUser = true; group = "em-ci-monitor"; };
  users.groups.em-ci-monitor = { };

  systemd.services.em-ci-monitor = unit { };

  # Same pass with EM_CI_MONITOR_DRY_RUN=1; no timer, started by hand only.
  systemd.services.em-ci-monitor-dry-run = unit { EM_CI_MONITOR_DRY_RUN = "1"; };

  systemd.timers.em-ci-monitor = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "10min";
      RandomizedDelaySec = "30s";
    };
  };
}
