# reading-archive (johnnymo87/reading-archive): twice-daily sync of Jonathan's
# searchable reading archive (Zvi, ACX, Levine, Slow Boring) on devbox.
#
# Runs from the repo's `main` checkout (~/projects/reading-archive, registered
# in projects.nix), so merging to main + `git pull` there is the deploy; this
# module only schedules it and turns failures into pigeon alerts.
#
# Each run: `ra sync` (exit 0/1 are normal: per-source errors are reported by
# the check once they matter; 2/3 = refused/crashed alerts at once), then
# `ra backup` (commits docs/ and pushes it to johnnymo87/reading-archive-docs;
# a failing push surfaces through the check), then `ra status --check --json`,
# whose problems -- each reported once (events) or every 3 days (conditions)
# -- become one alert, and are acknowledged (`ra status --ack`) only after
# pigeon accepted it.
#
# The unit fails when an alert could not be delivered or the run was killed;
# OnFailure then tries one more alert.
#
# The data root /persist/reading-archive is created by tmpfiles in
# hosts/devbox/configuration.nix; its `.archive-root` sentinel is deliberately
# NOT, so an unmounted /persist (nofail) makes `ra` refuse (exit 2 -> alert)
# rather than build a phantom archive on the root filesystem.
#
# Design: reading-archive docs/plans/2026-12-01-reading-archive-design.md (D6);
# bead my-podcasts-ad4.10.
{ pkgs, lib, isDevbox, ... }:

let
  alertFn = ''
    # alert SEVERITY TEXT: POST to pigeon's /alert (rendered in the alerts
    # channel). Returns non-zero when not delivered; never aborts the caller.
    alert() {
      local severity=$1 text=$2 body token
      local -a auth=()
      # Keep the message deliverable: providers reject very long texts.
      [ "''${#text}" -gt 3500 ] && text="''${text:0:3500}
    … (truncated; see journalctl --user -u reading-archive-sync)"
      body=$(jq -n --arg t "$text" --arg s "$severity" '{text: $t, severity: $s}')
      token=$(cat /run/secrets/pigeon_daemon_auth_token 2>/dev/null || true)
      [ -n "$token" ] && auth=(-H "Authorization: Bearer $token")
      if ! curl -fsS -m 15 "''${auth[@]}" -H 'Content-Type: application/json' \
          -d "$body" http://127.0.0.1:4731/alert >/dev/null; then
        echo "ALERT NOT DELIVERED ($severity): $text" >&2
        return 1
      fi
    }
  '';

  syncScript = pkgs.writeShellScript "reading-archive-sync" ''
    set -u
    ${alertFn}
    undelivered=0
    send() { alert "$@" || undelivered=1; }

    if [ ! -f /persist/reading-archive/.archive-root ]; then
      send error "reading-archive (devbox): /persist/reading-archive/.archive-root is missing (is /persist mounted?); nothing ran"
      exit "$undelivered"
    fi
    cd "$HOME/projects/reading-archive" || exit 2
    # `uv run` syncs .venv to uv.lock on purpose: `git pull` on main is the
    # deploy, and a pulled dependency change must take effect.
    ra() { uv run --frozen --quiet ra "$@"; }

    log=$(mktemp)
    err=$(mktemp)
    trap 'rm -f "$log" "$err"' EXIT

    # Exit 1 = per-source errors, left to `--check` (it reports them once they
    # matter); 2 = refused, 3 = crashed.
    ra sync 2>&1 | tee "$log"
    rc=''${PIPESTATUS[0]}
    if [ "$rc" -gt 1 ]; then
      send error "reading-archive (devbox): ra sync exited $rc:
    $(tail -n 15 "$log")"
    fi

    # A failing backup is reported by --check as a condition (every 3 days),
    # not here (twice a day).
    ra backup || true

    out=$(ra status --check --json 2>"$err")
    crc=$?
    cat "$err" >&2
    if [ "$crc" -eq 1 ]; then
      text=$(printf '%s' "$out" | jq -r '.[].text')
      echo "$text"
      # Acknowledge only what was delivered, so nothing is lost to a failed send.
      if alert warning "reading-archive needs attention (devbox; \`ra status\` for details):
    $text"; then
        mapfile -t ids < <(printf '%s' "$out" | jq -r '.[].id')
        ra status --ack "''${ids[@]}"
      else
        undelivered=1
      fi
    elif [ "$crc" -ne 0 ]; then
      send error "reading-archive (devbox): ra status --check exited $crc:
    $(tail -n 15 "$err")"
    fi

    exit "$undelivered"
  '';

  # OnFailure: the job was killed (timeout, OOM at MemoryMax) or could not
  # deliver an alert. Best effort: if pigeon is down this is lost too.
  failScript = pkgs.writeShellScript "reading-archive-sync-failed" ''
    set -u
    ${alertFn}
    alert error "reading-archive (devbox): reading-archive-sync.service failed (killed, timed out, or an alert could not be delivered); journalctl --user -u reading-archive-sync" || true
  '';
in
lib.mkIf isDevbox {
  systemd.user.services.reading-archive-sync-failed = {
    Unit.Description = "reading-archive: alert that reading-archive-sync failed";
    Service = {
      Type = "oneshot";
      ExecStart = "${failScript}";
      Environment = [ "PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq ]}" ];
    };
  };

  systemd.user.services.reading-archive-sync = {
    Unit = {
      Description = "reading-archive: sync sources, back up docs/, alert on problems";
      OnFailure = [ "reading-archive-sync-failed.service" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${syncScript}";
      Environment = [
        "HOME=%h"
        "UV_PYTHON_DOWNLOADS=never"
        "PATH=${lib.makeBinPath [ pkgs.uv pkgs.git pkgs.openssh pkgs.coreutils pkgs.curl pkgs.jq pkgs.bash ]}"
        "\"GIT_SSH_COMMAND=ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15\""
      ];
      MemoryMax = "1G";
      MemorySwapMax = "0";
      Nice = 10;
      # A normal run is a few minutes; a backfill after a long outage can take
      # hours at 1 request/s, and the sync lock keeps runs from overlapping.
      TimeoutStartSec = "6h";
    };
  };

  systemd.user.timers.reading-archive-sync = {
    Unit.Description = "reading-archive sync at 05:00 and 21:00 New York time";
    Timer = {
      OnCalendar = [ "*-*-* 05:00:00 America/New_York" "*-*-* 21:00:00 America/New_York" ];
      Persistent = true;
      RandomizedDelaySec = "5min";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
