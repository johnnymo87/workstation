{ config, pkgs, ... }:

# gamebox's nightly reset, as devbox's nightly-restart-background (hosts/devbox/
# configuration.nix): restart pigeon-daemon, move goose to the merged pin
# (goose-cutover@sync-nightly-1), fast-forward eng-agent-platform, then
# reset-workspace (kills nvims, restarts goose-serve).
#
# The difference is that this host is also the streaming PC and the main CI pool,
# so nothing here restarts while a stream, game or CI job is running: the unit
# first waits for `gamebox-idle` and gives up for the night if it never comes.
#
# 10:00 UTC is after the weekly-reboot window (Tue 07:30-09:40 UTC, modules/
# weekly-reboot.nix) all year. The wait ends at 12:00 UTC at the latest (07:00
# EST), before anyone is at work here. Not Persistent: if the PC was off at 10:00,
# the boot that ends the outage has already refreshed everything.
let
  ffEapRoot = pkgs.callPackage ../../pkgs/ff-eap-root { };
  idle = "/run/current-system/sw/bin/gamebox-idle";
  waitSeconds = toString (2 * 3600);
in
{
  systemd.services.nightly-restart-background = {
    description = "Nightly workspace reset when gamebox is idle (kill nvims, restart background services)";
    # Never stop/restart mid-run on an unrelated rebuild.
    restartIfChanged = false;
    stopIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = config.users.users.dev.group;
      # A oneshot's default is infinity: bound it. The idle wait (2h) plus the
      # goose sync, ff-eap-root and reset-workspace, with room to spare.
      TimeoutStartSec = "4h";
      Environment = [
        "TMUX_TMPDIR=/tmp"
        "PATH=/run/current-system/sw/bin:/home/dev/.nix-profile/bin"
        # Already in its own system-slice cgroup: no survival re-exec (see devbox).
        "RESET_WORKSPACE_NO_DETACH=1"
        "XDG_RUNTIME_DIR=/run/user/1000"
      ];
    };
    # The service shell runs with -e: every step that may fail is guarded.
    script = ''
      # Exit 0 = idle. Anything else (busy, or cannot tell) prints a reason on
      # stdout; either way, nothing may restart.
      if [ ! -x ${idle} ]; then
        echo "nightly-restart-background: ${idle} is missing; not resetting tonight"
        exit 0
      fi
      if ! reason="$(${idle} --wait ${waitSeconds})"; then
        echo "nightly-restart-background: not idle after ${waitSeconds}s ($reason); not resetting tonight"
        exit 0
      fi

      # A weekly reboot, a power-on or a cutover has just refreshed goose-serve.
      read -r uptime_s _ < /proc/uptime
      if [ "''${uptime_s%.*}" -lt 21600 ]; then
        echo "nightly-restart-background: booted under 6h ago; not resetting tonight"
        exit 0
      fi
      active_usec="$(systemctl show goose-serve -p ActiveEnterTimestampMonotonic --value 2>/dev/null || true)"
      if [ "$(systemctl show goose-serve -p ActiveState --value 2>/dev/null || true)" = active ] \
         && [[ "$active_usec" =~ ^[0-9]+$ ]] && [ "$active_usec" -gt 0 ]; then
        age_s=$(( ''${uptime_s%.*} - active_usec / 1000000 ))
        if [ "$age_s" -lt 21600 ]; then
          echo "nightly-restart-background: goose-serve started $age_s s ago (< 6h); not resetting tonight"
          exit 0
        fi
      fi

      if ! /run/wrappers/bin/sudo systemctl restart pigeon-daemon.service; then
        echo "WARNING: restarting pigeon-daemon failed (continuing with nightly reset)" >&2
      fi
      # Move /var/lib/goose/current to the merged pkgs/goose pin before
      # reset-workspace restarts goose-serve (see devbox). Never blocks the reset.
      if ! /run/wrappers/bin/sudo ${pkgs.util-linux}/bin/flock -n /var/lib/goose-cutover/run.lock true 2>/dev/null; then
        echo "nightly-restart-background: goose-cutover run.lock is busy; skipping nightly goose sync"
      else
        echo "nightly-restart-background: checking for pending goose pin via goose-cutover@sync-nightly-1.service"
        if ! /run/wrappers/bin/sudo systemctl start goose-cutover@sync-nightly-1.service; then
          echo "WARNING: goose-cutover@sync-nightly-1.service failed (continuing with nightly reset)" >&2
        fi
      fi
      if [ -d /home/dev/projects/eng-agent-platform ]; then
        if ! ${ffEapRoot}/bin/ff-eap-root; then
          echo "WARNING: ff-eap-root failed (continuing with nightly reset)" >&2
        fi
      fi

      # The sync and the checkout update took minutes: ask again, once, without waiting.
      if ! reason="$(${idle})"; then
        echo "nightly-restart-background: no longer idle ($reason); skipping reset-workspace tonight"
        exit 0
      fi
      /home/dev/.nix-profile/bin/reset-workspace --yes
    '';
  };

  systemd.timers.nightly-restart-background = {
    description = "Nightly workspace reset at 10:00 UTC (when idle)";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 10:00:00 UTC";
    };
  };
}
