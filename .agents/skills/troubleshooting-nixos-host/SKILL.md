---
name: troubleshooting-nixos-host
description: Use on any NixOS host (devbox on Hetzner, cloudbox on GCP, gamebox on a physical PC) when SSH connection fails, host key mismatch, NixOS issues, CPU/IO contention (high load), or verifying the host is properly configured
---

# Troubleshooting NixOS Host (devbox / cloudbox / gamebox)

## Overview

Common issues and fixes for the NixOS remote development environments — `devbox`
(Hetzner), `cloudbox` (GCP ARM) and `gamebox` (a physical x86_64 PC, reached over Tailscale). Most content is generic to all of them;
sections that are truly host-specific (Hetzner rescue mode, `hcloud` commands)
are marked **(devbox-only)** inline.

## Connection Model

Interactive sessions use **mosh** for persistence (survives sleep/wake, network changes):

```bash
mosh devbox -- tmux attach -t 1    # Persistent session via mosh + tmux
mosh cloudbox -- tmux attach -t 1
mosh gamebox -- tmux attach -t main   # over Tailscale: tailscale0 is a trusted interface, no mosh port is opened on the LAN
```

Port forwarding runs via **persistent SSH tunnel launchd agents** on macOS (always-on, independent of interactive sessions):

| Agent | SSH Host | Purpose |
|-------|----------|---------|
| `devbox-dev-tunnel` | `devbox-tunnel` | Dev ports + gclpr + CDP + chatgpt-relay |
| `cloudbox-dev-tunnel` | `cloudbox-tunnel` | Dev ports + gclpr + CDP + chatgpt-relay + Jenkins |
| `gamebox-dev-tunnel` | `gamebox-tunnel` | gclpr only, over Tailscale (down while the Mac is off the tailnet) |
| `cloudbox-grafana-tunnel` | `cloudbox-chart` | Cloudbox Grafana on 127.0.0.1:3001 (socket-activated) |

Check tunnel status:
```bash
launchctl list | grep tunnel
```

`cloudbox-grafana-tunnel` (:3001) behaves differently from the dev tunnels, so
don't debug it the same way. It is **socket-activated**: launchd owns the
listening port (:3001) and spawns one `ssh -W` per connection. Expect **no
running process and no connection while nobody is viewing Grafana** --
`launchctl list` showing it with no PID is the healthy idle state, not a fault.
It also has no keepalive loop, so there is nothing to `kickstart`; forcing it
to run just exits immediately (no socket on stdin).

**A lost bind does not heal itself.** If something else held the port when the
agent loaded, launchd failed the bind once and gave up -- unlike the keepalive
tunnels, nothing retries. Killing the collider is necessary but not sufficient;
you must also re-bootstrap:

```bash
lsof -nP -iTCP:3001 -sTCP:LISTEN   # find and stop the collider first
launchctl bootout gui/$UID/org.nix-community.home.cloudbox-grafana-tunnel
launchctl bootstrap gui/$UID ~/Library/LaunchAgents/org.nix-community.home.cloudbox-grafana-tunnel.plist
```

Re-running `home-switch` (no root) does the same thing if you prefer.

Triage:

```bash
# Check listener
netstat -an | grep '127.0.0.1.3001 ' | grep LISTEN

# Check logs
tail ~/Library/Logs/cloudbox-grafana-tunnel.err.log
```

Use `netstat`, **not** `lsof`, to check this listener. `launchd` holds the
socket on the agent's behalf, and `lsof -iTCP:3001` reports *nothing* for it
even when it is healthy and serving -- with or without `-sTCP:LISTEN`, and as
your own user. `lsof` is still the right tool for asking who holds the port
when you suspect a *collider* (a local service on :3001), since those are
ordinary processes and do show up.

| Browser symptom | Means |
|---|---|
| Connection refused | launchd is not holding :3001 -- agent not loaded, or lost the bind to a collider |
| Reset / empty response, **instantly** | Listener fine, reached cloudbox, but `grafana.service` is down there (port 3000) |
| Reset / empty response after **~10s-30s** | Could not reach host at all -- `ConnectTimeout` expired. Stale IP (re-run `scripts/update-ssh-config.sh`), or host is down |
| Reset / empty response, **fast, with a new err-log line** | Reached host, SSH refused: changed host key, or auth failed under `BatchMode=yes` |
| Loads, but stale/wrong | Something *else* may own :3001 |

Timing is the disambiguator, so notice it before theorising. The quickest
cross-check: if `cloudbox-dev-tunnel` is also unhealthy, the problem is the
host or its IP, not the Grafana tunnel plumbing. Auth is the same story -- it
uses the same ssh binary and launchd credential context as the dev tunnels, so
it cannot fail authentication alone.

A page load takes ~1.0s, about half of which is one SSH handshake -- that is
normal for on-demand activation, not a symptom. During a load you will briefly
see an `ssh -W` process and a second `launchctl list` entry with a UUID suffix;
both should disappear within seconds of the connection closing. `ssh -W`
processes that accumulate and outlive their connections would be a real fault.

Note the err log is shared with whatever ran before it, and `sshTunnelCommand`
lines in it (`starting ... tunnel`, `retrying in 10s`) are from the older
keepalive design, not this agent.

Restart a tunnel:
```bash
launchctl kickstart -k gui/$(id -u)/org.nix-community.home.devbox-dev-tunnel
```

## Port Forwarding

Ports are configured in `scripts/update-ssh-config.sh` and carried by the persistent tunnel agents.

### devbox-tunnel ports

| Port | Direction | Purpose |
|------|-----------|---------|
| 4000 | Local (-L) | eternal-machinery dev server |
| 4003 | Local (-L) | eternal-machinery (secondary) |
| 4005 | Local (-L) | eternal-machinery (tertiary) |
| 4173 | Local (-L) | citadels Vite dev server |
| 1455 | Local (-L) | OpenCode OAuth callback |
| 9222 | Remote (-R) | Chrome DevTools Protocol |
| 3033 | Remote (-R) | chatgpt-relay (`/ask-question` CLI) |
| 2850 | Remote (-R) | gclpr clipboard (copy/paste to macOS) |

### cloudbox-tunnel ports

| Port | Direction | Purpose |
|------|-----------|---------|
| 1455 | Local (-L) | OpenCode OAuth callback |
| 3334 | Local (-L) | mcp-remote OAuth (default Atlassian) |
| 3335 | Local (-L) | mcp-remote OAuth (alt Atlassian) |
| 9222 | Remote (-R) | Chrome DevTools Protocol |
| 3033 | Remote (-R) | chatgpt-relay (`/ask-question` CLI) |
| 2850 | Remote (-R) | gclpr clipboard (copy/paste to macOS) |

**Local forwards (-L):** devbox/cloudbox service → accessible on macOS localhost
**Remote forwards (-R):** macOS service → accessible on remote localhost

**Note:** Both tunnels share `LocalForward 1455`. The agents use `ExitOnForwardFailure=no` so whichever starts first gets 1455; the other logs a warning but keeps all other forwards alive. OAuth is interactive and one-at-a-time, so this is fine.

### Multi-project CDP

Each project that uses human-in-the-loop visual QA needs its own Chrome instance on macOS with a unique `--remote-debugging-port` and `--user-data-dir`. Only **9222** is reverse-forwarded today: the 9223 forward was deliberately removed because 9223 is the gcloud-reauth Chrome holding a live SSO session (see the note in `scripts/update-ssh-config.sh`; do not re-add it).

Agents talk to the port directly, with no MCP server: `curl -s http://127.0.0.1:9222/json/version` confirms the forward and the browser, and `/json/list` gives each tab's `webSocketDebuggerUrl`. CDP commands (`Page.navigate`, `Page.captureScreenshot`, `Runtime.evaluate`, ...) go over that websocket; `bun` is on PATH on every host and its built-in `WebSocket` is enough, so no CDP library or `npx` package is needed. See each project's VQA skill for the specific Chrome launch command.

**Focus protection and escape hatch:** on macOS, `127.0.0.1:9222` is served by `cdp-focus-proxy` (launchd agent `org.nix-community.home.cdp-focus-proxy`), which forwards to Chrome-Agent on localhost-only `:9224`. The proxy forces `background: true` on new tabs (`Target.createTarget`, `/json/new`) and swallows bring-to-front commands (`Page.bringToFront`, `Target.activateTarget`, `/json/activate`, `Browser.setWindowBounds` windowState changes) so agents do not steal macOS window focus; swallowed calls are logged to `~/Library/Logs/cdp-focus-proxy.err.log`. When the human genuinely needs to act in Chrome-Agent (sign-in, 2FA, CAPTCHA), bring a tab forward explicitly with the `raise-agent-tab` CLI (available on macOS, cloudbox, and devbox via the `:9222` forward):

```bash
raise-agent-tab --list                       # list open page targets
raise-agent-tab <targetId> --reason "2FA"    # bring a specific tab forward
raise-agent-tab --url example.com            # match by URL substring
# Or directly via HTTP:
curl -s -X POST http://127.0.0.1:9222/_proxy/raise -H 'content-type: application/json' -d '{"targetId":"...","reason":"..."}'
```

On the Mac itself, `127.0.0.1:9224` is also available as an unfiltered localhost-only CDP port.

## Can't SSH After Recreate

Host key changed because server was recreated with new IP or reinstalled.

```bash
# Remove old host key
ssh-keygen -R devbox
ssh-keygen -R $(hcloud server ip devbox)

# Reconnect with new key acceptance
ssh -o StrictHostKeyChecking=accept-new devbox
```

## Verify NixOS Installation

Check NixOS version (substitute `devbox`, `cloudbox` or `gamebox` for `<host>`):

```bash
ssh <host> 'nixos-version'
# Expected: 24.11... (Vicuna)
```

Check tools are installed:

```bash
ssh <host> 'tmux -V && nvim --version | head -1 && mise --version'
```

## NixOS Configuration Issues

View current system generation:

```bash
ssh <host> 'sudo nix-env --list-generations --profile /nix/var/nix/profiles/system'
```

Rollback to previous generation:

```bash
ssh <host> 'sudo nixos-rebuild switch --rollback'
```

Check system journal for errors:

```bash
ssh <host> 'journalctl -b --priority=err'
```

### Journal namespaces: units that are invisible to every command above

`pigeon-daemon` logs to the **`pigeon` journal namespace** (`LogNamespace = "pigeon"`,
workstation-9f7a), and a namespaced unit does not appear in the default journal at
all. Every `journalctl` on this page — including the unfiltered `-b --priority=err`
sweep above and anything matching by `_UID=1000` — silently omits it.

Silently is the word that matters. You do not get an error or a warning, and it is
worse than simply empty. **`systemd`'s own lifecycle lines for the unit still go to
the DEFAULT journal**, because PID 1 is not namespaced — so after a restart
`journalctl -u pigeon-daemon.service` shows `Started`/`Stopped`/`Consumed … CPU
time` and nothing else. Measured at the 2026-08-11 cutover: 5 systemd lines in the
default journal, 0 in the namespace, and 0 application lines in the default journal
afterwards.

A command that returns a handful of plausible lines is far more convincing than one
returning nothing, so the wrong conclusion — "the daemon is running but logged
nothing, so it must be wedged" — is easy to reach and hard to doubt. This repo has
already been misled more than once by a `journalctl` invocation that could never
have matched.

```bash
journalctl --namespace=pigeon -u pigeon-daemon.service        # correct
journalctl --namespace=pigeon -u pigeon-daemon.service -f     # follow
journalctl --namespace=pigeon --since "2 hours ago"           # everything in it
journalctl -u pigeon-daemon.service                           # WRONG: always empty
```

This also covers processes pigeon **spawns** (`oc-auto-attach` and the tmux panes it
creates), since they inherit the unit's stdio. So a hunt for `[oc-auto-attach]` lines
needs `--namespace=pigeon` too.

Two consequences when reasoning about retention:

- The namespace has its own directory (`/var/log/journal/<machine-id>.pigeon`) and
  its own limits: 90-day retention, 2G cap. The **default** journal is still capped
  at ~4G and turns over in roughly a week, so pigeon's history now reaches much
  further back than everything else's.
- `journalctl --disk-usage` reports the default journal only. Add
  `--namespace=pigeon` to see the other one.

## nixos-anywhere Deployment Failed (devbox-only)

If deployment fails mid-way, the server may be in an inconsistent state.

Check if server is accessible:

```bash
# Try root (during nixos-anywhere)
ssh root@$(hcloud server ip devbox) 'uname -a'

# Try dev (after completion)
ssh dev@$(hcloud server ip devbox) 'uname -a'
```

If stuck, use Hetzner rescue mode:

```bash
hcloud server enable-rescue devbox --type linux64
hcloud server reboot devbox
# Then SSH as root with rescue password from console
```

Or just destroy and recreate:

```bash
/rebuild
```

## Verify SSH Hardening (devbox-only)

```bash
# Should fail (root login disabled):
ssh root@$(hcloud server ip devbox) 'echo test'

# Should work:
ssh dev@$(hcloud server ip devbox) 'echo test'
```

## Connection Timeout / Slow

Check latency (devbox via Hetzner):

```bash
ping -c 5 $(hcloud server ip devbox)
```

Helsinki datacenter latency from US East: ~100-150ms (acceptable for terminal work).
For cloudbox, use the GCP external IP (`gcloud compute instances describe cloudbox --format='value(networkInterfaces[0].accessConfigs[0].natIP)'`).

## Server Not Responding (devbox-only)

Check Hetzner console:

```bash
hcloud server list
hcloud server describe devbox
```

Power cycle if needed:

```bash
hcloud server reboot devbox
```

## CPU / IO Contention (High Load)

### Symptoms
- Mosh shows "last contact X ago" with blue status bar, but SSH still connects
- Commands over SSH hang or time out (even `ps`, `top`)
- Load average far exceeds core count (e.g. load 80 on 16 cores)

### Quick Diagnosis

```bash
# Check load (reads /proc directly, works even under extreme load)
ssh devbox 'cat /proc/loadavg'

# Count runnable + blocked processes
# Format: load1 load5 load15 running/total lastpid
# "running" >> cores = oversubscribed

# Check memory (if this times out, problem is CPU not memory)
ssh devbox 'cat /proc/meminfo | head -5'

# Process count by name (lighter than ps/top)
ssh devbox 'for f in /proc/[0-9]*/comm; do cat "$f" 2>/dev/null; done | sort | uniq -c | sort -rn | head -20'
```

### Common Causes

1. **Too many opencode subagents** — parallel subagent dispatch triggers concurrent nix evaluations via direnv, each consuming CPU and IO
2. **pull-workstation rebuild** — home-manager switch compounding an already-loaded system
3. **devenv services left running** — postgres, BEAM, etc. running 24/7 across multiple projects

### Mitigations In Place

Resource controls prevent this from becoming unrecoverable:

| Layer | Setting | Devbox | Cloudbox |
|-------|---------|--------|----------|
| nix-daemon | `CPUSchedulingPolicy` | batch | batch |
| nix-daemon | `IOSchedulingClass` | idle | idle |
| nix-daemon | `max-jobs` | 8 (of 16) | 2 (of 4) |
| nix-daemon | `cores` | 2 | 2 |
| pull-workstation | `Nice` | 15 | 15 |
| pull-workstation | `CPUQuota` | 200% | 200% |
| pull-workstation | `IOSchedulingClass` | idle | idle |
| user-1000 slice | `TasksMax` | 2048 | 512 |
| sshd | `CPUWeight` | 200 | 200 |

These ensure nix builds and background updates yield to interactive sessions (mosh, tmux, opencode). SSH gets elevated CPU scheduling priority.

### If Load Is Still Too High

If the box is unresponsive despite mitigations:

```bash
# From macOS — reboot via cloud API (doesn't need SSH)
hcloud server reboot devbox  # Hetzner devbox
# For cloudbox: use GCP console or gcloud CLI
```

Tmux sessions are lost but the load clears. Mosh will reconnect automatically after reboot.

### Post-Mortem Investigation

After a reboot, check the previous boot's journal:

```bash
# Resource accounting per tmux session
journalctl -b -1 --no-pager -u "user@1000.service" | grep "Consumed"

# Check for OOM kills
journalctl -b -1 -k | grep -i "oom\|killed"

# nix-daemon IO during the incident
journalctl -b -1 -u nix-daemon | tail -5
```

## Disk Space Issues

NixOS can accumulate old generations. Clean up:

```bash
ssh <host> 'sudo nix-collect-garbage --delete-older-than 7d'
ssh <host> 'sudo nix-store --optimise'
```

Check disk usage:

```bash
ssh <host> 'df -h /'
```

### `nix flake check` fails with `path '/nix/store/...-assets' is not valid`

Symptom (seen on cloudbox 2026-08-10):

```
error: path '/nix/store/hbk8xyh7dm7i3mg761zmmf07b2qysir4-assets' is not valid
… while evaluating checks.aarch64-linux.home-dev
… home.activation.mergeOpencode.data (users/dev/opencode-config.nix)
```

**This is a full root filesystem, not a broken flake and not a stale cache.**
`assetsPath = ./assets` in `flake.nix` is coerced to a string, so Nix copies
`assets/` into the store as its own `…-assets` path *during evaluation*. On a
full disk that copy cannot be materialised, and eval reports the resulting
path as invalid. The hash differs per checkout only because it is the content
hash of that checkout's `assets/`.

Recognise it by these three tells together:

- `df -h /` is at or near 100% (the 2026-08-10 incident: 245 MB free), or the
  journal shows `ENOSPC` around the failure
  (`journalctl --since today | grep -i "no space left"`).
- Only `nix flake check` fails; `nix build .#homeConfigurations.<host>.activationPackage`
  and `nix run home-manager -- switch` succeed, because they need no new copy.
- CI on the same commit is green.

Fix: reclaim space, then re-run.

```bash
systemctl --user start disk-cleanup.service   # cloudbox: reclaimed ~98G
df -h /
nix flake check
```

What it is **not** — all ruled out by experiment on nix 2.31.5:

- Not the flake eval cache. Warming the eval cache, deleting the `…-assets`
  path out from under it, and re-running `nix flake check` does **not**
  reproduce; Nix re-copies and exits 0. `--no-eval-cache` and clearing
  `~/.cache/nix/eval-cache-v6` change nothing.
- Not the fetcher cache (`~/.cache/nix/fetcher-cache-v4.sqlite` holds no
  `…-assets` rows at all).
- Not a GC'd path per se. The weekly `nix-gc.timer` does delete un-rooted
  `…-assets` copies (they are eval-only sources with no GC root), and that is
  harmless — the next eval re-creates them.

## Systemd User Timers

Both NixOS hosts run several user-level timers for automation.

### Check Timer Status

```bash
# List all user timers
systemctl --user list-timers

# Specific timers
systemctl --user status pull-workstation.timer
systemctl --user status home-manager-auto-expire.timer
```

### View Timer Logs

```bash
# Auto-update pull logs
journalctl --user -u pull-workstation -n 50

# Generation cleanup logs
journalctl --user -u home-manager-auto-expire -n 50
```

### Timer Not Running

If a timer isn't active after `home-manager switch`:

```bash
# Reload systemd
systemctl --user daemon-reload

# Enable and start timer
systemctl --user enable --now pull-workstation.timer
```

See [Automated Updates](../automated-updates/SKILL.md) for full details on the update pipeline.

## Commit Signing

Each host (macOS, devbox, cloudbox, gamebox) has its own SSH signing key at
`~/.ssh/id_rsa_signing`. Git is configured with `gpg.format = ssh`
and signs commits locally on whichever host you are using; no agent
forwarding is involved.

GitHub validates SSH-signed commits via each host's public key registered
under [Settings → SSH and GPG keys](https://github.com/settings/keys) as a
**Signing Key**. Local verification (`git verify-commit`, `git log
--show-signature`) uses `~/.config/git/allowed_signers`, deployed via
home-manager from `assets/git/allowed_signers`.

### Symptoms

- `git commit` fails with `error: gpg failed to sign the data`
- `git log --show-signature` shows `No principal matched`
- GitHub shows commits as "Unverified"

### Diagnose

```bash
git config --get gpg.format                   # expect: ssh
git config --get user.signingkey              # expect: ~/.ssh/id_rsa_signing.pub
git config --get gpg.ssh.allowedSignersFile   # expect: ~/.config/git/allowed_signers
ls -la ~/.ssh/id_rsa_signing*             # both files present, private key 0600
ssh-keygen -l -f ~/.ssh/id_rsa_signing.pub   # fingerprint should match the
                                                 # corresponding line in
                                                 # ~/.config/git/allowed_signers
```

If `gpg.format` is missing or returns `openpgp`, home-manager has not
applied the SSH-signing config yet — re-run `nix run home-manager -- switch
--flake .#<host>` (or `home-switch` on macOS).

### Add a new host's signing key

1. On the new host: `ssh-keygen -t rsa -b 4096 -N '' -C '<email> (<host> signing)' -f ~/.ssh/id_rsa_signing`
2. Append the new pubkey to `assets/git/allowed_signers` with the format `<email> namespaces="git" <pubkey> <hostname-tag>`
3. Apply home-manager on every host so the updated `allowed_signers` propagates: `nix run home-manager -- switch --flake .#<host>` (or `home-switch` on macOS)
4. Register the pubkey at <https://github.com/settings/ssh/new> with type **Signing Key** (NOT Authentication Key)
