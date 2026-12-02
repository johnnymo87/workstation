# Reconciler for devbox runner failover.
# Removes the em-ci label from devbox runners while gamebox runners are online,
# and restores it when gamebox runners are offline (with hysteresis), or while
# every gamebox runner is busy (overflow, eternal-machinery bead kdubj.102).
# Design: docs/plans/2026-10-11-em-ci-gamebox-design.md, "Failover reconciler".
{ config, lib, pkgs, ... }:

let
  # Runners registered with em-ci-control alone (em-ci.nix): the reconciler keeps
  # em-ci and em-ci-light off them in every mode. Derived, so adding one cannot
  # be forgotten here.
  runnerCfg = config.services.em-ci-runners;
  controlOnly = lib.mapAttrsToList (_: r: "${runnerCfg.namePrefix}-em-ci-${toString r.n}")
    (lib.filterAttrs (_: r: r.extraLabels == [ "em-ci-control" ]) runnerCfg.runners);

  failover = pkgs.writeShellApplication {
    name = "em-ci-failover";
    runtimeInputs = with pkgs; [ coreutils curl gawk jq ];
    text = config.devbox.emAlerts.script + builtins.readFile ./em-ci-failover.sh;
  };
in
{
  systemd.services.em-ci-failover = {
    description = "em-ci: gate devbox runners' em-ci label on gamebox's runners";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment = {
      EM_CI_REPO = "johnnymo87/eternal-machinery";
      EM_CI_PRIMARY_PREFIX = "gamebox-";
      EM_CI_FALLBACK_RUNNERS = "devbox-em-ci-1 devbox-em-ci-2";
      EM_CI_CONTROL_ONLY_RUNNERS = lib.concatStringsSep " " controlOnly;  # devbox-em-ci-3: control label only, in every mode: never em-ci or em-ci-light (em-ci.nix)
      EM_CI_LABEL = "em-ci";
      EM_CI_LIGHT_LABEL = "em-ci-light";  # bq50q: overflow gives devbox this one only (ci.yml light jobs)
      EM_CI_CONTROL_LABEL = "em-ci-control";  # bq50q: added (never removed) on devbox's runners and online gamebox runners, every pass; ci.yml's tiny control jobs
      EM_CI_TICKS = "3";
      EM_CI_OVERFLOW_TICKS = "2";   # kdubj.102: every gamebox runner busy this many passes -> devbox helps
      EM_CI_OVERFLOW_MIN_MEM_GB = "14";  # ...unless devbox MemAvailable is below this (2 runners can take 12 GB)
      EM_CI_ERROR_ALERT = "10";
      EM_CI_PRIMARY_OFFLINE_ALERT_H = "9";   # above the 8 h streaming-pause ceiling (RuntimeMaxSec)
    } // config.devbox.emAlerts.env;   # alerts go to #em-alerts (em-alerts.nix)
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe failover;
      TimeoutStartSec = "20min";   # 1 GET + 4 em-ci/light writes + 3 devbox and N gamebox control writes (N <= 3) + up to 2 strips on em-ci-3, each up to 30 s x 3 attempts
      DynamicUser = true;
      StateDirectory = "em-ci-failover";
      LoadCredential = [
        # Administration: write is needed for label edits; the monitor's token is read-only.
        "gh_token:${config.sops.secrets.em_ci_runner_pat.path}"
        "slack_webhook:${config.sops.secrets.em_alerts_slack_webhook.path}"
      ];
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

  systemd.timers.em-ci-failover = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "1min";
      AccuracySec = "5s";
    };
  };
}
