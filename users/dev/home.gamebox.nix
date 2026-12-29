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
# login. goose defaults to the anthropic provider but has no credential here:
# it starts, and its first turn fails, until model access for it is decided
# (workstation-qay9.7).
# Claude Code reads AGENTS.md and the skills through ~/.claude (breakglass.nix).
{ lib, localPkgs, isGamebox, ... }:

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
    # /login). Same package as the other hosts' (nixpkgs-unstable).
    localPkgs.claude-code
  ];
}
