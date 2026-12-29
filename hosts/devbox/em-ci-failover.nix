# Reconciler for devbox runner failover.
# Removes the em-ci label from devbox runners while primary (gamebox, cloudbox) runners are online,
# and restores it when gamebox runners are offline (with hysteresis), or while
# every gamebox runner is busy (overflow, eternal-machinery bead kdubj.102).
# Design: docs/plans/2026-10-11-em-ci-gamebox-design.md, "Failover reconciler".
{ config, lib, pkgs, ... }:

let
  # Runners registered with em-ci-control alone (em-ci.nix): the reconciler keeps
  # em-ci and em-ci-light off them in every mode. Derived, so adding one cannot
  # be forgotten here.
  runnerCfg = config.services.em-ci-runners;
  isControlOnly = r: r.extraLabels == [ "em-ci-control" ];
  ghName = r: "${runnerCfg.namePrefix}-em-ci-${toString r.n}";
  controlOnly = lib.mapAttrsToList (_: ghName) (lib.filterAttrs (_: isControlOnly) runnerCfg.runners);
  # The rest are the failover/overflow runners (em-ci-1/2), in `n` order: the
  # overflow gate grants the first idle one first.
  fallback = lib.sort (a: b: a.n < b.n) (lib.attrValues (lib.filterAttrs (_: r: !isControlOnly r) runnerCfg.runners));

  # Budget per overflow job = the fallback runners' MemoryMax, in whole GB, so the
  # gate tracks the cap if em-ci.nix changes it. Fails evaluation unless every
  # fallback runner has the same cap and it is written "<n>G".
  fallbackCaps = lib.unique (map (r: if r.memoryMax != null then r.memoryMax else runnerCfg.memoryMax) fallback);
  overflowJobGb =
    assert lib.assertMsg (lib.length fallbackCaps == 1 && lib.hasSuffix "G" (lib.head fallbackCaps))
      "em-ci-failover: the fallback runners need one shared MemoryMax written as <n>G (got ${toString fallbackCaps})";
    lib.toInt (lib.removeSuffix "G" (lib.head fallbackCaps));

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
      EM_CI_PRIMARY_PREFIX = "gamebox- cloudbox-";  # primary hosts (9zwwd: cloudbox, hosts/cloudbox/em-ci.nix); cloudbox's labels follow its pressure switch (evos1, stue2)
      EM_CI_FALLBACK_RUNNERS = lib.concatMapStringsSep " " ghName fallback;  # devbox-em-ci-1 devbox-em-ci-2
      EM_CI_CONTROL_ONLY_RUNNERS = lib.concatStringsSep " " controlOnly;  # devbox-em-ci-3: control label only, in every mode: never em-ci or em-ci-light (em-ci.nix)
      EM_CI_LABEL = "em-ci";
      EM_CI_LIGHT_LABEL = "em-ci-light";  # bq50q: overflow gives devbox this one only (ci.yml light jobs)
      EM_CI_CONTROL_LABEL = "em-ci-control";  # bq50q: added (never removed) on devbox's runners and online primary runners (not a scheduled-off cloudbox), every pass; ci.yml's tiny control jobs
      EM_CI_TICKS = "3";
      EM_CI_OVERFLOW_TICKS = "2";   # kdubj.102: every gamebox runner busy this many passes -> devbox helps
      # Overflow memory gate (eternal-machinery bead 3tv22; em-ci-failover.sh): a
      # new overflow job needs its container's MemoryMax free above the floor.
      # Units are GiB. With swap capped at 1G (em-ci.nix) on zram (2-4:1), the
      # real per-container ceiling is at most ~6.5 GiB; the floor absorbs the rest.
      EM_CI_OVERFLOW_FLOOR_GB = "6";
      EM_CI_OVERFLOW_JOB_GB = toString overflowJobGb;
      EM_CI_ERROR_ALERT = "10";
      EM_CI_PRIMARY_OFFLINE_ALERT_H = "9";   # default for a prefix not in EM_CI_OFFLINE_ALERT_MIN
      # Per-host thresholds (bead cdufi): gamebox above a long game stream (its
      # runners stop while a client is connected, hosts/gamebox/em-ci-pause.sh);
      # cloudbox has no pause. A scheduled-off cloudbox
      # (em-ci-off-until-<epoch> marker, evos1) is not an outage.
      EM_CI_OFFLINE_ALERT_MIN = "gamebox-:540 cloudbox-:30";
      EM_CI_SCHEDULE_GRACE_S = "900";   # a marker this far past its epoch = cloudbox's controller stopped
      EM_CI_SWITCH_TICKS = "2";   # stue2: cloudbox CI off/on must hold this many passes before #em-alerts hears of it
      EM_CI_SWITCH_OFF_TICKS = "30";   # a pressure off is news only once it has lasted 30 min (busy hours cross a high mark often)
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
