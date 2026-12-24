# Runbook — locked out of cloudbox over SSH

**Audience: a human who cannot reach cloudbox right now.** Recovery is §1. Everything
explaining *why* is below it; skip until you are back in.

You are locked out of the box, so read this on GitHub or in a local clone — not on
cloudbox. Every command here runs from your laptop.

**Symptoms this runbook covers:** `ssh cloudbox` or `mosh cloudbox` fails with
`invalid_grant` / `Reauthentication failed`, SSH to `34.24.187.96` **times out** rather
than being refused (GCP drops rather than rejects), launchd tunnels flap and reconnect
forever (`~/Library/Logs/cloudbox-tunnel.state`), clipboard (`gclpr`) or Jenkins stops
working, or it works from home with WARP **off** but not with WARP **on**.

> **Dead mosh tab after a reboot?** If a running `mosh` window is frozen (status bar says
> *"last contact … ago"*), check whether `ssh cloudbox true` works first. If SSH works,
> you are **not** locked out — `cloudbox` (or `devbox`) just rebooted and killed the old
> `mosh-server`. Close the dead tab with **`Ctrl-^ .`** (Ctrl+Shift+6, release, then `.`)
> and run `mosh cloudbox -- tmux new -As main`.

> **IAP is the transport. There is no WARP allowlist rule and there will not be one.**
> `dev-ssh-warp` pinned a Cloudflare WARP egress `/32` that **rotates** — on 2026-09-15 it
> went `104.30.135.170 → 104.28.172.151` and took every forward down at once, while ICMP
> kept working and made the diagnosis misleading. The rule was deleted 2026-09-17 as the
> final step of the IAP cutover (`docs/plans/2026-09-17-iap-tunnel-cutover.md`, PR #545).
> IAP's source range `35.235.240.0/20` never rotates.
>
> So: **direct SSH from a WARP vnet timing out is the designed behaviour, not a lockout.**
> Do not recreate the rule to "fix" it — that reintroduces the exact fragility the cutover
> removed. Go to §1.

---

## 1. Get back in (step-by-step, no AI needed)

The commands below need cloudbox's GCP project, which this public repo does not name. Set it
first. The isolated tunnel config holds it as its default project:

```bash
export CLOUDBOX_GCP_PROJECT="$(CLOUDSDK_CONFIG=~/.config/gcloud-tunnel/config gcloud config get-value project)"
```

If that config is missing or broken, the project id is also recorded in the private
`eng-agent-platform` repo (`docs/cloudbox-gcp.md`), and you can recreate it with:

```bash
CLOUDSDK_CONFIG=~/.config/gcloud-tunnel/config gcloud config set project "$CLOUDBOX_GCP_PROJECT"
```

Work through the sections below in order. Stop as soon as `ssh cloudbox true` succeeds.

### 1.1 Everyday case: Google / SSO session expired overnight or over a weekend

Since 2026-12-24, `cloudbox` IAP SSH authenticates with your Mac's local gcloud Application
Default Credentials (`~/.config/gcloud/application_default_credentials.json`). If your Mac
slept overnight or over a weekend, that credential can expire before `gcloud-reauth-refresh`
renews it.

Check whether local ADC is expired:

```bash
gcloud auth application-default print-access-token >/dev/null && echo OK || echo EXPIRED
```

If it prints `EXPIRED` (or `Reauthentication failed` / `invalid_grant`):

1. **Sign back in interactively on your Mac** (opens your normal browser — no isolated
   Chrome or automation needed):

   ```bash
   gcloud auth application-default login
   ```

   Complete the work SSO / Google sign-in in the browser tab that opens.

2. **Make sure the quota project is still set** (keeps local Vertex billing working):

   ```bash
   gcloud auth application-default set-quota-project "$CLOUDBOX_GCP_PROJECT"
   ```

3. **Test SSH and wake up the background tunnel immediately** (otherwise `cloudbox-dev-tunnel`
   recovers on its own within 60s):

   ```bash
   ssh cloudbox true
   launchctl kickstart -k "gui/$(id -u)/org.nix-community.home.cloudbox-dev-tunnel"
   ```

4. **Reconnect mosh** (if an old mosh tab is stuck, close it with `Ctrl-^ .` first):

   ```bash
   mosh cloudbox -- tmux new -As main
   ```

5. **Keep the hourly refresher happy (optional, once you're back in):**
   - If a macOS alert popped up saying *"gcloud reauth needs you to sign in"*, click
     **"Open sign-in page"** and sign in to your work SSO in the isolated Chrome window;
     the refresher will finish refreshing `cloudbox`'s credentials by itself.
   - Or if you'd rather refresh `cloudbox`'s credentials by hand too, SSH in and run:
     ```bash
     gcloud auth login --no-launch-browser
     gcloud auth application-default login --no-launch-browser
     ```

### 1.2 If local ADC is `OK`, check the Mac's SSH / IAP config

If step 1.1 printed `OK` (or SSH still fails after re-authenticating):

1. **Verify `~/.ssh/config` carries the ADC override ProxyCommand.** `home-switch` does not
   rewrite `~/.ssh/config`. Check that all four `cloudbox*` IAP stanzas have
   `CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE`:

   ```bash
   grep -n CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE ~/.ssh/config
   ```

   If fewer than 4 lines come back, regenerate `~/.ssh/config` from `~/Code/workstation`:

   ```bash
   cd ~/Code/workstation && ./scripts/update-ssh-config.sh
   ssh cloudbox true
   ```

2. **Verify the isolated project config is intact:**

   ```bash
   CLOUDSDK_CONFIG=~/.config/gcloud-tunnel/config gcloud config get-value project
   ```

   If blank, restore it with `CLOUDSDK_CONFIG=~/.config/gcloud-tunnel/config gcloud config set project "$CLOUDBOX_GCP_PROJECT"`.

3. **Check `cloudbox-dev-tunnel`'s error log** if SSH works manually but clipboard/Jenkins
   stay down:

   ```bash
   cat ~/Library/Logs/cloudbox-tunnel.state
   tail -n 30 ~/Library/Logs/cloudbox-dev-tunnel.err.log
   ```

4. **Did you just change an IAM binding?** Propagation takes ~60–90s and a fresh binding
   returns `4033 'not authorized'` until it lands. Wait before chasing a second cause.

### 1.3 Bypass `~/.ssh/config` (direct fallbacks)

If `~/.ssh/config` or the ProxyCommand itself is broken:

1. **Home ISP, WARP off (no IAP at all):** Disconnect Cloudflare WARP while on your home
   network (which is allowlisted directly by `dev-ssh-client`) and connect straight to the
   public IP:

   ```bash
   ssh -o ProxyCommand=none dev@34.24.187.96
   ```

2. **Manual IAP tunnel (any network, WARP on or off):** First run `gcloud auth login` if
   your CLI login is also expired, then open a local port forward and SSH through it:

   ```bash
   gcloud compute start-iap-tunnel cloudbox 22 \
     --local-host-port=localhost:2222 \
     --zone us-east1-b --project "$CLOUDBOX_GCP_PROJECT"
   # In a second terminal:
   ssh -p 2222 dev@localhost
   ```

### 1.4 Emergency break-glass (GCP firewall rollback)

If IAP itself is having a Google-side outage and you are away from home:

```bash
gcloud auth login   # if needed
gcloud compute firewall-rules update default-allow-ssh --no-disabled \
  --project "$CLOUDBOX_GCP_PROJECT"
ssh -o ProxyCommand=none dev@34.24.187.96
```

This re-enables SSH from `0.0.0.0/0` (the GCP control plane is unaffected by a data-plane
lockout). **Re-disable it once you are done:**

```bash
gcloud compute firewall-rules update default-allow-ssh --disabled \
  --project "$CLOUDBOX_GCP_PROJECT"
```

---

## 2. Do not narrow `allow-mosh`

`allow-mosh` permits `udp:60000-61000` from `0.0.0.0/0`, and that is **deliberate**. It
looks like an oversight during any security review. It is not.

The company's dedicated Zero Trust egress IP applies to **TCP only**. Mosh's UDP egresses from
Cloudflare's *shared* WARP pool instead — measured at `104.28.165.70` on 2026-09-13, an
address that is neither stable nor allowlistable. Narrowing this rule breaks mosh roaming
across WARP toggles, which is a hard requirement.

It is also not costing us anything. SCC External Exposure scans a fixed **TCP** baseline
(22/23/3389, web ports, DB ports, k8s, dev tools) and **no UDP at all**, which is why this
rule sat at `0.0.0.0/0` for weeks without ever producing a finding.

---

## 3. The rules

GCP project `$CLOUDBOX_GCP_PROJECT` (see §1), network `default`. Verified against the live project
2026-09-20; re-read rather than trusting this table if it matters:

```bash
gcloud compute firewall-rules list --project="$CLOUDBOX_GCP_PROJECT" \
  --format='table(name,disabled,priority,sourceRanges.list(),targetTags.list(),
                  allowed[].map().firewall_rule().list(),logConfig.enable)'
```

| Rule | Allow | Source | Target tag | Pri | Logs |
|---|---|---|---|---|---|
| `dev-ssh-client` | `tcp:22`, `udp:60000-61000` | `147.185.152.0/21` (home ISP, Honest Networks) | `dev-ssh` | 900 | on |
| `dev-ssh-iap` | `tcp:22` | `35.235.240.0/20` | `dev-ssh` | 900 | on |
| `allow-iap-ssh` | `tcp:22` | `35.235.240.0/20` | **none** | 900 | on |
| `allow-mosh` | `udp:60000-61000` | `0.0.0.0/0` | **none** | 1000 | off |
| `default-allow-ssh` | `tcp:22` | `0.0.0.0/0` | none | 65534 | **DISABLED** |

There was a sixth rule, `dev-ssh-warp`, pinned to a Cloudflare WARP dedicated egress `/32`.
It was deleted 2026-09-17 by the IAP cutover and **is not coming back** — see the note at
the top.

Three of these are load-bearing in non-obvious ways:

- **`allow-iap-ssh` is untagged and network-wide on purpose.** It duplicates `dev-ssh-iap`
  so that IAP break-glass still works if the instance loses its `dev-ssh` tag. Do not
  "deduplicate" it.
- **`dev-ssh-client` is the only non-IAP way in.** Now that the WARP rule is gone, this
  home-ISP range is what `cloudbox-tunnel-direct` and §1.3 rely on when IAP is down. It
  looks like a leftover of the old pinned-IP scheme. It is not — keep it.
- **`default-allow-ssh` is disabled, not deleted.** That is what makes step 1.4 a one-liner.
  Delete it only after about a week of stable operation.

Instance: `cloudbox`, zone `us-east1-b`, tag `dev-ssh`, external IP `34.24.187.96`.

---

## 4. Which network you are on no longer matters

Since the cutover, every routine path goes through IAP, so the old per-vnet table is moot —
the answer is the same from everywhere:

| From | SSH / scp / tunnels | Mosh |
|---|---|---|
| Any network, WARP on or off | via IAP ProxyCommand (`~/.ssh/config`) | works |
| Home ISP, WARP off | also works direct (`dev-ssh-client`) — the IAP-outage fallback | works |

**Direct SSH to `34.24.187.96` from a WARP vnet does not work and is not meant to.** No
WARP egress, dedicated or pooled, is allowlisted.

Mosh is the one place a raw path still exists, and it is fine: the bootstrap is TCP:22
through the IAP ProxyCommand like everything else, while the UDP data packets go direct to
the instance IP under `allow-mosh` — which is why §2 says not to narrow that rule.

---

## 5. Open actions (human)

1. ~~**Rotate the IAP tunnel service-account key before 2026-12-16T22:32:47Z.**~~ Superseded
   2026-12-24: org policies `constraints/iam.disableServiceAccountKeyUpload` and
   `constraints/iam.disableServiceAccountKeyCreation` prevent rotating the SA key. IAP now
   authenticates via the Mac's local ADC (`CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE`), kept
   fresh locally by `gcloud-reauth-refresh` (`mac-adc` runs before any SSH).

2. **Decide whether to delete `default-allow-ssh`.** It has been disabled, not deleted,
   since 2026-09-13 specifically so §1.4 stays a one-liner. Week-long firewall logs to
   2026-09-20 show SSH arriving only over IAP (48 hits) and from the home ISP range (2
   hits). Deleting it removes the break-glass in §1.4, so it is a real trade, not cleanup.
