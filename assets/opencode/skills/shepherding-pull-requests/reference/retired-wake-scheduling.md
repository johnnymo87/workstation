# Retired: agents watching their own PRs

Three mechanisms are gone. None is pending redesign. Do not rebuild any of them
from this description; it is kept so the reasoning is not re-derived from
scratch.

## Self-scheduled wakes (retired 2026-08, workstation#398)

After CI went green and only a reviewer was outstanding, the agent scheduled a
`swarm_schedule` wake for itself, backing off 15m, 45m, 2h, then every 4h, all
night, and woke, ran a single-pass PR check script, and rescheduled. Almost
every wake paid a cold turn (roughly a full prompt-cache write) to learn that
nothing had changed. It also needed rules nobody followed reliably: schedule the
next wake before acting, keep exactly one per PR, cancel on merge (or the wake
fires into a pruned worktree and fails silently).

## The CI polling loop and in-turn PR-check script (retired 2026-12, lgtm-0q1b.50 / eng-agent-platform-0q1b.80)

While CI ran, the agent slept 60 seconds and re-ran a PR-polling script, often
15 to 20 times per push. The argument for it was the cache: a poll costs about a
prompt-cache read, a cold wake about a full write, break-even near twelve
minutes, so a wait of a few minutes was cheaper polled than slept through.

Two things undid that argument. Every pass is also four or five GitHub API calls
from one identity shared by every session and daemon, and on 2026-12-01 devbox's
REST quota hit 0/5000 with agent polling a suspected consumer. And the
shepherd's `ci_red` wake arrives 10-20 minutes after the failure at no cost
while nothing happens, so the loop bought latency on red CI only, and nothing
on green CI, where nobody needs waking. Keeping the script around at all — even
behind a `--loop` flag — kept tempting sessions to monitor PRs themselves
instead of letting the shepherd ping them, so the script itself was deleted.

## What replaced them

- **`lgtm-shepherd`** (eng-agent-platform `shepherd/`, formerly the lgtm repo;
  design lgtm's `docs/plans/2026-08-21-author-side-shepherd-design.md`): a timer
  that sweeps open PRs and wakes the authoring session on `ci_red`,
  `needs_reply`, `conflicted` and `base_merged`, tells the human on `landable`
  and `idle`, and sends a merge notice. See `shepherd.md`.
- **`agent-wait add --pr`** (`scheduling-wakes`): when you need to wait on
  *another* PR (or explicitly on approval of your own PR), register it instead
  of polling in-turn.
- **One-shot `gh pr view`**: when a wake arrives and you need to confirm live
  state, read the wake payload plus at most one `gh pr view`.

What survives from the old arithmetic: a single bash call that blocks longer
than the 5-minute prompt-cache TTL expires the cache. Do not block turns waiting
on external state.
