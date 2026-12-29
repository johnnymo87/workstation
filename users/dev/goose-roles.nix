# goose subagent roles: one DIRECTORY symlink, never per-file -- goose
# reads recipe files with O_NOFOLLOW and silently skips symlinked ones.
# Consumed via ~/.config/goose/config.yaml (enforced on switch by goose-config-enforce
# via gooseConfigSettings in users/dev/goose-config.nix):
#   GOOSE_SUBAGENT_ROLES_DIR: /home/dev/.config/goose/subagent-roles/roles
#   GOOSE_SUBAGENT_DEFAULT_RECIPE: /home/dev/.config/goose/subagent-roles/unscoped.yaml
# Requires goose >= patched-1.54.0.10. Design: docs/plans/2026-10-20-goose-subagent-roles-design.md
{ lib, localPkgs, isCloudbox, isDevbox, isDarwin, isGamebox, ... }:

#
# PROVIDER IS PER HOST. A role's settings.goose_provider outranks every other
# provider source and has no fallback, so a role pinned to a provider the host
# cannot reach makes every delegate(source: <role>) fail. cloudbox resolves
# Claude through Vertex (gcp_vertex_ai, the package default); devbox has no
# Vertex and runs goose-serve on anthropic (cfp-shaper -> TeamClaude), so it
# gets the anthropic build. Asserted by the goose-roles-tests flake check.
# Policy: roles always run their pinned model via the host's route, even from a
# session switched to another provider, and fail if that route is down (no
# fallback in summon.rs). cloudbox: oracle/adversarial-reviewer on Opus (cfp),
# implementer/code-reviewer/spec-reviewer on gemini-helium (goose-serve -> cfp
# :8789 agy-first with aigateway/Vertex spillover; see GCP_VERTEX_GEMINI_HOST
# in hosts/cloudbox). devbox: oracle/adversarial-reviewer
# on Opus, implementer/code-reviewer/spec-reviewer on claude-sonnet-5-5, as
# devbox's opencode runs them (workstation-6w7i.29). Omitting
# goose_provider instead would pair the parent's provider (e.g. openai) with the
# roles' model, which fails.
# The Mac gets cloudbox's build: its goose-serve is on gcp_vertex_ai too, Claude
# via its own cfp when the Max pool is seeded, Gemini straight to Vertex
# (users/dev/home.darwin.nix, workstation-6w7i.17).
#
# Twins: data-driven from users/dev/agent-twin-models.nix. Each entry generates
# oracle-<twin>.yaml and adversarial-reviewer-<twin>.yaml ONLY when its
# resolved provider is in this host's availableProviders (so a Vertex-only twin
# such as gemini is emitted on cloudbox/darwin and skipped on devbox).
# Note: codex_lb's custom_providers/codex_lb.json is deployed on all three hosts
# by users/dev/goose-providers.nix, so codex_lb twins are emitted statically
# even if runtime OAuth login in ~/.codex-lb has not been completed on a host.
let
  codexLb = import ./codex-lb-models.nix;
in
lib.mkIf (isCloudbox || isDevbox || isDarwin || isGamebox) {
  home.file.".config/goose/subagent-roles".source =
    # gamebox: anthropic too, but with an API key and no codex-lb, so only the
    # anthropic roles and twins (fable) are emitted (workstation-qay9.1).
    if isGamebox
    then localPkgs.goose-roles.override {
      provider = "anthropic";
      availableProviders = [ "anthropic" ];
    }
    else if isDevbox
    then localPkgs.goose-roles.override {
      provider = "anthropic";
      availableProviders = [ "anthropic" codexLb.provider ];
    }
    else localPkgs.goose-roles.override {
      provider = "gcp_vertex_ai";
      availableProviders = [ "gcp_vertex_ai" codexLb.provider ];
    };
}
