---
name: resetting-workspace
description: Use when the user wants a fresh start on cloudbox — to kill all nvims, tear down lgtm, prune worktrees, restart goose-serve, or understand the nightly reset.
---

# Resetting the Workspace

`reset-workspace` is a single command that fully resets the cloudbox dev environment.

## What survives a reset

Nothing on screen. `reset-workspace` tears down every nvim and bounces
`goose-serve.service`; no TUI is captured, no tab is reopened, and nothing is
recommended to you afterwards. You wake up to a clean `main` tmux session.

Your **sessions** survive — goose and honkd persist session transcripts in their
databases. Reopen one by hand with `honk chat <sid>` or `oc-auto-attach <sid>`.

> **Removed 2026-08-10.** Earlier revisions captured the live TUIs into
> `/tmp/reset-workspace-last-manifest.txt` and spawned a "morning agent" in
> `~/morning` that Telegrammed you a numbered list and reopened whatever you
> picked. That whole restore/recommend flow is gone: the manifest is no longer
> written, the morning agent is no longer launched, and `~/morning` is no longer
> created.

## What it does (in order)

1. Confirms with the user (skip with `--yes`).
2. Exits every `nvim` owned by `dev` **one at a time** (`kill -TERM`, wait,
   SIGKILL only a straggler). Not a `pkill -9`: killing a pane's client makes
   its `nvim --embed` server graceful-*write* its ShaDa, and a burst of those
   corrupted the history file. Serialized exits also *merge* history rather
   than clobbering it (workstation-zv0l).
3. Drains any late writers, then tears down the `lgtm` junk-drawer tmux session
   (`tmux kill-session -t '=lgtm'`) for memory hygiene. Reaps orphaned pane
   sockets (`/tmp/nvim-*.sock`).
4. Repairs a corrupt `main.shada` if one is found (quarantines corrupt file and
   promotes the latest valid temp), then reaps ShaDa temps.
5. Prunes merged launch worktrees under `~/projects/mono/.worktrees` via
   `work --prune-merged` (best-effort; a failure never fails the reset).
   Runs *before* the service restart so a restart failure can't skip it.
6. Restarts `goose-serve.service` (`:4080`, a system unit; passwordless sudo)
   and waits for `/status`, on cloudbox and devbox alike. Skipped when the host
   has no such unit or no passwordless sudo. A goose failure fails the reset with
   `phase=restart-goose` in `/tmp/reset-workspace-last-status.txt`. Any
   in-flight goose turn dies (goose has no cancel). `honkd` (cloudbox) is
   deliberately **not** restarted: it reconnects to a bounced goose on its own,
   and the reset waits up to 20s for its `re-initialized successfully` log line,
   warning (not failing) on a miss. Consequence: a honk upgrade or a rotated
   `pigeon_goose_acp_token` still needs a manual `systemctl --user restart honkd`.
7. Tells every session whose turn step 6 cut (workstation-dg6). Just before
   the restart, `turn-cut-notice` records in-flight turns (`honk list --json`
   sessions with `running: true`). Once goose-serve and honkd are back, each of
   those sessions gets a pigeon swarm message (`from=reset-workspace`,
   `kind=reset.turn_cut`) saying its turn was cut, to check side effects before
   redoing them, to re-ask a lost question, and to carry on. Snapshots are kept
   in `~/.local/state/reset-workspace/turn-cut-*.json`. Never fatal.
8. Reports ShaDa concurrency via the inotify watcher to ensure max concurrent
   writers across the reset was <= 1.

Concurrent runs are blocked by `flock /tmp/reset-workspace.lock`.

## When to use

- After landing changes to `nvims`, `oc-auto-attach`, or anything else that needs a fresh process to take effect.
- When goose-serve needs a fresh bounce for memory hygiene.
- When editor panes have accumulated past what you want to deal with and you want them all gone.

## Nightly autonomous run

`systemd.services.nightly-restart-background` invokes `reset-workspace --yes` at 3 AM EDT daily. It runs as user `dev` with `TMUX_TMPDIR=/tmp`.

**gamebox** resets at 10:00 UTC instead, and only when `gamebox-idle` exits 0 (no stream, game or CI job running).

To inspect:
```bash
systemctl list-timers nightly-restart-background
journalctl -u nightly-restart-background.service --since today
```

To trigger early (any time):
```bash
sudo systemctl start nightly-restart-background.service
```

## Caveats

- nvim is treated as disposable — no graceful quit, no `:wa`. By design (cloudbox nvim is purely a host for agent tabs).
- **Cgroup gotcha.** The script self-detaches into a `systemd-run --user --scope` transient unit at entry if needed so that cgroup-level kills do not terminate the reset script itself before subsequent steps run.
- **Your session's long-running child processes die, and that is intended, not a bug.** `tmux kill-session -t '=lgtm'` tears down that session's panes, and restarting `goose-serve.service` kills in-flight turns and any spawned children in its cgroup. A session mid-investigation genuinely loses in-flight work at 03:00; that is the cost of a workspace reset, not an incidental defect.

  **It kills local clients, not remote resources.** This distinction has already caused one misdiagnosis (2026-07-27): a session concluded the reset had killed its *prod pods* and broken its *kube context*. Neither was true. `reset-workspace` contains zero kube references; `find ~/.kube -newermt 02:55 ! -newermt 03:10` across the reset window returns empty; `~/.kube/config`'s mtime was four hours *before* the reset. The context had been repointed by **another session** — `~/.kube/config` is one mutable file shared by every session on the box (see `bd workstation-ev9n`) — and the "killed" pods were bare `kubectl run … sleep infinity` pods with no `ownerReferences`, which in fact *survive* resets indefinitely (`bd workstation-oc4g`). Before blaming the reset for remote state, check whether it could reach that state at all: it only ever kills local processes.

## Related

- Original design: `docs/plans/2026-04-24-reset-workspace-design.md`
- Companion skill: `.agents/skills/automated-updates/SKILL.md` (other timer-driven jobs).
