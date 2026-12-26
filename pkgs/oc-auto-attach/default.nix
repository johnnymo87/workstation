{ pkgs }:

let
  runtimeInputs = with pkgs; [
    curl
    jq
    tmux
    coreutils      # timeout
    gawk           # awk (used in the "find existing window by name" branch)
    util-linux     # flock
    direnv         # scrub_project_env: revert a caller's direnv project env
  ] ++ pkgs.lib.optional pkgs.stdenv.isLinux pkgs.iproute2;  # ss: orphaned-server detection
in
pkgs.writeShellApplication {
  name = "oc-auto-attach";
  inherit runtimeInputs;
  text = ''
    # oc-auto-attach <session-id>
    #
    # Auto-attach a launched OpenCode session to the right project's nvim,
    # inside tmux. See docs/plans/2026-04-22-launch-auto-attach-design.md.
    #
    # Also accepts a goose session as goose:<goose-id> (honk-9qf.15.11, design
    # in docs/plans/2026-10-19-goose-sessions-in-pickers.md): the directory comes
    # from `honk list --json` instead of steps 1 and 1.5, polling every 0.5s up
    # to OC_AA_GOOSE_GRACE_SECS (default 10) to tolerate goose's delay in listing
    # brand-new sessions, and the tab runs `honk chat <goose-id>`. Everything
    # from step 2 on is shared.
    #
    # Behavior:
    #   1. Wait for the session to be visible at GET /session/<id> with
    #      a non-empty .directory.
    #   2. Compute project key + find/create tmux window.
    #   3. Wait for nvim RPC + helper module to be ready.
    #   4. RPC into nvim to open a new tab with `opencode attach`.
    #   5. Wait for attach job to settle (verifying process stays alive past door timeout).
    #
    # Non-zero exit codes signal genuine failures; SKIP (long-running tool in pane)
    # returns exit 0 as an intentional no-op.

    OPENCODE_URL="''${OPENCODE_URL:-http://127.0.0.1:4096}"
    FRONTDOOR_URL="''${FRONTDOOR_URL:-http://127.0.0.1:4700}"

    # Pigeon daemon discovery endpoint. In a K-serve pool, opencode-serve
    # processes do NOT share an in-memory event bus, so a session's turns are
    # only streamed by the serve that actually runs its agent loop. Pigeon's
    # GET /route?session_id=<sid> reports the owning serve; we attach the TUI
    # there. Default matches the standard PIGEON_DAEMON_URL convention (4731).
    PIGEON_DAEMON_URL="''${PIGEON_DAEMON_URL:-http://127.0.0.1:4731}"

    log() {
      printf '[oc-auto-attach] %s\n' "$*" >&2
    }

${builtins.readFile ./canonical-path.sh}
    # Repair PATH before anything else, and above all before we shell out to
    # tmux: tmux copies OUR PATH into every pane it creates, so a pane born
    # from a locked-down systemd caller (pigeon-daemon) inherits a PATH with no
    # ~/.nix-profile/bin and cannot fix itself. Details in canonical-path.sh;
    # incident in workstation-v8t5.
    #
    # Best-effort by design: a host without /etc/set-environment (macOS, a
    # container) keeps the inherited PATH and everything downstream behaves
    # exactly as it did before this call existed.
    # Scrub a caller's per-project env (direnv/devenv/venv) first, so panes
    # we create do not start inside another project's toolchain, and give
    # them the login PATH. Details in canonical-path.sh (scrub_project_env).
    OC_AA_PINNED_PATH="${pkgs.lib.makeBinPath runtimeInputs}"
    if scrub_project_env; then
      log "PATH reset to pinned tools + canonical login PATH; caller project env scrubbed"
    elif repair_path; then
      log "PATH repaired with canonical login entries"
    else
      log "could not derive canonical login PATH; continuing with inherited PATH"
    fi

    # resolve_nvims: locate the `nvims` launcher.
    #
    # Precedence:
    #   1. $OC_NVIMS_BIN (absolute path), if set and executable.
    #   2. `command -v nvims` on PATH.
    #
    # Prints the resolved path on stdout (0) or nothing (1).
    #
    # We honor $OC_NVIMS_BIN so the pigeon-daemon systemd unit on cloudbox
    # can inject ''${pkgs.nvims}/bin/nvims explicitly: the unit's PATH is a
    # locked-down nix-store list that does NOT include ~/.nix-profile/bin,
    # so a bare `command -v nvims` returns empty and the launcher silently
    # skips creating a TUI — which in turn means no pigeon plugin loads
    # and the launched session completes with no chat notification.
    # See workstation-1lp for the full incident writeup.
    #
    # A stale $OC_NVIMS_BIN (set but not -x) warns and falls back, so an
    # outdated systemd env can never strand an interactive caller who
    # has nvims on PATH.
    resolve_nvims() {
      if [ -n "''${OC_NVIMS_BIN:-}" ]; then
        if [ -x "$OC_NVIMS_BIN" ]; then
          printf '%s\n' "$OC_NVIMS_BIN"
          return 0
        fi
        log "OC_NVIMS_BIN=$OC_NVIMS_BIN is set but not executable; falling back to PATH"
      fi
      local found
      found="$(command -v nvims || true)"
      if [ -n "$found" ]; then
        printf '%s\n' "$found"
        return 0
      fi
      return 1
    }

    # parse_serve_url <route-json-body> <fallback-url>
    #
    # Extract .apiBase from a pigeon `GET /route` JSON body and print it.
    # Falls back to <fallback-url> whenever the body is empty, not JSON, or
    # .apiBase is absent/null/empty. Pure (no network): the caller does the
    # curl and hands the body in, which keeps this unit-testable in
    # test-project-key.sh. The fallback guarantees that any pigeon hiccup
    # degrades to the pre-pool single-serve behavior, never worse.
    parse_serve_url() {
      # Accept BOTH response shapes: GET /route returns camelCase `apiBase`,
      # POST /place returns snake_case `api_base`. Either yields the owning
      # serve's base URL; anything malformed/absent degrades to the fallback.
      local body="$1" fallback="$2" api
      api="$(printf '%s' "$body" | jq -r '.apiBase // .api_base // empty' 2>/dev/null || true)"
      if [ -n "$api" ] && [ "$api" != "null" ]; then
        printf '%s\n' "$api"
      else
        printf '%s\n' "$fallback"
      fi
    }

    resolve_pigeon_auth() {
      local token="''${PIGEON_DAEMON_AUTH_TOKEN:-}"
      token="$(printf '%s' "$token" | tr -d '[:space:]')"
      if [ -z "$token" ]; then
        local token_file="''${PIGEON_DAEMON_AUTH_TOKEN_FILE:-/run/secrets/pigeon_daemon_auth_token}"
        if [ -r "$token_file" ]; then
          token="$(cat "$token_file" 2>/dev/null || true)"
          token="$(printf '%s' "$token" | tr -d '[:space:]')"
        fi
      fi
      place_auth=()
      if [ -n "$token" ]; then
        place_auth=(-H "Authorization: Bearer $token")
      fi
    }

    # classify_session_probe <http_code> <body>
    #
    # Decide what the Step 1 readiness loop should do with ONE
    # `GET /session/<id>` result. Prints exactly one line:
    #
    #   FOUND <directory>  200 with a non-empty .directory -> attach can proceed.
    #   MISS               404: the session is absent from the shared
    #                      absent. Every serve in the K-serve pool reads
    #                      state through the door, so a 404 from the routed owner is
    #                      CONCLUSIVE -- waiting cannot make it appear. The loop
    #                      gives up fast (after a short grace for the
    #                      launch-commit race) instead of burning the whole 30s
    #                      window on a phantom sid (workstation-ovqu).
    #   WAIT               anything else -- empty/000 (connection refused, or a
    #                      --max-time abort while the event loop is wedged), 5xx,
    #                      or 200 without a directory yet -- a TRANSIENT
    #                      condition; keep polling through the full timeout.
    #
    # Pure (no network): the caller does the curl and hands code+body in, which
    # keeps this unit-testable in test-project-key.sh (kept in lockstep by the
    # source-grep guard there).
    classify_session_probe() {
      local code="$1" body="$2" dir
      if [ "$code" = "200" ]; then
        dir="$(printf '%s' "$body" | jq -r '.directory // empty' 2>/dev/null || true)"
        if [ -n "$dir" ] && [ "$dir" != "null" ]; then
          printf 'FOUND %s\n' "$dir"
          return 0
        fi
        printf 'WAIT\n'
        return 0
      fi
      if [ "$code" = "404" ]; then
        printf 'MISS\n'
        return 0
      fi
      printf 'WAIT\n'
      return 0
    }

    # list_session_panes <session-name>
    #
    # Emit "pane_id|pane_current_command|pane_current_path" for every pane in
    # the named tmux session ONLY.
    #
    # We filter `list-panes -a` on #{session_name} rather than the seemingly
    # obvious session-confined scan (-s with a "=<name>" target). That target
    # is NOT robust: tmux resolves "=<name>" through the WINDOW namespace of
    # the active session first, so if the user has a window literally named
    # <name> (e.g. an nvim editing ~/projects/<name>), the target matches that
    # window and `-s` then lists ITS session -- usually `main`. That made
    # lgtm-dispatched review/gather tabs land in the user's `main` session
    # instead of the dedicated `lgtm` session. The #{session_name} filter
    # matches the session name exactly and is immune to the collision.
    # Regression test: test-project-key.sh (list_session_panes tmux tests).
    list_session_panes() {
      local session="$1"
      tmux list-panes -a -f "#{==:#{session_name},$session}" \
        -F '#{pane_id}|#{pane_current_command}|#{pane_current_path}' 2>/dev/null || true
    }

    # classify_pane <pane_cmd>
    #
    # Decides what oc-auto-attach should do with a pane it has matched
    # by cwd. Prints exactly one token to stdout:
    #
    #   REUSE       — pane already has nvim in the foreground; caller
    #                 should proceed to the socket-wait + RPC path.
    #   SEND_NVIMS  — pane has a shell prompt; caller should
    #                 `tmux send-keys C-c` then `send-keys nvims Enter`
    #                 to start nvims in this pane, then proceed.
    #   SKIP        — pane has something else in the foreground (a
    #                 long-running tool the user doesn't want clobbered).
    #                 Caller should `tmux select-window` so the user
    #                 sees we noticed, log a hint, then exit 0.
    classify_pane() {
      local cmd="$1"
      case "$cmd" in
        nvim)
          printf 'REUSE\n'
          ;;
        bash|zsh|fish|sh)
          printf 'SEND_NVIMS\n'
          ;;
        *)
          printf 'SKIP\n'
          ;;
      esac
    }

    # Leading --tmux-session <name> confines all pane discovery and window
    # creation to one tmux session (created detached if absent), overriding
    # the default. Confining to a dedicated non-`main` session lets background
    # callers (lgtm) launch without stealing the user's focus, since they
    # aren't attached to that session.
    #
    # The default is `main`: with no flag, launches land deterministically in
    # the user's primary session instead of whatever session tmux happens to
    # consider "current" -- which was nondeterministic for headless callers
    # (systemd, the pigeon daemon) not attached to
    # tmux. An empty --tmux-session= is coerced back to `main` below.
    target_session="main"
    retry_count="''${OC_AA_RETRIES:-0}"
    while [ $# -gt 0 ]; do
      case "$1" in
        --tmux-session)
          if [ $# -lt 2 ] || [ -z "$2" ]; then
            log "--tmux-session requires a name"
            exit 1
          fi
          target_session="$2"
          shift 2
          ;;
        --tmux-session=*)
          target_session="''${1#--tmux-session=}"
          shift
          ;;
        --retry)
          retry_count=2
          shift
          ;;
        --retry=*)
          retry_count="''${1#--retry=}"
          shift
          ;;
        *)
          break
          ;;
      esac
    done
    # Coerce an empty override (--tmux-session=) back to the default.
    target_session="''${target_session:-main}"

    if [ $# -ne 1 ]; then
      log "usage: oc-auto-attach [--tmux-session <name>] [--retry[=N]] <session-id | goose:<goose-id>>"
      exit 1
    fi
    sid="$1"

    # Hard-validate session id before any shell interpolation.
    harness=opencode
    if [[ "$sid" =~ ^goose:[0-9]+_[0-9]+$ ]]; then
      harness=goose
    elif ! [[ "$sid" =~ ^ses_[A-Za-z0-9]+$ ]]; then
      log "invalid session id: $sid"
      exit 1
    fi

    # workstation-swws: an OPTIONAL scroll target, inherited from the caller.
    #
    # Read from the ENVIRONMENT rather than taken as a flag, and that is load
    # bearing for version skew: the option loop above breaks on an unknown flag and
    # the argument-count check then exits 1, so a newer picker passing --scroll-to
    # to this script would break attach ENTIRELY. An unknown env var is ignored by
    # an older build, degrading to "attached, did not jump".
    #
    # Shape-checked like the sid, for the same reason: it is interpolated into a
    # JSON payload that a Lua process decodes and hands to a child environment.
    # Anything malformed is DROPPED rather than refused -- a bad scroll target is
    # not a reason to refuse to attach, which is the whole point of this path.
    # The value is SESSION-QUALIFIED (<sid>:<msgid>) the whole way down, which lets
    # this script check that the target names the session it is actually attaching.
    # An env var is inherited by every descendant, so an unqualified one could be
    # picked up by an attach it was never meant for -- a jump in the wrong
    # transcript, which is a silent wrong answer rather than a visible miss.
    scroll_to=""
    if [ -n "''${OPENCODE_SCROLL_TO:-}" ] && [ "$harness" = goose ]; then
      # honk has no scroll-to-message; the target names an opencode message.
      log "ignoring OPENCODE_SCROLL_TO for a goose session"
    elif [ -n "''${OPENCODE_SCROLL_TO:-}" ]; then
      if ! [[ "$OPENCODE_SCROLL_TO" =~ ^ses_[A-Za-z0-9]+:msg_[A-Za-z0-9]+$ ]]; then
        log "ignoring malformed OPENCODE_SCROLL_TO"
      elif [ "''${OPENCODE_SCROLL_TO%%:*}" != "$sid" ]; then
        log "ignoring OPENCODE_SCROLL_TO for a different session"
      else
        scroll_to="''${OPENCODE_SCROLL_TO#*:}"
      fi
    fi

    # UNSET IT NOW, having captured it. An exported variable reaches every
    # descendant of this script, and one of those descendants may be a brand new
    # TMUX SERVER -- which copies its whole environment into the GLOBAL environment
    # and merges that into every window it creates from then on. Verified: a server
    # started with this set hands the value to windows opened long afterwards, for
    # the server's entire lifetime. A later attach to the same session would then
    # find a stale target and jump to an anchor the user has long since read, which
    # is the silent-wrong-jump failure this design exists to avoid, made permanent.
    #
    # The local `scroll_to` carries it from here on, and it reaches the TUI through
    # the RPC payload rather than through inheritance. This also covers curl, nvim
    # --remote-expr and every other child, none of which have any use for it.
    unset OPENCODE_SCROLL_TO

    # Validate the tmux session name (tmux forbids '.' and ':'; this also
    # blocks any shell-interpolation hazard). target_session is always set
    # (defaults to `main`), so no empty-string guard is needed.
    if ! [[ "$target_session" =~ ^[A-Za-z0-9_-]+$ ]]; then
      log "invalid tmux session name: $target_session"
      exit 1
    fi
    log "confining to tmux session: $target_session"

    # Step 0: We poll readiness through the front door (which routes event
    # stream/turn traffic but denies permission/event routes for interactive
    # attach). Once the session is confirmed to exist, we resolve its owner
    # read-only for the attach TUI (which must connect direct-to-owner).
    # opencode-serve's streaming event bus is in-memory per process; with K>1
    # serves, pigeon places a session on one serve via
    # rendezvous hashing, and ONLY that serve emits the session's turn events.
    # A TUI hardwired to a different serve renders stale (misses chat/
    # swarm-delivered turns). Any failure (pigeon down, non-2xx, empty/garbage
    # body, no apiBase) degrades to $OPENCODE_URL, i.e. the pre-pool
    # single-serve behavior, so this is strictly safe.

    # Goose (honk-9qf.15.11, honk-9qf.30): honkd's session list is the truth
    # for whether the session exists and where it lives. Brand-new sessions
    # (from `honk launch` or `/launch --backend goose`) may not be listed
    # until their first user message is persisted, so we poll every 0.5s up
    # to OC_AA_GOOSE_GRACE_SECS (default 10; non-negative integer, invalid
    # values log a warning and fall back to 10; grace 0 means one attempt only).
    #
    # Exit codes:
    #   3 = definitively not there (archived, directory gone, or deadline reached
    #       and still not listed)
    #   2 = could not find out (honk list failed or printed non-array at deadline)
    # Conclusive states (archived, or cwd gone) exit 3 immediately without polling.
    if [ "$harness" = goose ]; then
      honk_bin="''${OC_AA_HONK_BIN:-honk}"
      goose_id="''${sid#goose:}"
      goose_grace="''${OC_AA_GOOSE_GRACE_SECS:-10}"
      if [[ ! "$goose_grace" =~ ^[0-9]+$ ]]; then
        log "OC_AA_GOOSE_GRACE_SECS='$goose_grace' is not a non-negative integer; defaulting to 10"
        goose_grace=10
      else
        goose_grace=$(( 10#$goose_grace ))
      fi

      call_timeout=10
      if [ "$goose_grace" -gt 0 ] && [ "$goose_grace" -lt 10 ]; then
        call_timeout="$goose_grace"
      fi

      honk_err="$(mktemp)"
      session_dir=""
      last_rc=3
      last_log="goose session $goose_id not found in honk list; giving up"
      start_time="$SECONDS"
      deadline=$(( start_time + goose_grace ))

      while :; do
        list_rc=0
        list_json="$(timeout "$call_timeout" "$honk_bin" list --json --ids "$goose_id" 2>"$honk_err")" || list_rc=$?
        if [ "$list_rc" -ne 0 ]; then
          last_rc=2
          last_log="honk list --json failed (exit $list_rc): $(head -n 3 "$honk_err" | tr '\n' ' ')"
        else
          parsed="$(printf '%s' "$list_json" | jq -r --arg id "$goose_id" '
            if type == "array" then
              (map(select(.sessionId == $id))) as $matches |
              if ($matches | length) == 0 then
                "MISSING"
              elif $matches[0].archivedAt != null then
                "ARCHIVED"
              else
                "FOUND " + ($matches[0].cwd // "")
              end
            else
              error("not an array")
            end
          ' 2>/dev/null)" || list_rc=$?

          if [ "$list_rc" -ne 0 ]; then
            last_rc=2
            last_log="honk list --json printed something that is not a JSON array"
          else
            case "$parsed" in
              ARCHIVED)
                log "goose session $goose_id is archived; giving up"
                rm -f "$honk_err"
                exit 3
                ;;
              "FOUND "*)
                session_dir="''${parsed#FOUND }"
                if [ -z "$session_dir" ]; then
                  log "goose session $goose_id has no recorded directory; giving up"
                  rm -f "$honk_err"
                  exit 3
                fi
                if [ ! -d "$session_dir" ]; then
                  log "goose session $goose_id directory $session_dir no longer exists; giving up"
                  rm -f "$honk_err"
                  exit 3
                fi
                rm -f "$honk_err"
                break
                ;;
              *)
                # MISSING
                last_rc=3
                last_log="goose session $goose_id not found in honk list; giving up"
                ;;
            esac
          fi
        fi

        if [ "$goose_grace" -eq 0 ] || [ "$SECONDS" -ge "$deadline" ]; then
          log "$last_log"
          rm -f "$honk_err"
          exit "$last_rc"
        fi

        sleep 0.5
      done

      log "goose session $goose_id dir=$session_dir"
    else
      # Step 1: wait for session to be visible with a non-empty directory.
      #
      # Timeout is generous (30s, not 5s): cloudbox runs many concurrent
      # sessions on one `opencode serve` event loop and routinely sits at
      # load ~5. Under contention that event loop stalls in a binary way --
      # GET /session/<id> either returns in ~20ms or blocks for 5-15s+ until
      # the loop frees -- even though the session exists. A tight 5s window
      # made the launcher (and manual re-runs) intermittently log "not ready"
      # for perfectly healthy sessions; 5-15s stalls were observed live.
      #
      # BUT a stall and a genuinely-absent session look DIFFERENT on the wire,
      # and we must not treat them the same. A stall returns no HTTP response
      # (curl --max-time abort -> http_code 000); a deleted/never-existed
      # session returns a real HTTP 404. Because the door forwards GET /session/{sid}
      # to a pool serve (or degrades the read to the anchor), a 404 through the door
      # is still CONCLUSIVE -- no amount of waiting makes the session appear.
      # So we classify each probe
      # (classify_session_probe) and give up FAST on a definitive 404 (after
      # OC_AA_404_GRACE_SECS of grace for the launch-commit race), while still
      # polling the full 30s through transient 000/5xx stalls. Pre-fix this loop
      # swallowed the 404 with `curl -sf ... || true` and hung the whole 30s on
      # phantom sids -- e.g. a manual attach of a stale id (workstation-ovqu).
      session_dir=""
      probe_rc=0
      probe_body_file="$(mktemp)"
      # classify_session_probe is consumed inside the timeout subshell below;
      # export it so the fresh `bash -c` inherits it via the environment.
      export -f classify_session_probe
      # shellcheck disable=SC2016
      session_dir="$(timeout 30 bash -c '
        sid="$1"
        url="$2"
        bodyf="$3"
        grace="''${OC_AA_404_GRACE_SECS:-3}"
        # When the current run of consecutive 404s began (-1 = no active run).
        miss_since=-1
        # Pace the loop with a fractional `sleep` so we re-probe ~5x/sec without
        # busy-spinning curl -- the worst thing to do while the server is already
        # slow under load. (A plain fractional `sleep` is portable: coreutils
        # sleep is a runtimeInput, and it paces the same on Linux and macOS,
        # unlike the fd-9 process-substitution pipe trick we used to use, which
        # Darwin rejects with EACCES.)
        while :; do
          # -o <file> captures the body; -w %{http_code} prints the status so we
          # can tell a real 404 from a connect/timeout (000). --connect-timeout
          # fails fast if the serve is not listening; --max-time caps a single
          # hung request so a wedged event loop cannot consume the whole window.
          # Note: NO -f -- we WANT to see the 404 status, not swallow it.
          code="$(curl -s -o "$bodyf" -w "%{http_code}" --connect-timeout 2 --max-time 3 "$url/session/$sid" 2>/dev/null || true)"
          body="$(cat "$bodyf" 2>/dev/null || true)"
          verdict="$(classify_session_probe "$code" "$body")"
          case "$verdict" in
            "FOUND "*)
              printf "%s" "''${verdict#FOUND }"
              exit 0
              ;;
            MISS)
              # Definitive absence. Tolerate a brief launch-commit race, then
              # give up with a DISTINCT exit code (3) so the caller can log it as
              # "not found" rather than the misleading "not ready after 30s".
              if [ "$miss_since" -lt 0 ]; then miss_since="$SECONDS"; fi
              if [ "$(( SECONDS - miss_since ))" -ge "$grace" ]; then exit 3; fi
              ;;
            *)
              # WAIT: transient (000 connect/timeout, 5xx, or 200-without-dir).
              # Reset the 404 streak and keep polling the full window.
              miss_since=-1
              ;;
          esac
          sleep 0.2
        done
      ' _ "$sid" "$FRONTDOOR_URL" "$probe_body_file")" || probe_rc=$?
      rm -f "$probe_body_file"

      if [ "$probe_rc" -eq 3 ]; then
        log "session $sid not found (404 from $FRONTDOOR_URL); giving up"
        exit 3
      fi
      if [ "$probe_rc" -ne 0 ] || [ -z "$session_dir" ]; then
        log "session $sid not ready after 30s; giving up"
        exit 2
      fi

      log "session $sid dir=$session_dir"

      # Step 1.5: resolve the owning serve for the attach TUI (workstation-iwpj +
      # fable M2 #1). Try a read-only GET /route FIRST: a session created THROUGH
      # the door (opencode-launch / oc-pool-attach cutover) is already placed at
      # create, so no client-side placement is needed. But a session minted some
      # OTHER way that never traversed the door -- notably one created via the
      # in-TUI "new session" keybind, which goes direct to a serve until the Phase
      # 8 TUI-on-door move -- is NEVER placed: pigeon /route 404s and nothing else
      # will place it (attach traffic is direct and never promotes). Left unplaced,
      # this TUI would pin to the anchor while the session's first prompt later
      # promotes it onto a different serve -> silently-stale TUI (the yl00 symptom).
      # So on a /route MISS -- and only then -- POST /place. The session is CONFIRMED
      # to exist (Step 1 FOUND), so this cannot manufacture a phantom assignment
      # (the pigeon-eup hazard). /place is idempotent (ensureRouted). Any failure
      # degrades serve_url to $OPENCODE_URL -- never worse. (Phase 9 KEEPS this
      # pre-place -- not for the attach target, which is now the door, but so the
      # door's first /event?session_ids= resolve lands on the real owner instead of
      # degrading to the anchor and needing an immediate drift-reconnect.)
      resolve_pigeon_auth
      route_body="$(curl -sf --connect-timeout 2 --max-time 3 \
        ''${place_auth[@]+"''${place_auth[@]}"} \
        "$PIGEON_DAEMON_URL/route?session_id=$sid" 2>/dev/null || true)"
      serve_url="$(parse_serve_url "$route_body" "")"
      if [ -z "$serve_url" ]; then
        place_body="$(curl -sf --connect-timeout 2 --max-time 3 \
          -X POST "$PIGEON_DAEMON_URL/place" \
          -H "Content-Type: application/json" \
          ''${place_auth[@]+"''${place_auth[@]}"} \
          -d "{\"session_id\":\"$sid\"}" 2>/dev/null || true)"
        serve_url="$(parse_serve_url "$place_body" "$OPENCODE_URL")"
        log "never-placed sid; placed via POST /place -> serve_url=$serve_url"
      fi
      log "owner serve_url=$serve_url (pigeon=$PIGEON_DAEMON_URL)"
    fi

    # Step 2: compute project key for editor routing.
    # Collapse ~/projects/<P>/(/.worktrees/<W>)?(/.*)? -> ~/projects/<P>.
    #
    # Stall-watch coordinators (workstation-f8qg) collapse too: each runs in
    # its own coord-sessions/<tag>-<ms> dir, which used to mean a tmux window
    # and an nvim per coordinator. Keyed on the coord-sessions root they share
    # ONE "coordinators" window and nvim, a tab each; the tab's honk chat still
    # runs in the coordinator's own dir (the payload's dir is $session_dir).
    # The root is fixed by stall-watch (eng-agent-platform stallwatch/config.py).
    coord_root="''${HOME}/.local/state/stall-watch/coord-sessions"
    if [[ "$session_dir" =~ ^"''${HOME}/projects/"([^/]+)(/.*)?$ ]]; then
      project_key="''${HOME}/projects/''${BASH_REMATCH[1]}"
      window_name="''${BASH_REMATCH[1]}"
    elif [[ "$session_dir" == "$coord_root" || "$session_dir" == "$coord_root"/* ]]; then
      project_key="$coord_root"
      window_name="coordinators"
    else
      project_key="$session_dir"
      window_name="$(basename "$session_dir")"
    fi
    log "project_key=$project_key window_name=$window_name"

    # Step 2.5: recover an ORPHANED tmux server before deciding a new one is
    # needed (workstation-dkmi).
    #
    # Seen 2026-09-29: the user's long-lived server kept running after its
    # socket FILE vanished. Every tmux client then saw "no server", so the
    # create branch below started a SECOND server -- pane ids repeat across
    # servers (%0, %1 ...), their panes' nvim sockets collide, and the user's
    # real windows became invisible. A tmux server recreates its socket on
    # SIGUSR1, which is how it was fixed by hand.
    #
    # Recovery must target the server that OWNS OUR socket path, not every
    # tmux process: on SIGUSR1 a server unconditionally unlinks and rebinds
    # its path, so signalling the wrong one can steal a live socket. On Linux
    # a listening AF_UNIX socket keeps its bound path even after unlink, so
    # `ss -xlp` identifies the owner positively. If an owner is known and does
    # not come back, we FAIL CLOSED rather than start a competing server. If
    # no process owns the path, it is a genuine no-server and we create one as
    # before. Where `ss` is unavailable (macOS) orphans cannot be identified
    # and behavior is unchanged.
    #
    # Serialized with the pane scan + create below, so two concurrent callers
    # cannot both decide to create (or both recover) at once.
    tmux_socket_path() {
      # Mirrors tmux's own resolution: $TMUX's socket first, else
      # $TMUX_TMPDIR (default /tmp), realpath'd, + /tmux-<uid>/default.
      if [ -n "''${TMUX:-}" ] && [ "''${TMUX#,}" = "$TMUX" ]; then
        printf '%s\n' "''${TMUX%%,*}"
        return 0
      fi
      local dir="''${TMUX_TMPDIR:-/tmp}"
      dir="$(realpath -- "$dir" 2>/dev/null || printf '%s' "$dir")"
      printf '%s/tmux-%s/default\n' "''${dir%/}" "$(id -u)"
    }
    # socket_listener_pids <path>: print the pids LISTENING on <path>.
    #   0  printed >=1 pid, and every matching listener had an owner shown
    #   2  detection unavailable on this platform (no ss: macOS)
    #   3  no process listens on <path> (genuinely no server)
    #   4  could not tell: ss failed, or a matching listener had no owner
    #      info. Ambiguous, so the caller must NOT treat it as "no server".
    socket_listener_pids() {
      command -v ss >/dev/null 2>&1 || return 2
      local out rows
      out="$(ss -xlpH 2>/dev/null)" || return 4
      rows="$(awk -v p="$1" '$5 == p' <<< "$out")"
      [ -z "$rows" ] && return 3
      if grep -qv 'pid=[0-9]' <<< "$rows"; then return 4; fi
      grep -o 'pid=[0-9]*' <<< "$rows" | cut -d= -f2 | sort -u
    }
    # Every tmux probe here is bounded: a server whose event loop is stopped
    # would otherwise hang us (and everyone queued on the create lock).
    tmux_reachable() {
      local rc=0
      timeout 2 tmux list-sessions >/dev/null 2>&1 || rc=$?
      return "$rc"
    }
    recover_orphaned_server() {
      local rc=0 path pids pid n deadline
      tmux_reachable || rc=$?
      [ "$rc" -eq 0 ] && return 0
      if [ "$rc" -eq 124 ]; then
        log "tmux server is not responding (list-sessions timed out); refusing to start another"
        return 1
      fi
      path="$(tmux_socket_path)"
      rc=0
      pids="$(socket_listener_pids "$path")" || rc=$?
      case "$rc" in
        0) ;;
        2) log "no tmux server reachable at $path (orphan detection unavailable here)"; return 0 ;;
        3) return 0 ;;
        *) log "no tmux server reachable at $path and its listener could not be identified; refusing to start another server"; return 1 ;;
      esac
      n="$(grep -c . <<< "$pids" || true)"
      if [ "$n" -gt 1 ]; then
        log "several processes ($(tr '\n' ' ' <<< "$pids")) listen on $path but none is reachable; refusing to start another tmux server. Recover one with: kill -USR1 <pid>"
        return 1
      fi
      pid="$pids"
      case "$(cat "/proc/$pid/comm" 2>/dev/null || true)" in
        tmux*) ;;
        *)
          log "pid $pid listens on $path but is not tmux; refusing to start another server there"
          return 1
          ;;
      esac
      log "tmux server pid $pid still listens on $path but its socket is unreachable; sending SIGUSR1 to recreate it"
      kill -USR1 "$pid" 2>/dev/null || true
      deadline=$(( SECONDS + 5 ))
      while [ "$SECONDS" -lt "$deadline" ]; do
        if [ "$(timeout 1 tmux list-sessions -F '#{pid}' 2>/dev/null | head -n1 || true)" = "$pid" ]; then
          log "recovered orphaned tmux server pid $pid"
          return 0
        fi
        sleep 0.2
      done
      log "tmux server pid $pid did not recover $path; refusing to start a second server. Try: kill -USR1 $pid"
      return 1
    }

    # Fail closed on the lock too: proceeding unlocked is exactly the
    # concurrent create/recover this lock exists to prevent, and the holder
    # is bounded (every tmux probe above has a timeout), so a 30s wait
    # means something is genuinely stuck.
    exec 201>/tmp/oc-auto-attach.create.lock
    if ! flock -w 30 201; then
      log "could not acquire /tmp/oc-auto-attach.create.lock within 30s; another oc-auto-attach is stuck deciding whether to create a tmux server. Not proceeding."
      exit 9
    fi
    if ! recover_orphaned_server; then
      exit 9
    fi

    # Step 3: find an existing tmux pane that's running nvim with cwd
    # equal to (or a descendant of) project_key. Prefer exact match.
    pane_id=""
    pane_cmd=""
    # Scan panes for one whose pane_current_path matches the project,
    # regardless of foreground command. We capture the command too so we can
    # branch on it in Step 3.5. Discovery is always confined to
    # $target_session (default `main`) via list_session_panes, which filters
    # on #{session_name} to avoid the window/session name collision
    # documented on that function.
    panes_src="$(list_session_panes "$target_session")"

    while IFS='|' read -r p_id p_cmd p_path; do
      if [ "$p_path" = "$project_key" ]; then
        pane_id="$p_id"
        pane_cmd="$p_cmd"
        break  # exact match wins
      fi
      if [[ "$p_path" == "$project_key"/* ]] && [ -z "$pane_id" ]; then
        # Remember descendant as fallback; keep looking for exact.
        pane_id="$p_id"
        pane_cmd="$p_cmd"
      fi
    done <<< "$panes_src"

    if [ -n "$pane_id" ]; then
      log "matched existing pane $pane_id (cmd=$pane_cmd)"
    else
      # No pane matched inside $target_session, so make a window there
      # (creating the session itself if absent). We don't need an "are we
      # inside tmux?" bail or a by-name defense-in-depth scan: the
      # list_session_panes scan above already covered every window in this
      # session, and new-session will start a tmux server if none exists.
      if ! nvims_path="$(resolve_nvims)"; then
        log "nvims not resolvable (neither OC_NVIMS_BIN nor PATH); skipping"
        exit 1
      fi
      log "resolved nvims at $nvims_path"
      # Blank the "already sourced" guards in the new pane.
      #
      # A pane inherits these from whatever process created it (via the tmux
      # server's global environment, or our own env). While they are set,
      # /etc/profile skips /etc/set-environment -- so `exec bash -l`, the one
      # thing a user would reflexively try in a pane with a broken PATH, is a
      # silent no-op. Blanking them restores self-repair. Empty is enough: the
      # guards test with [ -z ] / [ -n ].
      #
      # There is deliberately no `-e PATH=` here. tmux overrides it with the
      # client's PATH at spawn time (verified on 3.6a; test-project-key.sh pins
      # the behavior), which is why repair_path exists at all.
      #
      # NVIM is blanked for a different reason: nvims treats a live $NVIM as
      # "I am nested inside another nvim's :terminal" and then deliberately
      # does NOT claim /tmp/nvim-<pane>.sock -- so Step 5 below waits 15s for
      # a socket that will never exist and exits 4. We are often run from
      # inside nvim (a :terminal, or jobstart from the user's editor), and
      # when the tmux server has to be created here it adopts OUR environment
      # as its global one, so every later pane would inherit that NVIM too.
      # Seen 2026-09-29: the server's socket had vanished, new-session started
      # a fresh server from inside nvim-1, and the new pane's nvim came up
      # without --listen. Empty is enough: nvims tests [ -n "$NVIM" ].
      pane_guard_env=(
        -e __NIXOS_SET_ENVIRONMENT_DONE=
        -e __ETC_PROFILE_DONE=
        -e __ETC_PROFILE_SOURCED=
        -e __HM_SESS_VARS_SOURCED=
        -e NVIM=
      )
      if tmux has-session -t "=$target_session" 2>/dev/null; then
        pane_id="$(tmux new-window -d -P -F '#{pane_id}' \
          "''${pane_guard_env[@]}" \
          -t "$target_session:" -c "$project_key" -n "$window_name" -- "$nvims_path" 2>/dev/null || true)"
      else
        # `env -u NVIM`: this client may START the server, which then keeps
        # our environment as its global one. Keep the caller's nvim out of
        # it, so windows the user opens later in this server are not born
        # "nested" either (the -e above only covers this one pane).
        # BUN_INSPECT likewise: it is opencode-serve's inspector address and
        # rides in from an opencode bash tool; any `opencode attach` that
        # inherits it dies with EADDRINUSE (workstation-u8xx).
        # `201>&-`: the server this starts outlives us and keeps every fd it
        # inherits. Holding the create lock's fd, it held the lock for its
        # whole life, so every later oc-auto-attach waited 30s and exited 9
        # (measured, workstation-f8qg).
        pane_id="$(env -u NVIM -u BUN_INSPECT tmux new-session -d -P -F '#{pane_id}' \
          "''${pane_guard_env[@]}" \
          -s "$target_session" -c "$project_key" -n "$window_name" -- "$nvims_path" 201>&- 2>/dev/null || true)"
      fi
      if [ -z "$pane_id" ]; then
        log "tmux window/session create failed in $target_session; giving up"
        exit 1
      fi
      pane_cmd="nvim"
      log "created pane $pane_id in session $target_session (window $window_name)"
    fi

    # Pane chosen or created: release the Step 2.5 lock.
    exec 201>&-

    # Step 3.5: Decide what to do with $pane_id based on its foreground.
    #
    # By this point pane_id is non-empty (we either matched or created)
    # and pane_cmd reflects the pane's foreground command. classify_pane
    # tells us which branch to take.
    action="$(classify_pane "$pane_cmd")"
    log "classify_pane: $action"
    case "$action" in
      REUSE)
        # Foreground is already nvim — bring the window to focus and
        # proceed to Step 4 (socket + RPC).
        tmux select-window -t "$pane_id" 2>/dev/null || true
        ;;
      SEND_NVIMS)
        # Shell prompt. Clear any half-typed command line with C-c,
        # then send `nvims\n`. nvims will exec into `nvim --listen
        # /tmp/nvim-<pane>.sock`, which Step 4-5 will pick up.
        tmux send-keys -t "$pane_id" C-c 2>/dev/null || true
        tmux send-keys -t "$pane_id" 'nvims' Enter 2>/dev/null || true
        tmux select-window -t "$pane_id" 2>/dev/null || true
        log "sent C-c + 'nvims' to pane $pane_id; waiting for nvim to come up"
        ;;
      SKIP)
        # Some other tool is running in the matched pane (opencode,
        # tail -f, top, etc). Don't clobber. Just bring it to focus
        # and ask the user to launch nvims themselves.
        tmux select-window -t "$pane_id" 2>/dev/null || true
        log "found existing window for $project_key with $pane_cmd running; not launching nvims — start it yourself, then re-run oc-auto-attach $sid"
        exit 0
        ;;
      *)
        log "classify_pane returned unexpected token: $action; bailing"
        exit 1
        ;;
    esac

    # Step 4: compute socket path.
    sock="/tmp/nvim-''${pane_id#%}.sock"
    log "socket=$sock"
    # Step 5: wait until the nvim RPC server is ready AND the helper
    # module has been required.
    #
    # The </dev/null on the inner `nvim --remote-expr` is load-bearing:
    # when invoked with stdin attached to a tty (e.g. running this script
    # interactively from a tmux pane), neovim 0.11 does terminal capability
    # probing that corrupts/empties --remote-expr's stdout — the loop then
    # never sees "1", grep -qx 1 never matches, and we hit the timeout below.
    # See workstation-qmg for the full root-cause analysis.
    # Timeout bumped 5s -> 15s for the same load reason as Step 1: under
    # contention nvim startup plus helper-module load can take longer than
    # 5s, which surfaced as "nvim not ready" misfires in the log.
    #
    # IDENTITY, not just liveness. Pane ids are unique only within ONE tmux
    # server, so while a second server is running (the main server's socket
    # vanished and something started a fresh one -- seen 2026-09-29) both
    # hand out %0, %1, ... and $sock can be answered by an nvim in the OTHER
    # server. Its helper loads fine, so a liveness-only check would open this
    # session in an unrelated editor and report success. So the probe also
    # returns the answering nvim's $TMUX_PANE and the server pid from its
    # $TMUX ("<socket>,<server-pid>,<idx>"), and we require both to match the
    # pane we chose. A mismatch is conclusive -- that owner will not change
    # while we wait -- so we fail closed immediately (exit 4).
    expected_server_pid="$(tmux display-message -p -t "$pane_id" '#{pid}' 2>/dev/null || true)"
    ready_rc=0
    # shellcheck disable=SC2016
    ready_seen="$(timeout 15 bash -c '
      sock="$1"; want_pane="$2"; want_pid="$3"
      # Fractional `sleep` for pacing -- see Step 1 for why we dropped the
      # `exec 9<> <(:)` + `read -t` fd trick (macOS EACCES on /dev/fd RW).
      while :; do
        if [ -S "$sock" ]; then
          # Lua long-bracket strings ([[...]]) avoid a single-quote escaping
          # maze inside this single-quoted bash -c body.
          got="$(nvim --server "$sock" --remote-expr \
            "luaeval(\"(pcall(require, [[user.oc_auto_attach]]) and [[1]] or [[0]]) .. [[|]] .. (vim.env.TMUX_PANE or [[]]) .. [[|]] .. (vim.env.TMUX or [[]])\")" \
            </dev/null 2>/dev/null || true)"
          case "$got" in
            1\|*)
              rest="''${got#1|}"
              got_pane="''${rest%%|*}"
              got_tmux="''${rest#*|}"
              got_pid="''${got_tmux#*,}"; got_pid="''${got_pid%%,*}"
              if [ "$got_pane" = "$want_pane" ] && [ "$got_pid" = "$want_pid" ]; then
                exit 0
              fi
              printf "%s" "$got_pane server-pid=$got_pid"
              exit 7
              ;;
          esac
        fi
        sleep 0.2
      done
    ' _ "$sock" "$pane_id" "$expected_server_pid")" || ready_rc=$?
    if [ "$ready_rc" -eq 7 ]; then
      log "nvim at $sock belongs to pane $ready_seen, not $pane_id server-pid=$expected_server_pid (a second tmux server reusing pane ids?); refusing to attach there"
      exit 4
    fi
    if [ "$ready_rc" -ne 0 ]; then
      log "nvim at $sock not ready (or helper not loaded) after 15s; giving up"
      exit 4
    fi
    log "nvim at $sock is ready"

    # Machine-wide flock serialization lock held across RPC + settle wait.
    # OC_AA_SERIALIZE=1 (default) serializes auto-attaches machine-wide via flock.
    # Serialization is deliberate because all attach first-byte requests hit the
    # single-threaded anchor serve event loop, so N>1 concurrency has no principled value.
    # Set OC_AA_SERIALIZE=0 to bypass locking if explicitly desired.
    serialize="''${OC_AA_SERIALIZE:-1}"
    lock_file="/tmp/oc-auto-attach.lock"
    lock_timeout="''${OC_AA_LOCK_TIMEOUT_SECS:-30}"

    if [ "$serialize" -eq 1 ]; then
      exec 200>"$lock_file"
      if ! flock -w "$lock_timeout" 200; then
        log "warning: could not acquire lock $lock_file within ''${lock_timeout}s; proceeding unlocked"
      fi
    fi

    settle_secs="''${OC_AA_SETTLE_SECS:-8}"
    wait_timeout="''${OC_AA_WAIT_TIMEOUT_SECS:-15}"

    # Step 6: invoke the helper. We pass the payload as JSON encoded by jq,
    # then decode it inside Lua via vim.json.decode to bulletproof against
    # any quoting hazards in sid/dir/url.
    payload="$(jq -nc \
      --arg sid "$sid" \
      --arg dir "$session_dir" \
      --arg url "$FRONTDOOR_URL" \
      --arg scroll_to "$scroll_to" \
      --arg harness "$harness" \
      --argjson settle "$settle_secs" \
      '{sid:$sid, dir:$dir, url:$url, settle_ms:($settle * 1000)}
       + (if $scroll_to == "" then {} else {scroll_to_message_id:$scroll_to} end)
       + (if $harness == "goose" then {harness:"goose"} else {} end)') "

    expr_open="luaeval(\"require('user.oc_auto_attach').open(vim.json.decode(_A))\", $(printf '%s' "$payload" | jq -Rs '.'))"
    expr_status="luaeval(\"require('user.oc_auto_attach').status(_A)\", \"$sid\")"

    attempt=0
    max_attempts=$(( 1 + retry_count ))
    backoff=2

    while [ "$attempt" -lt "$max_attempts" ]; do
      attempt=$(( attempt + 1 ))
      if [ "$attempt" -gt 1 ]; then
        log "retry attempt $attempt/$max_attempts after ''${backoff}s backoff..."
        sleep "$backoff"
        backoff=$(( backoff * 2 ))
      fi

      # Every RPC below is bounded (workstation-u8xx). An nvim stopped at a
      # hit-enter prompt, or otherwise wedged, does not serve RPC, and an
      # unbounded --remote-expr then hangs this script forever.
      #
      # A TIMED-OUT open is an UNKNOWN outcome, not a failure: open() may
      # already have scheduled the tab and started the attach, and it is not
      # idempotent, so retrying could stack a second attach on the first.
      # Only a confirmed failure (RPC refused, or status "failed") retries.
      open_rc=0
      open_out="$(timeout 10 nvim --server "$sock" --remote-expr "$expr_open" </dev/null)" || open_rc=$?
      if [ "$open_rc" -eq 124 ]; then
        log "open RPC to $sock timed out; outcome unknown (a tab may have opened), not retrying"
        exit 8
      fi
      if [ "$open_rc" -ne 0 ]; then
        log "nvim RPC call failed; attempt $attempt/$max_attempts"
        if [ "$harness" = goose ]; then
          # Measured: a pre-goose oc_auto_attach.lua raises "invalid sid" here.
          log "(an nvim started before goose sessions were supported rejects goose:<id>; restart it)"
        fi
        if [ "$attempt" -ge "$max_attempts" ]; then
          exit 5
        fi
        continue
      fi

      # open() returns 0 when it refuses. An nvim started before goose support
      # landed refuses every goose:<id>, and its status() would then read
      # "unknown" for the whole wait below, ending in a misleading exit 8. Say
      # what happened instead. (Goose only: the opencode path keeps its old flow.)
      if [ "$harness" = goose ] && [ "$(printf '%s' "$open_out" | tr -d '[:space:]')" = "0" ]; then
        log "nvim at $sock refused to open $sid (its oc_auto_attach.lua predates goose sessions?); restart that nvim and retry"
        exit 10
      fi

      log "tab RPC sent to pane $pane_id for $sid"

      # Step 7: Wait for attach job to settle.
      # Settle window derivation:
      # it is 5000 ms + margin because that is the deadline the failure itself races, NOT the 12 s that happened to work empirically.
      #
      # Success needs POSITIVE evidence from a status read (workstation-u8xx).
      # This used to declare success once elapsed >= settle_secs no matter
      # what the reads said, so bounding the reads alone would have turned a
      # hang into a false success. Now:
      #   running, at/after the settle deadline -> settled
      #   exited  -> settled: the helper only reports "exited" for a job that
      #              outlived its settle threshold (else it says "failed"),
      #              so the attach worked and the user has since closed it
      #   failed  -> confirmed failure (retryable)
      #   anything else (timeout, RPC error, "unknown", an older helper with
      #              no status()) -> no evidence; each such read clears the
      #              last one, and reaching wait_timeout without evidence is
      #              an UNKNOWN outcome (not retried: the attach may be live)

      log "waiting up to ''${settle_secs}s for attach to settle..."

      start_time="$SECONDS"
      outcome=""

      while :; do
        status="$(timeout 2 nvim --server "$sock" --remote-expr "$expr_status" </dev/null 2>/dev/null || true)"
        elapsed=$(( SECONDS - start_time ))

        case "$status" in
          failed)
            log "attach job for $sid exited prematurely (failed) during settle window"
            outcome=failed
            ;;
          exited)
            outcome=settled
            ;;
          running)
            if [ "$elapsed" -ge "$settle_secs" ]; then outcome=settled; fi
            ;;
        esac
        [ -n "$outcome" ] && break

        if [ "$elapsed" -ge "$wait_timeout" ]; then
          outcome=unknown
          break
        fi

        sleep 0.2
      done

      case "$outcome" in
        settled)
          log "tab opened and attach settled in pane $pane_id for $sid"
          exit 0
          ;;
        unknown)
          log "could not confirm attach for $sid within ''${wait_timeout}s (nvim not answering status, or helper lacks status()); not retrying"
          exit 8
          ;;
      esac

      if [ "$attempt" -ge "$max_attempts" ]; then
        log "attach failed to settle after $max_attempts attempts"
        exit 6
      fi
    done
  '';
}
