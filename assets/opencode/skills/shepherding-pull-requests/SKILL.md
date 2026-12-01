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

**Do not poll your own PR.** No `sleep` loop around `monitor-pr.py` or
`gh pr checks`, no `gh pr checks --watch` or `gh run watch`, no `swarm_schedule`
wake, no `agent-wait add --until` on it. A red CI, a reviewer's thread, a
conflict or a moved base wakes you. Polling pays for a watch that already
exists and spends the GitHub API quota every session shares.

## Workflow

Copy this checklist and work through it:

```
PR progress:
- [ ] 1. Pre-PR checks: rebase, commits and authors, adversarial review
- [ ] 2. Title and description
- [ ] 3. gh pr create
- [ ] 4. agent-wait add --pr <owner>/<repo>#<n> --watch
- [ ] 5. Arm auto-merge, if the human has allowed it here
- [ ] 6. One monitor-pr.py pass; act on anything it finds
- [ ] 7. Someone is on the hook; report the state; END THE TURN
```

### 1. Pre-PR checks

1. `git fetch origin <trunk> && git rebase origin/<trunk>`; on conflicts you
   cannot resolve, `git rebase --abort` and tell the user.
2. `git log origin/<trunk>..HEAD --format='%h %ae %s'`: only your commits
   (compare with `origin/<trunk>`, never local trunk), and no invented author
   email on them.
3. **Adversarial review of the diff, unasked:** dispatch
   `adversarial-reviewer-opus` (in goose: `delegate` with
   `source: "adversarial-reviewer"`) with the intent, the range
   `origin/<trunk>...HEAD`, and what is out of scope. Apply what holds up. If
   the reviewer is unavailable (including when `delegate` or `Task` is missing
   from your session) or returns nothing, stop and report the diff as
   unreviewed — never start another session to stand in for an in-session
   reviewer (e.g. via `opencode run`, `opencode-launch`, `honk launch`,
   `goose run`, or `swarm_launch`). Skip only for a diff that is all
   docs/locks/fixtures or under ~30 lines, and never when it touches
   `assets/opencode/**` or an `AGENTS.md`. Do not narrate the review to the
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

`gh pr create` with the title and body above.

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

### 6. One pass

```bash
python ~/.agents/skills/shepherding-pull-requests/monitor-pr.py <n>
```

Run it in the PR's worktree (it finds the PR from the branch) or pass the
number there. One evaluation, no sleeping (the default). Exit codes:

| Exit | Meaning | Do |
|---|---|---|
| 0 | Landable, or merged | Report it |
| 1 | Action needed: red CI, unresolved threads, or a reviewer to re-request | Do it (see "On a shepherd wake"), then one more pass |
| 2 | Error, or closed without merging | Tell the user; do not retry in a loop |
| 3 | Idle, CI green: waiting on a reviewer | Step 7 |
| 4 | Idle, CI still running | Step 7. Do not wait for it |

It also reports whether lgtm must approve the PR (`lgtm-bound`). Trust its
`auto` value over your reading of `lgtm.yml`:
[reference/lgtm-review-mechanics.md](reference/lgtm-review-mechanics.md).

### 7. Is anyone on the hook? Then end the turn

A PR can be green, fully answered, and pending on nobody, and then it never
moves again. Before stopping, one of these must be true: a human has a live
review request, lgtm will review it (lgtm-bound), auto-merge is armed and only
CI stands in its way, or the user knows it is theirs to merge.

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
| CI red again on a head it already woke you about (a re-run that failed) | **nobody**, for days |
| Green, threads clear, and approved or needing no approval (`landable`); or no movement for hours (`idle`) | the human, one chat line |
| Merged | you: a merge notice, your cue for any post-merge step |

Say which applies; never that a daemon will finish the work. Coverage (which
repos, which hosts), the wake budget, and how to check it is working:
[reference/shepherd.md](reference/shepherd.md).

## On a shepherd wake

1. Find the PR's worktree (often not this session's start directory; make one
   from the PR branch if it is gone; never work at a shared repo root). If the
   head has commits you do not recognise, stop and say so.
2. Run one `monitor-pr.py` pass. The payload is what a sweep saw; this is now.
3. Fix: real failures in your diff; re-run a flake rather than editing code
   (a re-run is not a push: if it fails again on the same commit, nobody is
   woken, so watch it with `--loop` below); if trunk itself is red, say so and
   stop. Put the payload's
   `X-Shepherd-Wake: <owner>/<repo>#<n>` trailer on each commit.
4. **Verify the push** (below) before citing it.
5. **Reply to every thread in the thread, then resolve it**, bot and human
   alike. Each gets accept, push back or escalate (`receiving-code-review`);
   one needing a human decision stays open and goes in your report.
   Mechanics: [reference/threads.md](reference/threads.md).
6. Re-request reviewers per the table below.
7. One more pass, then step 7 of the workflow: report and end the turn. Do not
   wait for the CI your push started: if it goes red, you will be woken.

## Verify the push

After any push you will cite, all three must agree:

```bash
git rev-parse HEAD
git fetch -q origin <branch> && git rev-parse origin/<branch>
gh pr view <n> --json headRefOid -q .headRefOid
```

If they differ, push explicitly (`git push origin HEAD:refs/heads/<branch>`)
without `-q` or `| tail`, and check again.

## The one allowed wait

After re-running a flaky check (see above), use it to see the re-run through.

Right after your own push, if your next step genuinely depends on that CI
result (a check you cannot run locally decides what you build next), first do
any work that does not depend on it. Then use `monitor-pr.py <n> --loop`: each
call polls up to 60 seconds (`--budget-seconds` up to 240), and you may call it
again only while that dependency still holds, until the head's 10-minute
allowance is spent. Then the script stops sleeping: end the turn, saying what
is paused on which result. After a new push, a red result wakes you; after a
re-run on the same commit it does not, so say in your report that a second
failure there will reach nobody and the human should look. A green result wakes
nobody unless it merges (auto-merge) and the merge notice arrives, so say that
paused work resumes when the human or a merge brings you back.

Never use it to see a green tick before reporting. The exception is the human
telling you, in this conversation, to stay until CI finishes: then `--loop` is
how, and at the cap you report CI as still running.

## Re-requesting review

After you push fixes or answer threads:

| Reviewer | Re-request? |
|---|---|
| Human whose latest review is `COMMENTED` or `CHANGES_REQUESTED` | **Yes.** Nothing else tells them you are ready |
| Anyone whose latest review is `APPROVED` | **No.** Approval survives pushes for inline-only fixes |
| A review bot (`user.type: "Bot"`) | **No**, and no trigger comment such as `/gemini review` |
| lgtm's dispatched reviewer | **Once**, unless you pushed and `reviewDecision` is `REVIEW_REQUIRED` (then it returns by itself) |

```bash
gh pr edit <n> --repo <owner>/<repo> --add-reviewer <login>
```

Use the exact login from the most recent non-bot review. When `monitor-pr.py`
says to re-request someone, it is right. The lgtm cases and their evidence:
[reference/lgtm-review-mechanics.md](reference/lgtm-review-mechanics.md).

## Red flags

| Thought | Reality |
|---|---|
| "CI takes 15 minutes; I'll keep the loop going until it's green" | A red CI wakes you. Report CI as running and end the turn |
| "The human wants it landed tonight, so I'll watch it through" | Landing is auto-merge's job where allowed, the human's otherwise. Watching lands nothing |
| "The wake says work it to a stopping point; a push with unseen CI isn't one" | Pushed, threads answered and resolved, reviewers re-requested is the stopping point |
| "Another `--loop`; I'd like to see it finish" | Only while your next step depends on it, and the script stops sleeping at 10 minutes per head |
| "A wake in 30 minutes, to be safe" | The shepherd is the safety net. No wakes for your own PR |
| "Green and answered; done" | Check someone is on the hook (step 7) |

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
