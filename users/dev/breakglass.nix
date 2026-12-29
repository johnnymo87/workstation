# Break-glass recovery tools behind Goose (epic workstation-i0hi):
#   1. goose-breakglass: isolated standalone Goose CLI (/var/lib/goose/recovery
#      on NixOS, pinned Goose on Darwin) with private GOOSE_PATH_ROOT and direct
#      Vertex via ADC defaulting to gemini-4-neon (cloudbox/Mac) or
#      cfp-shaper -> teamclaude defaulting to claude-opus-5-6 (devbox).
#   2. Heterogeneous stock second CLI:
#      - cloudbox / Mac (work): pkgs.antigravity-cli (`agy`) + agy-breakglass
#        (default gemini-4-neon-medium; interactive Gemini Enterprise seat login
#        with `AGY_ADC_AUTH=true` emergency ADC fallback; zero Claude dependency).
#      - devbox (personal): localPkgs.claude-code + claude-breakglass (direct
#        Claude Max OAuth login), sharing ~/.agents/AGENTS.md via
#        ~/.claude/CLAUDE.md and ~/.agents/skills via ~/.claude/skills.
#   3. breakglass-probe: weekly alert-only smoke test executing one read-only
#      tool call per wrapper (Linux systemd user timer on cloudbox & devbox).
{ config, pkgs, lib, localPkgs, isDevbox, isCloudbox, isDarwin, isGamebox, ... }:

let
  gooseCli = pkgs.callPackage ../../pkgs/goose { };
  driftAlert = pkgs.callPackage ../../pkgs/opencode-drift-alert { };

  gooseBreakglass = pkgs.callPackage ../../pkgs/goose-breakglass {
    hostMode = if isDevbox then "devbox" else "vertex";
    defaultModel = if isDevbox then import ./default-opus-model.nix else "gemini-4-neon";
    pinnedGooseBin = "${gooseCli}/bin/goose";
  };

  claudeBreakglass = pkgs.callPackage ../../pkgs/claude-breakglass {
    claudeCode = localPkgs.claude-code;
    hostMode = "max";
  };

  agyBreakglass = pkgs.callPackage ../../pkgs/agy-breakglass {
    antigravityCli = pkgs.antigravity-cli;
    defaultModel = "gemini-4-neon-medium";
  };

  breakglassProbe = pkgs.callPackage ../../pkgs/breakglass-probe { };

  hostName = if isCloudbox then "cloudbox" else if isDevbox then "devbox" else "darwin";
in
lib.mkIf (isCloudbox || isDevbox || isDarwin || isGamebox) (lib.mkMerge [
  # gamebox takes only the Claude Code links and hook below: no break-glass
  # wrappers or probe (its `claude` is plain Claude Code, home.gamebox.nix).
  (lib.mkIf (isCloudbox || isDevbox || isDarwin) {
    home.packages = [
      gooseBreakglass
      breakglassProbe
    ] ++ lib.optionals isDevbox [
      localPkgs.claude-code
      claudeBreakglass
    ] ++ lib.optionals (isCloudbox || isDarwin) [
      pkgs.antigravity-cli
      agyBreakglass
    ];
  })

  # Share global instructions and skills with Claude Code on devbox and gamebox without
  # clobbering pre-existing user files (home.file would abort activation on
  # collision), and register the fail-open goose-shell-guard PreToolUse Bash
  # hook in ~/.claude/settings.json (bead workstation-iw47).
  (lib.mkIf (isDevbox || isGamebox) (let
    claudeShellGuardEntry = builtins.toJSON {
      matcher = "Bash";
      hooks = [{
        type = "command";
        # `|| exit 0` guarantees fail-open if Go crashes (exit 2), is missing
        # (exit 127), or is signalled: claude-hook signals denials ONLY via
        # structured JSON on stdout with exit 0.
        command = "sh -c '${config.home.profileDirectory}/bin/goose-shell-guard claude-hook || exit 0'";
        timeout = 5;
      }];
    };
  in {
    home.activation.ensureClaudeBreakglassLinks = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      claude_dir="${config.home.homeDirectory}/.claude"
      run mkdir -p "$claude_dir"
      if [ ! -e "$claude_dir/CLAUDE.md" ] && [ ! -L "$claude_dir/CLAUDE.md" ]; then
        run cp --no-preserve=mode ${pkgs.writeText "claude-breakglass-md" "@~/.agents/AGENTS.md\n"} "$claude_dir/CLAUDE.md"
      fi
      if [ ! -e "$claude_dir/skills" ] && [ ! -L "$claude_dir/skills" ]; then
        run ln -s "${config.home.homeDirectory}/.agents/skills" "$claude_dir/skills"
      fi

      # Merge goose-shell-guard PreToolUse Bash hook into ~/.claude/settings.json
      # without clobbering other hooks (e.g. call-copilot-tripwire) or user settings.
      settings="$claude_dir/settings.json"
      jq=${pkgs.jq}/bin/jq
      if [ -z "''${DRY_RUN:-}" ]; then
        [ -e "$settings" ] || echo '{}' > "$settings"
      fi
      new=""
      if [ -e "$settings" ] && $jq -se 'length == 1 and (.[0] | type == "object")' "$settings" >/dev/null 2>&1; then
        new="$($jq --argjson entry ${lib.escapeShellArg claudeShellGuardEntry} '
          def ours: (type == "object") and ((.command? // "") | tostring | test("goose-shell-guard"));
          .hooks.PreToolUse = (
            [ (.hooks.PreToolUse // [])[]
              | if (type == "object") and ((.hooks? | type) == "array")
                then .hooks |= map(select(ours | not)) else . end
              | select((type != "object") or ((.hooks? | type) != "array") or (.hooks | length > 0)) ]
            + [ $entry ])
        ' "$settings" 2>/dev/null)" || new=""
      fi
      if [ -z "$new" ]; then
        echo "goose-shell-guard: $settings has an unexpected shape; Claude Code hook NOT installed" >&2
      elif [ "$new" != "$(cat "$settings")" ]; then
        if [ -z "''${DRY_RUN:-}" ]; then
          cp -p "$settings" "$settings.hm-tmp" \
            && printf '%s\n' "$new" > "$settings.hm-tmp" \
            && mv -f "$settings.hm-tmp" "$settings" \
            || echo "goose-shell-guard: could not write $settings" >&2
        else
          echo "would update $settings (goose-shell-guard hook)"
        fi
      fi
    '';
  }))

  (lib.mkIf (isCloudbox || isDevbox) {
    systemd.user.services.breakglass-probe = {
      Unit.Description =
        if isCloudbox then
          "Weekly read-only tool-call smoke probe for goose-breakglass and agy-breakglass"
        else
          "Weekly read-only tool-call smoke probe for goose-breakglass and claude-breakglass";
      Service = {
        Type = "oneshot";
        TimeoutStartSec = 300;
        Nice = 10;
        Environment = [
          "BREAKGLASS_PROBE_HOST=${hostName}"
          "BREAKGLASS_PROBE_STATE=${config.home.homeDirectory}/.local/state/breakglass-probe"
          "BREAKGLASS_PROBE_ALERT=${driftAlert}"
          "BREAKGLASS_PROBE_GOOSE_BIN=${gooseBreakglass}/bin/goose-breakglass"
          "PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.bash ]}:/home/dev/.nix-profile/bin:/run/current-system/sw/bin"
        ] ++ lib.optionals isCloudbox [
          "BREAKGLASS_PROBE_SECONDARY=agy"
          "BREAKGLASS_PROBE_AGY_BIN=${agyBreakglass}/bin/agy-breakglass"
        ] ++ lib.optionals isDevbox [
          "BREAKGLASS_PROBE_SECONDARY=claude"
          "BREAKGLASS_PROBE_CLAUDE_BIN=${claudeBreakglass}/bin/claude-breakglass"
        ];
        ExecStart = "${breakglassProbe}/bin/breakglass-probe";
      };
    };

    systemd.user.timers.breakglass-probe = {
      Unit.Description = "Weekly break-glass recovery smoke probe";
      Timer = {
        OnCalendar = "Sun *-*-* 09:30:00";
        RandomizedDelaySec = "15m";
        Persistent = true;
      };
      Install.WantedBy = [ "timers.target" ];
    };
  })
])
