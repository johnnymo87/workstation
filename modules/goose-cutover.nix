# goose-cutover: systemd template unit for controlled goose pin cutover (L3a, bead workstation-6w7i.27.3).
{ config, pkgs, lib, ... }:

let
  goose-link = pkgs.callPackage ../pkgs/goose-link { };
  driftAlert = pkgs.callPackage ../pkgs/opencode-drift-alert { };
  hostName = config.networking.hostName;
  probeModel =
    if hostName == "devbox" || hostName == "gamebox" then "claude-haiku-5-5"
    else "claude-haiku-4-5@20251001";
  # gamebox runs no stall-watch, so sync neither stops nor checks it, and it
  # builds for its own platform (the others default to aarch64-linux).
  stallWatch = hostName != "gamebox";
  goose-cutover = pkgs.callPackage ../pkgs/goose-cutover {
    inherit goose-link driftAlert hostName probeModel stallWatch;
    system = if stallWatch then null else pkgs.stdenv.hostPlatform.system;
    cfp-prefetch = pkgs.callPackage ../pkgs/cfp-prefetch { };
    turn-cut-notice = pkgs.callPackage ../pkgs/turn-cut-notice { };
  };
in
{
  environment.systemPackages = [ goose-cutover ];

  systemd.services."goose-cutover@" = {
    description = "goose cutover execution (%i)";
    restartIfChanged = false;
    stopIfChanged = false;
    onFailure = [ "goose-cutover-failed.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${goose-cutover}/bin/goose-cutover --run %i";
      WorkingDirectory = "/var/lib/goose-cutover";
      PrivateTmp = false;
      TimeoutStartSec = "5h";
      TimeoutStopSec = "15min";
      # devbox/cloudbox: the probe peaked at 8G + 2.9G swap under an 8G cap (dry run 2026-11-22).
      # gamebox sync only fetches a pinned goose, copies sessions.db and probes, and shares the
      # PC with a game and CI.
      MemoryMax = if hostName == "gamebox" then "4G" else "16G";
      MemorySwapMax = "0"; # fail loudly (OnFailure) rather than thrash in swap for up to 5h
      StateDirectory = "goose-cutover";
    } // lib.optionalAttrs stallWatch {
      ExecStopPost = "${pkgs.writeShellScript "goose-cutover-exec-stop-post" ''
        set -u
        # By the time ExecStopPost runs, our own goose-cutover process has already exited
        # and released /var/lib/goose-cutover/run.lock. If run.lock is currently held,
        # another goose-cutover instance is running and owns the locks and timer state.
        if ! ${pkgs.util-linux}/bin/flock -n /var/lib/goose-cutover/run.lock true 2>/dev/null; then
          echo "goose-cutover ExecStopPost: run.lock is held by another cutover instance; skipping stall-watch restore"
          exit 0
        fi
        ${pkgs.util-linux}/bin/runuser -u dev -- env XDG_RUNTIME_DIR=/run/user/1000 ${pkgs.systemd}/bin/systemctl --user start stall-watch.timer stall-watch-wake.path
      ''}";
    };
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/goose-cutover 0755 root root - -"
    "f /var/lib/goose-cutover/run.lock 0644 root root - -"
    "d /var/lib/goose-cutover/gcroots 0755 dev users - -"
    "d /var/lib/goose-cutover/backups 0755 dev users - -"
    "d /var/lib/goose-cutover/host-reports 0755 dev users - -"
    # workstation-cb0s: exclude reset-workspace.lock from tmpfiles 10d aging in /tmp
    "x /tmp/reset-workspace.lock - - - - -"
  ];

  systemd.services.goose-cutover-failed = {
    description = "goose-cutover failure notification";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.writeShellScript "goose-cutover-failed" ''
        set -u
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.jq pkgs.curl pkgs.systemd pkgs.gawk ]}
        STATE_FILE="/var/lib/goose-cutover/state.json"
        SYNC_STATE_FILE="/var/lib/goose-cutover/sync-state.json"
        FAILED_UNIT=$(systemctl list-units 'goose-cutover@*' --state=failed --no-legend 2>/dev/null | awk '{print $1}' | head -n1)
        [ -z "$FAILED_UNIT" ] && FAILED_UNIT="goose-cutover"
        PHASE="unknown"
        case "$FAILED_UNIT" in
          goose-cutover@sync-*)
            OLD_TARGET=""
            if [ -f "$SYNC_STATE_FILE" ]; then
              PHASE=$(jq -r '.phase // "unknown"' "$SYNC_STATE_FILE" 2>/dev/null || echo "unknown")
              OLD_TARGET=$(jq -r '.old_target // ""' "$SYNC_STATE_FILE" 2>/dev/null || echo "")
            fi
            case "$PHASE" in
              rolled-back|environmental-rollback|probe-aborted)
                MSG="$FAILED_UNIT on ${hostName}: already rolled back automatically (phase=$PHASE); no manual rollback needed"
                ;;
              pre-flip-failed)
                MSG="$FAILED_UNIT on ${hostName}: failed before flipping goose-link (phase=$PHASE); running goose unchanged"
                ;;
              syncing)
                if [ -n "$OLD_TARGET" ]; then
                  MSG="$FAILED_UNIT died mid-sync on ${hostName}; check \`goose-link status\` and run \`sudo goose-link set $OLD_TARGET && sudo systemctl restart goose-serve\` if needed"
                else
                  MSG="$FAILED_UNIT died mid-sync on ${hostName}; check \`goose-link status\` and \`journalctl -u $FAILED_UNIT\`"
                fi
                ;;
              *)
                MSG="$FAILED_UNIT died on ${hostName} (phase=$PHASE); check \`goose-link status\` and \`journalctl -u $FAILED_UNIT\`"
                ;;
            esac
            ;;
          *)
            if [ -f "$STATE_FILE" ]; then
              PHASE=$(jq -r '.phase // "unknown"' "$STATE_FILE" 2>/dev/null || echo "unknown")
            fi
            MSG="$FAILED_UNIT died; state.json phase=$PHASE, goose-serve may need \`goose-cutover deploy --recover\`"
            ;;
        esac
        SIG="goose-cutover-failed:$FAILED_UNIT:$(date +%s)"
        ${driftAlert} "/var/lib/goose-cutover/alert-failed.state" "$SIG" "$MSG" 0
      ''}";
    };
  };
}
