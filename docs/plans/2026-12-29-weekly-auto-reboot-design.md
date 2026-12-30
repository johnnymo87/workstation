# Weekly Automatic System Switch & Reboot Design and Plan

- **Bead:** `workstation-aty9.10`
- **Date:** 2026-12-29
- **Status:** v3 — updated 2026-12-30 with operational lessons from the 2026-12-30 manual reboots (`workstation-aty9.9`, `workstation-gbreboot`); ready for SDD implementation.

## 1. Goal

`gamebox`, `devbox`, and `cloudbox` each take the latest `origin/main`, perform a NixOS system switch, and reboot unattended once a week after Monday's `flake.lock` update PR merges. Whatever was running before the reboot is picked up again afterwards (letting `goose-turn-resume` and systemd/Docker restart policies act first, then restarting only what is still missing — never nudging a session twice). A quiet success sends no message; Jonathan is alerted only if something fails, skips unexpectedly, or a machine does not come back.

## 2. Current State & Constraints

| Host | Arch / Infra | Bootloader | `canTouchEfiVariables` | Watchdog | Nightly Reset | Unattended HM? | Alerting |
|---|---|---|---|---|---|---|---|
| `gamebox` | x86_64 physical PC | systemd-boot 262.2 + `bootCounting` (#1272) | `true` | `iTCO_wdt` 5 min (`intel_oc_wdt` blacklisted) | None | No | None local (driven/watched by `devbox` over Tailscale SSH) |
| `devbox` | aarch64 Hetzner CAX | systemd-boot 262.2 (`✓ Boot counting`, `Loader*` runtime EFI vars present) | `false` | None (`/dev/watchdog*` absent; `softdog` module available) | 03:00 ET (`08:00Z` EST / `07:00Z` EDT) | Yes (`pull-workstation` ~4h) | Pigeon `:4731/alert` + `pigeon_slack_alarm_webhook` |
| `cloudbox` | aarch64 GCP C4a | systemd-boot 262.2 (`✓ Boot counting`, `Loader*` runtime EFI vars present) | `false` | None (`/dev/watchdog*` absent; `softdog` module available) | 03:00 ET (`08:00Z` EST / `07:00Z` EDT) | Yes (`pull-workstation` ~4h) | Pigeon `:4731/alert` + `pigeon_slack_alarm_webhook` |

Key constraints:
- **Monday update cadence:** `.github/workflows/update-flake-lock.yml` runs Mondays `12:00 UTC` (`07:00 EST` / `08:00 EDT`) and arms auto-merge (squash) on `auto/update-flake-lock`.
- **Nightly reset:** `nightly-restart-background.timer` runs daily at `03:00:00 America/New_York` (`08:00 UTC` EST / `07:00 UTC` EDT) on `cloudbox` and `devbox` (~2–4 min).
- **eternal-machinery curators (devbox):** UTC timers — journal `03:00Z` & `05:00Z` (up to 180 min -> clear by ~`08:00Z`), skill `09:30Z` (up to 230 min), persona Mondays `08:30Z`. On **Tuesdays, `08:15Z–09:15Z`** is curator-free year-round.
- **Podcast jobs (devbox):** `fp-digest` and `the-rundown` run Mon–Fri at `04:30 America/New_York` (`09:30Z` EST / `08:30Z` EDT). In EDT that coincides with `devbox`'s slot, so `devbox` waits (bounded) for active `fp-digest`, `the-rundown`, and `sync-sources` oneshots before disrupting anything; `Persistent=true` replays any trigger missed during the ~2-min reboot.
- **eternal-machinery live game stack (devbox):** Agreed with `eternal-machinery` coordinator (`gse_c82dc1cc-cd47-50fd-a5a2-7860b54abc20`, bead `eternal-machinery-m1pip`):
  - Contract: `/home/dev/projects/eternal-machinery/bin/host-reboot pre` (exit 0 = stack cleanly down, safe to reboot; non-zero = skip & alert with its 1-line reason) and `bin/host-reboot post` (wakes window runner once `goose-serve` + `pigeon-daemon` are up; alert if non-zero).
  - Run as user `dev` via `runuser -u dev -- env XDG_RUNTIME_DIR=/run/user/1000 systemd-run --user --wait --collect --unit=em-host-reboot-pre -p RuntimeMaxSec=20min -p MemoryMax=4G -p MemorySwapMax=0 --expand-environment=no ...` (using `RuntimeMaxSec`, NOT `TimeoutStartSec`, because `systemd-run` defaults to `Type=simple`).
  - **Unconditional `post` after every `pre`:** `pre` may have partially stopped the stack or put characters to sleep before refusing, so always call `bin/host-reboot post` after every `pre` regardless of exit code, timeout, or kill (`post` is idempotent and exits 0 if `pre` changed nothing):
    - `pre` exits 0 → proceed to switch/reboot; call `post` once `devbox` is healthy after reboot (or immediately if switch/health fails and we abort without rebooting).
    - `pre` exits non-zero, times out, or is killed → do NOT reboot, call `post` right away, and alert with `pre`'s reason line (plus alert if `post` exits non-zero).
  - **Until `eternal-machinery-m1pip` is merged and enabled:** `devbox` skips its weekly reboot with status `skipped_unwired`, alerts Jonathan **once** (non-week-scoped dedup key `devbox-skipped_unwired`, not repeated every week), and does **not** block `cloudbox`.
- **Network reachability:** `cloudbox` cannot SSH to `devbox` or `gamebox`. `devbox` can SSH to `gamebox` over Tailscale (passwordless sudo). Both `cloudbox` and `devbox` have `/run/secrets/github_api_token` with `repo` scope and 5,000 req/hr limit to read/write GitHub Actions repo variables on `johnnymo87/workstation`.

## 3. Schedule, Order, and Cross-Host Coordination

### 3.1 Weekly Day, Time (UTC), and Order

All weekly timers use `Persistent = false` (never reboot mid-day after downtime) and fire on **Tuesdays in UTC**:

| Phase / Slot | Time (UTC) | Winter (EST) | Summer (EDT) | Host | Driver | Role |
|---|---|---|---|---|---|---|
| Pre-pin | Tue `07:30 UTC` | 02:30 EST | 03:30 EDT | `devbox` | `devbox` local | Pin `origin/main` SHA in `WEEKLY_REBOOT_TARGET`; check `auto/update-flake-lock` PR |
| Pre-build | Tue `07:35 UTC` | 02:35 EST | 03:35 EDT | All 3 | `devbox` (`gamebox` + `devbox`), `cloudbox` | Build pinned SHA with GC root `/var/lib/weekly-reboot/target` (zero disruption) |
| Slot 1 | Tue `08:10 UTC` | 03:10 EST | 04:10 EDT | `gamebox` | `devbox` over SSH | Canary: switch + reboot + verify (same driver watches it) |
| Slot 2 | Tue `08:30 UTC` | 03:30 EST | 04:30 EDT | `devbox` | `devbox` local | Switch + reboot + verify (inside `08:15–09:15Z` curator-free window) |
| Slot 3 | Tue `09:05 UTC` | 04:05 EST | 05:05 EDT | `cloudbox` | `cloudbox` local | Gate on `gamebox` + `devbox`, watch `devbox` if `rebooting`, then switch + reboot + verify |
| Peer watch | Tue `09:35 UTC` | 04:35 EST | 05:35 EDT | `devbox` | `devbox` local | Watch `cloudbox` (and check 15-day staleness on all 3 hosts) |

Why this design:
1. **Single pinned commit (`WEEKLY_REBOOT_TARGET`):** All three hosts deploy the exact same `rev`, so `gamebox` is a true canary for `devbox` and `cloudbox`. Building `github:johnnymo87/workstation/<rev>#...` also avoids touching the dev-owned `~/projects/workstation` checkout as root.
2. **Pre-build before the slots:** Keeps reboot slots fast and predictable (only drain/`pre`, switch, health check, reboot, verify), eliminating build-time variance from peer deadlines.
3. **Order (`gamebox` -> `devbox` -> `cloudbox`):** Lowest blast radius first; `devbox` lands inside eternal-machinery's `08:15–09:15Z` curator-free window; `cloudbox` goes last while `devbox` is back up to watch it. All slots are after `03:00 ET` `nightly-restart-background` in both EST (`08:00Z`) and EDT (`07:00Z`).

### 3.2 Coordination via Per-Host GitHub Repo Variables

Variables on `johnnymo87/workstation` (one writer per variable, zero write-write races):
- `WEEKLY_REBOOT_TARGET` (written by `devbox` at `07:30Z`): `{"week": "2027-W01", "rev": "<40-char sha>", "ts": 1799000000}`
- `WEEKLY_REBOOT_GAMEBOX` (written by `devbox`)
- `WEEKLY_REBOOT_DEVBOX` (written by `devbox`)
- `WEEKLY_REBOOT_CLOUDBOX` (written by `cloudbox`)
- `WEEKLY_REBOOT_PAUSE`: `"1"` or `"true"` pauses all weekly reboots immediately (no rebuild needed).
- `WEEKLY_REBOOT_SKIP`: `"<ISO-week>"` (e.g. `2027-W01`) to skip all hosts that week, or comma-separated `"<ISO-week>:<host>"` (e.g. `2027-W01:devbox`) to skip specific hosts.

Per-host state JSON payload:
```json
{
  "week": "2027-W01",
  "host": "devbox",
  "status": "ok",
  "rev": "abc12345...",
  "prev_gen": "/nix/store/...",
  "target_gen": "/nix/store/...",
  "booted_gen": "/nix/store/...",
  "ts": 1799000000,
  "last_ok_ts": 1799000000,
  "reason": ""
}
```

State transitions:
- **First action in every slot:** write `status: "preparing"` (preserving `last_ok_ts` from prior state).
- **In-flight states:** `preparing` -> `switching` -> `rebooting`.
- **Terminal states (written on EVERY exit path):**
  - `ok`: post-reboot boot + health check passed (`booted == target`); updates `last_ok_ts = now`.
  - `noop`: `target_gen == /run/booted-system == /run/current-system` (no reboot needed); updates `last_ok_ts = now`.
  - `skipped_manual`: skipped via `WEEKLY_REBOOT_SKIP` or `WEEKLY_REBOOT_PAUSE`.
  - `skipped_unwired`: `devbox` skipped because `bin/host-reboot` is not enabled/installed yet.
  - `skipped_game_stack`: `devbox` skipped because `bin/host-reboot pre` exited non-zero (live window / curator refused shutdown). Alerts Jonathan, does **not** block `cloudbox`.
  - `skipped_gate`: aborted because a prior host was `failed` or stayed `preparing`/`switching` past the gate wait.
  - `failed`: build failed, pre-flight failed, switch rolled back, boot fell back to an older generation, or post-reboot health check failed. Blocks downstream hosts.

**One-machine-at-a-time gate & age-based deadman:**
- `devbox` proceeds only if `WEEKLY_REBOOT_GAMEBOX` has `week == current_week` and `status in ("ok", "noop", "skipped_manual")`. While `gamebox` is `preparing`/`switching`/`rebooting`, `devbox` polls every 30s (up to 20 min wait). If `gamebox` is `failed` or still in-flight after 20 min, `devbox` writes `skipped_gate` (and alerts if `gamebox` was stuck in `rebooting` > 15 min) and exits 0.
- `cloudbox` proceeds only if `WEEKLY_REBOOT_GAMEBOX` is in `("ok", "noop", "skipped_manual")` AND `WEEKLY_REBOOT_DEVBOX` is in `("ok", "noop", "skipped_manual", "skipped_unwired", "skipped_game_stack")`.
  - While `devbox` is `preparing` or `switching`, `cloudbox` polls every 30s up to 25 min; if still not clear, `cloudbox` writes `skipped_gate` (reason: `devbox_late`) and alerts ("devbox still preparing/switching; cloudbox skipped this week").
  - While `devbox` is `rebooting`, `cloudbox` judges liveness by **age of `rebooting.ts`**: polls every 30s until `now - rebooting.ts > 1800` (30 min). If still `rebooting` after 30 min, `cloudbox` writes `skipped_gate`, **alerts Jonathan** ("devbox did not return from weekly reboot" + Hetzner VNC / `hcloud server reset devbox` recovery commands), and does NOT reboot.
  - If `WEEKLY_REBOOT_DEVBOX` or `WEEKLY_REBOOT_GAMEBOX` is missing for the current week (e.g. `devbox` was already down before `07:30Z`), `cloudbox` writes `skipped_gate`, **alerts Jonathan**, and does NOT reboot.
- `devbox` runs `weekly-reboot-watch-cloudbox` at `09:35 UTC`:
  - Polls every 60s while `cloudbox` is `preparing`/`switching` (up to 40 min) or `rebooting` (until `now - rebooting.ts > 1800`, 30 min).
  - If `cloudbox` is stuck in `rebooting` > 30 min, or missing for the current week (when `gamebox` and `devbox` were green), `devbox` **alerts Jonathan** ("cloudbox did not return from weekly reboot" + GCP serial console / `gcloud compute instances reset cloudbox` recovery commands).
  - **Silent-never-updates check:** both `cloudbox` and `devbox` alert if any host's `last_ok_ts` is older than 15 days (catches forgotten `WEEKLY_REBOOT_PAUSE`, disabled timers, or endless skips), exempting a host whose latest status is `skipped_unwired` (already alerted once while awaiting `eternal-machinery-m1pip`).
- **Fail-closed on GitHub API outage:** if a host cannot read/write its repo variable, it does NOT reboot and alerts locally.

### 3.3 What Happens If Monday's `flake.lock` PR Has Not Merged

During the `07:30Z` pre-pin, `devbox` checks GitHub for an open PR on branch `auto/update-flake-lock`:
- **If still OPEN:** send **one** warning alert to Jonathan ("Monday's `auto/update-flake-lock` PR #N has not merged yet — weekly reboot is running against current `origin/main` without this week's nixpkgs bump; check CI"). Still proceed with `origin/main` so other merges land (or `noop` if `/run/booted-system` already matches).
- **If merged (normal case):** proceed quietly; no alert on success.

## 4. Failed-Boot Fallback (`modules/self-reboot.nix`)

Generalize `hosts/gamebox/self-reboot.nix` into `modules/self-reboot.nix`, imported by all three hosts (`gamebox`, `cloudbox`, `devbox`):

### 4.1 Shared Across All Three Hosts
- `boot.loader.systemd-boot.bootCounting.enable = true;` (3 tries: `+3.conf` -> `+2-1.conf` -> `+1-2.conf` -> `+0-3.conf`; `preferred <gen>` + `default nixos-*`).
  - Works with `canTouchEfiVariables = false` on `cloudbox` and `devbox`: `systemd-boot 262.2` reports `✓ Boot counting` and exposes volatile runtime `Loader*` EFI vars on both hosts; counters live in ESP filenames on `/boot`. Verified in QEMU VM with `canTouchEfiVariables = false` and `timeout = 0` (`cloudbox`).
- `boot.kernelParams` + `boot.kernel.sysctl`:
  - All hosts: `panic=30` (using `lib.mkAfter` on `cloudbox` to override `google-compute-config.nix`'s `panic=1`), `oops=panic`, `boot.panic_on_fail`, `systemd.crash_action=reboot`.
  - Physical `gamebox` only (`enableLockupPanic = true`): `softlockup_panic=1`, `nmi_watchdog=panic`, `watchdog_thresh=20`, plus matching sysctls. Deliberately **off** on cloud VMs (`cloudbox`, `devbox`) so a hypervisor pause cannot trigger a spurious panic reboot.
- `systemd.enableEmergencyMode = false;`
- `boot-stayed-up.service` (`requiredBy = [ "boot-complete.target" ]`, `before = [ "boot-complete.target" ]`, `restartIfChanged = false`): sleeps 120s, then checks host-specific local login services (`gamebox`: `sshd.service` + `tailscaled.service`; `cloudbox` & `devbox`: `sshd.service`). Never checks external network.
- `pin-booted-system.service` + `.timer`: pins `/nix/var/nix/profiles/system-profiles/last-booted` to `/run/booted-system` after `boot-stayed-up.service`. Critical because `cloudbox` `disk-cleanup` prunes to `--delete-generations +3` nightly and `devbox` `nix.gc` deletes >7d; `system-profiles/last-booted` is immune to both and gets its own `configurationLimit = 10` slot.

### 4.2 Watchdog Differences (Honest Limits)
- **`gamebox`:** Hardware `iTCO_wdt` (`intel_oc_wdt` blacklisted), `RuntimeWatchdogSec = "5min"` — covers total interrupts-off kernel freezes and PID 1 hangs (proven in VM in #1272).
- **`cloudbox` & `devbox`:** Neither GCP C4a nor Hetzner CAX exposes a hardware watchdog (`/dev/watchdog*` absent; `sbsa_gwdt` built-in but unbound). We load `softdog` (`boot.kernelModules = [ "softdog" ]`) with `RuntimeWatchdogSec = "10min"` (pinged every 5 min, expires only after 10 min without a PID 1 ping) so PID 1 / userspace hangs trigger a reboot while remaining immune to hypervisor live-migration pauses (seconds, which could trip a 20–40s kernel lockup detector but not a 10-minute watchdog). **Honest limit:** `softdog` is a kernel timer (`CLOCK_MONOTONIC` hrtimer) and cannot reset a total interrupts-off kernel freeze; that failure mode is caught by the cross-host peer deadman alert with out-of-band reset commands.

## 5. Per-Host Execution Flow (Plain Scripts + Systemd Units)

All critical-path logic lives in `pkgs/weekly-reboot/` (Python 3 stdlib, dependency-injected `Runner`), wrapped by `modules/weekly-reboot.nix` (`restartIfChanged = false; stopIfChanged = false;`).

### 5.1 Pre-Build Phase (`07:35 UTC`)
1. Check `WEEKLY_REBOOT_PAUSE` and `WEEKLY_REBOOT_SKIP`. If skipped, exit 0.
2. Read `WEEKLY_REBOOT_TARGET` (pin SHA for this week).
3. Pull `/var/lib/workstation-secrets` (`git pull --ff-only`, run as `dev`), recording `SECRETS_PREV`.
   - For `gamebox`: `devbox` fetches `cfp-shaper` asset locally (using `devbox`'s token — **never sending `GH_TOKEN` to `gamebox`**), copies the asset bytes over SSH, and runs `nix store add --mode flat` + GC root on `gamebox`; pushes `/var/lib/workstation-secrets/gamebox.yaml` if changed.
   - For `cloudbox` / `devbox`: run `cfp-prefetch --flake "github:johnnymo87/workstation/$REV"` as `dev`.
4. Build `github:johnnymo87/workstation/$REV#nixosConfigurations.$HOST.config.system.build.toplevel` with GC root `--out-link /var/lib/weekly-reboot/target` (for `gamebox`: evaluate on `devbox` with `--option always-allow-substitutes true`, `nix copy --derivation --to ssh://gamebox`, `nix-store -r --add-root /var/lib/weekly-reboot/target` on `gamebox`).
   - Check `/var/lib/weekly-reboot/bad-generations.json`: if `TARGET_GEN` is a known boot-fallback generation, record `failed` (reason: `known_bad_generation`), alert once, and stop.

### 5.2 Reboot Slot Execution (Ordered)
1. Write `status: "preparing"`. Check `PAUSE`/`SKIP` (if skipped, write `skipped_manual`, exit 0).
2. Check peer gate (§3.2). If blocked, write `skipped_gate` (and alert if peer stuck/missing), exit 0.
3. Check `TARGET_GEN` (from `/var/lib/weekly-reboot/target`, or build if pre-build didn't run). If `TARGET_GEN == /run/booted-system == /run/current-system`, remove GC root, write `noop`, exit 0 silently.
4. **Acquire concurrency locks** (held through the switch, on `cloudbox`/`devbox`):
   - `/tmp/reset-workspace.lock`
   - `/run/user/1000/pull-workstation.lock` (opened as `dev` or via `runuser -u dev` helper so permissions stay `dev`-owned)
   - `/var/lib/goose-cutover/run.lock`
   - Also abort with `failed` if `/var/lib/goose-cutover/state.json` has `phase` in `("prepared", "deploying")`, or root disk free < 15 GiB (`cloudbox`/`devbox`) / < 10 GiB (`gamebox`), or root checkout `~/projects/workstation` has unpushed commits / dirty `hm-deploy-rev`.
5. **Host-specific pre-switch prep:**
   - **`devbox`:**
     - If `bin/host-reboot` is not enabled/executable: write `skipped_unwired`, alert, exit 0.
     - Wait (bounded, up to 15 min) for active `fp-digest.service`, `the-rundown.service`, `sync-sources.service` to finish.
     - Run `bin/host-reboot pre` via `runuser -u dev -- env XDG_RUNTIME_DIR=/run/user/1000 systemd-run --user --wait --collect --unit=em-host-reboot-pre -p RuntimeMaxSec=20min -p MemoryMax=4G -p MemorySwapMax=0 --expand-environment=no`.
       - Any non-zero exit, timeout, or kill: call `bin/host-reboot post` right away (alert if `post` also exits non-zero), alert with `pre`'s reason line, and do NOT reboot (plain non-zero writes `skipped_game_stack` and exits 0 so `cloudbox` is not blocked; timeout/kill writes `failed` and exits 1).
   - **`cloudbox`:**
     - Pre-drain `lgtm-mono.service` (`systemctl stop --no-block lgtm-mono.service`, poll up to 15 min). If still active after 15 min: `systemctl start --no-block lgtm-mono.service`, write `failed`, alert, exit 1.
     - Once inactive: **`systemctl mask --runtime lgtm-mono.service`** so `switch-to-configuration` and `systemctl start docker.service` CANNOT restart it mid-switch (runtime mask lives in `/run` and clears automatically on reboot; every abort/rollback path runs `systemctl unmask --runtime lgtm-mono.service && systemctl start --no-block lgtm-mono.service`).
6. **Record baseline failed units** (`systemctl --failed --plain --no-legend`) and **write `status: "switching"`**.
7. **Switch + 90s immediate health check + auto-rollback:**
   - Activate: `nix-env -p /nix/var/nix/profiles/system --set "$TARGET_GEN"` + `"$TARGET_GEN/bin/switch-to-configuration" switch` (note: exit 4 means a unit failed; verify critical units below).
   - Poll up to 90s for critical units:
     - `cloudbox`: `http://127.0.0.1:8789/stats` (200), `127.0.0.1:3456` listening, `docker info` ok (start `docker.service` if socket-only), `lgtm-mono.service` still inactive.
     - `devbox`: `127.0.0.1:3457` listening, `127.0.0.1:3456` listening, `docker info` ok (start `docker.service` if inactive).
     - `gamebox`: `sshd.service` active, `tailscaled.service` active, `/boot/loader/loader.conf` has `preferred` + `default nixos-*`, new `+3` entry and `[last-booted]` entry present.
   - **On switch failure (rc not 0) or critical health failure:**
     - Roll back: `nix-env -p /nix/var/nix/profiles/system --set "$PREV_GEN"` + `"$PREV_GEN/bin/switch-to-configuration" switch`.
     - `cloudbox`: `systemctl unmask --runtime lgtm-mono.service && systemctl start --no-block lgtm-mono.service`.
     - `devbox`: call `bin/host-reboot post` because `pre` succeeded.
     - Remove GC root `/var/lib/weekly-reboot/target`, write `status: "failed", reason: "switch_rolled_back"`, alert, **DO NOT REBOOT**, exit 1.
8. **Final pre-reboot inventory & session snapshot (immediately before reboot):**
   - Save `/var/lib/weekly-reboot/inventory-<week>.json`:
     - Running Docker containers (`docker ps --format '{{.Names}}'`, excluding `lgtm-mono` which is managed by its systemd unit).
     - Active `Runner.Worker` + in-progress GitHub Actions run IDs (`johnnymo87/eternal-machinery` and active `pci-*` repos).
     - On `gamebox`: also `who`, `ps` of `dev`/`gamer`, running user units, active Moonlight streams (`/proc/net/udp` AND `/proc/net/udp6` port `:BB7E`, matching `hosts/gamebox/em-ci-pause.sh`).
   - On `cloudbox`/`devbox`: run `turn-cut-notice snapshot-goose --out /var/lib/weekly-reboot/goose-snap-<week>.json` **as user `dev`** (immediately before reboot so no session that finished during drain/`pre` is falsely recorded!).
   - Persist `/var/lib/weekly-reboot/pending.json` with `week`, `target_gen`, `prev_gen`, `reboot_ts`, `boot_id` (`/proc/sys/kernel/random/boot_id`), `inventory_path`, `goose_snap_path`, `baseline_failed`, `pre_hook_ran`.
   - Remove GC root `/var/lib/weekly-reboot/target` (profile now pins it).
   - Write `status: "rebooting"`.
   - Trigger `systemd-run --no-block bash -c 'sleep 3 && systemctl reboot'`.

### 5.3 Post-Boot Verification & Reconcile (`weekly-reboot-verify.service`)
Runs at boot (`WantedBy=multi-user.target`, `ConditionPathExists=/var/lib/weekly-reboot/pending.json`, `After=network-online.target`; for `gamebox`, `devbox`'s driver polls SSH up to 15 min):
1. Retry any undelivered alerts in `/var/lib/weekly-reboot/undelivered-alerts/`.
2. Check `boot_id`: if `current_boot_id == pending.boot_id` or `pending.week` is stale (> 24h old), remove `pending.json`, alert ("stale pending.json found without reboot"), exit 1.
3. **Booted-generation check:** compare `readlink -f /run/booted-system` against `pending.target_gen`.
   - If they differ (boot counting fell back!):
     - Set system profile back to `/run/booted-system` (`nix-env -p /nix/var/nix/profiles/system --set "$(readlink -f /run/booted-system)"`) and add `pending.target_gen` to `/var/lib/weekly-reboot/bad-generations.json` so next Tuesday does NOT reboot-loop into it.
     - On `devbox`: once `goose-serve` + `pigeon-daemon` are active, still call `bin/host-reboot post` so the game stack is not stranded.
     - Remove `pending.json`, write `status: "failed", reason: "boot_fallback"`, alert Jonathan, exit 1.
4. **Post-boot health checks** (poll up to 3 min):
   - No *new* failed system/user units relative to `baseline_failed`.
   - Host-specific critical checks:
     - `cloudbox`: `claude-failover-proxy` (`:8789/stats` 200), `teamclaude` (`:3456`), `docker.service`, `lgtm-mono.service`, `aigateway` (`:8080/actuator/health` UP), `grafana` (`:3000/api/health` 200), `goose-serve`, `pigeon-daemon`, `container@em-ci-1..4`, `container@pci-{cfp,eap,eap2}`.
     - `devbox`: `cfp-shaper` (`:3457`), `teamclaude` (`:3456`), `docker.service` + `coffee-journal-selfhost-{app,db}-1`, `goose-serve`, `pigeon-daemon`, `em-ci-failover.timer`, `em-ci-pending-restart.timer`, `container@em-ci-1..3`.
     - `gamebox` (verified by `devbox` over SSH, including 3-min check for `systemd-bless-boot` + `last-booted`): `sshd`, `tailscaled`, `NetworkManager`, `display-manager`, `container@em-ci-1..3`, `nvidia-smi`, `plasmashell`, `kwin_wayland`, `gamer`'s `sunshine` user unit, `RuntimeWatchdogUSec=5min`, `systemd-bless-boot` active, `last-booted == /run/booted-system`.
5. **Reconcile & nudge (single-sender, never twice):**
   - **Docker:** verify expected persistent containers are running (`cloudbox`: `dev-gateway-1`, `dev-redis-1`, `dev-postgres-1`, plus `lgtm-mono` via systemd; `devbox`: `coffee-journal-selfhost-app-1`, `coffee-journal-selfhost-db-1`) and start any of those that were running before reboot and are still stopped after 60s. Do **not** blindly `docker start` arbitrary ephemeral test/run containers (`lgtm-bench-test-*`, `dw-run-*`) seen in `docker ps` before reboot (lesson from 2026-12-30 `workstation-aty9.9`).
   - **CI jobs:** for each recorded `run_id`, query GitHub Actions; ONLY if `status == "completed"` and `conclusion in ("failure", "cancelled")`, call `gh run rerun <id> --repo <repo> --failed` (or full rerun if `cancelled`).
   - **`devbox` game stack:** once `goose-serve` and `pigeon-daemon` are active, call `bin/host-reboot post` as `dev` via `systemd-run --user` (memory-capped); alert if non-zero.
   - **Goose sessions (single sender):** run `turn-cut-notice merge-snapshot --snapshot "$GOOSE_SNAP" --at "$REBOOT_TS"` **as user `dev`**, which acquires `_StateLock` on `~/.local/state/goose-turn-resume/state.json` and merges the pre-reboot running sessions into `pending` (skipping stall-watch coordinators and any session with `sent >= at`). `goose-turn-resume.timer` then handles all dedup, pacing (max 8/pass), and loop-guarding — zero chance of double-nudging or root-owned lock files!
6. Remove `pending.json`, write `status: "ok"` (or `status: "failed"` + alert if any health check / `post` hook failed). Quiet success sends NO alert.

## 6. Alerting Resilience

`weekly-reboot` implements its own `alert(host, week, reason, text)` helper (not relying on `opencode-drift-alert`'s `exit 0` invariant):
1. Deduplicates locally in `/var/lib/weekly-reboot/alerts/<key>` where `<key>` is `<week>-<host>-<reason>` for per-week failures (each distinct failure alerts once per week) and `<host>-skipped_unwired` (non-week-scoped) for `devbox`'s `skipped_unwired` state so it alerts once when first encountered rather than every week.
2. Primary: HTTP POST directly to `http://127.0.0.1:4731/alert` with Bearer token from `/run/secrets/pigeon_daemon_auth_token`, requiring HTTP 2xx.
3. Fallback: if `:4731/alert` fails (connection refused, timeout, 401/5xx), HTTP POST directly to `/run/secrets/pigeon_slack_alarm_webhook` requiring HTTP 2xx.
4. If both fail: write payload to `/var/lib/weekly-reboot/undelivered-alerts/` (retried on next run/boot) and return non-zero so the unit stays failed.
5. If the entire host is down: the peer host's watcher alerts via the peer's own `alert()`.

## 7. Skip / Disable Controls & Runbook (`docs/runbooks/weekly-reboot.md`)

`weekly-reboot-ctl` (installed on `cloudbox` and `devbox`):
- `weekly-reboot-ctl status` — shows all 3 hosts' `WEEKLY_REBOOT_*` variables, `TARGET`, `SKIP`, `PAUSE`, and next timer runs.
- `weekly-reboot-ctl skip [all|gamebox|devbox|cloudbox]` — sets `WEEKLY_REBOOT_SKIP` for the next upcoming Tuesday's ISO week (if run after Tuesday's window, targets *next* week).
- `weekly-reboot-ctl pause` / `resume` — toggles `WEEKLY_REBOOT_PAUSE=1` (immediate global off switch, no rebuild needed).
- Declarative disable: `services.weeklyReboot.enable = false;` in `hosts/<host>/configuration.nix`.
- Dry-run mode: `weekly-reboot --dry-run` exercises pre-flight, GitHub variable read/write (to a dry-run test or status check), pre-build, and inventory capture without switching or rebooting.

## 8. Implementation Plan (SDD Tasks)

Execute after reading the 2026-12-30 manual reboot reports in `workstation-aty9.9` and `workstation-gbreboot` and folding in any operational lessons:

1. **Task 1 — `modules/self-reboot.nix` + VM proof**
   - Generalize `hosts/gamebox/self-reboot.nix` into `modules/self-reboot.nix` (`watchdogKind = "itco" | "softdog"`, `enableLockupPanic`, `extraRequiredServices`).
   - Wire into `hosts/gamebox/`, `hosts/cloudbox/`, `hosts/devbox/` (replace `hosts/gamebox/self-reboot.nix`).
   - VM test: prove `bootCounting` + `canTouchEfiVariables = false` + `timeout = 0` + `pin-booted-system` + `softdog` in QEMU (normal boot blesses; broken initrd panics 3x and falls back to `[last-booted]`).
2. **Task 2 — `pkgs/turn-cut-notice/` (`merge-snapshot` subcommand)**
   - Add `merge-snapshot --snapshot FILE --at EPOCH` to `turn_cut_notice.py` (under `_StateLock`, merging into `state.json` `pending` with dedup against `sent >= at`), plus unit tests (including >8 cut sessions pacing) and update pinned test count in `flake.nix`.
3. **Task 3 — `pkgs/weekly-reboot/` (Orchestrator + `weekly-reboot-ctl` + unit tests)**
   - Implement `weekly_reboot.py` with dependency-injected `Runner`: pre-pin, pre-build (with GC root), state machine, peer gates + age-based deadman + 15-day staleness guard, `lgtm-mono` drain + `--runtime` mask/unmask, `devbox` `bin/host-reboot pre|post` with `RuntimeMaxSec`, `gamebox` SSH driver (local `cfp-shaper` fetch without sending `GH_TOKEN`), switch + baseline-delta health check + auto-rollback, `pending.json` with `boot_id` + `bad-generations.json` on `boot_fallback`, direct pigeon + Slack webhook alert fallback + undelivered retry, `--dry-run`, `weekly-reboot-ctl`.
   - Unit tests (pinned in `flake.nix`) covering all blocking & failure cases: `lgtm-mono` stays masked through switch, alert fallback with pigeon down & 401, hung `pre` calls `post`, GC root preserved between build & switch, slow-but-healthy peer (`preparing`/`switching` vs `rebooting` > 30m), repeated bad target refused, `boot_fallback` resets profile, `goose-turn-resume` merge dedup, `flake.lock` PR open warning, `noop`, `SKIP`/`PAUSE`, GitHub API down (fail closed).
4. **Task 4 — `modules/weekly-reboot.nix` + host wiring (timers DISABLED initially) + `docs/runbooks/weekly-reboot.md`**
   - Systemd units (`restartIfChanged = false; stopIfChanged = false;`, `Persistent = false` on all timers) gated on `services.weeklyReboot.timersEnable` (default `false` in PR 1).
   - Wire into `hosts/cloudbox/`, `hosts/devbox/`, `hosts/gamebox/`. Add NixOS wiring assertions in `flake.nix`. Write `docs/runbooks/weekly-reboot.md`.
5. **Task 5 — Pre-PR adversarial review, PR #1 (timers disabled), deploy & dry-run on all 3 hosts**
   - `nix flake check --keep-going --option always-allow-substitutes true`.
   - Merge & deploy to `cloudbox`, `devbox`, `gamebox`; run `--dry-run` on each (proving cloudbox GitHub variable write, `gamebox` SSH driver, `devbox` `skipped_unwired` alert path).
6. **Task 6 — PR #2: Enable timers (`timersEnable = true`) and deploy**
   - No extra reboot just for testing: the first real reboot is the first weekly Tuesday run.
   - Verify `systemctl list-timers` on `cloudbox` and `devbox`; report live date of first run and untested limits to coordinator.
