# Weekly eternal-machinery NPC tape scan (devbox).
#
# On Sundays this runs origin/main's `bin/npc-scan` from the eternal-machinery repo. It reads the
# game tapes and the Codex (read only) and files ONE bead, labelled npc-scan, with the names it
# thinks are NPCs and has not proposed before. It never edits the seed or a game table: a person
# or a worker acts on the bead. No model is called. The full story, and how to act on a bead, is
# in eternal-machinery docs/runbooks/npc-scan.md.
#
# Jonathan, 12-26, on whether the scan should be a recurring job: "probably could be one, yes".
#
# The tool is taken from origin/main after a fetch, never from the root checkout's working tree:
# the root runs the live stack and may sit behind main. EM_NPC_SCAN_ROOT points it at the root,
# where the tapes and the beads database live.
#
# MemoryMax 2G: `bd list --all` peaks near 800 MB. A run takes about a minute.
#
# FAILURE ALERTS. Every failed run posts one pigeon /alert with the tool's own last lines. There is
# no once-per-streak marker as in em-deps-triage.nix: once a week is not noise. Exit 3 means the
# stack's Postgres (the Codex) was down; the exit codes are in the header of bin/npc-scan. Exit 5
# (the bead was filed, only `bd dolt push` failed) counts as success: beads-sync pushes the same
# database every 15 minutes and has its own alert.
#
# 16:05 UTC, not on the hour: beads-sync starts then, on the same embedded database.
#
# Stop it: `systemctl --user stop em-npc-scan.timer`. Run it by hand:
# `systemctl --user start em-npc-scan`.
{ config, pkgs, lib, isDevbox, ... }:

let
  failScript = pkgs.writeShellScript "em-npc-scan-failed" ''
    set -u
    # The unit's own output only: `-u` also matches systemd's closing lines, which push it out.
    last=$(journalctl --user _SYSTEMD_USER_UNIT=em-npc-scan.service -n 3 -o cat 2>/dev/null | tr '\n' ' ')
    text="em-npc-scan (devbox): the weekly eternal-machinery NPC tape scan failed. Last lines: $last"
    body=$(jq -n --arg t "$text" '{text: $t, severity: "warning"}')
    token=$(cat /run/secrets/pigeon_daemon_auth_token 2>/dev/null || true)
    auth=()
    [ -n "$token" ] && auth=(-H "Authorization: Bearer $token")
    if ! curl -fsS -m 15 "''${auth[@]}" -H 'Content-Type: application/json' \
        -d "$body" http://127.0.0.1:4731/alert >/dev/null; then
      echo "ALERT NOT DELIVERED: $text" >&2
      exit 1
    fi
  '';
in
lib.mkIf isDevbox {
  systemd.user.services.em-npc-scan-failed = {
    Unit.Description = "em-npc-scan: alert that the NPC tape scan failed";
    Service = {
      Type = "oneshot";
      ExecStart = "${failScript}";
      Environment = [ "PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq pkgs.systemd ]}" ];
    };
  };

  home.file.".local/bin/em-npc-scan" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail
      # psql is the client only; bd comes from the profile, as in the shells that use it.
      PATH="${lib.makeBinPath [
        pkgs.coreutils
        pkgs.bash
        pkgs.git
        pkgs.openssh
        pkgs.gnutar
        pkgs.python3
        pkgs.postgresql
        pkgs.procps
      ]}:$HOME/.nix-profile/bin:$PATH"

      ROOT="$HOME/projects/eternal-machinery"
      git -C "$ROOT" fetch -q origin main
      tmp="$(mktemp -d)"
      trap 'rm -rf "$tmp"' EXIT
      git -C "$ROOT" archive origin/main bin/npc-scan scripts/npc_scan | tar -x -C "$tmp"
      # Not `exec`: the trap must still run.
      EM_NPC_SCAN_ROOT="$ROOT" "$tmp/bin/npc-scan" "$@"
    '';
  };

  systemd.user.services.em-npc-scan = {
    Unit = {
      Description = "Scan eternal-machinery's tapes for likely NPCs and file one bead of new names";
      After = [ "network-online.target" ];
      OnFailure = [ "em-npc-scan-failed.service" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/em-npc-scan";
      SuccessExitStatus = 5;
      Nice = 10;
      StandardOutput = "journal";
      StandardError = "journal";
      TimeoutStartSec = "15min";
      MemoryMax = "2G";
      MemorySwapMax = "0";
      Environment = [
        "HOME=%h"
        "PATH=${pkgs.git}/bin:/run/current-system/sw/bin"
      ];
    };
  };

  systemd.user.timers.em-npc-scan = {
    Unit = {
      Description = "eternal-machinery NPC tape scan timer";
    };
    Timer = {
      OnCalendar = "Sun *-*-* 16:05:00 UTC";
      Persistent = true;
      RandomizedDelaySec = "5min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };
}
