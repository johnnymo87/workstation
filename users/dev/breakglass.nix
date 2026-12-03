# Break-glass recovery tools behind Goose (epic workstation-i0hi, Phase 1):
#   1. goose-breakglass: isolated standalone Goose CLI (/var/lib/goose/recovery
#      on NixOS, pinned Goose on Darwin) with private GOOSE_PATH_ROOT and direct
#      Vertex via ADC (cloudbox/Mac) or cfp-shaper -> teamclaude (devbox).
#   2. pkgs.claude-code + claude-breakglass: stock heterogeneous CLI (Vertex
#      direct via ADC on cloudbox/Mac; direct Claude Max OAuth login on devbox),
#      sharing ~/.agents/AGENTS.md via ~/.claude/CLAUDE.md and ~/.agents/skills
#      via ~/.claude/skills (non-destructive activation so pre-existing files
#      never abort home-switch / pull-workstation).
#   3. breakglass-probe: weekly alert-only smoke test executing one read-only
#      tool call per wrapper (Linux systemd user timer on cloudbox & devbox;
#      cloudbox also pins BREAKGLASS_PROBE_CLAUDE_MODEL explicitly to match
#      claude-breakglass's Vertex default).
{ config, pkgs, lib, localPkgs, isDevbox, isCloudbox, isDarwin, ... }:

let
  gooseCli = pkgs.callPackage ../../pkgs/goose { };
  driftAlert = pkgs.callPackage ../../pkgs/opencode-drift-alert { };

  gooseBreakglass = pkgs.callPackage ../../pkgs/goose-breakglass {
    hostMode = if isDevbox then "devbox" else "vertex";
    pinnedGooseBin = "${gooseCli}/bin/goose";
  };

  claudeBreakglass = pkgs.callPackage ../../pkgs/claude-breakglass {
    claudeCode = localPkgs.claude-code;
    hostMode = if isDevbox then "max" else "vertex";
  };

  breakglassProbe = pkgs.callPackage ../../pkgs/breakglass-probe { };

  hostName = if isCloudbox then "cloudbox" else if isDevbox then "devbox" else "darwin";
in
lib.mkIf (isCloudbox || isDevbox || isDarwin) (lib.mkMerge [
  {
    home.packages = [
      localPkgs.claude-code
      gooseBreakglass
      claudeBreakglass
      breakglassProbe
    ];

    # Share global instructions and skills with Claude Code without clobbering
    # pre-existing user files (home.file would abort activation on collision).
    home.activation.ensureClaudeBreakglassLinks = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      claude_dir="${config.home.homeDirectory}/.claude"
      run mkdir -p "$claude_dir"
      if [ ! -e "$claude_dir/CLAUDE.md" ] && [ ! -L "$claude_dir/CLAUDE.md" ]; then
        run cp --no-preserve=mode ${pkgs.writeText "claude-breakglass-md" "@~/.agents/AGENTS.md\n"} "$claude_dir/CLAUDE.md"
      fi
      if [ ! -e "$claude_dir/skills" ] && [ ! -L "$claude_dir/skills" ]; then
        run ln -s "${config.home.homeDirectory}/.agents/skills" "$claude_dir/skills"
      fi
    '';
  }

  (lib.mkIf (isCloudbox || isDevbox) {
    systemd.user.services.breakglass-probe = {
      Unit.Description = "Weekly read-only tool-call smoke probe for goose-breakglass and claude-breakglass";
      Service = {
        Type = "oneshot";
        TimeoutStartSec = 300;
        Nice = 10;
        Environment = [
          "BREAKGLASS_PROBE_HOST=${hostName}"
          "BREAKGLASS_PROBE_STATE=${config.home.homeDirectory}/.local/state/breakglass-probe"
          "BREAKGLASS_PROBE_ALERT=${driftAlert}"
          "BREAKGLASS_PROBE_GOOSE_BIN=${gooseBreakglass}/bin/goose-breakglass"
          "BREAKGLASS_PROBE_CLAUDE_BIN=${claudeBreakglass}/bin/claude-breakglass"
          "PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.bash ]}:/home/dev/.nix-profile/bin:/run/current-system/sw/bin"
        ] ++ lib.optional isCloudbox "BREAKGLASS_PROBE_CLAUDE_MODEL=claude-opus-5-5";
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
