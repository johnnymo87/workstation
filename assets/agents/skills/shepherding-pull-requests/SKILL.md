---
name: shepherding-pull-requests
description: Takes a pull request you author from pre-PR checks to merge -- rebase and commit checks, the adversarial diff review, title and description, recording ownership for lgtm-shepherd, auto-merge, replying to and resolving review threads, and re-requesting reviewers. Use when you are about to run `gh pr create`, immediately after it returns, when a shepherd wake arrives about your PR (failing CI, threads waiting on a reply, merge conflicts, a moved base), when you are tempted to watch CI or schedule a wake for your own PR, and before you report a PR as done.
---

# Shepherding Pull Requests

A PR you open is yours until it merges. You hold it by being **wakeable**, not
by watching it: `lgtm-shepherd` sweeps open PRs every few minutes and wakes the
session that opened one when it needs work. So the job is to open the PR well,
leave it in a state where someone is on the hook, end the turn, and do the work
each wake brings.

**Do not poll your own PR.** No `sleep` loop around `gh pr view`, `gh pr checks`,
or `gh run view`, no `gh pr checks --watch` or `gh run watch`, and no
`swarm_schedule` wake. For `agent-wait`, use `--watch` (never `--until merged`,
`closed`, or `feedback`; the only `--until` allowed on your own PR is
`--until approved`, and only when your instructions explicitly require acting
on approval; `--run <owner>/<repo>#<run_id>` — or one `--at` fallback where
`--run` is unsupported — is allowed only when `gh run rerun` returns 403 on a
still-running/cancelling run with no pending aggregate check, see below). A red
already wakes you. Polling pays for a watch that already exists and spends the
GitHub API quota every session shares.

## Workflow

Copy this checklist and work through it:

```
PR progress:
- [ ] 1. Pre-PR checks: rebase, commits and authors, adversarial review
- [ ] 2. Title and description
- [ ] 3. gh pr create
- [ ] 4. agent-wait add --pr <owner>/<repo>#<n> --watch
- [ ] 5. Arm auto-merge, if the human has allowed it here
- [ ] 6. Someone is on the hook; report the state; END THE TURN
```

### 1. Pre-PR checks

1. `git fetch origin <trunk> && git rebase origin/<trunk>`; on conflicts you
   cannot resolve, `git rebase --abort` and tell the user.
2. `git log origin/<trunk>..HEAD --format='%h %ae %s'`: only your commits
   (compare with `origin/<trunk>`, never local trunk), and no invented author
   email on them.
3. **Adversarial review of the diff, unasked:** dispatch
   `adversarial-reviewer` (`delegate` with
   `source: "adversarial-reviewer"`) with the intent, the range
   `origin/<trunk>...HEAD`, and what is out of scope. Apply what holds up. If
   the reviewer is unavailable (including when `delegate` is missing
   from your session) or returns nothing, stop and report the diff as
   unreviewed — never start another session to stand in for an in-session
   reviewer (e.g. via `honk launch`,
   `goose run`, or `swarm_launch`). Skip only for a diff that is all
   docs/locks/fixtures or under ~30 lines, and never when it touches
   `assets/agents/**` or an `AGENTS.md`. Do not narrate the review to the
   user.

Details, including the skip rule and the opt-in twins:
[reference/pre-pr-checks.md](reference/pre-pr-checks.md).

### 2. Title and description

Title: `[PROJ-1234] Imperative sentence case`, or `[NO-JIRA] ...`.

```markdown
#### Description

What changed and why, in plain language, for a TPM. Bullets preferred.

#### Stakeholders

@ people who need to know. Omit if obvious.

#### References

- https://$ATLASSIAN_SITE/browse/PROJ-1234 (plus Slack threads, pages, related PRs)
```

### 3. Open it

`gh pr create` with the title and body above, passing the body via a
single-quoted heredoc (`--body-file - <<'EOF'`) so backticks and `$` never
expand:

```bash
gh pr create --title '<title>' --body-file - <<'EOF'
<body>
EOF
```

### 4. Record that the PR is yours

```bash
agent-wait add --pr <owner>/<repo>#<n> --watch
```

The shepherd reads this to decide which session its wakes go to. Run it on
every host (devbox and the Mac relay it to cloudbox). Run it only for a PR you
opened or were asked to take over: it takes the PR's wakes from any other
owner. Exit codes and hand-offs: [reference/shepherd.md](reference/shepherd.md).

### 5. Merging

Never `gh pr merge` without `--auto`. Arm auto-merge only where the human has
said so, for this PR or as a standing rule for the repo or org. `--auto` waits
for what the base branch requires and nothing else; it does not wait for a
review you are expecting. So arm only when CI is all that is left:

- **No review is still coming:** none requested, not lgtm-bound, and any review
  bot that reviews this repo has already posted on this PR. To see whether one
  does:
  ```bash
  gh pr list --repo <owner>/<repo> --state merged -L 5 --json number,reviews \
    -q '.[] | {number, reviewers: [.reviews[].author.login] | unique}'
  ```
- **Or the reviews are in:** every thread resolved and any approval the PR needs
  given, typically at the end of a wake.

Right before arming, read `gh pr view <n> --json mergeStateStatus` (`UNKNOWN`
means GitHub has not computed it yet: read again). `BLOCKED` means GitHub is
holding the merge (required checks or approvals) and `--auto` arms. A
mergeable state (`CLEAN`, `UNSTABLE`, `HAS_HOOKS`) means `--auto` merges now
(or joins the merge queue): arm then only if CI is green and you would hand the
PR over as ready. Under the human's allowance that immediate merge is the one
they allowed, even on a wake whose payload says "Do NOT merge"; that line is
written for PRs nobody allowed. Without the allowance, it stands. If nothing brings you back to arm it, the human
gets the `landable` line and the merge is theirs.

```bash
gh repo view <owner>/<repo> --json squashMergeAllowed,mergeCommitAllowed,rebaseMergeAllowed
gh pr merge <n> --repo <owner>/<repo> --auto --squash   # or the method the repo allows
gh pr view <n> --repo <owner>/<repo> --json autoMergeRequest,state
```

Where you may not arm it, leave merging to the human and say it is theirs.

### 6. Is anyone on the hook? Then end the turn

A PR can be green, fully answered, and pending on nobody, and then it never
moves again. Before stopping, one of these must be true: a human has a live
review request, lgtm will review it (`reference/lgtm-review-mechanics.md`),
auto-merge is armed and only CI stands in its way, or the user knows it is
theirs to merge.

A **draft** gets no shepherd wakes and no lines to the human. Mark it ready
(`gh pr ready <n>`), or say in your report that nothing watches it.

```bash
gh pr view <n> --json reviewRequests,reviewDecision,autoMergeRequest \
  -q '{req:[.reviewRequests[].login], d:.reviewDecision, auto:(.autoMergeRequest!=null)}'
```

If none holds, request the reviewer the user named, or say plainly that nobody
is gating the PR.

Then **report the state in plain text and end the turn**: CI as of now, threads,
who is pending, whether auto-merge is armed, and what happens next (below).

## What happens after you stop

| Event | Who hears |
|---|---|
| CI red on a new head, a thread waiting on your reply, a merge conflict, a moved base | **you**: a wake in this session, with what the sweep saw, usually 10-20 minutes after the event |
| CI red again on a head it already woke you about (a re-run that failed) | **you** again, up to twice more per head; after that, **nobody** for 3 days |
| Green, threads clear, and approved or needing no approval (`landable`); or no movement for hours (`idle`) | the human, one chat line (never wakes an agent) |
| Merged | you: a merge notice, your cue for any post-merge step |

Approval (`landable`) goes to the human, not to this session. If your task
instructions explicitly require you to act once approval arrives (for example,
self-enqueueing a PR after lgtm approves where you cannot arm `--auto` ahead of
approval), register `agent-wait add --pr <owner>/<repo>#<n> --until approved --note "..."`
right after `gh pr create`, alongside `--watch`. (`--until approved` only fires
on approvals submitted *after* registration; if the PR is already approved, act
now instead.)

Say which applies; never that a daemon will finish the work. Coverage (which
repos, which hosts), the wake budget, and how to check it is working:
[reference/shepherd.md](reference/shepherd.md).

## On a shepherd wake

1. Find the PR's worktree (often not this session's start directory; make one
   from the PR branch if it is gone; never work at a shared repo root). If the
   head has commits you do not recognise, stop and say so.
2. **Check what is true now:** start from the wake payload and run a single
   one-shot `gh pr view` to confirm the wake's state (plus the
   unresolved-threads query in [reference/threads.md](reference/threads.md)
   when threads need replies):
   ```bash
   gh pr view <n> --repo <owner>/<repo> \
     --json state,isDraft,headRefOid,mergeStateStatus,reviewDecision,reviewRequests,statusCheckRollup
   ```
   The payload is what a sweep saw; this confirms live state. If the PR is
   already merged, closed, or superseded, report it and stop.
3. Fix: real failures in your diff; a flake, re-run once rather than editing
   code, and end the turn. If a later wake says the re-run failed again on
   this commit, treat the failure as real: push a fix or tell the human (the
   shepherd stops at three wakes per commit, so a further re-run could fail
   unseen for 3 days). If trunk itself is red, say so and stop. Put the payload's
   `X-Shepherd-Wake: <owner>/<repo>#<n>` trailer on each commit.
   - **If `gh run rerun` returns HTTP 403 because the workflow run is still
     running/cancelling:** GitHub refuses re-runs until all sibling jobs in that
     run finish. Do **not** sleep-poll, retry `gh run rerun` in the same turn,
     or push an empty commit. Instead, check whether the workflow has a pending
     always-run aggregate check (e.g. `CI Passed`) that will complete as
     `FAILURE` when the run ends:
     - **If yes:** end the turn with **no** `swarm_schedule` wake — when that
       aggregate check fails at run completion, `lgtm-shepherd` sees a new
       failing check on the same head and re-wakes you (within its 2 re-wakes
       per head budget).
     - **If no** (only `CANCELLED` or passing sibling jobs remain, so no new
       failing check will trigger `lgtm-shepherd`): register a run-completion
       wait and end the turn:
       ```bash
       agent-wait add --run <owner>/<repo>#<run_id> --deadline +3h --deadline-wakes \
         --note "PR <owner>/<repo>#<n>, head <sha>: if the PR is open and still on that head and the run's conclusion is not success, run once: gh run rerun <run_id> --repo <owner>/<repo> --failed. Otherwise do nothing. If the deadline passed, report the stuck run to the human."
       ```
       `--run` also accepts a GitHub Actions run URL, fires once on any
       completion (including success or a cancel caused by a newer push, so keep
       the note's PR/head/conclusion conditions), and rejects `--until` and
       `--keep`. Exit 1 has several causes — read stderr:
       - *"already completed"*: apply the note's conditions now (only re-run if
         the PR is open, still on `<sha>`, and conclusion is not success).
       - *"unrecognized arguments: --run"* (stale devbox/macOS checkout):
         register one timed fallback (`agent-wait add --at "$(date -u -d '+5 min' +%Y-%m-%dT%H:%M:%SZ)" --note '<same note>'`,
         or `swarm_schedule` if `agent-wait` itself predates the relay) and
         report that the checkout needs `git pull --ff-only`.
       - *Exit 6* (relayed timeout): do not re-run the add (`scheduling-wakes`).
       - *Any other failure*: report it to the human.
       On the wake, apply the note's conditions and run `gh run rerun` at most
       once; if it still returns 403 or the deadline passed, report it to the
       human instead of registering another wait.
4. **Verify the push** (below) before citing it.
5. **Reply to every thread in the thread, then resolve it**, bot and human
   alike. Each gets accept, push back or escalate (`receiving-code-review`);
   one needing a human decision stays open and goes in your report.
   Mechanics: [reference/threads.md](reference/threads.md).
6. Re-request reviewers per the table below.
7. Step 6 of the workflow: confirm someone is on the hook (and arm auto-merge
   if allowed and reviews are now in), report the state, and **end the turn**.
   Do not wait for the CI your push started: if it goes red, you will be woken.

## Verify the push

After any push you will cite, all three must agree:

```bash
git rev-parse HEAD
git fetch -q origin <branch> && git rev-parse origin/<branch>
gh pr view <n> --json headRefOid -q .headRefOid
```

If they differ, push explicitly (`git push origin HEAD:refs/heads/<branch>`)
without `-q` or `| tail`, and check again.

## Waiting on CI or another PR

- **Waiting on CI on your own PR:** Do not wait in-turn (`sleep`, `gh pr checks --watch`,
  `gh run watch`, repeated `gh pr view`), do not schedule a `swarm_schedule`
  wake, and do not register `agent-wait` for green CI (it has no green-CI
  condition; `--run` is only for waiting on a still-running/cancelling run with
  no pending aggregate check to finish before `gh run rerun`, above). Even if
  your next step depends on that CI result, do any independent work first, then
  **end the turn** and report plainly what is paused on which check: a red
  result wakes you, and a merge notice arrives if auto-merge lands it, while
  green CI alone wakes nobody.
- **Unrelated turns while your PR is pending:** Do not call `gh` on your PR
  "while you're awake" when a turn is about something else, and do not use
  `gh pr view`/`gh pr diff` for facts local `git` already knows (branch, `HEAD`,
  changed files). The shepherd is watching the PR; every extra `gh` call spends
  the shared GitHub API quota.
- **Waiting on another PR:** Do not poll it. Register it with `agent-wait` and
  end the turn:
  ```bash
  agent-wait add --pr <owner>/<repo>#<n> --until merged --note "<self-contained next step>"
  ```
  `--until` accepts `merged` (default), `closed`, `approved`, or `feedback`
  (see `scheduling-wakes`). Exception: if your own PR is stacked directly on
  that PR as its base branch, `lgtm-shepherd`'s `base_merged` wake already
  covers it.

## Re-requesting review

After you push fixes or answer threads:

| Reviewer | Re-request? |
|---|---|
| Human whose latest review is `COMMENTED` or `CHANGES_REQUESTED` | **Yes.** Nothing else tells them you are ready |
| Anyone whose latest review is `APPROVED` | **No.** Approval survives pushes for inline-only fixes |
| A review bot (`user.type: "Bot"`) | **No**, and no trigger comment such as `/gemini review` |
| lgtm's dispatched reviewer | **Once**, unless you pushed and `reviewDecision` is `REVIEW_REQUIRED` (then it returns by itself) |

```bash
gh api repos/<owner>/<repo>/pulls/<n>/reviews \
  --jq '.[] | {login: .user.login, type: .user.type, state, commit_id, submitted_at}'
gh pr edit <n> --repo <owner>/<repo> --add-reviewer <login>
```

Use the exact login from the most recent non-bot review (`type == "User"`, not
`"Bot"` — `gh pr view --json reviews` omits `user.type` and drops `[bot]`, so
use the REST endpoint above to distinguish bots from humans and check
`commit_id` against current HEAD). The lgtm cases and their evidence:
[reference/lgtm-review-mechanics.md](reference/lgtm-review-mechanics.md).

## Red flags

| Thought | Reality |
|---|---|
| "CI takes 15 minutes; I'll keep polling until it's green" | A red CI wakes you. Report CI as running and end the turn |
| "My next step depends on CI passing; I'll watch it for a few minutes" | Do not poll or wait in-turn. Report what is paused on CI and end the turn; red CI wakes you, green CI does not |
| "The human wants it landed tonight, so I'll watch it through" | Landing is auto-merge's job where allowed, the human's otherwise. Watching lands nothing |
| "The wake says work it to a stopping point; a push with unseen CI isn't one" | Pushed, threads answered and resolved, reviewers re-requested is the stopping point |
| "I'll wait on colleague PR #N in a short loop" | Register `agent-wait add --pr <owner>/<repo>#N --until merged` and end the turn |
| "lgtm-shepherd will wake me once lgtm approves so I can enqueue" | `landable` goes to the human, not to you. Use `agent-wait add --pr <owner>/<repo>#N --until approved` if your instructions require acting on approval |
| "A wake in 30 minutes, to be safe" | The shepherd is the safety net. No `swarm_schedule` wakes for your own PR |
| "`gh run rerun` returned 403 because the run is still running/cancelling; I'll sleep 30s and retry" | No sleep loop and no in-turn retry. If an always-run aggregate check (e.g. `CI Passed`) is pending, end the turn and let `lgtm-shepherd` re-wake you when it fails; otherwise register `agent-wait add --run <owner>/<repo>#<run_id> --note "if conclusion != success, ..."` and end the turn |
| "I'm awake for another question; I'll run `gh pr view` to check my PR or its branch/files" | Use local `git` for branch/diff/files and leave your pending PR to the shepherd; zero `gh` calls on unrelated turns |
| "I'll leave thread resolution to the reviewer" | Reply in-thread and resolve every thread yourself (only human-decision escalations stay open) |
| "Green and answered; done" | Check someone is on the hook (step 6) |

Waiting on something **outside** your PR (another PR merging that yours is not
stacked on, a Slack reply, a date) is yours to register: `scheduling-wakes`.

More failure modes, with the incidents behind them:
[reference/common-mistakes.md](reference/common-mistakes.md). Why agents no
longer poll or self-wake:
[reference/retired-wake-scheduling.md](reference/retired-wake-scheduling.md).

## After merge

On a repo that deploys, merged is not live. When the user cares that it
deploys, hand off to `monitoring-deployments`: one pass, and where lgtm watches
the rollout, its wake brings you back, so no loop there either. Any other post-merge step is in
the repo's `AGENTS.md` or skills, or in your instructions.
