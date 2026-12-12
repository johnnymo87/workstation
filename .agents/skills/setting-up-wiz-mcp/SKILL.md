---
name: setting-up-wiz-mcp
description: Use when authenticating to Wiz's hosted MCP server (mcp.app.wiz.io) for the first time on a host, re-authenticating after a revoked or expired grant, checking what the Wiz MCP can and cannot do (read-only claims, OAuth scopes, tool list), or enabling it in goose/honkd.
---

# Setting Up Wiz MCP

## Overview

Wiz (cloud and code security) hosts an MCP server at `https://mcp.app.wiz.io/`.
Wiz advertises RFC 7591 dynamic client registration and PKCE (S256), so there
is no client id, no token in sops or Keychain. The user is expected to sign in
with their own Wiz login, so the grant sees what that user sees in the Wiz console.

Wiz is wired in `users/dev/mcp-catalog.nix` for goose / honkd:

```nix
    wiz = {
      type = "remote";
      url = "https://mcp.app.wiz.io/";
      enabled = false;
    };
```

Like all MCP servers, it is off by default and enabled per session. Remote
servers work in goose through honkd's `mcp-remote` bridge. Because `wiz` can
write or act and is not in `--mcp-no-confirm`, it is marked `!` in `mcp_list`:

- **Mid-turn in goose (cloudbox and devbox):** call `swarm__mcp_enable {names: ["wiz!"], reason: "<one sentence>"}`.
- **In honk chat:** the human types `/mcp enable wiz!` or launches with `honk chat --new --mcp wiz!`.

An OAuth server (notion, wiz) needs a one-time login on the host before it can
start: if enabling it fails after about 25 s with "Please authorize this client",
ask the human to run `mcp-remote https://mcp.app.wiz.io/` in a terminal there
(forwarding the callback port with `ssh -L` if on a headless host) and open the
URL it prints. See `assets/agents/skills/enabling-mcp-servers/SKILL.md`.

## The scope you get is not the scope you ask for

Wiz's protected-resource metadata advertises three scopes:

```
read:all  create:penetration_test_findings  offline_access
```

OpenCode (MCP SDK 1.27+, SEP-835) picks the requested scope in this order: the
`scope` in the server's `WWW-Authenticate` header, then the metadata's
`scopes_supported`, then the user's `oauth.scope` from config. Wiz's 401 carries
no `scope`, so the request is **all three**, and an `oauth.scope` in
`opencode.json` is silently ignored. Verified 2026-11-04 in the bundled code of
opencode-patched 1.18.18.5 (`n=e||t?.scopes_supported?.join(" ")||o.scope`).

So do not call the grant read-only on the strength of config. Two things
decide what it can do, and both are checked by `inspect-wiz-mcp.sh` (below):

1. **The tool list.** A tool that creates or changes anything in Wiz needs
   caution: enabling `wiz!` grants all tools exposed by the server to the
   session. Inspect what tools Wiz exposes before granting it to a session.
2. **The token's audience.** The tokens sit in
   `~/.local/share/opencode/mcp-auth.json` (or mcp-remote's token cache), which
   any agent with bash can read.
   If the token is accepted by Wiz's API as well as the MCP host, the write
   scope is reachable with curl whatever the tools are. The SDK sends an
   RFC 8707 `resource`, so the token is probably bound to the MCP host; confirm
   it from the `aud` claim.

## Auth on a headless host (cloudbox, devbox)

The callback is `http://127.0.0.1:19876/mcp/oauth/callback`, served by the
`opencode mcp auth` process for **5 minutes** (`CALLBACK_TIMEOUT_MS`). The
browser that consents is on the Mac, so forward the port first. The
`setting-up-notion-mcp` skill covers this in detail (mosh does not forward
ports; a "missing state parameter" log line is harmless).

1. On the Mac, in a fresh OpenSSH window (not mosh):

   ```bash
   ssh -L 19876:127.0.0.1:19876 <host>
   ```

2. In that window, on the host:

   ```bash
   opencode mcp auth wiz
   ```

   Open the printed `https://mcp.app.wiz.io/oauth2/authorize?...` URL in the
   Mac browser where you are signed in to Wiz, read the consent screen, and
   approve. The process should exit reporting saved tokens.

3. Close the forward.

**Before the home-manager switch lands** (PR not merged yet), the CLI still
sees the entry from a project-level config. Run step 2 from a scratch
directory:

```bash
d=$(mktemp -d) && cd "$d"
printf '%s\n' '{"mcp":{"wiz":{"type":"remote","url":"https://mcp.app.wiz.io/","enabled":true}}}' > opencode.json
opencode mcp auth wiz
```

Tokens are stored by server name in `~/.local/share/opencode/mcp-auth.json`,
not per directory, so the grant carries over once the real entry exists.

Any CLI command that connects (`opencode mcp list` included) registers an OAuth
client with Wiz the first time (`clientInfo` appears in `mcp-auth.json`). That
is a record on Wiz's side, not tenant data.

## Verification

```bash
opencode mcp auth list                                # wiz: authenticated
.agents/skills/setting-up-wiz-mcp/inspect-wiz-mcp.sh  # scope, aud, tools
```

The script calls only MCP `initialize` and `tools/list`, prints tool names with
their `annotations` (`readOnlyHint`, `destructiveHint`), and never prints the
token. Do not check the tool list by asking a model with the tools live:
nothing but the prompt would stop it calling one.

Honkd reads `~/.config/honk/mcp-catalog.json`. If a new entry is added,
honkd / goose-serve must pick up the updated catalog before it can be enabled
with `swarm__mcp_enable` or `/mcp enable`.

## Gemini models

Not yet tested with Gemini models. Verify whether tool calling works cleanly
after auth.

## Revoking

`opencode mcp logout wiz` removes the local tokens. The client registration and
grant on Wiz's side are for the Wiz tenant admins to revoke.
