---
name: rebuilding
description: How to apply configuration changes to NixOS hosts (devbox, cloudbox) and the macOS host (home-switch with no root, darwin-switch inside an Admin By Request window). Use when you need to rebuild the system, apply home-manager changes, or recover from issues.
---

# Rebuilding NixOS Hosts

## CRITICAL: Identify the Host First

**Before running ANY rebuild command, you MUST determine which machine you are on:**

```bash
cat /etc/hostname
```

This returns `devbox`, `cloudbox`, or another hostname. **Use the matching flake target.** Applying the wrong target overwrites system identity, secrets paths, and service configs — and can brick the machine.

There are NixOS activation guards that will abort if you use the wrong target, but **do not rely on them as a substitute for checking first.**

## Flake Targets

| Hostname | System rebuild | Home-manager |
|----------|---------------|--------------|
| `devbox` | `sudo nixos-rebuild switch --flake .#devbox` | `home-manager switch --flake .#dev` |
| `cloudbox` | `sudo nixos-rebuild switch --flake .#cloudbox` | `home-manager switch --flake .#cloudbox` |

**macOS** splits the same way as the NixOS hosts, with one extra constraint:
the Mac has no local admin, so root exists only inside an **Admin By Request**
elevation window.

| What changed | Command | Root? |
|---|---|---|
| `users/`, `assets/`, `projects.nix`, skills, opencode config, plugins, launchd agents | `home-switch` | **No** |
| `hosts/Y0FMQX93RR-2/` (nix.conf, /etc/bashrc, /etc/shells, login shell, nix-daemon, nix-gc, sudoers) | `darwin-switch` | Yes: run it inside an Admin By Request window |
| `flake.lock` | both, `home-switch` first | the second one |

`home-switch` = `cfp-prefetch-darwin`, then
`home-manager switch --flake ~/Code/workstation#Y0FMQX93RR-2 -b hm-backup`
(standalone `homeConfigurations.Y0FMQX93RR-2`).
`darwin-switch` = `sudo darwin-rebuild switch --flake ~/Code/workstation#Y0FMQX93RR-2`
(system only; home-manager is no longer a nix-darwin module).

Both deploy `~/Code/workstation` by default (`--flake DIR` to override), ask
the flake for the configuration name instead of trusting `hostname -s` (they
have drifted: hostname `Y0FMQX93RR`, target `Y0FMQX93RR-2`), and pass args
after `--` through. Neither may be run under `sudo` (both refuse).

**Do not run `home-switch` from inside an opencode session you care about** if
the change touches the opencode serve agents: home-manager re-bootstraps a
launchd agent whose plist changed, which restarts the serve the session lives
on. Plain terminal, or accept the restart.

The one-time move from the old combined (module) setup, and its rollback, is
`docs/plans/2026-10-30-mac-standalone-home-manager.md`.

### macOS: the cfp asset must be seeded before a home build

`home-switch` runs `cfp-prefetch-darwin` for you and stops if it fails;
`darwin-switch` runs it best-effort (cfp is no longer in the system closure).
The rest of this section is why the seed exists.

`claude-failover-proxy` is fetched from a **private** GitHub repo. cloudbox's
nix-daemon carries a `GITHUB_TOKEN` (sops `EnvironmentFile`) so its fetch is
unattended; this Mac has no such token anywhere the builder can see, and every
obvious escape is closed — `sudo` strips the user's env, `--option impure-env`
needs an experimental feature that is not enabled here, and `pkgs.fetchurl`
ignores `nix.settings.netrc-file`.

**An un-fetchable source fails the whole home build, not just cfp**, so
skipping this step does not "leave cfp stale" — it leaves you unable to deploy
any user config at all, with a 404 that reads like a network problem:

```
curl: (22) The requested URL returned error: 404
error: cannot download claude-failover-proxy-<ver>-darwin-arm64 from any mirror
```

`cfp-prefetch-darwin` downloads the asset with the Keychain `github-api-token`
and places it in the store under the exact name+hash the flake expects, which is
all a fixed-output derivation needs to consider itself already built.

**This re-arms on every cfp release.** The daily auto-bump PR merges a new
version, and the next home build after that needs a fresh seed. It also re-arms
whenever garbage collection reaps the seeded path — and note a plain nixpkgs
bump rebuilds cfp's wrapper too, so "I didn't touch cfp" is not a reason to
skip it. `home-switch` always runs it; it costs nothing when already seeded.

**Over SSH the login Keychain is usually locked**, so the seed fails there
(remote repair from cloudbox). Either seed once at the Mac before opening the
window, or `security unlock-keychain ~/Library/Keychains/login.keychain-db`
in the SSH session first.

Footguns:

- **Not on `PATH` yet** (the helpers are installed *by* the deploy they
  unblock): `nix run ~/Code/workstation#home-switch` /
  `nix run ~/Code/workstation#darwin-switch`. On a Mac with no nix-darwin at all
  there is no `darwin-rebuild` to call; bootstrap the system with
  `sudo nix run nix-darwin#darwin-rebuild -- switch --flake ~/Code/workstation#Y0FMQX93RR-2`
  inside an elevation window, then `nix run ~/Code/workstation#home-switch`.
- **Don't `sudo home-switch` / `sudo darwin-switch`.** `darwin-switch` calls sudo
  itself; `home-switch` needs no root at all. Both read the token from *your*
  Keychain, and both refuse to run as root.
- **Both default to `~/Code/workstation` regardless of your cwd.** If you call
  `cfp-prefetch-darwin` by hand for a worktree that bumps cfp, pass `--flake .`
  — otherwise it seeds the version the main checkout wants and the build
  still 404s on yours. `home-switch --flake DIR` hands the same DIR to both
  steps, so it cannot get them out of sync.
- **An old checkout's `darwin-rebuild` re-installs module-mode home-manager.**
  A system generation built from a tree older than the standalone migration
  still contains the home-manager module, and activating it (including
  `darwin-rebuild --rollback` to such a generation) re-activates the old home
  config over the standalone one. Recover with `home-switch`.

### macOS: garbage collection

nix-darwin runs `nix.gc` (weekly, `--delete-older-than 30d`) and
`nix.optimise` as root launchd daemons, and home-manager's `autoExpire`
expires home generations nightly as the user. Neither needs a human `sudo`.
See the `cleaning-disk` skill.

## Deploy From The Main Worktree, Never A Worktree Or Scratch Checkout

Every command below says `cd ~/projects/workstation` and means it. **A deploy
applies the whole config the deploying checkout happens to contain** — it is not
a patch of your change onto the running system. So deploying from a worktree or a
`/tmp` scratch dir *silently reverts every change that checkout does not have*,
including work another session landed minutes ago.

The failure is silent in both directions. There is no error, no alert, and the
only trace is a systemd `Stopped …` line with **no matching `Started`** — a unit
that vanished because it was absent from the new generation. The reverted state
persists until somebody deploys a current tree.

**This has happened.** On 2026-08-01 a `nixos-rebuild switch` from `/tmp/wsdeploy`
removed the `opencode-phantom-busy-sweeper` timer **57 minutes after it landed**,
and it stayed gone for **13 hours** — the mitigation an entire roadmap step
depended on, deleted by an unrelated deploy (`workstation-rdsq.2`).

So: **`git pull` in `~/projects/workstation` and deploy from there.** If you are
working in a worktree, land your change first, then pull and deploy from the main
checkout. Building from a worktree to check that it *evaluates* is fine
(`nix build --no-link`, see below) — it is `switch` that is destructive.

What matters is the tree, not the directory. A throwaway worktree detached at
freshly fetched `origin/main` deploys the same tree as a pulled root, **provided
the root has no commits beyond it**:
`git -C ~/projects/workstation log --oneline origin/main..HEAD` must print
nothing. A root hotfix (see AGENTS.md) is the case it would revert. So is a
change someone switched from uncommitted edits or from a branch;
`predicting-switch-restarts` has the `hm-deploy-rev` check that catches it on
the home side. Use the
worktree when you must not pull at the root, for example because other sessions
have uncommitted work there.

Before you switch while agent sessions are live, run the `predicting-switch-restarts`
skill. It lists which units each switch would bounce and what that does to the
turns in flight.

This is a convention, deliberately not enforced in code: it is cheap to follow
and expensive to police.

## Applying Changes

### System Changes (requires sudo)

After editing files in `hosts/<hostname>/`:

```bash
# Pull latest private secrets first (sops reads /var/lib/workstation-secrets/<host>.yaml at runtime,
# so nixos-rebuild --rollback does not roll secrets back)
git -C /var/lib/workstation-secrets pull --ff-only

cd ~/projects/workstation
hostname=$(cat /etc/hostname)
nix run .#cfp-prefetch -- --flake .   # seed the private cfp assets (no-op when seeded)
sudo nixos-rebuild switch --flake ".#$hostname"
```

This rebuilds the NixOS system. May require reboot if kernel changed.

**Why `cfp-prefetch` (NixOS hosts).** The system closures contain
claude-failover-proxy (cloudbox) and cfp-shaper (devbox), whose binaries are
release assets of a PRIVATE repo. The nix-daemon carries **no** GitHub token
(a runner container can reach it; `flake.nix` `ci-runners-wiring` fails if one
comes back), so it cannot fetch them. `cfp-prefetch` fetches them as you, with
`/run/secrets/github_api_token`, and adds the bytes to the store under the
exact fixed-output path the build expects. `cfp-prefetch.timer` does this every
15 minutes for origin/main and for the root checkout, so you only need it by
hand when building a tree that carries a cfp version bump neither has (an
unmerged branch), or in the minutes after a bump merges. Skipping it there fails
the build (HTTP 404 from api.github.com fetching
`claude-failover-proxy-<ver>-linux-arm64` or `cfp-shaper-<ver>-linux-arm64`)
before anything activates; run `nix run .#cfp-prefetch -- --flake .` and retry. Same for
`switch-impact.sh`, `nix build .#nixosConfigurations...` and
`nix flake check`, which build the same closure as you.

> **WARNING (cloudbox):** `nixos-rebuild switch` updates `opencode-frontdoor` on disk but does **NOT** restart the running process (`restartIfChanged = false`). Run `sudo systemctl restart opencode-frontdoor` afterward or the door keeps serving OLD code. See [Deploy Runbook: Front Door & Serve Pool](#deploy-runbook-front-door--serve-pool).

### `switch` restarts units you stopped by hand, and `dry-activate` won't warn you

A `switch` starts every unit that is **enabled**, regardless of its current
runtime state. So a unit you stopped with `systemctl stop` — but did not
*disable* — comes back on the next rebuild, **by anyone, for any reason**. A
manual stop is not a fix; it is a countdown.

**`nixos-rebuild dry-activate` does not predict this.** It reports restarts of
units whose *definition* it considers changed. A unit whose definition is
unchanged but whose runtime state was altered by hand does not appear anywhere
in its output, so a clean dry-activate is **not** evidence that no unit will
start.

Found the hard way on devbox, 2026-09-13. `cloudflared-tunnel` had been stopped
by hand at 12:58 (deliberate, temporary: it was logging 541 journal lines/hour
retrying a deleted Cloudflare tunnel, on a box that had hit 100% disk that
morning). An unrelated session then deployed an unrelated change:

```
$ sudo nixos-rebuild dry-activate --flake .#devbox
would restart the following units: nix-daemon.service      # <- no mention of cloudflared

$ sudo nixos-rebuild switch --flake .#devbox
the following new units were started: cloudflared-tunnel.service   # <- started anyway
```

It then sat in an exponential-backoff loop logging
`Register tunnel error from server side error="Unauthorized: Tunnel not found"`
until stopped again 42s later.

What to do instead, in order of durability:

1. **Remove or disable it declaratively** if it should not run — that is the
   only change a rebuild cannot undo.
2. If a hand-stop is genuinely the right call (temporary, you want it back
   soon), **write down that it is non-durable** where the next person will look
   — the bead, the plan file — and expect it back.
3. **Verify runtime state after any rebuild**, yours or someone else's, rather
   than trusting `dry-activate`:
   ```bash
   systemctl is-active <unit>; systemctl is-enabled <unit>
   ```
   `enabled` + `inactive` is precisely the unstable combination.

### User Changes (no sudo, fast)

After editing files in `users/dev/` or `assets/`:

```bash
cd ~/projects/workstation
hostname=$(cat /etc/hostname)
# devbox uses #dev, cloudbox uses #cloudbox
if [ "$hostname" = "devbox" ]; then
  home-manager switch --flake .#dev
else
  home-manager switch --flake ".#$hostname"
fi
```

This is fast (~10 seconds).

> **WARNING (cloudbox):** `home-manager switch` repoints `/home/dev/.nix-profile/bin/opencode` but does **NOT** restart active serve units (`restartIfChanged = false`). Run `sudo systemctl restart opencode-serve-pool.target` afterward or serves keep running OLD code in version drift. See [Deploy Runbook: Front Door & Serve Pool](#deploy-runbook-front-door--serve-pool).

## Deploy Runbook: Front Door & Serve Pool

When deploying updates that affect `opencode-frontdoor` or the `opencode-serve@` pool (e.g. on `cloudbox`), explicit service restarts are **REQUIRED**.

### Canonical Deploy Sequence

```bash
sudo nixos-rebuild switch --flake ".#$(hostname)"   # installs new door binary, rewrites unit
sudo systemctl restart opencode-frontdoor           # REQUIRED: door does NOT self-restart
home-manager switch --flake .#cloudbox              # installs new opencode into /home/dev/.nix-profile
sudo systemctl restart opencode-serve-pool.target   # REQUIRED: serves do NOT self-restart
```

### Why Explicit Restarts Are Required (`restartIfChanged = false`)

Both `opencode-frontdoor` and `opencode-serve@` are configured with `restartIfChanged = false` in `hosts/cloudbox/configuration.nix`.

This design is **deliberate**:
- Restarting `opencode-frontdoor` drops active SSE connections and resets sticky session routing maps.
- Restarting `opencode-serve-pool.target` terminates running worker sessions.

Because neither service self-restarts on rebuild, `nixos-rebuild switch` and `home-manager switch` update binary files and unit definitions on disk while **leaving old processes running in version drift**.

**Past Production Incidents (2026-07-24):**
- **Stale serves (`reset-workspace` skipped pool restart):** Front door routed new session-scoped paths, but stale serves returned HTML SPA fallbacks. The attach TUI threw when trying to JSON-parse HTML and reconnected infinitely, resulting in a frozen TUI.
- **Stale door (`nixos-rebuild` ran without restart):** Front door binary was updated on disk but process wasn't restarted. The MCP dialog returned 404 through the door for ~70 minutes until `opencode-frontdoor` was restarted.

**Third incident, 2026-07-26 — and the reason this section was not enough.**
Arming pigeon's auth token (`workstation-dx8p`) 503ed every mutating request
through the door: `nixos-rebuild` installed the new door build, the old process
kept running, sent no bearer, was 401ed by a freshly-armed pigeon, and classified
it `pigeon-error`. Typed prompts failed across live TUIs until a human restarted
the door. The `home-manager switch` step was omitted too, so `opencode-launch`
and `oc-auto-attach` had no token support at all.

**The canonical sequence above was already correct and already written here. It
was not consulted** — a bespoke runbook was written in a plan file instead. If you
are about to write deploy steps for cloudbox, use this section rather than
composing your own.

> ### The rationalization that defeats this section
>
> The design in question resolved the token **at call time** specifically so that
> no restart would be needed — and that reasoning is *correct in steady state*
> and **wrong for the deploy that ships it.** Call-time resolution only helps a
> process already running the call-time code, and that code arrived in the same
> rebuild.
>
> **A mechanism that removes a deployment constraint cannot remove it for the
> deployment that introduces the mechanism.** Read every "this makes restarts
> unnecessary" claim as "…starting with the deployment *after* this one."
>
> The question that catches it: **which processes are running the OLD code at the
> moment the switch flips?** With `restartIfChanged = false`, the answer is
> always "the door and every serve," no matter how clever the new code is.

**Do not count on the nightly reset to clear door drift.** `reset-workspace`
restarts `opencode-serve-pool.target` only. Verified 2026-07-27: after the 03:00
reset, serves showed `ActiveEnterTimestamp` 03:01:13 and pigeon 03:00:10, while
the door still read 22:53:30 — the previous evening's *manual* restart. A stale
serve pool self-heals overnight; **a stale door does not, and will keep serving
old code indefinitely.**

### Checking for Version Drift

Note: Drift alerting is **cloudbox-only**; devbox runs the same serve pool with the same deliberate no-bounce and has no drift detection (deliberately deferred — no front door exists on devbox, so there is no cross-service version skew class).

**Front Door Drift:**
The canary checks `/healthz` against unit `ExecStart` every 60s (`WARNING: version drift: running=... execstart=...`) and raises a throttled Telegram alert via pigeon. Check manually with:
```bash
journalctl -u opencode-frontdoor-canary --since today | grep -i drift
```

**Serve Pool Drift:**
Compare the store path of the running serve process against the active nix profile:
```bash
readlink /proc/$(systemctl show opencode-serve@4096 -p MainPID --value)/exe   # running process
readlink -f /home/dev/.nix-profile/bin/opencode                               # profile target
```
Mismatched `/nix/store/<hash>-...` prefixes indicate stale serve processes requiring a pool restart (`sudo systemctl restart opencode-serve-pool.target`).

## Verifying a Nix-Built Script Before You Deploy It

Canaries, alert helpers, and activation scripts are shell embedded in Nix (`pkgs.writeShellScript`, `''…''` strings). Nix transforms that text before it ever runs, and **the source reads correctly while the built artifact is broken**. Reasoning about the source is not verification.

**Rule: test the built artifact against real recorded input.** For a canary, that means replaying an actual incident timeline, not one synthetic call.

This caught a live near-miss on 2026-07-27. A fix for the alert-escalation bug read its retry counter with `sed -n 2p`, but the script pins `PATH` to coreutils+curl+jq and **`sed` is not in coreutils**. It failed silently, the counter stayed pinned at 1, and the backoff degraded to a flat 15-minute nag with no severity escalation — **51 pages instead of 7**, for a change whose entire purpose was fixing notification. It would have shipped looking correct, with a busy alert stream as its "evidence". Replaying all 760 passes of the real incident against the built script is the only thing that exposed it.

### The procedure

1. **Build, don't switch.** `nix build --no-link --print-out-paths '.#nixosConfigurations.<host>.config.system.build.toplevel'`. Use `--no-link` so no `result` symlink lands in a shared worktree. This also proves the config evaluates.
2. **Derive the artifact from the unit that uses it** — never from a store glob:
   ```bash
   CANARY=$(rg -o '/nix/store/[a-z0-9]+-<name>-canary' "$TOP/etc/systemd/system/<name>-canary.service" | head -1)
   REAL=$(rg -o '/nix/store/[a-z0-9]+-<script>' "$CANARY" | head -1)
   ```
   `ls /nix/store/*-<script> | tail -1` sorts by **hash, not build time**. There were four `opencode-drift-alert` derivations in the store; the glob picked a stale one and the test "proved" the wrong thing. Same failure shape as measuring the wrong port: a plausible stand-in accepted in place of derivation.
3. **Confirm the artifact contains your change** before trusting any result (`rg -c '<new symbol>' "$REAL"`). A passing test on the old artifact is worse than no test.
4. **Patch exactly one line to make it testable, and prove it.** These scripts hardcode `export PATH=…`, so a stub binary cannot be injected via the environment. Prepend a stub dir to that one line and `diff` against the real artifact — if the diff is more than that line, the logic under test is no longer the logic that deploys.
5. **Simulate time via state-file mtime**, not a faked clock: `touch`/`os.utime` the state file backwards and let the script compute its own ages.

### Nix `''` string traps

- A **bare `''` inside the script** terminates the Nix string. A shell comment reading `# the Nix '' string` is a syntax error at eval time. Write `''\''` or reword.
- A **column-0 line** inside a `''` string drops common-indentation stripping for the *entire* script (minimum indent becomes 0). Harmless to bash, but it silently reshapes the output and breaks anchored matching like `sed 's|^export PATH=|…|'`. Build multi-line message bodies with `printf '%s\n\n%s'` instead of embedding a literal flush-left line.
- Shell vars need `''${VAR}`; a plain `${VAR}` is Nix interpolation and will fail to evaluate or silently splice.

### Deploy note

Timer-driven canaries pick up a new script on their **next pass** — no service restart, unlike the `restartIfChanged = false` services above. Know which of the two you are shipping before you write the deploy instructions.

## Pulling and Applying Updates

When fetching remote changes and applying them:

```bash
cd ~/projects/workstation
hostname=$(cat /etc/hostname)
git pull --rebase

# Check what changed to decide what to rebuild
git log --oneline HEAD@{1}..HEAD --name-only

# If hosts/$hostname/* changed → system rebuild
sudo nixos-rebuild switch --flake ".#$hostname"
# WARNING (cloudbox): If front door code changed, also run:
# sudo systemctl restart opencode-frontdoor

# If users/dev/* or assets/* changed → home-manager
# (use correct HM target for this host)
# WARNING (cloudbox): If opencode package changed, also run:
# sudo systemctl restart opencode-serve-pool.target
```

> **WARNING (cloudbox):** Neither `nixos-rebuild switch` nor `home-manager switch` automatically restarts the front door or serve pool (`restartIfChanged = false`). Always run `sudo systemctl restart opencode-frontdoor` and/or `sudo systemctl restart opencode-serve-pool.target` after applying changes. See [Deploy Runbook: Front Door & Serve Pool](#deploy-runbook-front-door--serve-pool).

## Updating Flake Inputs

To update all flake inputs (nixpkgs, home-manager, etc.):

```bash
nix flake update
git add flake.lock
git commit -m "Update flake.lock"
```

Then apply as above.

## Nuclear Option: Full Rebuild with nixos-anywhere

If a host is corrupted or you want a fresh start, see the host-specific setup skill:
- **Devbox (Hetzner):** Manual nixos-anywhere from macOS
- **Cloudbox (GCP):** See `setting-up-cloudbox` skill

## Troubleshooting

### "flake.nix not found"

Make sure you're in the workstation repo directory (`~/projects/workstation`).

### Home-manager errors about missing files

The `assets/` directory must exist. Check that `assets/` is populated.

### System won't boot after rebuild

- **Devbox:** Boot into previous generation from bootloader menu, then fix config.
- **Cloudbox:** Hard reset via `gcloud compute instances reset cloudbox --zone=us-east1-b --project=<project>`. See `setting-up-cloudbox` skill gotcha #10.

### Wrong flake target applied

If you accidentally applied the wrong host's config (e.g., `#devbox` on cloudbox):
1. The activation guard should catch this and abort. If it didn't (e.g., `/etc/hostname` was already overwritten):
2. Re-apply the correct config immediately: `sudo nixos-rebuild switch --flake .#<correct-hostname>`
3. If SSH is broken, use out-of-band access (serial console for GCP, rescue mode for Hetzner).
