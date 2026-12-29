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
# gated on isDevbox/isCloudbox, and goose-serve, honkd and pigeon, which come
# with the system config and the pigeon machine key (workstation-qay9.2,
# .4).
#
# Model access: TeamClaude runs as a user service on 127.0.0.1:3456 (seeded via
# `teamclaude login` + `teamclaude probe 90`, then
# `systemctl --user enable --now teamclaude`). `cfp-shaper` runs as a NixOS
# system service on 127.0.0.1:3457 (hosts/gamebox/configuration.nix). The goose
# CLI routes Anthropic requests through 127.0.0.1:3457 -> TeamClaude, while
# `claude` (Claude Code) remains signed in with one account's own login
# (`ANTHROPIC_API_KEY` is not exported in shells, and `claude` drops it).
# Claude Code reads AGENTS.md and the skills through ~/.claude (breakglass.nix).
{ config, pkgs, lib, localPkgs, isGamebox, ... }:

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
  ];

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
