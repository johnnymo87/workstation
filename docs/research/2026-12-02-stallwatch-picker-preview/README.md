# Stall-Watch Picker (`<leader>fp`) Screen 1 Preview Redesign

**Date:** 2026-12-02
**Status:** Research & design options (docs-only; awaiting selection before implementation)
**Context:** `assets/nvim/lua/user/stallwatch_picker/` (`init.lua`, `spec.lua`, `source.lua`, `model.lua`), originally shipped under `workstation-p8ch`.

> **Privacy note:** `workstation` is a public repo. All fleet-wide counts and latency benchmarks below are real measurements taken on cloudbox on 2026-12-02 across 23 active programs; all program names, item text, worker titles, and alert keys in the mockups are synthetic equivalents matching the exact structure and ages observed in live data.

---

## 1. Why the Current "Open items" Preview Is Useless

Today, Screen 1 of `<leader>fp` (`init.lua:214`, `render_program_preview`) renders a buffer titled **`Open items`** with two stacked blocks separated by a 48-character horizontal rule (`────`):

1. **Top block (`spec.coord_block_lines`, up to 22 lines):** On every cursor move, `init.lua` waits 150 ms (`PREVIEW_DEBOUNCE_MS`), spawns `goose session export --session-id <gid> --format json` (3 s timeout), decodes the entire transcript in Lua, and prints up to 20 lines of the coordinator's **most recent raw assistant message** under `── coordinator goose:<id> · <state> · <age> ──`.
2. **Bottom block (`spec.program_preview_lines`):** Prints **only `prow.top`** (a single open item, its named sessions, optional `why:` line) followed by `+N more open (M new)`.

Measured across all **23 enabled programs** on 2026-12-02, five concrete failure modes make this pane unhelpful when choosing which coordinator to jump into (`<C-o>`) or drill into (`<CR>`):

### Failure mode 1: Half of all coordinator last messages are internal wake bookkeeping
Across the 23 coordinators today, **11 / 23 (48%)** had a last raw assistant message that was internal housekeeping rather than a report to the human:
- **6 / 23** start with `"Nothing new..."` / `"Nothing needs you..."` (quiet heartbeat ticks).
- **5 / 23** are `"I trimmed my notes..."` / `"I tidied up..."` (internal maintenance).
- In several cases, a quiet tick ran 5–20 minutes after a real milestone report (e.g. a multi-host deploy completing) and completely overwrote the preview with `"Nothing new here."`

### Failure mode 2: The actual open item is clipped below the fold — and usually stale or passive
Because `coord_block_lines` consumes up to 22 lines above the rule, `program_preview_lines` is routinely pushed to the bottom edge of a 35–45 line Telescope preview window. Even when visible, `prow.top` is rarely an actionable ask:
- **9 / 23 (39%)** top items are marked `(stale)`.
- **6 / 23 (26%)** top items have not been updated in >3 days (up to 12.8 days old).
- **5 / 23 (22%)** top items are `declared_wait` (nothing for the human to do).
- **4 / 23 (17%)** programs have `(no open items)`.
- Only **5 / 23 (22%)** have a `decision` as their top item.
- Worse, a 6-day-old `follow_up` reminder can sit as `prow.top` while today's active workers and freshly shipped work are collapsed into `+5 more open (3 new)`.

### Failure mode 3: Live operational state is completely invisible (even data already in memory)
- `oc-session-list` **already returns** `unread` counts for every coordinator (ranging from `1` to `43` unread today) and `effective_state` (`working`, `idle`, `error`, `question`) for every tagged worker in `state.snap.rows` — yet Screen 1 discards both.
- Firing alert episodes (e.g. a program with **12 open alert episodes**, including a novel alert from 6 h ago and a fresh event 14 m ago) never appear at all.
- Live workers currently running (`working`) or recently ended abnormally (`end_kind = tool_only` / `empty`) never appear.
- Recent completions / merges (last 24 h) and today's spend never appear.

### Failure mode 4: Per-cursor `goose session export` causes visible lag and multi-MB JSON decoding
Every cursor step triggers a 150 ms debounce + **200–400 ms** subprocess export + `vim.json.decode` on Neovim's main thread. Live coordinator exports today range from **0.9 MB to 21.1 MB** (median ~3.5 MB; four programs exceed 11 MB). Moving down the list repeatedly flashes `(loading…)` and hitches the UI.

### Failure mode 5: Title mismatch and noisy repetition
- The pane is titled **`Open items`** even though the top half (often the entire viewport) is a raw coordinator transcript tail.
- The header repeats `goose:<internal_id> · idle · 4m ago` — an opaque internal ID — while the left list row already shows coordinator liveness and `ran Xm ago` (and note: `last_tick_activity` in the left row is itself stale/absent on most programs after the tools-mode migration, a separate cleanup worth noting).

### Current preview rendered on three representative archetypes

```text
── prog-active (current "Open items" preview) ───────────────
── coordinator goose:20260101_01 · idle · 4m ago ──
(flashes "(loading…)" for ~430ms while exporting 8.9 MB JSON)
Feed wiring for prog-ci is live (repo-b#102, deployed 14:08Z).
A new alert wakes the coordinator; no auto-repair starts.
The worker is finished, and the preview study is under way.
────────────────────────────────────────────────
[follow_up] Clean up 3 test messages in your self-DM when
            convenient. (changed)

+5 more open (3 new)
```
*Problems:* 6.7-day-old self-DM chore is the only item shown; today's live `working` worker and 2 unread messages are invisible; 8.9 MB export on cursor move.

```text
── prog-alerts (current "Open items" preview) ───────────────
── coordinator goose:20260101_02 · idle · 5h ago ──
(flashes "(loading…)" for ~470ms while exporting 11.7 MB JSON)
The late-delivery alert fired again for region-A at 08:46Z.
That monitor belongs to prog-late, so I forwarded it to their
coordinator. The other two alerts are already being handled.
────────────────────────────────────────────────
[follow_up] PROJ-104: one new SKU has no warehouse mapping
            for the 12-28 cycle; worker re-checks 12-07.
    - triage-worker-01
(changed) (stale)

+5 more open (2 new)
```
*Problems:* 5.2-day-old `(stale)` item occupies the bottom half while **12 open alert episodes** (1 novel, 1 event 14 m ago), 10 unread messages, and `$1.94` spend today are completely hidden.

```text
── prog-quiet (current "Open items" preview) ────────────────
── coordinator goose:20260101_03 · idle · 5h ago ──
(flashes "(loading…)" for ~410ms while exporting 7.0 MB JSON)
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

At Screen 1, the user is scanning ~23 programs to answer one question: **"Which coordinator should I jump into (`<C-o>`) or inspect (`<CR>`) right now?"**

Ranked by decision value:
1. **Is it waiting on me?** — Open `decision` / `blocker` items stated as clear questions (never drowned out by old `follow_up`s or passive `declared_wait`s).
2. **Is something on fire or moving right now?** — Open/novel alerts firing, live workers currently `working` or ended abnormally (`end_kind != text`), and unread count since last look.
3. **What did the coordinator last *substantively* report?** — Skipping quiet ticks (`"Nothing new..."`) and housekeeping (`"I trimmed my notes..."`), with its age.
4. **What just landed & how active/expensive is it?** — Recent completions (last 24 h), spend today (catches runaway loops), and quiet time.

---

## 3. Data Availability & Cost Budget

### Current snapshot baseline (measured on cloudbox, 23 programs)
| Step | Measured time | Notes |
|---|---:|---|
| `items.sh --json` | 88 ms | Reads `state.db` (`item`, `program`, `wake_request`) |
| `oc-tags sessions <tag>` × 23 (parallel) | 180 ms | 1,119 tagged IDs |
| `oc-session-list --with-state --fold --goose --ids <union>` | 1,196 ms | 1,170 IDs → 1,095 rows (incl. `unread`, `effective_state`) |
| **Total open latency** | **1,463 ms** | Well inside 5,000 ms timeout (~3.5 s headroom) |
| Per-cursor `goose session export` (current) | 200–400 ms + 150 ms debounce | 0.9–21.1 MB JSON decoded in Lua on every move |

### Candidate data sources (all measured across all 23 programs)
| Signal | Source | Measured cost (all 23) | Verdict |
|---|---|---:|---|
| Decisions / blockers / all open items | `state.db` (`item`) | **0 ms** (already in `items.sh`) | Use — filter/group by kind instead of `prow.top` only |
| Coordinator `unread` & `effective_state` | `oc-session-list` | **0 ms** (already in `snap.rows`) | Use — already fetched, currently ignored on Screen 1 |
| Live workers (`working`, recent `idle`) | `snap.rows` + `state.db` (`roster.finished_at`) | **~2 ms** | Use — `roster.finished_at IS NOT NULL` cleanly filters done sessions |
| Worker `end_kind` (`tool_only`, `empty`) | `goose/sessions.db` (`messages`) | **15.8 ms** | Use — flags silent stalls on non-finished 24 h workers |
| Last substantive coord message + age + last human turn | `goose/sessions.db` (`messages`) | **12.4 ms** | **Big win** — 470× faster than `goose session export` (5,854 ms total); eliminates `(loading…)` flash and 21 MB Lua decodes |
| Open alert episodes (count, novel vs known, latest) | `state.db` (`alert_episode`) | **1.2 ms** | Use — essential for alert-driven programs |
| Recent completions (last 24 h) | `state.db` (`roster.finished_at`, `reason`) | **~1 ms** | Use — concise human-readable outcomes, already attributed per program |
| Spend today (ET midnight → now) | `tags.db` + `goose/sessions.db` (`usage_ledger`) | **28.0 ms** | Use — vs **59.2 s** for `oc-tags report --days 1` (unusable in a 5 s budget). Covers goose sessions (virtually all active fleet spend); label as `~$X.XX` |
| Active waits | `agent-wait/waits.db` | **2.7 ms** | Optional — most waits are already summarized in `declared_wait` items |
| Recent rollouts | `lgtm/shepherd/rollout-ledger.ndjson` | **5.7 ms** | Skip for v1 — keyed by repo/PR rather than program tag; `roster.reason` already captures per-program ships cleanly |

**Total added cost inside `items.sh --json`:** **~48–60 ms** across all 23 programs (`items.sh --json`: ~88 ms → ~145 ms; total snapshot open: ~1.52 s; cursor-move latency: **0 ms**, down from ~400–550 ms).

Because the `items.sh --json` v1 contract explicitly allows additive fields without a version bump, `stallwatch_picker` keeps its clean boundary (never opening `state.db` or `sessions.db` directly from Lua) and degrades gracefully if older `items.sh` output lacks the new fields.

---

## 4. Concrete Design Options

### Option A — "Triage Brief" (Decision-first structured dashboard) *(Recommended)*

**Mental model:** Answer in 2 seconds: *"Does this program need me? Is anything firing or running? What did it last actually tell me?"*

**Pane title:** `Program brief`

**Layout (fixed priority order, ~14–20 lines, zero scrolling for typical programs):**
1. **Status strip (1 line):** `<state> · <N> unread · ran <age> · ~$X.XX today` (+ `⚠ N alerts (K novel)` when alerts > 0).
2. **Needs you (`decision` / `blocker` items, up to 3):** Full question text + age + `why:`. If none: omitted (or single dim line `Nothing waiting on you`) — never padded with stale `follow_up`s or `declared_wait`s.
3. **Now (only shown if non-empty):**
   - **Alerts firing:** up to 3 open episodes (novel first) with age and event count.
   - **Live workers:** currently `working` sessions, plus recent (<24 h) unfinished workers with abnormal `end_kind` (`tool_only` / `empty`).
4. **Last update (max 5–6 lines, with age):** Coordinator's most recent *substantive* assistant message (skipping `"Nothing new..."` / `"I trimmed my notes..."` prefixes). If a quiet tick ran more recently, append `(quiet tick <age> ago)`.
5. **Footer (1–2 lines):** Up to 2 recent completions (`Shipped (24h): ...`) + count of remaining open items (`+3 follow-up, 2 waits`).

#### Mockups (Option A)

```text
── prog-decisions (Option A: Triage Brief) ──────────────────
idle · 10 unread · ran 9.7h ago · ~$0.00 today

NEEDS YOU (2 decisions)
• [17h] repo-a and repo-b have no CI workflows at all, so there
  is nothing to require (track-55). Add typecheck + test CI to
  both and require it, or drop it? Separately, 3 other repos have
  unrequired CI — require those too?
  why: The only open decision for you.
• [2d] Wake PR owners 60–90s after turn end instead of 5m idle
  to hit warm cache (track-49)? ~$4/wk savings + faster reviews.

LAST UPDATE (9.7h ago)
The cross-host relay fix (repo-b#101) is merged and live on
host-b, and the end-to-end timer test passed. The worker is
waiting on the laptop deploy report before closing the bead.

Shipped (24h): track-56 fixed & deployed · track-54 merged
+2 follow-up, 1 wait
```

```text
── prog-alerts (Option A: Triage Brief) ─────────────────────
idle · 10 unread · ran 5.4h ago · ~$1.94 today · ⚠ 12 alerts (1 novel)

ALERTS FIRING (12 open: 1 novel, 10 known, 1 other)
• [14m] other: incoming feed event (1x)
• [6.1h] novel: carrier-lag monitor (1x)
• [8.2h] known: unlabelled-ref monitor (3x)

LIVE WORKERS (1)
• idle 10.7h · triage-worker-01 (44 unread)

LAST UPDATE (5.4h ago)
The late-delivery alert fired again for region-A at 08:46Z.
That monitor belongs to prog-late, so I handed it off to their
coordinator. The other two alerts match the known carrier issue.

Shipped (24h): repo-c#208 merged & verified
Nothing waiting on you · +2 follow-up, 4 waits
```

```text
── prog-active (Option A: Triage Brief) ─────────────────────
idle · 2 unread · ran 2m ago · ~$2.44 today

LIVE WORKERS (1 working)
● working now · Picker: replace the Open items preview [tool_only]

LAST UPDATE (2m ago)
Alert feed wiring for prog-ci is live (repo-b#102, 14:08Z, tests
passing). New alerts wake prog-ci's coordinator without auto-
repair. The worker is finished; the preview study is under way.

Shipped (24h): prog-ci alert feed live · test fix · daily panel
Nothing waiting on you · +4 follow-up, 2 waits
```

*And for `prog-quiet` (where the last raw message was `"Nothing needs you"` 5 m after a real deploy):*
`LAST UPDATE (5.7h ago; quiet tick 5m later)` shows `"runtime v1.61.1 is now live on all three hosts, so your 11-30 ask is done."` instead of `"Nothing needs you."`

**Data & cost:** Additive fields in `items.sh --json` (`brief`: `last_substantive_msg`, `last_quiet_tick_ms`, `open_alerts`, `recent_completions`, `live_workers` / `finished_ids`, `spend_today_usd`), ~55 ms total SQLite. Removes per-cursor `goose session export` completely.
**Pros:** Immediately answers every triage question; surfaces decisions, alerts, and live workers above the fold; kills the `(loading…)` lag; handles quiet programs cleanly.
**Cons:** Requires a small additive PR in the private stall-watch repo (`items.py`) in addition to the Lua changes in `workstation`. Quiet-message filtering uses a simple prefix/heuristic list (or a coordinator-side flag later) and could occasionally misclassify an unusual phrasing.

---

### Option B — "Since You Last Looked" (Unread-delta feed)

**Mental model:** *"I'm doing a sweep across 23 coordinators — show me only what happened since my last interaction with this one."*

**Pane title:** `Since last look`

**Layout:**
1. **Header:** `<N> unread · last you spoke: <age> · ~$X.XX today`
2. **Unread coordinator updates** (up to 3 substantive messages posted after the user's last turn / read cursor, newest first, 3–4 lines each, skipping quiet ticks).
3. **New/changed state since last look:** newly opened/changed items, newly finished workers, newly opened alert episodes.
4. **Quiet fallback:** When caught up (`0 unread`), collapses to a 2-line summary (`Caught up · 0 decisions · 2 waits · 1 working`).

#### Mockups (Option B)

```text
── prog-decisions (Option B: Since Last Look) ───────────────
10 unread · last you spoke: >24h ago · ~$0.00 today

UNREAD UPDATES (2 substantive, 1 quiet skipped)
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
[5.4h ago] Late-delivery alert fired for region-A (08:46Z);
forwarded to prog-late. Other two alerts are known carrier issue.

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
● Worker running: Picker: replace the Open items preview
✓ Shipped: prog-ci alert feed live
```

**Data & cost:** Same ~55 ms SQLite additions in `items.sh --json`, plus aligning the "since last look" cutoff with honk's read cursor (currently `oc-session-list` exposes `unread` count and `last_event_id`, not a read-cursor timestamp in `goose/sessions.db`, so either honk exposes the cursor timestamp or we approximate with the last non-wake user message in `sessions.db`).
**Pros:** Best signal-to-noise during a morning sweep across many coordinators; explicitly distinguishes new news from old state.
**Cons:** Weak once you *have* looked — if you open a coordinator, read a decision, leave it unanswered, and come back 10 minutes later, the pane goes mostly empty even though the decision is still waiting on you. Also needs read-cursor timestamp plumbing to avoid drift between "last message you sent" and "last time you viewed the session".

---

### Option C — "Live Ops / Compact Roster" (Zero-prose status board)

**Mental model:** *"Keep the preview pure structured telemetry — workers, alerts, items, spend. Zero LLM prose; press `<C-o>` if you want to read the coordinator."*

**Pane title:** `Program status`

**Layout:**
1. **Vitals (1 line):** `coord: idle (10 unread) · ran 9.7h ago · wakes 1 · ~$0.00 today`
2. **Workers (active + 24 h finished):** compact 1-line rows (`● working`, `○ idle`, `✓ finished <age>`), with `[end_kind]` tag when abnormal.
3. **Alerts (if > 0):** 1-line per open episode (up to 4).
4. **Open items (all, 1-line truncated):** sorted `decision > blocker > follow_up > declared_wait`, with age and `[stale]` flag.

#### Mockups (Option C)

```text
── prog-decisions (Option C: Live Ops) ──────────────────────
coord: idle (10 unread) · ran 9.7h ago · wakes 1 · ~$0.00 today

WORKERS
○ idle 9.7h   track-59 cross-host relay
✓ 15.9h ago   track-56 fixed and deployed
✓ 16.4h ago   track-54 merged and deployed

OPEN ITEMS (5)
[decision 17h]  repo-a/repo-b have no CI — add & require, or drop?
[decision  2d]  Wake PR owners 60–90s after turn end (warm cache)?
[follow_up 17h] Run home-switch on laptop for repo-c#203
[wait     10h]  Cross-host relay laptop deploy report
[wait      3d]  Follow-up on review-latency measurement
```

```text
── prog-alerts (Option C: Live Ops) ─────────────────────────
coord: idle (10 unread) · ran 5.4h ago · wakes 7 · ~$1.94 today

ALERTS (12 open)
! 14m  other   incoming feed event (1x)
! 6.1h novel   carrier-lag monitor (1x)
· 8.2h known   unlabelled-ref monitor (3x)
  +7 more known

WORKERS
○ idle 10.7h  triage-worker-01 (44 unread)
✓ 11.1h ago   repo-c#208 merged and verified

OPEN ITEMS (6)
[follow_up 5d stale] PROJ-104: unmapped SKU for 12-28 cycle
[wait      7h stale] PROJ-109: carrier zip-map reply posted
[wait      7h]       Dry-run alert for order-01 (watching)
  +3 more
```

```text
── prog-active (Option C: Live Ops) ─────────────────────────
coord: idle (2 unread) · ran 2m ago · wakes 5 · ~$2.44 today

WORKERS
● working now  Picker: replace Open items preview [tool_only]
✓  6m ago      prog-ci alert feed live
✓ 9.8h ago     test fix; merge notice acked
✓ 10.9h ago    daily machine panel shipped

OPEN ITEMS (6)
[follow_up  2m] Worker studying Screen 1 picker preview options
[follow_up  7d] Clean up 3 test messages in self-DM
[wait      10h] Architecture fixes live; re-measure 12-15
  +3 more
```

**Data & cost:** Lightest of the three (~40 ms SQLite in `items.sh --json`; never reads coordinator message text from `goose/sessions.db`). Removes `goose session export`.
**Pros:** Ultra-scannable, uniform layout, completely immune to noisy/verbose LLM messages, shows *all* open items instead of hiding them behind `+N more`.
**Cons:** Loses the coordinator's synthesized 3-sentence "what actually happened" narrative — which is often the single fastest way to decide whether a coordinator needs `<C-o>` (especially for alert-driven or quiet programs where the items list is stale or empty).

---

## 5. Comparison & Recommendation

| Dimension | Current | Option A (Triage Brief) | Option B (Since Last Look) | Option C (Live Ops) |
|---|---|---|---|---|
| Surfaces open decisions above the fold | Rarely (clipped / 1 item) | **Yes (always first)** | Only if unread | Yes (1-line truncated) |
| Surfaces firing alerts & live workers | No | **Yes** | Only new ones | **Yes** |
| Skips `"Nothing new"` / `"trimmed notes"` | No (48% noise) | **Yes** | **Yes** | N/A (no prose) |
| Works when you re-check a program | Poorly | **Yes** | Weak (empty once read) | **Yes** |
| Cursor-move latency | 350–550 ms + `(loading…)` | **0 ms** | **0 ms** | **0 ms** |
| Added snapshot latency (all 23) | 0 ms (pays per move) | **+~55 ms** | **+~55 ms** (+ cursor plumbing) | **+~40 ms** |
| Contract changes (`items.sh --json`) | None | Additive v1 fields | Additive v1 fields + honk cursor | Additive v1 fields |

### Recommendation: **Option A — Triage Brief**

Option A directly matches the decision being made at `<leader>fp` Screen 1: *"Does this coordinator need me, is anything burning or moving, and what did it last actually say?"*
- It fixes all five failure modes of the current pane in one pass.
- It stays under **~1.52 s** total snapshot open time (inside the 5 s budget) and drops cursor-move latency to **0 ms** by replacing per-cursor `goose session export` with a single 12 ms SQLite read in `items.sh --json`.
- Unlike Option B, it stays useful whether you are doing a morning sweep or re-checking a program 10 minutes after reading it.
- Unlike Option C, it keeps the coordinator's synthesized human-facing update (without the 48% quiet-tick/housekeeping noise).

### Optional Phase 0 (zero backend changes, `workstation`-only)
If an immediate improvement is wanted before touching `items.py`, `spec.lua` can already:
1. Show `prow.coord.row.unread` in the header (already in `snap.rows`).
2. Filter `program_preview_lines` to show `decision` / `blocker` items first (full text) instead of only `prow.top`, and demote stale/passive waits to the summary count.
3. List active `working` tagged sessions from `state.snap.rows`.

However, the full win (killing the 1–21 MB `goose session export` lag, skipping quiet ticks, showing firing alerts, recent completions, worker `end_kind`, and today's spend) comes from the ~55 ms additive fields in `items.sh --json` under Option A.

### Related follow-up noticed during measurement
- `last_tick_activity` in the Screen 1 **list row** (`checked 61d ago`) is stale or `null` for all 23 programs since the tools-mode migration (only `last_run_at` is live). Worth dropping `checked ...` from `spec.program_display` in the same implementation PR when Option A (or B/C) is built.
