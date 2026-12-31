# Nightly run of the eternal-machinery journal curator (devbox).
#
# The journal curator (eternal-machinery `bin/journal-curator`,
# agentos/journal_curator_cli.py, runbook docs/runbooks/journal-curator.md)
# reads the characters' new journal pages, rewrites their books through the
# em-history-shell service's sync op, and opens ONE pull request labelled
# `curator-journal` on branch `journal-curator/<profile>-<stamp>` with
# auto-merge on. Jonathan, 2026-11-27: "auto-merge. they may reach her before
# merge."; 2026-11-28: "curator may rewrite" and "switch it on". Beads:
# eternal-machinery-xe9gl.151.3 and .7.
#
# SPEND. One goose session per character with new pages (bin/goose-sandbox,
# through the 3457 model proxy, eternal-machinery bead 467x2), plus a fact check
# for each skill patch, and nothing when there are no new pages. While a journal-curator PR of the profile is still open the CLI refuses
# (exit 3) before any model call; that is NORMAL and logged as success here.
#
# WHERE IT RUNS. From a checkout of its own, put at origin/main before every run
# (em-curator-tree.nix), with the Python venv of the primary root. The root, which
# the live stack boots from, is neither moved nor needed to be current. The CLI adds
# and removes a throwaway worktree for the PR.
#
# NEEDS: the AgentOS DB (127.0.0.1:5434), the OAuth proxy (127.0.0.1:4318), the
# em-history-shell socket (/run/em-history-shell/sock, which bin/journal-curator
# pings before anything else), SSH for git, and GH_TOKEN from
# /run/secrets/github_api_token for gh.
#
# GUARDS (each skips with exit 0 and a status.json outcome, no model call):
# busy, held (circuit breaker), fetch-failed, tree-failed (exit 1 before a run),
# stack-down (DB, proxy, the goose model proxy 127.0.0.1:3457 or the history
# shell socket).
#
# CIRCUIT BREAKER. After a run that may have spent and left something to look
# at (exit 4, a timeout, or exit 1 with a new run folder under
# ~/.local/share/eternal-machinery/curator/journal-*), $STATE_DIR/hold is
# written and later runs log HELD until someone removes it.
#
# DUE MODE (eternal-machinery bead xkmc4.1, Jonathan 2026-12-14 "(a) agreed"):
# em-journal-curator-due.timer runs this script every 10 minutes with
# EM_JOURNAL_CURATOR_MODE=due, and em-journal-curator-due.path starts it at once
# when AgentOS pokes after a quiet moment keeps a page (bead i4rti). It asks `bin/journal-curator due` which characters
# have new pages naming people (a quiet moment that met someone) before anything
# else, does nothing when nobody is due, and otherwise runs `run --due` for those
# characters under the same lock, hold and guards as the night, with its own status
# file (status-due.json) and its own hold (hold-due, which stops due mode only).
#
# HOW SOON (eternal-machinery bead qxhmj, Jonathan 2026-12-31: "everything about
# their long-term and short-term memory for socializing is available to them"). Due
# runs used to be 90 minutes apart and kept out of 01:45Z to 03:40Z, which are the
# evening hours she meets people in. A run is about $0.60 and its cursor passes what
# it read (a page a refusal or a silent fact check carries over never makes a run due by
# itself): they are 10 minutes apart now, at
# any hour. A run refused for an open PR (exit 3) spends nothing and does not count,
# so the next tick tries again. The night waits for a due run (LOCK_WAIT) and for its
# PR (PR_WAITS) where a due run would step aside.
#
# THE WEEKLY REBOOT (modules/weekly-reboot.nix; Tuesdays 08:30Z). Its `bin/host-reboot pre`
# looks once for a curator's lock and, when it finds one, skips devbox for the whole week. So on
# Tuesdays due mode starts nothing from 07:15Z to 09:15Z, not even a look (a run may take an
# hour), and the night is over by 08:15Z: it waits less, its run gets a smaller --budget, and
# it does not start with under 75 minutes left. What it does not read stays past the cursor
# for the next run, and a run that was cut short never trips the breaker. Test: test-em-journal-curator-reboot-slot.sh.
#
# RUNNING BY HAND: `systemctl --user start em-journal-curator`.
#
# Needs a devbox rebuild (home-manager switch) to take effect.
{ config, pkgs, lib, isDevbox, ... }:

lib.mkIf isDevbox {
  home.file.".local/bin/em-journal-curator" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -uo pipefail

      # External commands the curator shells out to (agentos/curator_cli.py and
      # agentos/main_tree.py): git (fetch, worktree, switch, add, commit, push,
      # show, ls-tree, merge-base, status), gh (pr list/create/...), plus `env`
      # and friends for bin/journal-curator's shebang and mkdtemp/rm.
      PATH="${lib.makeBinPath [
        pkgs.coreutils
        pkgs.bash
        pkgs.git
        pkgs.gh
        pkgs.gnutar
        pkgs.gnugrep
        pkgs.gnused
        pkgs.util-linux
        # bin/goose-sandbox (eternal-machinery bead 467x2): each character night is a
        # goose session in bwrap. goose itself comes from ~/.nix-profile/bin.
        pkgs.bubblewrap
        pkgs.curl
      ]}:$HOME/.nix-profile/bin:$PATH"

      ROOT="$HOME/projects/eternal-machinery"
      PROFILE="''${EM_JOURNAL_CURATOR_PROFILE:-warrior_f}"
      # The run bounds itself (bin/journal-curator run --budget, 150m by default):
      # a character it does not reach is left for the next night.
      # MODE: "night" (the 03:00Z timer) or "due" (every 10 minutes: only the
      # characters whose new journal rows name people, eternal-machinery bead
      # xkmc4.1, Jonathan 2026-12-14 "(a) agreed").
      MODE="''${EM_JOURNAL_CURATOR_MODE:-night}"
      if [ "$MODE" = due ]; then
        RUN_TIMEOUT="''${EM_JOURNAL_CURATOR_TIMEOUT:-60m}"
      else
        RUN_TIMEOUT="''${EM_JOURNAL_CURATOR_TIMEOUT:-180m}"
      fi
      STATE_DIR="$HOME/.local/state/em-journal-curator"
      if [ "$MODE" = due ]; then
        STATUS_FILE="$STATE_DIR/status-due.json"
      else
        STATUS_FILE="$STATE_DIR/status.json"
      fi
      # The night's hold stops both modes. A due run's failure writes its own
      # hold, which stops due mode only, so the night still runs.
      NIGHT_HOLD="$STATE_DIR/hold"
      if [ "$MODE" = due ]; then
        HOLD_FILE="$STATE_DIR/hold-due"
      else
        HOLD_FILE="$NIGHT_HOLD"
      fi
      # When the last due run started (epoch seconds): due runs are DUE_SPACING apart.
      LAST_DUE_RUN="$STATE_DIR/last-due-run"
      DUE_SPACING="''${EM_JOURNAL_CURATOR_DUE_SPACING:-600}"
      # When a due run last asked for the alert on an open PR: at most every 90 minutes.
      LAST_DUE_ALERT="$STATE_DIR/last-due-alert"
      # The night waits for a due run's lock, then for its open PR to merge, this many
      # times PR_WAIT_S. A due run waits for neither: the next tick is 10 minutes away.
      if [ "$MODE" = due ]; then LOCK_WAIT=0 PR_WAITS=0; else LOCK_WAIT=4200 PR_WAITS=4; fi
      PR_WAIT_S="''${EM_JOURNAL_CURATOR_PR_WAIT_S:-600}"
      LOCK_FILE="$STATE_DIR/lock"
      RUN_ROOT="''${XDG_DATA_HOME:-$HOME/.local/share}/eternal-machinery/curator"
      DB_ADDR="''${EM_JOURNAL_CURATOR_DB_ADDR:-127.0.0.1:5434}"
      PROXY_ADDR="''${EM_JOURNAL_CURATOR_PROXY_ADDR:-127.0.0.1:4318}"
      # The model proxy the goose sessions reach through the sandbox relay.
      GOOSE_PROXY_ADDR="''${EM_JOURNAL_CURATOR_GOOSE_PROXY_ADDR:-127.0.0.1:3457}"
      HS_SOCK="''${AGENTOS_HISTORY_SHELL_SOCKET:-/run/em-history-shell/sock}"
      log() { echo "[em-journal-curator $MODE] $(date '+%Y-%m-%d %H:%M:%S') $*"; }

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

      # The weekly reboot's slot, see the header. The clock is UTC whatever the host's zone.
      # EM_JOURNAL_CURATOR_CLOCK_OFFSET_S shifts it in the test.
      clock() { echo $(($(date +%s) + ''${EM_JOURNAL_CURATOR_CLOCK_OFFSET_S:-0})); }
      # Seconds until the night must be over: a week when today has no reboot ahead, 0 or
      # less inside the slot (Tuesday 08:15Z to 09:15Z).
      night_left() {
        local now day into
        now="$(clock)"
        day="$(date -u -d "@$now" +%u)"
        into=$((now % 86400))
        if [ "$day" = 2 ] && [ "$into" -lt 33300 ]; then
          echo $((29700 - into))
        else
          echo 604800
        fi
      }
      # 50 minutes of it are kept back for the fact checks and the PR (below, and the CLI's own).
      NIGHT_MIN_S=4500
      # Set to 1 when the slot shortened the run: what it then failed at may be the time.
      CUT=0
      if [ "$MODE" = due ]; then
        slot_s="$(clock)"
        if [ "$(date -u -d "@$slot_s" +%u)" = 2 ] && [ $((slot_s % 86400)) -ge 26100 ] && [ $((slot_s % 86400)) -lt 33300 ]; then
          log "SKIP: the weekly reboot's slot (Tuesday 07:15Z to 09:15Z)."
          write_status 0 "reboot-slot" "the weekly reboot's slot, Tuesday 07:15Z to 09:15Z"
          exit 0
        fi
      else
        most=$(($(night_left) - NIGHT_MIN_S))
        if [ "$most" -lt 0 ]; then
          log "SKIP: the weekly reboot is too near (Tuesday 08:30Z); the next run reads what is new."
          write_status 0 "reboot-slot" "the weekly reboot is too near"
          exit 0
        fi
        [ "$LOCK_WAIT" -gt "$most" ] && LOCK_WAIT="$most"
      fi

      # Whole body under one lock: fd 9 is held until this script exits. It is
      # closed (9>&-) for the commands that may leave a daemon behind (ssh), so
      # a straggler can never keep the lock after the run is over.
      exec 9> "$LOCK_FILE"
      if ! flock -w "$LOCK_WAIT" 9; then
        log "BUSY: another run holds $LOCK_FILE; exiting."
        write_status 0 "busy" "another run holds the lock"
        exit 0
      fi

      # Circuit breaker: a previous bad run left a hold; do nothing until a
      # human has looked at its folder and removed the file.
      if [ "$MODE" = due ] && [ -e "$NIGHT_HOLD" ]; then
        log "HELD: the night's hold $NIGHT_HOLD stops due mode too."
        write_status 0 "held" "the night's hold; remove $NIGHT_HOLD to resume"
        exit 0
      fi
      if [ -e "$HOLD_FILE" ]; then
        held_outcome="$(sed -n 's/^outcome=//p' "$HOLD_FILE" | head -n 1)"
        held_folder="$(sed -n 's/^run_folder=//p' "$HOLD_FILE" | head -n 1)"
        log "HELD: last run ''${held_outcome:-unknown}, folder ''${held_folder:-unknown}. Remove $HOLD_FILE to resume."
        case "$held_folder" in unknown|"") held_folder="" ;; esac
        write_status 0 "held" "last run ''${held_outcome:-unknown}; remove $HOLD_FILE to resume" "$held_folder"
        exit 0
      fi

      # bin/*-curator take their Python from here: the root's hash-locked venv.
      PY="$ROOT/.devenv/state/agentos-venv/bin/python"
      export AGENTOS_VENV_PYTHON="$PY"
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
      # Due mode: due runs start at most once in DUE_SPACING seconds. Then it asks the CLI
      # which characters are due (read only: the DB and her people book, no model, no run
      # folder), from the checkout as the last run left it, so a tick with nothing due
      # fetches nothing.
      if [ "$MODE" = due ]; then
        now_s="$(date +%s)"
        last_s="$(cat "$LAST_DUE_RUN" 2>/dev/null || echo 0)"
        case "$last_s" in ""|*[!0-9]*) last_s=0 ;; esac
        if [ $((now_s - last_s)) -lt "$DUE_SPACING" ]; then
          write_status 0 "cooldown" "the last due run started under $DUE_SPACING seconds ago"
          exit 0
        fi
        look="$("$HOME/.local/bin/em-curator-tree" journal --existing 9>&-)" || {
          log "SKIP: the curator's own checkout is missing and could not be made; see above."
          write_status 0 "tree-failed" "the curator's own checkout could not be made"
          exit 0
        }
        due_out="$(timeout 120 "$look/bin/journal-curator" due --profile "$PROFILE" 2>&1 9>&-)" || {
          log "SKIP: bin/journal-curator due failed: $(printf '%s' "$due_out" | tail -n 3 | tr '\n' ' ')"
          write_status 0 "due-failed" "bin/journal-curator due failed"
          exit 0
        }
        due_keys="$(printf '%s\n' "$due_out" | grep -E '^[a-z0-9][a-z0-9-]*$' || true)"
        if [ -z "$due_keys" ]; then
          write_status 0 "nothing-due" "no character is due"
          exit 0
        fi
        log "due: $(printf '%s' "$due_keys" | tr '\n' ' ')"
      fi

      # The code to run: this curator's own checkout, put at origin/main (never the root,
      # which the live stack boots from: em-curator-tree.nix).
      TREE="$("$HOME/.local/bin/em-curator-tree" journal 9>&-)"
      case "$?" in
        0) ;;
        10)
          log "SKIP: git fetch origin main failed; cannot tell what main's curator is."
          write_status 0 "fetch-failed" "git fetch origin main failed"
          exit 0
          ;;
        *)
          log "FAIL: the curator's own checkout could not be put at origin/main; see above."
          write_status 1 "tree-failed" "the curator's own checkout could not be put at origin/main"
          exit 1
          ;;
      esac
      CLI="$TREE/bin/journal-curator"
      if [ ! -x "$CLI" ]; then
        log "SKIP: $CLI missing or not executable."
        write_status 0 "skip" "bin/journal-curator missing"
        exit 0
      fi
      log "code: $(git -C "$TREE" rev-parse --short HEAD) in $TREE"

      # Is the stack up? A closed port means a skip, not a run folder and not
      # spend. Plain bash /dev/tcp, bounded to 3s each.
      probe() {
        local addr="$1"
        # shellcheck disable=SC2016  # $1/$2 belong to the inner bash, on purpose
        timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "''${addr%:*}" "''${addr##*:}" 2>/dev/null
      }
      down=""
      for pair in "AgentOS-DB=$DB_ADDR" "OAuth-proxy=$PROXY_ADDR" "goose-proxy=$GOOSE_PROXY_ADDR"; do
        if ! probe "''${pair#*=}"; then
          down="$down ''${pair%%=*}(''${pair#*=})"
        fi
      done
      if [ ! -S "$HS_SOCK" ]; then
        down="$down history-shell($HS_SOCK)"
      fi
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

      list_runs() { { ls -1A "$RUN_ROOT" 2>/dev/null || true; } | { grep '^journal-' || true; } | LC_ALL=C sort; }
      before="$(list_runs)"

      RUN_ARGS=(run --profile "$PROFILE")
      if [ "$MODE" = due ]; then
        RUN_ARGS+=(--due)
        date +%s > "$LAST_DUE_RUN"
      fi
      # SIGINT first so the CLI's cleanup (throwaway worktree + branch) runs;
      # SIGKILL only if it does not exit within 60s.
      BOUND="$RUN_TIMEOUT"
      run_cli() {
        local left args=("''${RUN_ARGS[@]}")
        if [ "$MODE" != due ]; then
          left="$(night_left)"
          # Three hours is what a night has by default; with less, half an hour is kept back
          # for the fact checks and the PR, as the defaults do (150m of 180m).
          if [ "$left" -lt 10800 ]; then
            args+=(--budget "$(((left - 1800) / 60))m")
            BOUND="$((left - 60))s"
            CUT=1
          fi
        fi
        log "running: bin/journal-curator ''${args[*]} (timeout $BOUND)"
        timeout --signal=INT --kill-after=60 "$BOUND" "$CLI" "''${args[@]}" 9>&-
      }
      run_cli
      code=$?
      while [ "$code" = 3 ] && [ "$PR_WAITS" -gt 0 ]; do
        PR_WAITS=$((PR_WAITS - 1))
        if [ $(($(night_left) - PR_WAIT_S)) -lt "$NIGHT_MIN_S" ]; then
          log "a curator PR is still open and the weekly reboot is near; not waiting for it."
          break
        fi
        log "a curator PR is still open; trying again in ''${PR_WAIT_S}s ($PR_WAITS more)."
        sleep "$PR_WAIT_S" 9>&-
        run_cli
        code=$?
      done

      # A run folder that appeared during the run, if any (the newest by name).
      after="$(list_runs)"
      new_name="$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep -v '^$' | tail -n 1 || true)"
      new_run=""
      [ -n "$new_name" ] && new_run="$RUN_ROOT/$new_name"

      hold() {
        # args: outcome. Trip the breaker; the next runs log HELD and stop. Not for a run
        # the weekly reboot cut short: its time may be all that failed, and the next has its own.
        if [ "$CUT" = 1 ]; then
          log "no hold: the weekly reboot cut this run short (outcome $1, exit $code, folder ''${new_run:-unknown})."
          return
        fi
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
          log "OK: journal curator finished (a PR opened, or nothing new)."
          write_status "$code" "ok" "done or nothing new" "$new_run"
          exit 0
          ;;
        5)
          log "OK: another journal-curator run holds the CLI lock (exit 5)."
          write_status "$code" "busy" "the CLI lock is held" "$new_run"
          exit 0
          ;;
        3)
          log "OK: a curator PR for $PROFILE is still open; refused by design (exit 3), nothing to do."
          write_status "$code" "pr-open" "curator PR still open" "$new_run"
          if [ "$MODE" = due ]; then
            # Refused before any model call: it is not a run, so the next tick may try.
            echo "$last_s" > "$LAST_DUE_RUN"
            alert_s="$(cat "$LAST_DUE_ALERT" 2>/dev/null || echo 0)"
            case "$alert_s" in ""|*[!0-9]*) alert_s=0 ;; esac
            [ $((now_s - alert_s)) -lt 5400 ] && exit 0
            echo "$now_s" > "$LAST_DUE_ALERT"
          fi
          # A PR that conflicts with main never merges, so every night would stop here
          # unheard; the alert says so (a ready PR waiting on CI does not alert).
          "$HOME/.local/bin/em-curator-held-alert" journal-curator curator-journal "$new_run" || true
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
          log "FAIL: a character's night failed and the others went on (exit 4)."
          write_status "$code" "night-failed" "a character's night failed" "$new_run"
          hold "night-failed"
          ;;
        6)
          # Exit 6: the night went through, but a page waited 3+ nights for a fact check
          # (its PR is held), or git and her folder both moved on a skill of hers. The
          # CLI's NEEDS A HUMAN lines above say which.
          log "NEEDS A HUMAN: see the NEEDS A HUMAN lines above (exit 6): a page waited 3+ nights without a fact check, or a skill changed in both git and her folder."
          write_status "$code" "needs-human" "a page waited 3+ nights without a fact check, or a skill changed in both git and her folder" "$new_run"
          ;;
        124|137)
          log "FAIL: timed out after $BOUND (exit $code)."
          write_status "$code" "timeout" "timed out after $BOUND" "$new_run"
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

  systemd.user.services.em-journal-curator = {
    Unit = {
      Description = "Run the eternal-machinery journal curator (one curator-journal PR, auto-merge)";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/em-journal-curator";
      StandardOutput = "journal";
      StandardError = "journal";
      # lock wait 70m, run 180m, PR waits 40m, and what is left over
      TimeoutStartSec = "310min";
      MemoryMax = "4G";
      MemorySwapMax = "0";
      Nice = 10;
      Environment = [
        "HOME=%h"
        "PATH=${pkgs.git}/bin:/run/current-system/sw/bin"
      ];
    };
  };

  # The characters whose new pages name people (a quiet moment that met someone),
  # so the people pages follow within the hour, not the next night. Shares the
  # night's lock, hold and guards, and does nothing at all when nobody is due.
  #
  # WHEN IT STARTS. Jonathan, 2026-12-14: "Why wait for 10m after the quiet
  # moment to run the curator? Why not run it immediately?" AgentOS
  # (eternal-machinery bead i4rti; AGENTOS_JOURNAL_POKE, set by bin/agentos-server's
  # live boot) writes the poke file ~/.local/state/em-journal-curator/poke after
  # a quiet moment keeps a page. The path unit below watches that file and
  # starts em-journal-curator-due.service at once. The 10-minute timer stays as
  # the backstop (a lost poke, a boot with the poke already written, a run the
  # gates deferred). A poke during a due run is not seen (the path unit
  # does not watch while its service runs), and the timer picks it up. The wrapper's gates (hold, spacing, the
  # lock, `bin/journal-curator due`) still decide whether anything runs, so a
  # poke is only a prompt to look, never a licence to spend.
  systemd.user.services.em-journal-curator-due = {
    Unit = {
      Description = "Run the eternal-machinery journal curator for the characters who are due";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/em-journal-curator";
      StandardOutput = "journal";
      StandardError = "journal";
      TimeoutStartSec = "70min";
      MemoryMax = "4G";
      MemorySwapMax = "0";
      Nice = 10;
      Environment = [
        "HOME=%h"
        "PATH=${pkgs.git}/bin:/run/current-system/sw/bin"
        "EM_JOURNAL_CURATOR_MODE=due"
      ];
    };
  };

  # PathChanged fires when the poke file is written and closed, created, moved
  # in or deleted. systemd watches the nearest existing parent while the file
  # is missing, so no tmpfiles rule or activation step is needed for the
  # directory (the wrapper makes it anyway).
  systemd.user.paths.em-journal-curator-due = {
    Unit = {
      Description = "Start the eternal-machinery journal curator when AgentOS pokes it";
    };
    Path = {
      PathChanged = "%h/.local/state/em-journal-curator/poke";
      Unit = "em-journal-curator-due.service";
    };
    Install = {
      WantedBy = [ "paths.target" ];
    };
  };

  systemd.user.timers.em-journal-curator-due = {
    Unit = {
      Description = "eternal-machinery journal curator, the characters who are due";
    };
    Timer = {
      OnCalendar = "*:0/10";
      Persistent = false;
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # Nightly at 03:00 UTC: after a live window hands back (about 01:00 UTC) and
  # before the next one boots (about 04:00 UTC). Persistent so a missed run fires
  # on boot; the curator's cursor reads a missed night the next night.
  systemd.user.timers.em-journal-curator = {
    Unit = {
      Description = "eternal-machinery journal curator timer";
    };
    Timer = {
      # 05:00Z again: a night refused at 03:00Z because a curator pull request
      # was still open (exit 3) is caught up. With nothing new it spends nothing.
      OnCalendar = [ "*-*-* 03:00:00 UTC" "*-*-* 05:00:00 UTC" ];
      Persistent = true;
      RandomizedDelaySec = "10min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };
}
