# agy-breakglass: stock Antigravity CLI break-glass wrapper for work machines
# (bead workstation-i0hi.19).
#
# Provides an independent second agent harness (stock Go `agy` binary) that
# bypasses goose-serve, honkd, cfp, aigateway, teamclaude, and Claude entirely:
#   - Auth (default / Option A): interactive Gemini Enterprise seat login
#     (`agy` -> Use a Google Cloud project -> Continue with Google Cloud ->
#     Subscriptions -> your Gemini Enterprise project), talking directly to
#     businessaicode.googleapis.com.
#   - Emergency fallback: `AGY_ADC_AUTH=true agy-breakglass ...` reuses local
#     gcloud ADC directly against Vertex AI (aiplatform.googleapis.com); this
#     wrapper deliberately preserves AGY_ADC_AUTH when set by the caller.
#   - Default model: gemini-4-neon-medium (injected unless --model is already
#     supplied or a non-session subcommand / help flag is invoked).
{ writeShellApplication
, coreutils
, antigravityCli
, defaultModel ? "gemini-4-neon-medium"
}:

writeShellApplication {
  name = "agy-breakglass";
  runtimeInputs = [ coreutils ];
  text = ''
    agy_bin="''${AGY_BREAKGLASS_BIN:-${antigravityCli}/bin/agy}"
    default_model="${defaultModel}"

    if [ ! -x "$agy_bin" ] || [ -d "$agy_bin" ]; then
      echo "agy-breakglass: $agy_bin is not executable" >&2
      exit 2
    fi

    inject_model=1
    case "''${1:-}" in
      acp|agent|agents|changelog|help|install|mcp|mic-serve|models|plugin|plugins|remote-control|update|--help|-h|--version)
        inject_model=0
        ;;
    esac
    if [ "$inject_model" -eq 1 ]; then
      for arg in "$@"; do
        case "$arg" in
          --model|--model=*)
            inject_model=0
            break
            ;;
        esac
      done
    fi

    if [ "$inject_model" -eq 1 ]; then
      set -- --model "$default_model" "$@"
    fi

    # Strip inherited local proxy / gateway / harness env vars so agy talks
    # directly to Google. Preserve AGY_ADC_AUTH so `AGY_ADC_AUTH=true agy-breakglass`
    # works as the documented emergency ADC fallback.
    exec env \
      -u AGY_LLM_GATEWAY_URL \
      -u AGY_LLM_GATEWAY_MODELS \
      -u GCP_VERTEX_HOST \
      -u GCP_VERTEX_GEMINI_HOST \
      -u ANTHROPIC_BASE_URL \
      -u ANTHROPIC_HOST \
      -u ANTHROPIC_API_KEY \
      -u ANTHROPIC_AUTH_TOKEN \
      -u OPENCODE_DB \
      "$agy_bin" "$@"
  '';
}
