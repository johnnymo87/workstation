# Unattended self-reboot after a kernel panic, a failed initrd or a hang, and
# fallback to an older generation if the default one cannot boot.
#
# Nothing here is a dead-man timer. A machine that works is never rebooted.
#
#   panic, oops                   kernel panics, reboots 30 s later
#   CPU lockup (optional)         enableLockupPanic = true (physical gamebox
#                                 only; off on cloud VMs so hypervisor pauses
#                                 cannot trigger spurious panic reboots)
#   initrd cannot mount root etc. panic-on-fail.service panics, as above
#   PID 1 crash                   systemd reboots
#   hang                          watchdog resets it:
#                                   - "itco": hardware iTCO_wdt (physical
#                                     gamebox, covers total interrupts-off
#                                     freezes and PID 1 hangs)
#                                   - "softdog": software timer (cloud VMs,
#                                     covers PID 1 / userspace hangs; cannot
#                                     reset a total interrupts-off kernel freeze)
#                                   - "none": no watchdog configured
#   default generation is bad     3 failed boots, then the newest one not known
#                                 to be bad, at worst the last one that worked
#
# What a crash leaves behind: the kernel log of a panic (where pstore is
# supported, e.g. efi_pstore moved to /var/lib/systemd/pstore on the next boot)
# and the persistent journal of the previous boot (`journalctl -b -1`).
{ config, lib, ... }:

let
  cfg = config.services.selfReboot;
  requiredServices = [ "sshd.service" ] ++ cfg.extraRequiredServices;
in
{
  options.services.selfReboot = {
    enable = lib.mkEnableOption "self-reboot, watchdog, and boot-counting fallback";

    watchdogKind = lib.mkOption {
      type = lib.types.enum [ "itco" "softdog" "none" ];
      default = "softdog";
      description = ''
        Watchdog mechanism used by systemd PID 1:
        - "itco": hardware iTCO chipset watchdog (blacklists intel_oc_wdt).
        - "softdog": software watchdog kernel module (for cloud VMs without
          a hardware watchdog; immune to short hypervisor live-migration pauses
          with the 10min default timeout).
        - "none": configure no watchdog module or RuntimeWatchdogSec.
      '';
    };

    runtimeWatchdogSec = lib.mkOption {
      type = lib.types.str;
      default = if cfg.watchdogKind == "itco" then "5min" else "10min";
      defaultText = lib.literalExpression ''if config.services.selfReboot.watchdogKind == "itco" then "5min" else "10min"'';
      description = "Value for systemd.settings.Manager.RuntimeWatchdogSec when watchdogKind != \"none\".";
    };

    enableLockupPanic = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Enable kernel softlockup/hardlockup panic detection (softlockup_panic=1,
        nmi_watchdog=panic, watchdog_thresh=20, and matching sysctls). Keep
        false on cloud VMs so hypervisor pauses cannot cause spurious reboots.
      '';
    };

    extraRequiredServices = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "tailscaled.service" ];
      description = ''
        Additional systemd services (beyond sshd.service) that boot-stayed-up
        checks before allowing boot-complete.target to bless the generation.
      '';
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      # The panic (and optional lockup) settings are here and in the sysctls on
      # purpose: the parameters cover early boot, the sysctls take effect on a
      # switch. lib.mkAfter ensures panic=30 comes after upstream defaults such
      # as google-compute-config.nix's panic=1 on cloudbox.
      boot.kernelParams = lib.mkAfter (
        [
          "panic=30"
          "oops=panic"
          "boot.panic_on_fail"
          "systemd.crash_action=reboot"
        ]
        ++ lib.optionals cfg.enableLockupPanic [
          "softlockup_panic=1"
          "nmi_watchdog=panic"
          "watchdog_thresh=20"
        ]
      );

      boot.kernel.sysctl =
        {
          "kernel.panic" = lib.mkForce 30;
          "kernel.panic_on_oops" = 1;
        }
        // lib.optionalAttrs cfg.enableLockupPanic {
          # A CPU stuck in the kernel for 40 s (soft) or 20 s with interrupts off
          # (hard). The default of 10 halves both, which a driver can reach and recover
          # from. Do not go to 30 or more: the kernel's RCU stall reports, 63 s apart,
          # restart the soft lockup clock, so it would hardly ever fire (seen in a VM).
          "kernel.watchdog_thresh" = 20;
          "kernel.softlockup_panic" = 1;
          "kernel.hardlockup_panic" = 1;
        };

      # If /boot cannot be mounted, carry on without it instead of waiting for
      # someone at the console.
      systemd.enableEmergencyMode = false;

      # Without this, rebooting on failure is an endless loop when the default
      # generation is broken. A new generation gets 3 tries. A boot that reaches
      # boot-complete.target makes its entry permanent (systemd-bless-boot); an
      # entry out of tries is skipped for the newest one that is not.
      #
      # Three boots in a row cut short within 2 minutes also use up the tries of a
      # healthy generation. `bootctl list` shows it. To undo that, deploy a changed
      # generation, or pick the entry once (`bootctl set-oneshot`) and leave it up.
      boot.loader.systemd-boot.bootCounting.enable = true;

      # Upstream, boot-complete.target only means that sysinit.target was reached.
      # Ask for a boot that has stayed up for a while with the services needed to
      # log in. External network is not checked: an outage must not mark a good
      # generation bad. Failing this reboots nothing; it only leaves the entry's
      # tries used.
      systemd.services.boot-stayed-up = {
        description = "Check that this boot stays up";
        requiredBy = [ "boot-complete.target" ];
        before = [ "boot-complete.target" ];
        after = requiredServices;
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStartSec = "5min";
        };
        script = ''
          sleep 120
          # One call each: is-active succeeds if any of its arguments is active.
          ${lib.concatMapStringsSep "\n          " (svc: "${config.systemd.package}/bin/systemctl is-active ${lib.escapeShellArg svc}") requiredServices}
        '';
      };

      # Keep the last generation that really booted in the boot menu. These hosts
      # stay up for weeks and receive live switches, while GC / nightly cleanup
      # prunes older generations (potentially including the booted one), so the
      # menu could hold only generations that never booted. GC never drops the
      # current generation of a profile, and the boot loader installer adds the
      # generations of every profile in system-profiles at the next switch. This
      # one's generation numbers stay the lowest, so it is the last to be tried.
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

    (lib.mkIf (cfg.watchdogKind == "itco") {
      # PID 1 pings the chipset watchdog at half RuntimeWatchdogSec, so it has to
      # be stuck for at least half that interval before a reset. On gamebox
      # (5min), the chipset resets on the second expiry (up to 10min).
      systemd.settings.Manager.RuntimeWatchdogSec = cfg.runtimeWatchdogSec;
      # The board has a second watchdog, which would become /dev/watchdog0, the
      # one systemd uses. Keep to iTCO, the one that was tried here.
      boot.blacklistedKernelModules = [ "intel_oc_wdt" ];
    })

    (lib.mkIf (cfg.watchdogKind == "softdog") {
      # Cloud VMs lack a hardware watchdog. Load softdog with a long timeout
      # (10min default, pinged every 5min) so hypervisor live-migration pauses
      # cannot trip it while PID 1 / userspace hangs still trigger a reboot.
      # Honest limit: softdog cannot reset a total interrupts-off kernel freeze.
      boot.kernelModules = [ "softdog" ];
      systemd.settings.Manager.RuntimeWatchdogSec = cfg.runtimeWatchdogSec;
    })
  ]);
}
