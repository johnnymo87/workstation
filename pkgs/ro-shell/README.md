# ro-shell

A stdio MCP server providing a single `shell` tool for goose's read-only
subagent roles (reviewers, oracle) in place of developer's shell.

Commands run in `bash` with a git shim (`ro-git`) installed first on PATH,
ensuring git operations are limited to read-only subcommands (e.g. `status`,
`diff`, `log`, `show`, `blame`, `grep`, `rev-parse`, `ls-files`, `archive`,
`merge-tree`, `ls-remote`, `fetch --dry-run`, and listing forms of `branch`,
`tag`, `worktree`, `stash`). Any mutating git invocation, absolute path to git,
PATH override, or `command -p` is refused.

## A refusal stops the whole command

The first refused git call kills the whole command: `ro-shell` returns exit code
3 and says which call it was. Refusing only that call would let bash carry on
without it, which can be worse than either allowing or refusing everything.
Examples from when `archive` and `merge-tree` were refused:

```bash
git archive X | tar -x -C "$d" && cd "$d"; cp a b   # cd is skipped, cp runs in the checkout
git merge-tree A B >/dev/null && echo clean || echo CONFLICT   # always prints CONFLICT
```

How: the shim freezes the command's bash and all its descendants (found by parent
process id, so `timeout`, `setsid -w` and `set -m` don't hide any), then kills
them.

What it costs:

- Steps before the refusal have already run, and nothing is rolled back. EXIT
  traps don't run, and jobs running alongside are killed.
- A refusal inside a test suite or build tool ends that run too.
- A program that calls git with a cleaned environment (no `RO_SHELL_*`
  variables) is refused that one call only. So is a job that detached itself
  (`setsid ... &`) and is refused after the process that started it has exited.

## Allowed commands that are not strictly read-only

`fetch --dry-run` and `merge-tree --write-tree` add objects to the repo's object
store. They change no branch, index, `FETCH_HEAD` or working file, and git
removes unused objects later, so they are allowed. Plain `fetch` is refused: it
moves `origin/*` under other sessions. `ls-remote` shows where a remote's
branches are, and a clone in `$TMPDIR` can fetch freely.

`-c` is allowed only for exact keys that can't name a program (`SAFE_CONFIG` in
`ro_git.py`), and `--git-dir` only with reading subcommands. A repo's own config
can still run programs (`core.fsmonitor`, textconv), as with `-C` or `cd`.

## Scope

An accident guard (parity with opencode's permission denylist), not an
OS sandbox.
