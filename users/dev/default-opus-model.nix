# Default Claude Opus model id for this fleet.
# Single source of truth shared across goose-serve defaults (cloudbox, devbox),
# goose subagent roles (pkgs/goose-roles), and break-glass CLIs
# (pkgs/goose-breakglass, pkgs/claude-breakglass, users/dev/breakglass.nix).
#
# Bump here when moving the fleet to a new Opus version:
# - Ensure pkgs/goose knows the new model id in its catalog first.
# - Ensure eng-agent-platform stallwatch/modelswitch.py recognizes it as Opus.
# - Separately update pkgs/lgtm-mono/scripts/run.sh (LGTM_MONO_MODEL fallback)
#   and the role .md / test literals if needed.
"claude-opus-5-6"
