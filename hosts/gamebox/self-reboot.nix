# gamebox reboots itself after a kernel panic, a failed initrd or a hang, and
# falls back to an older generation if the default one cannot boot. The box is
# remote and headless: without this, each of those lasts until someone visits.
#
# Nothing here is a dead-man timer. A machine that works is never rebooted.
#
#   panic, oops, CPU lockup       kernel panics, reboots 30 s later
#   initrd cannot mount root etc. panic-on-fail.service panics, as above
#   PID 1 crash                   systemd reboots at once
#   whole machine hangs           iTCO chipset watchdog resets it
#   default generation is bad     3 failed boots, then the previous one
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
  # Both places on purpose: the parameters cover early boot, the sysctls make a
  # change effective on a switch.
  boot.kernelParams = [
    "panic=30"
    "oops=panic"
    "softlockup_panic=1"
    "nmi_watchdog=panic"
    "watchdog_thresh=30"
    "boot.panic_on_fail"
    "systemd.crash_action=reboot"
  ];
  boot.kernel.sysctl = {
    "kernel.panic" = 30;
    "kernel.panic_on_oops" = 1;
    # A CPU stuck in the kernel for 60 s (soft) or 30 s with interrupts off
    # (hard). The default threshold of 10 allows 20 s, which a driver can reach
    # and recover from.
    "kernel.watchdog_thresh" = 30;
    "kernel.softlockup_panic" = 1;
    "kernel.hardlockup_panic" = 1;
  };

  # PID 1 pings the chipset watchdog every 90 s. Three minutes is far more than
  # load (CI, a game, a big build, swapping) keeps PID 1 from running, and longer
  # than the lockup detectors above, which leave a trace and so should win.
  systemd.settings.Manager.RuntimeWatchdogSec = "3min";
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
  boot.loader.systemd-boot.bootCounting.enable = true;

  # Upstream, boot-complete.target only means that sysinit.target was reached.
  # Ask for a boot that has stayed up for a while and can be logged in to.
  # Failing this reboots nothing; it only leaves the entry's tries used.
  systemd.services.boot-stayed-up = {
    description = "Check that this boot stays up and is reachable";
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
}
