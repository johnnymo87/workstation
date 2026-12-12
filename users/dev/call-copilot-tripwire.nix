# call-copilot tripwire (bead call-copilot-729.41, devbox only): a PreToolUse
# hook that refuses agent shell commands which would mint a call-copilot login
# ticket or read its secrets. The rules, and why this is a tripwire and not a
# control, are in pkgs/call-copilot-tripwire/tripwire.py.
#
# TWO HARNESSES, ONE SCRIPT:
#   - goose: a user-scope plugin, ~/.agents/plugins/call-copilot-tripwire/
#     hooks/hooks.json. goose has no per-command permission rules
#     (permission.yaml is per tool), so a hook is its deny layer. User scope,
#     not goose-serve's working directory as users/dev/goose-poll-guard.nix
#     does on cloudbox: devbox's goose-serve runs in /home/dev, so the two are
#     the same directory, and the interactive `goose` should trip it as well.
#     (Cloudbox's reason for avoiding ~/.agents/plugins, the lanes' rendered-
#     surface pin, does not apply: no lanes run here.)
#   - Claude Code, the devbox break-glass CLI: a PreToolUse Bash hook merged
#     into ~/.claude/settings.json. opencode, which the bead also named, is
#     retired (workstation #1171) and has nothing to configure.
#
# NOT COVERED: goose-breakglass, whose private GOOSE_PATH_ROOT moves the user
# plugin dir (it still sees ~/.agents/plugins when started from ~, as the
# project-scope dir). Jonathan's own `ssh -t devbox sudo call-copilot-login-url`
# is a plain ssh shell, so nothing here sees it.
#
# WHEN IT TAKES EFFECT: goose loads hooks once, when the process starts. A new
# CLI `goose` or claude picks this up at once; goose-serve at its next restart
# (nightly at the latest). Both point at the stable profile path, so later
# rule changes reach them on the next home-manager switch with no restart.
# goose records the plugin in config.yaml (`plugins:`) the first time it sees
# it; `enabled: false` there switches it off for goose.
#
# FAIL-OPEN everywhere: a missing binary, a crash, or a timeout allows the
# command (on_failure = allow; Claude Code treats a non-2 exit as non-blocking).
{ config, lib, pkgs, localPkgs, isDevbox, ... }:

let
  bin = "${config.home.profileDirectory}/bin/call-copilot-tripwire";
  gooseRel = ".agents/plugins/call-copilot-tripwire/hooks/hooks.json";
  gooseHooks = pkgs.writeText "call-copilot-tripwire-hooks.json" (builtins.toJSON {
    hooks.PreToolUse = [{
      # developer's `shell`, and a subagent's `<ext>__shell` (ro-shell).
      matcher = "(^|__)shell$";
      hooks = [{
        type = "command";
        command = bin;
        timeout = 5;
        on_failure = "allow";
      }];
    }];
  });
  claudeEntry = builtins.toJSON {
    matcher = "Bash";
    hooks = [{ type = "command"; command = bin; timeout = 5; }];
  };
in
lib.mkIf isDevbox {
  assertions = [{
    assertion = !(config.home.file ? ${gooseRel});
    message = "~/${gooseRel} must be a real file deployed by home.activation.deployCallCopilotTripwire, not home.file.";
  }];

  home.packages = [ localPkgs.call-copilot-tripwire ];

  home.activation.deployCallCopilotTripwire = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
    dst="${config.home.homeDirectory}/${gooseRel}"
    if [ -L "$dst" ] || ! ${pkgs.diffutils}/bin/cmp -s ${gooseHooks} "$dst"; then
      run mkdir -p "$(dirname "$dst")"
      run rm -f "$dst.hm-tmp"
      run ${pkgs.coreutils}/bin/install -m 0444 ${gooseHooks} "$dst.hm-tmp"
      run mv -f "$dst.hm-tmp" "$dst"
    fi

    # Claude Code: replace our entry (found by its command) and keep the rest
    # of settings.json, which is a user file (editorMode, permissions, ...).
    settings="${config.home.homeDirectory}/.claude/settings.json"
    run mkdir -p "$(dirname "$settings")"
    if [ ! -e "$settings" ] && [ -z "''${DRY_RUN:-}" ]; then echo '{}' > "$settings"; fi
    if ${pkgs.jq}/bin/jq -e 'type == "object"' "$settings" >/dev/null 2>&1; then
      new="$(${pkgs.jq}/bin/jq --argjson entry ${lib.escapeShellArg claudeEntry} '
        .hooks.PreToolUse = (
          [ (.hooks.PreToolUse // [])[]
            | select(([.hooks[]? | (.command // "")] | any(test("call-copilot-tripwire"))) | not) ]
          + [ $entry ])
      ' "$settings")"
      if [ "$new" != "$(cat "$settings")" ]; then
        if [ -z "''${DRY_RUN:-}" ]; then
          printf '%s\n' "$new" > "$settings.hm-tmp" && mv -f "$settings.hm-tmp" "$settings"
        else
          echo "would update $settings (call-copilot tripwire hook)"
        fi
      fi
    else
      echo "call-copilot-tripwire: $settings is not a JSON object; Claude Code hook NOT installed" >&2
    fi
  '';
}
