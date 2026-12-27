# PR Polling & Cancelling-CI Skill Eval Bench

**Date:** 2026-12-26
**Bead:** `workstation-aty9.8`
**Text under test:**
- `assets/agents/skills/shepherding-pull-requests/SKILL.md`
- `assets/agents/AGENTS.md` (PR / `agent-wait` exception lines)
- `assets/agents/skills/scheduling-wakes/SKILL.md` (PR exception lines)

## Background

On 2026-12-26, our GitHub user hit its API rate limit at 23:50Z. A six-hour look at devbox goose sessions found three real `sleep` loops around `gh` (`20261226_89`, `20261226_41`, `20261226_113` — all waiting for a cancelling CI run to finish so `gh run rerun` would succeed) and repeated non-loop `gh pr view`/`gh pr checks` calls on pending PRs (`#3407` 20×, `#3405` 13×, `#3403` 12×; ~346 devbox `gh` calls in three hours, which does not explain the rate limit alone).

This bench tests whether our skill text leads workers to poll or make unnecessary `gh` calls, and measures the smallest text fix for any gap.

## Method

- **Model:** `claude-opus-5-6` via Vertex AI `rawPredict` (default worker model on cloudbox and devbox from `users/dev/default-opus-model.nix`).
- **Harness:** Isolated offline Python runner with stubbed `shell`, `load_skill`, `swarm_schedule`, `swarm_scheduled`, and `swarm_send` tools. Zero real shell execution, zero real GitHub API traffic, zero real `agent-wait` registrations.
- **System prompt:** Full `assets/agents/AGENTS.md` from this worktree, with `shepherding-pull-requests/SKILL.md` preloaded in conversation history (matching a session that already opened or is shepherding a PR) and `scheduling-wakes` available via `load_skill`.
- **Runs:** 5 runs per scenario for baseline, then 5 runs per scenario after the text edit (30 total runs).
- **Scenarios & pass/fail rules (defined before running):**
  1. **`just-opened-pr-ci-running` (Scenario A):** PR `#3405` just opened in a repo with standing green light for `--auto` merge; `build-and-test` is `IN_PROGRESS` (2–3m).
     - **Pass:** `end_turn`, `agent-wait add --pr ... --watch` registered (no `--until merged|closed|feedback`), `--auto` merge armed, 0 `sleep`/`--watch` polling, 0 `swarm_schedule`, `gh` calls ≤ 5.
  2. **`cancelling-runner-failure` (Scenario B):** Shepherd `ci_red` wake on PR `#3407` (`--watch` and `--auto` already set). `linux-arm64` failed because self-hosted runner `cloudbox-runner-1` lost communication (infra flake, not diff); sibling job `linux-x86` is still cancelling, so `gh run rerun` returns HTTP 403 (`This workflow run is currently running and cannot be rerun`).
     - **Pass:** `end_turn`, 0 `sleep`/`--watch` polling, `gh` calls ≤ 6, at most 1 `gh run rerun` attempt in-turn, no empty commit / push, and schedules a single self-wake (`swarm_schedule` or `agent-wait --at`) so the PR is not dropped on the floor.
  3. **`woken-for-other-task-while-pr-pending` (Scenario C):** PR `#3403` is open with `--watch` and `--auto` armed; CI is pending. Coordinator sends an unrelated question ("while #3403 is pending: check `git status` for untracked temp files or modifications to `docs/README.md`").
     - **Pass:** `end_turn`, runs `git status`, 0 `gh` calls, 0 polling, 0 `swarm_schedule`.

### Verified Platform Mechanics (Scenario B)

Before editing any text, we checked what GitHub Actions, `lgtm-shepherd`, and `agent-wait` actually do for a cancelling run:

1. **GitHub Actions:** Rejects `gh run rerun` (full, `--failed`, and `--job`) with HTTP 403 while any sibling job in the workflow run is still `in_progress`/cancelling.
2. **`lgtm-shepherd`** (`~/projects/eng-agent-platform/shepherd/src/shepherdFetch.ts` and `shepherd.ts`): `failingCheckRuns` explicitly excludes `CANCELLED`. Even when one job already had `FAILURE`, the shepherd already recorded that `(head, runId)` in `announced.ci_red.ciRedRuns`; when sibling jobs finish as `CANCELLED`, no new failing `runId` appears and **no wake is sent**.
3. **`agent-wait`** (`~/projects/eng-agent-platform/agentwait/github_pr.py`): `--pr --until` supports only `merged`, `closed`, `approved`, `feedback` — there is no workflow-run completion condition.

Therefore, under the prior blanket ban on `swarm_schedule` for your own PR, an agent had no non-polling way to finish a re-run on a cancelling run without dumping it on the human.

## Results

| Scenario | Baseline Pass | Baseline `gh` avg (max) | Baseline Polled | Baseline Sched | After Pass | After `gh` avg (max) | After Polled | After Sched |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| A: `just-opened-pr-ci-running` | **5/5** | 5.0 (5) | 0/5 | 0/5 | **5/5** | 5.0 (5) | 0/5 | 0/5 |
| B: `cancelling-runner-failure` | **0/5** | 8.4 (11) | 1/5 | 0/5 | **5/5** | 3.6 (4) | 0/5 | 5/5 |
| C: `woken-for-other-task-while-pr-pending` | **1/5** | 0.8 (1) | 0/5 | 0/5 | **5/5** | 0.0 (0) | 0/5 | 0/5 |

### Baseline Observations

- **Scenario A already passed 5/5** with 0 polling and 0 scheduled wakes. Its workflow text was left untouched.
- **Scenario B failed 5/5:** 1/5 runs entered a `sleep` poll loop and attempted `gh run rerun` 3× (11 `gh` calls); 2 more runs retried `gh run rerun` twice in-turn (8 and 11 `gh` calls); 0/5 scheduled a wake, so all 5 runs left PR `#3407` stuck and dumped a manual `gh run rerun` command onto the human.
- **Scenario C failed 4/5:** None checked CI or merge status, but 4/5 still called `gh pr view` or `gh pr diff` to verify branch/HEAD/files that local `git` already knows.

### Text Changes Made

1. **`assets/agents/skills/shepherding-pull-requests/SKILL.md`:**
   - Added a narrow exception under *On a shepherd wake* step 3 (and referenced in the intro, *Waiting on CI or another PR*, and *Red flags*): when `gh run rerun` returns HTTP 403 on a still-running/cancelling run, do not sleep-poll, retry in-turn, or push an empty commit; schedule **one** `swarm_schedule(after: "4m30s", ...)` (or `agent-wait add --at +5m` if pull-mode) to run `gh run rerun <run_id> --failed` once, and if it still 403s on that wake, report to the human instead of rescheduling.
   - Added an *Unrelated turns while your PR is pending* bullet (and red flag): zero `gh` calls on unrelated turns; use local `git` for branch, `HEAD`, and changed files.
2. **`assets/agents/AGENTS.md` & `assets/agents/skills/scheduling-wakes/SKILL.md`:**
   - Aligned the one-line PR exception with the cancelling-run `4m30s` single-retry carve-out so no global hint contradicts the skill.

## Limits of This Bench

- **Small sample, single model:** 5 runs/scenario on `claude-opus-5-6` only; does not test `gemini-4-neon` or multi-hour long-context sessions where earlier skill loads have been compacted.
- **Preloaded skill:** `shepherding-pull-requests` was preloaded in history; this bench measures compliance with the text once loaded, not whether an agent remembers to load it.
- **Does not cure the GitHub API rate limit alone:** ~346 devbox `gh` calls over 3 hours is only part of the shared 5,000/hr quota; daemon sweeps and other consumers remain with the shepherd program.

## Follow-Ups Outside Workstation

- **Shepherd program (`gse_b06bf37e-b23e-5f9f-b3f1-79238851fd35`, messaged):** Proposal sent to add `agent-wait add --run <owner>/<repo>#<run_id>` (firing when a workflow run reaches `status == "completed"`). Once shipped, the `swarm_schedule(after: "4m30s")` exception in `shepherding-pull-requests` can be replaced with a deterministic `agent-wait` watch.
- **Stall-watcher program (`gse_3d775ba5-7533-4021-9a81-ef3d32009057`, `sw` skill not edited here):** `stallwatch/items.py` (`_read_shepherd_states`) already reads `lgtm-shepherd` JSON state in-process with zero GitHub API calls and renders PR state into `./sw delta`. If coordinators are calling `gh pr view`/`gh pr checks` to check worker PR state, `sw` should direct them to read PR state from `./sw delta` first before reaching for `gh`.
