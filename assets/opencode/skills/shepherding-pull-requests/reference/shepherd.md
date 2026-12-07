# What watches your PR: lgtm-shepherd

## Contents

- What it is and what it covers
- What it sends, and to whom
- How it finds your session
- The wake budget
- Checking it is working

## What it is and what it covers

`lgtm-shepherd` is a systemd timer whose code is eng-agent-platform's `shepherd/`
(`shepherd/src/shepherd.ts`; it moved there from the lgtm repo on 2026-12-05,
see `shepherd/README.md`). Each
tick reads every open PR authored by our GitHub identity, decides one signal
per PR, and sends at most a few wakes. No LLM runs unless there is something to
say.

| Host | Cadence |
|---|---|
| cloudbox | every 4-6 min (sweeps all configured repos; devbox's shepherd was retired in `eng-agent-platform-0q1b.73`/`.43`) |

Which repos are watched is the `ownership:` map in the shepherd's own
`lgtm.yml` (eng-agent-platform `shepherd/lgtm.yml`, read by cloudbox):

```bash
sed -n '/^ownership:/,/^$/p' ~/projects/eng-agent-platform/shepherd/lgtm.yml
```

A repo it does not name (a new personal repo, an upstream OSS repo) is not
watched and gets no merge notice. So is any **draft** PR. Say so in your
report: nothing will wake you or the human about it.

Latency: a red CI must still be red on a sweep at least 8 minutes after it was
first seen, wakes for one PR are at least 10 minutes apart, and a session is
woken only after 5 quiet minutes. Expect 10-20 minutes, not one sweep.

## What it sends, and to whom

| Signal | Goes to |
|---|---|
| `ci_red` (on a new head commit; and again when a check re-run on that commit fails again, up to 2 re-wakes per commit, after which that commit is on a 3-day cooldown), `needs_reply` (a thread whose last comment is not yours), `conflicted` | a wake to the session that opened the PR |
| `base_merged` (stacked parent merged, or the PR was retargeted) | a wake asking for a rebase; to the human instead if the branch has commits by another login or authorship cannot be read |
| `landable` (green, threads clear, and approved, or needing no approval on a repo lgtm does not review), `idle` (no movement for hours) | one chat line to the human; nobody is woken |
| merged | a merge notice to the authoring session (or a rollout wake, where lgtm watches the rollout). It is your cue for post-merge work |

Green CI never wakes you. Where the human allows auto-merge, the merge happens
without anyone polling, and its notice brings you back. Approval (`landable`)
also never wakes an agent; if your instructions explicitly require you to act
after an approval arrives (for example, self-enqueueing a PR after lgtm
approves), register `agent-wait add --pr <owner>/<repo>#<n> --until approved`
at PR open alongside `--watch` (`--until approved` only fires on approvals
submitted after registration; if already approved, act now).

The wake payload describes what the sweep saw; re-read the PR before acting on
it. It asks you to put `X-Shepherd-Wake: <owner>/<repo>#<n>` as the last line of
every commit you push in response.

## How it finds your session

First the record `agent-wait add --pr <owner>/<repo>#<n> --watch` wrote; failing
that, on cloudbox only, a scan of cloudbox's local session transcripts for the
`gh pr create` that printed the PR URL. Off cloudbox (devbox and the Mac), the
relayed `--watch` record is the **only** way the shepherd finds your session —
without it, wakes and merge notices route to the human instead of you. Write it
every time (SKILL.md, step 4).

- **Hosts.** On cloudbox `--watch` records directly. On devbox and the Mac it
  relays the claim to cloudbox's registry through pigeon ("recorded within ~5
  minutes"), and cloudbox's single shepherd sweeps all configured repos and
  wakes that session on its own host via pigeon.
- **Exit codes.** 2 off cloudbox: no eng-agent-platform checkout or an outdated
  one (stderr says which; `git pull` there fixes the second); skip it and note
  in your report that the shepherd will not be able to wake this session. 1 bad
  args, 4 session unresolved, 5 relay send failed, or a later `owner.refused`
  swarm message: the claim was not recorded (off cloudbox, wakes will route to
  the human instead of this session). Say so in your report; do not retry in a
  loop.
- **Ownership.** Every session shares one GitHub identity, so `--watch` from any
  session takes the PR and its wakes from its owner. Run it only for a PR you
  opened or the human asked you to take over. On cloudbox, check first with
  `agent-wait owner <owner>/<repo>#<n> --json`: a `"waiter_state": "live"` owner
  keeps it. Off cloudbox you cannot run `owner`, so do not `--watch` a PR you
  did not open unless the human asked. A session handing a PR off has the
  successor run `--watch`; once the recorded session is gone the shepherd tells
  the human instead of waking anyone.

## The wake budget

12 agent wakes per signal per PR, 18 across all signals. A wake that shrinks the
conversation (a new head carrying the `X-Shepherd-Wake` trailer, and fewer
threads waiting than it found) earns one back, at most 5 per signal; no PR ever
gets more than 23. When the budget is spent the PR is relayed to the human for
the rest of its life, and the only trace is one `[wake-budget-exhausted]` log
line. A PR that goes quiet early is the symptom.

## Checking it is working

`LGTM_ENABLE_AGENT_ROUTING=1` on the service is the master switch. On cloudbox:

```bash
journalctl -u lgtm-shepherd.service --since -1h | grep 'routed to ses_'
```

shows the wakes actually delivered.
