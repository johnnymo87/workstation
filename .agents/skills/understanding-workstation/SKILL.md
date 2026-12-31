---
name: understanding-workstation
description: This skill explains the workstation monorepo structure, how NixOS (devbox, cloudbox, gamebox) and nix-darwin (macOS) are organized with standalone home-manager, and how to navigate the configuration. Use this when onboarding or trying to understand how either platform is configured.
---

# Understanding Workstation Config

This repo manages four platforms with standalone home-manager:
- **NixOS devbox** — Hetzner ARM server (system: `aarch64-linux`)
- **NixOS cloudbox** — GCP ARM VM (system: `aarch64-linux`)
- **NixOS gamebox** — physical PC: game streaming, CI runners, dev host (system: `x86_64-linux`)
- **nix-darwin macOS** — MacBook Pro (system: `aarch64-darwin`)

All share the same home-manager base config. Platform differences are isolated in dedicated modules.

## Repository Structure

```
workstation/
├── flake.nix                 # Single flake: NixOS + nix-darwin + home-manager
├── flake.lock                # Pinned nixpkgs version
├── projects.nix              # Declarative project list (consumed by both platforms)
│
├── hosts/                    # System-level configurations
│   ├── devbox/               # NixOS system config
│   │   ├── configuration.nix # System packages, SSH, firewall, users
│   │   ├── hardware.nix      # Hetzner ARM-specific (boot, kernel)
│   │   └── disko.nix         # Disk partitioning
│   ├── cloudbox/, gamebox/   # NixOS system configs (GCP ARM; physical x86_64 PC)
│   └── Y0FMQX93RR-2/        # macOS nix-darwin config
│
├── users/                    # Home-manager configurations
│   └── dev/
│       ├── home.nix           # Entry point (imports all modules below)
│       ├── home.base.nix      # Shared: git, bash, tmux, neovim, packages
│       ├── home.devbox.nix    # Devbox-only: identity, sops secrets
│       ├── home.cloudbox.nix  # Cloudbox-only: identity, sops secrets, work tools
│       ├── home.gamebox.nix   # Gamebox-only: identity, honkd, teamclaude
│       ├── home.darwin.nix    # macOS-only: launchd, ensure-projects activation, dotfiles migration
│       ├── opencode-config.nix # OpenCode managed config
│       ├── opencode-skills.nix # OpenCode skills deployed to ~/.agents/skills/
│       ├── tmux.devbox.nix    # Devbox and gamebox tmux extras
│       ├── tmux.cloudbox.nix  # Cloudbox tmux extras
│       └── tmux.darwin.nix    # macOS tmux extras
│
├── assets/                   # Content deployed by home-manager
│   ├── opencode/             # OpenCode agents, skills, plugins, base config
│   └── nvim/                 # Neovim Lua config (lua/user/)
│
├── secrets/                  # sops-nix encrypted secrets
│
├── scripts/                  # Helper scripts
│
└── .agents/skills/           # THIS REPO's skills: how to understand/modify this config
```

## Key Concepts

### Standalone Home-Manager

Home-manager is NOT a NixOS module here. This means:

| Platform | System changes | User changes |
|----------|---------------|--------------|
| Devbox | `sudo nixos-rebuild switch --flake .#devbox` | `home-manager switch --flake .#dev` |
| Cloudbox | `sudo nixos-rebuild switch --flake .#cloudbox` | `home-manager switch --flake .#cloudbox` |
| Gamebox | `sudo nixos-rebuild switch --flake .#gamebox` | `home-manager switch --flake .#gamebox` |
| macOS | `darwin-switch` (sudo; Admin By Request window) | `home-switch` (no root) |

On every host, system and user are independent. On macOS that is load-bearing,
not just faster: the Mac has no local admin, so root exists only inside a
temporary Admin By Request window, and keeping home-manager standalone
(`homeConfigurations.Y0FMQX93RR-2`) is what lets dotfiles, skills, opencode
config and launchd agents deploy without one. Home-manager was a nix-darwin
module on the Mac until 2026-10-30; see
`docs/plans/2026-10-30-mac-standalone-home-manager.md` for the migration.

Consequences on the Mac:
- User packages live in `~/.nix-profile` (not `/etc/profiles/per-user/$USER`).
  Reference them via `config.home.profileDirectory`, never a hardcoded path.
- `homeConfigurations.Y0FMQX93RR-2` uses `darwinHomePkgs` (flake.nix), which
  must stay identical to the darwin system's pkgs (same overlays).

### Modular home.nix Structure

`home.nix` is just an import list:
```nix
imports = [
  ./home.base.nix        # Cross-platform (always applied)
  ./home.devbox.nix      # Guarded with lib.mkIf isDevbox
  ./home.cloudbox.nix    # Guarded with lib.mkIf isCloudbox
  ./home.gamebox.nix     # Guarded with lib.mkIf isGamebox
  ./home.darwin.nix      # Guarded with lib.mkIf isDarwin
  ./opencode-config.nix
  ./opencode-skills.nix
  ./tmux.devbox.nix
  ./tmux.cloudbox.nix
  ./tmux.darwin.nix
];
```

All modules are imported on all platforms. Platform-specific modules use guards like `lib.mkIf isDevbox` or `lib.mkIf isDarwin` at the top level, so they evaluate to `{}` on non-matching platforms.

### Platform Identity

| Property | Devbox | Cloudbox | Gamebox | macOS |
|----------|--------|----------|---------|-------|
| Username | `dev` | `dev` | `dev` | `jonathan.mohrbacher` |
| Home dir | `/home/dev` | `/home/dev` | `/home/dev` | `/Users/jonathan.mohrbacher` |
| Projects dir | `~/projects/` | `~/projects/` | `~/projects/` | `~/Code/` |
| System type | `aarch64-linux` | `aarch64-linux` | `x86_64-linux` | `aarch64-darwin` |

**CRITICAL**: Never hardcode paths like `/home/dev` or `/Users/jonathan.mohrbacher`. Always use `config.home.homeDirectory`.

### projects.nix — Declarative Project List

`projects.nix` is a simple attrset consumed by both platforms:
```nix
{
  my-project = { url = "git@github.com:org/repo.git"; };
}
```

How each platform uses it:

| Platform | Mechanism | Clone target | Trigger |
|----------|-----------|-------------|---------|
| Devbox | `~/.local/bin/ensure-projects` script + systemd service | `~/projects/` | Login (systemd) or manual script |
| Cloudbox | `~/.local/bin/ensure-projects` script + systemd service | `~/projects/` | Login (systemd) or manual script |
| Gamebox | `~/.local/bin/ensure-projects` script + systemd service | `~/projects/` | Login (systemd) or manual script |
| macOS | `home.activation.ensureProjects` in `home.darwin.nix` | `~/Code/` | `home-switch` |

### assets/ vs .agents/

- `assets/opencode/` — Skills, agents, plugins, base config deployed TO the user's home (skills to `~/.agents/skills/`, the rest to `~/.config/opencode/`)
- `.agents/skills/` — Skills for working WITH this repo (auto-discovered). `.opencode/` is gitignored: a skill written there loads but is never committed.

### pkgsFor Pattern

The flake defines `pkgsFor` once to prevent drift:

```nix
pkgsFor = system: import nixpkgs {
  inherit system;
  config.allowUnfree = true;
};
```

Both NixOS and home-manager use this, ensuring consistent packages.

### Local Packages and External Inputs

LLM tools are either self-packaged in `pkgs/` or come from flake inputs:

| Package | Source | Notes |
|---------|--------|-------|
| beads | `pkgs/beads/` | Distributed issue tracker, auto-updated daily via nix-update |
| opencode | inline in `home.base.nix` | Cached fork for aarch64, upstream for x86_64 |
| devenv | nixpkgs | Development environments (stable channel) |

Local packages are exposed as `packages.<system>.<name>` in `flake.nix` and passed to home-manager via `localPkgs`.

### Merge-on-Activate Pattern

OpenCode settings use a merge-on-activate strategy:

1. Nix generates a `*.managed.json` (read-only, in Nix store)
2. On `home-manager switch` (`home-switch` on macOS), an activation script merges managed → runtime
3. Managed keys win on conflict; runtime-only keys are preserved
4. This lets OpenCode write its own runtime state without clobbering

Files using this pattern:
- `~/.config/opencode/opencode.managed.json` → `~/.config/opencode/opencode.json`

OpenCode also caches resolved plugin packages under `~/.cache/opencode`. If plugin behavior does not match the version installed in `~/.config/opencode/node_modules`, inspect and clear `~/.cache/opencode` too. Verifying only the config directory can miss a stale runtime plugin copy.

### mkOutOfStoreSymlink — Out-of-Flake Paths

When `xdg.configFile.*.source` points to a path outside the flake (e.g., a cloned project), Nix pure evaluation fails:

```
access to absolute path '/Users' is forbidden in pure evaluation mode
```

**Solution**: Use `config.lib.file.mkOutOfStoreSymlink` — it defers path resolution to activation time:
```nix
xdg.configFile."opencode/plugins/opencode-pigeon.ts".source =
  config.lib.file.mkOutOfStoreSymlink (
    if isDarwin
    then "${config.home.homeDirectory}/Code/opencode-pigeon/src/index.ts"
    else "${config.home.homeDirectory}/projects/opencode-pigeon/src/index.ts"
  );
```

### Darwin Gradual Migration

On macOS, existing dotfiles may conflict with home-manager. The strategy is:

1. Disable conflicting HM programs with `lib.mkForce false`
2. Migrate one program at a time by removing the override
3. `home.activation.prepareForHM` removes stale symlinks before HM link-checking

Currently disabled on Darwin: `bash`, `ssh`, `neovim` (using existing dotfiles instead).

### Secrets

| Platform | Mechanism | Storage |
|----------|-----------|---------|
| Devbox | sops-nix (NixOS module) | `/run/secrets/<name>`, env vars in `.bashrc` |
| Cloudbox | sops-nix (NixOS module) | `/run/secrets/<name>`, env vars in `.bashrc` |
| Gamebox | sops-nix (NixOS module) | `/run/secrets/<name>` |
| macOS | macOS Keychain | `security find-generic-password -s <service> -w` |

## Common Tasks

| Task | Devbox | macOS |
|------|--------|-------|
| Apply system changes | `sudo nixos-rebuild switch --flake .#devbox` | `darwin-switch` (Admin By Request window) |
| Apply user changes | `home-manager switch --flake .#dev` | `home-switch` (no root) |
| Update nixpkgs | `nix flake update` | `nix flake update` |
| Check flake | `nix flake check` | `nix flake check` |
| Add a project | Edit `projects.nix`, push, apply | Edit `projects.nix`, push, apply |

## Files to Edit

| Want to change... | Edit this file |
|-------------------|----------------|
| System packages (devbox) | `hosts/devbox/configuration.nix` |
| System packages (macOS) | `hosts/Y0FMQX93RR-2/configuration.nix` |
| User packages (both) | `users/dev/home.base.nix` |
| Bash aliases (both) | `users/dev/home.base.nix` (programs.bash) |
| Git config (both) | `users/dev/home.base.nix` (programs.git) |
| Devbox systemd services | `users/dev/home.devbox.nix` |
| Cloudbox systemd services | `users/dev/home.cloudbox.nix` |
| Gamebox systemd services | `users/dev/home.gamebox.nix` (system units: `hosts/gamebox/`) |
| macOS launchd agents | `users/dev/home.darwin.nix` |
| macOS dotfiles migration | `users/dev/home.darwin.nix` (disabled programs) |
| Declared projects | `projects.nix` |
| OpenCode agent models | `users/dev/opencode-config.nix` (ohMyManaged) |
| OpenCode MCP servers | `users/dev/opencode-config.nix` (opencodeBase) |
| OpenCode plugins | `users/dev/opencode-config.nix` (xdg.configFile plugins) |
| OpenCode skills (deployed) | `assets/opencode/skills/` |
| OpenCode skills config | `users/dev/opencode-skills.nix` |
| Neovim config | `assets/nvim/lua/user/` |
| SSH settings | `users/dev/home.base.nix` (programs.ssh) |
| Flake inputs | `flake.nix` |
| Tmux config (shared) | `users/dev/home.base.nix` (programs.tmux) |
| Tmux config (devbox, gamebox) | `users/dev/tmux.devbox.nix` |
| Tmux config (cloudbox) | `users/dev/tmux.cloudbox.nix` |
| Tmux config (macOS) | `users/dev/tmux.darwin.nix` |
