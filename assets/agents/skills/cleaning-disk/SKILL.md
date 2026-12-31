---
name: cleaning-disk
description: Reclaim disk space on any NixOS host (devbox, cloudbox) or macOS. Covers Nix store/generations, Python caches (uv/pip), application caches (Playwright, datalab), and project-specific bloat. Use when disk space is low or for regular maintenance.
---

# Cleaning Disk

Systematic disk cleanup for NixOS hosts (devbox, cloudbox) and macOS workstations.

## Automated Cleanup (cloudbox only)

A nightly systemd timer (`disk-cleanup.timer`) runs at 3 AM on cloudbox and handles:
- Nix garbage collection (system + HM generations, keep latest 3)
- Merged/abandoned worktree removal (merged into main, or 28+ days old with no remote branch)
- Orphan Bazel output base cleanup (output bases whose workspace no longer exists)
- Safe cache removal (Cypress, coursier, pnpm, pip, Playwright, node-gyp, electron)
- Stale /tmp cleanup (nix-shell, pip, pyright dirs)
- Docker reclamation (leaked testcontainers, stale stopped containers, unreferenced images under disk pressure, and build cache — while protecting compose stacks, `lgtm-pin` containers, `DOCKER_PIN_FILES` digests, and all volumes)

**Check timer status:** `systemctl --user list-timers | grep disk-cleanup`
**View last run:** `journalctl --user -u disk-cleanup.service --since today`
**Manual trigger:** `systemctl --user start disk-cleanup.service`

## Automated Cleanup (devbox)

Devbox has no `disk-cleanup`. It has narrower timers instead (`users/dev/disk-cleanup.nix`, `users/dev/em-scratch-db-gc.nix`):

| Timer | What it removes |
|---|---|
| `em-worktree-sweep` (01:40) | eternal-machinery worktrees that are clean and not named or used by a session: 2 days idle once the PR merged, 14 days idle with no commit of their own. Rehearse: `EM_WORKTREE_SWEEP_DRY_RUN=1 ~/.local/bin/em-worktree-sweep` |
| `em-test-db-gc` (hourly) | `cartography_test<x>` databases on the test Postgres (5444) unused for 3 days. A dropped one comes back with `mix ecto.create` and `mix ecto.migrate`. Rehearse: `~/.local/bin/em-test-db-gc`. Keep one for good: `COMMENT ON DATABASE x IS 'em-scratch-db-gc: keep (why)'` |
| `em-scratch-db-gc` (hourly) | Scratch and worktree databases on the dev Postgres (5434) unused for 14 days |
| `venv-sweep` (02:15) | Idle worktrees' devenv Python venvs |
| `tmp-scratch-sweep` | Stale scratch directories in `/tmp` |

Each says what it kept and why in `journalctl --user -u <name>`.

The sections below cover what the timers do NOT handle, plus macOS manual cleanup.

## Quick Assessment

```bash
# Overall disk usage
df -h /

# Nix store (typically the largest consumer)
du -sh /nix/store

# Home directory breakdown
du -sh ~/* 2>/dev/null | sort -h
du -sh ~/.cache/* 2>/dev/null | sort -h
du -sh ~/.local/share/* 2>/dev/null | sort -h
```

## Emergency Cleanup (disk critically full)

Run these in order until you have enough space:

### 1. Nix garbage collection (typically 0.5-5 GB)

**macOS (no root needed):**
```bash
nix-collect-garbage -d
```

This runs as you and is usually all you need: it deletes your own old profile
generations (home-manager, `~/.nix-profile`) and frees every store path nothing
else roots. It cannot delete old **system** generations
(`/nix/var/nix/profiles/system-N-link` are root-owned GC roots), and those pin
everything they reference. nix-darwin's `nix.gc` daemon removes system
generations older than 30 days every Sunday (see "macOS: automatic GC" below),
so a manual root GC is rarely needed. When it is, it needs an **Admin By
Request** window (no local admin on the Mac):

```bash
sudo nix-collect-garbage --delete-older-than 7d   # inside an elevation window
```

Caution: that also deletes older system generations you may want to roll back
to (e.g. the pre-migration generation recorded in
`docs/plans/2026-10-30-mac-standalone-home-manager.md`). Check
`ls /nix/var/nix/profiles/` before shortening retention below 30 days.

**Devbox/Cloudbox (NixOS) -- clean both system and HM generations:**
```bash
# Keep only latest 3 generations
nix-env --delete-generations +3 \
  --profile ~/.local/state/nix/profiles/home-manager
sudo nix-env --delete-generations +3 \
  --profile /nix/var/nix/profiles/system
sudo nix-collect-garbage
```

### 2. Python package caches (often 5-10 GB combined)

```bash
# uv cache (often 3-7 GB) -- always safe
rm -rf ~/.cache/uv/*

# uv virtualenvs (often 3-6 GB) -- will rebuild on `direnv allow`
rm -rf ~/.local/share/uv/*

# pip cache -- always safe
rm -rf ~/.cache/pip/
```

### 3. Application-specific caches

```bash
# Playwright browsers (1-2 GB) -- re-downloads on demand
rm -rf ~/.cache/ms-playwright/

# datalab cache -- re-downloads on demand
rm -rf ~/.cache/datalab/*

# Elixir/Erlang mix cache
rm -rf ~/.cache/mix/*

# Node caches
rm -rf ~/.cache/node-gyp/
rm -rf ~/.cache/electron/
```

### 4. Project-specific caches

Check for TTS audio caches, build artifacts, or other project data:

```bash
# Look for large directories outside ~/projects
du -sh ~/* 2>/dev/null | sort -h

# Common project cache patterns
du -sh ~/.local/share/tts_joinery 2>/dev/null  # TTS audio cache
du -sh ~/.local/share/devenv 2>/dev/null       # devenv state
```

## macOS-Only Cleanup

### macOS: automatic GC (what already runs)

| Job | Runs as | Schedule | What it does |
|---|---|---|---|
| `org.nixos.nix-gc` (nix-darwin `nix.gc`) | root launchd daemon | Sunday 03:15 | `nix-collect-garbage --delete-older-than 30d`: root's profiles (`/nix/var/nix/profiles`, i.e. **system** generations) older than 30 days, then a store GC |
| `home-manager-auto-expire` (`home.darwin.nix`) | you, launchd agent | daily | expires home-manager generations older than 7 days, then `nix-collect-garbage --delete-older-than 7d` |

Do **not** enable `nix.optimise` or run `nix-store --optimise` on macOS: hard-linking store files into `/nix/store/.links/` (500k+ entries) causes `Security.framework` (`SecCode::identify` / `_CFBundleCreate`) to scan `.links` on exec/TCC checks, stalling Jamf Protect's EndpointSecurity client (`SIGKILL`) and `tccd`. If `.links` is ever populated (e.g. from an older generation), first run `darwin-switch` to remove `org.nixos.nix-optimise`, then clear `.links` as root while leaving an empty directory for Nix GC:

```bash
sudo mv /nix/store/.links /nix/store/.links.old \
  && sudo mkdir -m 755 /nix/store/.links \
  && sudo chown root:nixbld /nix/store/.links \
  && sudo rm -rf /nix/store/.links.old
```

The root daemon is installed by `darwin-switch` and fired by launchd; no
human sudo is involved when it runs, so it keeps working without local admin.
A Mac asleep at the scheduled time runs it at next wake. Check it without root:

```bash
ls /Library/LaunchDaemons/ | grep nix-gc
ls /nix/var/nix/profiles/ | grep -c '^system-'   # system generation count
```

### Bazel (if present)

```bash
# Bazel caches (always safe)
rm -rf ~/bazel-diskcache/*
rm -rf ~/bazel-cache/repository/*

# Old Bazel workspaces
du -sh /private/var/tmp/_bazel_${USER}/* 2>/dev/null | sort -h
```

### Language version managers (often 20-60 GB!)

```bash
# Check what's installed vs what's needed
du -sh ~/.rbenv/versions/* | sort -h
find ~/Code -name ".ruby-version" -exec cat {} \; 2>/dev/null | sort -u

du -sh ~/.nodenv/versions/* | sort -h
find ~/Code -name ".node-version" -exec cat {} \; 2>/dev/null | sort -u

# Remove old versions not needed by any project
```

### Package manager caches (always safe, ~5-10 GB)

```bash
npm cache clean --force 2>/dev/null
brew cleanup --prune=all 2>/dev/null
pip cache purge 2>/dev/null
rm -rf ~/.cache/uv/*
rm -rf ~/Library/Caches/Coursier/*
```

### Docker (if present)

**On cloudbox (hosts with `disk-cleanup.service`):** run the automated cleanup instead of raw prune commands:

```bash
systemctl --user start disk-cleanup.service
```

Note that `disk-cleanup.service` runs the full nightly cleanup (Nix GC, merged/abandoned worktrees, idle Bazel caches, package caches, then Docker — ~15–20 min, may cause cold builds for other sessions), and its Docker step prunes tagged unreferenced images only when root is `>= 70%` and the image was created `> 168h` ago.

Do **not** run unfiltered `docker container prune`, `docker image prune --all`, or `docker volume prune` by hand on cloudbox:
- `docker container prune --force` deletes `lgtm-pin=1` stopped containers (`lgtm-mono` port-test and rollback image pins) and stopped `com.docker.compose.project` containers (such as the `aigateway` dev Postgres stack), which exposes their pinned images to `image prune --all` and orphans anonymous DB volumes.
- `docker image prune --all --force` deletes locally-built pinned images whose `.image_digest` is listed in `DOCKER_PIN_FILES` (such as `depsworker.pin`) when no container is running between sweeps.
- `docker volume prune` (and `docker system prune --volumes`) deletes unreferenced database volumes; `disk-cleanup` deliberately never prunes volumes.

If BuildKit cache alone is the problem, pruning build cache is safe without triggering a full cleanup:

```bash
docker builder prune --all --force --filter until=72h
```

**On hosts without `disk-cleanup` (devbox, macOS):**

```bash
# Always safe: build cache and dangling (untagged) images
docker builder prune --all --force
docker image prune --force

# If still tight on space: check `docker ps -a` first, then prune non-compose
# containers and unreferenced images created over 7 days ago (`until` checks
# creation time, not last-used time)
docker container prune --force --filter until=168h --filter label!=com.docker.compose.project
docker image prune --all --force --filter until=168h --filter label!=com.docker.compose.project
```

Never run `docker volume prune` unless you have inspected `docker volume ls` and confirmed no volume holds data you need.

### Bazelisk Gatekeeper warning (macOS only)

Avoid deleting `~/Library/Caches/bazelisk/` and `/private/var/tmp/_bazel_${USER}/install/` unless necessary. If you do, Bazel may hang due to macOS Gatekeeper blocking the re-downloaded binary.

**Fix:** Enable Terminal as a Developer Tool:
```bash
sudo spctl developer-mode enable-terminal
# Then: System Settings -> Privacy & Security -> Developer Tools -> Enable Terminal
```

## Devbox/Cloudbox-Specific Notes

### Generation bloat from auto-updates

The `pull-workstation` timer runs every 4 hours and creates a new home-manager generation each time. The `home-manager-auto-expire` timer cleans generations older than 7 days daily, but rapid rebuilds can still accumulate 30+ generations in a week.

**Check generation count:**
```bash
nix-env --list-generations \
  --profile ~/.local/state/nix/profiles/home-manager | wc -l
sudo nix-env --list-generations \
  --profile /nix/var/nix/profiles/system | wc -l
```

### Disk filling can break SSH

If the disk fills above ~90%, a scheduled `nix-gc` run can cause enough I/O pressure to prevent socket-activated sshd from responding. Symptoms: `Connection timed out during banner exchange`. Fix: hard reset via `gcloud compute instances reset` (cloudbox) or Hetzner console (devbox).

Prevention: keep disk below 80%.

## Safety Guidelines

**Always safe to delete:**
- `~/.cache/uv/*`, `~/.cache/pip/`, `~/.cache/mix/*`
- `~/.cache/ms-playwright/`, `~/.cache/datalab/*`
- `~/.cache/node-gyp/`, `~/.cache/electron/`
- Old Nix generations (keep latest 3)
- TTS audio caches (`~/.local/share/tts_joinery/`)
- `~/.local/share/uv/*` (virtualenvs rebuild on demand)

**Check first:**
- `~/.local/share/goose/` -- session history, may want to keep
- Project directories outside `~/projects/`
- `~/.local/share/devenv/` -- may need `direnv allow` after deletion

**Never delete:**
- Project source code with uncommitted changes
- `/nix/store` directly (always use `nix-collect-garbage`)
- Sops keys or secrets

## Monthly Maintenance

```bash
# Check disk
df -h /

# Clean Python caches
rm -rf ~/.cache/uv/* ~/.cache/pip/

# Clean application caches
rm -rf ~/.cache/ms-playwright/ ~/.cache/datalab/*

# Clean old Nix generations (devbox/cloudbox). Routine cleanup keeps 5 for rollback
# headroom; the emergency path above keeps only 3.
nix-env --delete-generations +5 \
  --profile ~/.local/state/nix/profiles/home-manager
sudo nix-env --delete-generations +5 \
  --profile /nix/var/nix/profiles/system
sudo nix-collect-garbage

# Clean old Nix generations (macOS): usually nothing to do -- nix.gc and
# home-manager autoExpire already run. If the store is still large, as you:
nix-collect-garbage -d
# System generations need root, i.e. an Admin By Request window; rarely needed.
```
