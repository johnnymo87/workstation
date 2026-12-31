# Weekly Automatic Switch & Reboot Runbook

Operations guide for `modules/weekly-reboot.nix` and `pkgs/weekly-reboot/`
(bead `workstation-aty9.10`, design:
[docs/plans/2026-12-29-weekly-auto-reboot-design.md](../plans/2026-12-29-weekly-auto-reboot-design.md)).

## Weekly Schedule & Order

All weekly timers run on **Tuesdays (UTC)** with `Persistent = false` so a host
never reboots mid-day after downtime. Every host builds and switches to the
same pinned `origin/main` commit stored in the `WEEKLY_REBOOT_TARGET` GitHub
Actions repo variable on `johnnymo87/workstation`.

| Phase / Slot | Time (UTC) | Winter (EST) | Summer (EDT) | Host | Driver | Systemd unit |
|---|---|---|---|---|---|---|
| Pre-pin | Tue `07:30 UTC` | 02:30 EST | 03:30 EDT | `devbox` | `devbox` local | `weekly-reboot-prepin.timer` |
| Pre-build (`gamebox`) | Tue `07:35 UTC` | 02:35 EST | 03:35 EDT | `gamebox` | `devbox` over SSH | `weekly-reboot-prebuild-gamebox.timer` |
| Pre-build (`devbox`) | Tue `07:35 UTC` | 02:35 EST | 03:35 EDT | `devbox` | `devbox` local | `weekly-reboot-prebuild-devbox.timer` |
| Pre-build (`cloudbox`) | Tue `07:35 UTC` | 02:35 EST | 03:35 EDT | `cloudbox` | `cloudbox` local | `weekly-reboot-prebuild.timer` |
| Slot 1 | Tue `08:10 UTC` | 03:10 EST | 04:10 EDT | `gamebox` | `devbox` over SSH | `weekly-reboot-gamebox.timer` |
| Slot 2 | Tue `08:30 UTC` | 03:30 EST | 04:30 EDT | `devbox` | `devbox` local | `weekly-reboot.timer` |
| Slot 3 | Tue `09:05 UTC` | 04:05 EST | 05:05 EDT | `cloudbox` | `cloudbox` local | `weekly-reboot.timer` |
| Peer watch | Tue `09:35 UTC` | 04:35 EST | 05:35 EDT | `devbox` | `devbox` local | `weekly-reboot-watch-cloudbox.timer` |

Post-boot verification (`weekly-reboot-verify.service`) runs automatically at
boot on `cloudbox` and `devbox` whenever `/var/lib/weekly-reboot/pending.json`
exists. `gamebox` is verified remotely by `devbox` over Tailscale SSH.

`weekly-reboot` and `weekly-reboot-ctl` are installed on `cloudbox` and
`devbox`. `gamebox` is driven over SSH as `dev` (using `devbox`'s
`~/.ssh/id_mldsa44_ed25519_gamebox` key; `GH_TOKEN` is never forwarded to
`gamebox`). Because `gamebox` has no `pull-workstation` or `goose-cutover`,
its weekly run also best-effort pre-builds and activates
`homeConfigurations.gamebox` (HM failures warn without cancelling the system
reboot), checks `goose-link status` right before reboot (skipping if already
synced or if a human rolled back off `pinned`, otherwise backing up
`sessions.db` with `sqlite3 .backup` and running `sudo goose-link pinned`),
snapshots live goose turns via `turn-cut-notice snapshot-goose` before reboot,
verifies agent health (`cfp-shaper`, `goose-serve`, `pigeon-daemon`, `dev`'s
`honkd` and `teamclaude`, and failed `dev` user units; switch health checks
only active-to-inactive regressions while post-boot enforces the full list),
and hands the snapshot to `goose-turn-resume` via `turn-cut-notice
merge-snapshot`.

## Check Status

```bash
weekly-reboot-ctl status
```

Shows `WEEKLY_REBOOT_TARGET`, `WEEKLY_REBOOT_PAUSE`, `WEEKLY_REBOOT_SKIP`, the
three per-host state variables (`WEEKLY_REBOOT_GAMEBOX`,
`WEEKLY_REBOOT_DEVBOX`, `WEEKLY_REBOOT_CLOUDBOX`), and local systemd timers.

To inspect recent runs on a host:

```bash
journalctl -u 'weekly-reboot*' --since '7 days ago'
```

## Skip a Single Week

Targets the next upcoming Tuesday's ISO week (or the following week if run
after Tuesday's window):

```bash
weekly-reboot-ctl skip            # skip all three hosts (same as `skip all`)
weekly-reboot-ctl skip gamebox    # skip only gamebox
weekly-reboot-ctl skip devbox     # skip only devbox
weekly-reboot-ctl skip cloudbox   # skip only cloudbox
```

A skipped host records `status: "skipped_manual"` and does not block downstream
hosts.

## Pause / Resume Immediately (No Rebuild)

Global kill switch via the `WEEKLY_REBOOT_PAUSE` GitHub repo variable:

```bash
weekly-reboot-ctl pause     # sets WEEKLY_REBOOT_PAUSE=1 immediately
weekly-reboot-ctl resume    # clears WEEKLY_REBOOT_PAUSE
```

Note: both `cloudbox` and `devbox` alert if a host's `last_ok_ts` is older than
15 days (except `devbox` while its status is `skipped_unwired`), so a forgotten
pause will surface loudly.

## Permanently Disable Declaratively

In `hosts/<host>/configuration.nix`:

```nix
services.weeklyReboot.enable = false;
```

Or keep the module installed while disabling only the weekly timers:

```nix
services.weeklyReboot.timersEnable = false;
```

Rebuild and switch the host with `sudo nixos-rebuild switch --flake .#<host>`.

## Dry Run

Exercises pre-flight checks, peer gates, inventory capture, and GitHub state
reads without switching generations, masking services, or rebooting:

```bash
sudo weekly-reboot run --host cloudbox --dry-run
sudo weekly-reboot run --host devbox --dry-run
sudo weekly-reboot run --host gamebox --dry-run
```

Add `--em-hook-enabled` on `devbox` once `bin/host-reboot` is deployed to test
with the hook check enabled.

## Known-Bad Generations & Undelivered Alerts

When boot counting falls back to an older generation after a reboot, `verify`
resets `/nix/var/nix/profiles/system` back to `/run/booted-system` and records
the failed target store path in `/var/lib/weekly-reboot/bad-generations.json`
so subsequent weeks do not reboot-loop into it.

Once the underlying regression is fixed (or to retry a generation manually),
inspect and clear entries from that file:

```bash
sudo cat /var/lib/weekly-reboot/bad-generations.json
sudo rm /var/lib/weekly-reboot/bad-generations.json   # or edit out the specific store path
```

Alerts try Pigeon (`http://127.0.0.1:4731/alert`) first, then fall back to the
Slack webhook (`/run/secrets/pigeon_slack_alarm_webhook`). If both fail,
payloads are queued under `/var/lib/weekly-reboot/undelivered-alerts/` and
retried automatically on the next run or boot. To inspect or clear stale
undelivered alerts:

```bash
sudo ls -la /var/lib/weekly-reboot/undelivered-alerts/
sudo rm /var/lib/weekly-reboot/undelivered-alerts/<file>
```

Per-key alert deduplication markers live in `/var/lib/weekly-reboot/alerts/`.
Deleting a marker allows that alert key to fire again.

## Out-of-Band Recovery

- **`cloudbox` (GCP C4a):**
  - Check serial console in GCP Console (or `gcloud compute instances get-serial-port-output cloudbox`).
  - Reset instance: `gcloud compute instances reset cloudbox`.
  - Honest limit: `softdog` (`RuntimeWatchdogSec = 10min`) covers PID 1 / userspace hangs, not a total interrupts-off kernel freeze.
- **`devbox` (Hetzner CAX):**
  - Check Hetzner VNC console in the Hetzner Cloud Console.
  - Reset server: `hcloud server reset devbox`.
  - Honest limit: same `softdog` limit as `cloudbox`.
- **`gamebox` (physical x86_64 PC):**
  - `iTCO_wdt` (`RuntimeWatchdogSec = 5min`) resets the machine on total kernel freezes or PID 1 hangs (two expiries, up to ~10 min).
  - Boot counting (`+3` tries) falls back to the newest healthy generation, at worst `[last-booted]`.
  - If unreachable past 15 min, inspect the physical console or power-cycle `gamebox`.

## Enabling `devbox` After `eternal-machinery-m1pip` Merges

Until `/home/dev/projects/eternal-machinery/bin/host-reboot` exists and is
enabled, `devbox` writes `status: "skipped_unwired"`, alerts Jonathan once
(non-week-scoped dedup key `devbox-skipped_unwired`), and does not block
`cloudbox`.

Once `eternal-machinery-m1pip` is merged and deployed to `devbox`:

1. Confirm `/home/dev/projects/eternal-machinery/bin/host-reboot` is executable.
2. In `hosts/devbox/configuration.nix`, set:
   ```nix
   services.weeklyReboot = {
     enable = true;
     timersEnable = true;   # once weekly timers are enabled fleet-wide
     role = "devbox";
     emHookEnabled = true;
   };
   ```
3. Rebuild `devbox` (`sudo nixos-rebuild switch --flake .#devbox`).
4. On the next run, `weekly-reboot.service` passes `--em-hook-enabled`, waits
   bounded for active podcast jobs, calls `bin/host-reboot pre` before
   switching, and unconditionally calls `bin/host-reboot post` afterwards
   (whether `pre` succeeded, failed, timed out, or the switch rolled back).
