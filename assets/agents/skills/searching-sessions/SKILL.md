---
name: searching-sessions
description: Searches goose session transcripts with oc-search and resumes a found session. Use when searching past session history for PRs, Jira tickets, commands, or any text across past sessions.
---

# Searching Sessions

Search goose session transcripts with `oc-search` (the name is historical; it
searched opencode's database until opencode was retired). Run
`oc-search --help` for all options.

## Quick Start

```bash
# Which session created a Jira ticket?
oc-search PROJ-1234

# Which session opened a PR?
oc-search 'gh pr create'

# Search conversation text too, not just tool calls
oc-search --types tool,text 'authentication'

# Search everything
oc-search --all 'rules_oci'
```

## Resuming a Found Session

The output's first column is the session id (e.g. `20261211_42`, or a `gse_`
id). To message a live session, use `swarm_send` (see `swarm-messaging`). To
resume one interactively from its directory:

```bash
cd <directory-from-output>
goose session --resume --session-id <id-from-output>
```

## Calling it from a script

- Substring semantics are byte-exact and case-sensitive.
- No matches: empty stdout, exit **0**, a note on stderr.
- Gave up: exit **2**, reason on stderr. When stdout is not a TTY oc-search
  enforces its own 25s deadline (`--timeout` to change) so a caller gets a
  diagnosable error rather than having to SIGTERM it.
- `--json` for structured output; `--` before a query that starts with `-`.

## How It Works

Queries goose's SQLite DB at `~/.local/share/goose/sessions/sessions.db`
read-only and scans it directly (no sidecar index; `--index` and
`--index-info` are accepted but deprecated).

Default scope is `tool` content (tool requests and responses, e.g. gh/kubectl
commands and outputs). `--types` maps onto goose message content types:

| `--types` value | goose content types |
|-----------------|---------------------|
| tool (default) | toolRequest, toolResponse |
| text | text |
| reasoning | thinking, redactedThinking |

`--all` searches every type. Source: `pkgs/oc-search/oc_search.py`.
