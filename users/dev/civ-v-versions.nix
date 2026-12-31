# Weekly civ-v version check (devbox).
#
# Mondays, this runs origin/main's `bin/report-versions` from the civ-v repo. It compares what is
# installed on gamebox (civ-v gamebox/versions.json) with the newest Vox Deorum, Proton 11.0 and
# Civ V build, and keeps one GitHub issue open while they differ. It updates nothing. The full
# story is in civ-v docs/updating.md.
#
# It runs here because civ-v is private, so GitHub would charge for its runners (Jonathan, 12-31).
#
# ALERTS. The script prints a line only when it opened, changed or closed the issue, and that line
# goes out as a pigeon /alert: gh acts as Jonathan here, and GitHub does not notify people of their
# own issues. A failed run alerts too, with its last lines. As in em-npc-scan.nix there is no
# once-per-streak marker: once a week is not noise.
#
# Stop it: `systemctl --user stop civ-v-versions.timer`. Run it by hand:
# `systemctl --user start civ-v-versions`.
{ pkgs, lib, isDevbox, ... }:

let
  alert = pkgs.writeShellScript "civ-v-versions-alert" ''
    set -euo pipefail
    PATH="${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq ]}"
    token=$(cat /run/secrets/pigeon_daemon_auth_token 2>/dev/null || true)
    auth=()
    [ -n "$token" ] && auth=(-H "Authorization: Bearer $token")
    if ! jq -n --arg t "$1" --arg s "$2" '{text: $t, severity: $s}' |
        curl -fsS -m 15 --retry 5 --retry-connrefused "''${auth[@]}" \
          -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:4731/alert >/dev/null; then
      echo "ALERT NOT DELIVERED: $1" >&2
      exit 1
    fi
  '';

  failScript = pkgs.writeShellScript "civ-v-versions-failed" ''
    set -u
    # The unit's own output only: `-u` also matches systemd's closing lines, which push it out.
    last=$(journalctl --user _SYSTEMD_USER_UNIT=civ-v-versions.service -n 3 -o cat 2>/dev/null | tr '\n' ' ')
    exec ${alert} "civ-v-versions (devbox): the weekly Civ V version check failed. Last lines: $last" warning
  '';

  runScript = pkgs.writeShellScript "civ-v-versions" ''
    set -euo pipefail
    PATH="${lib.makeBinPath [
      pkgs.coreutils
      pkgs.bash
      pkgs.git
      pkgs.openssh
      pkgs.gnutar
      pkgs.gh
      pkgs.curl
      pkgs.jq
    ]}"

    # As the em units do: gh reads the sops token, not only ~/.config/gh.
    if [ -r /run/secrets/github_api_token ]; then
      GH_TOKEN="$(cat /run/secrets/github_api_token)"
      export GH_TOKEN
    fi

    # From origin/main after a fetch, never the root checkout's working tree.
    root="$HOME/projects/civ-v"
    git -C "$root" fetch -q origin main
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    git -C "$root" archive origin/main bin gamebox/versions.json | tar -x -C "$tmp"

    news="$("$tmp/bin/report-versions")"
    # Unsent news waits on disk: the issue already holds it, so a later run would not print it again.
    pending="$HOME/.local/state/civ-v-versions/pending"
    mkdir -p "''${pending%/*}"
    if [ -n "$news" ]; then
      echo "$news" | tee -a "$pending"
    fi
    if [ -s "$pending" ]; then
      ${alert} "$(cat "$pending")" info
      rm "$pending"
    else
      echo "nothing new"
    fi
  '';
in
lib.mkIf isDevbox {
  systemd.user.services.civ-v-versions-failed = {
    Unit.Description = "civ-v-versions: alert that the version check failed";
    Service = {
      Type = "oneshot";
      ExecStart = "${failScript}";
      Environment = [ "PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.systemd ]}" ];
    };
  };

  systemd.user.services.civ-v-versions = {
    Unit = {
      Description = "Report new versions of what Civ V on gamebox runs on";
      After = [ "network-online.target" ];
      OnFailure = [ "civ-v-versions-failed.service" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${runScript}";
      TimeoutStartSec = "5min";
      MemoryMax = "512M";
      MemorySwapMax = "0";
    };
  };

  systemd.user.timers.civ-v-versions = {
    Unit.Description = "Weekly Civ V version check timer";
    Timer = {
      OnCalendar = "Mon *-*-* 13:17:00 UTC";
      Persistent = true;
      RandomizedDelaySec = "5min";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
