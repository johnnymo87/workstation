# Models honk offers when switching a goose session's model (`/model`, the
# `ctrl+x m` picker, `honk launch --model`). honkd reads this file through
# `--models-file` on every `_honk/model/list` request and lists these first,
# ahead of goose's own model list, which for gcp_vertex_ai is an outdated
# static list (Claude 4.x, Gemini 2.5/3.x) without most of the models below.
#
# Keys are goose provider names; ids are goose's bare model ids, not opencode's
# `provider/model@default` form. goose switches models only within a session's
# provider, so only the session's provider's entries are offered.
#
# Each gcp_vertex_ai id below answered through goose's gcp_vertex_ai provider on cloudbox on
# 2026-11-19 (`GOOSE_PROVIDER=gcp_vertex_ai GOOSE_MODEL=<id> goose run
# --no-session --text "Reply with exactly: ok"`). Mirrors the Vertex Claude and
# Gemini models in opencode's config (users/dev/opencode-config.nix) minus the
# superseded ones. Bead honk-9qf.15.7. gemini-4-neon (GA 2026-11-18) is listed
# for the goose fleet's move to Neon (bead eng-agent-platform-ul4.28.4); it
# needs goose >= 1.60.2, whose registry knows its 1M context and 64K output;
# it answered the same check through goose 1.60.2 on 2026-11-24. gemini-helium
# (GA 2026-12-18) is listed ahead of the goose catalog patch
# (workstation-aty9.2.1) and requires that patch for its 1M context and 65K
# output limits.
# claude-opus-5-6 and claude-sonnet-5-6 (released 2026-12-21; goose's catalog knows
# them from patched-1.64.0.3) answered through cloudbox's cfp on 2026-12-21. Vertex
# 404s on 5.6 until the Google partner addendum is accepted: cloudbox's cfp falls
# back to Max (paging its Vertex canary), and a Mac without a seeded Max pool fails.
# Listed after 5.5 so the picker's first opus match stays 5.5 until Vertex serves
# 5.6 (workstation-6w7i.27.27).
#
# codex_lb models (goose custom provider, users/dev/goose-providers.nix): honk
# switches a session's provider when the picked id belongs to another provider
# (honk-9qf.15.24). They answer only while the host's codex-lb has a live account.
{ pkgs }:
let
  codexLb = import ./codex-lb-models.nix;
in
pkgs.writeText "honk-models.json" (builtins.toJSON {
  providers.gcp_vertex_ai = [
    { id = "claude-opus-5-5"; name = "Claude Opus 5.5"; }
    { id = "claude-opus-5-6"; name = "Claude Opus 5.6"; }
    { id = "claude-sonnet-5-6"; name = "Claude Sonnet 5.6"; }
    { id = "claude-opus-5"; name = "Claude Opus 5"; }
    { id = "claude-opus-4-8"; name = "Claude Opus 4.8"; }
    { id = "claude-opus-4-7"; name = "Claude Opus 4.7"; }
    { id = "claude-fable-5-2"; name = "Claude Fable 5.2"; }
    { id = "claude-fable-5-1"; name = "Claude Fable 5.1"; }
    { id = "claude-haiku-5-5"; name = "Claude Haiku 5.5"; }
    { id = "gemini-4-neon"; name = "Gemini 4 Neon"; }
    { id = "gemini-3.8-flash"; name = "Gemini 3.8 Flash"; }
    { id = "gemini-3.7-flash"; name = "Gemini 3.7 Flash"; }
    { id = "gemini-4-hydrogen"; name = "Gemini 4 Hydrogen"; }
    { id = "gemini-4-argon"; name = "Gemini 4 Argon"; }
    { id = "gemini-helium"; name = "Gemini Helium"; }
  ];
  providers.${codexLb.provider} = map (m: { id = m.id; inherit (m) name; }) codexLb.models;
})
