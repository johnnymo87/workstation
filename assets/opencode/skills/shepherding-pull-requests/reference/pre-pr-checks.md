# Pre-PR checks, in detail

Run all three before `gh pr create`. `<trunk>` is the base branch.

## Contents

- 1. Rebase onto the base
- 2. Verify commits, diff and authors (stowaways, invented identities)
- 3. Adversarial review of the diff: when, which reviewer, what to send, what to do with it

## 1. Rebase onto the base

```bash
git fetch origin <trunk>
git rebase origin/<trunk>
```

If it succeeds, force-push the rebased branch (`--force-with-lease`). If it
conflicts and you cannot resolve it with confidence, `git rebase --abort` and
tell the user.

## 2. Verify commits, diff and authors

```bash
git log origin/<trunk>..HEAD --oneline
git diff origin/<trunk>...HEAD --stat
```

Are these the commits and files you expect? Unrelated commits, unexpected
files, a merge from another branch: fix them (drop, squash, amend).

**Compare against `origin/<trunk>`, never local `<trunk>`.** A local trunk can
be ahead of origin (unpushed commits from earlier sessions, a worktree's parent
drifting), and `git log main..HEAD` then hides those stowaways. The rebase in
step 1 does not strip them either, because `origin/<trunk>` is already an
ancestor. If the log shows more commits than you authored:

```bash
git rebase --onto origin/<trunk> <local-trunk> <your-branch>
```

**Check the author of every commit.** GitHub attributes by author email, and an
invented one (`dev@localhost`, `someone@github.com`) strips the human's
authorship off their work, permanently once trunk is public.

```bash
git log origin/<trunk>..HEAD --format='%h %ae'
```

Every address should be one configured in a file
(`git config --show-scope --get-all user.email`, ignoring scope `command`) or a
real person's. An unexpected one is one of two things:

- **An invented address on your own work** (from `-c user.email=` or
  `GIT_AUTHOR_EMAIL`): fix it with `git commit --amend --reset-author` (or a
  rebase with `--exec 'git commit --amend --reset-author --no-edit'`), and stop
  passing the flag.
- **A colleague's address** (you cherry-picked, amended or stacked on their
  commit, or credited them with `--author=`): **leave it.** `--reset-author`
  there steals their authorship.

Cloudbox's pre-commit hook refuses the first kind; devbox and macOS have no
hook, so this check is what covers them.

## 3. Adversarial review of the diff

Dispatch `adversarial-reviewer-opus` on the diff before `gh pr create`, by
default and unasked. "The change looks straightforward" is not a reason to
skip: that judgement is what the review checks.

**Which reviewer.** The `-opus` twin, on every host. `-astra` (gpt-6-astra,
devbox and cloudbox) and `-fable` (claude-fable-5-2) are opt-in: only when the
user asked for that model.

**If it is unavailable, stop and report** that the diff is unreviewed, and let
the user decide. No silent fallback — including when `delegate` or `Task` is
missing from your session's tools: never start another session to stand in for
an in-session reviewer (e.g. via `opencode run`, `opencode-launch`,
`honk launch`, `goose run`, or `swarm_launch`). If the user asked for astra and
it fails, falling back to opus is fine; say so in one clause (unless they asked
for both twins: then report it, since two opus reviews are not a second
opinion).

**An empty result is never a review.** The `subagent-failure` plugin refuses an
`-astra` dispatch when `astra-probe` says DOWN and rewrites a child that died on
an API error into a `state="error"` `<task_error>` naming the twin to use.
Truncated text in it is not a review. A bare empty result means no usable
review was obtained, cause unknown: the step has not happened.

When astra was asked for, run `astra-probe` first (0 UP, 1 DOWN with cause and
reset times, 2 UNKNOWN). DOWN is authoritative; UP means "nothing known to be
blocking", not a guarantee; UNKNOWN means go look. `curl localhost:2455/health`
is not a substitute: it says ok while every account is rate-limited.

**When to skip.** Decide mechanically:

```bash
git diff --numstat origin/<trunk>...HEAD
```

Skip only if every changed path is `*.md`, `*.lock`, `flake.lock`,
`package-lock.json` or a snapshot/fixture, **or** the diff totals under ~30
changed lines. **Never skip on those grounds when the diff touches
`assets/opencode/**` or any `AGENTS.md`**: prose that changes how agents behave
is a behavior change with a `.md` extension. Two non-reasons: "big but
mechanical", and "it was reviewed at plan time" (the diff review checks the
drift between the approved design and the code; dispatch anyway and ask for a
drift check).

**What to send.** The intent (bead, ticket, plan file or draft PR body), the
diff range (`origin/<trunk>...HEAD`) and repo path, where any plan-time review
is, and what is out of scope (style, naming, test structure, spec conformance).

**What to do with findings.** Fix, or decide not to and know why. **Do not
narrate the review to the user** or in the PR description: fixes land in
commits. The exception comes from "Reporting to Humans" in `AGENTS.md`: a
finding you declined is reportable when the route you chose instead is one the
user would have vetoed.
