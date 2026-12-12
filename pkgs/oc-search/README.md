# oc-search

Search Goose session history for a substring, and get back the sessions
that contain it.

```
$ oc-search FbmEmployeeCutoffRepublishService
id                              title                                     directory                                      last_match           matches
------------------------------  ----------------------------------------  ---------------------------------------------  -------------------  -------
goose:20261101_1                Implement Task 1: republish service       /home/dev/projects/mono/.worktrees/fbm-employ  2026-11-01 10:25:14  30
goose:20261028_3                Code review Task 1                        /home/dev/projects/mono/.worktrees/fbm-employ  2026-10-28 10:20:53  8
...
```

## Usage

    oc-search DATA-4297                     # tool parts only (default)
    oc-search --types tool,text 'auth'      # widen the scope
    oc-search --all rules_oci               # every part type
    oc-search -- --some-dashy-string        # `--` protects a dashy query
    oc-search --json --limit 10 mono        # machine-readable
    oc-search --db ~/path/sessions.db       # explicit goose db

Semantics are **byte-exact, case-sensitive substring match** (`instr()`) over
each content item in Goose's `messages.content_json`.

## Goose transcripts

`oc-search` searches Goose session transcripts
(`~/.local/share/goose/sessions/sessions.db`, table `messages`) and returns
matching sessions with `goose:<id>` identifiers, ordered by
`(last_match DESC, id DESC)`.

### Matching semantics and `--types` mapping

One match = one content item in `messages.content_json`, matched via
byte-exact case-sensitive substring (`instr`). For tools, a goose call is two
items (`toolRequest` + `toolResponse`), so a needle in both counts 2.

Injected per-turn context messages (`metadata_json` with `turnContext: 1`) are
excluded, mirroring goose's own chat search.

`--types` maps part types to goose item types:

| `--types` value | goose item types |
|---|---|
| `tool` | `toolRequest`, `toolResponse` |
| `text` | `text` |
| `reasoning` | `thinking`, `redactedThinking` |
| anything else (`patch`, `step-start`, `file`, ...) | none |

`--all` matches every item type. Unmapped types yield no hits.

### Hidden sessions

Sessions with `session_type = 'hidden'` are excluded: they are goose-internal
and short-lived (stall-watch "transcript input" runs, recipe retries, tests)
and goose hides them itself. Note that `acp` sessions, including stall-watch
per-program coordinators (working_dir under
`~/.local/state/stall-watch/coord-sessions`), ARE included and can quote other
sessions' transcripts, so they may rank high with many matches.

### Deprecation of opencode.db and sidecar indexing

Prior versions of `oc-search` built a multi-gigabyte sidecar trigram index
against `opencode.db`. With OpenCode retired and `opencode.db` removed,
transcripts are searched directly in Goose `sessions.db` where a warm scan is
fast (~0.25s). `--index` and `--index-info` are safe no-ops kept for backward
compatibility.

## Tests

    python3 pkgs/oc-search/test_oc_search.py

Run in CI as `checks.oc-search` in `flake.nix` (a `checks.*` entry, not a
`checkPhase`).
