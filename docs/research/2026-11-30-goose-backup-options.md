# Low-Maintenance Backup Strategy Behind Goose

**Date:** 2026-11-30 (updated 2026-12-04, bead `workstation-i0hi.19`)
**Status:** Implemented (Option F); on 2026-12-04 work machines (`cloudbox`, Mac) moved the M4 leg from `claude-breakglass` to `agy-breakglass` (`pkgs.antigravity-cli`, default `gemini-4-neon-medium`, Gemini Enterprise seat login with `AGY_ADC_AUTH=true` emergency ADC fallback) and switched `goose-breakglass`'s work-machine default to `gemini-4-neon` (direct Vertex via ADC). `devbox` (personal) remains on `goose-breakglass` (`claude-opus-5-5`) + `claude-breakglass` (Max mode).
**Question:** Keeping our full OpenCode stack as a backup to Goose carries heavy maintenance bloat (e.g., our stale v1.18.18 fork's compaction prompt triggering Anthropic classifiers, per Jonathan's 2026-11-30 ask). What is a much cheaper-to-maintain backup that still covers the real failure modes?

---

## Executive Recommendation

**Adopt a thin hybrid (Option F): retire the entire integrated OpenCode platform, run zero always-on backup daemons, and separate execution independence from harness diversity — with nothing automated failing over between harnesses.**

1. **M1 (self-referential host ops — switches & service restarts):** No second agent harness. Run deterministic switches/restarts via detached `systemd-run` units (plus `goose-turn-resume`), from another host (`devbox`/Mac), or by hand.
2. **M2 (`goose-serve`/`honkd` wedge or DB corruption):** A ~20-line `goose-breakglass` wrapper executing a GC-rooted `/var/lib/goose/recovery` symlink (advanced only after a standalone smoke test, with `--bin` override — **not** `goose-link previous`, because `goose-link rollback` swaps the bad build into `previous`), using a private `GOOSE_PATH_ROOT` (outside `goose-serve`'s cgroup, bypassing `honkd`) and **direct Vertex via ADC**.
3. **M3 (bad Goose upgrade):** Already solved by `goose-link` + `goose-cutover` atomic rollback.
4. **M4/M5 (Goose-specific harness bug, or local proxy `cfp`/`aigateway`/`teamclaude` outage):** One stock, zero-patch, zero-plugin, CLI-only heterogeneous agent — **Claude Code CLI** (`claude-breakglass`, `DISABLE_AUTOUPDATER=1`), on **direct Vertex via ADC** (`CLAUDE_CODE_USE_VERTEX=1`, reading `ANTHROPIC_VERTEX_PROJECT_ID` from the `GOOGLE_CLOUD_PROJECT` secret). **Pre-adoption gate:** verify whether `pkgs.claude-code` (`2.1.223` in nixpkgs 26.05) passes Vertex tool-use with current models, or pull from `nixpkgs-unstable` (see §Why Claude Code).
5. **Anti-rot:** One weekly alert-only smoke probe per break-glass wrapper that makes **one read-only tool call** (catching credential, model-gate, and tool-use rot, not just auth). Deploy wrappers on `cloudbox`, `devbox`, and Mac so recovery survives a single-host outage.

**Runner-up:** **Option B alone** (`goose-breakglass` + detached units, no second CLI), accepting the risk of a bug shared across both `current` and `recovery` Goose binaries.

**Hard boundary:** **Only interactive SSH/tmux gets a backup.** Do not wire any backup into Slack `/launch`, `pigeon`, `honkd`, `stall-watch`, or `lgtm`. When Goose is down, automated surfaces should stop and alert.

---

## What the OpenCode Backup Currently Costs

Measured on `cloudbox` and in `workstation`, `pigeon`, `lgtm`, and `eng-agent-platform` (2026-11-30):

| Layer | Current footprint |
|---|---|
| **Fork & pin** | `opencode-patched` pinned at `v1.18.18-patched.5` (held since 2026-08-14; last patched 2026-09-25). Upstream `anomalyco/opencode` is at `v2.4.3` (2026-11-29). Carries **30 local patches** (`patches/*.patch` + 68 KB `apply.sh`), 4-platform release CI, and `update-opencode-patched.yml`. Older forks (`opencode-cached`, `opencode-anthropic-auth`, `opencode-vicoa`) are already dormant/archived. |
| **Workstation code (~32k LOC)** | `pkgs/opencode-*` + `pkgs/oc-throwaway-serve` (~22.5k LOC, incl. `opencode-frontdoor` 5.8k LOC src), `assets/opencode/plugins/*.ts` (5.4k LOC, ~15 plugins), `users/dev/opencode-config.nix` (3.3k LOC), `serve-pool.nix`, `opencode-llm-audit.nix`, `AGENTS.opencode.md`, ~10 OpenCode-only skills, 2 OpenCode-only agents (`librarian`, `vision-qa`), plus systemd units on `cloudbox`, `devbox`, and macOS. *(Shared `pkgs/opencode-drift-alert` stays.)* |
| **Maintenance churn** | 326 commits touching OpenCode/serve/frontdoor paths since 2026-06-01; ~40+ commits since 2026-10-01 keeping models, MCP definitions, and guards synced across both harnesses. |
| **Cloudbox runtime** | 4× `opencode-serve@4096..4099` (~2.5 GB live RSS), `opencode-frontdoor`, `opencode-lockprobe`, `opencode-llm-audit`, 5 timers (`opencode-serve-canary`, `opencode-frontdoor-canary`, `opencode-phantom-busy-sweeper`, `opencode-plugin-canary`, `oc-attach-reap`), and an **18 GB** `opencode.db` (21,027 sessions; 6 new root sessions in last 24h, mostly charter-exception deploys/restarts plus a few ad-hoc sessions). |
| **Consumer coupling** | `pigeon`: `packages/opencode-plugin` (5.6k LOC) + `opencode-client.ts` / `opencode-direct/` (1.1k LOC); default `/launch` is already Goose, but `swarm_launch` still hardcodes OpenCode. `honkd`: reads `--mcp-catalog ~/.config/opencode/opencode.json`. `stall-watch`: default is Goose (since 2026-11-24); OpenCode kept for charter exceptions + rollback lever. `lgtm`: review and gather default to Goose (no new OpenCode reviews since 2026-11-25); `shepherdRun.ts` reads `opencode.db` for historical PR attribution. |

---

## Failure Modes & Which Surfaces Need a Backup

| Mode | Failure | What actually covers it | Needs a 2nd harness? |
|---|---|---|---|
| **M1** | Self-referential host ops (NixOS/HM switch, restarting `goose-serve`, `honkd`, or `cfp`, `reset-workspace`) | Detached `systemd-run` unit + `goose-turn-resume`, another host, or human hands. *(NixOS/HM switches don't bounce `goose-serve`, which sets `restartIfChanged = false`.)* | **No** |
| **M2** | `goose-serve` or `honkd` wedge / crash / DB corruption | `goose-breakglass` (`/var/lib/goose/recovery` binary, private `GOOSE_PATH_ROOT`, direct Vertex, no `honkd`) | **No** |
| **M3** | Bad Goose upgrade | Already solved by `goose-link` + `goose-cutover` atomic rollback | **No** |
| **M4** | Goose-specific harness/fork/prompt bug (present across `current` and `recovery`) | Stock heterogeneous CLI (`claude-breakglass`) in SSH/tmux | **Yes** |
| **M5** | Local model-path outage (`cfp`, `aigateway`, or `teamclaude` broken) | Direct Vertex via ADC from either break-glass wrapper *(today's OpenCode backup misses this because it also routes through `cfp`/`aigateway`)* | **No (needs proxy bypass)** |
| **—** | Upstream LLM provider/model outage | Already handled at the proxy/model-switch layer (Opus ↔ Gemini/GPT) | **No** |

**Surface boundary:** Interactive SSH/tmux is the only surface that needs a backup. Keeping a second harness synced across model catalogs, MCP definitions, and Slack/swarm consumers is what turns a cold standby into a second production platform.

---

## Options Compared

*Note: **Build effort** is the cost to add the replacement; **Retirement effort** (stopping the OpenCode runtime + deleting ~32k LOC across 4 repos) is the same for B, C, E, and F (~1–2d to stop runtime, ~3d+ mechanical/parallelisable for full deletion).*

| Option | Ongoing upkeep | Covers | Misses / Risks | Build effort | What can be deleted |
|---|---|---|---|---|---|
| **A. Thin Upstream OpenCode** (v2.4.x, 0 patches/plugins, CLI-only) | Low–Medium (nixpkgs 26.05 only has `1.19.3`, so v2.4.x needs a custom fetcher/update loop) | M2, M4, M5 (if direct Vertex) | **High state-collision hazard:** `OPENCODE_DB` is a session env var pointing at the 18 GB DB, and `db-isolation-guard.patch` is one of the 30 patches — stock v2 would open & migrate the 18 GB DB and load `~/.config/opencode` plugins unless wrapped under a new name with `OPENCODE_DB` unset and private XDG dirs. Temptation to re-wire old integrations. | Medium (1d) | Pool, frontdoor, 30 patches, 15 plugins, watchdogs, pigeon/stall-watch/lgtm wiring |
| **A′. Thin Upstream OpenCode + 1 serve** | High | M1–M4 | **Reject.** A live serve drags `pigeon`'s plugin and client back against a v2 API they weren't written for. | High | Pool/frontdoor only |
| **B. Isolated Goose** (`goose-breakglass`) | Near-zero (~20 LOC wrapper + `/var/lib/goose/recovery` GC root) | M2, M5 (with direct Vertex); M3 via `goose-cutover` | Misses M4 (bug shared across `current` and `recovery` of our patched Goose fork). | Small (0.5d) | Entire OpenCode stack |
| **C. Stock CLI Break-Glass** (Claude Code or Codex, SSH/tmux only) | Low (`claude-code` or `codex` from nixpkgs; periodic bumps needed for model gates) | M2, M4, M5 (with direct Vertex) | Proprietary/unfree (`claude-code`) or Responses-API proxy friction (`codex`). No M1 automation (acceptable). | Small (0.5d) | Entire OpenCode stack |
| **D. Thin ACP Fallback in `honkd`/`pigeon`** | High | Slack `/launch --backend backup` | **Reject (trap).** ACP standardizes wire messages, not `honkd`'s durable SSE replay, mid-turn takeover, per-session MCP toggling, or permission lifecycle. Recreates two integrations. | Large | OpenCode-specific HTTP/SSE client, replaced by new ACP adapter glue |
| **E. Drop Backup Entirely** | Zero | M3 (`goose-cutover`), M1 (`systemd-run`) | No agentic help during M2/M4/M5 (plain SSH/shell only). | Zero | Entire OpenCode stack |
| **F. Hybrid (Recommended):** Detached ops (M1) + `goose-breakglass` (M2) + `claude-breakglass` (M4/M5) + weekly tool-call probe | Low (~100 LOC total; zero daemons, zero forks, zero plugins) | **M1, M2, M3, M4, M5** | Unwired from Slack/swarm; direct Vertex bypasses both `aigateway`'s cost ledger and `cfp`'s daily Vertex spend cap (and fails on quota if M5 is Vertex quota exhaustion). | Small (0.5–1d) | Entire OpenCode stack (~32k LOC workstation, ~6.7k LOC pigeon, 4 serves / ~2.5 GB RAM, 18 GB live DB, `opencode-patched` archived) |

### Why Claude Code over Stock OpenCode v2 / Codex for the M4 Leg

- **Direct Vertex is first-class:** `CLAUDE_CODE_USE_VERTEX=1` + ADC works without patches and avoids Max-pool ToS/intermediation questions.
- **Zero state collision & zero re-wiring gravity:** Cannot accidentally open `OPENCODE_DB` or load `~/.config/opencode` plugins, and cannot be casually re-wired into `pigeon`/`stall-watch`.
- **Native instructions/skills:** Recent Claude Code supports `AGENTS.md` (and `~/.claude/CLAUDE.md` can `@~/.agents/AGENTS.md`) and `SKILL.md` via symlink.
- **Known caveat to verify before committing (version gate):** `users/dev/claude-code-version-override.nix` documents Anthropic rejecting `claude-fable-5-2` for any Claude Code version `< 2.1.290` on the Max path. Our nixpkgs 26.05 pin ships `claude-code` `2.1.223` (whereas `opencode` is `1.19.3`, still v1.x, and `codex` is `0.146.0`). Freezing `claude-code` on stable 26.05 with `DISABLE_AUTOUPDATER=1` could rot against new models just like OpenCode did. **Gate:** test `2.1.223` on Vertex with `claude-opus-5-5` (including tool use) in Step 1; if gated, pull `claude-code` from `nixpkgs-unstable` or track it via the existing weekly flake update.

---

## Key Calls Where `oracle-fable` and ChatGPT Differed

Both reviewers independently recommended Option F (and rejected Option D as a trap). Three design calls required reconciliation:

1. **Goose recovery binary (`previous` vs. dedicated `recovery` link):** `oracle-fable` proposed reusing `goose-link previous`; ChatGPT proposed a 3rd GC-rooted `recovery` link. **Call: ChatGPT (`recovery` link).** `goose-link rollback` swaps the broken build into `previous` (`pkgs/goose-link/test.sh:95`), so `previous` is the broken binary right after an M3 rollback.
2. **Break-glass network route (direct Vertex vs. local proxy):** `oracle-fable` argued for direct Vertex via ADC unconditionally; ChatGPT suggested local proxy with a direct-Vertex escape mode. **Call: `oracle-fable` (direct Vertex via ADC only).** It covers M5 by construction and avoids proxy-compatibility drift. Trade-off: break-glass traffic bypasses `aigateway`'s cost ledger and `cfp`'s daily Vertex spend cap (acceptable for rare manual recovery; watch GCP billing alerts if used heavily).
3. **Anti-rot probe cadence:** `oracle-fable` proposed weekly; ChatGPT proposed monthly + quarterly drill. **Call: weekly automated probe making one read-only tool call** (pennies/month, catches credential + model-gate + tool-use rot), plus one manual drill before stopping the pool.

---

## Staged Retirement Plan (Deletion Order)

1. **Build & verify replacements first (0.5–1d):**
   - Add GC-rooted `/var/lib/goose/recovery` symlink + `goose-breakglass` wrapper (private `GOOSE_PATH_ROOT`, direct Vertex via ADC, `--bin` override).
   - Verify `claude-code` (`2.1.223` or `nixpkgs-unstable`) on direct Vertex with `claude-opus-5-5` + tool use; wrap as `claude-breakglass` (`CLAUDE_CODE_USE_VERTEX=1`, `DISABLE_AUTOUPDATER=1`, `ANTHROPIC_VERTEX_PROJECT_ID` read from `GOOGLE_CLOUD_PROJECT` secret, `@~/.agents/AGENTS.md`).
   - Deploy both wrappers on `cloudbox`, `devbox`, and Mac; add a weekly alert-only probe per wrapper that executes one read-only tool call.
   - Drill once in a quiet window (or with `cfp` pointed at a dead port so live Goose turns aren't killed) with `goose-serve` stopped or bypassed.
2. **Rewrite the charter exception (0.5d):**
   - Update `stallwatch/coordinator.py` (`_LAUNCH_BLOCK_GOOSE`) to detached `systemd-run` unit or hand off to Jonathan.
   - Close or document the `honkd`-restart gap in `turn_cut_notice.py:31` (currently only `goose-serve` restarts are resumed).
3. **Decouple shared artifacts & port `swarm_launch` (1–2d):**
   - Generate a standalone `mcp-catalog.json` for `honkd` and the `enabling-mcp-servers` skill (stop reading `~/.config/opencode/opencode.json`).
   - Port the receiving side of `swarm_launch` in `pigeon` to Goose (`launch-capability.ts` currently requires `opencodeClient` — real feature work, not mere config decoupling).
   - Leave the `x-opencode-session` HTTP header name alone (harmless, avoids proxy churn).
4. **Remove rollback levers (after soak window):**
   - Drop `"opencode"` from `stall-watch` `WORKER_HARNESSES`, `lgtm` `reviewBackend`/`gather`, and `pigeon` `--backend opencode`.
5. **Stop runtime, keep code for 1–2 weeks:**
   - Stop `opencode-serve@4096..4099`, `opencode-frontdoor`, `opencode-lockprobe`, `opencode-llm-audit`, all 5 OpenCode timers, `reset-workspace` pool restart, and `devbox`/macOS units. Frees ~2.5 GB RAM immediately; reversible with `systemctl start`.
6. **Archive DB & repoint/delete readers:**
   - Move `opencode.db` to a read-only archive path, drop the `OPENCODE_DB` session env var, and repoint or remove readers (`oc-search`, `oc-cost`, `oc-tags`, `worker-scorecard`, `session-owns`, `lgtm/shepherdRun.ts`, `stallwatch/config.py`, `disk-cleanup`, nvim session switcher).
7. **Delete code (~3d+, parallelisable across repos):**
   - `workstation`: `pkgs/opencode-*` (keep `opencode-drift-alert`), `pkgs/oc-throwaway-serve`, `assets/opencode/plugins/` (check non-OpenCode readers like `oc-session-list-goose.ts` first), `opencode-config.nix` (minus extracted MCP catalog), front-door opacity guard, OpenCode-only skills/agents, `update-opencode-patched.yml`.
   - `pigeon`: `packages/opencode-plugin`, `opencode-client.ts`, `opencode-direct/`, serve-pool routing.
   - Archive `opencode-patched`.

---

## Decisions for Jonathan

0. **Premise check — interactive TUI usage:** Are you still using the OpenCode TUI / nvim session tooling day-to-day for ordinary sessions (we saw a few recent ad-hoc sessions in `opencode.db`)? If so, OpenCode is a second primary rather than a backup, and the retirement steps (4–7) depend on settling that first.
1. **Keep a diverse CLI at all (Option F vs. Option B alone)?** Risk-appetite call: Option F adds one nixpkgs package + wrapper to cover a Goose-fork-wide bug.
2. **Confirm `claude-code` on direct Vertex via ADC** (proprietary/unfree nixpkgs package; bypasses `aigateway`'s cost ledger and `cfp`'s daily Vertex spend cap) — or prefer stock OpenCode v2 / Codex?
3. **Soak window before removing rollback levers (Step 4):** Goose has been the worker default since 2026-11-24; recommend ~2 weeks with no rollback invoked before pulling the levers.
4. **Charter-exception workflow:** Is "no agent supervises a `goose-serve`/`honkd` restart live (detached unit or hand to Jonathan)" acceptable for `stall-watch` programs?
5. **18 GB `opencode.db` fate:** Read-only archive, export, or delete?
