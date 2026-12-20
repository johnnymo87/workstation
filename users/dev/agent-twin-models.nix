# Data-driven table of agent twin families for oracle and adversarial-reviewer
# (pkgs/goose-roles/gen_goose_roles.py). Adding a new twin family is ONE entry
# here — no Python edits required.
#
# Schema per twin entry:
#   provider       - Goose provider name (e.g. "codex_lb", "gcp_vertex_ai"),
#                    or null to inherit the host's base provider.
#                    A twin is emitted on a host ONLY when its resolved provider
#                    is in that host's configured providers (users/dev/goose-roles.nix).
#                    Note: codex_lb's custom_providers/codex_lb.json is deployed on
#                    all hosts, so codex_lb twins are emitted statically even if a
#                    host has not yet completed runtime OAuth login in ~/.codex-lb.
#   model          - Pinned model ID passed as settings.goose_model.
#   modelPattern   - (optional) Python regex (fullmatch) validating `model`.
#                    Defaults to "[a-z0-9][a-z0-9.-]*".
#   tagStripPrefix - (optional) Prefix stripped from `model` when formatting the
#                    caution string ("use this <tag> variant ONLY...").
#                    Defaults to "".
#   watch          - (optional) Model-watcher config for pkgs/twin-model-watch:
#                    { source = "anthropic" | "codex_lb" | "vertex";
#                      pattern = "<regex with 1 capture group for version>"; }
#
# Example — adding a Gemini twin family (emitted on cloudbox & macOS, skipped on devbox):
#   gemini = {
#     provider = "gcp_vertex_ai";
#     model = "gemini-4-argon";
#   };
let
  codexLb = import ./codex-lb-models.nix;
in
{
  astra = {
    provider = codexLb.provider;
    model = "gpt-6.3-astra";
    modelPattern = "gpt-[a-z0-9.-]+";
    watch = {
      source = "codex_lb";
      pattern = "^gpt-(\\d+(?:[.-]\\d+)*)-astra$";
    };
  };
  fable = {
    provider = null; # inherits host's base provider (gcp_vertex_ai or anthropic)
    model = "claude-fable-5-2";
    modelPattern = "claude-[a-z0-9.-]+";
    tagStripPrefix = "claude-";
    watch = {
      source = "anthropic";
      # 1-3 digit version components exclude 8-digit YYYYMMDD dated snapshots.
      pattern = "^claude-fable-(\\d{1,3}(?:-\\d{1,3})*)$";
    };
  };
}
