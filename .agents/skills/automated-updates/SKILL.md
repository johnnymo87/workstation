---
name: automated-updates
description: How NixOS hosts (devbox, cloudbox, gamebox) automatically update stable `flake.lock` inputs (weekly) and self-packaged dependencies via GitHub Actions and apply the resulting flake-locked home-manager changes via a systemd timer. Use when debugging update failures or understanding the update flow.
---

# Automated Updates

The NixOS hosts (devbox, cloudbox, gamebox) keep dependencies up to date via GitHub Actions workflows and a `pull-workstation.timer` systemd user timer.

## What Gets Updated

### Stable `flake.lock` inputs (weekly, Mondays 12:00 UTC)

- **`nixpkgs`, `home-manager`, `nix-darwin`, `sops-nix`, `disko`** (excludes `devenv`, `honk`, `nixpkgs-unstable`)

Updated by `.github/workflows/update-flake-lock.yml` (`auto/update-flake-lock`). Opens/updates a PR with **auto-merge enabled** (`--auto --squash`) on green CI.
- Merging deploys the `home-manager` half to cloudbox and devbox within 4h via `pull-workstation.timer`, and to gamebox within 30 min of its next idle moment (no stream, game or CI job running; it skips Tue 07:00-10:00 UTC).
- System updates (`nixos-rebuild` / `darwin-switch`) remain **manual** (stage devbox first, then cloudbox in a quiet window; gamebox only when `gamebox-idle` exits 0).
- `aarch64-darwin` is not yet built by required CI; verify on the Mac if Darwin-sensitive packages moved.

### Local packages (daily)

- **beads**: Distributed issue tracker for AI workflows (human-merged, no auto-merge — `bd` upgrades can trigger cross-clone Dolt schema migrations per `migrating-beads-schema`)

Updated by `.github/workflows/update-packages.yml` using `nix-update`. Package definitions live in `pkgs/<name>/default.nix`. Other updaters (`update-gws.yml`, `update-bb.yml`, `update-goose.yml`, `update-opencode-patched.yml`, `update-claude-failover-proxy.yml`) also open PRs with auto-merge enabled.

## How It Works

```
┌─────────────────────────────────────────────────────────────┐
│ GitHub Actions                                              │
│                                                             │
│  Weekly flake.lock (Mondays 12:00 UTC):                     │
│    update-flake-lock.yml → nix flake update → PR → auto-merge│
│                                                             │
│  Local packages / tools (daily / 8-hourly):                 │
│    update-*.yml → PR → auto-merge (beads is human-merged)   │
│                                                             │
│  CI (ci.yml) runs nix flake check on each PR                │
│  ↓                                                          │
│  Checks pass → PR auto-merges to main                       │
└─────────────────────────────────────────────────────────────┘
                           ↓
┌─────────────────────────────────────────────────────────────┐
│ Devbox / Cloudbox / Gamebox (systemd timer; 4 h, gamebox 30 min when idle) │
│                                                             │
│  1. pull-workstation.timer triggers                         │
│  2. Fetches origin/main                                     │
│  3. If updates: git pull --ff-only                          │
│  4. Runs: home-manager switch (pinned to flake's HM)        │
│                                                             │
│  System updates (nixos-rebuild / darwin-switch) stay manual │
└─────────────────────────────────────────────────────────────┘
```

## Components

| Component | Location | Purpose |
|-----------|----------|---------|
| `ci.yml` | `.github/workflows/` | Runs `nix flake check` on PRs |
| `update-flake-lock.yml` | `.github/workflows/` | Updates stable `flake.lock` inputs weekly (auto-merge) |
| `update-packages.yml` | `.github/workflows/` | Updates local packages via `nix-update` (`beads` is human-merged) |
| `UPDATE_TOKEN` | GitHub Secrets | PAT for PR creation + CI triggers |
| `pull-workstation` | `~/.local/bin/` | Script to pull + apply home-manager |
| `pull-workstation.timer` | systemd user | Triggers every 4h + 10min after boot |
| `home-manager-auto-expire.timer` | systemd user | Cleans old generations daily |

## Adding a New Package

1. Create `pkgs/<name>/default.nix` with the derivation
2. Add to `localPkgsFor` in `flake.nix`
3. Reference as `localPkgs.<name>` in `home.base.nix`
4. Add `<name>` to the matrix in `.github/workflows/update-packages.yml`

## Checking Status

### GitHub Side

```bash
# Recent workflow runs
gh run list --workflow=update-packages.yml --limit=5

# Open update PRs
gh pr list --label automated

# CI status on a PR
gh pr checks <pr-number>
```

### Devbox Side

```bash
# Timer status
systemctl --user status pull-workstation.timer
systemctl --user status home-manager-auto-expire.timer

# When timers will next run
systemctl --user list-timers

# Recent pull-workstation runs
journalctl --user -u pull-workstation -n 50

# Recent auto-expire runs
journalctl --user -u home-manager-auto-expire -n 50
```

## Manual Trigger

### Trigger GitHub Update

```bash
gh workflow run update-packages.yml
# Or update a single package:
gh workflow run update-packages.yml -f package=beads
```

### Trigger Devbox Pull

```bash
~/.local/bin/pull-workstation
```

Or via systemd:

```bash
systemctl --user start pull-workstation
```

## Troubleshooting

### PR not being created

1. Check workflow ran: `gh run list --workflow=update-packages.yml --limit=1`
2. Check for errors: `gh run view <run-id> --log`
3. Verify `UPDATE_TOKEN` secret exists: `gh secret list`

### PR not auto-merging

1. Check CI passed: `gh pr checks <pr-number>`
2. Check auto-merge is enabled: `gh pr view <pr-number>`
3. Check branch protection: Settings → Branches → main

### Devbox not pulling updates

1. Check timer is active: `systemctl --user status pull-workstation.timer`
2. Check for dirty working tree: `git -C ~/projects/workstation status`
3. Check logs: `journalctl --user -u pull-workstation -n 50`
4. Manual test: `~/.local/bin/pull-workstation`

### "Working tree not clean" error

The pull script skips if tracked files have uncommitted or staged changes
(`git status --porcelain --untracked-files=no`). Untracked files alone do not
trigger this skip; if a non-ignored untracked file collides with an incoming
tracked path, `git pull --ff-only` fails loudly instead.

```bash
cd ~/projects/workstation
git status
# Preserve any WIP into a worktree or ~/wip-backups/ (never `git stash` in the shared root)
```

### SSH errors in pull-workstation

The script uses `BatchMode=yes` which fails if:
- SSH key missing: Check `~/.ssh/id_rsa_github` exists
- Host key missing: Run `ssh -T git@github.com` once manually

### Old generations piling up

Check auto-expire is running:

```bash
systemctl --user status home-manager-auto-expire.timer
journalctl --user -u home-manager-auto-expire -n 20
```

Manual cleanup:

```bash
home-manager expire-generations "-7 days"
nix-collect-garbage
```

## Configuration

### Update Frequency

**Local packages:** Edit `.github/workflows/update-packages.yml`:
```yaml
schedule:
  - cron: '0 6 * * *'  # Daily at 06:00 UTC
```

**Devbox timer:** Edit `users/dev/home.devbox.nix`:
```nix
Timer = {
  OnStartupSec = "10min";
  OnUnitInactiveSec = "4h";  # Change to desired interval
};
```

### Generation Retention

Edit `users/dev/home.devbox.nix`:
```nix
services.home-manager.autoExpire = {
  frequency = "daily";
  timestamp = "-7 days";  # Keep generations from last 7 days
};
```
