#!/usr/bin/env bash
# Regression tests for devbox's em-worktree-sweep (disk-cleanup's worktree
# sweep in strict mode). Run: bash users/dev/test-em-worktree-sweep.sh
#
# WHY THIS SUITE EXISTS. The sweep deletes worktrees of eternal-machinery
# unattended, where an uncommitted file or a screenshot exists nowhere else.
# It drives the SHIPPED script with real git removals in a fixture $HOME, so
# "kept" means the directory and its files are still there. Every keep case
# differs from the removed one ("merged") in the one thing its guard reads.
#
# test-disk-cleanup-worktrees.sh covers the same code with strict mode off.

set -o errexit -o nounset -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmpdir="$(mktemp -d)"
occupant=""
trap '[ -z "$occupant" ] || kill "$occupant" 2>/dev/null || true; rm -rf "$tmpdir"' EXIT

failures=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() {
  printf 'FAIL  %s\n' "$1"
  sed 's/^/      | /' "$tmpdir/out"
  failures=$((failures + 1))
}

sweep="$tmpdir/em-worktree-sweep"
if [ -n "${EM_WORKTREE_SWEEP_SRC:-}" ]; then
  src="$EM_WORKTREE_SWEEP_SRC"
else
  src="$(nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths \
    "git+file:$repo_root#homeConfigurations.dev.config.home.file.\".local/bin/em-worktree-sweep\".source")"
fi
# Only the PATH line goes, so the fake gh below is the one it finds.
[ "$(grep -c '^PATH=' "$src")" = 1 ] || { echo "FAIL: expected one PATH= line in $src"; exit 1; }
grep -v '^PATH=' "$src" >"$sweep"
chmod +x "$sweep"

# --- fixtures ----------------------------------------------------------------

export HOME="$tmpdir/home"
export GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME/projects" "$HOME/.local/bin"
git config --global user.email test@example.invalid
git config --global user.name test
git config --global init.defaultBranch main
git config --global advice.detachedHead false
origin="$tmpdir/origin.git"
git init -q --bare "$origin"
git init -q "$tmpdir/seed"
printf '_build/\ndeps/\ntarget/\nlog/\n.env\n*.png\n' >"$tmpdir/seed/.gitignore"
echo base >"$tmpdir/seed/README.md"
mkdir -p "$tmpdir/seed/native/tui" "$tmpdir/seed/apothecary/obs/priv/static"
echo c >"$tmpdir/seed/native/tui/Cargo.toml"
echo i >"$tmpdir/seed/apothecary/obs/priv/static/favicon.txt"
git -C "$tmpdir/seed" add -A
git -C "$tmpdir/seed" commit -qm base
git -C "$tmpdir/seed" push -q "$origin" main
git -C "$origin" symbolic-ref HEAD refs/heads/main

repo="$HOME/projects/eternal-machinery"
other="$HOME/projects/other"
git clone -q "$origin" "$repo"
git clone -q "$origin" "$other"

# The script derives the GitHub repo from `git remote get-url origin`; answer
# with a GitHub URL while fetches still go to the local bare repo.
mkdir -p "$tmpdir/bin" "$tmpdir/pr"
real_git="$(command -v git)"
cat >"$tmpdir/bin/git" <<EOF
#!$(command -v bash)
case "\$*" in *"remote get-url origin") echo git@github.com:example/eternal-machinery.git; exit 0 ;; esac
exec "$real_git" "\$@"
EOF
# gh pr list --head <branch>: the canned answer, else no PR.
cat >"$tmpdir/bin/gh" <<EOF
#!$(command -v bash)
[ "\$1 \$2" = "pr list" ] || { echo "fake gh: unexpected \$*" >&2; exit 2; }
prev=""; head=""
for a in "\$@"; do [ "\$prev" = --head ] && head="\$a"; prev="\$a"; done
if [ -f "$tmpdir/pr/\$head" ]; then cat "$tmpdir/pr/\$head"; else echo '[]'; fi
EOF
chmod +x "$tmpdir/bin/git" "$tmpdir/bin/gh"

wt() { printf '%s/.worktrees/%s' "$repo" "$1"; }
sha() { git -C "$(wt "$1")" rev-parse HEAD; }
pr() { # pr <branch> <state> [<state>...]: PRs of that branch, all at its HEAD
  local b="$1" n=1 out="" s; shift
  for s in "$@"; do
    out="$out${out:+,}{\"number\":$n,\"state\":\"$s\",\"headRefOid\":\"$(sha "$b")\"}"; n=$((n + 1))
  done
  echo "[$out]" >"$tmpdir/pr/$b"
}
mkwt() { # mkwt <name>: one commit on its own pushed branch, squash-merge shape
  git -C "$repo" worktree add -q -b "$1" "$(wt "$1")" origin/main
  echo "$1" >"$(wt "$1")/$1.txt"
  git -C "$(wt "$1")" add -A
  git -C "$(wt "$1")" commit -qm "$1"
  git -C "$(wt "$1")" push -q origin "$1" 2>/dev/null
}
age() { find "$(wt "$1")" -exec touch -h -d "${2:-20} days ago" {} +; }

merged_names="merged buildoutput oldmention siblingmention"
kept_names="open closed mergedopen ahead nopr dirty untracked log env png staticshots fresh mentioned claimed occupied"
for n in $merged_names $kept_names; do mkwt "$n"; done
for n in $merged_names ahead dirty untracked log env png staticshots fresh mentioned claimed occupied; do pr "$n" MERGED; done
pr open OPEN
pr closed CLOSED
pr mergedopen MERGED OPEN

mkdir -p "$(wt buildoutput)/_build/test/lib" "$(wt buildoutput)/deps/x" "$(wt buildoutput)/native/tui/target"
echo o >"$(wt buildoutput)/native/tui/target/bin"
echo o >"$(wt buildoutput)/_build/test/lib/a.beam"
echo o >"$(wt buildoutput)/deps/x/a.ex"
echo more >"$(wt ahead)/more.txt"
git -C "$(wt ahead)" add -A
git -C "$(wt ahead)" commit -qm "after the PR's head"
echo change >>"$(wt dirty)/README.md"
echo note >"$(wt untracked)/note.md"
mkdir "$(wt log)/log"; echo l >"$(wt log)/log/run.log"
echo k >"$(wt env)/.env"
echo p >"$(wt png)/shot.png"
# git prints a directory of only ignored files as one entry, "shots/".
mkdir -p "$(wt staticshots)/apothecary/obs/priv/static/shots"
echo p >"$(wt staticshots)/apothecary/obs/priv/static/shots/a.png"

# Never a branch of its own with a PR, but its commit is in main: a real merge.
git -C "$repo" worktree add -q -b inmain "$(wt inmain)" origin/main
git -C "$repo" worktree add -q -b notbegun "$(wt notbegun)" origin/main
# An old commit, no PR, no remote branch: cloudbox's abandoned rule takes it.
git -C "$repo" worktree add -q -b abandoned "$(wt abandoned)" origin/main
echo a >"$(wt abandoned)/a.txt"
git -C "$(wt abandoned)" add -A
GIT_AUTHOR_DATE='2000-01-01T00:00:00Z' GIT_COMMITTER_DATE='2000-01-01T00:00:00Z' \
  git -C "$(wt abandoned)" commit -qm old
# A review checkout named after a merged PR, detached: the lgtm name rule.
git -C "$repo" worktree add -q --detach "$(wt pr-7)" merged
echo x >"$(wt pr-7)/x.txt"; git -C "$(wt pr-7)" add -A; git -C "$(wt pr-7)" commit -qm x

# Things in .worktrees that are not worktrees.
mkdir "$(wt notes)"; echo n >"$(wt notes)/n.md"
mkdir "$tmpdir/target"; echo t >"$tmpdir/target/t"
ln -s "$tmpdir/target" "$(wt linkdir)"
# A symlink to a removable worktree's path must not count as one either.
ln -s "$(wt merged)" "$(wt linkwt)"

# The same shape in another repo.
git -C "$other" worktree add -q -b merged "$other/.worktrees/merged" origin/main
find "$other/.worktrees/merged" -exec touch -d '20 days ago' {} +

mkdir "$(wt occupied)/_build"
for n in $merged_names $kept_names inmain abandoned pr-7 notes; do [ "$n" = fresh ] || age "$n"; done
age notbegun 6

( cd "$(wt occupied)/_build" && exec sleep 600 ) &
occupant=$!
for _ in $(seq 1 50); do
  [ "$(readlink "/proc/$occupant/cwd" 2>/dev/null)" = "$(realpath "$(wt occupied)")/_build" ] && break
  sleep 0.1
done

mkdir -p "$HOME/.local/state/path-claims" "$HOME/.local/share/goose/sessions"
printf '{"path":"%s","expires_at":%s,"owner":"t"}' "$(realpath "$(wt claimed)")" "$(($(date +%s) + 3600))" \
  >"$HOME/.local/state/path-claims/c.json"
db="$HOME/.local/share/goose/sessions/sessions.db"
# One session in the main checkout, as eternal-machinery's workers sit.
python3 - "$db" "$repo" <<'PY'
import json, sqlite3, sys, time
now = time.time()
con = sqlite3.connect(sys.argv[1])
con.execute("create table sessions (id text, working_dir text, updated_at text)")
con.execute("create table messages (id integer primary key, session_id text, role text, "
            "content_json text, created_timestamp integer)")
con.execute("insert into sessions values ('g1', ?, ?)",
            (sys.argv[2], time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(now))))
for role, days, text in (
        ("assistant", 2, "cd .worktrees/mentioned && mix test"),
        ("assistant", 4, "cd .worktrees/oldmention && mix test"),
        ("assistant", 1, "cd .worktrees/siblingmention-2"),
        ("user", 0, "tool output: .worktrees/merged")):
    con.execute("insert into messages (session_id, role, content_json, created_timestamp) values ('g1', ?, ?, ?)",
                (role, json.dumps([{"text": text}]), int(now - days * 86400)))
con.commit()
PY

run_sweep() { # run_sweep [VAR=value...]
  local rc=0
  env PATH="$tmpdir/bin:$PATH" "$@" bash "$sweep" >"$tmpdir/out" 2>&1 || rc=$?
  [ "$rc" = 0 ] || fail "the sweep exits 0 ($*)"
}
kept() { # kept <name> <file inside> <why the log must give> <message>
  if [ -e "$(wt "$1")/$2" ] && grep -F "eternal-machinery/$1" "$tmpdir/out" | grep -qF -- "$3"; then pass "$4"; else fail "$4"; fi
}
removed() { if [ -e "$(wt "$1")" ]; then fail "$2"; else pass "$2"; fi; }

# --- 1. nothing goes when a probe cannot answer, or in a rehearsal -------------

mv "$db" "$db.real"; echo garbage >"$db"
run_sweep
[ -e "$(wt merged)/merged.txt" ] && ! grep -q 'Removing' "$tmpdir/out" \
  && pass "an unreadable session database keeps everything" || fail "an unreadable session database keeps everything"
rm "$db"
run_sweep
[ -e "$(wt merged)/merged.txt" ] && ! grep -q 'Removing' "$tmpdir/out" && grep -q 'no session database' "$tmpdir/out" \
  && pass "a missing session database keeps everything" || fail "a missing session database keeps everything"
mv "$db.real" "$db"

mv "$tmpdir/pr" "$tmpdir/pr.away"; mv "$tmpdir/bin/gh" "$tmpdir/bin/gh.real"
printf '#!%s\nexit 4\n' "$(command -v bash)" >"$tmpdir/bin/gh"; chmod +x "$tmpdir/bin/gh"
run_sweep EM_WORKTREE_SWEEP_DRY_RUN=1
! grep -q 'WOULD remove PR' "$tmpdir/out" && grep -q 'could not ask GitHub about branch merged' "$tmpdir/out" \
  && pass "GitHub not answering keeps the worktrees and says so" || fail "GitHub not answering keeps the worktrees and says so"
mv "$tmpdir/pr.away" "$tmpdir/pr"; mv "$tmpdir/bin/gh.real" "$tmpdir/bin/gh"

before="$(git -C "$repo" worktree list)"
run_sweep EM_WORKTREE_SWEEP_DRY_RUN=1
[ "$(git -C "$repo" worktree list)" = "$before" ] && [ -e "$(wt merged)/merged.txt" ] \
  && pass "a rehearsal removes nothing" || fail "a rehearsal removes nothing"
would="$(grep -o 'WOULD remove .*' "$tmpdir/out" | sed 's/.*eternal-machinery\///' | sort | tr '\n' ' ')"

# --- 2. the real run ----------------------------------------------------------

run_sweep
# shellcheck disable=SC2086
[ "$would" = "$(printf '%s\n' $merged_names inmain | sort | tr '\n' ' ')" ] \
  && pass "a rehearsal names exactly what the real run removes" || fail "a rehearsal names exactly what the real run removes (it said: $would)"

removed merged "a squash-merged, idle worktree goes, a session's tool output naming it or not"
removed buildoutput "ignored build output does not keep a merged worktree"
removed oldmention "a worktree last named by a session 4 days ago goes"
removed siblingmention "a session naming <name>-2 does not keep <name>"
removed inmain "a worktree whose HEAD is in main goes after 14 days"
git -C "$repo" rev-parse -q --verify refs/heads/merged >/dev/null \
  && pass "the local branch stays" || fail "the local branch stays"

kept open open.txt "no merged PR" "an open PR keeps its worktree"
kept closed closed.txt "never merged" "a PR closed without a merge keeps its worktree"
kept mergedopen mergedopen.txt "no merged PR" "a second, open PR of the branch keeps its worktree"
kept ahead more.txt "no merged PR" "a commit past the merged PR keeps its worktree"
kept nopr nopr.txt "no merged PR" "a branch without a PR keeps its worktree"
kept dirty README.md "uncommitted or untracked" "a changed file keeps the worktree, 20 days old or not"
kept untracked note.md "uncommitted or untracked" "an untracked file keeps the worktree"
kept log log/run.log "not build output (log/" "an ignored log/ keeps the worktree"
kept env .env "not build output (.env" "an ignored .env keeps the worktree"
kept png shot.png "not build output (shot.png" "an ignored screenshot keeps the worktree"
kept staticshots apothecary/obs/priv/static/shots/a.png "not build output (apothecary/obs/priv/static/shots/" "a directory of screenshots under priv/static keeps the worktree"
kept notbegun README.md "no commit of its own yet" "a worktree without a commit yet stays, idle 6 days"
kept fresh fresh.txt "touched within 2d" "a worktree touched today stays"
kept mentioned mentioned.txt "a live process or session" "a worktree a session in the main checkout works in by path stays"
kept claimed claimed.txt "a live process or session" "a worktree with a live path claim stays"
kept occupied occupied.txt "a live process or session" "a worktree with a process inside stays"
kept abandoned a.txt "no merged PR" "the abandoned rule is off"
kept pr-7 x.txt "no merged PR" "the pr-<N> name rule is off"
kept notes n.md "not a git worktree" "a plain directory stays"
kept linkdir t "not a git worktree" "a symlinked directory stays"
[ -L "$(wt linkwt)" ] && pass "a symlink to a worktree is left alone" || fail "a symlink to a worktree is left alone"
[ -e "$other/.worktrees/merged/README.md" ] && ! grep -q 'other/' "$tmpdir/out" \
  && pass "no other repo is looked at" || fail "no other repo is looked at"

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all em-worktree-sweep tests passed"
