# Weekly run of the eternal-machinery skills auditor (devbox).
#
# The skills auditor (eternal-machinery `bin/skill-auditor`, design
# docs/plans/2026-12-07-skills-auditor-design.md, bead eternal-machinery-o5ima.1)
# checks every character skill (agent_skills/, agent_skills_private/) and the
# strategic tier (.agents/skills/tec-knowledge) for duplication, coherence and
# the skill-writing rules. A headless goose agent works in a bubblewrap sandbox;
# the wrapper does every git, gh and bd step itself and opens ONE pull request
# labelled `skills-audit` with auto-merge on. Findings that need Jonathan go to
# stall-watch's coordinator by a pigeon swarm message and to one open bead.
# Jonathan, 2026-12-07: "a second curator whose job it is to regularly check all
# skills for accidental duplication, overall coherences, and adherance to
# guidelines", and on moving it here beside em-journal-curator: "Yes please".
#
# It replaces the hand-installed em-skill-auditor-hand.{service,timer} in
# ~/.config/systemd/user, which is removed once this unit is active.
#
# WHERE IT RUNS. origin/main's bin/skill-auditor, read with `git show` after a
# fetch, so a merge to the wrapper takes effect at the next run without
# touching the root's working tree. The wrapper adds and removes a throwaway
# worktree of its own.
#
# NEEDS: the model proxy (ANTHROPIC_HOST, 127.0.0.1:3457), goose and python3 on
# PATH, the repo's devenv venv (EM_PY), SSH for git, gh, bd, pigeon on
# 127.0.0.1:4731 with /run/secrets/pigeon_daemon_auth_token.
#
# SPEND. One claude-opus-5-5 agent run a week, about 300-600K input tokens. An
# open skills-audit PR skips the run before any model call.
#
# HOLD: touch ~/.local/state/em-skill-auditor/hold. Status:
# ~/.local/state/em-skill-auditor/status.json. RUNNING BY HAND:
# `systemctl --user start em-skill-auditor`.
#
# Needs a devbox rebuild (home-manager switch) to take effect.
{ config, pkgs, lib, isDevbox, ... }:

lib.mkIf isDevbox {
  home.file.".local/bin/em-skill-auditor" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail

      ROOT="''${EM_ROOT:-$HOME/projects/eternal-machinery}"
      STATE_DIR="$HOME/.local/state/em-skill-auditor"
      mkdir -p "$STATE_DIR"

      # systemd user units inherit a minimal env; give gh the token, as
      # em-journal-curator does. The sandbox clears the environment, so the
      # model never sees it. Never echoed.
      GH_TOKEN_FILE="/run/secrets/github_api_token"
      if [ -r "$GH_TOKEN_FILE" ]; then
        GH_TOKEN="$(cat "$GH_TOKEN_FILE")"
        export GH_TOKEN
      fi

      timeout 120 git -C "$ROOT" fetch --quiet origin main
      git -C "$ROOT" show origin/main:bin/skill-auditor > "$STATE_DIR/skill-auditor.tmp"
      mv -f "$STATE_DIR/skill-auditor.tmp" "$STATE_DIR/skill-auditor"
      export EM_ROOT="$ROOT"
      exec ${pkgs.bash}/bin/bash "$STATE_DIR/skill-auditor" run
    '';
  };

  systemd.user.services.em-skill-auditor = {
    Unit = {
      Description = "Run the eternal-machinery skills auditor (one skills-audit PR, auto-merge)";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/em-skill-auditor";
      StandardOutput = "journal";
      StandardError = "journal";
      TimeoutStartSec = "60min";
      MemoryMax = "3G";
      MemorySwapMax = "0";
      Nice = 10;
      Environment = [
        "HOME=%h"
        "PATH=${lib.makeBinPath [ pkgs.git pkgs.gh pkgs.curl pkgs.coreutils pkgs.util-linux ]}:%h/.nix-profile/bin:/run/current-system/sw/bin"
        "ANTHROPIC_HOST=http://127.0.0.1:3457"
        "ANTHROPIC_API_KEY="
        "BWRAP=${pkgs.bubblewrap}/bin/bwrap"
      ];
    };
  };

  # Weekly, Sunday 05:00 UTC: two hours after the journal curator (03:00 UTC),
  # so a book it rewrote is audited the same morning. Persistent so a missed
  # week fires on boot; an open skills-audit PR makes a doubled run harmless.
  systemd.user.timers.em-skill-auditor = {
    Unit = {
      Description = "eternal-machinery skills auditor timer";
    };
    Timer = {
      OnCalendar = "Sun *-*-* 05:00:00 UTC";
      Persistent = true;
      RandomizedDelaySec = "10min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };
}
