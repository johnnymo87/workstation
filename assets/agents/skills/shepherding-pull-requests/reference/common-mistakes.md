# Common mistakes while shepherding a PR

Each of these has happened. `SKILL.md` sections are cited by name.

## Waiting

- **Polling CI after opening the PR or after a wake's push.** `sleep 60` plus
  `gh pr view`/`gh pr checks`, `gh pr checks --watch`, `gh run watch`, or
  re-running checks until green. The shepherd already watches; a red CI wakes
  you. Each pass also spends GitHub API quota every session shares (devbox's
  REST quota hit 0/5000 on 2026-12-01 with agent polling a suspected consumer).
- **Scheduling a wake, or using `agent-wait add --until` improperly, on your
  own PR.** Same watch, paid twice — and `agent-wait` has no green-CI
  condition. For your own PR use `--watch` (never `--until merged`, `closed`,
  or `feedback`). The only `--until` allowed on your own PR is
  `--until approved`, registered at PR open alongside `--watch`, and only when
  your instructions explicitly require acting on approval (since `lgtm-shepherd`
  sends `landable` to the human rather than waking the agent). Use
  `--run <owner>/<repo>#<run_id>` (or one `--at` fallback where `--run` is
  unsupported) only when `gh run rerun` returns HTTP 403 on a
  still-running/cancelling run that has no pending always-run aggregate check
  to re-wake you via `lgtm-shepherd` (`SKILL.md`, "On a shepherd wake" step 3).
- **Polling another PR instead of registering `agent-wait`.** When your work
  waits on another PR merging or getting approved, register
  `agent-wait add --pr <owner>/<repo>#<n> --until merged` (`scheduling-wakes`)
  and end the turn.
- **Ending the turn silently, or saying a daemon will "finish" the PR.** The
  report says what is pending on whom and what will wake whom (`SKILL.md`, "What
  happens after you stop"). The shepherd either hands the work back to you or
  tells the human; it never does the work.

## Reviews and threads

- **Mistaking the bot review for the gating review.** On lgtm-bound repos the
  approval comes from lgtm's dispatched session, about ten minutes after CI goes
  green. See `lgtm-review-mechanics.md`.
- **Re-requesting a bot, or posting its trigger comment** (`/gemini review`,
  `@claude review`). Leave automated reviewers alone.
- **Re-requesting lgtm where it comes back by itself** (you pushed and
  `reviewDecision` is `REVIEW_REQUIRED`), **or not re-requesting it where it
  cannot** (`reviewDecision` empty or `CHANGES_REQUESTED`, or you replied
  without pushing). `org/frontend#208` sat green and answered for days on the
  second; check `reviewDecision` and re-request when tier 0b cannot see you.
- **Re-requesting after an APPROVED.** Approval survives pushes for inline-only
  fixes.
- **Re-requesting the wrong login.** lgtm's pool rotates but pins to the prior
  reviewer; use the login from the most recent non-bot review.
- **Reply without resolve, or a top-level comment answering an inline one.**
  See `threads.md`.
- **Answering the easy threads and dropping the hard one.** Every thread gets
  accept, push back or escalate (`receiving-code-review`).
- **Ending the turn on a PR nobody is pending on.** Green, every thread
  resolved, zero requested reviewers, no approval: a stalled PR that looks
  finished (`org/mono#1234`, 2026-09-02). See `SKILL.md`, "Is anyone on the
  hook?".

## State you did not check

- **Trusting a wake payload as current state.** It is what a sweep saw, possibly
  a while ago. Run one `gh pr view` (plus the threads query in `threads.md` when
  answering threads) before acting.
- **Trusting a command's output instead of the resulting state.**
  `git push -q ... | tail -3` once swallowed a failed push (#4179, 2026-08-09:
  the branch was checked out in another worktree, the commit landed on a
  detached HEAD, and `git push origin <branch>` had nothing to push). The reply
  round that followed would have cited a commit that was never on the remote.
  Compare `HEAD`, `origin/<branch>` and the PR's `headRefOid` before citing a
  commit (`SKILL.md`, "Verify the push"); if they disagree, push explicitly with
  `git push origin HEAD:refs/heads/<branch>`, without `-q` or `| tail`.

## Merging

- **Running `gh pr merge` without `--auto`.** An agent did on 2026-09-02 on a PR
  whose wake payload said "Do NOT merge"; branch protection refused it only
  because the PR was `BLOCKED`. A guardrail that holds by accident is not the
  instruction working.
- **Arming auto-merge as if it waited for reviews.** It waits only for what the
  base requires, so a review still on its way can be merged over, and on a PR
  that is already mergeable (`mergeStateStatus` `CLEAN`) `--auto` merges at
  once. See `SKILL.md`, "Merging".
- **Re-running a check again after a wake says the re-run failed.** A failure
  that survives a re-run is not a flake: push a fix, or tell the human. The
  shepherd re-wakes you on a same-commit failure only twice (lgtm-0q1b.54), and
  a re-wake can be spent on a sibling check failing late rather than on your
  re-run, so you cannot count on another wake for that commit.
