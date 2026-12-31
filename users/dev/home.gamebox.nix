# gamebox-specific home-manager configuration (bead workstation-qay9.1).
#
# gamebox is the physical x86_64 PC (hosts/gamebox): Sunshine streaming for
# the `gamer` user, em-ci runners, and now a dev host for `dev`. This file
# gives `dev` an identity and the host guard; the shared tooling comes from
# home.base.nix, and the goose CLI, its roles, skills and AGENTS.md from the
# modules that list isGamebox (goose-config.nix, goose-roles.nix) or are
# ungated (agent-skills.nix, agents-instructions.nix).
#
# NOT here, on purpose: devbox's and cloudbox's jobs (all em-*, tec-codex,
# gift-scout, reading-archive, quota telemetry, codex-lb, ...), which stay
# gated on isDevbox/isCloudbox. goose-serve and pigeon-daemon are system units
# (hosts/gamebox/agent-host.nix); honkd and pull-workstation are below, and the
# canary, turn-resume and goose-agent.slice come from goose-agent.nix.
#
# pull-workstation differs from devbox's on purpose: gamebox is also the
# streaming PC and the main CI pool, so it updates only while idle (the
# gamebox-idle gate, pkgs/gamebox-idle) and every 30 min instead of every 4 h.
#
# Model access: TeamClaude runs as a user service on 127.0.0.1:3456 (seeded via
# `teamclaude login` + `teamclaude probe 90`, then
# `systemctl --user enable --now teamclaude`). `cfp-shaper` runs as a NixOS
# system service on 127.0.0.1:3457 (hosts/gamebox/configuration.nix). The goose
# CLI routes Anthropic requests through 127.0.0.1:3457 -> TeamClaude, while
# `claude` (Claude Code) remains signed in with one account's own login
# (`ANTHROPIC_API_KEY` is not exported in shells, and `claude` drops it).
# Claude Code reads AGENTS.md and the skills through ~/.claude (breakglass.nix).
{ config, pkgs, lib, localPkgs, honkPkg, projects, isGamebox, ... }:

lib.mkIf isGamebox {
  home.username = "dev";
  home.homeDirectory = "/home/dev";
  home.stateVersion = "25.11";

  # Guard: abort activation if running on the wrong machine, as devbox and
  # cloudbox do. A wrong target usually fails earlier here (gamebox is the only
  # x86_64 host), but a closure copied to another x86_64 machine would not.
  home.activation.assertPlatform =
    lib.hm.dag.entryBefore [ "writeBoundary" ] ''
      current="$(cat /etc/hostname 2>/dev/null || echo unknown)"
      if [ "$current" != "gamebox" ]; then
        echo "FATAL: flake target #gamebox is for gamebox, but running on $current." >&2
        echo "Use --flake .#$current (or the correct target) instead." >&2
        exit 1
      fi
    '';

  home.packages = [
    # Claude Code, signed in with one account's own login (`claude`, then
    # /login). Same package as the other hosts' (nixpkgs-unstable), behind a
    # wrapper that drops ANTHROPIC_API_KEY, as pkgs/claude-breakglass does: a
    # `claude` started from a goose tool shell would otherwise inherit goose's
    # dummy `teamclaude-managed` key instead of using its subscription login.
    (pkgs.writeShellScriptBin "claude" ''
      exec env -u ANTHROPIC_API_KEY ${localPkgs.claude-code}/bin/claude "$@"
    '')
    # TeamClaude CLI on PATH so the interactive seed flow works:
    #   teamclaude login        # PKCE OAuth, one per Max account (needs TTY+browser)
    #   teamclaude accounts     # verify
    #   teamclaude probe 90     # enable the proactive usage probe
    localPkgs.teamclaude
    honkPkg
  ];

  # DoltHub push/pull credential for `bd` (home.devbox.nix explains it).
  home.activation.deployDoltCreds = lib.hm.dag.entryAfter [ "writeBoundary" "linkGeneration" ] ''
    set -euo pipefail

    keyid="6fnahnt9ls5iud8ac4eulmqf535p13co1jcjrluch86ve"
    secret="/run/secrets/dolthub_jwk"

    if [ ! -r "$secret" ]; then
      echo "deployDoltCreds: skipping (sops secret not available)"
    else
      creds_dir="$HOME/.dolt/creds"
      mkdir -p "$creds_dir"

      tmp="$(mktemp "$creds_dir/$keyid.jwk.tmp.XXXXXX")"
      cat "$secret" > "$tmp"
      mv "$tmp" "$creds_dir/$keyid.jwk"
      chmod 600 "$creds_dir/$keyid.jwk"

      # Point dolt at this credential without dropping any other config keys.
      cfg="$HOME/.dolt/config_global.json"
      existing="{}"
      [ -f "$cfg" ] && existing="$(cat "$cfg")"
      ctmp="$(mktemp "$HOME/.dolt/config_global.json.tmp.XXXXXX")"
      printf '%s' "$existing" | ${pkgs.jq}/bin/jq --arg k "$keyid" '.["user.creds"] = $k' > "$ctmp"
      mv "$ctmp" "$cfg"

      echo "deployDoltCreds: dolt credential deployed"
    fi
  '';

  # gh in dev's shells. goose's tool shells get it from goose-serve's environment.
  programs.bash.initExtra = lib.mkAfter ''
    if [ -r /run/secrets/github_api_token ]; then
      export GH_TOKEN="$(cat /run/secrets/github_api_token)"
    fi
  '';

  # Clone the projects declared for gamebox (projects.nix), as on devbox.
  home.file.".local/bin/ensure-projects" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail

      if [ ! -f "$HOME/.ssh/id_rsa_github" ]; then
        echo "ERROR: no ~/.ssh/id_rsa_github; generate one here and add it to GitHub" >&2
        exit 1
      fi

      ensure_repo() {
        local dir="$HOME/projects/$1"
        if [ -d "$dir/.git" ]; then
          echo "OK: $1 exists"
          return 0
        fi
        echo "Cloning $1 ..."
        ${pkgs.git}/bin/git clone --recursive "$2" "$dir"
      }

      ${lib.concatStringsSep "\n" (lib.mapAttrsToList
        (name: p: "ensure_repo ${lib.escapeShellArg name} ${lib.escapeShellArg p.url}")
        projects)}

      echo "All projects ready."
    '';
  };

  systemd.user.services.ensure-projects = {
    Unit = {
      Description = "Ensure declared dev projects are present in ~/projects";
      After = [ "network-online.target" ];
      Wants = [ "network-online.target" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/ensure-projects";
      Environment = [
        "GIT_SSH_COMMAND=${pkgs.openssh}/bin/ssh"
        "HOME=%h"
      ];
    };
    Install.WantedBy = [ "default.target" ];
  };

  # Expire old generations as devbox does (home.devbox.nix says why both
  # profiles), but without devbox's daily store collection: an idle gamebox has
  # no GC root for the CI jobs' warm devenv closure (~7 GiB), so each collection
  # costs the next job a refetch. The weekly system nix-gc frees the space.
  systemd.user.services.home-manager-auto-expire.Service.ExecStartPost =
    "${pkgs.nix}/bin/nix-env --profile %h/.local/state/nix/profiles/profile --delete-generations 7d";
  services.home-manager.autoExpire = {
    enable = true;
    frequency = "daily";
    timestamp = "-7 days";
  };

  # Git SSH wrapper for systemd services (avoids Environment= quoting issues)
  home.file.".local/bin/git-ssh-github" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      exec ${pkgs.openssh}/bin/ssh \
        -i "$HOME/.ssh/id_rsa_github" \
        -o IdentitiesOnly=yes \
        -o HostKeyAlgorithms=rsa-sha2-512 \
        -o BatchMode=yes \
        -o StrictHostKeyChecking=yes \
        "$@"
    '';
  };

  # Pull workstation and apply home-manager, as devbox does, but only while
  # gamebox is idle: no stream, no game, no CI job (bead workstation-oro9).
  # A switch restarts user services and loads the machine, which a stream or a
  # game must not see. The system half (nixos-rebuild) stays manual or the
  # weekly reboot's.
  home.file.".local/bin/pull-workstation" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail

      export GIT_SSH_COMMAND="$HOME/.local/bin/git-ssh-github"

      repo="$HOME/projects/workstation"
      lock_dir="''${XDG_RUNTIME_DIR:-/tmp}"
      lock="$lock_dir/pull-workstation.lock"
      stamp_dir="$HOME/.local/state/pull-workstation"
      stamp="$stamp_dir/deployed-rev"
      beacon="$HOME/.local/state/hm-deploy-rev"

      # The weekly reboot (driven from devbox, modules/weekly-reboot.nix)
      # switches and activates its own pinned revision in this window, and does
      # not take the lock below. Asked again right before the activation.
      skip_in_weekly_window() {
        local hour
        [[ "$(${pkgs.coreutils}/bin/date -u +%u)" == 2 ]] || return 0
        hour=$((10#$(${pkgs.coreutils}/bin/date -u +%H)))
        if (( hour >= 7 && hour < 10 )); then
          echo "Tuesday 07:00-10:00 UTC is the weekly reboot's window; skipping"
          exit 0
        fi
      }
      skip_in_weekly_window

      cd "$repo"

      # Skip if tracked files have uncommitted or staged changes (untracked
      # files are ignored, as on devbox: home.devbox.nix).
      tracked_dirty() {
        [[ -n "$(${pkgs.git}/bin/git status --porcelain --untracked-files=no)" ]]
      }
      if tracked_dirty; then
        echo "Working tree not clean; skipping auto-pull"
        exit 0
      fi
      if [[ -n "$(${pkgs.git}/bin/git status --porcelain)" ]]; then
        echo "Note: ignoring untracked files in working tree"
      fi

      ${pkgs.git}/bin/git fetch origin

      local_rev=$(${pkgs.git}/bin/git rev-parse HEAD)
      remote_rev=$(${pkgs.git}/bin/git rev-parse origin/main)

      # Nothing to do when this revision is deployed. The stamp is written only
      # after a whole switch succeeded; the beacon (hm-deploy-gate.nix) alone
      # would hide a switch that failed after it was linked.
      read_rev() { ${pkgs.coreutils}/bin/cat "$1" 2>/dev/null || true; }
      if [[ "$local_rev" == "$remote_rev" \
            && "$(read_rev "$stamp")" == "$remote_rev" \
            && "$(read_rev "$beacon")" == "$remote_rev" ]]; then
        echo "Already deployed at $remote_rev"
        exit 0
      fi

      # Wait for idle BEFORE the lock, so the lock is never held while waiting
      # (goose-cutover waits only 2 min for it). Busy, or no verdict: the next
      # timer run retries.
      if [[ ! -x /run/current-system/sw/bin/gamebox-idle ]]; then
        echo "gamebox-idle is not installed; not updating now (the next run retries)"
        exit 0
      fi
      if ! reason=$(/run/current-system/sw/bin/gamebox-idle --wait 1200 2>&1); then
        echo "gamebox is not idle ($reason); not updating now (the next run retries)"
        exit 0
      fi

      # Prevent concurrent runs
      exec 9>"$lock"
      ${pkgs.util-linux}/bin/flock -n 9 || { echo "Already running"; exit 0; }

      if tracked_dirty; then
        echo "Working tree not clean; skipping auto-pull"
        exit 0
      fi
      if [[ "$local_rev" != "$remote_rev" ]]; then
        echo "Pulling updates..."
        # Fast-forward only (fail if diverged)
        ${pkgs.git}/bin/git pull --ff-only origin main
      else
        echo "Git already up to date"
      fi

      # Seed the private release assets and source trees this checkout needs,
      # BEFORE the switch builds them, from this checkout (the nix-daemon holds
      # no GitHub credential). A failure is loud but not fatal: see the long
      # comment in home.devbox.nix. Bounded, because this holds the lock.
      echo "Seeding private sources..."
      if ! ${pkgs.coreutils}/bin/timeout 10m ${pkgs.nix}/bin/nix run "$repo#cfp-prefetch" -- --flake "$repo"; then
        echo "WARNING: cfp-prefetch failed (see above); switching anyway. If a private path is missing the build below fails with a 404." >&2
      fi

      # Build first, with the home-manager CLI pinned by this checkout's
      # flake.lock, from a scratch directory: its result symlink is the GC root
      # until the activation. Then ask again: a stream, a game or a job may have
      # started during the build, which the next run finds cached. Activate that
      # very build (as the weekly reboot does), not a second `switch --flake`,
      # which would evaluate the shared checkout again and could build after
      # the check.
      tmp=$(${pkgs.coreutils}/bin/mktemp -d)
      trap '${pkgs.coreutils}/bin/rm -rf "$tmp"' EXIT
      rev=$(${pkgs.git}/bin/git rev-parse HEAD)
      echo "Building home-manager at $rev..."
      (cd "$tmp" && ${pkgs.nix}/bin/nix run "$repo#home-manager" -- build --flake "$repo#gamebox")
      if ! reason=$(/run/current-system/sw/bin/gamebox-idle 2>&1); then
        echo "gamebox became busy ($reason); built but not switching (the next run retries)"
        exit 0
      fi
      skip_in_weekly_window

      echo "Applying home-manager..."
      "$tmp/result/activate"

      ${pkgs.coreutils}/bin/mkdir -p "$stamp_dir"
      echo "$rev" > "$stamp"
      echo "Update complete"
    '';
  };

  # Why keep-old, the low priority and the caps: home.devbox.nix. The builds run
  # in nix-daemon, which em-ci.nix caps.
  systemd.user.services.pull-workstation = {
    Unit = {
      Description = "Pull workstation updates and apply home-manager (when idle)";
      # DO NOT REMOVE. This unit runs the switch, so a switch that changed this
      # unit's file would make sd-switch stop it from inside, and the generation
      # would never become current (devbox, 2026-11-25). keep-old leaves the
      # running oneshot alone.
      X-SwitchMethod = "keep-old";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/pull-workstation";
      StandardOutput = "journal";
      StandardError = "journal";
      Nice = 15;
      CPUQuota = "200%";
      IOSchedulingClass = "idle";
      # A runaway guard: gamebox has 15 GiB, shared with a game and CI.
      MemoryMax = "3G";
      MemorySwapMax = "0";
      Environment = [
        "HOME=%h"
        "PATH=${pkgs.nix}/bin:${pkgs.git}/bin:/run/current-system/sw/bin:/run/wrappers/bin"
      ];
    };
  };

  # Every 30 min: a run that finds gamebox busy does nothing, and the next one
  # tries again.
  systemd.user.timers.pull-workstation = {
    Unit.Description = "Pull workstation updates periodically";
    Timer = {
      OnStartupSec = "10min";
      OnUnitInactiveSec = "30min";
      RandomizedDelaySec = "5min";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  home.sessionVariables.HONK_PIGEON_URL = "http://127.0.0.1:4731";
  home.sessionVariables.HONK_PIGEON_TOKEN_FILE = "/run/secrets/pigeon_daemon_auth_token";

  # As on devbox (home.devbox.nix explains the flags), without the whatsapp MCP
  # server, which runs only there.
  systemd.user.services.honkd = {
    Unit = {
      Description = "honkd - durable ACP proxy for goose";
      After = [ "network.target" ];
      X-SwitchMethod = "keep-old";
      StartLimitIntervalSec = 0;
    };
    Service = {
      Type = "simple";
      ExecStart = "${honkPkg}/bin/honkd --listen 127.0.0.1:4280 --models-file ${import ./honk-models.nix { inherit pkgs; }} --upstream http://127.0.0.1:4080/acp --allow-production-upstream --upstream-secret-file /run/secrets/pigeon_goose_acp_token --turn-hook-url http://127.0.0.1:4731/goose/turn-event --turn-hook-token-file /run/secrets/pigeon_daemon_auth_token --mcp-catalog ${config.home.homeDirectory}/.config/honk/mcp-catalog.json ${import ./honk-mcp-allow-tools.nix { inherit lib; datadog = false; }} --mcp-remote-bin ${config.home.homeDirectory}/.nix-profile/bin/mcp-remote --mcp-self-grant --swarm-default --project-mcp --session-tags-bin ${config.home.homeDirectory}/.nix-profile/bin/session-tags --swarm-mcp-bin ${config.home.homeDirectory}/.nix-profile/bin/honk --swarm-pigeon-url http://127.0.0.1:4731 --swarm-pigeon-token-file /run/secrets/pigeon_daemon_auth_token";
      Restart = "always";
      RestartSec = 5;
      RestartSteps = 10;
      RestartMaxDelaySec = 300;
      # A runaway guard; half of devbox's, on half the RAM.
      MemoryMax = "1G";
      MemorySwapMax = "0";
    };
    Install.WantedBy = [ "default.target" ];
  };

  # honkd's downstream secret is pigeon's goose token. Must exist before honkd's
  # first start, or honkd mints a random one that pigeon does not have.
  systemd.user.tmpfiles.rules = [
    "d %h/.local/state/honk 0700 - - -"
    "L+ %h/.local/state/honk/secret - - - - /run/secrets/pigeon_goose_acp_token"
  ];

  # An OOM kill inside a tmux pane kills that process, not the pane
  # (home.devbox.nix, workstation-aj1m).
  xdg.configFile."systemd/user/tmux-spawn-.scope.d/oom-policy.conf".text = ''
    # Managed by home-manager. See users/dev/home.gamebox.nix.
    [Scope]
    OOMPolicy=continue
  '';

  # TeamClaude: multi-account Claude Max rotator on 127.0.0.1:3456. Matches
  # users/dev/home.devbox.nix (runtime config in ~/.config/teamclaude.json,
  # seeded out-of-band via `teamclaude login` + `teamclaude probe 90`, then
  # `systemctl --user enable --now teamclaude`).
  systemd.user.services.teamclaude = {
    Unit = {
      Description = "TeamClaude (multi-account Claude Max rotator)";
      After = [ "network-online.target" ];
      Wants = [ "network-online.target" ];
      ConditionPathExists = "%h/.config/teamclaude.json";
      StartLimitIntervalSec = 300;
      StartLimitBurst = 5;
      X-SwitchMethod = "keep-old";
    };
    Service = {
      Type = "simple";
      WorkingDirectory = config.home.homeDirectory;
      Environment = [
        "HOME=${config.home.homeDirectory}"
        "NODE_OPTIONS=--network-family-autoselection-attempt-timeout=3000"
        "TEAMCLAUDE_CONFIG=${config.home.homeDirectory}/.config/teamclaude.json"
        "TEAMCLAUDE_CACHE_TTL_FILE=${config.home.homeDirectory}/.config/teamclaude-cache-ttl.json"
        "TEAMCLAUDE_USAGE_LOG=${config.home.homeDirectory}/.local/state/teamclaude/usage.jsonl"
        "PATH=/run/wrappers/bin:/run/current-system/sw/bin:${config.home.homeDirectory}/.nix-profile/bin"
      ];
      ExecCondition = "${localPkgs.teamclaude}/bin/teamclaude-seeded";
      ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p ${config.home.homeDirectory}/.local/state/teamclaude";
      ExecStart = "${localPkgs.teamclaude}/bin/teamclaude server --headless";
      Restart = "always";
      RestartSec = 10;
    };
    Install = {
      WantedBy = [ "default.target" ];
    };
  };
}
