# lgtm-mono: the mono version of lgtm's review service, run in a
# container on the lgtm-mono network, owning all review (P2c-lgtm, bead lgtm-oqw2.20 in
# johnnymo87/lgtm; legacy lgtm-run retired 2026-12-05, lgtm-oqw2.94; its docs/plans/2026-12-02-p2c-lgtm-cutover.md).
#
# This file holds only what must be NixOS: the unit's place in the boot order and its lifecycle.
# What the container gets (image, mounts, owned repos, env) is decided by
# pkgs/lgtm-mono (share/lgtm-mono/run.sh), and the image by `lgtm-mono deploy`, so a deploy needs no switch.
# Rollback: `lgtm-mono rollback` (previous image) or `lgtm-mono deploy --sha <older merged sha whose service directory already has container/Dockerfile>`.
# Stop everything: `lgtm-mono-kill-switch stop --reason <text>`.
#
#   - Requires + After lgtm-mono-network.service: after a reboot its firewall rules (no host
#     services, no metadata, no IPv6) are empty until that unit runs, and the container runs
#     PR-head code next to the reviewer PATs. No docker restart policy for the same reason:
#     dockerd would start such a container before the rules exist. Restarts are systemd's.
#   - ConditionPathExists on owned-repos.json: the unit does nothing until the deploy tool has
#     armed it, so this switch starts nothing.
#   - Stop drains: the service stops taking PRs on SIGTERM and waits up to 30 min for running
#     review turns, so `docker stop` gets the container's 40-min stop timeout. Stopping the
#     `docker run` client alone would leave the container running, hence ExecStop, and the
#     ExecStartPre that drains any container a crashed instance left behind.
#   - restartIfChanged = false: see the unit.
#   - lgtm-mono-token: mints the one-hour Vertex access token review turns use (never the
#     refresh token; port plan §12) every 20 minutes into the directory the container mounts.
{ config, pkgs, lib, ... }:

let
  lgtmMono = pkgs.callPackage ../../pkgs/lgtm-mono { };
  serviceDir = "/home/dev/.local/state/lgtm-mono-service";
  scripts = "${lgtmMono}/share/lgtm-mono";
  toolPath = lib.makeBinPath [
    pkgs.bash pkgs.coreutils pkgs.curl pkgs.docker pkgs.gnugrep pkgs.google-cloud-sdk pkgs.jq pkgs.nix pkgs.nodejs pkgs.systemd pkgs.util-linux
  ];
  alert = { name, text, dedupHours ? 0 }: pkgs.writeShellScript "${name}-failure" ''
    set -u
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq ]}
    echo "LGTM-ALERT: "${lib.escapeShellArg text} >&2

    # Under lgtm's kill switch (lgtm-mono-kill-switch stop) a stopped or refusing unit is intended, and
    # this page's rollback advice would be wrong.
    [ -e ${serviceDir}/kill-switch.json ] && exit 0

    ${lib.optionalString (dedupHours > 0) ''
      stamp="${serviceDir}/${name}-paged"
      now=$(date +%s)
      if [ -f "$stamp" ]; then
        last=$(stat -c %Y "$stamp" 2>/dev/null || cat "$stamp" 2>/dev/null || echo 0)
        if [ $(( now - last )) -lt $(( ${toString dedupHours} * 3600 )) ]; then
          exit 0
        fi
      fi
    ''}

    if curl -s -m 15 -o /dev/null -X POST -H 'content-type: application/json' \
      --data "$(jq -n --arg t ${lib.escapeShellArg text} '{text:$t, severity:"error"}')" \
      http://127.0.0.1:4731/alert; then
      ${if dedupHours > 0 then "touch \"$stamp\" 2>/dev/null || true" else ":"}
    fi
  '';
in
{
  systemd.services.lgtm-mono = {
    description = "lgtm review service, mono version, in a container (P2c-lgtm)";
    requires = [ "lgtm-mono-network.service" "docker.service" ];
    after = [ "lgtm-mono-network.service" "docker.service" "network-online.target" "lgtm-mono-github-app-token.service" ];
    wants = [ "network-online.target" "lgtm-mono-token.service" "lgtm-mono-github-app-token.service" ];
    # docker.service too: a docker restart stops this unit cleanly (Requires), which triggers
    # neither Restart= nor OnFailure; being wanted by docker brings it back once docker (and,
    # through the same edge, lgtm-mono-network) is up again.
    wantedBy = [ "multi-user.target" "docker.service" ];
    onFailure = [ "lgtm-mono-failure.service" ];
    # A restart drains review turns for up to 40 minutes; a switch must not block on that or cut
    # reviews short. A changed unit takes effect at the deploy tool's next restart.
    restartIfChanged = false;
    unitConfig = {
      ConditionPathExists = [
        "${serviceDir}/config/owned-repos.json"
        "!/run/weekly-reboot-lgtm-hold"
      ];
      # Restart on failure, but a start that keeps failing (no image, network down) stops and
      # alerts instead of looping forever.
      StartLimitIntervalSec = 3600;
      StartLimitBurst = 5;
    };
    environment = {
      HOME = "/home/dev";
      PATH = lib.mkForce toolPath;
      LGTM_MONO_TOOLING = "${lgtmMono}";
    };
    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = "dev";
      ExecStartPre = "${pkgs.writeShellScript "lgtm-mono-pre" ''
        set -u
        # A container a crashed instance left behind: let it drain, then remove it.
        docker stop lgtm-mono >/dev/null 2>&1 || true
        docker rm -f lgtm-mono >/dev/null 2>&1 || true
      ''}";
      ExecStart = "${pkgs.bash}/bin/bash ${scripts}/run.sh";
      # "-": when run.sh exits by itself (the kill switch is on, or a start refused) there is no
      # container, and the failing `docker stop` must not turn a clean exit into a unit failure
      # (a restart loop and a page). ExecStart's own exit status still decides.
      ExecStop = "-${pkgs.docker}/bin/docker stop lgtm-mono";
      ExecStopPost = "-${pkgs.docker}/bin/docker rm -f lgtm-mono";
      # Exit 70 is the service's own cycle-timeout exit ("restart me"); any non-zero restarts.
      Restart = "on-failure";
      RestartSec = 60;
      TimeoutStartSec = 2520;
      TimeoutStopSec = 2520;
    };
  };

  systemd.services.lgtm-mono-failure = {
    description = "Alert that lgtm-mono failed";
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      TimeoutStartSec = 60;
      ExecStart = alert {
        name = "lgtm-mono";
        text = "lgtm-mono (the mono version of lgtm, in a container) failed and systemd gave up restarting it. Reviews have stopped. journalctl -u lgtm-mono. Rollback: lgtm-mono rollback [--allow-drop-request-orgs] (previous image; if requestOrgs is dropped, re-arm after rolling forward with 'lgtm-mono owned --write --request-orgs <orgs>') or lgtm-mono deploy --sha <older merged sha whose service directory already has container/Dockerfile>; stop everything: lgtm-mono-kill-switch stop --reason <text>. If the journal names org_config or google_cloud_project, fix that secret instead: rollback and deploy will not help.";
      };
    };
  };

  systemd.services.lgtm-mono-token = {
    description = "Mint the one-hour Vertex access token for lgtm-mono's review turns";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    onFailure = [ "lgtm-mono-token-failure.service" ];
    unitConfig.ConditionPathExists = "${serviceDir}/config/owned-repos.json";
    environment = {
      HOME = "/home/dev";
      PATH = lib.mkForce toolPath;
    };
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      TimeoutStartSec = 120;
      ExecStart = "${pkgs.bash}/bin/bash ${scripts}/mint-vertex-token.sh";
    };
  };

  systemd.services.lgtm-mono-token-failure = {
    description = "Alert that lgtm-mono-token failed";
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      TimeoutStartSec = 60;
      ExecStart = alert {
        name = "lgtm-mono-token";
        dedupHours = 6;
        text = "lgtm-mono-token (Vertex access token mint) failed. Reviews will fail once the current token expires (within the hour). journalctl -u lgtm-mono-token. Stop everything: lgtm-mono-kill-switch stop --reason <text>.";
      };
    };
  };

  systemd.timers.lgtm-mono-token = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "20min";
      Persistent = true;
    };
  };

  systemd.services.lgtm-mono-github-app-token = {
    description = "Mint the one-hour cut-down GitHub App installation token for lgtm-mono";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    before = [ "lgtm-mono.service" ];
    onFailure = [ "lgtm-mono-github-app-token-failure.service" ];
    unitConfig.ConditionPathExists = "/home/dev/.config/lgtm/github-app.json";
    environment = {
      HOME = "/home/dev";
      PATH = lib.mkForce toolPath;
      LGTM_MONO_TOOLING = "${lgtmMono}";
    };
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      TimeoutStartSec = 120;
      ExecStart = "${pkgs.bash}/bin/bash ${scripts}/mint-github-app-token.sh";
    };
  };

  systemd.services.lgtm-mono-github-app-token-failure = {
    description = "Alert that lgtm-mono-github-app-token failed";
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      TimeoutStartSec = 60;
      ExecStart = alert {
        name = "lgtm-mono-github-app-token";
        dedupHours = 6;
        text = "lgtm-mono-github-app-token (GitHub App installation token mint) failed. Reviews using this App token will fail once the current token expires (within the hour). journalctl -u lgtm-mono-github-app-token. Stop everything: lgtm-mono-kill-switch stop --reason <text>.";
      };
    };
  };

  systemd.timers.lgtm-mono-github-app-token = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "20min";
      Persistent = true;
    };
  };

  # Creating /home/dev/.config/lgtm/github-app.json on a running host triggers the initial mint
  # via this path unit. Run `systemctl restart lgtm-mono-github-app-token.timer` as well to arm
  # the 20m cadence immediately if the timer skipped at boot.
  systemd.paths.lgtm-mono-github-app-token = {
    description = "Trigger initial GitHub App token mint when opt-in config appears";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathExists = "/home/dev/.config/lgtm/github-app.json";
      Unit = "lgtm-mono-github-app-token.service";
    };
  };
}
