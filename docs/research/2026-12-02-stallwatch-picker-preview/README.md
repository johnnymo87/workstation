# Stall-Watch Picker (`<leader>fp`) Screen 1 Preview Redesign

**Date:** 2026-12-02
**Status:** Research & design options (docs-only; awaiting selection before implementation)
**Context:** `assets/nvim/lua/user/stallwatch_picker/` (`init.lua`, `spec.lua`, `source.lua`, `model.lua`), originally shipped under `workstation-p8ch`.

> **Privacy note:** `workstation` is a public repo. All fleet-wide counts and latency benchmarks below are real measurements taken on cloudbox on 2026-12-02 across 23 active programs; all program names, item text, worker titles, dates in examples, and alert keys in the mockups are fully synthetic archetypes reflecting the structural patterns and ages observed in live data.

---

## 1. Why the Current "Open items" Preview Is Useless

Today, Screen 1 of `<leader>fp` sets up a previewer titled **`Open items`** (`init.lua:214`) rendered by `render_program_preview` (`init.lua:61`). It stacks two blocks separated by a 48-character rule (`────`):

1. **Top block (`spec.coord_block_lines`, up to 23 lines: header + 20 text lines + `…` + rule):** On the **first hover** over each program during an open (cached per `goose_id` across `<C-b>`, debounced 150 ms so skipped rows don't fire), `init.lua` spawns `goose session export --session-id <gid> --format json` (3 s timeout), decodes the full transcript JSON on Neovim's main thread (`source.lua:339`), and prints up to 20 lines of the coordinator's **most recent visible raw assistant message** under `── coordinator goose:<id> · <state> · <age> ──`.
2. **Bottom block (`spec.program_preview_lines`):** Prints **only `prow.top`** (the single item matching `items.sh`'s `top_fingerprint`, with its named sessions and optional `why:` line) followed by `+N more open (M new)`.

Measured across all **23 enabled programs** on 2026-12-02, five concrete failure modes make this pane unhelpful when choosing which coordinator to jump into (`<C-o>`) or drill into (`<CR>`):

### Failure mode 1: Nearly half of coordinator last messages are internal wake bookkeeping
Across the 23 coordinators today, **11 / 23 (48%)** had a last raw assistant message that was internal housekeeping rather than a status report to the human:
- **6 / 23** are quiet heartbeat ticks (`"Nothing new..."` / `"Nothing needs..."` / `"Nothing in this wake..."`).
- **5 / 23** are internal maintenance (`"I trimmed my notes..."` / `"I tidied up..."`).
- A quiet heartbeat tick running 5–20 minutes after a real milestone (e.g. a multi-host deploy completing) completely overwrites the preview with `"Nothing new here."`

### Failure mode 2: The single open item is clipped below the fold — and usually passive or stale
Because `coord_block_lines` consumes up to 23 lines above the rule, `program_preview_lines` is routinely pushed to the bottom of a 35–45 line Telescope preview window. Even when visible, `prow.top` (chosen by `items.sh`'s `top_fingerprint` to mirror the chat digest) is rarely something that needs immediate human action:
- **9 / 23 (39%)** top items are marked `(stale)`.
- **6 / 23 (26%)** top items have not been updated in >3 days (up to 12.8 days old).
- **5 / 23 (22%)** top items are `declared_wait` (nothing for the human to do).
- **4 / 23 (17%)** programs have `(no open items)`.
- Only **5 / 23 (22%)** have a `decision` as their top item (while 4 other programs have open `decision` items that the coordinator intentionally ranked below `top_fingerprint`, e.g. parked decisions or a blocked merge — explained in `top_reason`).
- Everything else in the program (active work, other open items) is collapsed into `+N more open (M new)`.

### Failure mode 3: Live operational state is invisible — including data already in memory
- `oc-session-list` **already returns** coordinator `unread` counts (ranging from `1` to `43` unread today, gated by `unread_state`) and `effective_state` (`working`, `idle`, `error`, `question`) for every tagged worker in `state.snap.rows`. Screen 1 shows only the coordinator's `effective_state` and age in the preview header; it discards coordinator `unread` and all worker states.
- Firing alert episodes (e.g. a program with **12 open alert episodes**, including a novel alert 6 h ago and a fresh event 14 m ago) never appear.
- Live workers currently `working`, or idle unfinished workers that ended abnormally (`end_kind = tool_only` / `empty`), never appear.
- Recent completions (last 24 h) and today's spend never appear.

### Failure mode 4: First-hover `goose session export` flashes `(loading…)` and decodes multi-MB JSON on the main thread
The first time the cursor stops on any program in an open, the picker waits 150 ms + **200–400 ms** for `goose session export`, then runs `vim.json.decode` on Neovim's main thread. Live coordinator exports today range from **0.9 MB to 21.1 MB** (median ~3.5 MB; four exceed 11 MB). Scanning down the list flashes `(loading…)` and hitches the UI on each new row.

### Failure mode 5: Title mismatch and noisy repetition
- The pane is titled **`Open items`** even though the top half (often the entire viewport) is a raw coordinator transcript tail.
- The header prints an opaque internal ID (`goose:20260101_01`) and repeats age/liveness already present on the left list row. (Separately, `last_tick_activity` in the left row — rendered as `checked Xd ago` — is stale or `null` on all 23 programs since the tools-mode migration: 10 carry months-old/epoch timestamps and 13 are `null`.)

### Current preview rendered on three synthetic archetypes

```text
── prog-active (current "Open items" preview) ───────────────
── coordinator goose:20260101_01 · idle · 4m ago ──
(flashes "(loading…)" ~430ms on first hover; decodes 8.9 MB JSON)
Feed wiring for prog-ci is live (repo-b#102, deployed 14:08Z).
A new alert wakes the coordinator; no auto-repair starts.
The worker is finished, and the preview study is under way.
────────────────────────────────────────────────
[follow_up] Rotate the expired staging webhook token when
            convenient. (changed)

+5 more open (3 new)
```
*Problems:* A 6.7-day-old low-urgency chore is the only item shown; today's live `working` worker and 2 unread messages are invisible; first hover pays an 8.9 MB main-thread decode.

```text
── prog-alerts (current "Open items" preview) ───────────────
── coordinator goose:20260101_02 · idle · 5h ago ──
(flashes "(loading…)" ~470ms on first hover; decodes 11.7 MB JSON)
The queue-lag alert fired again for shard-A at 08:46Z. That
monitor belongs to prog-queue, so I forwarded it to their
coordinator. The other two alerts are already being handled.
────────────────────────────────────────────────
[follow_up] One legacy webhook endpoint has no retry policy
            configured; triage worker re-checks next week.
    - triage-worker-01
(changed) (stale)

+5 more open (2 new)
```
*Problems:* A 5.2-day-old `(stale)` item occupies the bottom half while **12 open alert episodes** (1 novel, 1 event 14 m ago), 10 unread messages, and `~$1.94` spend today are completely hidden.

```text
── prog-quiet (current "Open items" preview) ────────────────
── coordinator goose:20260101_03 · idle · 5h ago ──
(flashes "(loading…)" ~410ms on first hover; decodes 7.0 MB JSON)
Nothing needs you. I marked two finished sessions and kept
the three open items.
- upgrade worker: final turns were cleanup; done on all hosts.
- test session: done and reported yesterday.
The three open items are unchanged.
────────────────────────────────────────────────
[declared_wait] The upgrade lane wakes this program when the
                fork watcher opens a conflict PR. (new)
    - Upgrade lane setup

+2 more open (2 new)
```
*Problems:* Top half is `"Nothing needs you"` (hiding the actual release-live report posted 5 minutes earlier); bottom half is a 9.8-day-old passive `declared_wait`.

---

## 2. What the Human Needs to Know Before Picking a Coordinator

At Screen 1, the user is scanning ~23 programs to answer one question: **"Which coordinator should I jump into (`<C-o>`) or drill into (`<CR>`) right now?"**

Ranked by decision value:
1. **What does it need from me right now?** — Stall-watch's own top actionable pick (`top_fingerprint` + `top_reason`, respecting parked decisions so the picker never disagrees with the chat digest), plus any unparked `decision` / `blocker` / `error` / `stalled` items.
2. **Is something firing or moving right now?** — Open/novel alerts firing, live `working` sessions, idle unfinished workers that ended abnormally (`end_kind != text`), and coordinator `unread` count.
3. **What did the coordinator last *substantively* report?** — Distinguished structurally via `coord_run.trigger` (not just a brittle text-prefix list), with quiet ticks shown as a dim 1-line note rather than overwriting a real report or silently dropping 400+ char updates.
4. **What just landed & how active/expensive is it?** — Recent completions (last 24 h), estimated spend today (catches runaway loops), and quiet time.

---

## 3. Data Availability, Reuse & Cost Budget

### Current snapshot baseline (measured on cloudbox, 23 programs)
| Step | Measured time | Notes |
|---|---:|---|
| `items.sh --json` | 88 ms | Reads `state.db` (`item`, `program`, `wake_request`) |
| `oc-tags sessions <tag>` × 23 (parallel) | 180 ms | 1,119 tagged IDs |
| `oc-session-list --with-state --fold --goose --ids <union>` | 1,196 ms | 1,170 IDs → 1,095 rows (incl. `unread`, `unread_state`, `effective_state`) |
| **Total open latency** | **1,463 ms** | ~3.5 s headroom inside 5,000 ms timeout |
| First-hover `goose session export` (current) | 200–400 ms + 150 ms debounce | 0.9–21.1 MB JSON decoded on Neovim main thread (cached per open) |

### Candidate data sources (measured across all 23 programs) & module reuse
| Signal | Source & existing module to reuse | Measured cost (all 23) | Notes / caveats |
|---|---|---:|---|
| Top item, `top_reason`, all open items | `state.db` (`item`) — already in `items.py` | **0 ms** | Keep ranking authority in `items.py`; handle all `KIND_ORDER` kinds (`decision`, `blocker`, `error`, `stalled`, `follow_up`, `declared_wait`, `info`, unknown) |
| Coordinator `unread` & `effective_state` | `oc-session-list` — already in `snap.rows` | **0 ms** | Gate `unread` display through `session_switcher/model.lua`'s `unread_state` / `unread_badge` |
| Live workers + `end_kind` | `snap.rows` + `state.db` (`roster.finished_at`) + `goose_workers.turn_end_info` (`observe.py`) | **~16 ms** | Reuse `observe.py` so `working` turns are never mislabelled `tool_only` (a running turn naturally ends on a tool call) |
| Last substantive coord message + quiet tick | `goose/sessions.db` (`messages`, WAL mode, `?mode=ro`) + `state.db` (`coord_run.trigger`) | **~12 ms** | 470× faster than `goose session export` (5,854 ms total). Classify heartbeat runs structurally via `coord_run.trigger` (`heartbeat:*`) + dim 1-line summary when a quiet tick ran more recently |
| Open alert episodes (count, novel/known/other, latest) | `state.db` (`alert_episode`) | **1.2 ms** | Essential for alert-driven programs |
| Recent completions (last 24 h) | `state.db` (`roster.finished_at`, `reason`) | **~1 ms** | Concise per-program outcomes |
| Spend today (ET midnight → now) | `tags.db` + `goose/sessions.db` (`usage_ledger` + `sessions.parent_session_id`), reusing `costline.py` | **~28 ms** | vs **59.2 s** for `oc-tags report --days 1` (unusable in 5 s budget). Must roll up `sub_agent` sessions via `parent_session_id` (~12.5% of goose spend is untagged subagents), compute ET midnight via `ZoneInfo("America/New_York")`, and label `~$X.XX` (`cost_source = estimated`) |
| Active waits | `agent-wait/waits.db` | **2.7 ms** | Optional — most waits are already summarized in `declared_wait` items |
| Recent rollouts | `rollout-ledger.ndjson` | **5.7 ms** | Skip for v1 — keyed by repo/PR rather than program tag; `roster.reason` already captures per-program ships |

**Failure-boundary rule (important):** `items.sh --json` is the picker's only hard dependency (if it fails, no picker opens; `<C-o>` also re-reads it). Every new `brief` field added to `items.py` **must fail soft** — returning `null` plus a warning string rather than raising or exiting non-zero if `sessions.db` or `tags.db` is missing or its schema changes. Open external SQLite DBs with `?mode=ro` (WAL mode ensures readers do not block writes; never use `immutable=1`).

**Total added cost inside `items.sh --json`:** **~55–60 ms** across all 23 programs (`items.sh --json`: ~88 ms → ~145 ms; total snapshot open: ~1.52 s; hover latency: **0 ms**). Additive fields fit the v1 contract without a version bump (and must be added to `model.READS` and the Lua test fixture).

---

## 4. Concrete Design Options

### Option A — "Triage Brief" (Decision-first structured dashboard) *(Recommended)*

**Mental model:** Answer in 2 seconds: *"Does this program need me? Is anything firing or moving? What did it last actually tell me?"*

**Pane title:** `Program brief`

**Layout (fixed priority order, ~14–20 lines):**
1. **Status strip (1 line):** `<state> · <unread_badge> · ran <age> · ~$X.XX today` (+ `⚠ N alerts (K novel)` when alerts > 0).
2. **Headline / Needs you:** Driven by `items.py`'s ranking (never overriding parked decisions in Lua):
   - Shows `top` + `why: <top_reason>` when `top` is actionable (`decision`, `blocker`, `error`, `stalled`, or a fresh `follow_up`), plus up to 2 additional unparked `decision`/`blocker` items (as emitted by `items.py`).
   - If `top` is passive (`declared_wait`) or stale with no unparked asks: omit this block and let the footer carry the counts.
3. **Now (only shown if non-empty):**
   - **Alerts firing:** up to 3 open episodes (novel first) with age and event count.
   - **Live workers:** sessions currently `working` (no `end_kind` tag while running), plus idle unfinished (<24 h) workers with abnormal `end_kind` (`tool_only` / `empty`).
4. **Last update (max 5–6 lines, with age):** Coordinator's most recent non-heartbeat / substantive assistant message. If a `heartbeat:*` run occurred more recently, show a dim 1-line note underneath (`quiet tick <age> ago: <first ~70 chars>`).
5. **Footer (1–2 lines):** Up to 2 recent completions (`Shipped (24h): ...`) + counts of all remaining open items across every `KIND_ORDER` kind (`+2 follow-up, 1 wait, 1 info`).

#### Mockups (Option A — fully synthetic archetypes)

```text
── prog-decisions (Option A: Triage Brief) ──────────────────
idle · 10 unread · ran 9.7h ago · ~$0.00 today

NEEDS YOU (2 decisions)
• [17h] repo-a and repo-b have no CI workflows, so there is
  nothing to require. Add typecheck + test CI to both and
  require it, or drop it? Separately, 3 other repos have
  unrequired CI — require those too?
  why: The only open decision for you.
• [2d] Wake PR owners 60–90s after turn end instead of 5m idle
  to hit warm cache? ~$4/wk savings + faster reviews.

LAST UPDATE (9.7h ago)
The cross-host relay fix (repo-b#101) is merged and live on
host-b, and the end-to-end timer test passed. The worker is
waiting on the laptop deploy report before closing the task.

Shipped (24h): track-56 fixed & deployed · track-54 merged
+2 follow-up, 1 wait
```

```text
── prog-alerts (Option A: Triage Brief) ─────────────────────
idle · 10 unread · ran 5.4h ago · ~$1.94 today · ⚠ 12 alerts (1 novel)

ALERTS FIRING (12 open: 1 novel, 10 known, 1 other)
• [14m] other: webhook-ingest event (1x)
• [6.1h] novel: queue-depth monitor shard-A (1x)
• [8.2h] known: retry-exhausted monitor (3x)

LAST UPDATE (5.4h ago)
The queue-lag alert fired again for shard-A at 08:46Z. That
monitor belongs to prog-queue, so I forwarded it to their
coordinator. The other two alerts match the known retry issue.

Shipped (24h): repo-c#208 merged & verified
Nothing waiting on you · +2 follow-up, 4 waits
```

```text
── prog-active (Option A: Triage Brief) ─────────────────────
idle · 2 unread · ran 2m ago · ~$2.44 today

LIVE WORKERS (2)
● working now   Picker: replace Open items preview (study)
○ idle 1.2h     lint-rule cleanup [ended tool_only]

LAST UPDATE (2m ago)
Alert feed wiring for prog-ci is live (repo-b#102, 14:08Z, tests
passing). New alerts wake prog-ci's coordinator without auto-
repair. The worker is finished; the preview study is under way.

Shipped (24h): prog-ci alert feed live · test fix · daily panel
Nothing waiting on you · +4 follow-up, 2 waits
```

*And for `prog-quiet` (where a heartbeat tick ran 5 m after a real deploy):*
`LAST UPDATE (5.7h ago)` shows `"runtime v1.61.1 is now live on all three hosts, so your ask is done."` followed by a dim 1-line note: `quiet tick 5.6h ago: marked two finished sessions; 3 open items unchanged`.

**Data & cost:** Additive `brief` object in `items.sh --json` (~55 ms total SQLite, fail-soft per field). Removes per-hover `goose session export` completely.
**Pros:** Answers every triage question in 2 seconds; respects backend item ranking; kills `(loading…)` lag and main-thread multi-MB JSON decodes; preserves quiet-tick context without letting it bury real updates.
**Cons:** Requires a small additive change in `items.py` alongside the Lua changes in `workstation`.

---

### Option B — "Since You Last Looked" (Unread-delta feed)

**Mental model:** *"I'm doing a sweep across 23 coordinators — show me only what happened since my last interaction with this one."*

**Pane title:** `Since last look`

**Layout:**
1. **Header:** `<unread_badge> · last you spoke: <age> · ~$X.XX today`
2. **Unread coordinator updates:** Up to 3 substantive messages posted after the user's last turn / read cursor, newest first (3–4 lines each), with heartbeat ticks collapsed to a count.
3. **Changed since last look:** Newly opened/changed items, newly finished workers, newly opened alert episodes.
4. **Caught-up fallback:** When `0 unread`, collapses to a 2-line summary (`Caught up · 0 decisions · 2 waits · 1 working`).

#### Mockups (Option B)

```text
── prog-decisions (Option B: Since Last Look) ───────────────
10 unread · last you spoke: >24h ago · ~$0.00 today

UNREAD UPDATES (2 substantive, 1 heartbeat collapsed)
[9.7h ago] The cross-host relay fix (repo-b#101) is merged and
live on host-b; waiting on laptop deploy report.
[10.5h ago] Picked up the cross-host relay ask and launched a
worker to wire the relay and verify end-to-end.

CHANGED SINCE LAST LOOK
+ [decision] repo-a/repo-b have no CI — add & require, or drop?
+ [decision] Wake PR owners 60–90s after turn end for warm cache?
✓ Shipped: track-56, track-54, track-53
```

```text
── prog-alerts (Option B: Since Last Look) ──────────────────
10 unread · last you spoke: >24h ago · ~$1.94 today

UNREAD UPDATES (1 substantive)
[5.4h ago] Queue-lag alert fired for shard-A (08:46Z); forwarded
to prog-queue. Other two alerts match the known retry issue.

CHANGED SINCE LAST LOOK
⚠ +5 alert episodes (1 novel, 3 known, 1 other; latest 14m ago)
✓ Shipped: repo-c#208 merged & verified
```

```text
── prog-active (Option B: Since Last Look) ──────────────────
2 unread · last you spoke: 4m ago · ~$2.44 today

UNREAD UPDATES (1)
[2m ago] Alert feed wiring for prog-ci is live (repo-b#102).
Worker finished; preview study is under way.

CHANGED SINCE LAST LOOK
● Worker running: Picker: replace Open items preview (study)
✓ Shipped: prog-ci alert feed live
```

**Data & cost:** Same ~55 ms SQLite additions in `items.sh --json`, plus aligning the "since last look" cutoff with honk's read cursor (`oc-session-list` currently exposes `unread` and `last_event_id`, not a read-cursor timestamp in `goose/sessions.db`, so this requires honk cursor-timestamp plumbing or approximating via last non-wake user message).
**Pros:** Strongest signal-to-noise during a morning sweep across many coordinators.
**Cons:** Weak once you *have* looked — if you open a coordinator, read a decision, leave it unanswered, and return 10 minutes later, the pane goes mostly empty even though the decision is still waiting on you.

---

### Option C — "Live Ops / Compact Roster" (Zero-prose status board)

**Mental model:** *"Keep the preview pure structured telemetry — workers, alerts, items, spend. Zero LLM prose; press `<C-o>` if you want to read the coordinator."*

**Pane title:** `Program status`

**Layout:**
1. **Vitals (1 line):** `coord: idle (10 unread) · ran 9.7h ago · wakes 1 · ~$0.00 today`
2. **Workers (active + 24 h finished):** compact 1-line rows (`● working`, `○ idle`, `✓ finished <age>`), with `[ended tool_only]` only on idle abnormal endings.
3. **Alerts (if > 0):** 1-line per open episode (up to 4).
4. **Open items (all, 1-line truncated):** sorted in full `KIND_ORDER` (`decision > blocker > error > stalled > follow_up > declared_wait > info`), with age and `[stale]` flag.

#### Mockups (Option C)

```text
── prog-decisions (Option C: Live Ops) ──────────────────────
coord: idle (10 unread) · ran 9.7h ago · wakes 1 · ~$0.00 today

WORKERS
○ idle 9.7h   track-59 cross-host relay
✓ 15.9h ago   track-56 fixed and deployed
✓ 16.4h ago   track-54 merged and deployed

OPEN ITEMS (5)
[decision  17h] repo-a/repo-b have no CI — add & require, or drop?
[decision   2d] Wake PR owners 60–90s after turn end (warm cache)?
[follow_up 17h] Run home-switch on laptop for repo-c#203
[wait      10h] Cross-host relay laptop deploy report
[wait       3d] Follow-up on review-latency measurement
```

```text
── prog-alerts (Option C: Live Ops) ─────────────────────────
coord: idle (10 unread) · ran 5.4h ago · wakes 7 · ~$1.94 today

ALERTS (12 open)
! 14m  other   webhook-ingest event (1x)
! 6.1h novel   queue-depth monitor shard-A (1x)
· 8.2h known   retry-exhausted monitor (3x)
  +7 more known

WORKERS
○ idle 10.7h  triage-worker-01 (44 unread)
✓ 11.1h ago   repo-c#208 merged & verified

OPEN ITEMS (6)
[follow_up 5d stale] Legacy webhook endpoint missing retry policy
[wait      7h stale] Waiting on upstream team reply in incident thread
[wait      7h]       Monitoring shard-A lag window (watching)
  +3 more
```

```text
── prog-active (Option C: Live Ops) ─────────────────────────
coord: idle (2 unread) · ran 2m ago · wakes 5 · ~$2.44 today

WORKERS
● working now  Picker: replace Open items preview (study)
○ idle 1.2h    lint-rule cleanup [ended tool_only]
✓  6m ago      prog-ci alert feed live
✓ 9.8h ago     test fix; merge notice acked

OPEN ITEMS (6)
[follow_up  2m] Worker studying Screen 1 picker preview options
[follow_up  7d] Rotate expired staging webhook token
[wait      10h] Architecture fixes live; re-measure next month
  +3 more
```

**Data & cost:** Lightest of the three (~40 ms SQLite in `items.sh --json`; never reads coordinator message text from `goose/sessions.db`). Removes `goose session export`.
**Pros:** Ultra-scannable, uniform layout, immune to verbose LLM prose, shows every open item kind without collapsing into `+N more`.
**Cons:** Drops the coordinator's synthesized 3-sentence "what actually happened" narrative — often the fastest cue for whether `<C-o>` is needed on alert-driven or quiet programs.

---

## 5. Comparison & Recommendation

| Dimension | Current | Option A (Triage Brief) | Option B (Since Last Look) | Option C (Live Ops) |
|---|---|---|---|---|
| Respects backend ranking & surfaces asks above the fold | Clipped / 1 item | **Yes (always first)** | Only if unread | Yes (1-line truncated) |
| Surfaces firing alerts & live/stalled workers | No | **Yes** | Only new ones | **Yes** |
| Handles heartbeat / housekeeping noise cleanly | No (48% noise) | **Yes (`coord_run.trigger` + dim note)** | **Yes** | N/A (no prose) |
| Useful when re-checking a program after reading | Poorly | **Yes** | Weak (empty once read) | **Yes** |
| First-hover latency | 350–550 ms + `(loading…)` | **0 ms** | **0 ms** | **0 ms** |
| Added snapshot latency (all 23) | 0 ms (pays on hover) | **+~55 ms** | **+~55 ms** (+ cursor plumbing) | **+~40 ms** |
| Contract changes (`items.sh --json`) | None | Additive fail-soft `brief` | Additive `brief` + honk cursor | Additive fail-soft `brief` |

### Recommendation: **Option A — Triage Brief**

Option A directly answers the Screen 1 decision (*"Does this coordinator need me, is anything burning or moving, and what did it last actually say?"*) without overriding stall-watch's own item ranking:
- Fixes all five failure modes in one pass.
- Reuses existing stall-watch modules (`observe.py`/`goose_workers.turn_end_info`, `coord_run.trigger`, `costline.py` + `parent_session_id` rollup) rather than duplicating logic.
- Keeps total open latency around **~1.52 s** (inside the 5 s budget), drops hover latency to **0 ms**, and fails soft per field so `items.sh` never breaks picker startup.
- Stays useful both on a morning sweep (unlike Option B, which empties once read) and when scanning alert/quiet programs (unlike Option C, which drops the coordinator's narrative).

### Optional Phase 0 (`workstation`-only, zero backend changes)
Before touching `items.py`, `spec.lua` can already:
1. Show coordinator `unread` (via `unread_badge`) in the preview header.
2. List currently `working` tagged sessions for the program from `state.snap.rows`.
3. Put the actionable item block **above** the coordinator transcript so it is never clipped below the fold.

### Related follow-up noticed during measurement
- `last_tick_activity` in the Screen 1 **list row** (`checked Xd ago`) is stale or `null` on all 23 programs since the tools-mode migration (10 stale/epoch, 13 `null`); only `last_run_at` is live. Worth dropping `checked ...` from `spec.program_display` in the same PR when the chosen preview option is implemented.
