{ pkgs, script ? "/home/dev/projects/lgtm/scripts/lgtm-review" }:

# lgtm-review: launcher for lgtm's goose review units operator CLI.
#
# Provides the operator CLI for managing lgtm's goose review units:
# status, stop, stop-all, and logs. `stop-all` is a rollback step:
# stop lgtm-run.timer first, then run `lgtm-review stop-all`.
#
# The script itself lives in the lgtm repo (scripts/lgtm-review) and runs from
# the lgtm checkout, so it deploys when that checkout is pulled.
# No PATH pinning is needed: the script runs /run/current-system/sw/bin/node (and
# realpath) on the checkout's own node_modules/tsx/dist/cli.mjs, and lgtm's code
# calls systemctl/systemd-run by absolute /run/current-system/sw/bin paths.
#
# Historically installed on cloudbox (home.cloudbox.nix) where legacy lgtm-run
# ran; retired 2026-12-05 (lgtm-oqw2.94). Refuses if the checkout lacks the
# script.
#
# Behaviour is locked by test.sh (flake check lgtm-review-launcher-tests); the
# script's underlying CLI runs under `npm test` in the lgtm repo.
pkgs.writeShellApplication {
  name = "lgtm-review";
  runtimeInputs = [ ];
  text = ''
    script=${pkgs.lib.escapeShellArg script}
    if [ ! -f "$script" ]; then
      echo "lgtm-review: not installed here ($script is missing; it comes from the lgtm checkout)." >&2
      exit 1
    fi
    exec ${pkgs.runtimeShell} "$script" "$@"
  '';
}
