# Home-manager entry point
# Imports all modules - platform-specific ones use mkIf internally
{ pkgs, lib, ... }:

{
  imports = [
    ./home.base.nix
    ./home.devbox.nix
    ./home.cloudbox.nix
    ./home.gamebox.nix
    ./gnome-keyring.nix
    ./disk-cleanup.nix
    ./em-drift-detector.nix
    ./quota-telemetry.nix
    ./reading-archive.nix
    ./gift-scout.nix
    ./cf-route-monitor.nix
    ./em-test-postgres.nix
    ./em-scratch-db-gc.nix
    ./tec-codex-bot.nix
    ./tec-codex-wiki-scrape.nix
    ./tec-codex-forum-scrape.nix
    ./em-journal-curator.nix
    ./em-skill-auditor.nix
    ./em-skill-curator.nix
    ./em-curator-tree.nix
    ./em-curator-held-alert.nix
    ./em-persona-curator.nix
    ./em-deps-triage.nix
    ./em-npc-scan.nix
    ./civ-v-versions.nix
    ./hm-deploy-gate.nix
    ./hm-atomic-profile.nix
    ./home.darwin.nix
    ./beads-sync.nix
    ./codex-lb.nix
    ./agents-instructions.nix
    ./agent-skills.nix
    ./goose-roles.nix
    ./twin-model-watch.nix
    ./goose-config.nix
    ./goose-providers.nix
    ./goose-agent.nix
    ./goose-poll-guard.nix
    ./call-copilot-tripwire.nix
    ./mcp-catalog.nix
    ./breakglass.nix
    ./tmux.devbox.nix
    ./tmux.cloudbox.nix
    ./tmux.darwin.nix
  ];
}
