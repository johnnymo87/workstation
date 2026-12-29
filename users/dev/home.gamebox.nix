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
# .4). There is no TeamClaude or cfp-shaper on this host.
#
# Model access: `claude` (Claude Code) signs in with one Claude account's own
# login. goose uses the anthropic provider with an API key read from
# /run/secrets/anthropic_api_key, once that secret exists (workstation-qay9.7);
# until then goose starts but its first turn fails asking for the key.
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
    # Claude Code itself, signed in with one account's own login (`claude`,
    # then /login). Same package as the other hosts' (nixpkgs-unstable).
    localPkgs.claude-code
  ];

  programs.bash.initExtra = lib.mkAfter ''
    # goose's anthropic provider reads ANTHROPIC_API_KEY. The secret is not
    # declared yet (workstation-qay9.7); this is a no-op until it is.
    if [ -r /run/secrets/anthropic_api_key ]; then
      export ANTHROPIC_API_KEY="$(cat /run/secrets/anthropic_api_key)"
    fi
  '';
}
