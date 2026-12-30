#!/usr/bin/env bash
# Update local SSH config with devbox and cloudbox IPs, and the gamebox entry
set -euo pipefail

SSH_CONFIG="$HOME/.ssh/config"
KNOWN_HOSTS="$HOME/.ssh/known_hosts"

# --- Helpers ---

upsert_block() {
    local marker_start="$1"
    local marker_end="$2"
    local block="$3"
    local tmp

    mkdir -p "$(dirname "$SSH_CONFIG")"
    touch "$SSH_CONFIG"
    tmp="$(mktemp "${SSH_CONFIG}.tmp.XXXXXX")"
    {
        awk -v s="$marker_start" -v e="$marker_end" '
            $0 == s { skip = 1; next }
            $0 == e { skip = 0; next }
            !skip { print }
        ' "$SSH_CONFIG"
        printf '\n%s\n' "$block"
    } > "$tmp"
    chmod 600 "$tmp"
    mv "$tmp" "$SSH_CONFIG"
}

# Prepend a managed block at the very top of ~/.ssh/config. Required for
# `IgnoreUnknown UseKeychain`, which OpenSSH evaluates top-to-bottom BEFORE
# any `UseKeychain yes` line in the unmanaged section of ~/.ssh/config.
prepend_block() {
    local marker_start="$1"
    local marker_end="$2"
    local block="$3"
    local tmp

    mkdir -p "$(dirname "$SSH_CONFIG")"
    touch "$SSH_CONFIG"
    tmp="$(mktemp "${SSH_CONFIG}.tmp.XXXXXX")"
    {
        printf '%s\n\n' "$block"
        awk -v s="$marker_start" -v e="$marker_end" '
            $0 == s { skip = 1; next }
            $0 == e { skip = 0; next }
            !skip { print }
        ' "$SSH_CONFIG"
    } > "$tmp"
    chmod 600 "$tmp"
    mv "$tmp" "$SSH_CONFIG"
}

# Emit `HostKeyAlgorithms ssh-mldsa44-ed25519` ONLY when:
#   1) ~/.ssh/known_hosts already has an ssh-mldsa44-ed25519 entry for target, AND
#   2) /usr/bin/ssh (if present, e.g. on macOS) also recognises ssh-mldsa44-ed25519.
# OpenSSH validates HostKeyAlgorithms names across the ENTIRE config file on parse
# (regardless of which Host block matches), so emitting an unknown algorithm name
# into ~/.ssh/config would break every /usr/bin/ssh caller on macOS. When
# /usr/bin/ssh lacks ML-DSA, Nix-ssh tunnels pin HostKeyAlgorithms via `-o` instead.
hostkey_pin_line() {
    local target="$1"
    local found=""
    local sys_algs=""
    if [ -x /usr/bin/ssh ]; then
        sys_algs="$(/usr/bin/ssh -Q HostKeyAlgorithms 2>/dev/null || true)"
        if ! grep -qx 'ssh-mldsa44-ed25519' <<<"$sys_algs"; then
            printf '    # HostKeyAlgorithms ssh-mldsa44-ed25519  (omitted in shared config: /usr/bin/ssh lacks ML-DSA; Nix tunnels pin via -o)'
            return 0
        fi
    fi
    if [ -r "$KNOWN_HOSTS" ]; then
        found="$(ssh-keygen -F "$target" -f "$KNOWN_HOSTS" 2>/dev/null || true)"
    fi
    if grep -q 'ssh-mldsa44-ed25519' <<<"$found"; then
        printf '    HostKeyAlgorithms ssh-mldsa44-ed25519'
    else
        echo "Note: $KNOWN_HOSTS has no ssh-mldsa44-ed25519 entry for $target yet; skipping HostKeyAlgorithms pin until seeded" >&2
        printf '    # HostKeyAlgorithms ssh-mldsa44-ed25519  (pending: add ssh-mldsa44-ed25519 key for %s to ~/.ssh/known_hosts and re-run)' "$target"
    fi
}

# --- Nix OpenSSH compatibility (must sit at top of ~/.ssh/config) ---

NIX_COMPAT_START="# BEGIN nix-openssh-compat managed block"
NIX_COMPAT_END="# END nix-openssh-compat managed block"
NIX_COMPAT_BLOCK=$(cat <<EOB
$NIX_COMPAT_START
# Nix OpenSSH 10.6p2 does not recognise Apple's UseKeychain directive; ignoring
# it here keeps both Nix ssh and /usr/bin/ssh working against one ~/.ssh/config.
IgnoreUnknown UseKeychain
$NIX_COMPAT_END
EOB
)
prepend_block "$NIX_COMPAT_START" "$NIX_COMPAT_END" "$NIX_COMPAT_BLOCK"

# --- Devbox (Hetzner) ---

DEVBOX_MARKER_START="# BEGIN devbox managed block"
DEVBOX_MARKER_END="# END devbox managed block"

DEVBOX_IP=$(hcloud server ip devbox 2>/dev/null) || true
if [ -z "$DEVBOX_IP" ] && [ -f "$SSH_CONFIG" ]; then
    DEVBOX_IP=$(awk '/Host devbox$/{flag=1; next} flag && /HostName/{print $2; exit}' "$SSH_CONFIG" 2>/dev/null || true)
fi
if [ -z "$DEVBOX_IP" ]; then
    echo "Warning: Could not get IP for devbox (hcloud not configured and no existing SSH config entry)"
    echo "Skipping devbox block"
fi

if [ -n "$DEVBOX_IP" ]; then
    DEVBOX_HOSTKEY_PIN="$(hostkey_pin_line "$DEVBOX_IP")"
    read -r -d '' DEVBOX_BLOCK << EOF || true
$DEVBOX_MARKER_START
Host devbox
    HostName $DEVBOX_IP
    User dev
    IdentityFile ~/.ssh/id_mldsa44_ed25519
    IdentityFile ~/.ssh/id_ed25519
$DEVBOX_HOSTKEY_PIN
    # No ForwardAgent: nothing on devbox needs this Mac's SSH identity, so
    # lending it out bought nothing and risked a devbox compromise
    # authenticating as you against OTHER hosts. Verified 2026-09-12: devbox's
    # known_hosts contains only github.com and has not changed since
    # 2026-01-15; it reaches GitHub with its own sops-deployed key under
    # \`IdentitiesOnly yes\` (which ignores a forwarded agent anyway); commit
    # signing uses an on-disk key, not an agent. The line dated from this
    # file's FIRST commit (4cfef74), alongside a since-deleted GPG socket
    # forward, and predated the sops GitHub key by ~16 hours -- i.e. it was
    # plausibly load-bearing for one afternoon in January and residue after.
    # Same reasoning as the deliberate omission on \`cloudbox-chart\` below.
    # If you ever genuinely need it for a one-off, \`ssh -A devbox\`.
    ServerAliveInterval 60
    ServerAliveCountMax 3
    # Chrome DevTools Protocol (one port per project, each needs its own Chrome instance)
    RemoteForward 9222 localhost:9222
    # NOTE: RemoteForward 9223 (Chrome DevTools for the isolated gcloud profile)
    # was deliberately REMOVED. It let a remote host drive a local browser that
    # holds a live SSO session, unauthenticated, at any hour -- and those hosts
    # run agents with shell access. The gcloud reauth that needed it now runs
    # from the Mac outward (users/dev/home.darwin.nix, gcloud-reauth-refresh),
    # so nothing remote needs a handle on a browser here. Do not re-add it.
    # 9222 stays, deliberately, though it is NOT a lower-risk profile: it is the
    # always-on agent Chrome (agent-chrome in home.darwin.nix), and its 1Password
    # unlocks with the desktop app. The human accepted that exposure 2026-11-23.
    # chatgpt-relay tunnel (ask-question CLI)
    RemoteForward 3033 localhost:3033

Host devbox-tunnel
    HostName $DEVBOX_IP
    User dev
    IdentityFile ~/.ssh/id_mldsa44_ed25519
    IdentityFile ~/.ssh/id_ed25519
$DEVBOX_HOSTKEY_PIN
    # No ForwardAgent -- see the \`Host devbox\` block above.
    ServerAliveInterval 60
    ServerAliveCountMax 3
    # Development tunnels (see troubleshooting-nixos-host skill for details)
    LocalForward 4000 localhost:4000
    LocalForward 4003 localhost:4003
    LocalForward 4005 localhost:4005
    LocalForward 4173 localhost:4173
    LocalForward 1455 localhost:1455
    # call-copilot cockpit (johnnymo87/call-copilot). Open it in the Mac browser
    # as exactly http://127.0.0.1:8740, not localhost: 127.0.0.1 is the app's
    # canonical origin (its Origin check rejects anything else), and loopback is
    # a secure context, so getUserMedia (the mic) works without TLS.
    LocalForward 8740 127.0.0.1:8740
    # Chrome DevTools Protocol (one port per project, each needs its own Chrome instance)
    RemoteForward 9222 localhost:9222
    # NOTE: RemoteForward 9223 (Chrome DevTools for the isolated gcloud profile)
    # was deliberately REMOVED. It let a remote host drive a local browser that
    # holds a live SSO session, unauthenticated, at any hour -- and those hosts
    # run agents with shell access. The gcloud reauth that needed it now runs
    # from the Mac outward (users/dev/home.darwin.nix, gcloud-reauth-refresh),
    # so nothing remote needs a handle on a browser here. Do not re-add it.
    # 9222 stays, deliberately, though it is NOT a lower-risk profile: it is the
    # always-on agent Chrome (agent-chrome in home.darwin.nix), and its 1Password
    # unlocks with the desktop app. The human accepted that exposure 2026-11-23.
    # chatgpt-relay tunnel (ask-question CLI)
    RemoteForward 3033 localhost:3033
    # gclpr clipboard (remote copy/paste to macOS)
    RemoteForward 2850 127.0.0.1:2850
$DEVBOX_MARKER_END
EOF

    upsert_block "$DEVBOX_MARKER_START" "$DEVBOX_MARKER_END" "$DEVBOX_BLOCK"
    echo "Devbox IP: $DEVBOX_IP"
fi

# --- Cloudbox (GCP) ---

CLOUDBOX_MARKER_START="# BEGIN cloudbox managed block"
CLOUDBOX_MARKER_END="# END cloudbox managed block"

# --- IAP transport for cloudbox ---
#
# Every cloudbox host block reaches sshd through an IAP TCP forwarding tunnel
# rather than dialling the public IP directly. This exists because the direct
# path was gated by a GCP firewall rule pinned to this Mac's Cloudflare WARP
# egress /32, and that egress ROTATES -- when it did, gclpr (2850), Chrome CDP
# (9222/9223), chatgpt-relay (3033) and the Jenkins forward (8443) all went down
# together, while ICMP kept answering because default-allow-icmp is 0.0.0.0/0.
# IAP's source range (35.235.240.0/20) is fixed, so source IP stops mattering.
#
# Authenticated by the Mac's local gcloud Application Default Credentials
# (CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE -> application_default_credentials.json),
# NOT by the legacy tunnel service-account key: GCP org policies
# (constraints/iam.disableServiceAccountKeyUpload and ...KeyCreation) now block
# rotating the 90-day SA key, and `gcloud-reauth-refresh` keeps the Mac's local
# ADC fresh directly on the Mac (before any SSH to cloudbox, so there is no
# circular dependency).
#
# CLOUDSDK_CONFIG stays pinned to the isolated ~/.config/gcloud-tunnel/config so
# [core] project for cloudbox stays independent of normal `gcloud config set
# project` usage -- and so the org-identifying project name stays out of this
# public repo.
#
# `--listen-on-stdin` is a HIDDEN flag -- it is absent from `gcloud compute
# start-iap-tunnel --help` on 537.0.0, but it is real and is what `gcloud
# compute ssh --tunnel-through-iap` uses internally. Verified working here.
# Without it you would need a listening port plus nc, which races on startup.
#
# The gcloud path is a profile symlink, deliberately NOT the /nix/store path it
# points at: a store path baked into ~/.ssh/config would be garbage-collected
# out from under the tunnel on the next GC.
#
# Which profile depends on how home-manager is installed. Standalone (the Mac
# since the 2026-10-30 migration, docs/plans/2026-10-30-mac-standalone-home-manager.md)
# puts it in ~/.nix-profile; the old nix-darwin-module install put it in
# /etc/profiles/per-user/$USER, which the migration DELETES -- so a ~/.ssh/config
# generated before it must be regenerated after `home-switch`, or every IAP
# cloudbox block (and with it the cloudbox tunnels) breaks.
GCLOUD_BIN=""
for cand in "$HOME/.nix-profile/bin/gcloud" ${USER:+"/etc/profiles/per-user/$USER/bin/gcloud"}; do
    if [ -x "$cand" ]; then GCLOUD_BIN="$cand"; break; fi
done
if [ -z "$GCLOUD_BIN" ]; then
    GCLOUD_BIN="$HOME/.nix-profile/bin/gcloud"
    echo "Warning: gcloud not found in ~/.nix-profile or /etc/profiles/per-user/${USER:-<user>};"
    echo "         emitting $GCLOUD_BIN anyway. Run home-switch, then re-run this script."
fi
IAP_CONFIG="$HOME/.config/gcloud-tunnel/config"
IAP_ADC="$HOME/.config/gcloud/application_default_credentials.json"
IAP_PROXY="    ProxyCommand env CLOUDSDK_CONFIG=$IAP_CONFIG CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE=$IAP_ADC $GCLOUD_BIN compute start-iap-tunnel cloudbox 22 --listen-on-stdin --zone=us-east1-b"

if [ ! -d "$IAP_CONFIG" ]; then
    echo "Warning: $IAP_CONFIG missing -- isolated cloudbox GCP project config is not set up on this machine."
    echo "         Run: CLOUDSDK_CONFIG=$IAP_CONFIG gcloud config set project <cloudbox-gcp-project>"
    echo "         Emitting cloudbox blocks WITHOUT the IAP ProxyCommand; they will only work"
    echo "         from an allowlisted source IP. See docs/runbooks/cloudbox-ssh-lockout.md."
    IAP_PROXY="    # ProxyCommand omitted: $IAP_CONFIG did not exist when this was generated"
fi

CLOUDBOX_IP=""
if [ -d "$IAP_CONFIG" ] && [ -f "$IAP_ADC" ]; then
    CLOUDBOX_IP=$(env CLOUDSDK_CONFIG="$IAP_CONFIG" CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE="$IAP_ADC" \
        "$GCLOUD_BIN" compute instances describe cloudbox \
        --zone=us-east1-b \
        --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null) || true
fi
if [ -z "$CLOUDBOX_IP" ]; then
    CLOUDBOX_IP=$(gcloud compute instances describe cloudbox \
        --zone=us-east1-b \
        --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null) || true
fi
if [ -z "$CLOUDBOX_IP" ] && [ -f "$SSH_CONFIG" ]; then
    # Match `Host cloudbox` with or without the trailing IP alias -- the block
    # emitted below is `Host cloudbox <IP>` (for mosh; see there), and anchoring
    # on `cloudbox$` would stop matching the file this very script writes,
    # silently disabling IP rediscovery exactly when gcloud auth has expired and
    # this fallback is the only thing left.
    CLOUDBOX_IP=$(awk '/^Host cloudbox( |$)/{flag=1; next} flag && /HostName/{print $2; exit}' "$SSH_CONFIG" 2>/dev/null || true)
fi
if [ -z "$CLOUDBOX_IP" ]; then
    echo "Warning: Could not get IP for cloudbox (gcloud not configured and no existing SSH config entry)"
    echo "Skipping cloudbox block"
fi

# Jenkins hostname for the cloudbox RemoteForward below. Org-identifying, so it
# lives in the Keychain (service `jenkins-host`), never in this file. When the
# entry is absent the forward is simply omitted and the tunnel still comes up.
JENKINS_HOST=$(/usr/bin/security find-generic-password -s jenkins-host -w 2>/dev/null) || true
if [ -n "$JENKINS_HOST" ]; then
    JENKINS_FORWARD="    RemoteForward 8443 ${JENKINS_HOST}:443"
else
    echo "Warning: Keychain entry jenkins-host missing; omitting the Jenkins RemoteForward (reading-jenkins-builds skill)"
    JENKINS_FORWARD="    # RemoteForward 8443 <jenkins-host>:443  (Keychain entry jenkins-host was missing when this was generated)"
fi

if [ -n "$CLOUDBOX_IP" ]; then
    CLOUDBOX_HOSTKEY_PIN="$(hostkey_pin_line "$CLOUDBOX_IP")"
    read -r -d '' CLOUDBOX_BLOCK << EOF || true
$CLOUDBOX_MARKER_START
# The IP literal is a deliberate second pattern, not redundancy. \`mosh\` under
# --experimental-remote-ip=local (which the \`mosh\` alias forces; see
# home.darwin.nix) REWRITES the host to the literal IP before exec'ing ssh, so a
# block keyed only on the name would be skipped and mosh would silently take the
# unproxied direct path -- the exact fragility this cutover removes.
Host cloudbox $CLOUDBOX_IP
    HostName $CLOUDBOX_IP
    User dev
    IdentityFile ~/.ssh/id_mldsa44_ed25519
    IdentityFile ~/.ssh/id_ed25519
$CLOUDBOX_HOSTKEY_PIN
    ForwardAgent yes
    ServerAliveInterval 60
    ServerAliveCountMax 3
$IAP_PROXY
    # Pin the host identity to the IP no matter which of the two patterns above
    # was used to get here, so every spelling shares one known_hosts entry.
    HostKeyAlias $CLOUDBOX_IP
    # Chrome DevTools Protocol (one port per project, each needs its own Chrome instance)
    RemoteForward 9222 localhost:9222
    # NOTE: RemoteForward 9223 (Chrome DevTools for the isolated gcloud profile)
    # was deliberately REMOVED. It let a remote host drive a local browser that
    # holds a live SSO session, unauthenticated, at any hour -- and those hosts
    # run agents with shell access. The gcloud reauth that needed it now runs
    # from the Mac outward (users/dev/home.darwin.nix, gcloud-reauth-refresh),
    # so nothing remote needs a handle on a browser here. Do not re-add it.
    # 9222 stays, deliberately, though it is NOT a lower-risk profile: it is the
    # always-on agent Chrome (agent-chrome in home.darwin.nix), and its 1Password
    # unlocks with the desktop app. The human accepted that exposure 2026-11-23.
    # chatgpt-relay tunnel (ask-question CLI)
    RemoteForward 3033 localhost:3033

# IAP is the default transport; \`cloudbox-tunnel-direct\` is the same tunnel
# dialled straight at the public IP, kept as a fallback for a Google-side IAP
# outage. It only works from a source the firewall still allows -- today that is
# the home ISP range (dev-ssh-client), i.e. WARP off -- so it is a real but
# conditional escape hatch, not an equivalent path. The tunnel LaunchAgent
# alternates between the two after repeated failures (home.darwin.nix).
#
# The ProxyCommand sits in its OWN stanza so the two hosts can SHARE the single
# forward list below. ssh takes the first value it obtains for each option, so
# cloudbox-tunnel picks up the proxy here and cloudbox-tunnel-direct does not,
# while both then inherit one copy of the forwards. Duplicating that list would
# let the two drift, and a forward that exists on only one path fails as a
# mystery on whichever path nobody tested.
Host cloudbox-tunnel
$IAP_PROXY

Host cloudbox-tunnel cloudbox-tunnel-direct
    HostName $CLOUDBOX_IP
    User dev
    IdentityFile ~/.ssh/id_mldsa44_ed25519
    IdentityFile ~/.ssh/id_ed25519
$CLOUDBOX_HOSTKEY_PIN
    ForwardAgent yes
    ServerAliveInterval 60
    ServerAliveCountMax 3
    HostKeyAlias $CLOUDBOX_IP
    # mcp-remote OAuth callback (Atlassian instance)
    # Note: LocalForward 1455 (OpenCode OAuth) is owned exclusively by
    # devbox-tunnel; duplicating it here clashes under ExitOnForwardFailure.
    LocalForward 3334 localhost:3334
    # Chrome DevTools Protocol (one port per project, each needs its own Chrome instance)
    RemoteForward 9222 localhost:9222
    # NOTE: RemoteForward 9223 (Chrome DevTools for the isolated gcloud profile)
    # was deliberately REMOVED. It let a remote host drive a local browser that
    # holds a live SSO session, unauthenticated, at any hour -- and those hosts
    # run agents with shell access. The gcloud reauth that needed it now runs
    # from the Mac outward (users/dev/home.darwin.nix, gcloud-reauth-refresh),
    # so nothing remote needs a handle on a browser here. Do not re-add it.
    # 9222 stays, deliberately, though it is NOT a lower-risk profile: it is the
    # always-on agent Chrome (agent-chrome in home.darwin.nix), and its 1Password
    # unlocks with the desktop app. The human accepted that exposure 2026-11-23.
    # chatgpt-relay tunnel (ask-question CLI)
    RemoteForward 3033 localhost:3033
    # gclpr clipboard (remote copy/paste to macOS)
    RemoteForward 2850 127.0.0.1:2850
    # Jenkins over this Mac's VPN session. cloudbox's loopback :443 proxies to
    # this port and its /etc/hosts maps the Jenkins hostname -> 127.0.0.1
    # (hosts/cloudbox/configuration.nix, jenkins-mac-proxy). The destination is
    # dialled per-connection, so this line cannot fail the tunnel at startup
    # even when the VPN is not yet up. Keep it OUT of \`Host cloudbox\` above: an
    # interactive login holding 8443 would kill the tunnel on its next restart
    # (ExitOnForwardFailure). Hostname from Keychain \`jenkins-host\`; see the
    # reading-jenkins-builds skill. Bead workstation-h559.
$JENKINS_FORWARD

# On-demand reverse SSH: opens cloudbox 127.0.0.1:2222 -> Mac :22 ONLY while a
# human runs \`ssh cloudbox-cutover\` from the Mac. This is the intentional
# channel for remote-driven cutovers / darwin-rebuild.
#
# SECURITY (2026-07): the RemoteForward 2222 used to live in the always-on
# \`cloudbox-tunnel\` block (driven by the cloudbox-dev-tunnel LaunchAgent),
# which meant a compromised public-IP cloudbox could \`ssh mac '<cmd>'\` at any
# time, unattended. It now lives here in a manual-only host so the reverse shell
# exists only during an operator-initiated window. Bringing it up still gives a
# full shell as your macOS user, so keep the window short; unattended root is separately
# disabled (see hosts/Y0FMQX93RR-2/configuration.nix enableUnattendedRemoteRoot)
# and durable revocation of the cloudbox key is a JumpCloud-console action.
Host cloudbox-cutover
    HostName $CLOUDBOX_IP
    User dev
    IdentityFile ~/.ssh/id_mldsa44_ed25519
    IdentityFile ~/.ssh/id_ed25519
$CLOUDBOX_HOSTKEY_PIN
    ForwardAgent yes
    ServerAliveInterval 60
    ServerAliveCountMax 3
$IAP_PROXY
    HostKeyAlias $CLOUDBOX_IP
    RemoteForward 2222 127.0.0.1:22

# On-demand tunnel host for socket-activated forwards to cloudbox (used by
# \`cloudbox-grafana-tunnel\` in users/dev/home.darwin.nix to reach cloudbox's
# loopback :3000 via \`ssh -W\` at http://127.0.0.1:3001 on the Mac).
#
# Kept separate from \`cloudbox-tunnel\` so its ControlMaster is never coupled
# to the always-on tunnel (gclpr, chatgpt-relay, Jenkins). No ForwardAgent:
# this host exists only to carry \`ssh -W\` forwards.
Host cloudbox-chart
    HostName $CLOUDBOX_IP
    User dev
    IdentityFile ~/.ssh/id_mldsa44_ed25519
    IdentityFile ~/.ssh/id_ed25519
$CLOUDBOX_HOSTKEY_PIN
    ServerAliveInterval 60
    ServerAliveCountMax 3
$IAP_PROXY
    HostKeyAlias $CLOUDBOX_IP
    # ControlMaster=no is load-bearing: it REUSES the socket at ControlPath
    # created out-of-band by \`cloudboxChartForward\`, and refuses to create one
    # from inside the inetd \`ssh -W\` process (which would inherit the browser's
    # socket and wedge cold page loads).
    ControlMaster no
    ControlPath ~/.ssh/cm-chart-%r@%h:%p
$CLOUDBOX_MARKER_END
EOF

    upsert_block "$CLOUDBOX_MARKER_START" "$CLOUDBOX_MARKER_END" "$CLOUDBOX_BLOCK"
    echo "Cloudbox IP: $CLOUDBOX_IP"
fi

# --- Gamebox (physical gaming PC, reached over Tailscale) ---
#
# No IP lookup: the box moves between home and office, so it is addressed
# by its Tailscale MagicDNS name, which the Tailscale app resolves on any
# network. Requires the Mac to be logged in to the same tailnet.

GAMEBOX_MARKER_START="# BEGIN gamebox managed block"
GAMEBOX_MARKER_END="# END gamebox managed block"

GAMEBOX_HOSTKEY_PIN="$(hostkey_pin_line "gamebox")"
GAMEBOX_BLOCK=$(cat <<EOB
$GAMEBOX_MARKER_START
Host gamebox
    HostName gamebox
    User dev
    IdentityFile ~/.ssh/id_mldsa44_ed25519
    IdentityFile ~/.ssh/id_ed25519
$GAMEBOX_HOSTKEY_PIN
    ServerAliveInterval 30

# Held open by the gamebox-dev-tunnel LaunchAgent (users/dev/home.darwin.nix).
# gclpr only (copy, paste, open URL): no 9222 (Chrome) or 3033 (chatgpt-relay) from this host.
Host gamebox-tunnel
    HostName gamebox
    User dev
    IdentityFile ~/.ssh/id_mldsa44_ed25519
    IdentityFile ~/.ssh/id_ed25519
$GAMEBOX_HOSTKEY_PIN
    ServerAliveInterval 60
    ServerAliveCountMax 3
    # gclpr clipboard (remote copy/paste to macOS)
    RemoteForward 2850 127.0.0.1:2850
$GAMEBOX_MARKER_END
EOB
)

upsert_block "$GAMEBOX_MARKER_START" "$GAMEBOX_MARKER_END" "$GAMEBOX_BLOCK"
echo "Gamebox: via Tailscale (MagicDNS name 'gamebox')"
