# worker-scorecard

Per-worker cost and PR outcome for one program's worker sessions, on both
harnesses (opencode and goose), with a per-arm headline of **total $ / merged
PR**. Built for the goose rollout's stage-1 measurement (bead
`workstation-6w7i.4`, epic `workstation-6w7i`).

    worker-scorecard goose                    # root sessions created in the last 30 days
    worker-scorecard goose --since 2026-11-18 --until 2026-12-02
    worker-scorecard goose --json
    worker-scorecard goose --include ses_... --exclude goose:20261117_4

Read-only everywhere: goose's sessions.db, stall-watch's state.db, and
agent-wait's waits.db are opened `mode=ro`, the gateway ledger is SELECTed
through psql, and GitHub is queried with `gh api graphql`.

## Headline

Per arm: total $ of every worker in the arm (abandoned ones included) divided by
the arm's merged PRs. Not a per-worker median: a median drops the cost of
workers that never merged and rewards splitting work into more PRs.

## Which sessions are workers

The candidates are `session-tags sessions <tag>` (root ids, both harnesses;
goose ids print as `goose:YYYYMMDD_N`) whose root was **created** in the window.
A candidate is a worker when its first user message (the brief) either

- says it was `sent by the <tag> program's stall-watch coordinator` (every
  coordinator brief so far opens that way), or
- carries an arm line (below),

or, for a root created on or after 2026-11-24 00:00 ET, when the tag's own
stall-watch coordinator (a goose session in `coord-sessions/<tag>-<ms>`) has
the launch in its **tool output** within 10 minutes of the root's creation
(a renamed program's coordinator keeps its old folder, so `program.coord_session`
in stall-watch's `state.db` counts too; `--sw-state`): `native=<id> ` from `honk launch`, or
`Session launched: <id>` / `Tagged session '<id>'` / `--session <id>` from
opencode-launch. eng-agent-platform #502 retired the coin flip on 11-24, so
briefs no longer carry an arm line, and their wording varies by coordinator;
text alone cannot tell a coordinator's worker from a worker's sub-worker that
copies its brief (`Model:` line included). Text the coordinator wrote itself
does not count, and neither does a launch by another program's coordinator.
The date gate keeps the stage-1 A/B numbers as they were. If no coordinator
is found for the tag, a warning says so. Residual risk: an id a coordinator's
tool output shows within those 10 minutes for some other reason (a launcher's
log read right away) would count.

Everything else (a session Jonathan started by hand, a benchmark, a worker's
own sub-worker) is listed under "Excluded" with the reason, its $ and its PR
count, so what was left out stays visible. A bare mention of
"stall-watch coordinators" does not count: sub-worker briefs mention them.
`--include` / `--exclude` override per id.

## Arm

From the brief: `Stage-1 arm: goose` or `Stage-1 arm: opencode`, which
stall-watch's `worker_harness = "ab"` mode writes (6w7i.1). The parser accepts
`arm: <goose|opencode>` anywhere, case-insensitively. A brief without one is in
arm `<harness>-baseline`. A marker that disagrees with the store the session
actually lives in is shown as `(MISMATCH)`.

## Cost basis

Over the whole session tree: the root and every descendant (opencode
`session.parent_id`, goose `sessions.parent_session_id`).

- **Claude**: every call priced from the harness's own tokens at the gateway
  ledger's Opus card: in 4, out 20 (reasoning at out), cache read 0.2, 5-minute
  cache write 5 $/M. Never from the gateway ledger, because cfp's Max overflow
  leaves no ledger row and the ledger alone silently drops Claude calls.
  opencode: `message.data.tokens` (input is already uncached). goose:
  `usage_ledger`, where `input_tokens` includes cache read and write, so uncached
  is `input - cache_read - cache_write`; a goose session whose
  `model_config_json.request_params.cache_ttl` is `1h` has its cache writes
  priced at the gateway's 1-hour rate, 8 $/M (opencode writes only 5-minute
  entries: the gateway has no 1-hour writes from it). Rows without a model
  (`carried_forward`) are skipped with a warning. Non-Opus Claude models are
  priced at the same card and listed in the warnings.
- **Gemini**: `gateway_request_log` rows whose `client_session_id` is in the
  tree, at their recorded dollars. The gateway has recorded session ids only
  since 2026-11-16 23:55Z, so a session's calls from before its first ledger row
  are priced from the harness's tokens at the gateway's own gemini-3.8-flash card
  (0.75 / 3.75 / 0.075 $/M); the worker table shows `(ledger calls / card
  calls)`. On 2026-11-17 the card and the ledger agreed within 1% on four
  subagent sessions. A ledger row is used only inside its session's own
  lifetime (first message - 5 s to last message + 60 s): goose ids
  (`YYYYMMDD_N`) are a per-store counter, and test goose stores send the same
  ids to the same gateway. A model with no price on either side (gemini-4-carbon has
  NULL dollars in the ledger) counts as $0 and is listed in the warnings.
- If psql fails, every Gemini call is priced from the card and the report says
  so.

Wall time is the first to the last message anywhere in the tree. A worker that
was reassigned to new work keeps one root, so its wall time and cost include all
of it.

## PRs and outcomes

PR discovery reads the wait registry's owner records
(`~/.local/state/agent-wait/waits.db`, `--waits-db`, written by
`agent-wait add --pr <owner>/<repo>#<n> --watch`). For each PR (deduplicated
case-insensitively on `object`, so a PR is counted at most once), winning owner
precedence is:

1. open `kind = 'owner'` session records;
2. 90-day age-expired records (`status = 'closed'`, `close_reason = 'expired'`);
3. `status = 'cancelled'` records only when `closed_at >= mergedAt` (preserving
   post-merge `--watch` housekeeping while excluding mistaken or pre-merge
   cancellations).

Superseded records (`close_reason = 'superseded'`) are ignored so handed-off
PRs credit only the final owner.

**Coverage limits:** only PRs registered with `agent-wait --watch` appear in
`waits.db` (the transcript-scan fallback and `attribution-cache.json` were
retired in `eng-agent-platform-0q1b.87`). The registry's earliest owner record
is `2026-11-15` and consistent registration began around `2026-12-09`; windows
starting before `2026-12-09` emit a warning, and any counted worker with spend
and zero owned PRs is listed in the warnings so unregistered PRs cannot
silently inflate `$/merged PR`. Closed owner records are also garbage-collected
by `agent-wait` 90 days after closing (`OWNER_KEEP_DAYS` + `CLOSED_KEEP_DAYS`).

Per PR, from GitHub:

- state: merged / closed / open;
- reverted within 7 days: a PR in the same repo, created within 7 days of the
  merge, whose title contains "revert" and either quotes the title or names
  `repo#N` / `/pull/N` in the body;
- CI-red rounds: PR commits whose check rollup is FAILURE or ERROR. A red run
  that was re-run green on the same commit is not counted;
- review-fix rounds: commits dated after the first review by anyone other than
  the PR's author.

## Step-ins

- **J msgs**: the root session's user messages that are not the brief, not
  synthetic (hook output), not a `<swarm_message>`, and not the agent-written
  resume prompt that follows a compaction. In goose: `turnContext` rows are
  hooks, a `userVisible: false` row is the compaction summary (the resume
  steer after it is skipped), tool responses (stored as role user) are
  ignored, and `agentVisible` is not used, because compaction flips every
  earlier message, the brief included, to `agentVisible: false`. Mid-turn
  steers Jonathan types count.
- **sw msgs**: swarm messages from stall-watch: `from="stall-watch"` (how it
  reaches opencode workers), or a payload opening "From stall-watch's
  coordinator" / "stall-watch here" (it reaches goose workers from the
  coordinator's own `gse_` id).

## Tests

    python3 pkgs/worker-scorecard/test_worker_scorecard.py

Wired into `nix flake check` as `checks.worker-scorecard-tests`, with the test
count pinned.
