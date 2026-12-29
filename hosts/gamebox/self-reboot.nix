# gamebox reboots itself after a kernel panic, a failed initrd or a hang, and
# falls back to an older generation if the default one cannot boot. The box is
# remote and headless: without this, each of those lasts until someone visits.
#
# Nothing here is a dead-man timer. A machine that works is never rebooted.
#
#   panic, oops, CPU lockup       kernel panics, reboots 30 s later
#   initrd cannot mount root etc. panic-on-fail.service panics, as above
#   PID 1 crash                   systemd reboots
#   whole machine hangs           iTCO chipset watchdog resets it (tried in a VM
#                                 only; a hang was never forced on the real board)
#   default generation is bad     3 failed boots, then the newest one not known
#                                 to be bad, at worst the last one that worked
#
# Not covered: a hang before stage 2 has loaded iTCO_wdt (the first seconds of a
# boot), and a machine that is alive but cut off (Wi-Fi, Tailscale, sshd down).
#
# What a crash leaves behind: the kernel log of a panic, saved in EFI variables
# (efi_pstore) and moved to /var/lib/systemd/pstore on the next boot, and the
# persistent journal of the previous boot (`journalctl -b -1`). Both are
# defaults. A watchdog reset leaves only the journal.
{ config, ... }:
{
  # The panic and lockup settings are here and in the sysctls on purpose: the
  # parameters cover early boot, the sysctls take effect on a switch.
  boot.kernelParams = [
    "panic=30"
    "oops=panic"
    "softlockup_panic=1"
    "nmi_watchdog=panic"
    "watchdog_thresh=20"
    "boot.panic_on_fail"
    "systemd.crash_action=reboot"
  ];
  boot.kernel.sysctl = {
    "kernel.panic" = 30;
    "kernel.panic_on_oops" = 1;
    # A CPU stuck in the kernel for 40 s (soft) or 20 s with interrupts off
    # (hard). The default of 10 halves both, which a driver can reach and recover
    # from. Do not go to 30 or more: the kernel's RCU stall reports, 63 s apart,
    # restart the soft lockup clock, so it would hardly ever fire (seen in a VM).
    "kernel.watchdog_thresh" = 20;
    "kernel.softlockup_panic" = 1;
    "kernel.hardlockup_panic" = 1;
  };

  # PID 1 pings the chipset watchdog at half this time, so it has to be stuck for
  # at least 2.5 minutes before a reset. Load (CI, a game, a big build, swapping)
  # should not do that. The chipset resets on the second expiry, so a hang lasts up
  # to 10 minutes (9 to 10 in a VM). It is also longer than the lockup detectors above, which
  # leave a trace and so should win.
  systemd.settings.Manager.RuntimeWatchdogSec = "5min";
  # The board has a second watchdog, which would become /dev/watchdog0, the one
  # systemd uses. Keep to iTCO, the one that was tried here.
  boot.blacklistedKernelModules = [ "intel_oc_wdt" ];

  # If /boot cannot be mounted, carry on without it instead of waiting for
  # someone at the console.
  systemd.enableEmergencyMode = false;

  # Without this, rebooting on failure is an endless loop when the default
  # generation is broken. A new generation gets 3 tries. A boot that reaches
  # boot-complete.target makes its entry permanent (systemd-bless-boot); an entry
  # out of tries is skipped for the newest one that is not.
  #
  # Three boots in a row cut short within 2 minutes also use up the tries of a
  # healthy generation. `bootctl list` shows it. To undo that, deploy a changed
  # generation, or pick the entry once (`bootctl set-oneshot`) and leave it up.
  boot.loader.systemd-boot.bootCounting.enable = true;

  # Upstream, boot-complete.target only means that sysinit.target was reached.
  # Ask for a boot that has stayed up for a while with the services needed to log
  # in. The network is not checked: an outage must not mark a good generation
  # bad. Failing this reboots nothing; it only leaves the entry's tries used.
  systemd.services.boot-stayed-up = {
    description = "Check that this boot stays up";
    requiredBy = [ "boot-complete.target" ];
    before = [ "boot-complete.target" ];
    after = [ "sshd.service" "tailscaled.service" ];
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "5min";
    };
    script = ''
      sleep 120
      # One call each: is-active succeeds if any of its arguments is active.
      ${config.systemd.package}/bin/systemctl is-active sshd.service
      ${config.systemd.package}/bin/systemctl is-active tailscaled.service
    '';
  };

  # Keep the last generation that really booted in the boot menu. gamebox stays
  # up for weeks and gets live switches, and nix.gc drops generations after 14
  # days, also the booted one, so the menu could hold only generations that never
  # booted. GC never drops the current generation of a profile, and the boot
  # loader installer adds the generations of every profile in system-profiles, at
  # the next switch. This one's generation numbers stay the lowest, so it is the
  # last to be tried.
  systemd.services.pin-booted-system = {
    description = "Keep the booted system in the boot menu";
    requires = [ "boot-stayed-up.service" ];
    after = [ "boot-stayed-up.service" ];
    serviceConfig.Type = "oneshot";
    path = [ config.nix.package ];
    script = ''
      dir=/nix/var/nix/profiles/system-profiles
      mkdir -p "$dir"
      nix-env -p "$dir/last-booted" --set "$(readlink -f /run/booted-system)"
      nix-env -p "$dir/last-booted" --delete-generations old
    '';
  };
  # A timer, so that neither a boot nor a switch waits for the 2 minutes.
  systemd.timers.pin-booted-system = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnBootSec = "1min";
  };
}
