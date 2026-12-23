# claude-breakglass: stock Claude Code break-glass wrapper (bead workstation-i0hi.1).
#
# Heterogeneous last-resort CLI for SSH/tmux when Goose itself is broken or
# when local proxies (cfp/aigateway/teamclaude) are down:
#   - Always sets DISABLE_AUTOUPDATER=1 (Nix owns the binary) and strips
#     proxy/OpenCode env vars so it never routes through cfp/aigateway or
#     touches opencode.db.
#   - cloudbox / darwin (hostMode = "vertex"): direct Vertex via ADC
#     (CLAUDE_CODE_USE_VERTEX=1, CLOUD_ML_REGION=global, project ID read
#     dynamically from /run/secrets/google_cloud_project, GOOGLE_CLOUD_PROJECT,
#     or macOS Keychain google-cloud-project), with primary, tier-alias,
#     small/fast, and subagent models pinned to current non-deprecated Vertex
#     models (otherwise Claude Code's 3P Vertex probe and default tier fall
#     back to deprecated claude-sonnet-4-5@20250929).
#   - devbox (hostMode = "max"): direct Anthropic via Claude Max subscription
#     login (~/.claude/.credentials.json), bypassing cfp-shaper/teamclaude.
{ writeShellApplication
, coreutils
, claudeCode
, hostMode ? "vertex" # "vertex" (cloudbox, darwin) | "max" (devbox)
, defaultModel ? (import ../../users/dev/default-opus-model.nix)
, defaultOpusModel ? (import ../../users/dev/default-opus-model.nix)
, defaultSonnetModel ? "claude-sonnet-5-5"
, defaultHaikuModel ? "claude-haiku-5-5"
, defaultSubagentModel ? "claude-sonnet-5-5"
}:

writeShellApplication {
  name = "claude-breakglass";
  runtimeInputs = [ coreutils ];
  text = ''
    host_mode="''${CLAUDE_BREAKGLASS_HOST_MODE:-${hostMode}}"
    claude_bin="''${CLAUDE_BREAKGLASS_BIN:-${claudeCode}/bin/claude}"
    project_file="''${CLAUDE_BREAKGLASS_PROJECT_FILE:-/run/secrets/google_cloud_project}"

    if [ ! -x "$claude_bin" ] || [ -d "$claude_bin" ]; then
      echo "claude-breakglass: $claude_bin is not executable" >&2
      exit 1
    fi

    if [ "$host_mode" = "vertex" ]; then
      project_id=""
      if [ -r "$project_file" ]; then
        project_id="$(tr -d '[:space:]' < "$project_file")"
      fi
      if [ -z "$project_id" ] && [ -n "''${GOOGLE_CLOUD_PROJECT:-}" ]; then
        project_id="$GOOGLE_CLOUD_PROJECT"
      fi
      if [ -z "$project_id" ] && [ -x /usr/bin/security ]; then
        project_id="$(/usr/bin/security find-generic-password -s google-cloud-project -w 2>/dev/null || true)"
      fi
      if [ -z "$project_id" ]; then
        echo "claude-breakglass: GCP project ID unavailable (checked $project_file, GOOGLE_CLOUD_PROJECT, macOS Keychain)" >&2
        exit 1
      fi
      exec env \
        -u ANTHROPIC_BASE_URL \
        -u ANTHROPIC_AUTH_TOKEN \
        -u ANTHROPIC_API_KEY \
        -u ANTHROPIC_VERTEX_BASE_URL \
        -u CLAUDE_CODE_SKIP_VERTEX_AUTH \
        -u OPENCODE_DB \
        CLAUDE_CODE_USE_VERTEX="1" \
        ANTHROPIC_VERTEX_PROJECT_ID="$project_id" \
        CLOUD_ML_REGION="global" \
        ANTHROPIC_MODEL="${defaultModel}" \
        ANTHROPIC_DEFAULT_OPUS_MODEL="${defaultOpusModel}" \
        ANTHROPIC_DEFAULT_SONNET_MODEL="${defaultSonnetModel}" \
        ANTHROPIC_DEFAULT_HAIKU_MODEL="${defaultHaikuModel}" \
        ANTHROPIC_SMALL_FAST_MODEL="${defaultHaikuModel}" \
        CLAUDE_CODE_SUBAGENT_MODEL="${defaultSubagentModel}" \
        DISABLE_AUTOUPDATER="1" \
        "$claude_bin" "$@"
    elif [ "$host_mode" = "max" ]; then
      exec env \
        -u ANTHROPIC_BASE_URL \
        -u ANTHROPIC_AUTH_TOKEN \
        -u ANTHROPIC_API_KEY \
        -u ANTHROPIC_MODEL \
        -u ANTHROPIC_DEFAULT_OPUS_MODEL \
        -u ANTHROPIC_DEFAULT_SONNET_MODEL \
        -u ANTHROPIC_DEFAULT_HAIKU_MODEL \
        -u ANTHROPIC_SMALL_FAST_MODEL \
        -u CLAUDE_CODE_SUBAGENT_MODEL \
        -u CLAUDE_CODE_USE_VERTEX \
        -u ANTHROPIC_VERTEX_BASE_URL \
        -u ANTHROPIC_VERTEX_PROJECT_ID \
        -u CLAUDE_CODE_SKIP_VERTEX_AUTH \
        -u OPENCODE_DB \
        DISABLE_AUTOUPDATER="1" \
        "$claude_bin" "$@"
    else
      echo "claude-breakglass: unknown host_mode '$host_mode'" >&2
      exit 2
    fi
  '';
}
