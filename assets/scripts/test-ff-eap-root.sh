#!/usr/bin/env bash
# Tests for ff-eap-root: devbox's nightly fast-forward-only updater for
# ~/projects/eng-agent-platform.
#
# Cases:
#   1. up to date                    -> no-op, exit 0
#   2. behind + clean                -> fast-forwards to origin/main, exit 0
#   3. behind + non-colliding        -> fast-forwards, untracked file preserved
#      untracked file
#   4. behind + colliding untracked  -> skips loudly (WARNING), exit 0, file & HEAD preserved
#   5. behind + tracked unstaged     -> skips loudly (WARNING), exit 0, edit & HEAD preserved
#      modification (non-colliding)
#   6. behind + tracked staged edit  -> skips loudly (WARNING), exit 0, staged edit & HEAD preserved
#   7. diverged (local commit)       -> skips loudly (WARNING), exit 0, local commit preserved
#   8. parked on feature branch      -> skips loudly (WARNING), exit 0, branch ref untouched
#   9. detached HEAD                 -> skips loudly (WARNING), exit 0, HEAD untouched
#  10. missing repo                  -> skips loudly (WARNING), exit 0
#  11. fetch failure                 -> logs WARNING, exit 1
#  12. lock busy                     -> skips loudly (WARNING), exit 0
#
# Run: bash assets/scripts/test-ff-eap-root.sh

set -o errexit -o nounset -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SCRIPT="$SCRIPT_DIR/ff-eap-root"

if [ ! -x "$SCRIPT" ]; then
  echo "FAIL: $SCRIPT does not exist or is not executable." >&2
  exit 1
fi

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

fail=0
check() { # check <desc> <expected> <actual>
  if [ "$2" = "$3" ]; then
    echo "ok: $1"
  else
    echo "FAIL: $1"
    echo "  expected: [$2]"
    echo "  actual:   [$3]"
    fail=1
  fi
}

check_output_matches() { # check_output_matches <desc> <grep-ERE>
  local desc="$1" pat="$2"
  if grep -Eq "$pat" "$OUT_FILE"; then
    echo "ok: $desc"
  else
    echo "FAIL: $desc (pattern '$pat' not found in output)"
    sed 's/^/  | /' "$OUT_FILE"
    fail=1
  fi
}

setup_case() {
  local name="$1"
  local d="$TMP_ROOT/$name"
  mkdir -p "$d"
  git init -q --bare -b main "$d/origin.git"
  git clone -q "$d/origin.git" "$d/local" 2>/dev/null
  (
    cd "$d/local"
    git config user.email t@t.invalid; git config user.name t
    echo base > base.txt
    git add -A; git commit -qm base; git push -q origin HEAD:main
  )
  echo "$d/local"
}

advance_origin() {
  local name="$1" file="$2" body="$3" d="$TMP_ROOT/$1"
  rm -rf "$d/upstream"
  git clone -q "$d/origin.git" "$d/upstream" 2>/dev/null
  (
    cd "$d/upstream"
    git config user.email t@t.invalid; git config user.name t
    printf '%s\n' "$body" > "$file"
    git add -A; git commit -qm "advance: $file"; git push -q origin HEAD:main
  )
}

OUT_FILE="$TMP_ROOT/last-output.txt"
run_script() { # run_script <repo> [extra env assignments...]
  local repo="$1"; shift
  local rc=0
  env EAP_ROOT="$repo" FF_EAP_LOCK_FILE="$TMP_ROOT/test.lock" FF_EAP_GH_TOKEN_FILE="$TMP_ROOT/no-token" "$@" \
    bash "$SCRIPT" > "$OUT_FILE" 2>&1 || rc=$?
  echo "$rc"
}

# Shebang sanity
check "shebang is #!/usr/bin/env bash" "#!/usr/bin/env bash" "$(head -n1 "$SCRIPT")"

# 1. Up to date
repo="$(setup_case c1)"
before="$(git -C "$repo" rev-parse HEAD)"
rc="$(run_script "$repo")"
check "c1 up to date exits 0" "0" "$rc"
check "c1 HEAD unchanged" "$before" "$(git -C "$repo" rev-parse HEAD)"
check_output_matches "c1 logs already up to date" "already up to date"

# 2. Behind + clean -> fast-forwards
repo="$(setup_case c2)"
advance_origin c2 new.txt "hello"
origin_tip="$(git --git-dir="$TMP_ROOT/c2/origin.git" rev-parse refs/heads/main)"
rc="$(run_script "$repo")"
check "c2 behind clean exits 0" "0" "$rc"
check "c2 HEAD matches origin/main" "$origin_tip" "$(git -C "$repo" rev-parse HEAD)"
check "c2 incoming file present" "hello" "$(cat "$repo/new.txt")"
check_output_matches "c2 logs fast-forwarded" "fast-forwarded"

# 3. Behind + non-colliding untracked file -> fast-forwards, untracked preserved
repo="$(setup_case c3)"
echo "keep-me" > "$repo/.beads.gate.lock"
advance_origin c3 other.txt "world"
origin_tip="$(git --git-dir="$TMP_ROOT/c3/origin.git" rev-parse refs/heads/main)"
rc="$(run_script "$repo")"
check "c3 behind with untracked exits 0" "0" "$rc"
check "c3 HEAD matches origin/main" "$origin_tip" "$(git -C "$repo" rev-parse HEAD)"
check "c3 untracked file preserved" "keep-me" "$(cat "$repo/.beads.gate.lock")"
check_output_matches "c3 logs fast-forwarded" "fast-forwarded"

# 4. Behind + colliding untracked file -> skips loudly, file & HEAD preserved
repo="$(setup_case c4)"
echo "local-untracked" > "$repo/collide.txt"
before="$(git -C "$repo" rev-parse HEAD)"
advance_origin c4 collide.txt "upstream-tracked"
rc="$(run_script "$repo")"
check "c4 colliding untracked exits 0" "0" "$rc"
check "c4 HEAD unchanged" "$before" "$(git -C "$repo" rev-parse HEAD)"
check "c4 untracked file preserved" "local-untracked" "$(cat "$repo/collide.txt")"
check_output_matches "c4 logs WARNING refused" "WARNING:.*fast-forward refused"

# 5. Behind + tracked unstaged modification (non-colliding) -> skips loudly
repo="$(setup_case c5)"
echo "local-edit" >> "$repo/base.txt"
before="$(git -C "$repo" rev-parse HEAD)"
advance_origin c5 other.txt "upstream-other"
rc="$(run_script "$repo")"
check "c5 dirty unstaged exits 0" "0" "$rc"
check "c5 HEAD unchanged" "$before" "$(git -C "$repo" rev-parse HEAD)"
check "c5 local edit preserved" "$(printf 'base\nlocal-edit')" "$(cat "$repo/base.txt")"
check_output_matches "c5 logs WARNING dirty" "WARNING:.*uncommitted tracked changes"

# 6. Behind + tracked staged edit -> skips loudly
repo="$(setup_case c6)"
echo "staged-edit" > "$repo/base.txt"
git -C "$repo" add base.txt
before="$(git -C "$repo" rev-parse HEAD)"
advance_origin c6 other.txt "upstream-other"
rc="$(run_script "$repo")"
check "c6 dirty staged exits 0" "0" "$rc"
check "c6 HEAD unchanged" "$before" "$(git -C "$repo" rev-parse HEAD)"
check "c6 staged edit preserved" "staged-edit" "$(cat "$repo/base.txt")"
check_output_matches "c6 logs WARNING dirty" "WARNING:.*uncommitted tracked changes"

# 7. Diverged (local commit) -> skips loudly, local commit preserved
repo="$(setup_case c7)"
(
  cd "$repo"
  echo "local-commit" > local.txt
  git add local.txt; git commit -qm "local work"
)
before="$(git -C "$repo" rev-parse HEAD)"
advance_origin c7 upstream.txt "upstream work"
rc="$(run_script "$repo")"
check "c7 diverged exits 0" "0" "$rc"
check "c7 HEAD unchanged" "$before" "$(git -C "$repo" rev-parse HEAD)"
check "c7 local commit file preserved" "local-commit" "$(cat "$repo/local.txt")"
check_output_matches "c7 logs WARNING diverged" "WARNING:.*diverged from origin/main"

# 8. Parked on feature branch -> skips loudly, branch ref untouched
repo="$(setup_case c8)"
git -C "$repo" checkout -q -b feat/test
before="$(git -C "$repo" rev-parse HEAD)"
advance_origin c8 upstream.txt "upstream"
rc="$(run_script "$repo")"
check "c8 feature branch exits 0" "0" "$rc"
check "c8 still on feat/test" "feat/test" "$(git -C "$repo" symbolic-ref --short HEAD)"
check "c8 branch ref unchanged" "$before" "$(git -C "$repo" rev-parse HEAD)"
check_output_matches "c8 logs WARNING not on main" "WARNING:.*not on main.*feat/test"

# 9. Detached HEAD -> skips loudly, HEAD untouched
repo="$(setup_case c9)"
before="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -q --detach "$before"
advance_origin c9 upstream.txt "upstream"
rc="$(run_script "$repo")"
check "c9 detached HEAD exits 0" "0" "$rc"
check "c9 HEAD unchanged" "$before" "$(git -C "$repo" rev-parse HEAD)"
check_output_matches "c9 logs WARNING detached HEAD" "WARNING:.*not on main.*detached HEAD"

# 10. Missing repo -> skips loudly, exit 0
rc="$(run_script "$TMP_ROOT/does-not-exist")"
check "c10 missing repo exits 0" "0" "$rc"
check_output_matches "c10 logs WARNING no git repo" "WARNING:.*no git repo"

# 11. Fetch failure -> logs WARNING, exits 1
repo="$(setup_case c11)"
git -C "$repo" remote set-url origin "$TMP_ROOT/nonexistent-origin.git"
rc="$(run_script "$repo")"
check "c11 fetch failure exits 1" "1" "$rc"
check_output_matches "c11 logs WARNING fetch failed" "WARNING:.*git fetch origin main failed"

# 12. Lock busy -> skips loudly, exit 0
repo="$(setup_case c12)"
advance_origin c12 new.txt "locked"
before="$(git -C "$repo" rev-parse HEAD)"
lockfile="$TMP_ROOT/busy.lock"
exec 8>"$lockfile"
flock -x 8
rc="$(run_script "$repo" FF_EAP_LOCK_FILE="$lockfile")"
check "c12 lock busy exits 0" "0" "$rc"
check "c12 HEAD unchanged while locked" "$before" "$(git -C "$repo" rev-parse HEAD)"
check_output_matches "c12 logs WARNING already running" "WARNING:.*already running"
exec 8>&-

if [ "$fail" -ne 0 ]; then
  echo "FAILED" >&2
  exit 1
fi
echo "ALL PASS"
