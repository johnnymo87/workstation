# oc-revive

Revive Goose sessions whose git worktree directory was deleted.

## Problem

A session whose git worktree was deleted cannot run turns because the working directory no longer exists on disk.
Goose sessions (`goose:<id>`) are revived by recreating the worktree **at the session's original path**:
- Neither goose nor honkd caches failed path lookups (opencode's `LayerMap` memo does not exist here; measured 2026-11-04). Recreating the worktree in place makes the next turn succeed immediately.
- Recreation also revives every other goose session whose directory is that path, and none of those agents is told.
- No notice is sent to the agent (goose has no `noReply` prompt, so tell the agent yourself; `apply` prints a paste-able summary line).
- No busy check (recreating the directory under a running turn is safe) and no resume subcommand (if `apply` created the directory, the session works).
- OpenCode is retired; `oc-revive` now exclusively revives Goose sessions.

## Usage

```bash
# Plan revival (JSON output)
oc-revive plan goose:<id> [--goose-db <path>]

# Interactive revival (prompts y/N, default No)
oc-revive goose:<id> [--goose-db <path>]

# Machine apply interface (called by interactive mode and nvim)
oc-revive apply goose:<id> --branch <branch> --path <dead_dir> --action recreate --expect-tip <sha> --expect-old-dir <dead_dir> [--goose-db <path>]
```

## Failing post-checkout hooks

`git worktree add` returns a failing post-checkout hook's exit status even though the worktree
was created. Overcommit, for example, exits 127 when `ruby` is not on PATH outside the repo's dev
shell. `apply` then checks `git worktree list`. If the new path is on the requested branch at
`--expect-tip`, unlocked, and git exited with a positive status (not a signal), it prints a
warning with the hook's output and continues. Otherwise it removes the worktree it just created and
stops before recording or moving anything.
