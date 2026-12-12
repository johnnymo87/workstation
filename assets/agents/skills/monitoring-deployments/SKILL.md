---
name: monitoring-deployments
description: Use when a merged PR's change still needs to reach its Kubernetes environments -- watching a merged commit roll out to UAT/PROD until the new image is live and pods are healthy, or diagnosing a stuck rollout (deploy not bumped, CrashLoopBackOff, ImagePullBackOff, restart spike), or when a merged commit has no deploy check because a merge queue batched it behind a later commit. Also use when a rollout wake from lgtm-shepherd arrives, and when tempted to re-run monitor-rollout.py until a rollout finishes. Work-only; kubectl/AKS-based.
---

# Monitoring Deployments

Merged is not deployed. A PR can merge green and still fail to reach prod: the
image build breaks, the GitOps controller never bumps the deployment, or the
new pods crashloop. This skill is `shepherding-pull-requests` one lifecycle
phase later, and holds the *rollout* the way that skill holds the PR: by
being wakeable, not by watching. Check once, act on what you find, and end
the turn; the rollout watcher brings you back when there is an outcome.

## When to use

- You merged a change to a repo with continuous deployment to Kubernetes and
  want to confirm it lands in each environment (e.g. UAT then PROD).
- A rollout looks stuck and you need to tell "still progressing" from "wedged."
- Your merge commit has no deploy check at all and you need to tell "the
  pipeline never ran" from "the merge queue batched you behind a later commit"
  (see "Merge queues" below — assume batching first).
- A rollout wake from `lgtm-shepherd` arrived. Do the payload's `YOUR TASK`;
  the invocation it carries is one pass, not the start of a loop. Report and
  end the turn. An interim wake ("landed in UAT ... N deployment(s) ship at
  the scheduled build ...; checked then") has no task: PROD is not live yet,
  and the watcher checks it after that build. Report that and end the turn.

**When NOT to use:** non-k8s deploy targets (Lambda, serverless, static
hosting); pre-merge work (that's `shepherding-pull-requests`).

## Targets live in INTERNAL.md, not here

The cluster contexts, namespaces, deployments, image registry, and tag
convention are environment-specific and **deliberately kept out of this repo**.
They live in this skill's Confluence-fetched companion:

- **[INTERNAL.md](INTERNAL.md)** — fetched during `home-manager switch` (same
  mechanism as `working-with-kubernetes` / `escalating-azure-aks-rbac`). It
  lists each `ENV:CONTEXT:NAMESPACE:DEPLOYMENT` target and notes the image tag
  convention. Read it to get the exact `--target` values below.

If `INTERNAL.md` is absent (not yet fetched, or the page doesn't exist), the
tooling still works — supply `--target` values directly. Never paste real
cluster/namespace/registry names back into this SKILL.md or the script.

## One pass, then end the turn

**Do not re-invoke `monitor-rollout.py` in a loop.** `lgtm-shepherd`'s rollout
sweep already watches merges to the repos it is configured for: it runs this
same script every 4-6 minutes and wakes the PR's author session (on any host)
when every watched target is live and healthy, when a pod wedges, or when it
gives up: 30 hours after the merge, longer where PROD ships only at a
scheduled build. Such a merge gets an interim wake first, when the targets
that ship at merge have landed. A wedge or an expiry also reaches the human as
a shepherd chat line, whether or not you are around. Polling it yourself pays
for a watch that exists.

```bash
python ~/.agents/skills/monitoring-deployments/monitor-rollout.py \
  --merge-sha <sha> --repo <owner>/<repo> \
  --target <ENV:CTX:NS:DEPLOY> [--target ...]
```

One invocation is one pass: it polls for up to 60 seconds and exits. It
derives the image tag from the merge commit's short SHA (prefix match,
tolerant of a `_N` build-attempt suffix), then reads each target's deployment
spec image and pod health. Always pass `--repo`: without it a merge-queue
batch (below) reads as exit 3 forever. `--pr <n>` instead of `--merge-sha`
waits for the merge first; `--pod-selector` if pods aren't labeled
`app=<deployment>`; `--help` for the rest.

| Exit | Meaning | Do |
|---|---|---|
| `0` | All targets on the new tag, pods Running and pod-level `Ready` | Report it live. |
| `1` | A new-revision pod is wedged — CrashLoopBackOff / image-pull error in **any** of its containers (sidecars included), or a restart spike **on a pod that is still unready** | Investigate now ("The fix step" below). It will not self-heal. |
| `2` | Unrecoverable (gh/kubectl failed, unknown context, missing deployment) | Tell the user; do not retry. |
| `3` | Still rolling (merge pending, spec not bumped, pods updating) | **Who is watching?** (below) |
| `4` | Deployed **as an ancestor** of a later commit, pods healthy (merge-queue batch — see below) | Report it live under the batch head's SHA, not yours. |

### Exit 3: who is watching?

On cloudbox, the sweep watches the repos under `repos:` in its rollout config:

```bash
sed -n '/^repos:/,/^$/p' ~/.config/lgtm/rollout.yml   # cloudbox only
```

- **Watched, and you opened the PR** (the shepherd finds you by the
  `agent-wait add --pr ... --watch` record from `shepherding-pull-requests`):
  **end the turn.** Report "still rolling as of `<time>`; the rollout watcher
  wakes this session when it is live or wedges". Urgency ("make sure it gets
  to PROD", "before the 9am batch") does not change this, and neither does a
  repo's instruction to confirm the deploy: the wake is how you confirm it.
  The wake lists the `Targets watched`; a target you care about that is not
  on that list is unwatched (below).
- **Off cloudbox**, you cannot read the config: end the turn anyway. A watched
  merge brings a rollout wake; any other brings a merge notice saying "no
  rollout is being watched for these", and that notice is your cue for the
  unwatched case.
- **You did not open the PR:** the watcher's wakes go to the session that did,
  and a wedge or expiry to the human. Report what your pass saw and end the
  turn. If the human asked you to see it live, take it over with
  `agent-wait add --pr ... --watch` and it is watched for you.
- **Unwatched:** the repo is not in the list, the notice said so, or the wake
  left out your target. Nobody will look, so this is the one place a wait is
  allowed.

### The one allowed wait

Only for an **unwatched** rollout, and only when the human asked to hear that
it is live, or a repo's instructions require confirming the deploy, or your
next action is a change that needs this one running first (a second rollout
stacked on it). Otherwise report "still rolling; nothing watches it" and end
the turn.

The cap is **per merge, for the whole session**; a new turn does not reset
it, and passes already run count against it:

1. **At most 15 passes in total**, back to back, with no `sleep` between them
   (each pass already waits up to 60 seconds). Do any work that does not
   depend on the rollout before you start.
2. **Still exit 3 at the cap:** end the turn and schedule **one** wake an
   hour out (`scheduling-wakes`; there is no rollout checker, so it is a timed
   wake). On cloudbox, `agent-wait add --at +1h --note "<payload>"`: a
   merged branch's worktree is pruned nightly, and a `swarm_schedule` wake
   into a deleted directory never runs. On the Mac either works (`agent-wait`
   relays to cloudbox there); if it exits 2, use `swarm_schedule` with
   `after: "1h"`, and on exit 6 do not re-run it: end the turn calling the
   wake unconfirmed. The payload carries the full invocation, "wake 1 of 2", and
   that the 15 passes are spent, so the count survives compaction. On that
   wake: one pass, no new 15.
3. **At most two such wakes.** Still rolling after the second: stop and tell
   the human it has not landed and nothing is watching it.

On a **watched** repo the same cap applies in one case only: the human told
you in this conversation, in so many words, to stay in this turn until it is
live. "Make sure it gets to PROD" is not that; the wake is how you make sure.

A fix-forward is a new merge with its own cap.

## Merge queues: the deploy runs on the batch head, not on your commit

**This is the single most expensive misread in this skill.** If the repo has
GitHub's merge queue enabled, the queue **batches** several PRs into one push
to the trunk. Your PR merges as commit A; another PR merges on top as commit B
minutes later, in the same batch; the deploy pipeline attaches to the **batch
head** (B) only. Commit A ends up with a full set of CI check-runs and *zero*
deploy checks — permanently. Nothing is broken.

Two ways this bites:

- **The monitor never converges.** `--merge-sha A` prints "deploy spec not yet
  bumped" forever, because the deployed image tag is derived from B. A
  *successful* rollout looks like a wedged one.
- **"No deploy check on my merge commit" reads as "the pipeline never
  triggered."** It didn't trigger *on A*, and never will. Investigating that as
  a pipeline failure is a bogus investigation.

**Diagnostic heuristic:** on an unbatched merge the deploy check appears within
*seconds* of the merge (calibrate once on your own unbatched merge and remember
the number). So more than a couple of minutes of silence on your merge commit
means *look for a batch head*, not *the pipeline is broken*.

### Procedure (also what the script automates)

The script runs this check on every pass, including the watcher's. Run it by
hand only to diagnose: an unwatched rollout inside its cap, or an outcome you
need to explain. On a watched repo it is not a reason for another pass.

```bash
# 1. Newest trunk commit at or above your merge commit -- the batch head.
gh api repos/<owner>/<repo>/commits --jq '.[0:5][] | "\(.sha[0:7]) \(.commit.message | split("\n")[0])"'

# 2. Prove containment. Expect "ahead" (or "identical"). Anything else --
#    "behind", "diverged" -- means that commit does NOT contain yours; stop.
gh api repos/<owner>/<repo>/compare/<yours>...<batchhead> --jq .status

# 3. Re-run the monitor against the batch head.
python ~/.agents/skills/monitoring-deployments/monitor-rollout.py --merge-sha <BATCH HEAD> --target <ENV:CTX:NS:DEPLOY>
```

### What the script does automatically

When the deployed tag isn't yours, `monitor-rollout.py` resolves that tag to a
real commit and runs the same `compare` check. If — and only if — GitHub
reports the deployed commit is `ahead`/`identical` relative to yours, it judges
pod health against the batch head's tag and exits **`4`** with "your commit IS
deployed, as an ancestor of `<batch head>`".

It cannot false-pass: a newer-looking tag is never *assumed* to contain you.
Any tag it can't resolve, or can't prove containment for, stays exit `3` (still
rolling). Disable the whole mechanism with `--no-batch-head-detect`, and pass
`--repo <owner>/<repo>` when running outside the repo dir (without it the
containment check can't run and you silently get exit `3` forever — the script
warns on stderr when this happens).

Those two lookups are remembered on disk (`~/.cache/monitor-rollout/`, or
`$MONITOR_ROLLOUT_CACHE_DIR`; set it to empty to disable) whenever both sides
are full 40-hex SHAs, because the answer is a fact about immutable commits.
Short prefixes and failed lookups are never stored. Without this, lgtm-shepherd's
rollout sweep re-asked GitHub the same questions ~480 times a sweep and emptied
the owner's 5000/hour REST quota in ~47 minutes (cloudbox, 2026-12-01).

Exit `4` is deliberately not `0`: the tag in the registry and in the cluster is
the batch head's, not yours. Report it that way.

## The fix step (yours, not the script's)

On exit `1` the script tells you *which* pod and *why*; deciding what to do is
yours:

- **CrashLoopBackOff / restart spike** → `kubectl --context <c> -n <ns> logs <pod>`
  (add `--previous`) to find the crash. App bug introduced by the change → fix
  forward or roll back; surface the choice to the user.
  (A pod that is Ready **now** is never reported as a restart spike, however
  high its restart count: `restartCount` is cumulative, so a noisy roll that
  recovered is history rather than a wedge. Measured on monorepo#4613, where
  eleven JVMs rolling at once in one UAT namespace starved each other past the
  startup-probe budget, restarted, and came up clean — and the check called
  that a wedge on pods it had just called healthy.)
- **ImagePullBackOff / ErrImagePull** → the tag isn't in the registry. Usually
  the image-build CI hasn't finished or failed — check that before assuming a
  deploy problem.
- **Forbidden on a write you attempt** (rollback, restart) → see
  `escalating-azure-aks-rbac`.

A wedged rollout will not self-heal. Don't idle-poll it — act or escalate. A
fix-forward is a new merge: one pass on it, as above.

## Red flags

| Thought | Reality |
|---|---|
| "The human needs it in PROD by morning; I'll keep re-invoking until it lands" | Watching lands nothing. On a watched repo the wake follows the outcome, usually within minutes, and a wedge reaches the human too; end the turn |
| "I've already run it three times; a few more and it'll be done" | Sunk cost. Watched: end the turn. Unwatched: the cap counts those three |
| "Unwatched, so I'll stay until it finishes" | 15 passes per merge, then at most two scheduled wakes, then the human |
| "They said make sure it lands" / "the repo says confirm it" | On a watched repo the wake is how you make sure. End the turn |
| "UAT is quiet after a few minutes; let me check for a batch head and re-run" | On a watched repo the script does that on every sweep. One pass |
| "I'll schedule a wake to check the watched rollout" | The watcher already wakes you. A wake is for unwatched rollouts only |

## Manual fallback (script not deployed)

```bash
# Did the GitOps controller bump the deployment to the new tag?
kubectl --context <c> -n <ns> get deploy <d> \
  -o jsonpath='{.spec.template.spec.containers[0].image}'
# Are the new pods healthy?
kubectl --context <c> -n <ns> get pods -l app=<d>
kubectl --context <c> -n <ns> rollout status deploy/<d> --timeout=0
# Which revision is each pod actually on? Read the pod's SPEC, not its status.
kubectl --context <c> -n <ns> get pods -l app=<d> \
  -o custom-columns='POD:.metadata.name,SPEC:.spec.containers[0].image,KUBELET:.status.containerStatuses[0].image'
```

Match the running image tag's short-SHA prefix to the PR's merge commit — or,
on a merge-queue repo, to the batch head that contains it (verify with
`gh api repos/<owner>/<repo>/compare/<yours>...<deployed> --jq .status` →
`ahead`).

### A pod's status image tag is NOT its revision

`status.containerStatuses[].image` reports whichever **tag the kubelet first
cached for that DIGEST** — not the tag the pod was created with. With
reproducible builds (bazel), a merge that doesn't touch a service produces a
byte-identical image, so consecutive commits share a digest and a pod created
for commit C reports commit A's tag *forever*.

Measured on the monorepo 2026-09-12: all three `example-service`
pods of ReplicaSet `846f965849` had spec image `:c092993` and imageID
`sha256:d68597cae56b…`; one reported status image `:adf1a60`. Reading that
column, the rollout looks permanently half-updated. It was finished.

Judge a pod's revision by `spec.containers[].image` (set by the ReplicaSet
from the Deployment template, never mutated) or by its `pod-template-hash`
label against the Deployment's current ReplicaSet. `monitor-rollout.py` uses
the spec image and prints the kubelet's cached tag beside it when they differ.

## Related

- **`shepherding-pull-requests`** — the phase before this one (open → merged).
- **`working-with-kubernetes`** — generic kubectl patterns (logs, exec, describe).
- **`escalating-azure-aks-rbac`** — when a write verb returns `Forbidden`.
