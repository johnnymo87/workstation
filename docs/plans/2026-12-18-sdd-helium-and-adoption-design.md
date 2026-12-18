# Subagent-Driven Development: Gemini Helium Evaluation, Usage Baseline, and Adoption Proposal

**Date:** 2026-12-18
**Status:** Accepted (2026-12-18) — executing under epic `workstation-aty9.2` (R1–R5 accepted; `agy`-first routing folded in below)
**Bead:** `workstation-aty9.1` (design, closed) → `workstation-aty9.2` (implementation epic)

## Executive Summary

Three questions were evaluated for `workstation`'s subagent-driven development (SDD) workflow (`delegate` with `source: implementer | spec-reviewer | code-reviewer`):

1. **Gemini Helium (`gemini-helium`) for SDD:** **Recommended after patching `goose` and running a 3-arm A/B benchmark (including `gemini-4-hydrogen`).** `gemini-helium` is GA on Vertex AI (`global` and `us`) today (2026-12-18, verified live via publisher model metadata HTTP 200). On **2027-01-01** (14 days from now), the current `gcp_vertex_ai` SDD model (`gemini-3.8-flash`) loses its 50% introductory discount, doubling from `$0.75/$3.75/$0.075` to `$1.50/$7.50/$0.15` per 1M input/output/cache-read tokens. Both `gemini-helium` and `gemini-4-hydrogen` are priced at `$1.50/$7.50/$0.075` — **half** of post-Jan-1 `gemini-3.8-flash`'s cache-read rate on a workload that is **96.3% cache reads**. Even with zero efficiency gain, Helium/Hydrogen are **29% cheaper** than post-Jan-1 Flash (`$4.04` vs `$5.71`/run); with a conservative 30% token reduction, Helium is **50% cheaper** (`$2.83`/run) while leading Hydrogen and Claude Sonnet 5.5 on vendor coding/agentic benchmarks.
   - **Critical goose blocker:** `goose` 1.63.0 lacks a `canonical_models.json` entry for `gemini-helium`, which causes `context_limit()` to fall back to **128K** (forcing constant compaction on ~155K avg input/call) and `max_output_tokens()` to fall back to **4,096** (truncating `HIGH`-thinking replies). Additionally, `uses_thinking_level("gemini-helium")` returns `false`, silently ignoring non-default `thinking_effort` levels (blocking `medium`/`low` A/B arms).
   - **Zero-patch alternative:** `gemini-4-hydrogen` has identical pricing, is already in `honk-models.nix` and `goose`'s canonical catalog (1M context, 65K output, `xhigh`), and passes `uses_thinking_level`. Including Hydrogen as an A/B arm decouples beating the Jan-1 price cliff from rushing a `goose` fork patch through the holidays.
2. **Current SDD usage:** **Near-zero in steady state.** Across the last 3 post-cutover ISO weeks on goose (`2026-W49`–`W51`, Nov 30 – Dec 18 UTC), `implementer` overlapped with **7 of 278 PR-opening sessions (2.5%)** and **7 of 250 multi-commit sessions (2.8%, counting commits across the full session tree)**. `spec-reviewer` and `code-reviewer` were used in **0 of 278 PR sessions (0.0%)** — neither has been invoked once since the `2026-W47` bring-up week. By contrast, `adversarial-reviewer` overlapped with **267 of 278 PR sessions (96.0%)**. Across `2026-W48`–`W51`, PR sessions starting on `claude-opus-5-5` used SDD at **18.6% (11/59)** vs **1.1% (3/282)** for `gemini-4-neon` (caveat: small SDD sample size, heavily concentrated in 3 tooling programs).
3. **Why SDD is skipped & how to encourage it:** Three primary drivers plus one secondary friction: (a) unlike `adversarial-reviewer` (96.0% PR coverage), SDD has no trigger in `AGENTS.md` or coordinator prompts; (b) `implementer` on `gemini-3.8-flash` is slow (median **148 assistant messages**, **20.7 min** wall-clock), so leads — especially Neon leads running on the flat-rate seat — code directly instead; (c) textbook SDD's 2 per-task Flash reviewers + final reviewer overlap with our mandatory pre-PR Opus `adversarial-reviewer`, so even sessions that use `implementer` skip both SDD reviewers 100% of the time; and (d) secondary friction: when `writing-plans` *is* loaded (0–2x/week), its upstream header hardcodes `executing-plans` and ends with an interactive prompt.

### Decision Summary (Accept / Reject Independently)

| ID | Proposal | Scope | Gate / Prerequisite |
|----|----------|-------|---------------------|
| **R1** | Patch `goose` (catalog entry + catalog-driven/inverted thinking & location rules), run an 8-task 3-arm A/B (`gemini-3.8-flash` vs `gemini-4-hydrogen` vs `gemini-helium`), then switch `gcp_vertex_ai` SDD roles to the winner | `goose` fork + `workstation` + `aigateway` | Patch `goose` before benchmarking Helium; switch default only if A/B passes acceptance bar (Hydrogen can serve as an immediate no-patch interim if desired) |
| **R2** | Add `Superpowers Overrides` rows in `assets/agents/AGENTS.md`: define a clear ≥3-task SDD trigger, streamline per-task review to `implementer` + `spec-reviewer` (deferring deep code quality review to mandatory pre-PR Opus `adversarial-reviewer`), and redirect `writing-plans` handoff to SDD | `workstation` (`assets/agents/AGENTS.md`) | None (can ship immediately) |
| **R3** | Add a coordinator standing order for multi-task implementation workers to use SDD (matching how `adversarial-reviewer` is mandated today) | `eng-agent-platform` coordinator prompts | Best paired with R1 + R2 so workers aren't forced onto slow Flash |
| **R4** | Add weekly ISO-week SDD rate tracking to existing spend/scorecard telemetry (visibility, no hard pre-commit block) | `workstation` (`pkgs/worker-scorecard` or `pkgs/llm-ledger`) | None |
| **R5** | Keep `devbox` (`provider = "anthropic"`) SDD roles on `claude-sonnet-5-5` | No change | — |

---

## Part 1: Evaluating Gemini Helium for SDD Roles

### Current Role Architecture

`pkgs/goose-roles/default.nix` generates `~/.config/goose/subagent-roles/roles/*.yaml` from `assets/agents/roles/*.md` via `gen_goose_roles.py`, deployed as a single directory symlink by `users/dev/goose-roles.nix`:

- **Opus-tier roles** (`oracle`, `adversarial-reviewer`, plus twins in `users/dev/agent-twin-models.nix`): pinned to `claude-opus-5-5` on both `gcp_vertex_ai` (cloudbox, Mac) and `anthropic` (devbox).
- **Sonnet-tier / SDD roles** (`implementer`, `spec-reviewer`, `code-reviewer`):
  - On `gcp_vertex_ai` (cloudbox + Mac): currently pinned to **`gemini-3.8-flash`** (`default.nix:39`), `thinking_effort: high`, `max_turns: 250` (`implementer`) / `80` (read-only reviewers) (`gen_goose_roles.py:49-58`).
  - On `anthropic` (devbox): pinned to **`claude-sonnet-5-5`** (`gen_goose_roles.py:120` refuses `gemini-*` on non-`gcp_vertex_ai` providers).

### Gemini Helium Capabilities & Benchmarks

From Google's 2026-12-18 announcement (*Introducing Gemini Helium*) and the Vertex AI model page (`cloud.google.com/vertex-ai/generative-ai/docs/models/gemini/helium`):

- **Model ID:** `gemini-helium` (no `4-` prefix; GA 2026-12-18).
- **Context & output:** 1,048,576-token unified window (input + thinking + output); 65,536-token single-segment output (extendable via long decodes).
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

*Source: Google DeepMind eval table (`gemini-helium__evals__table.gif`), 2026-12-18. Vendor-reported numbers; validate on our own repos before switching defaults.*

### Pricing, Unit Economics, and Spend Risks

Per-1M token rates on Vertex AI `global` (non-global regions add +10%):

| Model | Effective Window | Input | Output (incl. thinking) | Cache Read | Cache Write |
|---|---|---:|---:|---:|---:|
| `gemini-3.8-flash` (current) | through 2026-12-31 (intro) | $0.75 | $3.75 | $0.075 | $0.00 |
| **`gemini-3.8-flash` (current)** | **from 2027-01-01 (standard)** | **$1.50** | **$7.50** | **$0.150** | **$0.00** |
| **`gemini-helium`** | **from 2026-12-18** | **$1.50** | **$7.50** | **$0.075** | **$0.00 / $1.875\*** |
| **`gemini-4-hydrogen`** | **current** | **$1.50** | **$7.50** | **$0.075** | **$0.00 / $1.875\*** |
| `gemini-4-neon` (lead default) | current | $3.00 | $15.00 | $0.150 | $0.00 / $3.75\* |
| `claude-sonnet-5-5` (devbox) | current | $2.00 | $10.00 | $0.100 | $2.50 |
| `claude-opus-5-5` (reviewers) | current | $4.00 | $20.00 | $0.200 | $5.00 |

*\*Vertex pricing lists cache-write rates (`$1.875/1M` for Hydrogen/Helium, `$3.75/1M` for Neon) effective **2027-01-12**, though Vertex implicit caching does not currently emit cache-write token counts in `usageMetadata`.*

**Unit economics on actual cloudbox `implementer` runs (verified from `sessions.db`, N=91 Flash runs):**
- Mean tokens per `implementer` run: **23.13M total input** = **22.27M cache read (96.3%)** + **0.85M uncached input**, and **146.5K output**.
- Because cache reads are 96.3% of input, Helium/Hydrogen's 95% cache-read discount (`$0.075`) vs post-Jan-1 `gemini-3.8-flash`'s 90% discount (`$0.15`) drives a **29% cost drop even with zero token savings**:

| Scenario (per average `implementer` run) | Uncached In | Output | Cache Read | Cache Write | Total / Run | vs Post-Jan-1 Flash |
|---|---:|---:|---:|---:|---:|---:|
| `gemini-3.8-flash` today (intro, ends Dec 31) | $0.64 | $0.55 | $1.67 | $0.00 | **$2.86** | -50% (expires in 14d) |
| `gemini-3.8-flash` from 2027-01-01 (standard) | $1.28 | $1.10 | $3.34 | $0.00 | **$5.71** | baseline |
| `gemini-helium` / `hydrogen` (0% efficiency gain, $0 CW) | $1.28 | $1.10 | $1.67 | $0.00 | **$4.04** | **-29%** |
| `gemini-helium` (30% fewer tokens, $0 CW) | $0.89 | $0.77 | $1.17 | $0.00 | **$2.83** | **-50%** |
| `gemini-helium` (0% gain, if $1.875/M CW billed from Jan 12) | $1.28 | $1.10 | $1.67 | $1.59 | **$5.63** | -1% (needs efficiency gain to beat Flash) |

For `spec-reviewer` (N=7 bring-up runs, mean 105K in / 2.3K out) and `code-reviewer` (N=6 bring-up runs, mean 163K in / 5.1K out), Helium/Hydrogen cost is **~$0.06–$0.12/run**.

**Absolute spend & budget trade-offs (important context):**
1. **Current Flash spend is modest:** `$9–$155/week` in `W49`–`W51`. Doubling it on Jan 1 is real but small (~$100–$300/wk), so 2027-01-01 is a nice target rather than an emergency deadline — and `gemini-4-hydrogen` already beats the Jan-1 cliff with zero `goose` patches.
2. **Jan-12 cache-write risk:** If Vertex begins reporting and billing implicit cache-write tokens on 2027-01-12 (`$1.875/1M` on ~0.85M uncached tokens/run = `+$1.59/run`), Helium/Hydrogen without token savings would land near post-Jan-1 Flash (`$5.63` vs `$5.71`). Helium's real advantage in that scenario depends on its claimed 30–40% token/turn efficiency gain.
3. **Seat-to-Vertex shift from R2/R3 — largely eliminated once `agy` carries `gemini-helium`:** Today, `gemini-4-neon` leads run `agy`-first (flat-rate Enterprise seat up to `CFP_GEMINI_AGY_BUDGET_DOLLARS=$200/day`, Vertex spillover beyond that; on 2026-12-18 at 13:47 ET only `$53.21/$200` was used, leaving ~$147/day of unused flat-rate headroom). While SDD roles run straight on metered Vertex, lifting SDD adoption from 2.5% to 20–30% of PRs (~25–30 PR sessions/week × ~3 implementer tasks × ~$3/task) shifts roughly **$200–$300/week** onto metered Vertex. Once `agy` exposes `gemini-helium` and `cfp` routes it `agy`-first (`CFP_GEMINI_AGY_MODELS=gemini-4-neon,gemini-helium`), that $200–$300/week (~$30–$45/day) fits well inside the existing ~$147/day seat headroom, bringing marginal Vertex spend back near **$0** (Vertex spillover only on peak days). Note: `agy-breakglass models` **already** exposes `gemini-4-hydrogen` and `gemini-3.8-flash` today (2026-12-18), so Hydrogen can use the `agy`-first route immediately if chosen as a stopgap or winner.

### Availability, Routing & Goose Prerequisites

- **Vertex AI availability (verified):** `GET https://aiplatform.googleapis.com/v1beta1/publishers/google/models/gemini-helium` with ADC + `x-goog-user-project` returned **HTTP 200** (`launchStage: "GA"`, `global` and `us`) on cloudbox on 2026-12-18.
- **`agy` (Gemini Enterprise seat) availability (verified 2026-12-18 13:48 ET):**
  - Probed via `agy-breakglass models` (read-only, zero inference cost). Available today: `gemini-4-neon-{low,medium,high,xhigh}`, `gemini-4-carbon-{low,medium,high}`, `gemini-4-hydrogen-{low,medium,high}`, `gemini-4-argon-{low,medium,high}`, `gemini-3.8-flash-{low,medium,high}`. **`gemini-helium` is NOT yet listed.**
  - **Detection probe:** `agy-breakglass models | grep -i helium` (exits 0 once `agy` exposes it; cheap enough to run on a daily timer or scheduled wake).
  - **`cfp` wiring once available:** `claude-failover-proxy` already supports multi-model `agy`-first / Vertex-spillover routing via `CFP_GEMINI_AGY_MODELS` (`src/config.ts:181-187`, default `['gemini-4-neon']`). Routing `gemini-helium` through `agy` requires two small changes: (1) add `'gemini-helium': flat(1.5, 7.5, 0.075, 0.0)` to `claude-failover-proxy/src/price.ts` (otherwise `cfp` warns that budget would never accrue) and bump the `cfp` pin; (2) set `CFP_GEMINI_AGY_MODELS=gemini-4-neon,gemini-helium` in `hosts/cloudbox/configuration.nix` and `users/dev/home.darwin.nix`.
- **Cloudbox routing (`cfp` + `aigateway`):** `goose-serve` sets `GCP_VERTEX_GEMINI_HOST=http://127.0.0.1:8789` when `/var/lib/aigateway/enabled` exists (`hosts/cloudbox/configuration.nix:894-906`). `cfp` routes models listed in `CFP_GEMINI_AGY_MODELS` to `agy` (with Vertex spillover on budget exhaustion or pre-first-byte failure) and passes all other Gemini models through to `aigateway` (`127.0.0.1:8080`) -> Vertex. Until `agy` exposes `gemini-helium`, it flows cleanly through `aigateway` -> Vertex.
- **Mac routing:** `goose-serve` routes Gemini through `cfp` (`:8789`) when `teamclaude` is seeded (`users/dev/home.darwin.nix:686-690`), and directly to Vertex (`global`) otherwise. Setting `CFP_GEMINI_AGY_MODELS` on the Mac gives it the same `agy`-first, Vertex-spillover behavior.
- **Devbox:** Uses `provider = "anthropic"` (no GCP/Vertex). Keep devbox SDD roles on `claude-sonnet-5-5`.

**Three `goose` 1.63.0 (`patched-1.63.0.0`) issues, ranked by actual severity (verified in source):**

1. **CRITICAL BLOCKER — Missing `canonical_models.json` entry** (`crates/oi-kit-provider-types/src/canonical/data/canonical_models.json`):
   Without a catalog entry for `gemini-helium`:
   - `context_limit()` falls back to **128,000** (`crates/oi-kit-provider-types/src/model.rs:12,319`), which caps `GOOSE_AUTO_COMPACT_TOKEN_LIMIT=800000` down to 128K (`crates/goose/src/context_mgmt/mod.rs:35-58`). Because `implementer` averages ~155K input tokens/call, an unpatched Helium run would compact constantly.
   - `max_output_tokens()` falls back to **4,096** (`model.rs:389-395`). With `HIGH` thinking counted against output, replies will truncate.
   - **This alone makes unpatched `gemini-helium` unusable in goose.**
2. **A/B BLOCKER — `uses_thinking_level("gemini-helium")` returns `false`** (`crates/oi-kit-provider-types/src/formats/google.rs:929`):
   The function parses leading ASCII digits after `"gemini-"` for `major >= 3`. Because `"gemini-helium"` has no leading digit, it returns `false`, so `get_thinking_config()` returns `None` (`google.rs:1010-1029`):
   - *Note:* It does **not** emit `thinking_budget: 0` (so no HTTP 400 on `Off`), and at `high` it is harmless only because Helium's server default happens to be `HIGH`.
   - *Real hazard:* Any non-default effort (`medium`, `low`, `minimal`, `xhigh`) is **silently ignored**, invalidating Arm C (`medium`) and `low` reviewer A/B tests, and `format_messages` disables nested function-response media.
   - Related prefix check: `is_gemini3_reasoning_model_name` (`model.rs:384-387`) has the same numeric-prefix assumption.
3. **NON-BLOCKING HYGIENE — `GcpVertexAIModel::known_location()` returns `Iowa` (`us-central1`)** (`crates/goose/src/providers/formats/gcpvertexai.rs:113-120`):
   Only `gemini-3*` maps to `Global`; `known_location()` is only consulted on retry after the configured location fails (`gcpvertexai.rs:543-561`), and `goose-serve` pins `GCP_LOCATION=global` on both cloudbox (`hosts/cloudbox/configuration.nix:743`) and Mac (`users/dev/home.darwin.nix:720`). CLI runs fall back to Iowa via `determine_location` (`gcpvertexai.rs:335-345`). Same gap already exists for `gemini-4-neon` today.

**Fix rule (avoid brittle prefix lists):** Do not hardcode `"gemini-helium"` into prefix lists that will break on the next named Gemini release. Instead:
- Add `gemini-helium` to `canonical_models.json` (1,048,576 context, 65,536 output, `reasoning_efforts: ["minimal", "low", "medium", "high", "xhigh"]`).
- Drive `uses_thinking_level` from the catalog's `reasoning_efforts` (or invert the fallback so only legacy `gemini-1*` / `gemini-2*` use `thinkingBudget` and all other `gemini-*` use `thinkingLevel`).
- Apply the same inversion to `known_location()` (only `gemini-1*`/`gemini-2*` -> `Iowa`, all newer `gemini-*` -> `Global`).

### Wiring Checklist (Once Goose Is Patched & Benchmark Passes)

1. **`goose` fork:** Land the catalog entry + inverted thinking/location rules; bump pinned `goose` in `workstation`.
2. **`workstation`:**
   - `pkgs/goose-roles/default.nix`: update `gcp_vertex_ai` default `sonnetModel` (and `pkgs/goose-roles/test_gen_goose_roles.py`). If A/B favors per-role thinking effort (e.g., `medium` for `implementer`, `low` for `spec-reviewer`), parameterize `ROLE_THINKING_EFFORT` in `gen_goose_roles.py`.
   - `users/dev/honk-models.nix`: add `{ id = "gemini-helium"; name = "Gemini Helium"; }` under `providers.gcp_vertex_ai`.
   - `pkgs/oc-cost/oc_cost.py`, `pkgs/oc-tags/oc_tags.py` (consumed by `pkgs/llm-ledger`), `pkgs/worker-scorecard/worker_scorecard.py`: add `gemini-helium` as a dated phase list (`1.50 / 7.50 / 0.075`, plus `2027-01-12` cache-write `1.875` matching `GEMINI_4_NEON_PHASES`), and update `worker_scorecard.py:44` so `gemini-3.8-flash` reflects post-Jan-1 standard pricing.
3. **`aigateway` (monorepo):** Add `gemini-helium` to `PriceTable.kt` + `PriceTableTest`, rebuild and deploy `server.jar`.

### Pre-Switch A/B Benchmark Protocol

1. **Sample:** 8 real self-contained tasks from recent multi-commit PRs (4 from `workstation` Nix/Python, 4 from application/service repos), each with a clear task spec and deterministic test command.
2. **Arms (in fresh `mktemp -d` worktrees via `delegate(source: "implementer")`):**
   - **Arm A (baseline):** `gemini-3.8-flash` (`thinking_effort: high`)
   - **Arm B (no-patch alternative):** `gemini-4-hydrogen` (`thinking_effort: high`)
   - **Arm C:** `gemini-helium` (`thinking_effort: high`, post-goose-patch)
   - **Arm D:** `gemini-helium` (`thinking_effort: medium`, post-goose-patch)
   Also run `spec-reviewer` on the resulting diffs at `high` vs `low` thinking to check precision/recall.
3. **Metrics:** (a) tests pass on first handoff, (b) Opus `adversarial-reviewer` verdict on the diff, (c) assistant message count, (d) wall-clock duration, (e) dollar cost at post-Jan-1 list rates (both $0 CW and $1.875 CW sensitivity), (f) tool-schema / HTTP 4xx errors.
4. **Decision rule:** Switch `gcp_vertex_ai` SDD default to the winning model/effort if it achieves ≥ baseline pass rate, ≤0.75x median assistant messages & duration, 0 schema/API errors, and ≤$4.00/run (measured from `gateway_request_log` at post-Jan-1 rates).

---

## Part 2: Measuring SDD Usage (8-Week Baseline)

### Data Sources & Verification Status

| Fact / Metric | Source | Status |
|---|---|---|
| Goose subagent counts, recipe titles, assistant messages, tokens, durations, parent overlap (`2026-W44`–`W51` ISO UTC) | `~/.local/share/goose/sessions/sessions.db` (`?mode=ro`) | **Verified** |
| Goose PR-opening sessions (`gh pr create`), multi-commit sessions (`>=2 git commit` across full session tree), `load_skill` calls, initial `requestedModel` | `~/.local/share/goose/sessions/sessions.db` (`messages.content_json`, `metadata_json`) | **Verified** (tool-call text proxy) |
| Weekly OpenCode vs Goose session volume & `gemini-3.8-flash` spend | `/var/lib/llm-ledger/ledger.db` (`hourly`, `session_program`) | **Verified** |
| Per-request latency, token mix, and error rates | `aigateway` Postgres `gateway_request_log` (read-only `SELECT`) | **Verified** |
| Pre-goose-cutover (`2026-W44`–`W47`) OpenCode SDD role breakdown | `ledger.db` + `gateway_request_log` `gemini-3.8-flash` traffic | **Inferred** (OpenCode's `opencode.db` is retired; `W44`–`W47` Flash spend includes SDD plus non-SDD Flash roles) |

### 8-Week SDD Usage Table (`2026-W44` to `2026-W51`, ISO Weeks UTC, Cloudbox)

Weeks use ISO-8601 Monday-start UTC (`isocalendar()`, matching `llm-ledger`). `2026-W51` covers Mon Dec 14 through Fri Dec 18 12:56 ET (partial week). All subagent columns show **exact overlap with PR-opening sessions** (`Impl&PR`, `Spec&PR`, `Code&PR`, `Adv&PR`), and `MultiC` counts `git commit` across the **entire session tree** (lead + subagents) so delegating commits to `implementer` never shrinks the denominator.

| ISO Week (Mon) | Era | OC Sess | Goose Sess | Goose Active | PR Sess | MultiC (tree) | Plan Skill Loads | `Impl&PR` | `Spec&PR` | `Code&PR` | `Adv&PR` (control) | **SDD / PR** | **SDD / MultiC** | **Adv / PR** | Flash $ (all) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `W44` (Oct 26) | OpenCode | 642 | 36 | 18 | 0 | 1 | 0 | 0 | 0 | 0 | 0 | — | 0.0% | — | $225 |
| `W45` (Nov 02) | OpenCode | 687 | 51 | 28 | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0.0% | 0.0% | 0.0% | $394 |
| `W46` (Nov 09) | OpenCode | 655 | 111 | 95 | 1 | 6 | 0 | 0 | 0 | 0 | 0 | 0.0% | 0.0% | 0.0% | $446 |
| `W47` (Nov 16) | Bring-up\* | 999 | 255 | 149 | 10 | 13 | 2 | 3 | 0 | 0 | 9 | 30.0% | 38.5% | 90.0% | $1,255 |
| `W48` (Nov 23) | Transition | 457 | 419 | 220 | 63 | 47 | 0 | 7 | 0 | 0 | 52 | 11.1% | 14.9% | 82.5% | $292 |
| **`W49` (Nov 30)** | **Goose+Neon** | **64** | **601** | **276** | **119** | **107** | **0** | **2** | **0** | **0** | **116** | **1.7%** | **1.9%** | **97.5%** | **$46** |
| **`W50` (Dec 07)** | **Goose+Neon** | **6** | **571** | **264** | **102** | **89** | **0** | **4** | **0** | **0** | **97** | **3.9%** | **4.5%** | **95.1%** | **$155** |
| **`W51` (Dec 14†)** | **Goose+Neon** | **0** | **390** | **162** | **57** | **54** | **2** | **1** | **0** | **0** | **54** | **1.8%** | **1.9%** | **94.7%** | **$9** |

*\*`W47` includes SDD bring-up and probe sessions (`sdd-goose-probe`, `effort-probe`, `gtest`) — all 7 `spec-reviewer` and 6 `code-reviewer` runs in goose history occurred in non-PR probe sessions during `W47`.*
*†`W51` is partial (through Fri Dec 18 12:56 ET).*

### Key Empirical Findings

1. **Steady-state SDD adoption (`W49`–`W51`) is 2.5% of PRs (and 0% for SDD reviewers):**
   - `implementer` & PR: **7 / 278 PR-opening sessions (2.5%)**; SDD & MultiC (tree): **7 / 250 (2.8%)**.
   - `spec-reviewer` & PR: **0 / 278 (0.0%)**; `code-reviewer` & PR: **0 / 278 (0.0%)**.
   - Control (`adversarial-reviewer` & PR): **267 / 278 (96.0%)** — confirming subagent delegation works reliably and agents follow explicit gates.
2. **Opus vs Neon PR sessions (`W48`–`W51`, N=341, attributed by initial `metadata_json.inference.requestedModel`):**
   - `claude-opus-5-5` PR sessions: **11 / 59 used SDD (18.6%)**.
   - `gemini-4-neon` PR sessions: **3 / 282 used SDD (1.1%)**.
   - *Caveat:* SDD usage is heavily concentrated in 3 public tooling programs (`lgtm`: 38, `goose`: 37, `stall-watcher`: 20 out of 104 total SDD subagent runs across `W47`–`W51`, with 27 runs from a single session and 14 from another). The 18.6% vs 1.1% split therefore reflects both model behavior and which programs ran on Opus vs Neon.
3. **`implementer` on `gemini-3.8-flash` is slow and verbose (N=91 Flash runs):**
   - Assistant messages per run: **median 148**, p75 = 222, p90 = 251, max = 322 (note: assistant message count is not 1:1 with goose `max_turns`; several long runs were multi-finding review-fix rounds or repeated retries on the same bead rather than single plan tasks).
   - Wall-clock duration: **median 20.7 min (1,243s)**, p90 = **58.5 min (3,509s)**, max = 115.6 min.
   - Per-request gateway latency (`gemini-3.8-flash` since Nov 23, N=26,843): p50 = 3.29s, p90 = 13.22s, error rate = 0.011% (3 errors). Latency is driven by **step count**, not per-call API speed — matching Google's finding that Helium cuts repeat file reads by 54%.

### Reproducible Measurement Script

Run read-only on cloudbox to regenerate every column of the table above:

```bash
python3 - <<'PY'
import sqlite3, json
from datetime import datetime, timezone
from collections import defaultdict

START = "2026-10-26"
g = sqlite3.connect("file:/home/dev/.local/share/goose/sessions/sessions.db?mode=ro", uri=True)
l = sqlite3.connect("file:/var/lib/llm-ledger/ledger.db?mode=ro", uri=True)

def iso_wk(ts_str):
    y, w, _ = datetime.fromisoformat(ts_str[:19]).isocalendar()
    return f"{y}-W{w:02d}"

def iso_wk_ms(ms):
    y, w, _ = datetime.fromtimestamp(ms / 1000, timezone.utc).isocalendar()
    return f"{y}-W{w:02d}"

active = {
    sid: {"wk": iso_wk(ca), "type": st}
    for sid, ca, st in g.execute("""
        SELECT s.id, s.created_at, s.session_type FROM sessions s
        WHERE s.created_at >= ? AND s.session_type IN ('user', 'acp')
          AND EXISTS (SELECT 1 FROM messages m WHERE m.session_id = s.id AND m.role = 'assistant')
    """, (START,))
}

sub_by_parent = defaultdict(list)
for pid, title in g.execute("""
    SELECT parent_session_id, COALESCE(json_extract(recipe_json, '$.title'), '')
    FROM sessions WHERE created_at >= ? AND parent_session_id IS NOT NULL
""", (START,)):
    sub_by_parent[pid].append(title)

pr_sids = {r[0] for r in g.execute("""
    SELECT DISTINCT m.session_id FROM messages m JOIN sessions s ON s.id = m.session_id
    WHERE s.created_at >= ? AND s.session_type IN ('user', 'acp')
      AND m.role = 'assistant' AND m.content_json LIKE '%gh pr create%'
""", (START,))}

tree_commits = defaultdict(int)
for sid, pid, cnt in g.execute("""
    SELECT m.session_id, s.parent_session_id, count(*)
    FROM messages m JOIN sessions s ON s.id = m.session_id
    WHERE s.created_at >= ? AND m.role = 'assistant' AND m.content_json LIKE '%git commit%'
    GROUP BY m.session_id
""", (START,)):
    tree_commits[pid or sid] += cnt
mc_sids = {sid for sid, cnt in tree_commits.items() if cnt >= 2 and sid in active}

plan_skill_sids = set()
for sid, cj in g.execute("""
    SELECT m.session_id, m.content_json FROM messages m JOIN sessions s ON s.id = m.session_id
    WHERE s.created_at >= ? AND s.session_type IN ('user', 'acp')
      AND m.role = 'assistant' AND m.content_json LIKE '%load_skill%'
""", (START,)):
    try:
        arr = json.loads(cj)
    except Exception:
        continue
    for item in arr:
        if item.get("type") == "toolRequest":
            tc = item.get("toolCall", {}).get("value", {})
            if tc.get("name") == "load_skill" and tc.get("arguments", {}).get("name", "") in (
                "writing-plans", "executing-plans", "subagent-driven-development"
            ):
                plan_skill_sids.add(sid)

ledger_wk = defaultdict(lambda: {"oc": set(), "g": set(), "flash_usd": 0.0})
for hr, ak, model, usd in l.execute("""
    SELECT hour, attr_key, model, cost_usd FROM hourly
    WHERE hour >= strftime('%s', ?) * 1000
""", (START,)):
    wk = iso_wk_ms(hr)
    if ak.startswith("ses_"):
        ledger_wk[wk]["oc"].add(ak)
    elif ak.startswith("goose:"):
        ledger_wk[wk]["g"].add(ak)
    if "gemini-3.8-flash" in (model or ""):
        ledger_wk[wk]["flash_usd"] += usd or 0.0

print("ISO Week | OC_ses G_ses | G_Act  PRs MultiC PlanSk | Impl&PR Spec&PR Code&PR Adv&PR | SDD/PR  SDD/MC  Adv/PR | Flash_$")
for wk in sorted({v["wk"] for v in active.values()}):
    sids = {sid for sid, v in active.items() if v["wk"] == wk}
    prs, mcs, psk = sids & pr_sids, sids & mc_sids, sids & plan_skill_sids
    impl_p = {s for s in sids if "implementer" in sub_by_parent[s]}
    spec_p = {s for s in sids if "spec-reviewer" in sub_by_parent[s]}
    code_p = {s for s in sids if "code-reviewer" in sub_by_parent[s]}
    adv_p  = {s for s in sids if any(t.startswith("adversarial-reviewer") for t in sub_by_parent[s])}
    sdd = impl_p | spec_p | code_p
    r_pr  = f"{100*len(sdd & prs)/len(prs):5.1f}%" if prs else "   -  "
    r_mc  = f"{100*len(sdd & mcs)/len(mcs):5.1f}%" if mcs else "   -  "
    r_adv = f"{100*len(adv_p & prs)/len(prs):5.1f}%" if prs else "   -  "
    lw = ledger_wk[wk]
    print(f"{wk:8s} | {len(lw['oc']):6d} {len(lw['g']):5d} | {len(sids):5d} {len(prs):4d} {len(mcs):6d} {len(psk):6d} | "
          f"{len(impl_p & prs):7d} {len(spec_p & prs):7d} {len(code_p & prs):7d} {len(adv_p & prs):6d} | "
          f"{r_pr:>6s} {r_mc:>7s} {r_adv:>7s} | ${lw['flash_usd']:6.0f}")
PY
```

---

## Part 3: Why SDD Gets Skipped & Concrete Proposals to Encourage It

### Root-Cause Diagnosis

1. **No explicit trigger (contrast with `adversarial-reviewer`):** `adversarial-reviewer` achieves **96.0%** PR coverage because `shepherding-pull-requests` and coordinator standing orders make it an explicit gate. `AGENTS.md` mentions SDD only as a tool-mapping table under "Executing a plan" with no rule for *when* to use it.
2. **Slow execution model + weak incentive on Neon leads:** `implementer` on `gemini-3.8-flash` takes a median of 148 assistant messages / 20.7 min. Leads (especially Neon leads, which often run on the flat-rate Enterprise seat) perceive delegating to Flash as slower and weaker than coding directly in the lead.
3. **Per-task review ceremony overlaps with pre-PR `adversarial-reviewer`:** Textbook SDD calls for 3 subagents per task (`implementer` + `spec-reviewer` + `code-reviewer`) plus a final `code-reviewer`, on top of our mandatory pre-PR Opus `adversarial-reviewer`. Even the sessions that dispatch `implementer` skip `spec-reviewer` and `code-reviewer` 100% of the time.
4. **Secondary friction in `writing-plans`:** When `writing-plans` *is* loaded (0–2x/week), its upstream template hardcodes `REQUIRED SUB-SKILL: Use superpowers:executing-plans` and ends with an interactive "Which approach?" prompt. In autonomous worker sessions there is no human to answer, and `AGENTS.md` has no `Superpowers Overrides` row redirecting it to SDD.

### Concrete, Testable Proposals

#### R1: Upgrade SDD Execution Model via 3-Arm A/B (`gemini-4-hydrogen` / `gemini-helium`)
- **Change:** Land the 3 `goose` fixes (catalog entry + inverted thinking/location rules), run the 8-task A/B (`gemini-3.8-flash` vs `gemini-4-hydrogen` vs `gemini-helium` at `high` and `medium`), and switch `gcp_vertex_ai` SDD roles to the winner. (If we want to beat the Jan-1 price cliff before the `goose` patch lands, `gemini-4-hydrogen` is a zero-patch interim option.)
- **How we measure success (3 weeks post-switch, using `gateway_request_log` at post-Jan-1 rates):**
  - Median `implementer` assistant messages drops from **148 -> <90**; median wall-clock duration drops from **20.7m -> <10m**.
  - Mean cost per `implementer` run stays **≤$3.50** (vs `$5.71` projected for `gemini-3.8-flash` from Jan 1).
  - Zero schema/API errors or compaction-induced failures.

#### R2: Add `Superpowers Overrides` for Right-Sized SDD & `writing-plans` in `assets/agents/AGENTS.md`
- **Change:** Add two rows to the existing `Superpowers Overrides` table in `assets/agents/AGENTS.md`:
  1. **Right-sized SDD trigger & streamlined two-layer review:**
     - *When to use SDD:* Any implementation with **≥3 independent tasks/files** or a written plan under `docs/plans/` uses SDD (`implementer` per task). Single-file fixes, config one-liners, and tightly coupled 1–2 edit tasks do **not** need SDD.
     - *Review split:* Dispatch `spec-reviewer` (fast/cheap Helium/Hydrogen, ~$0.08/run, <1m) after each `implementer` task to catch missing requirements or scope creep immediately; reserve deep code-quality and adversarial review for the single mandatory pre-PR Opus `adversarial-reviewer` (from `shepherding-pull-requests`), calling `code-reviewer` per-task only on high-risk or multi-module tasks.
  2. **`writing-plans` header & handoff:** Override the upstream `REQUIRED SUB-SKILL: Use superpowers:executing-plans` header and interactive human prompt; default to `subagent-driven-development` (`delegate` with `source: "implementer"`).
- **How we measure success (3 weeks post-deploy):**
  - Weekly `SDD / MultiC` (tree-counted commits) rises from **2.8% -> ≥20%**.
  - `spec-reviewer / implementer` parent ratio rises from **0% -> ≥50%**.

#### R3: Add an SDD Standing Order to Coordinator Worker Launch Prompts
- **Change:** In `eng-agent-platform` coordinator launch templates (where `adversarial-reviewer` is already mandated), add one line for implementation workers: *"For work with ≥3 independent tasks or a written plan, execute via SDD (`delegate` with `source: implementer` + `spec-reviewer` per task) rather than editing everything in the lead's context."*
- **How we measure success (3 weeks post-deploy):**
  - `gemini-4-neon` PR-opening sessions using SDD rises from **1.1% (3/282) -> ≥20%** overall (and **≥30%** on multi-commit PRs).
  - Track marginal Vertex spend delta (~$200–$300/wk while on metered Vertex; near-$0 marginal once `gemini-helium` routes `agy`-first via `cfp`) alongside pre-PR `adversarial-reviewer` fixup rounds to verify quality pays for the delegation overhead.

#### R4: Weekly ISO-Week SDD Telemetry (Visibility, Not a Hard Gate)
- **Change:** Add a compact weekly SDD summary (`SDD/PR %`, `SDD/MultiC %`, `Spec&PR`, median `implementer` assistant messages & duration) using the Part 2 ISO-week query to the existing weekly spend/scorecard report.
- **Explicit non-goal:** Do **not** add a hard pre-commit or pre-PR block requiring SDD — small bugfixes, config tweaks, and docs PRs are legitimately single-session work.
- **How we measure success:** Weekly adoption and cost/latency trends are visible without ad-hoc SQL queries, letting us verify R1–R3 and revert any rule that adds latency or spend without quality gains.

#### R5: Keep Devbox on `claude-sonnet-5-5`
- **Change:** None. Devbox uses `provider = "anthropic"` (no Vertex/Gemini route) and `claude-sonnet-5-5` leads Terminal-Bench 4.1 (63.9%). Revisit only if devbox gains a Gemini API key.
