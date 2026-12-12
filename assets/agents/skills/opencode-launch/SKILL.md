---
name: opencode-launch
description: Launches headless goose sessions with honk launch, and explains granting MCP servers to running sessions. Formerly opencode-launch. Use when you need to start a new goose session in the background to work on a task in parallel, when spawning work on a specific directory or worktree, or when managing session MCP servers.
allowed-tools: [Bash, Read]
---

# Launching Headless Goose Sessions (`honk launch`)

Start a new headless goose session from the CLI with `honk launch`. (This replaces the retired `opencode-launch`.)

## Quick Start

```bash
# Launch in a specific directory
honk launch ~/projects/pigeon "fix the failing test in src/auth.ts"

# Launch in a git worktree (created with `work <slug>`)
work bugfix-123
honk launch ~/projects/workstation/.worktrees/bugfix-123 "implement the fix"

# Launch without auto-attaching a tmux/nvim tab
honk launch --no-attach ~/projects/pigeon "run the build and fix any type errors"

# Launch with an explicit tag and model
honk launch --tag billing --model claude-opus-5-5 ~/projects/monorepo "audit invoices"
```

## What `honk launch` Does

1. Connects to `honkd` (by default `http://127.0.0.1:4280/acp`) and creates a goose session with swarm tools enabled.
2. Sets session options: initial model (`--model`), thinking effort (`--effort`), and optional title (`--title`).
3. Tags the session in `session-tags` as `goose:<id>` for cost reporting (or inherits the caller's tag if omitted).
4. Registers the session with the `pigeon` daemon (`http://127.0.0.1:4731`), creating a pigeon chat channel and setting `honkd` as its push endpoint so `swarm_send` reaches it.
5. Sends the prompt and exits immediately while the turn runs in the background.
6. Auto-attaches (unless opted out): spawns `oc-auto-attach` in the background to open the new session in a new tab running `honk chat <id>`.

### Output Format

On success, `honk launch` prints exactly one line to stdout:
```
native=<goose id> gse=<pigeon id or -> tag=<tag or -> prompt=<ok|no|unknown>
```
Everything else goes to stderr.

### Exit Codes

- `0`: launched: tagged as requested, registered with pigeon, prompt sent and turn started.
- `1`: no session was created (bad input, pigeon unreachable, tag undecidable, honkd unreachable).
- `2`: usage error.
- `3`: session exists but a step failed (swarm tools, title, explicit model, tag, pigeon registration, or prompt refused).
- `4`: prompt was sent and not seen to start (`prompt=unknown`); the turn may be running. Do not relaunch the same task.

## CLI Options

```
Usage: honk launch [OPTIONS] <DIR> <PROMPT>
```

- `<DIR>`: Working directory for the session.
- `<PROMPT>`: Initial prompt for the session. Pass `-` to read the prompt from stdin (useful for multi-line prompts or piping). Use `--` before `<DIR>` if the prompt text might start with `-`.
- `--tag <TAG>`: Tag the session in `session-tags` (`goose:<id>`). Pass `auto` to opt out of tag inheritance and use directory fallback. Default: inherit the launching session's tag.
- `--title <TITLE>`: Set session title before the first prompt (also names the pigeon chat channel).
- `--model <MODEL>`: Initial model for the session. When omitted, uses the default model hook (`~/.config/honk/default-model-cmd`) or server default.
- `--effort <EFFORT>`: Thinking effort (`off`, `low`, `medium`, `high`, `max`). Defaults to server setting.
- `--no-attach`: Do not auto-attach (do not open a tab running `honk chat`). You can also set `HONK_LAUNCH_NO_ATTACH=1`.
- `--tmux-session <NAME>`: Target tmux session for auto-attach (default: current nvim tmux session).
- `--url <URL>`: honkd WebSocket or HTTP endpoint (default `http://127.0.0.1:4280/acp`, env `HONK_URL`).
- `--secret <SECRET>`: honkd secret auth token (env `HONK_SECRET`).
- `--pigeon-url <URL>`: pigeon daemon endpoint (default `http://127.0.0.1:4731`, env `HONK_PIGEON_URL`).
- `--pigeon-token-file <PATH>`: token file for pigeon daemon auth.

## Model Selection (`--model`)

Pass `--model <model>` to set the model explicitly.

When `--model` is omitted, `honk launch` runs the default model hook executable if configured (via `$HONK_DEFAULT_MODEL_CMD` or `~/.config/honk/default-model-cmd`), passing `--tag <tag>` to it. The first stdout line is used as the model. If the hook fails or is not configured, the default model configured in `goose-serve` is used.

## Isolated Worktrees

For writable work (editing code, fixing bugs, swarm workers), never launch directly in a repository's primary trunk root. Instead, create a worktree first with `work <slug>` and pass the worktree directory:

```bash
# 1. Create worktree off trunk
work fix-auth-cache

# 2. Launch goose in that worktree
honk launch ~/projects/workstation/.worktrees/fix-auth-cache "fix the auth cache invalidation"
```

Worktrees created this way are protected during active sessions and cleaned up after branch merge via `work --prune-merged` (which checks both branch merge state and recent goose session activity).

## Tagging and Inheritance (`--tag`)

`--tag <tag>` records what the session was launched to do so `session-tags` (`session-tags top`, `session-tags report`) can attribute costs to that program of work.

- **Tag inheritance**: When launched from an agent session that has an explicit session tag, `honk launch` inherits that tag automatically if `--tag` is not passed.
- **Explicit override**: Passing `--tag <tag>` overrides inheritance.
- **Opting out**: Passing `--tag auto` disables inheritance and lets the session use its directory fallback tag.
- Tags must begin with an alphanumeric character and contain only `[A-Za-z0-9._:/-]`.

To check or update a tag after launch:
```bash
session-tags which goose:<session-id>
session-tags set <tag> goose:<session-id>
```

## Enabling MCP Tools for Goose Sessions

In goose, MCP servers are **off by default** and enabled per session.

Sessions launched with `honk launch` automatically have swarm tools enabled (`swarm__*`).
To turn on an MCP server (such as `slack-ro`, `slack`, `atlassian`, `pagerduty`, `rollbar`, `figma`):

### 1. Mid-turn in an agent session (self-grant)
Goose sessions held by honkd have swarm MCP management tools:
- `swarm__mcp_list`: list available MCP servers and their status.
- `swarm__mcp_enable`: enable one or more servers, e.g. `swarm__mcp_enable {names: ["slack-ro"]}`. Write-capable servers (marked `!` in `mcp_list`) require a trailing `!` and a reason, e.g. `names: ["slack!"]`, `reason: "Post status update"`.
- `swarm__mcp_disable`: disable servers when no longer needed.

See the `enabling-mcp-servers` skill for full details and safety disciplines.

### 2. Interactively in `honk chat`
If attached to the session via `honk chat`, use `/mcp`:
```
/mcp list
/mcp enable slack-ro
/mcp enable slack!
/mcp disable slack-ro
```

## Inspecting and Managing Sessions

### Attaching to Chat
To interact with a running or completed session:
```bash
honk chat <session-id>
```

### Tailing Logs
To follow a session's transcript in real time:
```bash
honk tail <session-id>
```

### Listing Sessions
```bash
honk list
honk list --since 24h
honk list --json
```

### Killing a Session
Use pigeon in Slack: `/kill <session-id>` in any channel.

## Troubleshooting

- **honkd unreachable (`exit 1`)**: Check if `honkd` is running:
  `systemctl --user status honkd` (or `systemctl status honkd`).
- **Pigeon unreachable**: Check pigeon daemon status:
  `systemctl status pigeon-daemon` (or user unit on devbox).
- **Auto-attach did not open a tab**: Check `/tmp/oc-auto-attach.log` for logs. Ensure `nvims` is running in tmux if targeting an nvim session.
