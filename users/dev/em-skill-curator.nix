# Daily run of the eternal-machinery skill curator (devbox).
#
# The curator (eternal-machinery `bin/skill-curator`, agentos/curator_cli.py)
# reviews the skills the in-game characters wrote and opens ONE pull request
# against eternal-machinery (label `character-skills`, branch
# `curator/<profile>-<stamp>`). Beads: eternal-machinery-qpmfc.18.16.49.2.21
# (the first timer), .2.8 (the CLI), f4i0z (this one).
#
# HISTORY. The first timer (2026-11-17) opened drafts only Jonathan merged; it
# was held, then retired 2026-12-06 (workstation #1113). Jonathan, 2026-12-07:
# "I generally want the whole pipeline automated. If we're worried, we should add
# some extra safety eg invoking a special adversarial-reviewer-opus that knows to
# check tapes and tec-codex." So it is back, behind that gate
# (eternal-machinery #2537, agentos/fact_check.py).
#
# AUTO-MERGE BEHIND A FACT CHECK. Before the PR opens, a reviewer checks every
# claim about the game the change adds or alters against the tapes and tec-codex.
# A pass opens the PR ready on auto-merge (pinned to the checked commit). A hold
# (a contradiction, an unconfirmed shared claim, or no verdict) opens a DRAFT that
# only Jonathan releases, and the CLI exits 4: logged as "fact-check-held", no
# circuit breaker, since the open draft already stops the next runs (exit 3).
# This script never merges anything itself.
#
# BACKLOG. One run takes everything due (eternal-machinery bead 467x2): the curator
# works as one goose session in bin/goose-sandbox over every skill due, bounded by its
# --budget (200m), then one fact-checked PR. A session cut short by the budget opens a
# partial PR from its last checked copy, and the rest waits a day.
#
# SPEND. Goose sessions through the 3457 model proxy plus one opus fact check per
# run, and only when a skill is due. Nothing
# due means no model call at all. While a curator PR for the profile is still
# open the CLI refuses (exit 3) before any model call; that is NORMAL and is
# logged as success here.
#
# WHERE IT RUNS. From the eternal-machinery primary root, the read-only main
# checkout kept at origin/main (same convention as em-drift-detector.nix). The
# curator only runs `git fetch origin main` there and adds/removes a throwaway
# `git worktree` (under $TMPDIR); it never edits the root's working tree. If the
# root, the AgentOS venv python or bin/skill-curator is missing the script logs
# why and exits 0, so a half-provisioned host does not leave a failed unit.
#
# NEEDS (all local to devbox, nothing is read from or written to them here):
#   - AgentOS DB   AGENTOS_DB_URL (curator default: postgresql on 127.0.0.1:5434), read only
#   - OAuth proxy  AGENTOS_PROXY_BASE_URL (the live stack proxy, http://127.0.0.1:4318)
#   - codex        CODEX_URL (curator default: http://localhost:4010)
#   - SSH key      the push (and the root's fetch) goes over SSH: origin is
#                  git@github.com:..., the key comes from the ssh config. No
#                  token is involved in git.
#   - GH_TOKEN     read from the sops secret /run/secrets/github_api_token the way
#                  disk-cleanup.nix does (systemd user units get a minimal env);
#                  used by `gh` only (pr list, label create, pr create).
#                  Exported into the process only, never printed.
# Those three URLs are the CLI's own defaults; set them in the unit only if the
# stack moves.
#
# GUARDS, in order (each skips with exit 0 and a status.json outcome; none of
# them spends a model call):
#   busy          another run holds $STATE_DIR/lock (flock -n)
#   held          circuit breaker: $STATE_DIR/hold exists (see below)
#   fetch-failed  `git fetch origin main` in the root failed
#   stale-root    the root's agentos/, agent_spec/, bin/skill-curator,
#                 bin/goose-sandbox, scripts/skill_auditor/relay.py,
#                 agent_skills/README.md, docs/rules/,
#                 scripts/docs/rules_bundle.py, docs/goals/ or
#                 scripts/docs/goals_bundle.py differ from origin/main or have local
#                 edits, i.e. the curator code on disk is not main's
#   stack-down    the AgentOS DB (127.0.0.1:5434), the OAuth proxy
#                 (127.0.0.1:4318), codex (localhost:4010) or the goose model
#                 proxy (127.0.0.1:3457) does not accept a
#                 TCP connection (overridable for tests: EM_SKILL_CURATOR_DB_ADDR,
#                 _PROXY_ADDR, _CODEX_ADDR as host:port)
#
# CIRCUIT BREAKER. After a run that may have spent money and left something to
# look at (exit 4, a timeout 124/137, or exit 1 with a new run folder under
# ${XDG_DATA_HOME:-$HOME/.local/share}/eternal-machinery/curator/), the script
# writes $STATE_DIR/hold (outcome, exit code, run folder) and every later run
# logs HELD and exits 0 until someone looks at the folder and removes the file.
# That bounds a failing curator to one bad run, not one per day.
#
# RUNNING BY HAND. Use `systemctl --user start em-skill-curator`, not the script
# directly: the unit gives it the same env, memory cap and timeout as the timer,
# and the lock and the hold apply either way. The first run after this lands
# should be supervised that way (watch `journalctl --user -fu em-skill-curator`).
#
# LEFTOVERS. SIGKILL or a host shutdown mid-run can leave a /tmp/curator-pr-*
# worktree and a local curator/<profile>-* branch registered in the root's .git.
# They are harmless; `git -C ~/projects/eternal-machinery worktree prune` and
# `git branch -D <branch>` clean them.
#
# HELD DRAFT ALERT. An open PR that is a draft (a fact-check hold) waits for Jonathan, so
# every night exits 3 until he releases it. On exit 3, and on exit 4 (a draft opened tonight), this script runs
# em-curator-held-alert (em-curator-held-alert.nix), which sends one swarm message to
# stall-watch's coordinator naming the held draft(s). Never fatal.
#
# Needs a devbox rebuild (home-manager switch) to take effect.
{ config, pkgs, lib, isDevbox, ... }:

lib.mkIf isDevbox {
  home.file.".local/bin/em-skill-curator" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -uo pipefail

      # External commands the curator shells out to (agentos/curator_cli.py and
      # agentos/main_tree.py): git (fetch, worktree, switch, add, commit, push,
      # show, ls-tree, merge-base, status), gh (pr list/create/...), plus `env`
      # and friends for bin/skill-curator's shebang and mkdtemp/rm.
      PATH="${lib.makeBinPath [
        pkgs.coreutils
        pkgs.bash
        pkgs.git
        pkgs.gh
        pkgs.gnutar
        pkgs.gnugrep
        pkgs.gnused
        pkgs.util-linux
        # bin/goose-sandbox (eternal-machinery bead 467x2): the curator's model work is
        # goose sessions in bwrap. goose itself comes from ~/.nix-profile/bin.
        pkgs.bubblewrap
        pkgs.curl
      ]}:$HOME/.nix-profile/bin:$PATH"

      ROOT="$HOME/projects/eternal-machinery"
      PROFILE="''${EM_SKILL_CURATOR_PROFILE:-warrior_f}"
      # The run bounds itself (bin/skill-curator run --budget, 200m by default): one
      # session over every skill due, then one fact-checked PR.
      RUN_TIMEOUT="''${EM_SKILL_CURATOR_TIMEOUT:-230m}"
      STATE_DIR="$HOME/.local/state/em-skill-curator"
      STATUS_FILE="$STATE_DIR/status.json"
      HOLD_FILE="$STATE_DIR/hold"
      LOCK_FILE="$STATE_DIR/lock"
      RUN_ROOT="''${XDG_DATA_HOME:-$HOME/.local/share}/eternal-machinery/curator"
      DB_ADDR="''${EM_SKILL_CURATOR_DB_ADDR:-127.0.0.1:5434}"
      PROXY_ADDR="''${EM_SKILL_CURATOR_PROXY_ADDR:-127.0.0.1:4318}"
      CODEX_ADDR="''${EM_SKILL_CURATOR_CODEX_ADDR:-localhost:4010}"
      # The model proxy the goose sessions reach through the sandbox relay.
      GOOSE_PROXY_ADDR="''${EM_SKILL_CURATOR_GOOSE_PROXY_ADDR:-127.0.0.1:3457}"
      # The curator's own code, rules and goals; the root must match origin/main here.
      WATCHED=(agentos agent_spec bin/skill-curator bin/goose-sandbox scripts/skill_auditor/relay.py agent_skills/README.md docs/rules scripts/docs/rules_bundle.py docs/goals scripts/docs/goals_bundle.py)

      log() { echo "[em-skill-curator] $(date '+%Y-%m-%d %H:%M:%S') $*"; }

      mkdir -p "$STATE_DIR"

      json_escape() {
        local v="$1"
        v="''${v//\\/\\\\}"; v="''${v//\"/\\\"}"
        printf '%s' "$v"
      }

      write_status() {
        # args: exit_code outcome note [run_folder]
        local code="$1" outcome="$2" note="$3" folder="''${4:-}" ts n f extra=""
        ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        n="$(json_escape "$note")"
        if [ -n "$folder" ]; then
          f="$(json_escape "$folder")"
          extra="  \"run_folder\": \"$f\","$'\n'
        fi
        # Hand-rolled JSON (no jq dep); written atomically.
        cat > "$STATUS_FILE.tmp" <<EOF
      {
        "timestamp": "$ts",
        "profile": "$PROFILE",
        "exit_code": $code,
        "outcome": "$outcome",
      ''${extra}  "note": "$n"
      }
      EOF
        mv -f "$STATUS_FILE.tmp" "$STATUS_FILE"
      }

      # Whole body under one lock: fd 9 is held until this script exits. It is
      # closed (9>&-) for the commands that may leave a daemon behind (ssh), so
      # a straggler can never keep the lock after the run is over.
      exec 9> "$LOCK_FILE"
      if ! flock -n 9; then
        log "BUSY: another run holds $LOCK_FILE; exiting."
        write_status 0 "busy" "another run holds the lock"
        exit 0
      fi

      # Circuit breaker: a previous bad run left a hold; do nothing until a
      # human has looked at its folder and removed the file.
      if [ -e "$HOLD_FILE" ]; then
        held_outcome="$(sed -n 's/^outcome=//p' "$HOLD_FILE" | head -n 1)"
        held_folder="$(sed -n 's/^run_folder=//p' "$HOLD_FILE" | head -n 1)"
        log "HELD: last run ''${held_outcome:-unknown}, folder ''${held_folder:-unknown}. Remove $HOLD_FILE to resume."
        case "$held_folder" in unknown|"") held_folder="" ;; esac
        write_status 0 "held" "last run ''${held_outcome:-unknown}; remove $HOLD_FILE to resume" "$held_folder"
        exit 0
      fi

      # em-persona-curator (08:30 UTC) runs from this same root and imports from it as
      # it goes, so the fast-forward below must not move the checkout under it. Its
      # lock is held for its whole run: wait for it, at most 60m, then skip the night.
      PERSONA_LOCK="$HOME/.local/state/em-persona-curator/lock"
      if [ -e "$PERSONA_LOCK" ]; then
        exec 8< "$PERSONA_LOCK"
        if ! flock -s -w 3600 8; then
          log "BUSY: em-persona-curator still holds $PERSONA_LOCK after 60m; skipping tonight."
          write_status 0 "busy" "em-persona-curator still running after 60m"
          exit 0
        fi
        exec 8<&-
      fi

      PY="$ROOT/.devenv/state/agentos-venv/bin/python"
      CLI="$ROOT/bin/skill-curator"
      if [ ! -d "$ROOT" ]; then
        log "SKIP: $ROOT does not exist; nothing to run."
        write_status 0 "skip" "root missing"
        exit 0
      fi
      if [ ! -x "$PY" ]; then
        log "SKIP: AgentOS venv python missing: $PY (build it with bin/agentos-venv)."
        write_status 0 "skip" "venv python missing"
        exit 0
      fi
      if [ ! -x "$CLI" ]; then
        log "SKIP: $CLI missing or not executable (root not yet at a commit that has the curator?)."
        write_status 0 "skip" "bin/skill-curator missing"
        exit 0
      fi

      # Is the curator code on disk main's? Fetch (SSH), then compare only the
      # paths the curator runs from. A failed fetch skips: we cannot tell.
      if ! timeout 120 git -C "$ROOT" fetch --quiet origin main 9>&-; then
        log "SKIP: git fetch origin main failed in $ROOT; cannot tell whether the root is current."
        write_status 0 "fetch-failed" "git fetch origin main failed"
        exit 0
      fi
      # Keep the root current, as em-journal-curator does: a fast-forward of main
      # only, with no hooks. Nothing is reset, stashed or cleaned.
      if [ "$(git -C "$ROOT" symbolic-ref --short -q HEAD)" = main ]; then
        git -C "$ROOT" -c core.hooksPath=/dev/null merge --ff-only --quiet origin/main >/dev/null 2>&1 9>&- \
          || log "WARN: the root could not be fast-forwarded (local commits or edits in the way)."
      fi
      # The fact check gates the merge; without it this run must not happen.
      if [ ! -f "$ROOT/agentos/fact_check.py" ]; then
        log "SKIP: the root has no agentos/fact_check.py yet (eternal-machinery #2537 not merged)."
        write_status 0 "skip" "fact check not on main yet"
        exit 0
      fi
      if ! git -C "$ROOT" diff --quiet HEAD origin/main -- "''${WATCHED[@]}" \
         || [ -n "$(git -C "$ROOT" status --porcelain -- "''${WATCHED[@]}")" ]; then
        log "SKIP: $ROOT is stale: ''${WATCHED[*]} differ from origin/main or have local edits."
        write_status 0 "stale-root" "root differs from origin/main in the curator's paths"
        exit 0
      fi

      # Is the stack up? A closed port means a skip, not a run folder and not
      # spend. Plain bash /dev/tcp, bounded to 3s each.
      probe() {
        local addr="$1"
        # shellcheck disable=SC2016  # $1/$2 belong to the inner bash, on purpose
        timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "''${addr%:*}" "''${addr##*:}" 2>/dev/null
      }
      down=""
      for pair in "AgentOS-DB=$DB_ADDR" "OAuth-proxy=$PROXY_ADDR" "codex=$CODEX_ADDR" "goose-proxy=$GOOSE_PROXY_ADDR"; do
        if ! probe "''${pair#*=}"; then
          down="$down ''${pair%%=*}(''${pair#*=})"
        fi
      done
      if [ -n "$down" ]; then
        log "SKIP: stack down, not accepting connections:$down."
        write_status 0 "stack-down" "not reachable:$down"
        exit 0
      fi

      # systemd user units inherit a minimal env; give gh the token, as
      # disk-cleanup.nix does. Git's push uses SSH and needs none. Never echoed.
      GH_TOKEN_FILE="/run/secrets/github_api_token"
      if [ -r "$GH_TOKEN_FILE" ]; then
        GH_TOKEN="$(cat "$GH_TOKEN_FILE")"
        export GH_TOKEN
      else
        log "WARN: $GH_TOKEN_FILE not readable; gh (pr list, label create, pr create) will fail unless gh is logged in."
      fi

      # Only this curator's folders: the journal curator's (journal-*) share the root.
      list_runs() { { ls -1A "$RUN_ROOT" 2>/dev/null || true; } | { grep "^$PROFILE-" || true; } | LC_ALL=C sort; }
      before="$(list_runs)"

      log "running: bin/skill-curator run --profile $PROFILE (timeout $RUN_TIMEOUT)"
      # SIGINT first so the CLI's cleanup (throwaway worktree + branch) runs;
      # SIGKILL only if it does not exit within 60s.
      timeout --signal=INT --kill-after=60 "$RUN_TIMEOUT" "$CLI" run --profile "$PROFILE" 9>&-
      code=$?

      # A run folder that appeared during the run, if any (the newest by name).
      after="$(list_runs)"
      new_name="$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep -v '^$' | tail -n 1 || true)"
      new_run=""
      [ -n "$new_name" ] && new_run="$RUN_ROOT/$new_name"

      hold() {
        # args: outcome. Trip the breaker; the next runs log HELD and stop.
        {
          echo "outcome=$1"
          echo "exit_code=$code"
          echo "run_folder=''${new_run:-unknown}"
          echo "timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        } > "$HOLD_FILE"
        log "HOLD written: $HOLD_FILE (outcome $1, exit $code, folder ''${new_run:-unknown}). Remove it to resume."
      }

      case "$code" in
        0)
          log "OK: curator finished (done, or nothing due)."
          write_status "$code" "ok" "done or nothing due" "$new_run"
          exit 0
          ;;
        3)
          log "OK: a curator PR for $PROFILE is still open; refused by design (exit 3), nothing to do."
          write_status "$code" "pr-open" "curator PR still open" "$new_run"
          # A held (draft) PR waits for Jonathan: tell him, once a night. Never fatal.
          "$HOME/.local/bin/em-curator-held-alert" skill-curator character-skills "$new_run" || true
          exit 0
          ;;
        1)
          log "FAIL: a curator command failed (exit 1); see output above."
          write_status "$code" "failed" "a command failed" "$new_run"
          # A run folder means the model ran (spend) and left work to inspect.
          [ -n "$new_run" ] && hold "failed"
          ;;
        2)
          log "FAIL: bad input (exit 2); see output above."
          write_status "$code" "bad-input" "bad input or missing venv" "$new_run"
          ;;
        4)
          if [ -n "$new_run" ] && [ -f "$new_run/fact-check.json" ]; then
            log "HELD BY THE FACT CHECK: a draft PR is open for Jonathan; see $new_run/fact-check.json."
            write_status "$code" "fact-check-held" "draft PR held by the fact check" "$new_run"
            "$HOME/.local/bin/em-curator-held-alert" skill-curator character-skills "$new_run" opened || true
            exit 0
          fi
          log "FAIL: no usable patch from the model (exit 4)."
          write_status "$code" "no-patch" "no usable patch" "$new_run"
          hold "no-patch"
          ;;
        124|137)
          log "FAIL: timed out after $RUN_TIMEOUT (exit $code)."
          write_status "$code" "timeout" "timed out after $RUN_TIMEOUT" "$new_run"
          hold "timeout"
          ;;
        *)
          log "FAIL: unexpected exit $code."
          write_status "$code" "failed" "unexpected exit code" "$new_run"
          ;;
      esac
      exit "$code"
    '';
  };

  systemd.user.services.em-skill-curator = {
    Unit = {
      Description = "Run the eternal-machinery skill curator (one character-skills PR, auto-merge behind its fact check)";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/em-skill-curator";
      StandardOutput = "journal";
      StandardError = "journal";
      TimeoutStartSec = "300min";
      MemoryMax = "4G";
      MemorySwapMax = "0";
      Nice = 10;
      Environment = [
        "HOME=%h"
        "PATH=${pkgs.git}/bin:/run/current-system/sw/bin"
      ];
    };
  };

  # Daily at 09:30 UTC: clear of the journal curator (03:00), the skills auditor
  # (Sunday 05:00), and the busy times around 00:00, 03:05, 07:15 to 08:05 and
  # 12:07. Persistent so a missed run (host off) fires on boot.
  systemd.user.timers.em-skill-curator = {
    Unit = {
      Description = "eternal-machinery skill curator timer";
    };
    Timer = {
      OnCalendar = "*-*-* 09:30:00 UTC";
      Persistent = true;
      RandomizedDelaySec = "10min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };
}
