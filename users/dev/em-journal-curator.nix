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
# WHERE IT RUNS. From the eternal-machinery primary root, kept at origin/main
# (em-drift-detector.nix). The CLI adds and removes a throwaway worktree for the
# PR and never edits the root's working tree.
#
# NEEDS: the AgentOS DB (127.0.0.1:5434), the OAuth proxy (127.0.0.1:4318), the
# em-history-shell socket (/run/em-history-shell/sock, which bin/journal-curator
# pings before anything else), SSH for git, and GH_TOKEN from
# /run/secrets/github_api_token for gh.
#
# GUARDS (each skips with exit 0 and a status.json outcome, no model call):
# busy, held (circuit breaker), fetch-failed, stale-root (agentos/, agent_spec/,
# bin/journal-curator, bin/goose-sandbox, scripts/skill_auditor/relay.py,
# scripts/tec/history_shell.py, docs/rules/, scripts/docs/rules_bundle.py,
# docs/goals/ or scripts/docs/goals_bundle.py differ from origin/main
# after the run's own fast-forward of the root, which refuses on local commits or
# edits in the way),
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
# else, does nothing when nobody is due, between 01:45Z and 03:40Z, or within
# 90 minutes of the last due run, and
# otherwise runs `run --due` for those characters under the same lock, hold and
# guards as the night (never fast-forwarding the root), with its own status file
# (status-due.json) and its own hold (hold-due, which stops due mode only).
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
      # When the last due run started (epoch seconds): due runs are 90 minutes apart.
      LAST_DUE_RUN="$STATE_DIR/last-due-run"
      LOCK_FILE="$STATE_DIR/lock"
      RUN_ROOT="''${XDG_DATA_HOME:-$HOME/.local/share}/eternal-machinery/curator"
      DB_ADDR="''${EM_JOURNAL_CURATOR_DB_ADDR:-127.0.0.1:5434}"
      PROXY_ADDR="''${EM_JOURNAL_CURATOR_PROXY_ADDR:-127.0.0.1:4318}"
      # The model proxy the goose sessions reach through the sandbox relay.
      GOOSE_PROXY_ADDR="''${EM_JOURNAL_CURATOR_GOOSE_PROXY_ADDR:-127.0.0.1:3457}"
      HS_SOCK="''${AGENTOS_HISTORY_SHELL_SOCKET:-/run/em-history-shell/sock}"
      # The curator's own code, rules and goals; the root must match origin/main here.
      WATCHED=(agentos agent_spec bin/journal-curator bin/goose-sandbox scripts/skill_auditor/relay.py scripts/tec/history_shell.py docs/rules scripts/docs/rules_bundle.py docs/goals scripts/docs/goals_bundle.py)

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

      PY="$ROOT/.devenv/state/agentos-venv/bin/python"
      CLI="$ROOT/bin/journal-curator"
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
        write_status 0 "skip" "bin/journal-curator missing"
        exit 0
      fi

      # Due mode: between 01:45Z and 03:40Z it does nothing, so it never holds the
      # lock when the night starts (the CLI refuses there too). Due runs start at
      # most once in 90 minutes (spend). Then it asks the CLI which characters are
      # due (read only: the DB and her people book, no model, no run folder)
      # BEFORE any fetch or probe, so a tick with nothing due changes nothing. A
      # root without `due` (older than the night's fast-forward) is a skip. Due
      # mode never fast-forwards the root (a live window may be running from it):
      # a stale root skips until the night's fast-forward.
      if [ "$MODE" = due ]; then
        hhmm="$(date -u '+%H%M')"
        if [ "$hhmm" -ge 0145 ] && [ "$hhmm" -lt 0340 ]; then
          log "SKIP: the nightly window (01:45Z to 03:40Z)."
          write_status 0 "window" "the nightly window"
          exit 0
        fi
        now_s="$(date +%s)"
        last_s="$(cat "$LAST_DUE_RUN" 2>/dev/null || echo 0)"
        case "$last_s" in ""|*[!0-9]*) last_s=0 ;; esac
        if [ $((now_s - last_s)) -lt 5400 ]; then
          write_status 0 "cooldown" "the last due run started under 90 minutes ago"
          exit 0
        fi
        due_out="$(timeout 120 "$CLI" due --profile "$PROFILE" 2>&1 9>&-)" || {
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

      # Is the curator code on disk main's? Fetch (SSH), then compare only the
      # paths the curator runs from. A failed fetch skips: we cannot tell.
      if ! timeout 120 git -C "$ROOT" fetch --quiet origin main 9>&-; then
        log "SKIP: git fetch origin main failed in $ROOT; cannot tell whether the root is current."
        write_status 0 "fetch-failed" "git fetch origin main failed"
        exit 0
      fi
      # Keep the root current (Jonathan, 2026-11-30: "the curator fix proposal
      # sounds good to me"): a merge under agentos/ or agent_spec/ after the
      # last hand fast-forward otherwise skipped the night. Only a fast-forward
      # of main, with no hooks. It refuses on local commits, or on local edits
      # the merge would touch, and then the stale check below decides. Nothing
      # is reset, stashed or cleaned. A running BEAM or AgentOS keeps the code
      # it loaded, so no restart follows.
      if [ "$MODE" = due ]; then
        :  # never in due mode: see above
      elif [ "$(git -C "$ROOT" symbolic-ref --short -q HEAD)" = main ]; then
        before="$(git -C "$ROOT" rev-parse --short HEAD)"
        if git -C "$ROOT" -c core.hooksPath=/dev/null merge --ff-only --quiet origin/main >/dev/null 2>&1 9>&-; then
          after="$(git -C "$ROOT" rev-parse --short HEAD)"
          [ "$before" = "$after" ] || log "root fast-forwarded: $before to $after."
        else
          log "WARN: the root could not be fast-forwarded (local commits or edits in the way)."
        fi
      else
        log "WARN: the root is not on main, so it is not fast-forwarded."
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
      log "running: bin/journal-curator ''${RUN_ARGS[*]} (timeout $RUN_TIMEOUT)"
      # SIGINT first so the CLI's cleanup (throwaway worktree + branch) runs;
      # SIGKILL only if it does not exit within 60s.
      timeout --signal=INT --kill-after=60 "$RUN_TIMEOUT" "$CLI" "''${RUN_ARGS[@]}" 9>&-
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

  systemd.user.services.em-journal-curator = {
    Unit = {
      Description = "Run the eternal-machinery journal curator (one curator-journal PR, auto-merge)";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/em-journal-curator";
      StandardOutput = "journal";
      StandardError = "journal";
      TimeoutStartSec = "190min";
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
  # night's lock, hold and guards; does nothing between 01:45Z and 03:40Z,
  # nothing within 90 minutes of the last due run, and nothing at all when
  # nobody is due.
  #
  # WHEN IT STARTS. Jonathan, 2026-12-14: "Why wait for 10m after the quiet
  # moment to run the curator? Why not run it immediately?" AgentOS
  # (eternal-machinery bead i4rti; AGENTOS_JOURNAL_POKE, set by bin/agentos-server's
  # live boot) writes the poke file ~/.local/state/em-journal-curator/poke after
  # a quiet moment keeps a page. The path unit below watches that file and
  # starts em-journal-curator-due.service at once. The 10-minute timer stays as
  # the backstop (a lost poke, a boot with the poke already written, a run the
  # gates deferred). A poke during a due run is not seen (the path unit
  # does not watch while its service runs), and the timer picks it up. The wrapper's gates (hold, 01:45Z-03:40Z, 90-minute spacing, the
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
