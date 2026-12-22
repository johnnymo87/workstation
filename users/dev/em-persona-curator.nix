# Weekly run of the eternal-machinery persona curator (devbox).
#
# WEEKLY, NOT NIGHTLY. Jonathan, 2026-12-22: "yes let's switch to weekly." and "let's give it
# permission to change more things but let's ask it not to auto-merge. with the weekly cadance,
# i'll have more time to get to it and review it." Eleven nightly runs (12-11 to 12-21) cost
# about $7 a night and arm M did not move (eternal-machinery bead 2ngio).
#
# The persona bench and its curator (eternal-machinery `bin/persona-curator`,
# agentos/persona_curator_cli.py, bead v1oq7, docs/plans/2026-12-11-persona-ethos.md
# section 5) play every case of the RP-offer bench once on the character text of
# origin/main (arm M), write a dated report, and run one curator session that may
# change the bench's cases and each character's WHO YOU ARE WITH PEOPLE passage and
# VOICE line. A text change is benched as arm E against arm M first. At most ONE pull
# request opens (label `persona-curator`, branch `persona-curator/<profile>-<stamp>`).
#
# NO AUTO-MERGE. Every PR opens ready for Jonathan's review and waits for him (eternal-machinery
# bead lq1gv; from 12-14 to 12-22 it auto-merged behind the fact check and the bar). A hold
# (fact check, bar, a changed HOW YOUR TURN WORKS) is stated first in its body and its title
# says HELD. A change measured worse is opened as a draft and closed at once with its reason
# (eternal-machinery #3214). While one is open the next run still benches (the reports are the
# point) and opens nothing.
#
# SPEND. About $4 to $5 on a run with nothing to change (31 conversations and the
# judge), plus the curator session, plus about $5 on a run that proposes a text change
# (arm E alone, one conversation a case, set against tonight's own arm M: its transcripts
# and verdicts are reused, so arm M is not paid for twice). The CLI caps the bench at $12
# and the bench of a text change at $10 (tokens at 3.0M a dollar, enforced by the bench's
# own Budget). Jonathan approved a standing ~$10 a night (12-11); weekly it is ~$10 a week.
#
# STOP FILE. `touch /home/dev/bench-runs/STOP-PERSONA-CURATOR` (a second stop file, for
# this bench only) stops the run before its next model call (resumable, exit 5, no hold).
# The machine-wide STOP-REAL-CALLS is
# deliberately NOT read: it is the operator's brake for ad hoc runs, and this is a standing,
# approved spend (agentos/persona_curator_cli.py says why). `bin/persona-curator
# --honour-global-stop` would read it too; this unit does not pass it.
#
# REVIEW ALERT. Every open persona-curator PR waits for Jonathan, so every later run exits 3
# until he merges or closes it. After a run that exits 0 (it may have opened one), and on exit 3,
# this script runs em-curator-held-alert (em-curator-held-alert.nix) with `all`, which sends one
# swarm message to stall-watch's coordinator naming every open persona-curator PR, ready or
# draft. Never fatal.
#
# NEEDS (all local to devbox):
#   - AgentOS DB   read only, once, for the bases (kept under the run root after)
#   - OAuth proxy  127.0.0.1:4318, for the fact check
#   - bench proxy  127.0.0.1:4319, the scratch proxy with PROXY_COUNT_PARITY=1 (agentos/README.md).
#                  The bench refuses any other and writes a `bench/<name>` spend row per call.
#                  This unit does not start it: it skips when 4319 does not answer.
#   - goose proxy  127.0.0.1:3457 and codex 127.0.0.1:4010, for the curator session
#   - SSH key and GH_TOKEN as for em-skill-curator.
#
# GUARDS, in order (each skips with exit 0 and a status.json outcome; none spends):
#   busy, stopped (the stop file), fetch-failed, stale-root, stack-down (any of the five
#   addresses above).
#
# CIRCUIT BREAKER, SESSION ONLY. After exit 4 (no usable result, or the repo's tests fail
# on it), 6 (a stage spent its cap), a timeout, or exit 1 with tonight's folder in place,
# the script writes $STATE_DIR/hold. While it exists every run is HELD: it runs
# `persona-curator bench` (the night's bench and report, no session, no PR) with
# `--note` carrying the hold's reason into that night's report.md, and goes on doing so
# every night until someone looks and removes the file. The hold stops the curator, never
# the bench. Exit 3 (a persona-curator PR is open) and 5 (stopped) are normal.
#
# RUNNING BY HAND. `systemctl --user start em-persona-curator`, so it has the same env,
# memory cap and timeout as the timer. The first run should be supervised
# (`journalctl --user -fu em-persona-curator`). `bin/persona-curator bench --run-root DIR`
# alone is the bench with no curator.
#
# Needs a devbox rebuild (home-manager switch) to take effect. Add
# `./em-persona-curator.nix` to the imports of users/dev/home.nix, beside
# `./em-skill-curator.nix`.
{ config, pkgs, lib, isDevbox, ... }:

lib.mkIf isDevbox {
  home.file.".local/bin/em-persona-curator" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -uo pipefail

      PATH="${lib.makeBinPath [
        pkgs.coreutils
        pkgs.bash
        pkgs.git
        pkgs.gh
        pkgs.gnutar
        pkgs.gnugrep
        pkgs.gnused
        pkgs.util-linux
        pkgs.bubblewrap
        pkgs.curl
      ]}:$HOME/.nix-profile/bin:$PATH"

      ROOT="$HOME/projects/eternal-machinery"
      PROFILE="''${EM_PERSONA_CURATOR_PROFILE:-warrior_f}"
      # A night with a text change is the long one: the bench, a session of up to 45m, then
      # 31 conversations on the new text, each judged. The CLI bounds its own session
      # (--budget 150m). A held night runs the bench only.
      RUN_TIMEOUT="''${EM_PERSONA_CURATOR_TIMEOUT:-330m}"
      BENCH_TIMEOUT="''${EM_PERSONA_CURATOR_BENCH_TIMEOUT:-120m}"
      STATE_DIR="$HOME/.local/state/em-persona-curator"
      STATUS_FILE="$STATE_DIR/status.json"
      HOLD_FILE="$STATE_DIR/hold"
      LOCK_FILE="$STATE_DIR/lock"
      STOP_FILE="''${EM_PERSONA_CURATOR_STOP_FILE:-/home/dev/bench-runs/STOP-PERSONA-CURATOR}"
      RUN_ROOT="''${XDG_DATA_HOME:-$HOME/.local/share}/eternal-machinery/persona-curator"
      DB_ADDR="''${EM_PERSONA_CURATOR_DB_ADDR:-127.0.0.1:5434}"
      PROXY_ADDR="''${EM_PERSONA_CURATOR_PROXY_ADDR:-127.0.0.1:4318}"
      BENCH_PROXY_ADDR="''${EM_PERSONA_CURATOR_BENCH_PROXY_ADDR:-127.0.0.1:4319}"
      CODEX_ADDR="''${EM_PERSONA_CURATOR_CODEX_ADDR:-localhost:4010}"
      GOOSE_PROXY_ADDR="''${EM_PERSONA_CURATOR_GOOSE_PROXY_ADDR:-127.0.0.1:3457}"
      # The curator's own code, rules and goals; the root must match origin/main here.
      WATCHED=(agentos agent_spec bin/persona-curator bin/goose-sandbox scripts/skill_auditor/relay.py agent_skills/README.md docs/rules scripts/docs/rules_bundle.py docs/goals scripts/docs/goals_bundle.py)

      log() { echo "[em-persona-curator] $(date '+%Y-%m-%d %H:%M:%S') $*"; }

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

      exec 9> "$LOCK_FILE"
      if ! flock -n 9; then
        log "BUSY: another run holds $LOCK_FILE; exiting."
        write_status 0 "busy" "another run holds the lock"
        exit 0
      fi

      # A hold gates the curator's session, never the bench (see the header). It is read
      # here and acted on at the run, after the same guards as any night.
      held=0
      hold_note=""
      if [ -e "$HOLD_FILE" ]; then
        held=1
        held_outcome="$(sed -n 's/^outcome=//p' "$HOLD_FILE" | head -n 1)"
        held_folder="$(sed -n 's/^run_folder=//p' "$HOLD_FILE" | head -n 1)"
        hold_note="Held: the last run ended ''${held_outcome:-unknown} (folder ''${held_folder:-unknown}), so tonight ran the bench only and no curator session. Remove $HOLD_FILE to resume the curator."
        log "HELD: $hold_note"
      fi

      # The run's own stop file, and only it (see the header).
      if [ -e "$STOP_FILE" ]; then
        log "STOPPED: $STOP_FILE exists; nothing started."
        write_status 0 "stopped" "$STOP_FILE exists"
        exit 0
      fi

      PY="$ROOT/.devenv/state/agentos-venv/bin/python"
      CLI="$ROOT/bin/persona-curator"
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

      if ! timeout 120 git -C "$ROOT" fetch --quiet origin main 9>&-; then
        log "SKIP: git fetch origin main failed in $ROOT; cannot tell whether the root is current."
        write_status 0 "fetch-failed" "git fetch origin main failed"
        exit 0
      fi
      if [ "$(git -C "$ROOT" symbolic-ref --short -q HEAD)" = main ]; then
        git -C "$ROOT" -c core.hooksPath=/dev/null merge --ff-only --quiet origin/main >/dev/null 2>&1 9>&- \
          || log "WARN: the root could not be fast-forwarded (local commits or edits in the way)."
      fi
      if [ ! -x "$CLI" ]; then
        log "SKIP: $CLI missing (the persona curator is not on the root's main yet)."
        write_status 0 "skip" "bin/persona-curator missing"
        exit 0
      fi
      if ! git -C "$ROOT" diff --quiet HEAD origin/main -- "''${WATCHED[@]}" \
         || [ -n "$(git -C "$ROOT" status --porcelain -- "''${WATCHED[@]}")" ]; then
        log "SKIP: $ROOT is stale: ''${WATCHED[*]} differ from origin/main or have local edits."
        write_status 0 "stale-root" "root differs from origin/main in the curator's paths"
        exit 0
      fi

      probe() {
        local addr="$1"
        # shellcheck disable=SC2016  # $1/$2 belong to the inner bash, on purpose
        timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "''${addr%:*}" "''${addr##*:}" 2>/dev/null
      }
      down=""
      for pair in "AgentOS-DB=$DB_ADDR" "OAuth-proxy=$PROXY_ADDR" "bench-proxy=$BENCH_PROXY_ADDR" "codex=$CODEX_ADDR" "goose-proxy=$GOOSE_PROXY_ADDR"; do
        if ! probe "''${pair#*=}"; then
          down="$down ''${pair%%=*}(''${pair#*=})"
        fi
      done
      if [ -n "$down" ]; then
        log "SKIP: stack down, not accepting connections:$down."
        write_status 0 "stack-down" "not reachable:$down"
        exit 0
      fi

      GH_TOKEN_FILE="/run/secrets/github_api_token"
      if [ -r "$GH_TOKEN_FILE" ]; then
        GH_TOKEN="$(cat "$GH_TOKEN_FILE")"
        export GH_TOKEN
      else
        log "WARN: $GH_TOKEN_FILE not readable; gh (pr list, label create, pr create) will fail unless gh is logged in."
      fi

      night="$RUN_ROOT/$(date -u '+%Y-%m-%d')"
      if [ "$held" = 1 ]; then
        log "running: bin/persona-curator bench (held; timeout $BENCH_TIMEOUT)"
        timeout --signal=INT --kill-after=60 "$BENCH_TIMEOUT" "$CLI" bench --run-root "$RUN_ROOT" --note "$hold_note" 9>&-
        code=$?
        new_run=""
        [ -d "$night" ] && new_run="$night"
        case "$code" in
          0)
            log "HELD: the bench ran and its report carries the hold's reason; no session."
            write_status 0 "held" "bench ran; $hold_note" "$new_run"
            exit 0
            ;;
          5)
            log "STOPPED: the stop file asked the run to stop (exit 5); the same command resumes."
            write_status 5 "stopped" "stopped by $STOP_FILE (held)" "$new_run"
            exit 0
            ;;
          *)
            # The hold file stays as it is. The bench failing is its own failure and tomorrow
            # runs the bench again.
            log "FAIL: the held night's bench exited $code; see output above."
            write_status "$code" "held-bench-failed" "the bench exited $code (held)" "$new_run"
            exit "$code"
            ;;
        esac
      fi

      log "running: bin/persona-curator run --profile $PROFILE (timeout $RUN_TIMEOUT)"
      timeout --signal=INT --kill-after=60 "$RUN_TIMEOUT" "$CLI" run --profile "$PROFILE" --run-root "$RUN_ROOT" 9>&-
      code=$?
      new_run=""
      [ -d "$night" ] && new_run="$night"

      hold() {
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
          log "OK: the bench ran, and a PR is open or the curator proposed nothing."
          write_status "$code" "ok" "done" "$new_run"
          # The run may have opened a PR, ready or held; either waits for him: tell him today.
          "$HOME/.local/bin/em-curator-held-alert" persona-curator persona-curator "$new_run" opened all || true
          exit 0
          ;;
        3)
          log "OK: a persona-curator PR is still open for $PROFILE; tonight's bench ran, no session (exit 3)."
          write_status "$code" "pr-open" "persona-curator PR still open; bench ran" "$new_run"
          # Its PR still waits for Jonathan: tell him, once a run. Never fatal.
          "$HOME/.local/bin/em-curator-held-alert" persona-curator persona-curator "$new_run" skipped all || true
          exit 0
          ;;
        5)
          log "STOPPED: the stop file asked the run to stop (exit 5); the same command resumes."
          write_status "$code" "stopped" "stopped by $STOP_FILE" "$new_run"
          exit 0
          ;;
        6)
          log "FAIL: a stage spent its budget (exit 6); see the run folder."
          write_status "$code" "budget" "a stage spent its cap" "$new_run"
          hold "budget"
          ;;
        1)
          log "FAIL: a command failed (exit 1); see output above."
          write_status "$code" "failed" "a command failed" "$new_run"
          [ -n "$new_run" ] && hold "failed"
          ;;
        2)
          log "FAIL: bad input (exit 2); see output above."
          write_status "$code" "bad-input" "bad input or missing venv" "$new_run"
          ;;
        4)
          log "FAIL: no usable result from the curator, or the repo's tests fail on it (exit 4)."
          write_status "$code" "no-result" "no usable result" "$new_run"
          hold "no-result"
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

  systemd.user.services.em-persona-curator = {
    Unit = {
      Description = "Run the eternal-machinery persona bench and its curator (weekly; one persona-curator PR, for Jonathan's review, never auto-merged)";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/em-persona-curator";
      StandardOutput = "journal";
      StandardError = "journal";
      TimeoutStartSec = "340min";
      MemoryMax = "4G";
      MemorySwapMax = "0";
      Nice = 10;
      Environment = [
        "HOME=%h"
        "PATH=${pkgs.git}/bin:/run/current-system/sw/bin"
      ];
    };
  };

  # Weekly, Mondays at 08:30 UTC, before the skill curator (09:30) and clear of its `git merge
  # --ff-only` of the shared root, which a run still going at 09:30 would meet (it waits on this
  # run's lock). Persistent so a missed run (host off) fires on boot. RandomizedDelaySec keeps it
  # off the exact minute.
  systemd.user.timers.em-persona-curator = {
    Unit = {
      Description = "eternal-machinery persona curator timer";
    };
    Timer = {
      OnCalendar = "Mon *-*-* 08:30:00 UTC";
      Persistent = true;
      RandomizedDelaySec = "10min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };
}
