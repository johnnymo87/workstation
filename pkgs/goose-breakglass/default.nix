# goose-breakglass: standalone break-glass Goose CLI wrapper (bead workstation-i0hi.1).
#
# Runs a known-good Goose binary isolated from goose-serve, honkd, and
# ~/.local/share/goose/sessions/sessions.db:
#   - Binary: /var/lib/goose/recovery/bin/goose on NixOS (falls back to
#     /var/lib/goose/current/bin/goose if recovery link is absent, or pinned
#     goose on Darwin / pre-L6 hosts). Overridable via --bin <path>.
#   - State: private GOOSE_PATH_ROOT (default ~/.local/state/goose-breakglass),
#     with a minimal config.yaml enabling only the builtin developer extension.
#   - Provider:
#     * cloudbox / darwin: gcp_vertex_ai direct via ADC (bypasses cfp and
#       aigateway), defaulting to gemini-4-neon. Project ID read dynamically
#       from /run/secrets/google_cloud_project, GOOGLE_CLOUD_PROJECT env, or
#       macOS Keychain (google-cloud-project).
#     * devbox: anthropic via cfp-shaper -> teamclaude (http://127.0.0.1:3457),
#       defaulting to claude-opus-5-6, covering goose binary/sessions.db/honkd
#       failures; claude-breakglass (direct Claude Max OAuth) covers local
#       proxy outages on devbox.
#
# Defaults to interactive `session` when called with no positional args;
# otherwise passes all remaining args straight to goose (e.g. `run --no-session ...`).
{ writeShellApplication
, coreutils
, hostMode ? "vertex" # "vertex" (cloudbox, darwin) | "devbox"
, pinnedGooseBin ? ""
, defaultModel ? (if hostMode == "devbox" then import ../../users/dev/default-opus-model.nix else "gemini-4-neon")
}:

writeShellApplication {
  name = "goose-breakglass";
  runtimeInputs = [ coreutils ];
  text = ''
    host_mode="''${GOOSE_BREAKGLASS_HOST_MODE:-${hostMode}}"
    recovery_link="''${GOOSE_BREAKGLASS_RECOVERY_LINK:-/var/lib/goose/recovery}"
    current_link="''${GOOSE_BREAKGLASS_CURRENT_LINK:-/var/lib/goose/current}"
    pinned_bin="''${GOOSE_BREAKGLASS_PINNED_BIN:-${pinnedGooseBin}}"
    root="''${GOOSE_BREAKGLASS_ROOT:-$HOME/.local/state/goose-breakglass}"
    project_file="''${GOOSE_BREAKGLASS_PROJECT_FILE:-/run/secrets/google_cloud_project}"
    model="${defaultModel}"
    goose_bin=""

    usage() {
      cat >&2 <<'EOF'
    usage: goose-breakglass [--bin <path>] [--model <model>] [goose args...]
      Defaults to `session` when no goose args are given.
    EOF
      exit 2
    }

    while [ $# -gt 0 ]; do
      case "$1" in
        --bin)
          [ $# -ge 2 ] || usage
          goose_bin="$2"
          shift 2
          ;;
        --model)
          [ $# -ge 2 ] || usage
          model="$2"
          shift 2
          ;;
        --help|-h)
          usage
          ;;
        --)
          shift
          break
          ;;
        *)
          break
          ;;
      esac
    done

    if [ -z "$goose_bin" ]; then
      if [ -x "$recovery_link/bin/goose" ] && [ ! -d "$recovery_link/bin/goose" ]; then
        goose_bin="$recovery_link/bin/goose"
      elif [ -x "$current_link/bin/goose" ] && [ ! -d "$current_link/bin/goose" ]; then
        echo "goose-breakglass: $recovery_link missing; falling back to $current_link" >&2
        goose_bin="$current_link/bin/goose"
      elif [ -n "$pinned_bin" ] && [ -x "$pinned_bin" ]; then
        goose_bin="$pinned_bin"
      else
        echo "goose-breakglass: no runnable goose binary found (checked $recovery_link, $current_link, pinned)" >&2
        exit 1
      fi
    elif [ ! -x "$goose_bin" ] || [ -d "$goose_bin" ]; then
      echo "goose-breakglass: --bin $goose_bin is not executable" >&2
      exit 2
    fi

    umask 077
    mkdir -p "$root/config"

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
        echo "goose-breakglass: GCP project ID unavailable (checked $project_file, GOOGLE_CLOUD_PROJECT, macOS Keychain)" >&2
        exit 1
      fi
      cat > "$root/config/config.yaml" <<EOF
    GOOSE_PROVIDER: gcp_vertex_ai
    GOOSE_MODEL: $model
    GCP_PROJECT_ID: $project_id
    GCP_LOCATION: global
    extensions:
      developer:
        enabled: true
        type: builtin
        name: developer
    EOF
      if [ $# -eq 0 ]; then
        set -- session
      fi
      # Strip inherited goose/proxy/OpenCode env vars so config.yaml wins and
      # break-glass never routes through cfp/aigateway or touches opencode.db.
      exec env \
        -u GOOSE_PROVIDER \
        -u GOOSE_MODEL \
        -u GCP_VERTEX_HOST \
        -u GCP_VERTEX_GEMINI_HOST \
        -u GCP_VERTEX_SESSION_HEADER \
        -u GCP_VERTEX_PARENT_SESSION_HEADER \
        -u ANTHROPIC_HOST \
        -u ANTHROPIC_API_KEY \
        -u GOOSE_SERVER__SECRET_KEY \
        -u GOOSE_SHELL \
        -u OPENCODE_DB \
        GOOSE_PATH_ROOT="$root" \
        GOOSE_DISABLE_KEYRING="true" \
        GOOSE_MODE="auto" \
        "$goose_bin" "$@"
    elif [ "$host_mode" = "devbox" ]; then
      cat > "$root/config/config.yaml" <<EOF
    GOOSE_PROVIDER: anthropic
    GOOSE_MODEL: $model
    ANTHROPIC_HOST: http://127.0.0.1:3457
    extensions:
      developer:
        enabled: true
        type: builtin
        name: developer
    EOF
      if [ $# -eq 0 ]; then
        set -- session
      fi
      exec env \
        -u GOOSE_PROVIDER \
        -u GOOSE_MODEL \
        -u GCP_VERTEX_HOST \
        -u GCP_VERTEX_GEMINI_HOST \
        -u GCP_VERTEX_SESSION_HEADER \
        -u GCP_VERTEX_PARENT_SESSION_HEADER \
        -u ANTHROPIC_HOST \
        -u GOOSE_SERVER__SECRET_KEY \
        -u GOOSE_SHELL \
        -u OPENCODE_DB \
        ANTHROPIC_API_KEY="teamclaude-managed" \
        GOOSE_PATH_ROOT="$root" \
        GOOSE_DISABLE_KEYRING="true" \
        GOOSE_MODE="auto" \
        "$goose_bin" "$@"
    else
      echo "goose-breakglass: unknown host_mode '$host_mode'" >&2
      exit 2
    fi
  '';
}
