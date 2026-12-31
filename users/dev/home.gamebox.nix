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
# (hosts/gamebox/agent-host.nix); honkd is below, and the canary, turn-resume
# and goose-agent.slice come from goose-agent.nix.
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
