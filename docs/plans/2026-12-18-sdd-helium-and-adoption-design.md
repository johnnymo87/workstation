# Subagent-Driven Development: Gemini Helium Evaluation, Usage Baseline, and Adoption Proposal

**Date:** 2026-12-18
**Status:** Proposal — awaiting decision (no default model or workflow changes have been applied)
**Bead:** `workstation-aty9.1` (epic `workstation-aty9`)

## Executive Summary

Three questions were evaluated for `workstation`'s subagent-driven development (SDD) workflow (`delegate` with `source: implementer | spec-reviewer | code-reviewer`):

1. **Gemini Helium (`gemini-helium`) for SDD:** **Recommended after a 3-point goose compatibility patch and a 6–10 task A/B benchmark.** `gemini-helium` is GA on Vertex AI (`global` and `us`) today (2026-12-18, verified live via publisher model metadata HTTP 200). Critically, the current SDD model on `gcp_vertex_ai` (`gemini-3.8-flash`) loses its 50% introductory discount on **2027-01-01** (13 days from now), doubling from `$0.75/$3.75/$0.075` to `$1.50/$7.50/$0.15` per 1M input/output/cache-read tokens. `gemini-helium` is priced at `$1.50/$7.50/$0.075` — **half** of post-Jan-1 `gemini-3.8-flash`'s cache-read rate on a workload that is **96.3% cache reads**. Even with zero token reduction, Helium is **29% cheaper** than post-Jan-1 `gemini-3.8-flash` (`$4.05` vs `$5.72`/run); with conservative 30% turn/token savings, it is **~50% cheaper** (`~$2.84`/run) while scoring ahead of both Gemini 4 Hydrogen and Claude Sonnet 5.5 on AA Index v5.1, SWE-sweep, Agents' Last Exam, and GraphWalks. **Blocker:** `goose` 1.63.0 has two prefix-matching bugs (`uses_thinking_level` and `known_location`) and no canonical catalog entry for `gemini-helium` — wiring it before patching goose silently breaks `thinking_effort` and CLI/fallback location routing.
2. **Current SDD usage:** **Near-zero in steady state.** Across the last 3 full post-cutover weeks on goose (`2026-W48` through `2026-W50`, Nov 30 – Dec 18), `implementer` was used in **7 of 278 PR-opening sessions (2.5%)** and **7 of 246 multi-commit sessions (2.8%)**. `spec-reviewer` and `code-reviewer` were used in **0 of 278 sessions (0.0%)** — they have not been invoked once since the `2026-W46` bring-up week. By contrast, `adversarial-reviewer` was used in **~100%** of PR-opening sessions. Across `2026-W47`–`W50`, `claude-opus-5-5` PR sessions used SDD at **17.6% (9/51)** vs `gemini-4-neon` PR sessions at **1.7% (5/290)** — a **10x gap** coinciding with the Nov 30 default switch to Neon.
3. **Why SDD is skipped & how to encourage it:** Four compounding causes: (a) Neon leads rarely invoke SDD unprompted, and delegating from Neon to `gemini-3.8-flash` (median **148 turns**, **20.7 min**, **17.6%** hitting `max_turns=250`) feels like a slow downgrade; (b) `writing-plans/SKILL.md` hardcodes `REQUIRED SUB-SKILL: Use superpowers:executing-plans` and ends with an interactive human prompt that fails in headless `acp` sessions; (c) unlike `adversarial-reviewer`, SDD has no trigger in `AGENTS.md` or coordinator prompts; (d) running 2 per-task Flash reviewers plus a final reviewer plus a mandatory pre-PR Opus `adversarial-reviewer` is perceived as redundant ceremony.

### Decision Summary (Accept / Reject Independently)

| ID | Proposal | Scope | Gate / Prerequisite |
|----|----------|-------|---------------------|
| **R1** | Patch `goose` for `gemini-helium`, run 6–10 task A/B benchmark, then switch `gcp_vertex_ai` SDD roles (`implementer`, `spec-reviewer`, `code-reviewer`) from `gemini-3.8-flash` to `gemini-helium` before 2027-01-01 | `goose` fork + `workstation` + `aigateway` | Patch `goose` first; switch default only if A/B passes acceptance bar |
| **R2** | Add `Superpowers Overrides` rows in `assets/agents/AGENTS.md`: default `writing-plans` handoff to SDD (not `executing-plans`), define a clear ≥3-task trigger, and streamline per-task review to `implementer` + `spec-reviewer` (deferring deep code quality review to mandatory pre-PR Opus `adversarial-reviewer`) | `workstation` (`assets/agents/AGENTS.md`) | None (can ship immediately) |
| **R3** | Add a coordinator standing order for multi-task implementation workers to use SDD (matching how `adversarial-reviewer` is mandated today) | `eng-agent-platform` coordinator prompts | None (best paired with R1 + R2) |
| **R4** | Add weekly SDD rate tracking to existing spend/scorecard telemetry (no hard pre-commit block) | `workstation` (`pkgs/worker-scorecard` or `pkgs/llm-ledger`) | None |
| **R5** | Keep `devbox` (`provider = "anthropic"`) SDD roles on `claude-sonnet-5-5` | No change | — |

---

## Part 1: Evaluating Gemini Helium for SDD Roles

### Current Role Architecture

`pkgs/goose-roles/default.nix` generates `~/.config/goose/subagent-roles/roles/*.yaml` from `assets/agents/roles/*.md` via `gen_goose_roles.py`, deployed as a single directory symlink by `users/dev/goose-roles.nix`:

- **Opus-tier roles** (`oracle`, `adversarial-reviewer`, plus twins in `users/dev/agent-twin-models.nix`): pinned to `claude-opus-5-5` on both `gcp_vertex_ai` (cloudbox, Mac) and `anthropic` (devbox).
- **Sonnet-tier / SDD roles** (`implementer`, `spec-reviewer`, `code-reviewer`):
  - On `gcp_vertex_ai` (cloudbox + Mac): currently pinned to **`gemini-3.8-flash`**, `thinking_effort: high`, `max_turns: 250` (`implementer`) / `80` (read-only reviewers).
  - On `anthropic` (devbox): pinned to **`claude-sonnet-5-5`** (no Vertex/Gemini route on devbox).

### Gemini Helium Capabilities & Benchmarks

From Google's 2026-12-18 announcement (*Introducing Gemini Helium*) and the Vertex AI model page (`cloud.google.com/vertex-ai/generative-ai/docs/models/gemini/helium`):

- **Model ID:** `gemini-helium` (note: no `4-` prefix; GA 2026-12-18).
- **Context & output:** 1,048,576-token unified window (input + thinking + output); up to 65,536 tokens per single segment (extendable via long decodes).
- **Thinking control:** Five `thinkingLevel` settings: `MINIMAL`, `LOW`, `MEDIUM`, `HIGH` (default), `XHIGH`. Setting `thinking_budget` returns **HTTP 400 (`INVALID_ARGUMENT`)**.
- **Caching:** Implicit context caching only (automatic **95% read discount** on shared prefixes ≥4,096 tokens, durable caching on by default). Explicit caching is not supported.
- **Sampling parameters:** `temperature` (1.0), `topP` (0.95), `topK` (64), `candidateCount` (1) are fixed; custom values are ignored.
- **Tool-use & discipline claims (Google evals + early-access partners):**
  - Over 40% fewer output tokens than Gemini 4 Hydrogen at default thinking; 20–30% lower live coding cost at `MEDIUM` thinking; up to 2x faster coding turns at `XHIGH`.
  - 54% fewer repeat file reads, >50% fewer unrequested actions, 40% fewer developer edit cancellations/reverts vs Hydrogen in internal live coding tests; coding shortcuts dropped from 3.2% to 1.2%.
  - Continua AI blind eval (1,400+ software verification & code-review cases): `gemini-helium` at `LOW` thinking beat Hydrogen on accuracy and speed (`0.975` ROC-AUC on disputed review adjudication, 1.5s/call) — directly relevant to `spec-reviewer` and `code-reviewer`.

| Benchmark | Gemini Helium | Gemini 4 Hydrogen | GPT-6.1 Terra | Claude Sonnet 5.5 |
|---|---:|---:|---:|---:|
| AA Index v5.1 | **55** | 50 | 47 | 52 |
| SWE-sweep (mini-SWE) | **9.1%** | 5.3% | 6.2% | 6.1% |
| SWE-sweep (Antigravity CLI) | **18.9%** | 13.5% | — | — |
| Terminal-Bench 4.1 (cheating-adj.) | 60.0% | 59.7% | 53.3% | **63.9%** |
| Agents' Last Exam v1.1 (ALE Claw) | **74.3%** | 67.3% | 65.0% | 68.8% |
| AutomationBench v1.5 (Pass^5) | **52.0%** | 44.0% | 24.0% | 35.0% |
| GraphWalks (256k–1M, BFS F1) | **86.8%** | 58.5% | 76.0% | 77.9% |
| HLE-Diamond | **64.7%** | 58.8% | 47.3% | 53.3% |

*Source: Google DeepMind eval table (`gemini-helium__evals__table.gif`), 2026-12-18. All numbers are vendor-reported and must be validated on our own repos before switching defaults.*

### Pricing & the 2027-01-01 Cliff

Per-1M token rates on Vertex AI `global` (non-global regions add +10%):

| Model | Effective Window | Input | Output (incl. thinking) | Cache Read | Cache Write |
|---|---|---:|---:|---:|---:|
| `gemini-3.8-flash` (current) | through 2026-12-31 (intro) | $0.75 | $3.75 | $0.075 | $0.00 |
| **`gemini-3.8-flash` (current)** | **from 2027-01-01 (standard)** | **$1.50** | **$7.50** | **$0.150** | **$0.00** |
| **`gemini-helium`** | **from 2026-12-18** | **$1.50** | **$7.50** | **$0.075** | **$0.00\*** |
| `gemini-4-neon` (lead default) | current | $3.00 | $15.00 | $0.150 | $0.00\* |
| `claude-sonnet-5-5` (devbox) | current | $2.00 | $10.00 | $0.100 | $2.50 |
| `claude-opus-5-5` (reviewers) | current | $4.00 | $20.00 | $0.200 | $5.00 |

*\*Vertex pricing lists a cache-write rate (`$1.875/1M` for Hydrogen/Helium, `$3.75/1M` for Neon) effective 2027-01-12, but Vertex implicit caching does not currently emit cache-write token counts in `usageMetadata`. Watch billing/gateway telemetry after 2027-01-12.*

**Unit economics on actual cloudbox `implementer` runs (verified from `sessions.db`, N=91 runs):**
- Mean tokens per `implementer` run: **23.13M total input** = **22.27M cache read (96.3%)** + **0.85M uncached input**, and **146.5K output**.
- Because cache reads dominate total spend on multi-turn agent loops, Helium's **95% cache-read discount (`$0.075`) vs post-Jan-1 `gemini-3.8-flash`'s 90% discount (`$0.15`)** flips the economics decisively:

| Scenario (per average `implementer` run) | Uncached In | Output | Cache Read | Total / Run | vs Post-Jan-1 3.8-Flash |
|---|---:|---:|---:|---:|---:|
| `gemini-3.8-flash` today (intro, ends Dec 31) | $0.64 | $0.55 | $1.67 | **$2.86** | -50% (expires in 13d) |
| `gemini-3.8-flash` from 2027-01-01 (standard) | $1.28 | $1.10 | $3.34 | **$5.72** | baseline |
| `gemini-helium` (0% efficiency gain — worst case) | $1.28 | $1.10 | $1.67 | **$4.05** | **-29%** |
| `gemini-helium` (30% fewer turns/tokens — conservative) | $0.89 | $0.77 | $1.17 | **$2.83** | **-51%** |

For `spec-reviewer` (mean 105K in / 2.3K out, 6.4 turns, 27s) and `code-reviewer` (mean 163K in / 5.1K out, 9.2 turns, 50s), a Helium review costs **~$0.06–$0.12/run** — negligible compared to a single Opus turn.

### Availability, Routing & Blocking Goose Prerequisites

- **Vertex AI availability (verified):** `GET https://aiplatform.googleapis.com/v1beta1/publishers/google/models/gemini-helium` with ADC + `x-goog-user-project` returned **HTTP 200** (`launchStage: "GA"`, `global` and `us` multi-region) on cloudbox on 2026-12-18.
- **Cloudbox routing (`cfp` + `aigateway`):** `goose-serve` sets `GCP_VERTEX_GEMINI_HOST=http://127.0.0.1:8789` when `/var/lib/aigateway/enabled` exists. `cfp` routes `gemini-4-neon` to the Enterprise seat (`agy`) and passes all other Gemini models through to `aigateway` (`127.0.0.1:8080`) -> Vertex. `gemini-helium` will flow through cleanly with tokens recorded in `gateway_request_log` and `total_dollars = NULL` until `PriceTable.kt` adds a `gemini-helium` row.
- **Mac routing:** `goose-serve` routes `gcp_vertex_ai` Gemini directly to Vertex (`global`).
- **Devbox:** Uses `provider = "anthropic"` (no GCP/Vertex); `gen_goose_roles.py` explicitly rejects `gemini-*` on non-`gcp_vertex_ai` providers. Keep devbox on `claude-sonnet-5-5`.

**Three blocking prerequisites verified in `goose` 1.63.0 source** (must be fixed before wiring `gemini-helium`):

1. **`uses_thinking_level("gemini-helium")` returns `false`** (`crates/oi-kit-provider-types/src/formats/google.rs:929`):
   The helper strips `"gemini-"` and parses leading ASCII digits for `major >= 3`. Because `"gemini-helium"` has no leading digit, it returns `false`. Consequences:
   - `settings.thinking_effort: high` (and `medium` / `low` / `xhigh`) is **silently ignored**.
   - `ThinkingEffort::Off` emits `thinking_budget: 0`, which returns **HTTP 400 (`INVALID_ARGUMENT`)** on `gemini-helium`.
   - `format_messages(..., nested_function_response_media: false)` disables multimodal media parts inside `FunctionResponse`.
   - **Fix:** Match `"gemini-helium"` (or non-legacy `gemini-` names without a `1.`/`2.` major prefix) as `uses_thinking_level == true`, and add unit tests.
2. **`GcpVertexAIModel::known_location()` returns `Iowa` (`us-central1`)** (`crates/goose/src/providers/formats/gcpvertexai.rs:116`):
   Only `name.starts_with("gemini-3")` maps to `GcpLocation::Global`; everything else falls back to `GcpLocation::Iowa`. `us-central1` is **not a supported region** for `gemini-helium` (`global` and `us` only). In `goose-serve.service`, `GCP_LOCATION=global` masks this, but CLI runs and fallback retries hit `us-central1` and fail.
   - **Fix:** Route `gemini-3*`, `gemini-4*`, and `gemini-helium*` to `GcpLocation::Global`.
3. **Missing canonical model catalog entry** (`crates/oi-kit-provider-types/src/canonical/data/canonical_models.json`):
   Without an entry for `gemini-helium`, goose does not know its `1,048,576` context limit or its 5 `reasoning_efforts` (`minimal`, `low`, `medium`, `high`, `xhigh`).

### Wiring Checklist (Once Goose Is Patched & Benchmark Passes)

1. **`goose` fork:** Land the 3 fixes above and bump the pinned `goose` package in `workstation`.
2. **`workstation`:**
   - `pkgs/goose-roles/default.nix`: change `gcp_vertex_ai` default `sonnetModel` from `"gemini-3.8-flash"` to `"gemini-helium"` (and update `pkgs/goose-roles/test_gen_goose_roles.py`). Optionally test `thinking_effort: medium` for `implementer` and `low` for `spec-reviewer`/`code-reviewer` if the A/B favors them (currently all roles share `ROLE_THINKING_EFFORT = "high"` in `gen_goose_roles.py`).
   - `users/dev/honk-models.nix`: add `{ id = "gemini-helium"; name = "Gemini Helium"; }` under `providers.gcp_vertex_ai`.
   - `pkgs/oc-cost/oc_cost.py`, `pkgs/oc-tags/oc_tags.py` (consumed by `pkgs/llm-ledger`), `pkgs/worker-scorecard/worker_scorecard.py`: add `gemini-helium` rate table (`1.50 / 7.50 / 0.075`).
3. **`aigateway` (monorepo):** Add `gemini-helium` to `PriceTable.kt` + `PriceTableTest`, rebuild and deploy `server.jar`.

### Pre-Switch A/B Benchmark Protocol

Before changing the default `sonnetModel` (target: before 2027-01-01):

1. **Sample:** Select 8 real self-contained tasks from recent multi-commit PRs (4 from `workstation` Nix/Python, 4 from application/service repos), each with a clear task spec and deterministic test command.
2. **Arms:** Replay each task in a fresh throwaway worktree (`mktemp -d`) using `delegate(source: "implementer")` with:
   - Arm A (baseline): `gemini-3.8-flash` (`thinking_effort: high`)
   - Arm B: `gemini-helium` (`thinking_effort: high`)
   - Arm C: `gemini-helium` (`thinking_effort: medium`)
   Also run `spec-reviewer` on the resulting diffs at `high` vs `low` thinking to verify review precision/recall.
3. **Metrics:** (a) tests pass on first handoff, (b) Opus `adversarial-reviewer` verdict on the diff (spec compliance + bugs), (c) assistant turns, (d) wall-clock duration, (e) `max_turns=250` hits, (f) dollar cost at post-Jan-1 list rates, (g) tool-schema / HTTP 4xx errors.
4. **Decision rule:** Switch the `gcp_vertex_ai` SDD default to `gemini-helium` (at the winning effort level) if it achieves ≥ baseline pass rate, ≤0.75x median turns/duration, 0 schema/API errors, and ≤$4.00/run.

---

## Part 2: Measuring SDD Usage (8-Week Baseline)

### Data Sources & Verification Status

| Fact / Metric | Source | Status |
|---|---|---|
| Goose subagent counts, recipe titles, turns, tokens, durations, parent sessions (`2026-W43`–`W50`) | `~/.local/share/goose/sessions/sessions.db` (`?mode=ro`) | **Verified** |
| Goose PR-opening sessions (`gh pr create`), multi-commit sessions (`>=2 git commit`), `load_skill` calls | `~/.local/share/goose/sessions/sessions.db` (`messages.content_json`) | **Verified** (tool-call text proxy; cross-checked against 418 `shepherding-pull-requests` loads) |
| Weekly OpenCode vs Goose session volume & `gemini-3.8-flash` spend | `/var/lib/llm-ledger/ledger.db` (`hourly`, `session_program`, `tool_session_hourly`) | **Verified** |
| Per-request latency, token mix, and error rates (`gemini-3.8-flash`, `gemini-4-neon`, `claude-opus-5-5`) | `aigateway` Postgres `gateway_request_log` (read-only `SELECT`) | **Verified** |
| Pre-goose-cutover (`2026-W43`–`W46`) OpenCode SDD role breakdown | `ledger.db` + `gateway_request_log` `gemini-3.8-flash` traffic | **Inferred** (OpenCode's `opencode.db` is retired; `gemini-3.8-flash` spend in W43–W46 includes SDD plus non-SDD Flash roles, so per-role OpenCode SDD counts cannot be verified directly) |

### 8-Week SDD Usage Table (`2026-W43` to `2026-W50`, Cloudbox)

Weeks are Monday-start (`strftime('%Y-W%W')`). `2026-W50` covers Mon Dec 14 through Fri Dec 18 12:56 ET (partial week).

| Week (Mon) | Era | OC Sess | Goose Sess | Goose Active | PR Sess | Multi-Commit (`>=2`) | Plan Skill Loads | `impl` Parents | `spec` Parents | `code` Parents | `adv` Parents (control) | **SDD / PR** | **SDD / MultiC** | Flash $ (all) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `W43` (Oct 26) | OpenCode | 642 | 36 | 18 | 0 | 1 | 0 | 0 | 0 | 0 | 0 | — | 0.0% | $225 |
| `W44` (Nov 02) | OpenCode | 687 | 51 | 28 | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0.0% | 0.0% | $394 |
| `W45` (Nov 09) | OpenCode | 655 | 111 | 95 | 1 | 6 | 0 | 0 | 0 | 0 | 0 | 0.0% | 0.0% | $446 |
| `W46` (Nov 16) | Bring-up\* | 999 | 255 | 149 | 10 | 13 | 2 | 5 | 4 | 2 | 10 | 30.0% | 38.5% | $1,255 |
| `W47` (Nov 23) | Transition | 457 | 419 | 220 | 63 | 47 | 0 | 7 | 0 | 0 | 54 | 11.1% | 14.9% | $292 |
| **`W48` (Nov 30)** | **Goose+Neon** | **64** | **601** | **276** | **119** | **106** | **0** | **2** | **0** | **0** | **121** | **1.7%** | **1.9%** | **$46** |
| **`W49` (Dec 07)** | **Goose+Neon** | **6** | **571** | **264** | **102** | **87** | **0** | **4** | **0** | **0** | **107** | **3.9%** | **4.6%** | **$155** |
| **`W50` (Dec 14†)** | **Goose+Neon** | **0** | **389** | **162** | **57** | **53** | **2** | **1** | **0** | **0** | **59** | **1.8%** | **1.9%** | **$9** |

*\*`W46` includes SDD bring-up and probe sessions (`sdd-goose-probe`, `effort-probe`, `gtest`) — all 7 `spec-reviewer` and 6 `code-reviewer` runs in goose history occurred during `W46`.*
*†`W50` is partial (through Fri Dec 18 12:56 ET).*

### Key Empirical Findings

1. **Steady-state SDD adoption (`W48`–`W50`) is ~2.5% of PRs (and 0% for reviewers):**
   - `implementer`: **7 / 278 PR-opening sessions (2.5%)**, **7 / 246 multi-commit sessions (2.8%)**.
   - `spec-reviewer`: **0 / 278 (0.0%)**.
   - `code-reviewer`: **0 / 278 (0.0%)**.
   - Full textbook SDD (`implementer` + `spec-reviewer` + `code-reviewer`): **0 / 278 (0.0%)**.
   - Control (`adversarial-reviewer`): **287 parent sessions across 278 PR-opening sessions (~100%)** — proving that subagent delegation itself works reliably and agents follow mandatory gates.
2. **10x gap between Opus and Neon leads (`W47`–`W50`, N=341 PR sessions, all `acp`):**
   - `claude-opus-5-5` PR sessions: **9 / 51 used SDD (17.6%)**.
   - `gemini-4-neon` PR sessions: **5 / 290 used SDD (1.7%)**.
   - SDD collapsed on the exact week (`W48`, Nov 30) that `gemini-4-neon` became the default model.
3. **`implementer` on `gemini-3.8-flash` is slow and frequently hits `max_turns` (N=91):**
   - Turns: **median 148**, p75 = 222, p90 = 251, max = 322; **16 / 91 (17.6%) hit or nearly hit `IMPLEMENTER_MAX_TURNS = 250`**.
   - Wall-clock duration: **median 20.7 min (1,243s)**, p90 = **58.5 min (3,509s)**, max = 115.6 min.
   - Per-request gateway latency (`gemini-3.8-flash` since Nov 23, N=26,843): p50 = 3.29s, p90 = 13.22s, error rate = 0.011% (3 errors). The slowness is **turn-count inflation**, not per-call latency — consistent with Google's finding that Helium cuts repeat file reads by 54%.
4. **Heavy program concentration:** Of 104 SDD subagent runs across `W46`–`W50`, 95 (91%) came from just three public tooling programs (`lgtm`: 38, `goose`: 37, `stall-watcher`: 20); one single session accounted for 27 of the 41 `implementer` runs in `W49`. Across all other programs, SDD usage is effectively 0%.

### Reproducible Measurement Script

Run read-only on cloudbox to regenerate the weekly table (and track post-change lift):

```bash
python3 - <<'PY'
import sqlite3, json
from collections import defaultdict

START = "2026-10-26"
g = sqlite3.connect("file:/home/dev/.local/share/goose/sessions/sessions.db?mode=ro", uri=True)
l = sqlite3.connect("file:/var/lib/llm-ledger/ledger.db?mode=ro", uri=True)

active = {
    r[0]: {"wk": r[1], "type": r[2], "model": r[3]}
    for r in g.execute("""
        SELECT s.id, strftime('%Y-W%W', s.created_at), s.session_type,
               COALESCE(json_extract(s.model_config_json, '$.model_name'), '')
        FROM sessions s
        WHERE s.created_at >= ? AND s.session_type IN ('user', 'acp')
          AND EXISTS (SELECT 1 FROM messages m WHERE m.session_id = s.id AND m.role = 'assistant')
    """, (START,))
}

def matching(pat):
    return {r[0] for r in g.execute("""
        SELECT DISTINCT m.session_id FROM messages m JOIN sessions s ON s.id = m.session_id
        WHERE s.created_at >= ? AND s.session_type IN ('user', 'acp')
          AND m.role = 'assistant' AND m.content_json LIKE ?
    """, (START, pat))}

pr_sids = matching('%gh pr create%')
mc_sids = {r[0] for r in g.execute("""
    SELECT m.session_id FROM messages m JOIN sessions s ON s.id = m.session_id
    WHERE s.created_at >= ? AND s.session_type IN ('user', 'acp')
      AND m.role = 'assistant' AND m.content_json LIKE '%git commit%'
    GROUP BY m.session_id HAVING count(*) >= 2
""", (START,))}

sub_by_parent = defaultdict(list)
for pid, title in g.execute("""
    SELECT parent_session_id, COALESCE(json_extract(recipe_json, '$.title'), '')
    FROM sessions WHERE created_at >= ? AND parent_session_id IS NOT NULL
""", (START,)):
    sub_by_parent[pid].append(title)

print("Week     | Active  PRs MultiC | ImplP SpecP CodeP  AdvP | SDD/PR  SDD/MC")
for wk in sorted({v["wk"] for v in active.values()}):
    sids = {sid for sid, v in active.items() if v["wk"] == wk}
    prs, mcs = sids & pr_sids, sids & mc_sids
    impl_p = {s for s in sids if "implementer" in sub_by_parent[s]}
    spec_p = {s for s in sids if "spec-reviewer" in sub_by_parent[s]}
    code_p = {s for s in sids if "code-reviewer" in sub_by_parent[s]}
    adv_p  = {s for s in sids if any(t.startswith("adversarial-reviewer") for t in sub_by_parent[s])}
    sdd = impl_p | spec_p | code_p
    r_pr = f"{100*len(sdd & prs)/len(prs):5.1f}%" if prs else "   -  "
    r_mc = f"{100*len(sdd & mcs)/len(mcs):5.1f}%" if mcs else "   -  "
    print(f"{wk:8s} | {len(sids):6d} {len(prs):4d} {len(mcs):6d} | {len(impl_p):5d} {len(spec_p):5d} {len(code_p):5d} {len(adv_p):5d} | {r_pr:>6s} {r_mc:>7s}")
PY
```

---

## Part 3: Why SDD Gets Skipped & Concrete Proposals to Encourage It

### Root-Cause Diagnosis

1. **Model-tier mismatch + Neon behavioral gap:** When Opus ($4/$20) led and Flash ($0.75/$3.75) implemented, delegation had a clear 5x cost incentive and Opus leads invoked SDD 17.6% of the time. Under Neon ($3/$15, often on the flat-rate Enterprise seat), delegating to `gemini-3.8-flash` (median 148 turns / 20.7 min, 17.6% hitting `max_turns`) feels slower and weaker than coding directly in the lead, and Neon leads only invoke SDD 1.7% of the time without an explicit rule.
2. **Upstream `writing-plans` actively steers away from SDD:** `writing-plans/SKILL.md` mandates `> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans` in every plan header and ends by asking the human to choose between SDD and `executing-plans`. Because 100% of `W47`–`W50` PR sessions are headless `acp` sessions, there is no human to choose — and `AGENTS.md` has no `Superpowers Overrides` row redirecting `writing-plans` to SDD.
3. **No mandatory trigger (contrast with `adversarial-reviewer`):** `adversarial-reviewer` achieves ~100% adoption because `shepherding-pull-requests` and coordinator standing orders make it an explicit gate. SDD is mentioned only as a tool-mapping table under `AGENTS.md` ("Executing a plan") with no rule for *when* to use it.
4. **Per-task review ceremony overlaps with pre-PR `adversarial-reviewer`:** Textbook SDD calls for 3 subagents per task (`implementer` + `spec-reviewer` + `code-reviewer`) + a final `code-reviewer`, on top of our mandatory pre-PR Opus `adversarial-reviewer`. Even the few sessions that dispatch `implementer` skip `spec-reviewer` and `code-reviewer` 100% of the time.

### Concrete, Testable Proposals

#### R1: Upgrade SDD Execution Model to `gemini-helium` (After Goose Patch + A/B)
- **Change:** Land the 3 goose compatibility fixes (`uses_thinking_level`, `known_location`, canonical catalog), run the 8-task A/B benchmark, and switch `gcp_vertex_ai` SDD roles (`implementer`, `spec-reviewer`, `code-reviewer`) to `gemini-helium` before 2027-01-01.
- **Why it encourages SDD:** Eliminates the "Flash is too slow / flails for 148 turns" penalty and cuts post-Jan-1 cost by 29–51%.
- **How we measure success (3 weeks post-switch):**
  - Median `implementer` turns drops from **148 -> <90**; median duration drops from **20.7m -> <10m**.
  - `max_turns` (`>=245`) hit rate drops from **17.6% -> <5%**.
  - Mean cost per `implementer` run stays **≤$3.50** (vs $5.72 projected for `gemini-3.8-flash` on Jan 1).

#### R2: Add `Superpowers Overrides` for `writing-plans` & Right-Sized SDD in `assets/agents/AGENTS.md`
- **Change:** Add two rows to the existing `Superpowers Overrides` table in `assets/agents/AGENTS.md`:
  1. **`writing-plans` header & handoff:** Override the upstream `REQUIRED SUB-SKILL: Use superpowers:executing-plans` header and interactive human prompt. In autonomous/headless sessions (and by default unless the user asks for a separate session), execute plans with `subagent-driven-development` (`delegate` with `source: "implementer"`).
  2. **Right-sized SDD trigger & streamlined two-layer review:**
     - *When to use SDD:* Any implementation with **≥3 independent tasks/files** or a written plan under `docs/plans/` uses SDD (`implementer` per task). Single-file fixes, config one-liners, and tightly coupled 1–2 edit tasks do **not** need SDD.
     - *Review split:* Dispatch `spec-reviewer` (fast/cheap Helium, ~$0.08/run, <1m) after each `implementer` task to catch missing requirements or scope creep immediately; reserve deep code-quality and adversarial review for the single mandatory pre-PR Opus `adversarial-reviewer` (from `shepherding-pull-requests`), calling `code-reviewer` per-task only on high-risk or multi-module tasks.
- **How we measure success (3 weeks post-deploy):**
  - Weekly `SDD / MultiC` rises from **2.8% -> ≥20%**.
  - `spec-reviewer / implementer` parent ratio rises from **0% -> ≥50%**.
  - `writing-plans` / `subagent-driven-development` skill loads rise above the current ~0–2/week baseline.

#### R3: Add an SDD Standing Order to Coordinator Worker Launch Prompts
- **Change:** In `eng-agent-platform` coordinator launch templates (where `adversarial-reviewer` is already mandated), add one line for implementation workers: *"For work with ≥3 independent tasks or a written plan, execute via SDD (`delegate` with `source: implementer` + `spec-reviewer` per task) rather than editing everything in the lead's context."*
- **Why it works:** Directly closes the 10x Neon-vs-Opus behavioral gap on `acp` workers (which are 100% of PR-opening sessions) using the same mechanism that drove `adversarial-reviewer` to ~100%.
- **How we measure success (3 weeks post-deploy):**
  - `gemini-4-neon` `acp` PR-opening sessions using SDD rises from **1.7% (5/290) -> ≥20%** overall (and **≥30%** on multi-commit PRs).
  - Track via `worker-scorecard` / pre-PR `adversarial-reviewer` finding rates whether SDD PRs need fewer fixup rounds before merge.

#### R4: Weekly SDD Telemetry (Visibility, Not a Hard Gate)
- **Change:** Add a compact weekly SDD line (`SDD/PR %`, `SDD/MultiC %`, `spec-reviewer %`, median `implementer` turns & duration) to the existing weekly spend/scorecard report using the Part 2 query.
- **Explicit non-goal:** Do **not** add a hard pre-commit or pre-PR block requiring SDD — small bugfixes, config tweaks, and docs PRs are legitimately single-session work, and a hard gate would create busywork.
- **How we measure success:** Weekly numbers are visible without ad-hoc SQL queries, letting us verify whether R1–R3 move the needle and revert any rule that adds latency without quality gains.

#### R5: Keep Devbox on `claude-sonnet-5-5`
- **Change:** None. Devbox uses `provider = "anthropic"` (no Vertex/Gemini route) and `claude-sonnet-5-5` is already competitive on Terminal-Bench 4.1 (63.9%). Revisit only if devbox gains a Gemini API key.
