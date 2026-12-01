# reading-archive (johnnymo87/reading-archive): twice-daily sync of Jonathan's
# searchable reading archive (Zvi, ACX, Levine, Slow Boring) on devbox.
#
# Runs from the repo's `main` checkout (~/projects/reading-archive, registered
# in projects.nix), so merging to main + `git pull` there is the deploy; this
# module only schedules it and turns failures into Telegram alerts.
#
# Each run: `ra sync` (exit 0/1 are normal: per-source errors are reported by
# the check once they matter; anything else is a crash and alerts), then
# `ra backup` (commits docs/ and pushes it to johnnymo87/reading-archive-docs),
# then `ra status --check`, whose output -- problems not yet reported, each at
# most once (events) or every 3 days (conditions) -- is the alert text.
#
# The unit exits non-zero only when an alert could not be delivered, so
# `systemctl --user --failed` means "something went unreported".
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
  syncScript = pkgs.writeShellScript "reading-archive-sync" ''
    set -u
    cd "$HOME/projects/reading-archive" || exit 2
    ra() { uv run --frozen --quiet ra "$@"; }

    undelivered=0
    alert() {
      local severity=$1 text=$2 body token
      local -a auth=()
      body=$(jq -n --arg t "$text" --arg s "$severity" '{text: $t, severity: $s}')
      token=$(cat /run/secrets/pigeon_daemon_auth_token 2>/dev/null || true)
      [ -n "$token" ] && auth=(-H "Authorization: Bearer $token")
      if ! curl -fsS -m 15 "''${auth[@]}" -H 'Content-Type: application/json' \
          -d "$body" http://127.0.0.1:4731/alert >/dev/null; then
        echo "ALERT NOT DELIVERED ($severity): $text" >&2
        undelivered=1
      fi
    }

    log=$(mktemp)
    trap 'rm -f "$log"' EXIT

    ra sync 2>&1 | tee "$log"
    rc=''${PIPESTATUS[0]}
    if [ "$rc" -gt 1 ]; then
      alert error "reading-archive: ra sync exited $rc (devbox):
    $(tail -n 15 "$log")"
    fi

    if ! out=$(ra backup 2>&1); then
      echo "$out"
      alert warning "reading-archive: ra backup failed (devbox):
    $(printf '%s\n' "$out" | tail -n 10)"
    else
      echo "$out"
    fi

    out=$(ra status --check)
    crc=$?
    if [ "$crc" -eq 1 ]; then
      echo "$out"
      alert warning "reading-archive needs attention (devbox; \`ra status\` for details):
    $out"
    elif [ "$crc" -ne 0 ]; then
      alert error "reading-archive: ra status --check exited $crc (devbox):
    $out"
    fi

    exit "$undelivered"
  '';
in
lib.mkIf isDevbox {
  systemd.user.services.reading-archive-sync = {
    Unit.Description = "reading-archive: sync sources, back up docs/, alert on problems";
    Service = {
      Type = "oneshot";
      ExecStart = "${syncScript}";
      Environment = [
        "HOME=%h"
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
