#!/usr/bin/env bash
# Unit tests for oc-auto-attach helper functions.
# Mirror the helpers from default.nix and exercise them directly.
# Run: bash test-project-key.sh
#
# Wired into `nix flake check` as checks.oc-auto-attach (flake.nix). Before
# 2026-08-04 it was wired into NOTHING -- pkgs/oc-auto-attach/default.nix sets
# no doCheck/checkPhase and CI runs only `nix flake check` -- so every assertion
# below was, in flake.nix's own words, documentation with a shebang
# (workstation-pscu). Two things follow from that history and must not be
# undone:
#
#   1. TOOL ABSENCE IS FATAL INSIDE A NIX BUILD. Every optional-dependency
#      branch below SKIPs when its tool is missing, which is correct for a
#      developer laptop and catastrophic in CI: with jq/tmux/nvim absent this
#      suite printed "all oc-auto-attach helper tests passed" and exited 0
#      having silently dropped 20 of its 71 assertions -- including every
#      interesting one. Any runner that guarantees the tools sets
#      OC_AA_REQUIRE_ALL_TOOLS=1, which turns a missing tool into a hard
#      failure. That is POSITIVE CONTROL on purpose: the obvious heuristic,
#      "NIX_BUILD_TOP is set, so we are inside a Nix build", is simply false --
#      `nix-shell` exports NIX_BUILD_TOP=/tmp/nix-shell-<pid> and
#      IN_NIX_SHELL=impure, so a developer in any nix-shell without tmux would
#      get a hard failure whose message ("check is mis-wired") is a lie.
#      Sniffing the ambient environment guesses; an env var the runner sets
#      states. Forgetting to set it cannot open a silent hole either: the
#      flake check greps for the full tally and for the absence of SKIP.
#
#   2. THE ASSERTION COUNT IS ASSERTED. Reaching the end proves nothing about
#      how much ran; a suite that asserts nothing also exits 0. EXPECTED_ASSERTIONS
#      pins the number, so silently losing coverage fails loudly instead.

set -o errexit -o nounset -o pipefail

# Total assertions this suite makes when nothing is skipped. Bump it in the same
# commit that adds or removes an assertion -- a diff that changes coverage
# without touching this number is exactly the silent drift this pins down.
EXPECTED_ASSERTIONS=128

ASSERT_COUNT=0
SKIP_COUNT=0

# pass <msg>: record and report one satisfied assertion. Every PASS in this file
# goes through here so the count cannot drift from what is printed.
pass() {
  ASSERT_COUNT=$((ASSERT_COUNT + 1))
  printf 'PASS  %s\n' "$1"
}

# require_tool <tool> <what-would-be-skipped>: 0 if the tool is usable, 1 if the
# caller should SKIP. When OC_AA_REQUIRE_ALL_TOOLS is set there is no third
# option -- the runner promised the tool, so absence is a mis-wired check, not a
# degraded environment, and skipping would restore the blind spot this suite was
# un-blinded to fix.
require_tool() {
  local tool="$1" what="$2"
  if command -v "$tool" >/dev/null 2>&1; then
    return 0
  fi
  if [ -n "${OC_AA_REQUIRE_ALL_TOOLS:-}" ]; then
    printf 'FAIL  %s: %s missing but OC_AA_REQUIRE_ALL_TOOLS is set (check is mis-wired)\n' "$what" "$tool"
    exit 1
  fi
  printf 'SKIP  %s (%s not on PATH)\n' "$what" "$tool"
  SKIP_COUNT=$((SKIP_COUNT + 1))
  return 1
}

# Absolute repo root, so every path below is independent of the caller's cwd.
# The nvim harness used to `loadfile` a path relative to cwd, which meant the
# suite passed from the repo root and failed from its own directory -- and a
# Nix build runs from neither by default.
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"

# nvim writes state/shada under $HOME; in a Nix sandbox HOME is /homeless-shelter
# and unwritable. Give it a scratch one there (TMPDIR is the build dir, which Nix
# removes for us). Outside the sandbox the caller's HOME is left alone -- these
# tests read it symbolically and asserting against the real one is the point.
if [ ! -w "${HOME:-/nonexistent}" ]; then
  export HOME="${TMPDIR:-/tmp}/oc-aa-test-home-$$"
  mkdir -p "$HOME"
fi

# ---- helpers under test (mirror of default.nix) -----------------------------

# project_key: collapse ~/projects/<P>/(/.worktrees/<W>)?(/.*)? -> ~/projects/<P>,
# and a stall-watch coord-sessions/<dir> -> the coord-sessions root.
project_key() {
  local dir="$1"
  if [[ "$dir" =~ ^"${HOME}/projects/"([^/]+)(/.*)?$ ]]; then
    printf '%s/projects/%s\n' "$HOME" "${BASH_REMATCH[1]}"
  elif [[ "$dir" == "$HOME/.local/state/stall-watch/coord-sessions" || "$dir" == "$HOME/.local/state/stall-watch/coord-sessions"/* ]]; then
    printf '%s\n' "$HOME/.local/state/stall-watch/coord-sessions"
  else
    printf '%s\n' "$dir"
  fi
}

# window_name: the tmux window name oc-auto-attach derives for a session dir.
# Mirrors the same branch as project_key in default.nix: for ~/projects/<P>[/...]
# it is <P>; otherwise it is basename(dir). Kept in lockstep with the source by
# the derivation grep guard in the production-source check below (same guard
# also covers project_key).
window_name() {
  local dir="$1"
  if [[ "$dir" =~ ^"${HOME}/projects/"([^/]+)(/.*)?$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  elif [[ "$dir" == "$HOME/.local/state/stall-watch/coord-sessions" || "$dir" == "$HOME/.local/state/stall-watch/coord-sessions"/* ]]; then
    printf '%s\n' coordinators
  else
    printf '%s\n' "$(basename "$dir")"
  fi
}

# resolve_nvims: prefer $OC_NVIMS_BIN (if set and executable), else
# fall back to `command -v nvims`. Prints path on stdout, exits 0
# on success; prints nothing and exits 1 if neither is usable.
# Stale / unusable $OC_NVIMS_BIN logs a warning to stderr and falls
# back, so an out-of-date systemd env doesn't strand interactive users.
resolve_nvims() {
  if [ -n "${OC_NVIMS_BIN:-}" ]; then
    if [ -x "$OC_NVIMS_BIN" ]; then
      printf '%s\n' "$OC_NVIMS_BIN"
      return 0
    fi
    printf '[oc-auto-attach] OC_NVIMS_BIN=%s is set but not executable; falling back to PATH\n' \
      "$OC_NVIMS_BIN" >&2
  fi
  local found
  found="$(command -v nvims || true)"
  if [ -n "$found" ]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

# parse_serve_url <route-json-body> <fallback-url>: extract .apiBase from a
# pigeon GET /route or POST /place JSON body and print it. Falls back to
# <fallback-url> when the body is empty, not JSON, or the serve-URL field is
# absent/null/empty. Accepts BOTH `apiBase` (route, camelCase) and `api_base`
# (place, snake_case). Pure (no network) so the production caller does the curl
# and hands the body in. Mirror of the production function in default.nix;
# exercised by the tests below and kept in lockstep by the source-grep guard.
parse_serve_url() {
  local body="$1" fallback="$2" api
  api="$(printf '%s' "$body" | jq -r '.apiBase // .api_base // empty' 2>/dev/null || true)"
  if [ -n "$api" ] && [ "$api" != "null" ]; then
    printf '%s\n' "$api"
  else
    printf '%s\n' "$fallback"
  fi
}

# classify_session_probe <http_code> <body>: decide what the step-1 readiness
# loop should do with ONE `GET /session/<id>` result. Prints exactly one line:
#   FOUND <directory>  200 with a non-empty .directory -> attach can proceed.
#   MISS               404: the session is absent.
#                      A 404 from the routed owner is CONCLUSIVE -- waiting cannot
#                      make it appear. The loop gives up fast (after a short
#                      grace for the launch-commit race) instead of burning the
#                      whole 30s window (workstation-ovqu).
#   WAIT               anything else -- empty/000 (connection refused, or a
#                      --max-time abort while the event loop is wedged), 5xx, or
#                      200 without a directory yet -- a TRANSIENT condition;
#                      keep polling through the full timeout.
# Mirror of the production function in default.nix; kept in lockstep by the
# source-grep guard at the bottom. Needs jq (a runtimeInput of the package).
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

# list_session_panes <session-name>: emit "pane_id|cmd|path" for every pane in
# the named session ONLY. We filter `list-panes -a` on #{session_name} rather
# than `list-panes -s -t "=<name>"` because the latter is NOT a robust session
# target: tmux resolves "=<name>" through the WINDOW namespace of the active
# session first, so a window literally named <name> (e.g. an nvim editing
# ~/projects/<name>) hijacks the scan and returns that window's session
# (usually `main`) instead of the session called <name>. Mirror of the
# production function in default.nix; exercised by the tmux tests below.
list_session_panes() {
  local session="$1"
  tmux list-panes -a -f "#{==:#{session_name},$session}" \
    -F '#{pane_id}|#{pane_current_command}|#{pane_current_path}' 2>/dev/null || true
}

# resolve_pigeon_auth: resolve pigeon bearer auth token at call time.
# Mirror of default.nix function.
resolve_pigeon_auth() {
  local token="${PIGEON_DAEMON_AUTH_TOKEN:-}"
  token="$(printf '%s' "$token" | tr -d '[:space:]')"
  if [ -z "$token" ]; then
    local token_file="${PIGEON_DAEMON_AUTH_TOKEN_FILE:-/run/secrets/pigeon_daemon_auth_token}"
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

# ---- test infrastructure ----------------------------------------------------

assert_eq() {
  local expected="$1" actual="$2" msg="$3"
  if [ "$expected" = "$actual" ]; then
    pass "$msg"
  else
    printf 'FAIL  %s\n        expected: %s\n        actual:   %s\n' "$msg" "$expected" "$actual"
    exit 1
  fi
}

assert_exit() {
  local expected_rc="$1" actual_rc="$2" msg="$3"
  if [ "$expected_rc" = "$actual_rc" ]; then
    pass "$msg"
  else
    printf 'FAIL  %s\n        expected exit: %s\n        actual exit:   %s\n' "$msg" "$expected_rc" "$actual_rc"
    exit 1
  fi
}

# ---- project_key / window_name tests ----------------------------------------

assert_eq "$HOME/projects/pigeon"      "$(project_key "$HOME/projects/pigeon")"                                    "project_key: project root"
assert_eq "$HOME/projects/pigeon"      "$(project_key "$HOME/projects/pigeon/foo/bar")"                            "project_key: subdir"
assert_eq "$HOME/projects/pigeon"      "$(project_key "$HOME/projects/pigeon/.worktrees/feature-x")"               "project_key: worktree root"
assert_eq "$HOME/projects/pigeon"      "$(project_key "$HOME/projects/pigeon/.worktrees/feature-x/foo/bar")"       "project_key: worktree subdir"
assert_eq "$HOME/projects/workstation" "$(project_key "$HOME/projects/workstation/.worktrees/launch-auto-attach")" "project_key: another project worktree"
assert_eq "/tmp/foo"                   "$(project_key "/tmp/foo")"                                                 "project_key: non-project path"
assert_eq "$HOME"                      "$(project_key "$HOME")"                                                    "project_key: bare home"

# A dir directly under $HOME (not a ~/projects path) must stay verbatim, so
# window_name is just its basename. Any caller that launches into such a dir
# depends on this; `$HOME/morning` is the historical example.
assert_eq "$HOME/morning" "$(project_key "$HOME/morning")" "project_key: bare \$HOME/<dir> stays verbatim"
assert_eq "morning"       "$(window_name "$HOME/morning")" "window_name: bare \$HOME/<dir> -> basename"
# Lock the window_name mirror against the /projects branch too, so the mirror
# itself is trustworthy (matches project_key's own cases above).
assert_eq "pigeon"      "$(window_name "$HOME/projects/pigeon")"             "window_name: project root -> project name"
assert_eq "pigeon"      "$(window_name "$HOME/projects/pigeon/foo/bar")"     "window_name: project subdir -> project name"
assert_eq "workstation" "$(window_name "$HOME/projects/workstation/.worktrees/x")" "window_name: worktree -> project name"
assert_eq "foo"         "$(window_name "/tmp/foo")"                          "window_name: non-project path -> basename"

# Stall-watch coordinators (workstation-f8qg). Each one runs in its own
# coord-sessions/<tag>-<ms> dir; collapsing them to the coord-sessions root puts
# them all in ONE "coordinators" window, one nvim, a tab each, instead of a
# window per coordinator. The root is fixed (eng-agent-platform
# stallwatch/config.py STATE_DIR).
coord_root="$HOME/.local/state/stall-watch/coord-sessions"
assert_eq "$coord_root"  "$(project_key "$coord_root/oms-baf-contract-1792617933815")" "project_key: coordinator dir -> coord-sessions root"
assert_eq "coordinators" "$(window_name "$coord_root/oms-baf-contract-1792617933815")" "window_name: coordinator dir -> coordinators"
assert_eq "$coord_root"  "$(project_key "$coord_root")"                                "project_key: coord-sessions root itself"
# Anchored on the slash: a sibling that merely shares the prefix is not a coordinator.
assert_eq "${coord_root}-old/x" "$(project_key "${coord_root}-old/x")"                 "project_key: coord-sessions-<suffix> sibling stays verbatim"
assert_eq "x"            "$(window_name "${coord_root}-old/x")"                        "window_name: coord-sessions-<suffix> sibling -> basename"

# ---- resolve_nvims tests ----------------------------------------------------

# Stage a fake executable and a fake non-executable file we can point
# OC_NVIMS_BIN at, and a fake PATH-discoverable `nvims` for fallback tests.
nvims_tmpdir="$(mktemp -d)"
trap 'rm -rf "$nvims_tmpdir"' EXIT

fake_env_nvims="$nvims_tmpdir/env-nvims"
printf '#!/bin/sh\necho env-nvims\n' > "$fake_env_nvims"
chmod +x "$fake_env_nvims"

nonexec_path="$nvims_tmpdir/not-executable"
printf 'not a binary\n' > "$nonexec_path"
chmod 644 "$nonexec_path"

fake_path_dir="$nvims_tmpdir/path"
mkdir -p "$fake_path_dir"
fake_path_nvims="$fake_path_dir/nvims"
printf '#!/bin/sh\necho path-nvims\n' > "$fake_path_nvims"
chmod +x "$fake_path_nvims"

# Scenario 1: OC_NVIMS_BIN points to an executable -> use it, ignore PATH.
out="$(OC_NVIMS_BIN="$fake_env_nvims" PATH="$fake_path_dir" resolve_nvims 2>/dev/null)"
assert_eq "$fake_env_nvims" "$out" "resolve_nvims: env var with executable wins over PATH"

# Scenario 2: OC_NVIMS_BIN unset, nvims discoverable on PATH -> fall back.
unset_out="$(unset OC_NVIMS_BIN; PATH="$fake_path_dir" resolve_nvims 2>/dev/null)"
assert_eq "$fake_path_nvims" "$unset_out" "resolve_nvims: unset env falls back to PATH"

# Scenario 3: OC_NVIMS_BIN empty string -> treat as unset, fall back to PATH.
empty_out="$(OC_NVIMS_BIN="" PATH="$fake_path_dir" resolve_nvims 2>/dev/null)"
assert_eq "$fake_path_nvims" "$empty_out" "resolve_nvims: empty env falls back to PATH"

# Scenario 4: OC_NVIMS_BIN points to non-executable file -> warn, fall back.
fallback_out="$(OC_NVIMS_BIN="$nonexec_path" PATH="$fake_path_dir" resolve_nvims 2>/dev/null)"
assert_eq "$fake_path_nvims" "$fallback_out" "resolve_nvims: stale env falls back to PATH"

# Scenario 5: OC_NVIMS_BIN points to nonexistent path -> warn, fall back.
missing_out="$(OC_NVIMS_BIN="$nvims_tmpdir/does-not-exist" PATH="$fake_path_dir" resolve_nvims 2>/dev/null)"
assert_eq "$fake_path_nvims" "$missing_out" "resolve_nvims: missing env falls back to PATH"

# Scenario 6: stale env should emit a warning on stderr.
warn_stderr="$(OC_NVIMS_BIN="$nonexec_path" PATH="$fake_path_dir" resolve_nvims 2>&1 >/dev/null)"
case "$warn_stderr" in
  *"OC_NVIMS_BIN=$nonexec_path is set but not executable"*) pass 'resolve_nvims: warns on stale env' ;;
  *) printf 'FAIL  resolve_nvims: warns on stale env\n        stderr: %s\n' "$warn_stderr"; exit 1 ;;
esac

# Scenario 7: nothing set, nothing on PATH -> exit 1, empty stdout.
set +e
none_out="$(unset OC_NVIMS_BIN; PATH="$nvims_tmpdir/empty" resolve_nvims 2>/dev/null)"
none_rc=$?
set -e
assert_eq ""  "$none_out" "resolve_nvims: nothing available -> empty stdout"
assert_exit "1" "$none_rc"  "resolve_nvims: nothing available -> exit 1"

# ---- parse_serve_url tests --------------------------------------------------
#
# Pool-aware serve resolution: oc-auto-attach asks pigeon's GET /route which
# serve owns a session, then attaches the TUI there. parse_serve_url is the
# pure parse+fallback core. The whole point is that ANY malformed/absent
# response degrades to the caller's fallback (today's :4096), so the fix can
# never be worse than the pre-pool behavior. Needs jq (a runtimeInput of the
# package); SKIP if absent in a stripped shell.
fallback_url="http://127.0.0.1:4096"
if require_tool jq 'parse_serve_url tests'; then
  # Happy path: a real /route body routes the TUI to the owning serve (:4097).
  route_body='{"sessionId":"ses_x","serveId":"serve-1","apiBase":"http://127.0.0.1:4097","eventUrl":"http://127.0.0.1:4097/event?session_ids=ses_x"}'
  assert_eq "http://127.0.0.1:4097" "$(parse_serve_url "$route_body" "$fallback_url")" \
    "parse_serve_url: valid route body -> apiBase (owning serve)"

  # Empty body (pigeon down / curl failed) -> fallback.
  assert_eq "$fallback_url" "$(parse_serve_url "" "$fallback_url")" \
    "parse_serve_url: empty body -> fallback"

  # Non-JSON garbage (proxy error page, partial read) -> fallback.
  assert_eq "$fallback_url" "$(parse_serve_url "not json at all" "$fallback_url")" \
    "parse_serve_url: non-JSON body -> fallback"

  # Valid JSON but no apiBase field -> fallback.
  assert_eq "$fallback_url" "$(parse_serve_url '{"sessionId":"ses_x"}' "$fallback_url")" \
    "parse_serve_url: JSON without apiBase -> fallback"

  # apiBase present but null -> fallback.
  assert_eq "$fallback_url" "$(parse_serve_url '{"apiBase":null}' "$fallback_url")" \
    "parse_serve_url: apiBase null -> fallback"

  # apiBase present but empty string -> fallback.
  assert_eq "$fallback_url" "$(parse_serve_url '{"apiBase":""}' "$fallback_url")" \
    "parse_serve_url: apiBase empty string -> fallback"

  # POST /place returns snake_case api_base (GET /route returns camelCase
  # apiBase). parse_serve_url must accept BOTH so it can parse a /place response
  # for the authoritative owning serve as well as a /route response.
  place_body='{"ok":true,"session_id":"ses_x","serve_id":"serve-1","api_base":"http://127.0.0.1:4097","event_url":"http://127.0.0.1:4097/event?session_ids=ses_x"}'
  assert_eq "http://127.0.0.1:4097" "$(parse_serve_url "$place_body" "$fallback_url")" \
    "parse_serve_url: /place api_base (snake_case) -> owning serve"

  # api_base present but null/empty -> fallback (mirror the apiBase cases).
  assert_eq "$fallback_url" "$(parse_serve_url '{"api_base":null}' "$fallback_url")" \
    "parse_serve_url: api_base null -> fallback"
  assert_eq "$fallback_url" "$(parse_serve_url '{"api_base":""}' "$fallback_url")" \
    "parse_serve_url: api_base empty string -> fallback"
fi

# ---- classify_session_probe tests -------------------------------------------
#
# The step-1 readiness loop must distinguish a DEFINITIVE 404 (the session is
# absent -> give up fast) from a TRANSIENT stall
# (a 000 --max-time abort while the event loop is wedged, or a 5xx -> keep
# polling the full 30s). Before this fix oc-auto-attach swallowed the 404 with
# `curl -sf ... || true` and burned the whole 30s window on a session that
# could never appear -- a manual attach of a stale/nonexistent sid hung the
# terminal for 30s (workstation-ovqu). Needs jq (a runtimeInput); SKIP if absent.
if require_tool jq 'classify_session_probe tests'; then
  assert_eq "FOUND /home/dev/projects/workstation" \
    "$(classify_session_probe 200 '{"directory":"/home/dev/projects/workstation"}')" \
    "classify_session_probe: 200 + directory -> FOUND <dir>"

  # The fix: a real 404 (live serve, NotFoundError body) is a definitive MISS.
  assert_eq "MISS" \
    "$(classify_session_probe 404 '{"name":"NotFoundError","data":{"message":"Session not found"}}')" \
    "classify_session_probe: 404 -> MISS (definitive, fast-fail)"

  # Transient: curl could not connect / --max-time aborted a wedged event loop.
  # http_code is 000; the loop must keep polling, NOT give up like a 404.
  assert_eq "WAIT" \
    "$(classify_session_probe 000 '')" \
    "classify_session_probe: 000 (connect refused / timeout) -> WAIT (transient)"

  # Transient: serve returned a 5xx -> keep polling.
  assert_eq "WAIT" \
    "$(classify_session_probe 503 'service unavailable')" \
    "classify_session_probe: 5xx -> WAIT (transient)"

  # 200 but the session row has no directory yet -> not ready, keep polling.
  assert_eq "WAIT" \
    "$(classify_session_probe 200 '{"id":"ses_x"}')" \
    "classify_session_probe: 200 without directory -> WAIT (transient)"

  # 200 with an explicit null directory -> same as missing -> keep polling.
  assert_eq "WAIT" \
    "$(classify_session_probe 200 '{"directory":null}')" \
    "classify_session_probe: 200 with null directory -> WAIT"
fi

# ---- resolve_pigeon_auth tests ----------------------------------------------
# Test 1: env var set
PIGEON_DAEMON_AUTH_TOKEN="  env_token_aa  "
resolve_pigeon_auth
assert_eq "2" "${#place_auth[@]}" "resolve_pigeon_auth: env set yields auth array of length 2"
assert_eq "Authorization: Bearer env_token_aa" "${place_auth[1]}" "resolve_pigeon_auth: env set second element Bearer token"

# Test 2: env unset, token file present
unset PIGEON_DAEMON_AUTH_TOKEN
tf_aa="$(mktemp)"
printf "  file_token_aa \n" > "$tf_aa"
PIGEON_DAEMON_AUTH_TOKEN_FILE="$tf_aa"
resolve_pigeon_auth
rm -f "$tf_aa"
assert_eq "2" "${#place_auth[@]}" "resolve_pigeon_auth: file fallback yields auth array of length 2"
assert_eq "Authorization: Bearer file_token_aa" "${place_auth[1]}" "resolve_pigeon_auth: file fallback token trimmed"

# Test 3: neither set
unset PIGEON_DAEMON_AUTH_TOKEN
PIGEON_DAEMON_AUTH_TOKEN_FILE="/nonexistent/pigeon_token_test"
resolve_pigeon_auth
assert_eq "0" "${#place_auth[@]}" "resolve_pigeon_auth: neither set yields empty auth array"
unset PIGEON_DAEMON_AUTH_TOKEN_FILE

# ---- list_session_panes tests (real tmux) -----------------------------------
#
# Regression for the window/session name collision: when a window in the
# user's `main` session is literally named the same as the confined target
# session (e.g. `lgtm`, because they have nvim open on ~/projects/lgtm), the
# old `list-panes -s -t "=lgtm"` scan resolved to that window's session and
# leaked `main`'s panes -- so lgtm-dispatched review/gather tabs landed in
# `main`. list_session_panes must return ONLY the target session's panes.
#
# Needs a real tmux; SKIP if absent (e.g. stripped CI shell).
if require_tool tmux 'list_session_panes tmux tests'; then
  scan_sock="oc_aa_scan_test_$$"
  scan_tmpdir="$(mktemp -d)"
  scan_cleanup() {
    # `command tmux` so this is correct whether or not the tmux shadow
    # function (defined below) is active when the EXIT trap fires.
    command tmux -L "$scan_sock" kill-server 2>/dev/null || true
    rm -rf "$scan_tmpdir"
  }
  trap 'rm -rf "$nvims_tmpdir"; scan_cleanup' EXIT

  mkdir -p "$scan_tmpdir/proj-a" "$scan_tmpdir/proj-b"

  # Isolate from the caller's tmux client env. A headless opencode serve
  # inherits leaked TMUX / TMUX_PANE from the viewer pane it was launched
  # under (same env-leak family as workstation-8iqt). Leaving them set lets
  # the caller's environment perturb `tmux -L <sock> new-session` against the
  # isolated server; unset them so this block is deterministic from ANY
  # caller env (interactive shell, inside tmux, or headless serve loop).
  unset TMUX TMUX_PANE

  # Isolated tmux server (-L) so we never touch the user's real sessions.
  # Session `lgtm` holds a pane whose cwd is proj-a (what we want to find).
  tmux -L "$scan_sock" new-session -d -s lgtm -c "$scan_tmpdir/proj-a" -n protos
  # Session `main` holds a pane whose cwd is proj-b, in a window NAMED `lgtm`
  # -- the collision that fooled the old `-s -t "=lgtm"` scan.
  tmux -L "$scan_sock" new-session -d -s main -c "$scan_tmpdir/proj-b" -n placeholder
  tmux -L "$scan_sock" rename-window -t main:0 lgtm

  # Point list_session_panes at the isolated server for the duration of the
  # scan tests by shadowing `tmux` with a wrapper that injects -L.
  tmux() { command tmux -L "$scan_sock" "$@"; }

  # `new-session -d` returns as soon as the session exists, but the pane's
  # shell may not have exec'd / chdir'd yet: a freshly forked pane can briefly
  # report the server bootstrap command ("tmux") and the launch cwd (this
  # repo) instead of the shell sitting in proj-a. Under heavy load that window
  # widened enough for the assertions below to read a half-born pane and fail
  # (workstation-kpv9: `out: %0|tmux|/home/.../workstation`). Poll until BOTH
  # isolated panes report their expected cwd before scanning, and fail FAST
  # with a clear setup diagnostic if they never settle -- so a half-born pane
  # can never masquerade as a list_session_panes logic bug. (`SECONDS` is a
  # bash builtin counting whole seconds since shell start.)
  #
  # The deadline is 30s, not the 5s that sufficed locally: this now runs in CI
  # alongside every other check on a shared aarch64 runner, and the repo already
  # documents 5-15s stalls for its own processes under load (default.nix:285).
  # The deadline only costs time when something is actually broken, and a check
  # that flakes under load gets disabled -- which would restore the blindness
  # this whole change exists to end.
  settle_deadline=$(( SECONDS + 30 ))
  while :; do
    panes_a="$(list_session_panes lgtm)"
    panes_b="$(list_session_panes main)"
    if [[ "$panes_a" == *"$scan_tmpdir/proj-a"* && "$panes_b" == *"$scan_tmpdir/proj-b"* ]]; then
      break
    fi
    if [ "$SECONDS" -ge "$settle_deadline" ]; then
      printf 'FAIL  list_session_panes: isolated tmux server never settled (setup)\n        lgtm: %s\n        main: %s\n' \
        "$panes_a" "$panes_b"
      exit 1
    fi
    sleep 0.1
  done

  scan_out="$(list_session_panes lgtm)"

  case "$scan_out" in
    *"$scan_tmpdir/proj-a"*)
      pass 'list_session_panes: returns target session pane' ;;
    *)
      printf 'FAIL  list_session_panes: returns target session pane\n        out: %s\n' "$scan_out"; exit 1 ;;
  esac

  case "$scan_out" in
    *"$scan_tmpdir/proj-b"*)
      printf 'FAIL  list_session_panes: leaks main-session pane via window-name collision\n        out: %s\n' "$scan_out"; exit 1 ;;
    *)
      pass 'list_session_panes: ignores same-named window in another session' ;;
  esac

  unset -f tmux
  scan_cleanup
  trap 'rm -rf "$nvims_tmpdir"' EXIT
fi

# ---- production-script integration check ------------------------------------
#
# The unit tests above exercise a mirror of the helper logic. This check
# proves that the actual built oc-auto-attach script also defines the
# helpers we just tested, so the two definitions can't silently diverge
# without one of these assertions tripping. We grep the built artifact
# rather than the .nix file because the .nix file embeds the script as
# a string with shell interpolations escaped; the built script is what
# actually runs in production.
#
# Skipped if oc-auto-attach isn't on PATH (e.g. running this test in a
# stripped-down CI shell). In that case the unit tests above still run.
oc_aa="$(command -v oc-auto-attach || true)"
if [ -n "$oc_aa" ]; then
  if grep -q '^[[:space:]]*resolve_nvims()' "$oc_aa"; then
    pass 'production script defines resolve_nvims'
  else
    printf 'FAIL  production script defines resolve_nvims\n        not found in: %s\n' "$oc_aa"
    exit 1
  fi
  if grep -q 'OC_NVIMS_BIN' "$oc_aa"; then
    pass 'production script honors OC_NVIMS_BIN'
  else
    printf 'FAIL  production script honors OC_NVIMS_BIN\n        OC_NVIMS_BIN never referenced in: %s\n' "$oc_aa"
    exit 1
  fi

  # Goose sessions (honk-9qf.15.11), run against the BUILT script with a fake
  # honk. Each case exits before tmux is touched. FRONTDOOR_URL points at a dead
  # port: had a goose id fallen into the opencode probe it would poll for 30s
  # and exit 2, so a fast exit 3 is proof the goose branch ran.
  goose_tmp="$(mktemp -d)"
  fake_honk() { # fake_honk <bash body>
    printf '#!%s\n%s\n' "$(command -v bash)" "$1" >"$goose_tmp/honk"
    chmod +x "$goose_tmp/honk"
  }
  run_goose() { # run_goose <sid>; prints the exit code
    local rc=0
    OC_AA_HONK_BIN="$goose_tmp/honk" FRONTDOOR_URL=http://127.0.0.1:1 \
      timeout 20 "$oc_aa" "$1" >/dev/null 2>"$goose_tmp/err" || rc=$?
    printf '%s' "$rc"
  }
  fake_honk "echo '[]'"
  assert_exit 1 "$(run_goose 'goose:2026;rm')" 'goose: malformed goose id is rejected (exit 1)'
  assert_exit 1 "$(run_goose 'goose:')" 'goose: empty goose id is rejected (exit 1)'
  assert_exit 1 "$(run_goose 'goose:abc')" 'goose: non-numeric goose id is rejected (exit 1)'
  fake_honk "[ \"\$1 \$2 \$3 \$4\" = 'list --json --ids 20261019_7' ] || exit 9; echo '[{\"sessionId\":\"20261019_8\",\"cwd\":\"/x\",\"archivedAt\":null}]'"
  assert_exit 3 "$(OC_AA_GOOSE_GRACE_SECS=1 run_goose 'goose:20261019_7')" 'goose: a session honk does not list is not found (exit 3, no front-door probe)'
  echo 0 >"$goose_tmp/count"
  fake_honk "c=\$(cat '$goose_tmp/count' 2>/dev/null || echo 0); echo \$((c + 1)) >'$goose_tmp/count'; echo '[{\"sessionId\":\"20261019_7\",\"cwd\":\"/x\",\"archivedAt\":\"2026-10-19T00:00:00Z\"}]'"
  assert_exit 3 "$(OC_AA_GOOSE_GRACE_SECS=10 run_goose 'goose:20261019_7')" 'goose: an archived session is not found (exit 3)'
  assert_eq "1" "$(cat "$goose_tmp/count")" 'goose: an archived session exits 3 without polling'
  echo 0 >"$goose_tmp/count"
  fake_honk "c=\$(cat '$goose_tmp/count' 2>/dev/null || echo 0); echo \$((c + 1)) >'$goose_tmp/count'; echo '[{\"sessionId\":\"20261019_7\",\"cwd\":\"/nonexistent/goose-cwd\",\"archivedAt\":null}]'"
  assert_exit 3 "$(OC_AA_GOOSE_GRACE_SECS=10 run_goose 'goose:20261019_7')" 'goose: a session whose directory is gone is exit 3'
  assert_eq "1" "$(cat "$goose_tmp/count")" 'goose: a gone directory exits 3 without polling'
  if grep -q 'no longer exists' "$goose_tmp/err"; then
    pass 'goose: a gone directory is named in the log'
  else
    printf 'FAIL  goose: a gone directory is named in the log\n        log: %s\n' "$(cat "$goose_tmp/err")"
    exit 1
  fi
  echo 0 >"$goose_tmp/count"
  fake_honk "c=\$(cat '$goose_tmp/count' 2>/dev/null || echo 0); echo \$((c + 1)) >'$goose_tmp/count'; echo '[{\"sessionId\":\"20261019_7\",\"cwd\":null,\"archivedAt\":null}]'"
  assert_exit 3 "$(OC_AA_GOOSE_GRACE_SECS=10 run_goose 'goose:20261019_7')" 'goose: a session without recorded directory is exit 3'
  assert_eq "1" "$(cat "$goose_tmp/count")" 'goose: a session without recorded directory exits 3 without polling'
  if grep -q 'has no recorded directory' "$goose_tmp/err"; then
    pass 'goose: a missing directory is named in the log'
  else
    printf 'FAIL  goose: a missing directory is named in the log\n        log: %s\n' "$(cat "$goose_tmp/err")"
    exit 1
  fi
  fake_honk "echo 'connection failed: refused' >&2; exit 1"
  assert_exit 2 "$(OC_AA_GOOSE_GRACE_SECS=1 run_goose 'goose:20261019_7')" 'goose: honk failing is "could not find out" (exit 2)'
  if grep -q 'connection failed: refused' "$goose_tmp/err"; then
    pass 'goose: honk failure text reaches the log'
  else
    printf 'FAIL  goose: honk failure text reaches the log\n        log: %s\n' "$(cat "$goose_tmp/err")"
    exit 1
  fi
  fake_honk "echo 'not json'"
  assert_exit 2 "$(OC_AA_GOOSE_GRACE_SECS=1 run_goose 'goose:20261019_7')" 'goose: unparseable honk output is exit 2'

  # A session appearing on the Nth poll is found and resolved
  echo 0 >"$goose_tmp/count"
  fake_honk "c=\$(cat '$goose_tmp/count' 2>/dev/null || echo 0); c=\$((c + 1)); echo \$c >'$goose_tmp/count'; if [ \$c -lt 3 ]; then echo '[]'; else echo '[{\"sessionId\":\"20261019_7\",\"cwd\":\"$goose_tmp\",\"archivedAt\":null}]'; fi"
  app_rc="$(OC_AA_GOOSE_GRACE_SECS=5 run_goose 'goose:20261019_7')"
  assert_eq "3" "$(cat "$goose_tmp/count")" 'goose: session appearing on 3rd call polls 3 times'
  if [ "$app_rc" -ne 2 ] && [ "$app_rc" -ne 3 ]; then
    pass 'goose: resolved session proceeds past resolution (exit code distinguishable from 2 and 3)'
  else
    printf 'FAIL  goose: resolved session proceeds past resolution\n        expected exit != 2 and != 3, got: %s\n' "$app_rc"
    exit 1
  fi
  if grep -q "goose session 20261019_7 dir=$goose_tmp" "$goose_tmp/err"; then
    pass 'goose: session appearing on 3rd call is found and resolved'
  else
    printf 'FAIL  goose: session appearing on 3rd call is found and resolved\n        log: %s\n' "$(cat "$goose_tmp/err")"
    exit 1
  fi

  # Grace validation
  fake_honk "echo '[{\"sessionId\":\"20261019_7\",\"cwd\":\"/nonexistent/goose-cwd\",\"archivedAt\":null}]'"
  assert_exit 3 "$(OC_AA_GOOSE_GRACE_SECS="invalid" run_goose 'goose:20261019_7')" 'goose: invalid OC_AA_GOOSE_GRACE_SECS still resolves session list'
  if grep -q "OC_AA_GOOSE_GRACE_SECS='invalid' is not a non-negative integer; defaulting to 10" "$goose_tmp/err"; then
    pass 'goose: invalid OC_AA_GOOSE_GRACE_SECS logs a warning and defaults to 10'
  else
    printf 'FAIL  goose: invalid OC_AA_GOOSE_GRACE_SECS logs a warning\n        log: %s\n' "$(cat "$goose_tmp/err")"
    exit 1
  fi

  fake_honk "echo '[{\"sessionId\":\"20261019_7\",\"cwd\":\"/nonexistent/goose-cwd\",\"archivedAt\":null}]'"
  assert_exit 3 "$(OC_AA_GOOSE_GRACE_SECS="08" run_goose 'goose:20261019_7')" 'goose: leading-zero OC_AA_GOOSE_GRACE_SECS is accepted without octal error'

  echo 0 >"$goose_tmp/count"
  fake_honk "c=\$(cat '$goose_tmp/count' 2>/dev/null || echo 0); echo \$((c + 1)) >'$goose_tmp/count'; echo '[]'"
  assert_exit 3 "$(OC_AA_GOOSE_GRACE_SECS=0 run_goose 'goose:20261019_7')" 'goose: grace 0 exits 3 on not-found'
  assert_eq "1" "$(cat "$goose_tmp/count")" 'goose: grace 0 performs only one attempt'
  rm -rf "$goose_tmp"
  # An nvim running pre-goose Lua refuses the open (returns 0). Driving that
  # needs a live tmux pane and nvim, so it is pinned by source instead.
  if grep -q 'refused to open' "$oc_aa" && grep -q 'exit 10' "$oc_aa"; then
    pass 'goose: a refused open (old nvim Lua) exits 10 with a reason'
  else
    printf 'FAIL  goose: a refused open (old nvim Lua) exits 10 with a reason\n        not found in: %s\n' "$oc_aa"
    exit 1
  fi
elif [ -n "${OC_AA_REQUIRE_ALL_TOOLS:-}" ]; then
  # The runner promised oc-auto-attach on PATH; absence means mis-wiring.
  printf 'FAIL  production-script integration check: oc-auto-attach missing but OC_AA_REQUIRE_ALL_TOOLS is set (check is mis-wired)\n'
  exit 1
else
  printf 'SKIP  production-script integration check (oc-auto-attach not on PATH)\n'
  SKIP_COUNT=$((SKIP_COUNT + 1))
fi

# ---- production-source check (default.nix) -----------------------------------
#
# The artifact check above greps the *deployed* binary, which lags the source
# until a rebuild+switch. This check greps the default.nix sibling directly so
# a source-level regression (reintroducing the fragile confined scan) trips
# immediately, before deploy. The session-scan command form survives Nix's
# '' string verbatim (no ${ } or '' sequences), so a literal grep is reliable.
default_nix="$script_dir/default.nix"
if [ -f "$default_nix" ]; then
  if grep -q 'list_session_panes()' "$default_nix"; then
    pass 'source defines list_session_panes'
  else
    printf 'FAIL  source defines list_session_panes\n        not found in: %s\n' "$default_nix"
    exit 1
  fi
  if grep -q 'list-panes -a -f' "$default_nix"; then
    pass 'source scans session via #{session_name} filter'
  else
    printf 'FAIL  source scans session via #{session_name} filter\n        "list-panes -a -f" not found in: %s\n' "$default_nix"
    exit 1
  fi
  # The fragile form that caused review/gather tabs to land in `main` must
  # never come back for the confined scan.
  if grep -q 'list-panes -s -t "=' "$default_nix"; then
    printf 'FAIL  source still uses fragile confined scan (list-panes -s -t "=...")\n        in: %s\n' "$default_nix"
    exit 1
  else
    pass 'source has no fragile confined scan (list-panes -s -t "=...")'
  fi
  # Pool-aware serve resolution must be present in the source: the
  # parse_serve_url helper, the PIGEON_DAEMON_URL env, and the /route query.
  if grep -q 'parse_serve_url()' "$default_nix"; then
    pass 'source defines parse_serve_url'
  else
    printf 'FAIL  source defines parse_serve_url\n        not found in: %s\n' "$default_nix"
    exit 1
  fi
  if grep -q 'resolve_pigeon_auth()' "$default_nix"; then
    pass 'source defines resolve_pigeon_auth'
  else
    printf 'FAIL  source defines resolve_pigeon_auth\n        not found in: %s\n' "$default_nix"
    exit 1
  fi
  if grep -q 'place_auth' "$default_nix" && grep -q '/route?session_id=' "$default_nix"; then
    pass 'source passes place_auth array to GET /route'
  else
    printf 'FAIL  source passes place_auth array to GET /route\n        not found in: %s\n' "$default_nix"
    exit 1
  fi
  if grep -q 'PIGEON_DAEMON_URL' "$default_nix"; then
    pass 'source honors PIGEON_DAEMON_URL'
  else
    printf 'FAIL  source honors PIGEON_DAEMON_URL\n        PIGEON_DAEMON_URL never referenced in: %s\n' "$default_nix"
    exit 1
  fi
  if grep -q '/route?session_id=' "$default_nix"; then
    pass 'source queries pigeon /route?session_id='
  else
    printf 'FAIL  source queries pigeon /route?session_id=\n        "/route?session_id=" not found in: %s\n' "$default_nix"
    exit 1
  fi
  # Front door polling: the step-1 readiness poll must go through the front door.
  if grep -qF 'FRONTDOOR_URL=' "$default_nix"; then
    pass 'source defines FRONTDOOR_URL'
  else
    printf 'FAIL  source defines FRONTDOOR_URL\n        "FRONTDOOR_URL=" not found in: %s\n' "$default_nix"
    exit 1
  fi
  if grep -qF '"$FRONTDOOR_URL"' "$default_nix"; then
    pass 'source passes FRONTDOOR_URL to the poll subshell'
  else
    printf 'FAIL  source passes FRONTDOOR_URL to the poll subshell\n        "\"$FRONTDOOR_URL\"" not found in: %s\n' "$default_nix"
    exit 1
  fi
  # Placement (workstation-iwpj + fable M2 #1): the door places sessions it
  # creates, so the common path is a read-only GET /route (asserted above). But
  # a never-placed session (minted via the in-TUI new-session keybind, direct to
  # a serve) 404s on /route, and the source MUST fall back to POST /place to heal
  # it (else the TUI pins to the anchor and goes stale). Assert the fallback call
  # is present. Match the actual call so accurate comments don't trip the guard.
  if grep -q '\-X POST "\$PIGEON_DAEMON_URL/place"' "$default_nix"; then
    pass 'source falls back to POST /place for never-placed sessions'
  else
    printf 'FAIL  source falls back to POST /place for never-placed sessions\n        -X POST "$PIGEON_DAEMON_URL/place" not found in: %s\n' "$default_nix"
    exit 1
  fi
  # 404 fast-fail (workstation-ovqu): the step-1 readiness probe must give up
  # fast on a DEFINITIVE 404 instead of burning the full 30s window, while
  # still polling through transient 000/5xx stalls. Guard that the source
  # defines the classifier and wires the bounded 404-grace fast-fail path.
  if grep -q 'classify_session_probe()' "$default_nix"; then
    pass 'source defines classify_session_probe'
  else
    printf 'FAIL  source defines classify_session_probe\n        not found in: %s\n' "$default_nix"
    exit 1
  fi
  if grep -q 'OC_AA_404_GRACE_SECS' "$default_nix"; then
    pass 'source fast-fails on definitive 404 (OC_AA_404_GRACE_SECS grace)'
  else
    printf 'FAIL  source fast-fails on definitive 404\n        OC_AA_404_GRACE_SECS not found in: %s\n' "$default_nix"
    exit 1
  fi
  if grep -q 'OC_AA_GOOSE_GRACE_SECS' "$default_nix"; then
    pass 'source defines goose grace period (OC_AA_GOOSE_GRACE_SECS)'
  else
    printf 'FAIL  source defines goose grace period\n        OC_AA_GOOSE_GRACE_SECS not found in: %s\n' "$default_nix"
    exit 1
  fi
  # The old swallow-everything SESSION probe (`curl -sf ... "$url/session/$sid"`
  # with no http_code inspection) must not come back, or 404s silently burn the
  # 30s window again. Scoped to the /session/ probe so it does not flag the
  # /route call, which legitimately keeps `curl -sf ... || true`.
  if grep -Eq 'curl -sf[^|]*/session/' "$default_nix"; then
    printf 'FAIL  source still uses 404-swallowing /session probe (curl -sf .../session/...)\n        in: %s\n' "$default_nix"
    exit 1
  else
    pass 'source /session probe no longer swallows the http status (curl -sf)'
  fi
  # oc-auto-attach must derive window_name from the session dir basename for
  # non-~/projects paths (so $HOME/foo -> `foo`) and must NOT collapse
  # non-project dirs. Guard the production derivation so a source-side refactor
  # trips here instead of silently renaming every such window.
  if grep -qF '/projects/"([^/]+)(/.*)?$' "$default_nix"; then
    pass 'source derives project via ~/projects/<P> regex'
  else
    printf 'FAIL  source derives project via ~/projects/<P> regex\n        derivation regex not found in: %s\n' "$default_nix"
    exit 1
  fi
  if grep -qF 'window_name="$(basename "$session_dir")"' "$default_nix"; then
    pass 'source derives window_name as basename for non-project dirs'
  else
    printf 'FAIL  source derives window_name as basename for non-project dirs\n        basename derivation not found in: %s\n' "$default_nix"
    exit 1
  fi
  # The coordinators collapse (workstation-f8qg) mirrored by project_key and
  # window_name above must exist in the source too, or the mirror tests prove
  # nothing about what ships.
  if grep -qF '/.local/state/stall-watch/coord-sessions"' "$default_nix" \
    && grep -qF '"$session_dir" == "$coord_root"/*' "$default_nix" \
    && grep -qF 'window_name="coordinators"' "$default_nix"; then
    pass 'source collapses coord-sessions/* into the coordinators window'
  else
    printf 'FAIL  source collapses coord-sessions/* into the coordinators window\n        coord_root derivation not found in: %s\n' "$default_nix"
    exit 1
  fi
  # A tmux server started by `new-session` keeps every fd it inherits. With the
  # create lock's fd 201 among them it held the lock for life and every later
  # oc-auto-attach exited 9 (workstation-f8qg, measured with an isolated server).
  if grep -qF '"$nvims_path" 201>&- 2>/dev/null' "$default_nix" \
    && grep -qF 'tmux new-session -d -P' "$default_nix"; then
    pass 'source closes the create-lock fd for the tmux server new-session starts'
  else
    printf 'FAIL  source closes the create-lock fd for the tmux server new-session starts\n        "201>&-" on the new-session line not found in: %s\n' "$default_nix"
    exit 1
  fi

  # ---- backpressure / settle & flock source guards ---------------------------

  if grep -q 'util-linux' "$default_nix"; then
    pass 'source includes util-linux in runtimeInputs'
  else
    printf 'FAIL  source includes util-linux in runtimeInputs\n        util-linux not found in: %s\n' "$default_nix"
    exit 1
  fi

  if grep -q 'OC_AA_SERIALIZE' "$default_nix"; then
    pass 'source defines serialization knob (OC_AA_SERIALIZE)'
  else
    printf 'FAIL  source defines serialization knob (OC_AA_SERIALIZE)\n        OC_AA_SERIALIZE not found in: %s\n' "$default_nix"
    exit 1
  fi

  if grep -q 'OC_AA_MAX_CONCURRENCY' "$default_nix"; then
    printf 'FAIL  source still contains misleading OC_AA_MAX_CONCURRENCY knob\n        in: %s\n' "$default_nix"
    exit 1
  else
    pass 'source removed misleading OC_AA_MAX_CONCURRENCY knob'
  fi

  if grep -q 'OC_AA_SETTLE_SECS' "$default_nix"; then
    pass 'source defines settle window timeout (OC_AA_SETTLE_SECS)'
  else
    printf 'FAIL  source defines settle window timeout (OC_AA_SETTLE_SECS)\n        OC_AA_SETTLE_SECS not found in: %s\n' "$default_nix"
    exit 1
  fi

  if grep -qF '5000 ms + margin' "$default_nix"; then
    pass 'source includes 5000 ms + margin derivation comment for settle window'
  else
    printf 'FAIL  source includes 5000 ms + margin derivation comment for settle window\n        derivation comment not found in: %s\n' "$default_nix"
    exit 1
  fi

  if grep -q 'require('"'"'user.oc_auto_attach'"'"').status' "$default_nix"; then
    pass 'source queries user.oc_auto_attach.status via RPC'
  else
    printf 'FAIL  source queries user.oc_auto_attach.status via RPC\n        status query expression not found in: %s\n' "$default_nix"
    exit 1
  fi

  if grep -q 'exit 6' "$default_nix"; then
    pass 'source exits non-zero on attach failure / settle timeout'
  else
    printf 'FAIL  source exits non-zero on attach failure / settle timeout\n        exit 6 not found in: %s\n' "$default_nix"
    exit 1
  fi
else
  if [ -n "${OC_AA_REQUIRE_ALL_TOOLS:-}" ]; then
    printf 'FAIL  production-source check: %s missing but OC_AA_REQUIRE_ALL_TOOLS is set (check is mis-wired)\n' "$default_nix"
    exit 1
  fi
  printf 'SKIP  production-source check (default.nix not next to test)\n'
  SKIP_COUNT=$((SKIP_COUNT + 1))
fi

# ---- lua helper guards & unit tests ------------------------------------------

lua_source="$repo_root/assets/nvim/lua/user/oc_auto_attach.lua"
if [ -f "$lua_source" ]; then
  if grep -q 'on_exit' "$lua_source"; then
    pass 'lua source defines on_exit handler'
  else
    printf 'FAIL  lua source defines on_exit handler\n        on_exit not found in: %s\n' "$lua_source"
    exit 1
  fi

  if grep -q 'function M\.status' "$lua_source"; then
    pass 'lua source exposes status query function (M.status)'
  else
    printf 'FAIL  lua source exposes status query function (M.status)\n        function M.status not found in: %s\n' "$lua_source"
    exit 1
  fi

  if require_tool nvim 'lua module unit test via nvim -l'; then
    lua_out="$(OC_AA_LUA_SOURCE="$lua_source" nvim -l /dev/stdin <<< '
      local M = loadfile(os.getenv("OC_AA_LUA_SOURCE"))()
      assert(type(M.status) == "function", "M.status is function")
      assert(M.status("goose:20261016_999") == "unknown", "unknown sid -> unknown")
      assert(M.open(nil) == 0, "invalid opts -> 0")
      assert(M.open({sid="goose:20261016_123", dir="/nonexistent/dir"}) == 0, "invalid dir -> 0")

      -- Test pre-settle vs post-settle discriminator
      local last_opts1, last_buf1
      vim.fn.jobstart = function(cmd, opts)
        last_opts1 = opts
        last_buf1 = vim.api.nvim_get_current_buf()
        return 100
      end
      M.open({sid="goose:20261016_1", dir=".", settle_ms=5000})
      vim.wait(100, function() return last_opts1 ~= nil end)
      last_opts1.on_exit(100, 0, "exit")
      assert(M.status("goose:20261016_1") == "failed", "pre-settle exit -> status failed")
      assert(vim.api.nvim_buf_get_name(last_buf1):find("%[FAILED%]"), "pre-settle exit -> buffer renamed [FAILED]")
      assert(type(M.errors["goose:20261016_1"]) == "string" and M.errors["goose:20261016_1"]:find("code 0"),
        "workstation-u8xx: full failure text retained in M.errors")

      -- workstation-u8xx: keep nvim default job-env policy (no clear_env).
      local last_cmd3, last_opts3
      vim.fn.jobstart = function(cmd, opts) last_cmd3 = cmd; last_opts3 = opts; return 102 end
      M.open({sid="goose:20261016_3", dir="."})
      vim.wait(100, function() return last_cmd3 ~= nil end)
      assert(last_cmd3[1] == "honk" and last_cmd3[2] == "chat" and last_cmd3[3] == "20261016_3",
        "attach argv is honk chat <goose-id>")
      assert(not last_opts3.clear_env, "attach does not use clear_env")

      -- workstation-u8xx: notify must never exceed v:echospace (hit-enter
      -- blocks RPC), and must stay silent when there is no room.
      local shown = {}
      vim.notify = function(msg) shown[#shown + 1] = msg end
      local long = string.rep("x", 200)
      M._safe_notify(long, vim.log.levels.ERROR)
      assert(#shown == 1 and vim.fn.strdisplaywidth(shown[1]) <= vim.v.echospace,
        "safe_notify truncates to echospace (" .. tostring(vim.v.echospace) .. ")")
      M._safe_notify(string.rep("\u{754c}", 200), vim.log.levels.ERROR)
      assert(vim.fn.strdisplaywidth(shown[2]) <= vim.v.echospace, "safe_notify measures display width")

      local last_opts2, last_buf2
      vim.fn.jobstart = function(cmd, opts)
        last_opts2 = opts
        last_buf2 = vim.api.nvim_get_current_buf()
        return 101
      end
      M.open({sid="goose:20261016_2", dir=".", settle_ms=0})
      vim.wait(100, function() return last_opts2 ~= nil end)
      vim.wait(10)
      last_opts2.on_exit(101, 0, "exit")
      assert(M.status("goose:20261016_2") == "exited", "post-settle exit -> status exited")
      assert(not vim.api.nvim_buf_get_name(last_buf2):find("%[FAILED%]"), "post-settle exit -> buffer NOT renamed [FAILED]")

      print("LUA_TEST_OK")
    ' 2>&1 || true)"
    case "$lua_out" in
      *"LUA_TEST_OK"*) pass 'lua module unit test via nvim -l (pre/post-settle discriminator)' ;;
      *) printf 'FAIL  lua module unit test via nvim -l\n        out: %s\n' "$lua_out"; exit 1 ;;
    esac

    # Goose-only validation (workstation-i0hi.12): only goose:<digits>_<digits> is accepted.
    lua_goose_out="$(OC_AA_LUA_SOURCE="$lua_source" nvim -l /dev/stdin <<< '
      local M = loadfile(os.getenv("OC_AA_LUA_SOURCE"))()
      vim.notify = function() end
      local cmd, opts, buf
      vim.fn.jobstart = function(c, o) cmd = c; opts = o; buf = vim.api.nvim_get_current_buf(); return 300 end

      assert(M.open({sid="ses_abc", dir=".", url="http://127.0.0.1:4096"}) == 0, "opencode sid is refused")
      assert(M.open({sid="ses_abc", dir=".", harness="goose"}) == 0, "opencode sid with harness=goose is refused")
      assert(M.open({sid="goose:2026;rm", dir=".", harness="goose"}) == 0, "a malformed goose id is refused")
      assert(M.open({sid="goose:abc", dir=".", harness="goose"}) == 0, "a non-numeric goose id is refused")
      assert(M.open({sid="goose:1_2;x", dir=".", harness="goose"}) == 0, "trailing junk after a goose id is refused")
      assert(M.open({sid="20261016_222", dir=".", harness="goose"}) == 0, "a bare goose id (no prefix) is refused")
      assert(M.open({sid="goose:20261016_222", dir="/nonexistent/dir", harness="goose"}) == 0, "a missing dir is refused")
      assert(cmd == nil, "no job started for any refused open")

      assert(M.open({sid="goose:20261016_222", dir=".", harness="goose"}) == 1, "goose open needs no url")
      vim.wait(100, function() return cmd ~= nil end)
      assert(#cmd == 3 and cmd[1] == "honk" and cmd[2] == "chat" and cmd[3] == "20261016_222",
        "argv is honk chat <goose-id>, got " .. vim.inspect(cmd))
      assert(opts.cwd == ".", "honk runs in the session dir")
      assert(opts.env == nil, "no extra env for honk")
      assert(vim.b[buf].oc_session_id == "goose:20261016_222", "buffer carries the PICKER id, for discovery")
      assert(M.status("goose:20261016_222") == "running", "status is keyed by the picker id")
      opts.on_exit(300, 1, "exit")
      assert(M.status("goose:20261016_222") == "failed", "honk exiting at once (honkd down) is a failed attach")
      print("LUA_TEST_OK")
    ' 2>&1 || true)"
    case "$lua_goose_out" in
      *"LUA_TEST_OK"*) pass 'lua module unit test via nvim -l (goose: honk chat)' ;;
      *) printf 'FAIL  lua module unit test via nvim -l (goose)\n        out: %s\n' "$lua_goose_out"; exit 1 ;;
    esac
  fi
else
  if [ -n "${OC_AA_REQUIRE_ALL_TOOLS:-}" ]; then
    printf 'FAIL  lua source check: %s missing but OC_AA_REQUIRE_ALL_TOOLS is set (check is mis-wired)\n' "$lua_source"
    exit 1
  fi
  printf 'SKIP  lua source check (oc_auto_attach.lua not found)\n'
  SKIP_COUNT=$((SKIP_COUNT + 1))
fi

# ---- canonical login PATH (workstation-v8t5) --------------------------------
#
# Unlike most of this file, these tests source PRODUCTION code
# (canonical-path.sh, the same file default.nix reads) rather than a mirror of
# it -- see workstation-dimz for why the mirroring elsewhere is a problem.

canonical_src="$script_dir/canonical-path.sh"
if [ -f "$canonical_src" ]; then
  # shellcheck source=/dev/null
  . "$canonical_src"

  # Hermetic fixture: a stand-in /etc/set-environment plus a stand-in
  # home-manager profile, so these assertions hold identically on a live
  # cloudbox and inside a Nix build sandbox (which has neither).
  cpath_tmpdir="$(mktemp -d)"
  cpath_home="$cpath_tmpdir/home"
  mkdir -p "$cpath_home/.nix-profile/etc/profile.d" "$cpath_home/.local/bin"
  # Mirrors the real file's shape in the one way that matters: PATH is
  # ASSIGNED, not appended to. That is what lets the repair overwrite a
  # polluted inherited PATH instead of merging with it.
  cat > "$cpath_tmpdir/set-environment" <<EOF
export PATH="\$HOME/.nix-profile/bin:/etc/profiles/per-user/\$USER/bin:/run/current-system/sw/bin"
EOF
  cat > "$cpath_home/.nix-profile/etc/profile.d/hm-session-vars.sh" <<'EOF'
export PATH="$HOME/.local/bin${PATH:+:}$PATH"
EOF

  # The derivation must find the user profile. This is the entry whose absence
  # IS the bug: without it a created pane cannot resolve oc-pool-attach.
  derived_path="$(HOME="$cpath_home" OC_AA_SET_ENVIRONMENT="$cpath_tmpdir/set-environment" \
    canonical_login_path || true)"
  case ":$derived_path:" in
    *":$cpath_home/.nix-profile/bin:"*)
      pass 'canonical_login_path includes ~/.nix-profile/bin' ;;
    *)
      printf 'FAIL  canonical_login_path missing ~/.nix-profile/bin\n        out: %s\n' "$derived_path"
      exit 1 ;;
  esac

  # hm-session-vars carries ~/.local/bin (ba, oc-search, ensure-projects).
  # Losing it is a quieter version of the same bug, so pin it separately.
  case ":$derived_path:" in
    *":$cpath_home/.local/bin:"*)
      pass 'canonical_login_path includes ~/.local/bin from hm-session-vars' ;;
    *)
      printf 'FAIL  canonical_login_path missing ~/.local/bin\n        out: %s\n' "$derived_path"
      exit 1 ;;
  esac

  # The guards must not defeat the derivation. A polluted caller has them set,
  # and if they leaked into the child, set-environment would be skipped and the
  # repair would return exactly the broken PATH it was called to fix.
  guarded_path="$(HOME="$cpath_home" OC_AA_SET_ENVIRONMENT="$cpath_tmpdir/set-environment" \
    __NIXOS_SET_ENVIRONMENT_DONE=1 __HM_SESS_VARS_SOURCED=1 \
    canonical_login_path || true)"
  if [ "$guarded_path" = "$derived_path" ]; then
    pass 'canonical_login_path ignores inherited __*_DONE guards'
  else
    printf 'FAIL  guards changed the derived PATH\n        clean: %s\n        guarded: %s\n' \
      "$derived_path" "$guarded_path"
    exit 1
  fi

  # A host with no set-environment at all must degrade, not emit "".
  if HOME="$cpath_home" OC_AA_SET_ENVIRONMENT="$cpath_tmpdir/nonexistent" \
     canonical_login_path >/dev/null 2>&1; then
    printf 'FAIL  canonical_login_path succeeded with no set-environment file\n'
    exit 1
  else
    pass 'canonical_login_path fails closed when set-environment is absent'
  fi

  # repair_path must APPEND: the pinned runtimeInputs of the calling script
  # keep priority, and only missing entries are added. A prepend here would
  # silently hand tool resolution to whatever the user has installed.
  (
    export PATH="/oc-aa-test-decoy/bin"
    export HOME="$cpath_home" OC_AA_SET_ENVIRONMENT="$cpath_tmpdir/set-environment"
    repair_path
    case "$PATH" in
      "/oc-aa-test-decoy/bin:"*) exit 0 ;;
      *) printf 'FAIL  repair_path did not append (decoy lost priority)\n        out: %s\n' "$PATH"; exit 1 ;;
    esac
  ) && pass 'repair_path appends, preserving caller priority'

  (
    export PATH="/oc-aa-test-decoy/bin"
    export HOME="$cpath_home" OC_AA_SET_ENVIRONMENT="$cpath_tmpdir/set-environment"
    repair_path
    case ":$PATH:" in
      *":$cpath_home/.nix-profile/bin:"*) exit 0 ;;
      *) printf 'FAIL  repair_path did not add ~/.nix-profile/bin\n        out: %s\n' "$PATH"; exit 1 ;;
    esac
  ) && pass 'repair_path adds the missing profile bin'

  # repair_path must leave PATH alone when it cannot derive one. Returning a
  # truncated or empty PATH here would turn a degraded host into a broken one.
  (
    export PATH="/oc-aa-test-decoy/bin"
    export HOME="$cpath_home" OC_AA_SET_ENVIRONMENT="$cpath_tmpdir/nonexistent"
    repair_path || true
    [ "$PATH" = "/oc-aa-test-decoy/bin" ] && exit 0
    printf 'FAIL  repair_path mutated PATH despite failing\n        out: %s\n' "$PATH"
    exit 1
  ) && pass 'repair_path leaves PATH untouched when derivation fails'

  # ---- scrub_project_env (caller's direnv/devenv/venv must not reach panes) --
  # Run under the PRODUCTION interpreter: the shebang bash of the built
  # oc-auto-attach, which is writeShellApplication's NON-interactive bash. The
  # runner's bash is bash-interactive, and a first version of this function
  # used `compgen`, which exists only there: every case passed here while the
  # shipped binary silently kept DEVENV_*/DIRENV_*. Each case gets the
  # production options and a cleared marker set, so the developer's own
  # environment cannot leak in.
  prod_bash=""
  if oc_aa_bin="$(command -v oc-auto-attach 2>/dev/null)"; then
    prod_bash="$(head -1 "$oc_aa_bin")"; prod_bash="${prod_bash#\#!}"
  fi
  if [ -n "$prod_bash" ] && [ -x "$prod_bash" ]; then
    pass "scrub cases run under the production bash ($prod_bash)"
  elif [ -n "${OC_AA_REQUIRE_ALL_TOOLS:-}" ]; then
    printf 'FAIL  production bash not found from oc-auto-attach shebang but OC_AA_REQUIRE_ALL_TOOLS is set\n'
    exit 1
  else
    printf 'SKIP  production bash not found; scrub cases run under %s\n' "$BASH"
    SKIP_COUNT=$((SKIP_COUNT + 1))
    prod_bash="$BASH"
  fi
  # scrub_run <snippet>: source canonical-path.sh and eval <snippet> in a fresh
  # production-bash process; the snippet exits 0 on pass.
  scrub_run() {
    "$prod_bash" --noprofile --norc -c '
      set -o errexit -o nounset -o pipefail
      unset DIRENV_DIFF DIRENV_DIR DIRENV_FILE DIRENV_WATCHES VIRTUAL_ENV DEVENV_ROOT \
            DEVENV_STATE IN_NIX_SHELL PYTHONPATH PYTHONHOME OC_AA_DIRENV
      . "$1"
      eval "$2"
    ' _ "$canonical_src" "$1"
  }
  export cpath_tmpdir cpath_home derived_path

  # 1. direnv pass: whatever direnv's unload script says is applied, and the
  #    pinned runtimeInputs go back in front (no login PATH derivable here).
  fake_direnv="$cpath_tmpdir/fake-direnv"
  # Absolute shebang: the fixture PATH below has no bash on it.
  printf '#!%s\n' "$prod_bash" > "$fake_direnv"
  cat >> "$fake_direnv" <<'FAKE'
[ "$1 $2" = "export bash" ] || exit 9
[ "$PWD" = / ] || exit 8
printf 'export PATH=/restored/bin;unset DIRENV_DIFF DIRENV_DIR VIRTUAL_ENV;\n'
FAKE
  chmod +x "$fake_direnv"
  export fake_direnv
  scrub_run '
    export HOME="$cpath_home" OC_AA_SET_ENVIRONMENT="$cpath_tmpdir/nonexistent"
    export PATH="/proj/.devenv/state/venv/bin:/x/bin" DIRENV_DIFF=fake DIRENV_DIR=-/proj \
      VIRTUAL_ENV=/proj/.devenv/state/venv OC_AA_DIRENV="$fake_direnv" OC_AA_PINNED_PATH=/pinned/bin
    here="$PWD"; rc=0; scrub_project_env || rc=$?
    [ "$rc" = 1 ] && [ "$PATH" = "/pinned/bin:/restored/bin" ] && [ -z "${VIRTUAL_ENV:-}${DIRENV_DIR:-}" ] && [ "$PWD" = "$here" ] && exit 0
    printf "FAIL  scrub_project_env direnv pass\n        rc=%s PATH=%s\n" "$rc" "$PATH"; exit 1
  ' && pass 'scrub_project_env applies direnv unload, re-pins runtimeInputs, keeps cwd'

  # 2. markers set, login PATH derivable: PATH replaced, every marker unset.
  scrub_run '
    export HOME="$cpath_home" OC_AA_SET_ENVIRONMENT="$cpath_tmpdir/set-environment"
    export PATH="/proj/.venv/bin:/oc-aa-test-decoy/bin" VIRTUAL_ENV=/proj/.venv DEVENV_ROOT=/proj \
      DEVENV_STATE=/proj/.devenv/state DIRENV_FILE=/proj/.envrc IN_NIX_SHELL=impure \
      PYTHONPATH=/proj/lib OC_AA_PINNED_PATH=/pinned/bin
    scrub_project_env
    [ "$PATH" = "/pinned/bin:$derived_path" ] \
      && [ -z "${VIRTUAL_ENV:-}${DEVENV_ROOT:-}${DEVENV_STATE:-}${DIRENV_FILE:-}${IN_NIX_SHELL:-}${PYTHONPATH:-}" ] && exit 0
    printf "FAIL  scrub_project_env markers+canonical\n        PATH=%s left=%s\n" "$PATH" "$(env | grep -E "^(DEVENV_|DIRENV_|VIRTUAL_ENV)" | tr "\n" " ")"; exit 1
  ' && pass 'scrub_project_env replaces PATH with pinned+login PATH and unsets every marker'

  # 3. markerless pollution (what tmux hands a pane: PATH only) is still reset.
  scrub_run '
    export HOME="$cpath_home" OC_AA_SET_ENVIRONMENT="$cpath_tmpdir/set-environment"
    export PATH="/proj/.devenv/state/venv/bin:/oc-aa-test-decoy/bin" OC_AA_PINNED_PATH=/pinned/bin
    scrub_project_env
    [ "$PATH" = "/pinned/bin:$derived_path" ] && exit 0
    printf "FAIL  scrub_project_env markerless\n        PATH=%s\n" "$PATH"; exit 1
  ' && pass 'scrub_project_env resets a polluted PATH that carries no marker variables'

  # 4. no login PATH (macOS): only venv/devenv entries are dropped.
  scrub_run '
    export HOME="$cpath_home" OC_AA_SET_ENVIRONMENT="$cpath_tmpdir/nonexistent"
    export PATH="/proj/.venv/bin:/proj/.devenv/profile/bin:/keep/bin" VIRTUAL_ENV=/proj/.venv \
      DEVENV_ROOT=/proj OC_AA_PINNED_PATH=/pinned/bin
    rc=0; scrub_project_env || rc=$?
    [ "$rc" = 1 ] && [ "$PATH" = "/keep/bin" ] && [ -z "${VIRTUAL_ENV:-}${DEVENV_ROOT:-}" ] && exit 0
    printf "FAIL  scrub_project_env strip fallback\n        rc=%s PATH=%s\n" "$rc" "$PATH"; exit 1
  ' && pass 'scrub_project_env strips venv/devenv entries when no login PATH is derivable'

  # 5. no login PATH and a clean caller: left exactly alone.
  scrub_run '
    export HOME="$cpath_home" OC_AA_SET_ENVIRONMENT="$cpath_tmpdir/nonexistent"
    export PATH="/oc-aa-test-decoy/bin" OC_AA_PINNED_PATH=/pinned/bin
    rc=0; scrub_project_env || rc=$?
    [ "$rc" = 1 ] && [ "$PATH" = "/oc-aa-test-decoy/bin" ] && exit 0
    printf "FAIL  scrub_project_env clean caller\n        rc=%s PATH=%s\n" "$rc" "$PATH"; exit 1
  ' && pass 'scrub_project_env leaves a clean caller alone when no login PATH is derivable'

  # 6. the real thing: a direnv-loaded project env is reverted by real direnv.
  if require_tool direnv 'scrub_project_env real-direnv revert'; then
    direnv_dir="$cpath_tmpdir/direnv"
    mkdir -p "$direnv_dir/proj/.venv/bin" "$direnv_dir/xdg-data" "$direnv_dir/xdg-config" "$direnv_dir/xdg-cache"
    export direnv_dir
    scrub_run '
      export XDG_DATA_HOME="$direnv_dir/xdg-data" XDG_CONFIG_HOME="$direnv_dir/xdg-config" XDG_CACHE_HOME="$direnv_dir/xdg-cache"
      export HOME="$cpath_home" OC_AA_SET_ENVIRONMENT="$cpath_tmpdir/nonexistent"
      printf "export VIRTUAL_ENV=\"\$PWD/.venv\"\nPATH_add .venv/bin\n" > "$direnv_dir/proj/.envrc"
      (cd "$direnv_dir/proj" && direnv allow . >/dev/null 2>&1)
      before="$PATH"
      eval "$(cd "$direnv_dir/proj" && direnv export bash 2>/dev/null)"
      [ -n "${VIRTUAL_ENV:-}" ] && [ -n "${DIRENV_DIFF:-}" ] || { printf "FAIL  fixture: direnv did not load\n"; exit 1; }
      export OC_AA_PINNED_PATH=/pinned/bin
      scrub_project_env || true
      [ "$PATH" = "/pinned/bin:$before" ] && [ -z "${VIRTUAL_ENV:-}${DIRENV_DIR:-}${DIRENV_DIFF:-}" ] && exit 0
      printf "FAIL  real direnv revert\n        PATH=%s\n        before=%s\n" "$PATH" "$before"; exit 1
    ' && pass 'scrub_project_env reverts a real direnv-loaded project env'
  fi

  # 7. production wiring: default.nix scrubs BEFORE it repairs PATH (and so
  #    before any tmux call), with the pinned runtimeInputs supplied.
  scrub_line="$(grep -n 'if scrub_project_env' "$script_dir/default.nix" | head -1 | cut -d: -f1)"
  repair_line="$(grep -n 'if repair_path' "$script_dir/default.nix" | head -1 | cut -d: -f1)"
  if [ -n "$scrub_line" ] && [ -n "$repair_line" ] && [ "$scrub_line" -lt "$repair_line" ] \
     && grep -q 'OC_AA_PINNED_PATH="${pkgs.lib.makeBinPath runtimeInputs}"' "$script_dir/default.nix"; then
    pass 'default.nix scrubs the project env before repair_path, with pinned runtimeInputs'
  else
    printf 'FAIL  default.nix wiring: scrub=%s repair=%s\n' "$scrub_line" "$repair_line"
    exit 1
  fi

  rm -rf "$cpath_tmpdir"
else
  if [ -n "${OC_AA_REQUIRE_ALL_TOOLS:-}" ]; then
    printf 'FAIL  canonical-path.sh not found at %s but OC_AA_REQUIRE_ALL_TOOLS is set (check is mis-wired)\n' "$canonical_src"
    exit 1
  fi
  printf 'SKIP  canonical login PATH tests (canonical-path.sh not found)\n'
  SKIP_COUNT=$((SKIP_COUNT + 1))
fi

# ---- the fix is actually WIRED IN (workstation-v8t5) ------------------------
#
# canonical-path.sh passing its own unit tests proves nothing if default.nix
# never sources it or never calls repair_path. These assertions are the link.

prod_src="$script_dir/default.nix"
if [ -f "$prod_src" ]; then
  prod_text="$(cat "$prod_src")"

  if [[ "$prod_text" == *"canonical-path.sh"* && "$prod_text" == *"repair_path"* ]]; then
    pass 'default.nix embeds canonical-path.sh and calls repair_path'
  else
    printf 'FAIL  default.nix does not wire canonical-path.sh / repair_path\n'
    exit 1
  fi

  # Both spawn branches must blank the guards, or a pane created down the
  # new-session path (server not yet running) keeps the un-repairable
  # `exec bash -l` behavior that made this bug so confusing to diagnose.
  guard_defs="$(printf '%s\n' "$prod_text" | grep -c -- '-e __NIXOS_SET_ENVIRONMENT_DONE=' || true)"
  guard_uses="$(printf '%s\n' "$prod_text" | grep -c -- 'pane_guard_env\[@\]' || true)"
  if [ "$guard_defs" -ge 1 ] && [ "$guard_uses" -ge 2 ]; then
    pass 'both tmux spawn branches blank the profile guards'
  else
    printf 'FAIL  guard blanking not applied to both spawn branches (defs=%s uses=%s)\n' \
      "$guard_defs" "$guard_uses"
    exit 1
  fi

  # A live $NVIM from the caller makes nvims decide it is nested and skip
  # --listen, so Step 5 times out (exit 4). Both halves are needed: -e NVIM=
  # covers the pane we spawn, and `env -u NVIM` keeps it out of the global
  # environment of a server that new-session STARTS (seen 2026-09-29).
  if [[ "$prod_text" == *"-e NVIM="* && "$prod_text" == *"env -u NVIM -u BUN_INSPECT tmux new-session"* ]]; then
    pass 'spawned panes and freshly-started servers do not inherit the caller NVIM'
  else
    printf 'FAIL  default.nix lets the caller NVIM leak into spawned panes / a new server\n'
    exit 1
  fi

  # Pane ids are per tmux server, so with two servers /tmp/nvim-<pane>.sock can
  # be answered by an editor in the OTHER server. Readiness must check the
  # answering nvim's pane AND server pid, or we attach into the wrong editor
  # and report success.
  if [[ "$prod_text" == *"vim.env.TMUX_PANE"* && "$prod_text" == *"vim.env.TMUX or"* \
        && "$prod_text" == *"display-message -p -t \"\$pane_id\" '#{pid}'"* ]]; then
    pass 'readiness verifies the answering nvim belongs to our pane and server'
  else
    printf 'FAIL  readiness probe does not verify pane/server identity of the answering nvim\n'
    exit 1
  fi

  # workstation-dkmi: an unreachable socket whose path a live tmux server
  # still LISTENS on is recovered with SIGUSR1 to THAT pid only (a broadcast
  # can make an unrelated server unlink a live socket), and a known owner
  # that will not recover fails closed instead of starting a second server.
  if [[ "$prod_text" == *"ss -xlpH"* && "$prod_text" == *'kill -USR1 "$pid"'* \
        && "$prod_text" == *"recover_orphaned_server; then"* && "$prod_text" == *"exit 9"* \
        && "$prod_text" == *'timeout 2 tmux list-sessions'* && "$prod_text" == *'4  could not tell'* \
        && "$prod_text" != *"pkill -USR1"* ]]; then
    pass 'orphaned tmux server is recovered by targeted SIGUSR1, else fail closed'
  else
    printf 'FAIL  orphaned-server recovery missing, broadcast, or not fail-closed\n'
    exit 1
  fi

  # workstation-u8xx: every open/status RPC is bounded (an nvim at a hit-enter
  # prompt does not serve RPC), and a timed-out outcome is reported as unknown
  # (exit 8) instead of being retried or declared settled.
  if [[ "$prod_text" == *'timeout 10 nvim --server "$sock" --remote-expr "$expr_open"'* \
        && "$prod_text" == *'timeout 2 nvim --server "$sock" --remote-expr "$expr_status"'* \
        && "$prod_text" == *"outcome=unknown"* && "$prod_text" == *"exit 8"* ]]; then
    pass 'open/status RPCs are bounded and a timeout is an unknown outcome'
  else
    printf 'FAIL  open/status RPCs unbounded, or timeouts not treated as unknown\n'
    exit 1
  fi

  # The design explicitly rejects -e PATH= because tmux ignores it. If someone
  # "helpfully" adds it back, the fix looks stronger and is not.
  # Comment lines are stripped first: the surrounding prose necessarily
  # mentions `-e PATH=` in order to explain why it is absent.
  prod_code="$(printf '%s\n' "$prod_text" | grep -v '^[[:space:]]*#' || true)"
  if [[ "$prod_code" == *"-e PATH="* ]]; then
    printf 'FAIL  default.nix passes -e PATH= to tmux, which tmux ignores (see canonical-path.sh)\n'
    exit 1
  else
    pass 'default.nix does not pass the inert -e PATH='
  fi
else
  if [ -n "${OC_AA_REQUIRE_ALL_TOOLS:-}" ]; then
    printf 'FAIL  default.nix not found at %s but OC_AA_REQUIRE_ALL_TOOLS is set (check is mis-wired)\n' "$prod_src"
    exit 1
  fi
  printf 'SKIP  fix-wiring tests (default.nix not found)\n'
  SKIP_COUNT=$((SKIP_COUNT + 1))
fi

# ---- tmux clobbers PATH, honors other -e vars (workstation-v8t5) ------------
#
# This is a PROPERTY OF TMUX, not of our code, and the entire design rests on
# it: because `-e PATH=` loses, oc-auto-attach must repair its own PATH before
# spawning. If a future tmux starts honoring `-e PATH=`, this test fails and
# tells us the simpler fix is now available. If tmux ever stops honoring the
# other -e vars, the guard-blanking below silently stops working -- also caught.

if require_tool tmux 'tmux -e semantics tests'; then
  esem_sock="oc_aa_esem_test_$$"
  esem_cleanup() { command tmux -L "$esem_sock" kill-server 2>/dev/null || true; }
  trap 'rm -rf "$nvims_tmpdir"; scan_cleanup; esem_cleanup' EXIT
  unset TMUX TMUX_PANE

  # Absolute paths resolved BEFORE we drop into the polluted environment. The
  # pane command must be absolute for a reason worth stating: tmux resolves it
  # using the client's PATH, so a bare `sleep` here is not found, the pane dies
  # at birth, and the window vanishes -- which presents as a confusing "probe
  # pane never appeared" setup failure rather than as the PATH bug it is. That
  # is the same mechanism under test, hit one layer earlier.
  #
  # `type -P`, not `command -v`: the scan block above defines a `tmux` SHADOW
  # FUNCTION (to inject -L), and `command -v tmux` happily returns the string
  # "tmux" for it. Handing that to `env -i` produces a 127 that this test used
  # to swallow, surfacing as "probe pane never appeared (setup)". `type -P`
  # searches PATH only, never functions.
  esem_tmux="$(type -P tmux)"
  esem_sleep="$(type -P sleep)"

  command tmux -L "$esem_sock" new-session -d -s s1 -n w -- "$esem_sleep" 300
  # Spawn from a deliberately polluted client, exactly as a locked-down systemd
  # unit would. `env -i` keeps this deterministic from any caller environment.
  if ! env -i PATH="/oc-aa-polluted/bin" HOME="$HOME" TERM=xterm \
    "$esem_tmux" -L "$esem_sock" new-window -d -t 's1:' \
      -e PATH=/oc-aa-good/bin -e __OC_AA_GUARD= -n probe -- "$esem_sleep" 300
  then
    printf 'FAIL  tmux -e semantics: probe spawn command itself failed (setup)\n'
    exit 1
  fi

  probe_pid=""
  esem_deadline=$(( SECONDS + 30 ))
  while :; do
    # -s: every pane in the SESSION. Without it, `-t s1:` means only s1's
    # CURRENT window, so the probe (created with -d, never focused) is
    # invisible and this polls until the deadline for no reason.
    probe_pid="$(command tmux -L "$esem_sock" list-panes -s -t s1 \
      -F '#{window_name} #{pane_pid}' | awk '$1=="probe"{print $2}')"
    # Ensure the forked child has actually execve'd the pane command (sleep),
    # otherwise /proc/$probe_pid/environ reflects the pre-execve tmux server env.
    if [ -n "$probe_pid" ] && [ -r "/proc/$probe_pid/cmdline" ]; then
      cmdline="$(tr '\0' ' ' < "/proc/$probe_pid/cmdline" 2>/dev/null || true)"
      if [[ "$cmdline" != *"tmux"* && "$cmdline" == *"sleep"* ]]; then
        break
      fi
    fi
    if [ "$SECONDS" -ge "$esem_deadline" ]; then
      printf 'FAIL  tmux -e semantics: probe pane never appeared (setup)\n'
      exit 1
    fi
    sleep 0.05
  done

  probe_env="$(tr '\0' '\n' < "/proc/$probe_pid/environ")"

  case "$probe_env" in
    *"PATH=/oc-aa-polluted/bin"*)
      pass 'tmux stamps the client PATH into the pane, ignoring -e PATH=' ;;
    *"PATH=/oc-aa-good/bin"*)
      printf 'FAIL  tmux now HONORS -e PATH= -- oc-auto-attach can stop repairing its own PATH.\n'
      printf '        This is good news, not a regression: see canonical-path.sh.\n'
      exit 1 ;;
    *)
      printf 'FAIL  tmux -e semantics: pane PATH is neither value\n        env: %s\n' "$probe_env"
      exit 1 ;;
  esac

  case "$probe_env" in
    *"__OC_AA_GUARD="*)
      pass 'tmux -e sets a non-PATH var (guard blanking works)' ;;
    *)
      printf 'FAIL  tmux -e did not set __OC_AA_GUARD; guard blanking is inert\n        env: %s\n' "$probe_env"
      exit 1 ;;
  esac

  esem_cleanup
else
  printf 'SKIP  tmux -e semantics tests (tmux not found)\n'
  SKIP_COUNT=$((SKIP_COUNT + 1))
fi

# ---- coverage gate ----------------------------------------------------------
#
# Reaching this line proves the suite did not fail. It proves nothing about how
# much of it RAN -- which is the failure that made this file worth fixing: with
# jq/tmux/nvim absent it printed a triumphant final line having quietly dropped
# 20 of its 71 assertions. Pin the number.

if [ "$SKIP_COUNT" -gt 0 ]; then
  # Only reachable outside a Nix build (require_tool hard-fails inside one).
  # Not fatal -- a laptop without tmux may still run the rest -- but never
  # silent, and never dressed up as full coverage.
  printf 'INCOMPLETE (oc-auto-attach): %d/%d assertions ran, %d group(s) skipped for missing tools.\n' \
    "$ASSERT_COUNT" "$EXPECTED_ASSERTIONS" "$SKIP_COUNT"
  printf '  This is NOT full coverage. CI runs the complete suite via `nix flake check`.\n'
  exit 0
fi

if [ "$ASSERT_COUNT" -ne "$EXPECTED_ASSERTIONS" ]; then
  printf 'FAIL  assertion-count gate: ran %d assertions, expected %d.\n' \
    "$ASSERT_COUNT" "$EXPECTED_ASSERTIONS"
  printf '        Nothing was skipped, so coverage changed without EXPECTED_ASSERTIONS\n'
  printf '        being updated. If you added or removed assertions deliberately,\n'
  printf '        bump EXPECTED_ASSERTIONS in the same commit. If you did not, a\n'
  printf '        branch you did not expect is being taken.\n'
  exit 1
fi

printf 'ALL PASS (oc-auto-attach): %d assertions\n' "$ASSERT_COUNT"
