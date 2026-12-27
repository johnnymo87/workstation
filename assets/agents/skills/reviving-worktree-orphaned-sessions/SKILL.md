---
name: reviving-worktree-orphaned-sessions
description: 'Diagnoses and revives a goose session whose working directory was deleted. Use when a session stops answering swarm messages or shepherd wakes, when lgtm-shepherd logs "(human: worktree-gone)" or "dir_exists=no" for a PR, when pigeon logs "TargetUnavailableError ... working directory missing", or when shell calls fail with ENOENT. Also use before deleting or pruning any worktree that a live session may be sitting in.'
---

# Reviving Worktree-Orphaned Sessions

When a goose session's git worktree directory (`working_dir`) is deleted out from under it:
- Shell tool calls fail with ENOENT while the directory is absent.
- In-memory swarm tools still respond, but automated incoming routes fail:
  - Pigeon's swarm arbiter refuses delivery with `TargetUnavailableError: working directory missing`.
  - `lgtm-shepherd` logs `dir_exists=no` and diverts PR alerts to the human (`human: worktree-gone`).
- Opening the session in `honk chat` may fail after a restart if the working directory cannot be loaded.

The fix is `oc-revive`, which recreates the worktree at the original path on the branch the session held. Goose-serve and honkd cache nothing per path, so the next turn immediately succeeds once the directory exists.

## Workflow

```
- [ ] 1. Confirm the directory is missing (Diagnosis)
- [ ] 2. Revive the worktree with oc-revive
- [ ] 3. Probe the revived session
- [ ] 4. Brief the session on messages and PR signals missed during the outage
```

## Diagnosis

`sqlite3` is not on PATH; use `nix run nixpkgs#sqlite --`.

```bash
S="<session-id>"   # native goose ID or gse_...
DB=~/.local/share/goose/sessions/sessions.db

# Find the working directory recorded for the session
D=$(nix run nixpkgs#sqlite -- "$DB" "select working_dir from sessions where id='$S' or id=(select session_id from goose_sessions where id='$S');")
echo "$D"
[ -n "$D" ] && ls -ld "$D"

# Check automated routes refusing it
journalctl --namespace=pigeon --since -1d --no-pager | grep "$S" | grep -E "working directory missing|max attempts" | tail -5
journalctl -u lgtm-shepherd.service --since -1d --no-pager | grep "$S" | grep "dir_exists=no" | tail -5
```

Pigeon logs to its own journal namespace; plain `journalctl -u pigeon-daemon` does not show routing events.

## Revival with `oc-revive`

Run the one-step interactive revival:

```bash
oc-revive "goose:$S"
```

This plans the revival, shows the candidate branch and target path, and prompts to recreate the worktree.

For scripted/non-interactive use, plan first and then pass the required plan values to `apply`:

```bash
# 1. Output the plan as JSON:
oc-revive plan "goose:$S"

# 2. Apply with the exact planned parameters:
oc-revive apply "goose:$S" \
  --branch "<branch>" \
  --path "<path>" \
  --expect-tip "<tip-sha>" \
  --expect-old-dir "<old-dir>"
```

`oc-revive` recreates the worktree at the exact path the session was using, off its original branch.

### Gotchas

- **Plain directory recreated by agent:** If a dead goose session ran a `write` tool call after the worktree was deleted, parent directory creation may have recreated `<dir>` as a plain non-git directory (no `.git` file). In that case `oc-revive` reports `directory_exists`.
  Check: `ls -la "$D"` (missing `.git`). Move the plain directory aside to `/tmp/` and rerun `oc-revive`.
- **No notice is sent to the agent automatically.** Tell the session via `swarm_send` that its worktree was recreated and remind it that any uncommitted work in that worktree was lost.

## Verifying Recovery

1. Probe with one swarm message asking for `pwd` and `git log --oneline -1`.
2. A successful reply confirms the directory is back and pigeon delivery works.
3. The next shepherd sweep (every 4–6 min) should log `dir_exists=yes would_route=yes` for its PRs.

## Messages Missed During the Outage

- **Swarm sends** fail permanently after 10 attempts (about 6.5 minutes). Pigeon notifies the sender with `delivery.failed`. The revived session lacks the message content; check pigeon logs and brief the session:
  ```bash
  journalctl --namespace=pigeon --since -1d --no-pager | grep "$S" | grep -E "failed \(max attempts\)|expired"
  ```
- **Scheduled wakes** (`swarm_schedule`) retry every 30s until they expire. They may burst in after revival.
- **Shepherd alerts** diverted to the human (`human: worktree-gone`) are not automatically resent to the session; relay relevant CI or review status to the session.

## What Survives

Committed work is safe in the git branch ref. **Uncommitted and untracked files are gone.** Instruct the revived session to inspect `git status` and `git log -1` to understand what state it is resuming from.

## Who Deletes Worktrees

| Deleter | How to check | Note |
|---|---|---|
| **The session itself** | Inspect session transcripts / beads | It finished a PR and removed the tree it was sitting in (violating the AGENTS.md override for `finishing-a-development-branch`). |
| **`disk-cleanup.service`** (cloudbox only) | `journalctl --user -u disk-cleanup \| grep -i worktree` | Nightly. Walks `<repo>/.worktrees/*/` and removes merged worktrees older than 3 days that had no goose session activity in the last 7 days. |
| **`em-worktree-sweep.service`** (devbox only) | `journalctl --user -u em-worktree-sweep` | Nightly, `~/projects/eternal-machinery` only. Removes clean worktrees whose PR merged, idle 2 days, with no goose session living in them (7 days) or naming them in its own messages (3 days). The local branch stays. |
| **`work --prune-merged`** | Nightly or manual run | Checks for branch merge state and active goose sessions. |

## Prevention

Never run `git worktree remove` on the tree your session is sitting in, even after a PR is merged. An open or newly merged PR may still receive review feedback, CI wakes, or rollout tracking.

Before manually pruning `.worktrees/`, check `sessions.db` to ensure no live session is working there:
```bash
nix run nixpkgs#sqlite -- ~/.local/share/goose/sessions/sessions.db \
  "select id, name, working_dir from sessions where working_dir like '%<slug>%';"
```

## Related

- `swarm-messaging`: sending messages to peer sessions and recovering lost mail.
- `shepherding-pull-requests`: how shepherd wakes route to owning sessions.
