#!/usr/bin/env bash
# Regression tests for devbox's nightly venv-sweep.
# Run: bash users/dev/test-venv-sweep.sh
#
# WHY THIS SUITE EXISTS. venv-sweep runs `shutil.rmtree` inside git worktrees
# that agents work in. The thing it removes is cheap to rebuild (devenv recreates
# the venv on the next direnv entry), but the failure it must never have is
# removing one out from under a session that is using it, or -- worse -- ever
# touching anything else in the worktree. Every guard is one more place a
# deletion can wrongly happen, so every keep-assertion below was confirmed to
# FAIL under a mutation that disables the guard it covers (recorded in the
# commit message that introduced this file), and a guard that rots cannot stay
# green.
#
# THE SUITE NEVER TOUCHES THE REAL ~/projects, THE REAL /proc BEYOND THE
# VENV_SWEEP_PROC SEAM, OR THE REAL opencode.db. Every run points
# VENV_SWEEP_ROOTS at a fixture tree and VENV_SWEEP_SESSION_DB at a fixture (or
# nonexistent) database.
#
# The same holds for the devenv-pin phase: every run points
# VENV_SWEEP_GCROOTS_DIR and VENV_SWEEP_PIN_ROOTS at fixtures (never the real
# /nix/var/nix/gcroots/auto or $HOME). Pins are DANGLING symlinks whose target
# is a string under /nix/store: the sweeper only lstat()s and readlink()s them.
# The sweeper runs no GC (the daily home-manager one frees what it unpins).
#
# Sizes are real bytes (dd, not truncate): the sweeper measures with st_blocks,
# and a sparse file reports ZERO, so the size floor would silently reject every
# fixture and the whole suite would pass by never selecting anything.

set -o errexit -o nounset -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmpdir="$(mktemp -d)"
pids=()
cleanup() {
  # -P first: the argv[0] fixture is a bash with a `sleep` CHILD, which would
  # outlive its parent holding this suite's stdout open.
  for p in "${pids[@]:-}"; do
    [ -n "$p" ] || continue
    pkill -P "$p" 2>/dev/null || true
    kill "$p" 2>/dev/null || true
  done
  rm -rf "$tmpdir"
}
trap cleanup EXIT

passes=0
failures=0

pass() { printf 'PASS  %s\n' "$1"; passes=$((passes + 1)); }
fail() {
  printf 'FAIL  %s\n' "$1"
  shift || true
  for line in "$@"; do printf '      %s\n' "$line"; done
  failures=$((failures + 1))
}

assert_gone() {
  local path="$1" msg="$2"
  if [ -e "$path" ] || [ -L "$path" ]; then
    fail "$msg" "expected removed, still present: $path"
  else
    pass "$msg"
  fi
}

assert_kept() {
  local path="$1" msg="$2"
  if [ -e "$path" ]; then
    pass "$msg"
  else
    fail "$msg" "expected kept, was DELETED: $path"
  fi
}

assert_symlink_intact() {
  local path="$1" msg="$2"
  # -e follows the link, so a link whose target was swept looks identical to a
  # link that was itself deleted. -L asks the real question.
  if [ -L "$path" ]; then
    pass "$msg"
  else
    fail "$msg" "expected the symlink itself to survive: $path"
  fi
}

assert_log() {
  local pattern="$1" msg="$2" file="$3"
  if grep -Eq -- "$pattern" "$file"; then
    pass "$msg"
  else
    fail "$msg" "log did not match: $pattern" "log: $(tr '\n' '|' < "$file")"
  fi
}

refute_log() {
  local pattern="$1" msg="$2" file="$3"
  if grep -Eq -- "$pattern" "$file"; then
    fail "$msg" "log matched when it should not: $pattern"
  else
    pass "$msg"
  fi
}

script_src="$tmpdir/venv-sweep"

# Same seam, and the same reason, as the tmp-scratch-sweep suite: a flake check
# hands over home-manager's OWN deployed store path, so the suite never invokes
# nix (impossible inside a build sandbox). The fallback is for running this by
# hand from a checkout.
if [ -n "${VENV_SWEEP_SRC:-}" ]; then
  cp "$VENV_SWEEP_SRC" "$script_src"
else
  nix --extra-experimental-features 'nix-command flakes dynamic-derivations' \
    eval --raw "git+file:$repo_root#homeConfigurations.dev.config.home.file.\".local/bin/venv-sweep\".text" \
    > "$script_src"
fi
[ -s "$script_src" ] || { echo "FAIL: empty venv-sweep source"; exit 1; }
chmod +x "$script_src"

# --- fixture helpers ---------------------------------------------------------

old_stamp=202401010000            # far outside any plausible age window
g() { git -c user.email=t@t -c user.name=t "$@"; }

# A fixture tree is never allowed to see the developer's real session database.
# The default is a VALID database with no rows: venv-sweep treats a MISSING
# database as "cannot tell" and keeps everything, so "no sessions" has to be a
# database that exists and says so. `no_db` is the path that does not exist.
no_db="$tmpdir/no-such-opencode.db"
empty_db="$tmpdir/empty-opencode.db"
python3 - "$empty_db" <<'PYEOF'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("create table session (id text, directory text, time_updated integer)")
con.commit()
PYEOF

# mkrepo <path> <ignore: yes|no>: a primary checkout with one commit. `yes`
# gitignores .devenv/ (as the real repos do); `no` is the repo that "lacks the
# ignore", where the venv is untracked-and-unignored and must therefore be kept.
mkrepo() {
  local path="$1" ignore="$2"
  mkdir -p "$path/src"
  git -C "$path" init --quiet --initial-branch=main
  echo tracked > "$path/src/app.txt"
  if [ "$ignore" = yes ]; then
    printf '.devenv/\n.worktrees/\n' > "$path/.gitignore"
  else
    printf '.worktrees/\n' > "$path/.gitignore"
  fi
  git -C "$path" add -A
  g -C "$path" commit --quiet -m init
}

# venv_into <dir>: <dir>/.devenv/state/venv with 3 real MB, plus a sibling file
# that must survive the sweep.
venv_into() {
  mkdir -p "$1/.devenv/state/venv"
  dd if=/dev/zero of="$1/.devenv/state/venv/payload" bs=1M count=3 status=none
  echo state > "$1/.devenv/state/other"
}

# age_tree <dir>: everything except the venv goes back to 2024. The venv is
# deliberately LEFT FRESH: its own mtimes must not count as worktree activity
# (devenv writes there on every entry), and leaving it fresh is what proves it.
age_tree() {
  find "$1" -path "$1/.devenv/state/venv" -prune -o -exec touch -h -t "${2:-$old_stamp}" {} +
}

# mkwt <repo> <name>: a registered linked worktree at <repo>/.worktrees/<name>,
# idle, with a 3MB venv. Its ADMIN gitdir is aged too, because the sweeper
# treats a fresh commit/checkout as activity and a fresh `git worktree add`
# would otherwise make every fixture look busy.
mkwt() {
  local repo="$1" name="$2" wt="$1/.worktrees/$2" stamp="${3:-$old_stamp}"
  git -C "$repo" worktree add --quiet -b "$name" "$wt" > /dev/null 2>&1
  venv_into "$wt"
  age_tree "$wt" "$stamp"
  age_tree "$repo/.git/worktrees/$name" "$stamp"
}

# One process whose cwd is a given directory. /proc/<pid>/cwd is only correct
# once it is actually running there, so wait for the exec rather than race it.
sleeper_in() {
  ( cd "$1" && exec sleep 300 ) &
  local pid=$!
  pids+=("$pid")
  for _ in $(seq 1 50); do
    [ "$(readlink "/proc/$pid/cwd" 2>/dev/null || true)" = "$1" ] && break
    sleep 0.1
  done
}

# A process that is NOT in the worktree by any /proc handle (its cwd is outside
# it, it holds no fd there, its exe is /usr/bin/sleep) but whose ENVIRONMENT or
# argv[0] points into it -- which is what a python process running out of a
# venv looks like. Each waits for the exec to land before returning, because
# /proc/<pid>/environ shows the PARENT's environment until it does.
sleeper_env() {        # <VAR> <value>
  ( cd "$tmpdir" && exec env "$1=$2" sleep 300 ) &
  local pid=$!
  pids+=("$pid")
  for _ in $(seq 1 50); do grep -qaF "$1=$2" "/proc/$pid/environ" 2>/dev/null && break; sleep 0.1; done
}
sleeper_argv0() {      # <argv0>
  # bash, not sleep: coreutils' multicall sleep dispatches on argv[0] and dies
  # as "unknown program". The trailing `:` stops bash exec-ing the sleep itself,
  # which would replace the argv[0] being tested.
  ( cd "$tmpdir" && exec -a "$1" bash -c 'sleep 300; :' ) > /dev/null 2>&1 &
  local pid=$!
  pids+=("$pid")
  for _ in $(seq 1 50); do grep -qaF "$1" "/proc/$pid/cmdline" 2>/dev/null && break; sleep 0.1; done
}

# Defaults that keep every ordinary run away from the host's real nix state:
# an empty (existing) gcroots dir and a pin root that does not exist.
# Individual scenarios override them.
empty_gcroots="$tmpdir/empty-gcroots"
mkdir -p "$empty_gcroots"

# run_sweep <log> [VAR=value ...]: one sweep over $sweep_roots. MIN_MB is 1 so
# 3MB fixtures qualify; AGE_DAYS, SHELL_AGE_DAYS and PIN_AGE_DAYS are
# deliberately NOT set so the suite exercises the shipped defaults (3, 2, 14).
run_sweep() {
  local log="$1"; shift
  env VENV_SWEEP_ROOTS="$sweep_roots" \
      VENV_SWEEP_MIN_MB=1 \
      VENV_SWEEP_GCROOTS_DIR="$empty_gcroots" \
      VENV_SWEEP_PIN_ROOTS="$tmpdir/no-such-pin-root" \
      VENV_SWEEP_SESSION_DB="$empty_db" \
      VENV_SWEEP_GOOSE_DB="$tmpdir/no-such-goose.db" \
      "$@" \
      "$script_src" > "$log" 2>&1 || fail "sweeper exited non-zero ($log)" "log: $(cat "$log")"
}

# --- scenario 1: the main run ------------------------------------------------

root="$tmpdir/proj"
wt() { echo "$root/repo/.worktrees/$1"; }
mkdir -p "$root"
mkrepo "$root/repo" yes
mkrepo "$root/repo-noignore" no

# 1. plain idle worktree -> its venv goes, nothing else does.
mkwt "$root/repo" idle
# 2. idle except ONE recently-touched file nested deep -> kept. A directory's
#    own mtime does not move when a nested file is written, which is why the
#    sweeper walks.
mkwt "$root/repo" nested-recent
mkdir -p "$root/repo/.worktrees/nested-recent/src/deep/deeper"
echo x > "$root/repo/.worktrees/nested-recent/src/deep/deeper/file"
age_tree "$root/repo/.worktrees/nested-recent"
touch "$root/repo/.worktrees/nested-recent/src/deep/deeper/file"
# 3. worktree files all old, but a fresh COMMIT -> kept. An empty commit
#    touches only the admin gitdir (logs/HEAD), never the working tree, so this
#    isolates the admin-gitdir half of the idle test.
mkwt "$root/repo" fresh-commit
g -C "$root/repo/.worktrees/fresh-commit" commit --quiet --allow-empty -m later
# 4. a live process whose cwd is in the worktree but NOT in the venv -> kept.
mkwt "$root/repo" inuse
sleeper_in "$root/repo/.worktrees/inuse/src"
# 5. venv below the size floor -> kept.
mkwt "$root/repo" tiny
rm -rf "$root/repo/.worktrees/tiny/.devenv/state/venv"
mkdir -p "$root/repo/.worktrees/tiny/.devenv/state/venv"
echo x > "$root/repo/.worktrees/tiny/.devenv/state/venv/f"
age_tree "$root/repo/.worktrees/tiny"       # recreating the venv bumped .devenv/state
# 6. a venv that is a SYMLINK to a big directory outside everything.
mkwt "$root/repo" linkvenv
mkdir -p "$tmpdir/outside-venv"
dd if=/dev/zero of="$tmpdir/outside-venv/payload" bs=1M count=3 status=none
rm -rf "$root/repo/.worktrees/linkvenv/.devenv/state/venv"
ln -s "$tmpdir/outside-venv" "$root/repo/.worktrees/linkvenv/.devenv/state/venv"
touch -h -t "$old_stamp" "$root/repo/.worktrees/linkvenv/.devenv/state/venv"
touch -t "$old_stamp" "$root/repo/.worktrees/linkvenv/.devenv/state"
# 7. a repo whose .gitignore lacks .devenv/ -> kept.
mkwt "$root/repo-noignore" noignore
# 8. a worktree whose admin gitdir has been deleted out from under it: the
#    sweeper cannot see its commit activity, so it must not guess.
mkwt "$root/repo" orphan-admin
rm -rf "$root/repo/.git/worktrees/orphan-admin"
# 9. a FULL CLONE living under .worktrees/ (a `.git` directory, not a file) is
#    not a registered linked worktree -> kept even though everything else about
#    it clears every guard (old, big, and gitignored by its own .gitignore).
mkdir -p "$root/repo/.worktrees/fullclone"
mkrepo "$root/repo/.worktrees/fullclone" yes
venv_into "$root/repo/.worktrees/fullclone"
age_tree "$root/repo/.worktrees/fullclone"
# 10. a PRIMARY checkout's own venv, old and big and ignored -> never touched.
#     A standalone repo with no worktrees under it, aged all the way down
#     including its .git, so nothing but "it is a primary checkout" can save it.
mkrepo "$root/solo" yes
venv_into "$root/solo"
age_tree "$root/solo"
# 11. old venv + old shell caches in the same worktree. The venv decision has
#     to be made BEFORE the shell prune: unlinking a file bumps its directory's
#     mtime, and `.devenv` is inside the worktree being judged.
mkwt "$root/repo" both
for n in a b c; do echo "# $n" > "$root/repo/.worktrees/both/.devenv/shell-$n.sh"; done
touch -t 202401010000 "$root/repo/.worktrees/both/.devenv/shell-a.sh"
touch -t 202401020000 "$root/repo/.worktrees/both/.devenv/shell-b.sh"
touch -t 202401030000 "$root/repo/.worktrees/both/.devenv/shell-c.sh"
age_tree "$root/repo/.worktrees/both"

# 12. `.devenv` itself is a symlink to a directory outside the worktree that
#     holds a big state/venv. lstat() of the venv path alone would follow it
#     straight out of the worktree; every component has to be checked.
mkwt "$root/repo" symdevenv
mkdir -p "$tmpdir/outside-devenv/state/venv"
dd if=/dev/zero of="$tmpdir/outside-devenv/state/venv/payload" bs=1M count=3 status=none
rm -rf "$root/repo/.worktrees/symdevenv/.devenv"
ln -s "$tmpdir/outside-devenv" "$root/repo/.worktrees/symdevenv/.devenv"
age_tree "$root/repo/.worktrees/symdevenv"

# 13. processes whose cwd is OUTSIDE the worktree and who hold nothing in it,
#     but whose environment (VIRTUAL_ENV, DEVENV_ROOT) or argv[0] points into
#     it -> kept. paths_in_use cannot see these: a python running out of a venv
#     has its exe in /nix/store and its imports mmapped, not open.
mkwt "$root/repo" envvenv
sleeper_env VIRTUAL_ENV "$(wt envvenv)/.devenv/state/venv"
mkwt "$root/repo" envroot
sleeper_env DEVENV_ROOT "$(wt envroot)"
mkwt "$root/repo" envargv
sleeper_argv0 "$(wt envargv)/.devenv/state/venv/bin/python"

# A SECOND root that is itself a repo, so the `R/.worktrees/*` discovery shape
# (as opposed to `R/*/.worktrees/*`) is exercised.
selfroot="$tmpdir/selfrepo"
mkrepo "$selfroot" yes
mkwt "$selfroot" selfwt

# shell-*.sh fixtures -------------------------------------------------------
#
# D1, in the PRIMARY checkout: a (2024-01) < link < b (2024-06). b is the
# newest REGULAR file and is old, so it must survive only because it is the
# newest; a must go; the symlink (old, pointing at a file outside everything)
# must be neither deleted nor followed.
shell_d1="$root/repo/.devenv"
mkdir -p "$shell_d1"
echo a > "$shell_d1/shell-a.sh"; touch -t 202401010000 "$shell_d1/shell-a.sh"
echo b > "$shell_d1/shell-b.sh"; touch -t 202406010000 "$shell_d1/shell-b.sh"
echo precious > "$tmpdir/outside-shell.sh"; touch -t "$old_stamp" "$tmpdir/outside-shell.sh"
ln -s "$tmpdir/outside-shell.sh" "$shell_d1/shell-link.sh"
touch -h -t 202403010000 "$shell_d1/shell-link.sh"
echo other > "$shell_d1/not-a-shell-cache.sh"; touch -t "$old_stamp" "$shell_d1/not-a-shell-cache.sh"
# D2, in a WORKTREE: c is fresh (newest), d is 1 day old (inside the 2-day
# default window, so kept), e is old -> removed.
mkwt "$root/repo" shellwt
shell_d2="$root/repo/.worktrees/shellwt/.devenv"
echo c > "$shell_d2/shell-c.sh"
echo d > "$shell_d2/shell-d.sh"; touch -d '1 day ago' "$shell_d2/shell-d.sh"
echo e > "$shell_d2/shell-e.sh"; touch -t "$old_stamp" "$shell_d2/shell-e.sh"
# D3: only ONE shell file, and it is old -> kept (the newest always stays).
shell_d3="$selfroot/.devenv"
mkdir -p "$shell_d3"
echo only > "$shell_d3/shell-only.sh"; touch -t "$old_stamp" "$shell_d3/shell-only.sh"

sweep_roots="$root $selfroot"
main_log="$tmpdir/main.log"
d1_mtime_before="$(stat -c %y "$shell_d1")"
run_sweep "$main_log"

assert_gone "$(wt idle)/.devenv/state/venv"        "idle worktree: venv is removed"
assert_kept "$(wt idle)/.devenv/state/other"       "idle worktree: the rest of .devenv is intact"
assert_kept "$(wt idle)/src/app.txt"               "idle worktree: tracked files are intact"
assert_kept "$(wt idle)/.git"                      "idle worktree: its .git file is intact"
assert_log  'removed [0-9]+M .*/idle/\.devenv/state/venv' "idle worktree: the removal is logged" "$main_log"

assert_log  'removed [0-9]+M .*/idle/\.devenv/state/venv \(.*rebuild: cd .*/idle && devenv shell\)' "a removal says how to rebuild the venv" "$main_log"

assert_kept "$(wt envvenv)/.devenv/state/venv" "a process with VIRTUAL_ENV in the venv (cwd elsewhere) keeps the venv"
assert_kept "$(wt envroot)/.devenv/state/venv" "a process with DEVENV_ROOT = the worktree (cwd elsewhere) keeps the venv"
assert_kept "$(wt envargv)/.devenv/state/venv" "a process whose argv[0] is under the worktree (cwd elsewhere) keeps the venv"
assert_log  'keep .*envvenv.* \(live process: environment' "the VIRTUAL_ENV keep says why" "$main_log"

assert_kept "$(wt nested-recent)/.devenv/state/venv" "recently-touched NESTED file keeps the venv"
assert_log  'keep .*nested-recent.* \(touched' "the nested-mtime keep says why" "$main_log"

assert_kept "$(wt fresh-commit)/.devenv/state/venv" "a fresh commit (admin gitdir only) keeps the venv"
assert_log  'keep .*fresh-commit.* \(git admin dir touched' "the admin-gitdir keep says why" "$main_log"

assert_kept "$(wt inuse)/.devenv/state/venv" "a live process in the worktree (not the venv) keeps the venv"
assert_log  'keep .*inuse.* \(live process' "the in-use keep says why" "$main_log"

assert_kept "$(wt tiny)/.devenv/state/venv" "a venv below the size floor is kept"
assert_log  'keep .*tiny.* \(below the size floor' "the size-floor keep says why" "$main_log"

assert_symlink_intact "$(wt linkvenv)/.devenv/state/venv" "a symlinked venv: the link itself survives"
assert_kept "$tmpdir/outside-venv/payload" "a symlinked venv: its target is untouched"
# rmtree refuses a symlink and the failure is swallowed, so dropping the islink
# test is NOT destructive -- the only symptom is the keep reason. Assert on it,
# or the guard has no test at all.
assert_log  'keep .*linkvenv.* \(.*symlink' "the symlinked-venv keep says why" "$main_log"

assert_kept "$root/repo-noignore/.worktrees/noignore/.devenv/state/venv" "a venv that is not gitignored is kept"
assert_log  'keep .*noignore.* \(not gitignored' "the not-ignored keep says why" "$main_log"

assert_kept "$(wt orphan-admin)/.devenv/state/venv" "a worktree whose admin gitdir is gone is kept"
assert_log  'keep .*orphan-admin.* \(admin gitdir missing' "the missing-admin keep says why" "$main_log"

assert_kept "$root/repo/.worktrees/fullclone/.devenv/state/venv" "a full clone under .worktrees (.git directory) is kept"
assert_kept "$tmpdir/outside-devenv/state/venv/payload" "a symlinked .devenv is never followed out of the worktree"
assert_log  'keep .*symdevenv.* \(symlink in the path' "the symlinked-.devenv keep says why" "$main_log"
assert_kept "$root/solo/.devenv/state/venv" "the primary checkout's venv is never touched"

assert_gone "$(wt both)/.devenv/state/venv" "venv removed even though shell caches are also pruned in the same worktree"
assert_gone "$selfroot/.worktrees/selfwt/.devenv/state/venv" "worktrees directly under a repo root (R/.worktrees/*) are swept"

[ "$(stat -c %y "$shell_d1")" = "$d1_mtime_before" ] \
  && pass "a shell-cache prune leaves the .devenv directory's mtime alone" \
  || fail "a shell-cache prune leaves the .devenv directory's mtime alone" "before: $d1_mtime_before" "after: $(stat -c %y "$shell_d1")"

assert_log 'freed [1-9][0-9]* MB' "the run totals what it freed" "$main_log"

# shell-*.sh -------------------------------------------------------------------
assert_gone "$shell_d1/shell-a.sh"  "shell cache: old file is removed (primary checkout)"
assert_kept "$shell_d1/shell-b.sh"  "shell cache: the newest is kept even though it is old"
assert_symlink_intact "$shell_d1/shell-link.sh" "shell cache: a symlink named shell-*.sh is not removed"
assert_kept "$tmpdir/outside-shell.sh" "shell cache: a symlink's target is not touched"
assert_kept "$shell_d1/not-a-shell-cache.sh" "shell cache: a non-matching name is not touched"
assert_gone "$shell_d2/shell-e.sh"  "shell cache: old file is removed (worktree)"
assert_kept "$shell_d2/shell-d.sh"  "shell cache: a file inside the age window is kept"
assert_kept "$shell_d2/shell-c.sh"  "shell cache: the newest file is kept (worktree)"
assert_kept "$shell_d3/shell-only.sh" "shell cache: a lone old file is kept (newest always stays)"
assert_gone "$(wt both)/.devenv/shell-a.sh" "shell cache: pruned in a worktree whose venv was also swept"
assert_log  'shell cache.*removed [1-9][0-9]* files' "the shell prune logs a count summary" "$main_log"

# --- scenario 2: dry run -----------------------------------------------------
#
# Asserted on trees the real run above ALREADY proved it removes, so a dry run
# that silently stopped selecting anything cannot pass.
root2="$tmpdir/proj-dry"
mkdir -p "$root2"
mkrepo "$root2/repo" yes
mkwt "$root2/repo" rehearse
shell_dry="$root2/repo/.worktrees/rehearse/.devenv"
echo a > "$shell_dry/shell-a.sh"; echo b > "$shell_dry/shell-b.sh"
age_tree "$root2/repo/.worktrees/rehearse"      # AFTER creating them: new files bump .devenv's mtime
touch -t 202401010000 "$shell_dry/shell-a.sh"; touch -t 202401020000 "$shell_dry/shell-b.sh"
sweep_roots="$root2"
dry_log="$tmpdir/dry.log"
run_sweep "$dry_log" VENV_SWEEP_DRY_RUN=1
assert_kept "$root2/repo/.worktrees/rehearse/.devenv/state/venv" "dry run deletes no venv"
assert_kept "$shell_dry/shell-a.sh" "dry run deletes no shell cache"
assert_log  'would remove .*rehearse/\.devenv/state/venv' "dry run reports the venv it would remove" "$dry_log"
assert_log  'would free [1-9]' "dry run totals what it would free" "$dry_log"
refute_log  'removed [0-9]+M' "dry run never claims a removal" "$dry_log"

# --- scenario 3: the opencode session table ---------------------------------
#
# An opencode session's working directory is a ROW, not a process handle, so
# /proc cannot see it. Trees identical to every other guard -- old, big, clean,
# unheld -- separated only by what the database says.
root3="$tmpdir/proj-sess"
mkdir -p "$root3"
mkrepo "$root3/repo" yes
for n in sess-live sess-sub sess-stale sess-none; do mkwt "$root3/repo" "$n"; done
session_db="$tmpdir/opencode.db"
python3 - "$session_db" "$root3/repo/.worktrees" <<'PYEOF'
import sqlite3, sys, time
db, base = sys.argv[1], sys.argv[2]
con = sqlite3.connect(db)
con.execute("create table session (id text, directory text, time_updated integer)")
now = int(time.time() * 1000)
con.executemany("insert into session values (?, ?, ?)", [
    ("live", base + "/sess-live", now),
    # A session sitting in a SUBDIRECTORY of the worktree (`cd src`). An
    # exact-match query misses it and deletes the tree out from under it.
    ("sub", base + "/sess-sub/src", now),
    ("stale", base + "/sess-stale", now - 30 * 86400 * 1000),
])
con.commit()
PYEOF
sweep_roots="$root3"
sess_log="$tmpdir/sess.log"
run_sweep "$sess_log" VENV_SWEEP_SESSION_DB="$session_db"
assert_kept "$root3/repo/.worktrees/sess-live/.devenv/state/venv" "worktree named by a RECENT opencode session keeps its venv"
assert_kept "$root3/repo/.worktrees/sess-sub/.devenv/state/venv"  "worktree CONTAINING a recent session's directory keeps its venv"
assert_gone "$root3/repo/.worktrees/sess-stale/.devenv/state/venv" "worktree named only by a long-idle session loses its venv"
assert_gone "$root3/repo/.worktrees/sess-none/.devenv/state/venv"  "worktree no session names loses its venv (the DB read works)"
assert_log  'keep .*sess-live.* \(recent agent session' "the session keep says why" "$sess_log"

# An unreadable database is not the same as "no sessions". Fail safe.
corrupt_db="$tmpdir/corrupt.db"
echo 'this is not a database' > "$corrupt_db"
root4="$tmpdir/proj-corrupt"
mkdir -p "$root4"
mkrepo "$root4/repo" yes
mkwt "$root4/repo" db-bad
sweep_roots="$root4"
corrupt_log="$tmpdir/corrupt.log"
run_sweep "$corrupt_log" VENV_SWEEP_SESSION_DB="$corrupt_db"
assert_kept "$root4/repo/.worktrees/db-bad/.devenv/state/venv" "an unreadable session database keeps the venv"
assert_log  'keep .*db-bad.* \(session probe failed' "the failed session probe says so" "$corrupt_log"

# --- scenario 3b: the goose session table -----------------------------------
#
# A goose worker's directory is a row in a SECOND database
# (~/.local/share/goose/sessions/sessions.db, `sessions.working_dir`). Live is
# `updated_at` (UTC text) or a message inside the window; a subagent is its own
# row with its own working_dir. A missing goose database means no goose on the
# host, unlike the opencode one (scenario 5): the default seam in run_sweep is
# a path that does not exist, and every other scenario passes with it.
root3b="$tmpdir/proj-goose"
mkdir -p "$root3b"
mkrepo "$root3b/repo" yes
for n in goose-live goose-sub goose-stale; do mkwt "$root3b/repo" "$n"; done
goose_db="$tmpdir/goose-sessions.db"
python3 - "$goose_db" "$root3b/repo/.worktrees" <<'PYEOF'
import sqlite3, sys, time
db, base = sys.argv[1], sys.argv[2]
con = sqlite3.connect(db)
con.execute("create table sessions (id text primary key, session_type text, working_dir text,"
            " updated_at timestamp, parent_session_id text)")
con.execute("create table messages (id integer primary key, session_id text, created_timestamp integer)")
fmt = lambda t: time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(t))
now, old = time.time(), time.time() - 30 * 86400
con.executemany("insert into sessions values (?, ?, ?, ?, ?)", [
    ("g-live", "user", base + "/goose-live", fmt(now), None),
    ("g-parent", "user", "/elsewhere", fmt(old), None),
    # A subagent in a SUBDIRECTORY of the worktree, its parent long idle.
    ("g-sub", "sub_agent", base + "/goose-sub/src", fmt(old), "g-parent"),
    ("g-stale", "user", base + "/goose-stale", fmt(old), None),
])
# The subagent's liveness is a recent MESSAGE, not its updated_at.
con.execute("insert into messages (session_id, created_timestamp) values ('g-sub', ?)", (int(now),))
con.commit()
PYEOF
sweep_roots="$root3b"
goose_log="$tmpdir/goose.log"
run_sweep "$goose_log" VENV_SWEEP_GOOSE_DB="$goose_db"
assert_kept "$root3b/repo/.worktrees/goose-live/.devenv/state/venv" "worktree named by a RECENT goose session keeps its venv"
assert_kept "$root3b/repo/.worktrees/goose-sub/.devenv/state/venv"  "worktree containing a goose subagent with a recent message keeps its venv"
assert_gone "$root3b/repo/.worktrees/goose-stale/.devenv/state/venv" "worktree named only by a long-idle goose session loses its venv"
assert_log  'keep .*goose-live.* \(recent agent session' "the goose session keep says why" "$goose_log"

mkwt "$root3b/repo" goose-bad
goose_corrupt_log="$tmpdir/goose-corrupt.log"
run_sweep "$goose_corrupt_log" VENV_SWEEP_GOOSE_DB="$corrupt_db"
assert_kept "$root3b/repo/.worktrees/goose-bad/.devenv/state/venv" "an unreadable goose session database keeps the venv"
assert_log  'keep .*goose-bad.* \(session probe failed' "the failed goose probe says so" "$goose_corrupt_log"

# --- scenario 4: /proc cannot be read ----------------------------------------
#
# /proc is an input the sweeper cannot do without: an empty result from a probe
# that never ran is indistinguishable from "nothing is using any of these", and
# acting on that difference is what deletes live work.
root5="$tmpdir/proj-proc"
mkdir -p "$root5"
mkrepo "$root5/repo" yes
mkwt "$root5/repo" blind
shell_blind="$root5/repo/.worktrees/blind/.devenv"
echo a > "$shell_blind/shell-a.sh"; echo b > "$shell_blind/shell-b.sh"
age_tree "$root5/repo/.worktrees/blind"
touch -t 202401010000 "$shell_blind/shell-a.sh"; touch -t 202401020000 "$shell_blind/shell-b.sh"
sweep_roots="$root5"
proc_log="$tmpdir/proc.log"
run_sweep "$proc_log" VENV_SWEEP_PROC="$tmpdir/no-such-proc"
assert_kept "$root5/repo/.worktrees/blind/.devenv/state/venv" "unreadable /proc keeps every venv (fail safe)"
assert_log  'WARN: cannot read .*keeping every venv' "the unreadable /proc is reported, not swallowed" "$proc_log"
# The shell caches are pure caches with no liveness question, so a blind /proc
# must not cost the run its other half.
assert_gone "$shell_blind/shell-a.sh" "unreadable /proc does not stop the shell-cache prune"

# --- scenario 5: a MISSING session database ---------------------------------
#
# venv-sweep runs only on devbox, where opencode is installed. A database that
# does not exist there means a wrong path or a moved data directory, and the
# session guard would silently go inert on exactly the sessions it protects.
# (tmp-scratch-sweep keeps the opposite policy; its own suite pins that.)
root6="$tmpdir/proj-nodb"
mkdir -p "$root6"
mkrepo "$root6/repo" yes
mkwt "$root6/repo" nodb
sweep_roots="$root6"
nodb_log="$tmpdir/nodb.log"
run_sweep "$nodb_log" VENV_SWEEP_SESSION_DB="$no_db"
assert_kept "$root6/repo/.worktrees/nodb/.devenv/state/venv" "a missing session database keeps every venv"
assert_log  'WARN: session db missing at .*no-such-opencode\.db; keeping all venvs' "the missing session database is reported" "$nodb_log"
assert_log  'keep .*nodb.* \(session db missing' "the missing-database keep says why" "$nodb_log"

# --- scenario 6: the idle clock across nights --------------------------------
#
# A worktree 3.5 days idle (window: 3) whose shell caches are old enough to
# prune, with a shell open in it tonight. Night 1: the venv stays (live
# process), the caches are pruned. Night 2: the shell is gone, nothing in the
# tree has changed -- so the venv must go. If pruning leaves .devenv's mtime at
# "now", night 2 reads "touched 0.0d ago" and the venv survives another 3 days.
root7="$tmpdir/proj-nights"
mkdir -p "$root7"
mkrepo "$root7/repo" yes
stamp_35d="$(date -d '84 hours ago' +%Y%m%d%H%M)"
mkwt "$root7/repo" night "$stamp_35d"
night_wt="$root7/repo/.worktrees/night"
for n in a b c; do echo "# $n" > "$night_wt/.devenv/shell-$n.sh"; done
age_tree "$night_wt" "$stamp_35d"
touch -t "$(date -d '5 days ago' +%Y%m%d%H%M)" "$night_wt/.devenv/shell-a.sh"
touch -t "$(date -d '4 days ago' +%Y%m%d%H%M)" "$night_wt/.devenv/shell-b.sh"
# (shell-c keeps the 3.5d stamp: it is the newest and stays)
sleeper_in "$night_wt/src"
night_pid="${pids[${#pids[@]}-1]}"
night_mtime_before="$(stat -c %y "$night_wt/.devenv")"
sweep_roots="$root7"
night1_log="$tmpdir/night1.log"
run_sweep "$night1_log"
assert_kept "$night_wt/.devenv/state/venv" "night 1: the venv of a worktree with a live shell is kept"
assert_gone "$night_wt/.devenv/shell-a.sh" "night 1: old shell caches are pruned anyway"
assert_kept "$night_wt/.devenv/shell-c.sh" "night 1: the newest shell cache stays"
[ "$(stat -c %y "$night_wt/.devenv")" = "$night_mtime_before" ] \
  && pass "night 1: pruning left the worktree's .devenv mtime alone" \
  || fail "night 1: pruning left the worktree's .devenv mtime alone" "before: $night_mtime_before" "after: $(stat -c %y "$night_wt/.devenv")"
kill "$night_pid"; wait "$night_pid" 2>/dev/null || true
night2_log="$tmpdir/night2.log"
run_sweep "$night2_log"
assert_gone "$night_wt/.devenv/state/venv" "night 2: the pruned worktree's venv goes once it is 3 days idle (the prune did not reset the clock)"

# --- scenario 7: environ/argv probe against a fake /proc ---------------------
#
# The probe reads per-pid files, so a fixture directory can stand in for /proc
# without privileges. A pid whose files cannot be read must be skipped, not
# fatal; and a process that points at a SIBLING worktree whose name merely
# shares a prefix must not pin this one.
root8="$tmpdir/proj-fakeproc"
mkdir -p "$root8"
mkrepo "$root8/repo" yes
for n in pfx pfx-2 fzv fza; do mkwt "$root8/repo" "$n"; done
fw() { echo "$root8/repo/.worktrees/$1"; }
fake="$tmpdir/fakeproc"
mkdir -p "$fake/self" "$fake/2222" "$fake/3333" "$fake/4444" "$fake/5555" "$fake/6666/environ"
ln -s / "$fake/self/cwd"                # the probe proves it can read ITS OWN cwd first
printf 'PATH=/bin\0DEVENV_ROOT=%s\0' "$(fw pfx-2)" > "$fake/3333/environ"
printf 'VIRTUAL_ENV=%s\0' "$(fw fzv)/.devenv/state/venv/" > "$fake/4444/environ"
printf '%s\0--flag\0' "$(fw fza)/.devenv/state/venv/bin/python" > "$fake/5555/cmdline"
# 2222: a pid dir with nothing readable. 6666: environ is a directory (EISDIR).
sweep_roots="$root8"
fake_log="$tmpdir/fake.log"
run_sweep "$fake_log" VENV_SWEEP_PROC="$fake"
assert_gone "$(fw pfx)/.devenv/state/venv"   "environ probe: a process in a sibling whose name shares a prefix does not pin this worktree"
assert_kept "$(fw pfx-2)/.devenv/state/venv" "environ probe: DEVENV_ROOT in a fake /proc keeps its worktree"
assert_kept "$(fw fzv)/.devenv/state/venv"   "environ probe: VIRTUAL_ENV with a trailing slash in a fake /proc keeps its worktree"
assert_kept "$(fw fza)/.devenv/state/venv"   "environ probe: argv[0] in a fake /proc keeps its worktree"
refute_log  'WARN: cannot read' "environ probe: unreadable per-pid entries are skipped, not fatal" "$fake_log"

# --- scenario 8: liveness is re-checked just before each deletion ------------
#
# race-a (4MB) is decided first; the hook, which runs just before each
# candidate's liveness probe, starts a process in race-b while race-a is being
# handled. A probe taken before the loop never sees it.
root9="$tmpdir/proj-race"
mkdir -p "$root9"
mkrepo "$root9/repo" yes
mkwt "$root9/repo" race-a
dd if=/dev/zero of="$root9/repo/.worktrees/race-a/.devenv/state/venv/payload" bs=1M count=4 status=none
mkwt "$root9/repo" race-b
race_hook="$tmpdir/race-hook.sh"
# Shebang is the resolved bash, not /usr/bin/env: the nix build sandbox has no
# /usr/bin/env, and a hook that cannot exec is swallowed by the sweeper.
cat > "$race_hook" <<HOOKEOF
#!$(command -v bash)
case "\$1" in
  */race-a/*)
    ( cd "$root9/repo/.worktrees/race-b/src" && exec sleep 300 ) > /dev/null 2>&1 &
    echo \$! > "$tmpdir/race.pid"
    for _ in \$(seq 1 50); do
      [ "\$(readlink /proc/\$!/cwd 2>/dev/null || true)" = "$root9/repo/.worktrees/race-b/src" ] && break
      sleep 0.1
    done
    ;;
esac
HOOKEOF
chmod +x "$race_hook"
sweep_roots="$root9"
race_log="$tmpdir/race.log"
run_sweep "$race_log" VENV_SWEEP_PRE_REMOVE_HOOK="$race_hook"
pids+=("$(cat "$tmpdir/race.pid" 2>/dev/null || true)")
assert_gone "$root9/repo/.worktrees/race-a/.devenv/state/venv" "re-probe: the candidate decided first is removed"
assert_kept "$root9/repo/.worktrees/race-b/.devenv/state/venv" "re-probe: a process that appears after the first candidate keeps the next one"

# --- scenario 9: devenv GC-root pins (phase 3) -------------------------------
#
# devenv pins every shell it builds as a GC root: a link under
# <project>/.devenv/, listed again in the daemon's gcroots dir. An idle project
# (nothing anywhere under it touched in 14 days, pin links and .devenv
# included) loses those links so a GC can free what they held. The gcroots dir
# here is a fixture of symlinks to the .devenv links, like the real one.
pr="$tmpdir/pins"
gcroots="$tmpdir/gcroots"
mkdir -p "$pr" "$gcroots"
pin_ctr=0
allowed_rel=(gc/shell gc/shell-5-link gc/task-config-devenv-config-task-config gc/procfilescript bash bash-bash)

gcroot_add() { pin_ctr=$((pin_ctr + 1)); ln -s "$1" "$gcroots/auto-$pin_ctr"; }

# mkpins <dir>: the six links devenv writes (that the sweeper may unpin) plus
# three it must never touch, each registered in the fixture gcroots dir. Targets
# are strings under /nix/store: dangling, which the sweeper must cope with.
mkpins() {
  local d="$1" rel
  mkdir -p "$d/.devenv/gc" "$d/.devenv/state/x"
  for rel in "${allowed_rel[@]}"; do
    ln -s "/nix/store/fixture-$(basename "$rel")" "$d/.devenv/$rel"
    gcroot_add "$d/.devenv/$rel"
  done
  ln -s /nix/store/fixture-profile "$d/.devenv/profile"
  ln -s /nix/store/fixture-py "$d/.devenv/state/x/.python-gcroot"
  ln -s /nix/store/fixture-x "$d/.devenv/gc/shell-x-link"
  gcroot_add "$d/.devenv/profile"
  gcroot_add "$d/.devenv/state/x/.python-gcroot"
  gcroot_add "$d/.devenv/gc/shell-x-link"
}

# pins_state <dir>: gone | kept | mixed, over the six allowed links.
pins_state() {
  local d="$1" rel gone=0 kept=0
  for rel in "${allowed_rel[@]}"; do
    if [ -L "$d/.devenv/$rel" ]; then kept=$((kept + 1)); else gone=$((gone + 1)); fi
  done
  if [ "$gone" = 6 ]; then echo gone; elif [ "$kept" = 6 ]; then echo kept; else echo mixed; fi
}
assert_unpinned() { [ "$(pins_state "$1")" = gone ] && pass "$2" || fail "$2" "pins: $(pins_state "$1") in $1"; }
assert_pinned()   { [ "$(pins_state "$1")" = kept ] && pass "$2" || fail "$2" "pins: $(pins_state "$1") in $1"; }

# mkproj <name> [root]: an idle PRIMARY checkout with pins. The whole tree,
# .git and the pin links included, is back-dated to 2024.
mkproj() {
  local root="${2:-$pr}"
  mkrepo "$root/$1" yes
  mkpins "$root/$1"
  age_tree "$root/$1"
}
# mkwtproj <name> [stamp]: an idle LINKED worktree (3MB venv, aged admin
# gitdir) with pins.
mkwtproj() {
  mkrepo "$pr/main-$1" yes
  mkwt "$pr/main-$1" "$1" "${2:-$old_stamp}"
  mkpins "$pr/main-$1/.worktrees/$1"
  age_tree "$pr/main-$1/.worktrees/$1" "${2:-$old_stamp}"
}
pw() { echo "$pr/main-$1/.worktrees/$1"; }

mkproj idle-primary
mkwtproj lw-idle
mkwtproj lw-fresh-admin
g -C "$(pw lw-fresh-admin)" commit --quiet --allow-empty -m later
mkwtproj lw-orphan
rm -rf "$pr/main-lw-orphan/.git/worktrees/lw-orphan"
# age_tree leaves a venv fresh on purpose (phase 1 ignores its churn); phase 3
# does NOT skip it -- a fresh venv is a project in use -- so for the two
# worktrees whose venv phase 1 keeps, age it too, to isolate the admin-gitdir
# half of the pin decision.
mkwtproj lw-adminlock
mkdir -p "$pr/main-lw-adminlock/.git/worktrees/lw-adminlock/locked"
echo x > "$pr/main-lw-adminlock/.git/worktrees/lw-adminlock/locked/f"
age_tree "$pr/main-lw-adminlock/.git/worktrees/lw-adminlock"
chmod 000 "$pr/main-lw-adminlock/.git/worktrees/lw-adminlock/locked"
for n in lw-fresh-admin lw-orphan lw-adminlock; do
  find "$(pw "$n")/.devenv/state/venv" -exec touch -h -t "$old_stamp" {} +
done
# 10 days idle: past the venv window (3d), inside the pin window (14d).
mkwtproj lw-ten "$(date -d '10 days ago' +%Y%m%d%H%M)"

mkproj nested-fresh
mkdir -p "$pr/nested-fresh/src/deep/deeper"
echo x > "$pr/nested-fresh/src/deep/deeper/file"
age_tree "$pr/nested-fresh"
touch "$pr/nested-fresh/src/deep/deeper/file"
mkproj shell-fresh
touch -h "$pr/shell-fresh/.devenv/gc/shell"       # devenv just rewrote it: the shell was entered

mkproj live-cwd
sleeper_in "$pr/live-cwd/src"
mkproj live-env
sleeper_env DEVENV_ROOT "$pr/live-env"
mkproj live-session
pin_session_db="$tmpdir/pin-sessions.db"
python3 - "$pin_session_db" "$pr/live-session" <<'PYEOF'
import sqlite3, sys, time
con = sqlite3.connect(sys.argv[1])
con.execute("create table session (id text, directory text, time_updated integer)")
con.execute("insert into session values ('s', ?, ?)", (sys.argv[2], int(time.time() * 1000)))
con.commit()
PYEOF

# Outside every pin root: allowed links, idle, registered -- never touched.
outside_pr="$tmpdir/not-a-pin-root"
mkdir -p "$outside_pr"
mkproj proj "$outside_pr"

# Shapes that are NOT pins. odd-links is otherwise an idle project, so its other
# five links go and only gc/shell, whose target is not in the store, stays.
mkrepo "$pr/odd-links" yes
mkpins "$pr/odd-links"
rm "$pr/odd-links/.devenv/gc/shell"
ln -s /tmp/not-in-the-store "$pr/odd-links/.devenv/gc/shell"
age_tree "$pr/odd-links"
# A symlinked .devenv and a symlinked .devenv/gc: lstat() of the pin alone
# follows them and sees a symlink we own with a store target.
mkdir -p "$tmpdir/real-devenv/gc"
mkrepo "$pr/sym-devenv" yes
ln -s /nix/store/fixture-sym "$tmpdir/real-devenv/gc/shell"
ln -s "$tmpdir/real-devenv" "$pr/sym-devenv/.devenv"
gcroot_add "$pr/sym-devenv/.devenv/gc/shell"
age_tree "$pr/sym-devenv"
mkdir -p "$tmpdir/real-gc"
mkrepo "$pr/sym-gc" yes
mkdir -p "$pr/sym-gc/.devenv"
ln -s /nix/store/fixture-symgc "$tmpdir/real-gc/shell"
ln -s "$tmpdir/real-gc" "$pr/sym-gc/.devenv/gc"
gcroot_add "$pr/sym-gc/.devenv/gc/shell"
age_tree "$pr/sym-gc"
# A symlinked PROJECT dir: the pin sits in a real, idle project that is outside
# the pin roots, reached through a symlink that is inside them.
mkproj linked-target "$tmpdir/outside-real"
ln -s "$tmpdir/outside-real/linked-target" "$pr/link-proj"
touch -h -t "$old_stamp" "$pr/link-proj"        # idle, so only the symlink check can save it
gcroot_add "$pr/link-proj/.devenv/gc/shell"
# An unreadable subtree: the walk is incomplete, which is "cannot tell". (Not
# testable as root, which can read anything; said in the assertion.)
mkproj unreadable
mkdir -p "$pr/unreadable/locked"
echo x > "$pr/unreadable/locked/f"
age_tree "$pr/unreadable"
chmod 000 "$pr/unreadable/locked"
# devenv's own data dir: timestamped links that are not GC roots. Not a project.
mkdir -p "$pr/.local/share/devenv/gc"
ln -s /nix/store/fixture-data "$pr/.local/share/devenv/gc/20240101-0000-shell"
gcroot_add "$pr/.local/share/devenv/gc/20240101-0000-shell"
# A gcroots entry that points nowhere, and one that is not a devenv pin at all.
ln -s "$pr/gone-project/.devenv/gc/shell" "$gcroots/auto-dangling"
ln -s /nix/store/fixture-other "$gcroots/auto-foreign"

idle_dev_before="$(stat -c %y "$pr/idle-primary/.devenv")"
idle_gc_before="$(stat -c %y "$pr/idle-primary/.devenv/gc")"
sweep_roots="$pr"
pin_log="$tmpdir/pin.log"
run_sweep "$pin_log" VENV_SWEEP_PIN_ROOTS="$pr" VENV_SWEEP_GCROOTS_DIR="$gcroots" VENV_SWEEP_SESSION_DB="$pin_session_db"
chmod 755 "$pr/unreadable/locked" "$pr/main-lw-adminlock/.git/worktrees/lw-adminlock/locked"   # so the final rm -rf can clean up

assert_unpinned "$pr/idle-primary" "pins: an idle primary checkout is unpinned (all six devenv links)"
assert_symlink_intact "$pr/idle-primary/.devenv/profile" "pins: .devenv/profile is not an allowed pin and stays"
assert_symlink_intact "$pr/idle-primary/.devenv/state/x/.python-gcroot" "pins: a .python-gcroot link stays"
assert_symlink_intact "$pr/idle-primary/.devenv/gc/shell-x-link" "pins: gc/shell-<non-digits>-link is not an allowed pin and stays"
assert_symlink_intact "$gcroots/auto-1" "pins: the gcroots entry of an unpinned link is left for nix to drop"
assert_kept "$pr/idle-primary/src/app.txt" "pins: the project's own files are intact"
assert_log  'unpinned .*idle-primary: 6 links, idle [0-9.]+d \(rebuild: cd .*idle-primary && devenv shell\)' "pins: the unpin is logged with its rebuild hint" "$pin_log"
[ "$(stat -c %y "$pr/idle-primary/.devenv")" = "$idle_dev_before" ] \
  && [ "$(stat -c %y "$pr/idle-primary/.devenv/gc")" = "$idle_gc_before" ] \
  && pass "pins: unpinning puts .devenv and .devenv/gc mtimes back" \
  || fail "pins: unpinning puts .devenv and .devenv/gc mtimes back" "devenv: $idle_dev_before -> $(stat -c %y "$pr/idle-primary/.devenv")" "gc: $idle_gc_before -> $(stat -c %y "$pr/idle-primary/.devenv/gc")"

assert_unpinned "$(pw lw-idle)" "pins: an idle linked worktree with an idle admin gitdir is unpinned, even though its venv went the same night"
assert_gone "$(pw lw-idle)/.devenv/state/venv" "pins: ... and its venv is removed in the same run"
assert_pinned "$(pw lw-fresh-admin)" "pins: a linked worktree with a fresh admin gitdir stays pinned"
assert_log  'keep pins .*lw-fresh-admin \(git admin dir touched' "pins: the admin-gitdir keep says why" "$pin_log"
assert_pinned "$(pw lw-orphan)" "pins: a linked worktree whose admin gitdir is gone stays pinned"
assert_log  'keep pins .*lw-orphan \(admin gitdir missing' "pins: the missing-admin keep says why" "$pin_log"
assert_pinned "$(pw lw-ten)" "pins: a project idle 10 days (past the venv window, inside the pin window) stays pinned"
assert_gone "$(pw lw-ten)/.devenv/state/venv" "pins: ... while its venv, on the 3-day window, goes"
refute_log  'keep pins .*lw-ten' "pins: a project with no pin past the cutoff is kept silently" "$pin_log"

assert_pinned "$pr/nested-fresh" "pins: one fresh file nested deep keeps the project pinned"
assert_log  'keep pins .*nested-fresh \(touched' "pins: the nested-file keep says why" "$pin_log"
assert_pinned "$pr/shell-fresh" "pins: a fresh gc/shell link (shell entered) keeps the project pinned though the rest is old"
assert_log  'keep pins .*shell-fresh \(touched [0-9.]+d ago: \.devenv/gc/shell\)' "pins: the fresh-pin keep names the link" "$pin_log"

assert_pinned "$pr/live-cwd" "pins: a process with its cwd in the project keeps it pinned"
assert_log  'keep pins .*live-cwd \(live process inside' "pins: the cwd keep says why" "$pin_log"
assert_pinned "$pr/live-env" "pins: a process with DEVENV_ROOT = the project keeps it pinned"
assert_log  'keep pins .*live-env \(live process: environment' "pins: the DEVENV_ROOT keep says why" "$pin_log"
assert_pinned "$pr/live-session" "pins: a recent agent session owning the project keeps it pinned"
assert_log  'keep pins .*live-session \(recent agent session' "pins: the session keep says why" "$pin_log"

assert_pinned "$outside_pr/proj" "pins: a project outside the pin roots is untouched"
assert_symlink_intact "$tmpdir/outside-real/linked-target/.devenv/gc/shell" "pins: a project reached through a symlinked directory is untouched"
if [ "$(id -u)" = 0 ]; then
  pass "pins: an unreadable subtree keeps the project pinned (skipped: running as root can read it)"
  pass "pins: the incomplete-walk keep says why (skipped: running as root)"
  pass "pins: an unreadable admin gitdir keeps a linked worktree pinned (skipped: running as root)"
else
  assert_pinned "$pr/unreadable" "pins: an unreadable subtree keeps the project pinned"
  assert_log  'keep pins .*unreadable \(could not read the whole project' "pins: the incomplete-walk keep says why" "$pin_log"
  assert_pinned "$(pw lw-adminlock)" "pins: an unreadable admin gitdir keeps a linked worktree pinned"
fi
assert_symlink_intact "$pr/odd-links/.devenv/gc/shell" "pins: a link whose target is not under /nix/store is untouched"
assert_symlink_intact "$tmpdir/real-devenv/gc/shell" "pins: a symlinked .devenv is never followed out of the project"
assert_symlink_intact "$tmpdir/real-gc/shell" "pins: a symlinked .devenv/gc is never followed out of the project"
assert_symlink_intact "$pr/.local/share/devenv/gc/20240101-0000-shell" "pins: ~/.local/share/devenv is left entirely alone"
assert_symlink_intact "$gcroots/auto-foreign" "pins: a foreign gcroots entry is ignored"
refute_log  'Traceback|Error' "pins: dangling and foreign gcroots entries are ignored silently" "$pin_log"
assert_log  'devenv pin prune: unpinned [1-9][0-9]* links in [1-9][0-9]* projects, kept [1-9][0-9]* projects' "pins: the summary line counts links and projects" "$pin_log"

# --- scenario 9b: dry run, and the gcroots dir missing -----------------------
pr2="$tmpdir/pins-dry"
mkdir -p "$pr2"
mkproj dry-primary "$pr2"
sweep_roots="$pr2"
dry_pin_log="$tmpdir/dry-pin.log"
run_sweep "$dry_pin_log" VENV_SWEEP_DRY_RUN=1 VENV_SWEEP_PIN_ROOTS="$pr2" VENV_SWEEP_GCROOTS_DIR="$gcroots"
assert_pinned "$pr2/dry-primary" "pins: a dry run unlinks nothing"
assert_log  'would unpin .*dry-primary: 6 links' "pins: a dry run says what it would unpin" "$dry_pin_log"
assert_log  'devenv pin prune: would unpin 6 links in 1 projects, kept 0 projects' "pins: the dry-run summary" "$dry_pin_log"
refute_log  'unpinned ' "pins: a dry run never claims an unpin" "$dry_pin_log"

# The gcroots dir is unreadable (here: absent): phase 3 says so and does
# nothing, and phases 1 and 2 are unaffected.
pr3="$tmpdir/pins-nogc"
mkdir -p "$pr3"
mkrepo "$pr3/repo" yes
mkwt "$pr3/repo" nogc-wt
nogc_wt="$pr3/repo/.worktrees/nogc-wt"
echo a > "$nogc_wt/.devenv/shell-a.sh"; echo b > "$nogc_wt/.devenv/shell-b.sh"
mkpins "$nogc_wt"
age_tree "$nogc_wt"
touch -t 202401010000 "$nogc_wt/.devenv/shell-a.sh"; touch -t 202401020000 "$nogc_wt/.devenv/shell-b.sh"
sweep_roots="$pr3"
nogc_log="$tmpdir/nogc.log"
run_sweep "$nogc_log" VENV_SWEEP_PIN_ROOTS="$pr3" VENV_SWEEP_GCROOTS_DIR="$tmpdir/no-such-gcroots"
assert_log  'WARN: cannot read gcroots dir .*no-such-gcroots' "pins: an unreadable gcroots dir is reported" "$nogc_log"
refute_log  'devenv pin prune:' "pins: ... and phase 3 then does nothing" "$nogc_log"
assert_pinned "$nogc_wt" "pins: ... leaving every pin in place"
assert_gone "$nogc_wt/.devenv/state/venv" "pins: ... while phase 1 still removes the venv"
assert_gone "$nogc_wt/.devenv/shell-a.sh" "pins: ... and phase 2 still prunes the shell caches"

# --- scenario 9c: liveness is re-probed just before each unpin ---------------
#
# race-p-a is decided first; the hook (run with the project path just before
# each probe) starts a process in race-p-b while race-p-a is being handled.
pr4="$tmpdir/pins-race"
mkdir -p "$pr4"
mkproj race-p-a "$pr4"
mkproj race-p-b "$pr4"
mkproj race-p-c "$pr4"
pin_hook="$tmpdir/pin-hook.sh"
cat > "$pin_hook" <<HOOKEOF
#!$(command -v bash)
case "\$1" in
  */race-p-c)
    # devenv rewrote one pin between the idleness walk and the unlink.
    touch -h "$pr4/race-p-c/.devenv/gc/shell"
    ;;
  */race-p-a)
    ( cd "$pr4/race-p-b/src" && exec sleep 300 ) > /dev/null 2>&1 &
    echo \$! > "$tmpdir/race-pin.pid"
    for _ in \$(seq 1 50); do
      [ "\$(readlink /proc/\$!/cwd 2>/dev/null || true)" = "$pr4/race-p-b/src" ] && break
      sleep 0.1
    done
    ;;
esac
HOOKEOF
chmod +x "$pin_hook"
sweep_roots="$pr4"
race_pin_log="$tmpdir/race-pin.log"
run_sweep "$race_pin_log" VENV_SWEEP_PIN_ROOTS="$pr4" VENV_SWEEP_GCROOTS_DIR="$gcroots" VENV_SWEEP_PRE_REMOVE_HOOK="$pin_hook"
pids+=("$(cat "$tmpdir/race-pin.pid" 2>/dev/null || true)")
assert_unpinned "$pr4/race-p-a" "pins re-probe: the project decided first is unpinned"
assert_pinned "$pr4/race-p-b" "pins re-probe: a process that appears after the first decision keeps the next project pinned"
assert_symlink_intact "$pr4/race-p-c/.devenv/gc/shell" "pins re-probe: a link rewritten after the idleness walk is left pinned"
[ "$(pins_state "$pr4/race-p-c")" = mixed ] \
  && pass "pins re-probe: ... while the project's other, still-old links are unpinned" \
  || fail "pins re-probe: ... while the project's other, still-old links are unpinned" "state: $(pins_state "$pr4/race-p-c")"
assert_log  'unpinned .*race-p-c: 5 links' "pins re-probe: the log counts only the links actually unpinned" "$race_pin_log"

# NOT COVERED, deliberately: the os.path.ismount() / st_dev and st_uid guards.
# Creating a mount point or a foreign-owned tree needs privileges the build
# sandbox does not have, so those are reasoned, not tested. The same goes for
# phase 3's `pin owned by another uid` guard (chown needs root). Said out loud rather
# than left as an apparent oversight.

# --- tally -------------------------------------------------------------------

printf '\n%d passed, %d failed\n' "$passes" "$failures"
[ "$failures" -eq 0 ] || exit 1
echo "all venv-sweep tests passed"
