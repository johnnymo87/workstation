# gift-scout (johnnymo87/gift-scout): the devbox slot timer for scheduled
# read-only shopping-research passes.
#
# Runs from the repo's `main` checkout (~/projects/gift-scout, registered in
# projects.nix), so merging to main + `git pull` there is the deploy; this
# module only schedules the slot wrapper `bin/gift-scout-pass.sh`.
#
# Each tick is cheap and mostly a no-op: the wrapper reaps abandoned sessions,
# acts on health flags, and launches at most 2 research workers per slot
# (AM = before 16:00, PM = from 16:00) via `honk launch`, which returns as soon
# as the worker's turn starts. The worker runs inside goose-serve, not in this
# unit, so this unit's TimeoutStartSec bounds only the wrapper itself; overlap
# and crash detection live in gift-scout's ledger, and the wrapper's own flock
# only serializes ticks. Spec: gift-scout docs/plans/2026-12-12-gift-scout-addendum.md
# sections 2-3 (bead gift-scout-9rs.12).
#
# OnCalendar fires every 30 min from 07:30 through 21:30 New York time (pinned,
# so a change of the host's time.timeZone cannot move it). Both entries were
# checked with `systemd-analyze calendar`. The timezone goes LAST:
# "America/New_York *-*-* ..." is invalid, and so is a range-with-step form
# like "07:30..22:00/30:00".
# Persistent = false: a missed tick is not worth replaying; the next one
# covers the slot.
#
# PATH is explicit because a user unit's PATH resolves almost nothing, and the
# wrapper and its `#!/usr/bin/env bash` shims need bash, bun, honk,
# session-tags (honk exits 1 without it), coordinator, flock, jq and curl.
# honk, session-tags and coordinator come from the home-manager profile.
#
# FAILURE ALERTS. The wrapper sends its own notices (via bin/scout-notify) for
# the failures it can see. A unit failure it cannot see (checkout missing,
# killed at TimeoutStartSec, bun or a shim broken) would otherwise repeat
# silently every 30 min while the ledger's escalation never runs, so OnFailure
# posts one pigeon /alert per failure streak: a marker file suppresses repeats
# and ExecStartPost (which runs only on success) clears it. A wrapper exit 1
# also lands here once; that duplicate is the price of not missing the rest.
#
# Run one tick by hand with the same env: `systemctl --user start gift-scout-pass`,
# then `journalctl --user -u gift-scout-pass -n 50`.
{ config, pkgs, lib, isDevbox, ... }:

let
  marker = "%h/.local/state/gift-scout/unit-failure-alerted";

  failScript = pkgs.writeShellScript "gift-scout-pass-failed" ''
    set -u
    marker=$1
    [ -e "$marker" ] && exit 0
    text="gift-scout (devbox): gift-scout-pass.service failed (checkout missing, timed out, or the wrapper exited non-zero). Repeats are suppressed until a tick succeeds. journalctl --user -u gift-scout-pass -n 50"
    body=$(jq -n --arg t "$text" '{text: $t, severity: "warning"}')
    token=$(cat /run/secrets/pigeon_daemon_auth_token 2>/dev/null || true)
    auth=()
    [ -n "$token" ] && auth=(-H "Authorization: Bearer $token")
    if curl -fsS -m 15 "''${auth[@]}" -H 'Content-Type: application/json' \
        -d "$body" http://127.0.0.1:4731/alert >/dev/null; then
      mkdir -p "$(dirname "$marker")" && touch "$marker"
    else
      echo "ALERT NOT DELIVERED: $text" >&2
      exit 1
    fi
  '';
in
lib.mkIf isDevbox {
  systemd.user.services.gift-scout-pass-failed = {
    Unit.Description = "gift-scout: alert that gift-scout-pass failed (once per failure streak)";
    Service = {
      Type = "oneshot";
      ExecStart = "${failScript} ${marker}";
      Environment = [ "PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq ]}" ];
    };
  };

  systemd.user.services.gift-scout-pass = {
    Unit = {
      Description = "gift-scout: one slot-wrapper tick (reap, health, maybe launch a research pass)";
      After = [ "network-online.target" ];
      OnFailure = [ "gift-scout-pass-failed.service" ];
    };
    Service = {
      Type = "oneshot";
      WorkingDirectory = "%h/projects/gift-scout";
      ExecStart = "%h/projects/gift-scout/bin/gift-scout-pass.sh";
      # Runs only after a successful tick: re-arms the failure alert.
      ExecStartPost = "${pkgs.coreutils}/bin/rm -f ${marker}";
      # Bounds the wrapper only (honk launch returns once the turn starts).
      TimeoutStartSec = "5min";
      Environment = [
        "HOME=%h"
        "PATH=${lib.makeBinPath [
          pkgs.bash
          pkgs.bun
          pkgs.coreutils
          pkgs.util-linux # flock
          pkgs.jq
          pkgs.curl
          pkgs.gnugrep
          pkgs.gnused
          pkgs.gawk
          pkgs.git
        ]}:${config.home.profileDirectory}/bin:/run/current-system/sw/bin:/run/wrappers/bin"
      ];
    };
  };

  systemd.user.timers.gift-scout-pass = {
    Unit.Description = "gift-scout slot timer (every 30 min, 07:30-21:30 New York time)";
    Timer = {
      OnCalendar = [ "*-*-* 07:30:00 America/New_York" "*-*-* 08..21:00,30:00 America/New_York" ];
      Persistent = false;
      RandomizedDelaySec = "2min";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
