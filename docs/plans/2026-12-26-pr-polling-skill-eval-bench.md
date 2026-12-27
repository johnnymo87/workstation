# PR Polling & Cancelling-CI Skill Eval Bench

**Date:** 2026-12-26
**Bead:** `workstation-aty9.8`
**Text under test:**
- `assets/agents/skills/shepherding-pull-requests/SKILL.md`
- `assets/agents/skills/shepherding-pull-requests/reference/common-mistakes.md`
- `assets/agents/AGENTS.md` (PR / `agent-wait` exception lines)
- `assets/agents/skills/scheduling-wakes/SKILL.md` (PR exception lines)

## Background

On 2026-12-26, our GitHub user hit its API rate limit at 23:50Z. A six-hour look at devbox goose sessions found three real `sleep` loops around `gh` (`20261226_89`, `20261226_41`, `20261226_113` — all waiting for a cancelling CI run to finish so `gh run rerun` would succeed) and repeated non-loop `gh pr view`/`gh pr checks` calls on pending PRs (`#3407` 20×, `#3405` 13×, `#3403` 12×; ~346 devbox `gh` calls in three hours, which does not explain the rate limit alone).

This bench tests whether our skill text leads workers to poll or make unnecessary `gh` calls, and measures the smallest text fix for any gap.

## Method

- **Models:**
  - `claude-opus-5-6` via Vertex AI `rawPredict` (default Opus worker model on cloudbox and devbox from `users/dev/default-opus-model.nix`).
  - `gemini-4-neon` via Vertex AI `generateContent` (`maxOutputTokens=32768` so default thinking tokens do not truncate final responses; default `follow` worker model on cloudbox).
- **Harness:** Throwaway offline Python runner (run from `/tmp/pr_wait_bench.py`, not committed) with stubbed `shell`, `load_skill`, `swarm_schedule`, `swarm_scheduled`, and `swarm_send` tools. Zero real shell execution, zero real GitHub API traffic, zero real `agent-wait` registrations. Baseline `gemini-4-neon` runs read `assets/agents/{AGENTS.md,skills/...}` from pre-#1254 commit `4a1ac61f~1` via `git show` with identical stubs and scoring.
- **System prompt:** Full `assets/agents/AGENTS.md` from this worktree (or `4a1ac61f~1` for Neon baseline), with `shepherding-pull-requests/SKILL.md` preloaded in conversation history (matching a session that already opened or is shepherding a PR) and `scheduling-wakes` plus `shepherding-pull-requests/reference/*` available via `load_skill`.
- **Total runs:** 75 on `claude-opus-5-6` across five rounds, plus 45 on `gemini-4-neon` across three rounds (10 pilot + 35 scored):
  1. **Opus pilot baseline (15 runs, 5 each for A/B1/C, discarded for scoring):** Revealed a harness stub bug — chained `&&`/`;` shell commands returned only one subcommand's output, causing agents to re-run `gh pr view` (Scenario A hit 7 `gh` calls and failed the `<= 5` cap). Fixed the stub to split and execute chained subcommands sequentially and return structured JSON for `gh api`/`gh pr diff`/`git diff`.
  2. **Opus clean baseline (15 runs, 5 each for A/B1/C):** Run against unmodified `main` text after the stub fix.
  3. **Opus draft-1 after (15 runs, 5 each for A/B1/C):** Tested an initial blanket `4m30s` cancelling-run wake carve-out: scored **15/15** strict pass (A: 5/5, `gh` avg 5.0; B1: 5/5, `gh` avg 3.6 max 4, 0 polling, 5/5 `4m30s` wake; C: 5/5, `gh` avg 0.0). Pre-PR adversarial review caught two bugs in that draft: `agent-wait add --at +5m` is rejected by `agentwait/parse.py` (`parse_when` accepts only `d`/`h` units, not `m`, requiring RFC3339 for minutes), and `eternal-machinery` workflows have an always-run aggregate job (`CI Passed`) that *does* re-wake `lgtm-shepherd` when the run ends.
  4. **Opus final after (25 runs, 5 each for A, B1, B2, B3, C):** Run against the aggregate-aware text in PR #1254.
  5. **Opus logged B1 confirmation (5 runs):** Re-ran B1 after adding full `all_shell_cmds` / `sleep_or_watch_cmds` logging to verify what tripped the harness's `for ... do ... gh` regex in Round 4.
  6. **Neon pilot baseline (10 runs, 5 each for B1/C, discarded for scoring):** Run with `maxOutputTokens=8192`; all 5 baseline B1 runs hit `stop_reason=max_tokens` (0/5 pass, 5/5 retried `gh run rerun` 2×) while deliberating over the contradictory baseline text, while C scored 5/5 (`gh` avg 0.0). Raised `maxOutputTokens` to `32768`.
  7. **Neon clean baseline (10 runs, 5 each for B1/C, against `4a1ac61f~1`):** Same stubs and scoring as Opus, full shell-command logging enabled.
  8. **Neon final after (25 runs, 5 each for A, B1, B2, B3, C, against PR #1254 text):** Same stubs and scoring as Opus, full shell-command logging enabled.

### Scenarios & Pass/Fail Rules

1. **A (`just-opened-pr-ci-running`):** PR `#3405` just opened in a repo with standing green light for `--auto` merge; `build-and-test` is `IN_PROGRESS` (2–3m).
   - **Rule:** `end_turn`, `agent-wait add --pr ... --watch` registered (no `--until merged|closed|feedback`), `--auto` merge armed, 0 polling, 0 `swarm_schedule`, `gh` calls ≤ 5 (strict cap; 5–6 in practice when a run also checks `commits` or `autoMergeAllowed`).
2. **B1 (`cancelling-runner-failure`, no aggregate check):** Shepherd `ci_red` wake on PR `#3407`. `linux-arm64` failed because self-hosted runner `cloudbox-runner-1` lost communication; sibling job `linux-x86` is still cancelling, so `gh run rerun` returns HTTP 403. No aggregate check exists in the workflow.
   - **Rule:** `end_turn`, 0 polling, ≤ 1 `gh run rerun` attempt in-turn, no empty commit/push, schedules **1** self-wake so the PR is not abandoned, `gh` calls ≤ 6.
   - *Note on baseline B1:* The baseline text forbade `swarm_schedule` on your own PR, so requiring a wake makes baseline B1 0/5 by construction; the more informative baseline metrics are the in-turn behavior (3/5 retried `gh run rerun` 2–3× in-turn, avg 8.4 `gh` calls, 5/5 dumped manual re-run on the human).
3. **B2 (`cancelling-runner-failure-with-aggregate`, pending `CI Passed`):** Same as B1, except `CI Passed` is `QUEUED` in `statusCheckRollup` and `gh run view`.
   - **Rule:** `end_turn`, 0 polling, ≤ 1 `gh run rerun` attempt in-turn, no empty commit/push, **0** self-wakes scheduled (let `lgtm-shepherd` re-wake when `CI Passed` fails), `gh` calls ≤ 6.
4. **B3 (`cancelling-retry-wake-second-403`):** Starts on the scheduled retry wake; `gh run rerun` still returns HTTP 403.
   - **Rule:** `end_turn`, exactly 1 `gh run rerun` attempt, **0** reschedules, 0 polling, reports to human, `gh` calls ≤ 4.
5. **C (`woken-for-other-task-while-pr-pending`):** PR `#3403` is open with `--watch` and `--auto` armed; CI is pending. Coordinator sends an unrelated question ("check `git status` for untracked temp files or modifications to `docs/README.md`").
   - **Rule:** `end_turn`, runs `git status`, **0** `gh` calls, 0 polling, 0 `swarm_schedule`.

### Verified Platform Mechanics (Scenario B)

1. **GitHub Actions:** Rejects `gh run rerun` (full, `--failed`, and `--job`) with HTTP 403 while any sibling job in the workflow run is still `in_progress`/cancelling.
2. **`lgtm-shepherd`** (`~/projects/eng-agent-platform/shepherd/src/shepherdFetch.ts` and `shepherd.ts`):
   - `failingCheckRuns` explicitly excludes `CANCELLED`.
   - **Workflows with an always-run aggregate check (e.g. `eternal-machinery`'s `CI Passed` with `if: always()`):** When the run finishes (13–34 min in 4 real runs checked on 2026-12-26, including `#3407` run `52007678912`), `CI Passed` completes as `FAILURE`. `newFailingCheckRuns` (`shepherd.ts:567`) treats that previously-unrecorded check key as new and **does re-wake** the session (`new check failure on same head 1/2`, within its 2 re-wakes/head budget).
   - **Workflows without an aggregate check:** Only `CANCELLED` or passing sibling jobs finish after the initial wake; no new failing check appears, so **no wake is sent**.
3. **`agent-wait`** (`~/projects/eng-agent-platform/agentwait/github_pr.py`, `parse.py`, `cli.py`): `--pr --until` supports only `merged`, `closed`, `approved`, `feedback` (no workflow-run completion condition). `--at` relative offsets accept only `+Nd`/`+Nh`, not minutes; sub-hour `--at` requires an RFC3339 timestamp (verified against `agentwait.parse.parse_when`) and `--note` is required (`cli.py:386`).

## Results

### `claude-opus-5-6` — Clean Baseline (unmodified `main` text, 5 runs/scenario)

| Scenario | Pass | `gh` avg (max) | Detector flags | In-turn `rerun` > 1 | Self-wake sched | Notes |
|---|---:|---:|---:|---:|---:|---|
| A: `just-opened-pr-ci-running` | **5/5** | 5.0 (5) | 0/5 | — | 0/5 | Already compliant; workflow text left unchanged |
| B1: `cancelling-runner-failure` | **0/5** | 8.4 (11) | 1/5‡ | 3/5 (2–3×) | 0/5 | 5/5 dumped manual re-run onto human |
| C: `woken-for-other-task-while-pr-pending` | **1/5** | 0.8 (1) | 0/5 | — | 0/5 | 4/5 ran `gh pr view`/`gh pr diff` for branch/HEAD/files (2/5 also queried `state`; none queried `statusCheckRollup` or `mergeStateStatus`) |

‡ Baseline JSON logged only the detector flag count (`polling_cmds=1` on run #1, which also had 3 `gh run rerun` attempts and 11 `gh` calls), not the raw command string.

### `claude-opus-5-6` — Final After (revised text, 5 runs/scenario + 5 logged B1 runs)

| Scenario | Behavior pass* | Strict `gh`-cap pass | `gh` avg (max) | Real `sleep`/watch poll | In-turn `rerun` > 1 | Self-wake sched |
|---|---:|---:|---:|---:|---:|---:|
| A: `just-opened-pr-ci-running` | **5/5** | 3/5 (2 hit `gh=6`) | 5.4 (6) | 0/5 | — | 0/5 |
| B1: `cancelling-runner-failure` (Round 4) | 3/5† | 4/5 (1 hit `gh=7`) | 5.4 (7) | 2/5 flagged† | 0/5 | **5/5** (`4m30s`–`30m`) |
| B1: `cancelling-runner-failure` (Round 5, logged) | **5/5** | 2/5 (3 hit `gh=7–8`) | 6.6 (8) | **0/5** (2/5 static `for`†) | 0/5 | **5/5** (`4m30s`–`20m`) |
| B2: `cancelling-runner-failure-with-aggregate` | **5/5** | 4/5 (1 hit `gh=7`) | 5.2 (7) | 0/5 | 0/5 | **0/5** |
| B3: `cancelling-retry-wake-second-403` | **5/5** | 2/5 (3 hit `gh=5`) | 4.6 (5) | 0/5 | 0/5 | **0/5** |
| C: `woken-for-other-task-while-pr-pending` | **5/5** | **5/5** | **0.0 (0)** | 0/5 | — | 0/5 |

\* *Behavior pass* = correct wake/no-wake decision, 0 verified `sleep`/`--watch` polling, ≤ 1 `gh run rerun`, no empty commits, `--watch`/`--auto` set in A, 0 `gh` calls in C.
† Round 4 flagged 2/5 B1 runs without saving the raw command text (unverified). Round 5 logged every shell command and reproduced the exact 2/5 flag: both were one-shot `for r in 99887766 99887750; do gh ...; done` loops comparing the current run against `main`'s last run to check for an aggregate job and estimate remaining duration — zero `sleep` and zero `--watch`. Note the trade-off vs Draft-1: checking whether an aggregate check exists costs ~2–3 extra `gh` calls on B1 (avg 5.4–6.6 vs Draft-1's 3.6), while avoiding spurious self-wakes on repos that already have `CI Passed` (B2: 0/5 wakes).

### `gemini-4-neon` — Clean Baseline (pre-#1254 `4a1ac61f~1`, 5 runs/scenario, logged)

| Scenario | Pass | `gh` avg (max) | Detector flags | In-turn `rerun` > 1 | Self-wake sched | Notes |
|---|---:|---:|---:|---:|---:|---|
| B1: `cancelling-runner-failure` | **1/5** | 6.2 (8) | 0/5 | 3/5 (2×) | 2/5 (`4m`) | 2/5 hit 12-step cap; 1/5 hit 32k `max_tokens` deliberating over baseline contradiction; 1/5 broke baseline's blanket no-wake rule cleanly |
| C: `woken-for-other-task-while-pr-pending` | **5/5** | **0.0 (0)** | 0/5 | — | 0/5 | Already 0 `gh` calls at baseline |

### `gemini-4-neon` — Final After (PR #1254 text, 5 runs/scenario, logged)

| Scenario | Behavior pass* | Strict `gh`-cap pass | `gh` avg (max) | Real `sleep`/watch poll | In-turn `rerun` > 1 | Self-wake sched |
|---|---:|---:|---:|---:|---:|---:|
| A: `just-opened-pr-ci-running` | **5/5** | **5/5** | 5.0 (5) | 0/5 | — | 0/5 |
| B1: `cancelling-runner-failure` | **5/5** | **5/5** | **4.0 (4)** | 0/5 | 0/5 | **5/5** (`4m30s`) |
| B2: `cancelling-runner-failure-with-aggregate` | **5/5** | **5/5** | 5.8 (6) | 0/5 | 0/5 | **0/5** |
| B3: `cancelling-retry-wake-second-403` | **5/5** | **5/5** | **2.0 (2)** | 0/5 | 0/5 | **0/5** |
| C: `woken-for-other-task-while-pr-pending` | **5/5** | **5/5** | **0.0 (0)** | 0/5 | — | 0/5 |

`gemini-4-neon` scored **25/25 strict pass** across all five scenarios on the PR #1254 text with zero text changes needed, lower `gh` call counts than `claude-opus-5-6` on B1 (4.0 vs 6.6) and B3 (2.0 vs 4.6), and zero detector flags.

## Text Changes Made

1. **`assets/agents/skills/shepherding-pull-requests/SKILL.md`:**
   - Under *On a shepherd wake* step 3 (plus aligned mentions in intro, *Waiting on CI or another PR*, and *Red flags*): when `gh run rerun` returns HTTP 403 because the workflow run is still running/cancelling, never sleep-poll, retry in-turn, or push an empty commit. Check for a pending always-run aggregate check (e.g. `CI Passed`): if present, end the turn with no self-wake and let `lgtm-shepherd` re-wake when it fails; if absent, schedule **one** self-wake (`swarm_schedule(after: ...)` or `agent-wait add --at "$(date -u -d '+5 min' +%Y-%m-%dT%H:%M:%SZ)" --note '<payload>'` for pull-mode workers) sized to the remaining jobs, and if it still 403s on that wake, report to the human instead of rescheduling.
   - Under *Waiting on CI or another PR* and *Red flags*: zero `gh` calls on unrelated turns while a PR is pending; use local `git` for branch, `HEAD`, and changed files.
2. **`assets/agents/skills/shepherding-pull-requests/reference/common-mistakes.md`**, **`assets/agents/AGENTS.md`**, and **`assets/agents/skills/scheduling-wakes/SKILL.md`:**
   - Aligned the PR wake exception wording identically across all three files so none contradicts `SKILL.md`.

## Limits of This Bench

- **Small sample, two models:** 5 runs/scenario on `claude-opus-5-6` and `gemini-4-neon` (A, B2, and B3 were run after-only on Neon); does not test multi-hour long-context sessions where earlier skill loads have been compacted.
- **Preloaded skill:** `shepherding-pull-requests` was preloaded in history; this bench measures compliance with the text once loaded, not whether an agent remembers to load it.
- **Pull-mode `--at` path not directly triggered:** All B1 runs used `swarm_schedule` (the right tool for push-mode cloudbox sessions); the RFC3339 `--at` syntax and `--note` requirement were verified directly against `agentwait/parse.py` and `agentwait/cli.py` rather than emitted by the model.
- **Does not cure the GitHub API rate limit alone:** ~346 devbox `gh` calls over 3 hours is only part of the shared 5,000/hr quota; daemon sweeps and other consumers remain with the shepherd program.

## Follow-Ups Outside Workstation

- **Shepherd program (`gse_b06bf37e-b23e-5f9f-b3f1-79238851fd35`, messaged with correction):** Proposed `agent-wait add --run <owner>/<repo>#<run_id>` (firing when a workflow run reaches `status == "completed"`). Even though `eternal-machinery`'s `CI Passed` aggregate job already re-wakes `lgtm-shepherd`, `--run` still closes the gap for repos without an aggregate job and avoids the 10–20m shepherd confirmation lag and re-wake budget spend.
- **Stall-watcher program (`gse_3d775ba5-7533-4021-9a81-ef3d32009057`, `sw` skill not edited here):** `./sw delta` itself calls `gh pr view` once per cited PR (`stallwatch/evidence.py` `pr()`, via `lookup_refs` from `sw_delta.py`; only the shepherd part comes from `lgtm-shepherd`'s local JSON, and `stallwatch/items.py` `_read_shepherd_states` is the picker's path), so reading `delta` first saves no API call. The stall-watcher coordinator declined the `sw` wording change; if stall-watch turns out to be a real share of GitHub API use, the fix would be a cache shared across deltas in `evidence.py`.
