# macOS-specific home-manager configuration
# Contains Darwin-only scripts, aliases, and settings
{ config, pkgs, lib, localPkgs, assetsPath, isDarwin, projects, honkPkg, ... }:

let
  # The same package users/dev/goose-config.nix puts on PATH. Its own name:
  # `pkgs.goose` in nixpkgs is the pressly/goose database migration tool.
  gooseCli = pkgs.callPackage ../../pkgs/goose { };
  pythonWithWebsockets = pkgs.python3.withPackages (ps: [ ps.websockets ]);
  servePool = (import ./serve-pool.nix).forHost.darwin;
  # pigeon-odrg: rebuild better-sqlite3 at start if a switch changed the
  # daemon's Node ABI. See ./pigeon-native-check.nix.
  pigeonNativeCheck = import ./pigeon-native-check.nix {
    inherit pkgs;
    repo = "${config.home.homeDirectory}/Code/pigeon";
    # The Command Line Tools in /usr/bin (on the agent's PATH) build it.
    buildTools = [ ];
  };
  routingDbPath = "/Users/jonathan.mohrbacher/Code/pigeon/packages/daemon/data/pigeon-daemon.db";

  # frontdoor darwin convergence (workstation-r7uh) -- the opaque single-port
  # reverse proxy for the serve pool. Same callPackage cloudbox
  # (hosts/cloudbox/configuration.nix, a SYSTEM service) and devbox
  # (users/dev/home.devbox.nix, a systemd.user service) use; here it is a
  # launchd agent, because that is what darwin's pool is.
  #
  # WHY: darwin was the LAST doorless host, and Phase 9 made that fatal rather
  # than merely inconsistent. Every shipped consumer defaults
  # FRONTDOOR_URL=http://127.0.0.1:4700 (home.base.nix:1428,
  # pkgs/opencode-launch, pkgs/oc-pool-attach, pkgs/oc-auto-attach), and on
  # darwin nothing listened there. The symptom found in the wild was
  # oc-auto-attach polling GET :4700/session/<id>, classifying the connect
  # refusal (HTTP 000) as a TRANSIENT wait rather than an absent door, and
  # burning its full 30s window before reporting "session not ready after 30s"
  # -- about a session that was perfectly healthy on :4096. The attach target
  # itself (`opencode attach $FRONTDOOR_URL`) and opencode-launch's front-door
  # health check were broken the same way, silently, since Phase 9.
  #
  # The alternative considered and rejected was a host-conditional
  # FRONTDOOR_URL default (darwin -> the :4096 anchor). That would have to be
  # repeated in four packages, and it preserves the doorless-host class this
  # repo has been retiring one host at a time. devbox hit this exact bug and
  # fixed it by deploying the door (home.devbox.nix:26-30); the disposition
  # table calls convergence "a named successor decision, not an omission"
  # (docs/plans/2026-07-26-phase9-consumer-disposition.md §D). This is that
  # successor decision for darwin.
  opencode-frontdoor = pkgs.callPackage ../../pkgs/opencode-frontdoor { };

  # Shared canary alert helper (pigeon /alert -> Slack #alerts), same package
  # cloudbox and devbox use. Shipping the drift DETECTOR without the
  # ESCALATION half is a known, twice-repeated failure here: cloudbox
  # 2026-07-24 and devbox 2026-07-29/30 each logged drift for hours into a log
  # nobody reads while every mutating request failed. Do not split them.
  driftAlert = pkgs.callPackage ../../pkgs/opencode-drift-alert { };

  # launchd label for a home-manager agent, as bootstrapped into
  # ~/Library/LaunchAgents. Used by the canary to restart the door and to read
  # back the plist launchd would start it from.
  frontdoorLabel = "org.nix-community.home.opencode-frontdoor";
  frontdoorPlist = "${config.home.homeDirectory}/Library/LaunchAgents/${frontdoorLabel}.plist";

  # Keepalive loop behind the tunnel LaunchAgents.
  #
  # `fallbackHost` is an alternate ssh host alias for the SAME tunnel on a
  # different transport. cloudbox reaches sshd through an IAP ProxyCommand; if
  # that keeps failing we alternate to the direct-to-public-IP alias, so a
  # Google-side IAP outage degrades instead of taking the tunnel down. devbox
  # has one transport and passes nothing.
  #
  # `iapConfig` is the isolated CLOUDSDK_CONFIG holding the tunnel service
  # account, used only to tell an expired/broken credential apart from a network
  # or transport fault.
  #
  # Failures are CLASSIFIED because the previous version could not say why it was
  # retrying, and the outage that motivated this work (a rotated WARP egress IP
  # silently blackholing the direct path) looked identical in the log to a laptop
  # sleep. Nobody noticed for hours -- it surfaced as "copy-paste is broken".
  # Hence also the notification: a tunnel that is down and not coming back should
  # say so rather than retry into an unwatched log forever.
  # Socket-activated forward over the `cloudbox-chart` ssh host block, used by
  # cloudbox-grafana-tunnel (:3001). The ControlMaster (ControlPath
  # ~/.ssh/cm-chart-*) is created out of band here rather than by the forwarding
  # ssh itself: under inetd, the forwarding ssh's stdio IS the browser's socket,
  # and a ControlPersist master forked from it inherits that socket and wedges
  # cold page loads. That ControlPath is deliberately NOT shared with the
  # always-on cloudbox-tunnel: coupling them made a stale leftover able to take
  # the tunnel's multiplexing down with it.
  #
  # The mkdir lock serializes master creation. Without it, two cold connections
  # (a browser's parallel requests, or both agents at once) both pass `-O check`
  # during the 2-3s IAP handshake; the loser gets "ControlSocket ... already
  # exists, disabling multiplexing", carries on as a plain `-N -f` session, and
  # daemon() lets it (and its gcloud) outlive launchd's cleanup indefinitely.
  # A lock older than a minute is a dead holder's and is broken; a waiter that
  # times out proceeds without creating a master (the -W below still works,
  # just without multiplexing).
  cloudboxChartForward = remotePort: ''
    ssh="${pkgs.openssh}/bin/ssh"
    nix_sock="${config.home.homeDirectory}/.ssh/nix-agent.sock"
    if [ -S "$nix_sock" ]; then
      _loaded=$(SSH_AUTH_SOCK="$nix_sock" ${pkgs.openssh}/bin/ssh-add -l 2>/dev/null || true)
      case "$_loaded" in
        *MLDSA44-ED25519*) export SSH_AUTH_SOCK="$nix_sock" ;;
      esac
    fi
    host=cloudbox-chart
    _hk_opt=""
    _hk_alias=$("$ssh" -o IgnoreUnknown=UseKeychain -G "$host" 2>/dev/null | ${pkgs.gawk}/bin/awk '$1=="hostkeyalias" && $2!="none"{print $2; exit} $1=="hostname"{h=$2} END{if(h) print h}' | head -n 1)
    if [ -n "$_hk_alias" ] && [ -r "${config.home.homeDirectory}/.ssh/known_hosts" ]; then
      _kh=$(${pkgs.openssh}/bin/ssh-keygen -F "$_hk_alias" -f "${config.home.homeDirectory}/.ssh/known_hosts" 2>/dev/null || true)
      case "$_kh" in
        *ssh-mldsa44-ed25519*) _hk_opt="ssh-mldsa44-ed25519" ;;
      esac
    fi
    lock="${config.home.homeDirectory}/.ssh/cm-chart.lock"
    if ! "$ssh" -O check "$host" >/dev/null 2>&1; then
      got=0
      i=0
      while [ "$i" -lt 45 ]; do
        if mkdir "$lock" 2>/dev/null; then got=1; break; fi
        if [ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
          rmdir "$lock" 2>/dev/null || true
          continue
        fi
        i=$((i + 1))
        sleep 1
      done
      if [ "$got" = 1 ]; then
        if ! "$ssh" -O check "$host" >/dev/null 2>&1; then
          "$ssh" -o BatchMode=yes -o ConnectTimeout=30 -o IgnoreUnknown=UseKeychain \
                 ''${_hk_opt:+-o HostKeyAlgorithms=$_hk_opt} \
                 -o ControlMaster=yes -o ControlPersist=10m -N -f "$host" \
                 </dev/null >/dev/null 2>&1 || true
        fi
        rmdir "$lock" 2>/dev/null || true
      fi
    fi
    exec "$ssh" -o BatchMode=yes -o ConnectTimeout=30 -o IgnoreUnknown=UseKeychain \
                ''${_hk_opt:+-o HostKeyAlgorithms=$_hk_opt} \
                -W 127.0.0.1:${toString remotePort} "$host"
  '';

  sshTunnelCommand = { host, fallbackHost ? null, iapConfig ? null }: ''
    state_file="${config.home.homeDirectory}/Library/Logs/${host}.state"
    fails=0
    delay=10
    target="${host}"

    while true; do
      nix_sock="${config.home.homeDirectory}/.ssh/nix-agent.sock"
      if [ -S "$nix_sock" ]; then
        _loaded=$(SSH_AUTH_SOCK="$nix_sock" ${pkgs.openssh}/bin/ssh-add -l 2>/dev/null || true)
        case "$_loaded" in
          *MLDSA44-ED25519*) export SSH_AUTH_SOCK="$nix_sock" ;;
        esac
      fi
      _hk_opt=""
      _hk_alias=$(${pkgs.openssh}/bin/ssh -o IgnoreUnknown=UseKeychain -G "$target" 2>/dev/null | ${pkgs.gawk}/bin/awk '$1=="hostkeyalias" && $2!="none"{print $2; exit} $1=="hostname"{h=$2} END{if(h) print h}' | head -n 1)
      if [ -n "$_hk_alias" ] && [ -r "${config.home.homeDirectory}/.ssh/known_hosts" ]; then
        _kh=$(${pkgs.openssh}/bin/ssh-keygen -F "$_hk_alias" -f "${config.home.homeDirectory}/.ssh/known_hosts" 2>/dev/null || true)
        case "$_kh" in
          *ssh-mldsa44-ed25519*) _hk_opt="ssh-mldsa44-ed25519" ;;
        esac
      fi
      started=$(${pkgs.coreutils}/bin/date +%s)
      echo "$(${pkgs.coreutils}/bin/date -Is) starting ${host} tunnel via $target" >&2
      echo "$(${pkgs.coreutils}/bin/date -Is) connecting via $target" > "$state_file"

      ${pkgs.openssh}/bin/ssh \
        -N \
        -o ExitOnForwardFailure=yes \
        -o ServerAliveInterval=30 \
        -o ServerAliveCountMax=3 \
        -o IgnoreUnknown=UseKeychain \
        ''${_hk_opt:+-o HostKeyAlgorithms=$_hk_opt} \
        -o ConnectTimeout=20 \
        "$target"
      status=$?
      elapsed=$(( $(${pkgs.coreutils}/bin/date +%s) - started ))

      # ConnectTimeout above is load-bearing, not tidiness. A blocked path here
      # is a silent DROP (the firewall has no reject rule), so without it ssh
      # sits on the kernel connect timer -- net.inet.tcp.keepinit, 75s -- and
      # every failed attempt would clear the 60s bar below, resetting the streak
      # and the backoff forever. The loop would park on a dead transport,
      # never reach 3, and never notify: a livelock in exactly the scenario the
      # fallback exists for. 20s also bounds a hung IAP ProxyCommand, since
      # ConnectTimeout covers the initial handshake and not just the TCP connect.
      #
      # A connection that stayed up a while was healthy, so its exit is an
      # ordinary drop -- Mac sleep accounts for ~35 of these a day -- and must
      # not inherit a long backoff or count toward the failure streak.
      if [ "$elapsed" -ge 60 ]; then
        fails=0
        delay=10
        # Return to the primary transport. Otherwise one long-lived fallback
        # session leaves us parked on the fragile direct path indefinitely,
        # with nothing left to trigger a switch back.
        target="${host}"
      else
        fails=$(( fails + 1 ))
      fi

      # Ordered cheapest-and-most-likely first; each answer changes what a human
      # would do next, which is the only reason to distinguish them.
      if ! ${pkgs.curl}/bin/curl -s -m 10 -o /dev/null https://oauth2.googleapis.com/ ; then
        class="network (no route to Google; laptop asleep, offline, or VPN down)"
    ${lib.optionalString (iapConfig != null) ''
      elif ! env CLOUDSDK_CONFIG="${iapConfig}" ${pkgs.google-cloud-sdk}/bin/gcloud auth print-access-token >/dev/null 2>&1; then
        class="auth (IAP service-account credential is not usable; key may have expired)"
    ''}
      else
        class="transport (network and credential fine; ssh/IAP itself failed)"
      fi

      echo "$(${pkgs.coreutils}/bin/date -Is) ${host} via $target exited status=$status after $elapsed""s; class=$class; consecutive=$fails; retry in $delay""s" >&2
      echo "$(${pkgs.coreutils}/bin/date -Is) down via $target status=$status class=$class consecutive=$fails" > "$state_file"

      # Notify once per streak, at the point where this stops looking transient.
      if [ "$fails" -eq 3 ]; then
        # Do not swallow osascript's own failure. `display notification` posts
        # as Script Editor and is silently dropped if that app's notifications
        # are denied -- which would kill the loop's only human-facing signal
        # with no trace. If it cannot notify, at least say so in the log.
        if ! /usr/bin/osascript \
            -e "display notification \"$class\" with title \"${host} is down\" subtitle \"3 consecutive failures via $target\"" \
            >/dev/null 2>/tmp/${host}-osascript.err; then
          echo "$(${pkgs.coreutils}/bin/date -Is) could not post notification: $(cat /tmp/${host}-osascript.err)" >&2
        fi
      fi

    ${lib.optionalString (fallbackHost != null) ''
      # Alternate transports once a single failure is not explaining itself. Two
      # failures is deliberately early: the fallback is cheap to try and the cost
      # of staying on a dead transport is every forwarded service.
      if [ "$fails" -ge 2 ]; then
        if [ "$target" = "${host}" ]; then
          target="${fallbackHost}"
        else
          target="${host}"
        fi
      fi
    ''}

      ${pkgs.coreutils}/bin/sleep "$delay"
      delay=$(( delay * 2 ))
      if [ "$delay" -gt 60 ]; then delay=60; fi
    done
  '';

  # gclpr clipboard bridge trusted keys (macOS server). One hex public key
  # per line; gclpr skips blank lines and lines starting with '#'. Each
  # NixOS host has its own keypair; the private half is gclpr_private_key
  # in secrets/<host>.yaml.
  #
  # Bound here so `~/.gclpr/trusted` and `launchd.agents.gclpr-server` share
  # one source: `gclpr server` reads trusted keys only at startup, so hashing
  # this string into the plist makes home-manager's `setupLaunchAgents`
  # bootout/bootstrap the agent when keys change (after `linkGeneration` has
  # updated `~/.gclpr/trusted`) and leave it running on unrelated switches.
  gclprTrusted = ''
    # cloudbox (assets/gclpr/key.pub)
    482806af5b5b4fefe00021b17761cfb1be4a4b8ccc240ce8ad3d2f981cc61f92
    # devbox (assets/gclpr/devbox.pub)
    131beaeed315f7d7c6a6e34f609af119be894c6c01274be525eccd9f5841c0e3
  '';
in
lib.mkIf isDarwin {
  home.file = {
    # Darwin common.conf - empty (no special options needed locally)
    ".gnupg/common.conf".text = "";

    # gclpr clipboard bridge trusted keys (macOS server) — see `gclprTrusted` above.
    ".gclpr/trusted".text = gclprTrusted;

  };

  home.packages = [
    # Nix OpenSSH 10.6p2 on PATH so interactive ssh/ssh-keygen/ssh-add/scp
    # support hybrid PQ keys (ssh-mldsa44-ed25519) and mlkem768x25519-sha256.
    # Paired with launchd.agents.nix-ssh-agent and IgnoreUnknown UseKeychain
    # at the top of ~/.ssh/config (scripts/update-ssh-config.sh).
    pkgs.openssh
    # Nix Python 3 (>= 3.11, with tomllib) on ~/.nix-profile/bin/python3 so
    # model-switch-on-load.sh and model-switch-on-launch.sh do not fall back to
    # macOS's /usr/bin/python3 (3.9).
    pkgs.python3
    # honk CLI + honkd. honkd's --swarm-mcp-bin is the profile's bin/honk (a
    # stable path: goose stores the swarm extension's command per session).
    honkPkg
    (pkgs.writeShellScriptBin "opencode-serve-pool-restart" ''
      # Generated from serve-pool.nix
      ${lib.concatStringsSep "\n" (lib.imap0 (i: _: ''
        launchctl kickstart -k "gui/$(id -u)/org.nix-community.home.opencode-serve-${toString i}"
      '') servePool.ports)}
    '')
    (pkgs.writeShellApplication {
      name = "screenshot-to-devbox";
      text = builtins.readFile "${assetsPath}/scripts/screenshot-to-devbox.sh";
    })
    pkgs._1password-cli
    (pkgs.writeShellApplication {
      name = "share-to-agent";
      runtimeInputs = [ pkgs._1password-cli pkgs.jq ];
      text = builtins.readFile "${assetsPath}/scripts/share-to-agent.sh";
    })
    # What the `mosh` alias actually runs. Exists to force
    # --experimental-remote-ip=local.
    #
    # mosh 1.4.0 defaults to `proxy` mode, in which it injects its OWN
    # `--fake-proxy` ProxyCommand onto the ssh COMMAND LINE. A command-line
    # ProxyCommand beats ssh_config, so the IAP ProxyCommand on the cloudbox
    # blocks is silently discarded and mosh dials the public IP directly -- it
    # keeps working right up until the WARP egress rotates, then fails in a way
    # that looks nothing like its cause. `local` mode leaves ssh_config alone.
    #
    # The catch, and the reason update-ssh-config.sh keys the cloudbox block on
    # `cloudbox <IP>` rather than `cloudbox`: in `local` mode mosh resolves the
    # host and hands ssh the literal IP, so a block keyed only on the name never
    # matches. Rather than hardcode the IP here, ask ssh what it resolves to --
    # `ssh -G` applies the real config, so this stays correct when the IP
    # changes and works for any host alias, not just cloudbox.
    (pkgs.writeShellScriptBin "mosh-via-ssh-config" ''
      set -eu
      # Option-shaped (or absent) first argument: the caller is driving mosh
      # directly and knows what they want. Get out of the way.
      case "''${1-}" in
        -*|"") exec ${pkgs.mosh}/bin/mosh "$@" ;;
      esac
      host="$1"; shift
      cfg=$(${pkgs.openssh}/bin/ssh -o IgnoreUnknown=UseKeychain -G "$host")
      ip=$(${pkgs.gawk}/bin/awk '$1=="hostname"{print $2; exit}' <<<"$cfg")
      user=$(${pkgs.gawk}/bin/awk '$1=="user"{print $2; exit}' <<<"$cfg")
      if [ -z "$ip" ]; then
        echo "mosh-via-ssh-config: ssh -G $host resolved no hostname" >&2
        exit 1
      fi
      # MOSH_SERVER_NETWORK_TMOUT: reap servers abandoned by a client that never
      # came back, each of which otherwise holds a pty and a UDP port forever.
      exec ${pkgs.mosh}/bin/mosh \
        --experimental-remote-ip=local \
        --server="MOSH_SERVER_NETWORK_TMOUT=604800 mosh-server" \
        "$user@$ip" "$@"
    '')

    # Refresh the remote host's gcloud credential from here, and hold the IdP
    # session warm. Packages rather than inline agent scripts so both are
    # runnable by hand for verification -- which matters for the human-required
    # path, whose whole job is to behave correctly on a day you cannot schedule.
    (pkgs.writeShellApplication {
      name = "gcloud-reauth-refresh";
      runtimeInputs = [ pkgs.openssh pkgs.curl pkgs.coreutils pkgs.python3 pkgs.nodejs pkgs.jq ];
      # bashOptions WITHOUT errexit, deliberately. writeShellApplication defaults
      # to `set -euo pipefail`, and both scripts are built on non-zero exits NOT
      # aborting: every failure is meant to reach the logging/notify path at the
      # bottom. Under errexit a failed ssh, an empty grep, or a node exit of 3
      # kills the shell first, so the run ends with NO jsonl row and NO
      # notification -- which is precisely the silent-failure class this whole
      # change exists to remove, reintroduced by the packaging rather than the
      # code. Keep nounset and pipefail; they are wanted.
      bashOptions = [ "nounset" "pipefail" ];

      text = builtins.readFile "${assetsPath}/gcloud-reauth/refresh.sh";
    })
    (pkgs.writeShellApplication {
      name = "gcloud-reauth-idp-keepalive";
      runtimeInputs = [ pkgs.curl pkgs.coreutils pkgs.python3 pkgs.nodejs ];
      # bashOptions WITHOUT errexit, deliberately. writeShellApplication defaults
      # to `set -euo pipefail`, and both scripts are built on non-zero exits NOT
      # aborting: every failure is meant to reach the logging/notify path at the
      # bottom. Under errexit a failed ssh, an empty grep, or a node exit of 3
      # kills the shell first, so the run ends with NO jsonl row and NO
      # notification -- which is precisely the silent-failure class this whole
      # change exists to remove, reintroduced by the packaging rather than the
      # code. Keep nounset and pipefail; they are wanted.
      bashOptions = [ "nounset" "pipefail" ];

      text = builtins.readFile "${assetsPath}/gcloud-reauth/keepalive.sh";
    })
    (pkgs.writeShellApplication {
      name = "gcloud-reauth-chrome";
      runtimeInputs = [ pkgs.curl pkgs.coreutils pkgs.gnugrep ];
      text = builtins.readFile "${assetsPath}/gcloud-reauth/chrome.sh";
    })

    pkgs.google-cloud-sdk
    pkgs.cloudflared
    # Hetzner Cloud CLI: used by scripts/update-ssh-config.sh to resolve the
    # devbox IP, and by the setting-up-hetzner / troubleshooting-nixos-host
    # skills for server management (resize, rescue, reboot).
    pkgs.hcloud
    # teamclaude CLI (multi-account Claude Max rotator). Needed for interactive
    # `teamclaude login` / `teamclaude accounts`; the launchd agent below runs the
    # server. Nix-packaged (pkgs/teamclaude, platforms = unix), zero runtime deps.
    localPkgs.teamclaude
    # Seeds the PRIVATE cfp release asset into the store. MUST be run before a
    # home build that picks up a new cfp version, because this Mac has no
    # GITHUB_TOKEN anywhere the builder can see and the failed fetch takes the
    # whole home build down with it, not just cfp. Idempotent. home-switch runs
    # it for you.
    localPkgs.cfp-prefetch-darwin
    # The everyday deploy command, NO ROOT: cfp-prefetch-darwin, then a
    # standalone `home-manager switch` of homeConfigurations.<host>.
    localPkgs.home-switch
    # SYSTEM-only deploy: `sudo darwin-rebuild switch`. Needs an Admin By
    # Request window once local admin is gone.
    localPkgs.darwin-switch
    (pkgs.writeShellApplication {
      name = "pigeon-setup-secrets";
      text = ''
        echo "Populating macOS Keychain with pigeon secrets."
        echo "Enter each secret value when prompted."
        echo ""

        secrets=(
          "pigeon-ccr-api-key"
          "pigeon-goose-acp-token"
        )

        for name in "''${secrets[@]}"; do
          printf "  %s: " "$name"
          read -r value
          # Delete existing entry if present (ignore errors)
          security delete-generic-password -s "$name" 2>/dev/null || true
          security add-generic-password -a "$USER" -s "$name" -w "$value"
          echo "  Stored $name in Keychain"
        done

        echo ""
        echo "Done. You can now start the pigeon daemon:"
        echo "  launchctl bootstrap gui/\$(id -u) ~/Library/LaunchAgents/org.nix-community.home.pigeon-daemon.plist"
      '';
    })
  ];

  # Cloudflare Tunnel launchd agent with Keychain-sourced token
  launchd.agents = {
    # Refresh the remote host's gcloud credentials PROACTIVELY: both the CLI
    # login and Application Default Credentials (what opencode's Vertex
    # providers use), each verified and logged separately. See
    # assets/gcloud-reauth/refresh.sh.
    #
    # Not reactive. The previous design polled every 15 min and refreshed only
    # after detecting failure, so the credential was always dead for some window
    # first -- and when the detection itself failed silently, that window was
    # ~14 hours. The credentials die ~16h after minting, so refreshing on age
    # whether or not they have expired removes the detection problem rather
    # than improving it.
    #
    # HOURLY CALENDAR CHECK, NOT AN 8h StartInterval. The script refreshes only
    # what is >6h old, so most runs log `not_due` and exit. StartInterval was
    # wrong here: on this Mac it counts only AWAKE time and does NOT run a
    # missed slot on wake -- measured 2026-10-15, when the 8h agent went 16h
    # of wall-clock without firing and the CLI credential died. A calendar
    # interval does fire on wake (missed slots coalesce into one), and the
    # script waits out a DarkWake before doing anything.
    gcloud-reauth-refresh = {
      enable = true;
      config = {
        ProgramArguments = [
          "/bin/sh"
          "-c"
          ''
            # Org-identifying values stay in Keychain: this repo is public.
            # A missing item is a broken refresher, not a quiet no-op.
            REAUTH_REMOTE="$(/usr/bin/security find-generic-password -s gcloud-reauth-remote -w 2>/dev/null)" || {
              echo "gcloud-reauth-refresh: Keychain item gcloud-reauth-remote missing" >&2; exit 1; }
            # e2e.mjs needs this to RECOGNISE the IdP: without it the host regex
            # is a never-match, its sign-in-form detection degrades to a URL
            # heuristic, and the stale-tab cleanup silently stops working.
            IDP_ORIGIN="$(/usr/bin/security find-generic-password -s idp-origin -w 2>/dev/null)" || {
              echo "gcloud-reauth-refresh: Keychain item idp-origin missing" >&2; exit 1; }
            # Lets the refresh see the IdP session through the keepalive's
            # background probe: to wait for a human's sign-in and retry, and to
            # stay quiet rather than re-raise the sign-in page every hour.
            IDP_SESSION_PATH="$(/usr/bin/security find-generic-password -s idp-session-path -w 2>/dev/null)" || {
              echo "gcloud-reauth-refresh: Keychain item idp-session-path missing" >&2; exit 1; }
            export REAUTH_REMOTE IDP_ORIGIN IDP_SESSION_PATH
            export REAUTH_NODE="${pkgs.nodejs}/bin/node"
            nix_sock="${config.home.homeDirectory}/.ssh/nix-agent.sock"
            if [ -S "$nix_sock" ]; then
              _loaded=$(SSH_AUTH_SOCK="$nix_sock" ${pkgs.openssh}/bin/ssh-add -l 2>/dev/null || true)
              case "$_loaded" in
                *MLDSA44-ED25519*) export SSH_AUTH_SOCK="$nix_sock" ;;
              esac
            fi
            exec "${config.home.profileDirectory}/bin/gcloud-reauth-refresh"
          ''
        ];
        RunAtLoad = false;  # do not fire a browser flow during a rebuild
        # Minute 7 / keepalive minute 37: apart in steady state. On wake both
        # fire together; the shared reauth.lock serialises them (each waits
        # for the other rather than skipping).
        StartCalendarInterval = [ { Minute = 7; } ];
        # The "sign in" alert runs in the background so the run can carry on
        # waiting for the sign-in; without this launchd kills it on exit.
        AbandonProcessGroup = true;
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/gcloud-reauth-refresh.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/gcloud-reauth-refresh.err.log";
      };
    };

    # Hold the IdP session warm. Separate from the refresher above because the
    # IdP's timeout is IDLE-based and ~2h, and the refresher only touches the
    # IdP when something is due. Nothing can hold it across a night's sleep: a
    # Mac asleep for >2h comes back needing one human sign-in.
    # There must be exactly one thing poking this session; this is it.
    gcloud-reauth-idp-keepalive = {
      enable = true;
      config = {
        ProgramArguments = [
          "/bin/sh"
          "-c"
          ''
            IDP_ORIGIN="$(/usr/bin/security find-generic-password -s idp-origin -w 2>/dev/null)" || {
              echo "gcloud-reauth-idp-keepalive: Keychain item idp-origin missing" >&2; exit 1; }
            IDP_SESSION_PATH="$(/usr/bin/security find-generic-password -s idp-session-path -w 2>/dev/null)" || {
              echo "gcloud-reauth-idp-keepalive: Keychain item idp-session-path missing" >&2; exit 1; }
            export IDP_ORIGIN IDP_SESSION_PATH
            export REAUTH_NODE="${pkgs.nodejs}/bin/node"
            exec "${config.home.profileDirectory}/bin/gcloud-reauth-idp-keepalive"
          ''
        ];
        RunAtLoad = false;
        # Hourly, comfortably inside the ~2h idle timeout. A calendar interval
        # rather than StartInterval for the same reason as the refresher: it
        # fires on wake. (Was 90 min of AWAKE time, which drifts.)
        StartCalendarInterval = [ { Minute = 37; } ];
        AbandonProcessGroup = true;  # same reason as the refresher
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/gcloud-reauth-keepalive.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/gcloud-reauth-keepalive.err.log";
      };
    };

    # The isolated Chrome both agents above drive, on 127.0.0.1:9223. Nothing
    # used to start it: it was launched by hand once, died, and the refresher
    # logged cdp_unreachable for two weeks. Always-on rather than on-demand
    # because the keepalive needs it every hour and a human_required refresh
    # must leave it up for the human anyway. The wrapper adopts an instance it
    # did not start (Chrome's own relaunch-after-update) instead of handing off
    # to it and exiting 0, which under KeepAlive would respawn forever. See
    # assets/gcloud-reauth/chrome.sh.
    gcloud-reauth-chrome = {
      enable = true;
      config = {
        ProgramArguments = [ "${config.home.profileDirectory}/bin/gcloud-reauth-chrome" ];
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 60;
        ProcessType = "Interactive";
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/gcloud-reauth-chrome.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/gcloud-reauth-chrome.err.log";
      };
    };

    # The agent Chrome on 127.0.0.1:9224 (localhost-only, behind cdp-focus-proxy
    # on 127.0.0.1:9222 which is reverse-forwarded to devbox and cloudbox): the
    # browser agents drive, kept apart from everyday browsing.
    # Same wrapper and same always-on shape as gcloud-reauth-chrome above:
    # Cmd-Q brings it back windowless within ThrottleInterval, so agents can
    # rely on it being up. It does not hold up logout or restart; launchd
    # does not respawn agents while the GUI session is ending. Its profile is
    # set to clear cookies on exit, so a quit is also how you sign it out of
    # everything. Chrome-Agent is kept unlinked from the 1Password desktop app
    # (see linkOnePasswordNativeHost) so its extension runs standalone against
    # a dedicated agent vault. Port 9224 is also the Mac-local unfiltered escape
    # hatch; remote agents use `raise-agent-tab` (POST :9222/_proxy/raise).
    # Stop it for real with:
    #   launchctl bootout "gui/$(id -u)/org.nix-community.home.agent-chrome"
    agent-chrome = {
      enable = true;
      config = {
        ProgramArguments = [ "${config.home.profileDirectory}/bin/gcloud-reauth-chrome" ];
        EnvironmentVariables = {
          REAUTH_CHROME_PROFILE = "${config.home.homeDirectory}/Library/Application Support/Chrome-Agent";
          REAUTH_CDP_PORT = "9224";
          REAUTH_CHROME_LABEL = "agent-chrome";
        };
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 60;
        ProcessType = "Interactive";
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/agent-chrome.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/agent-chrome.err.log";
      };
    };

    # Focus-filtering CDP proxy on 127.0.0.1:9222 in front of agent-chrome (:9224).
    # Rewrites new-tab requests (Target.createTarget, /json/new) to background
    # targets and swallows bring-to-front commands (Page.bringToFront,
    # Target.activateTarget, /json/activate, Browser.setWindowBounds windowState)
    # so remote agents driving Chrome-Agent do not steal macOS window focus.
    # Deliberate escape hatch: `raise-agent-tab` (POST /_proxy/raise) or Mac-local :9224.
    cdp-focus-proxy = {
      enable = true;
      config = {
        ProgramArguments = [ "${localPkgs.cdp-focus-proxy}/bin/cdp-focus-proxy" ];
        EnvironmentVariables = {
          CDP_PROXY_LISTEN_HOST = "127.0.0.1";
          CDP_PROXY_LISTEN_PORT = "9222";
          CDP_PROXY_UPSTREAM_HOST = "127.0.0.1";
          CDP_PROXY_UPSTREAM_PORT = "9224";
        };
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 5;
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/cdp-focus-proxy.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/cdp-focus-proxy.err.log";
      };
    };

    cloudflared-ccr = {
      enable = true;
      config = {
        ProgramArguments = [
          "/bin/sh" "-c"
          ''
            TUNNEL_TOKEN="$(/usr/bin/security find-generic-password -s cloudflared-tunnel-token -w)"
            exec ${pkgs.cloudflared}/bin/cloudflared tunnel --no-autoupdate run --token "$TUNNEL_TOKEN"
          ''
        ];
        RunAtLoad = false;  # Start manually, not at login
        KeepAlive = false;  # Don't auto-restart
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/cloudflared-ccr.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/cloudflared-ccr.err.log";
      };
    };

    # Publish goose host readiness report to GitHub variable for cloudbox goose-cutover (workstation-6w7i.27.12)
    goose-host-report = {
      enable = true;
      config = {
        ProgramArguments = [
          "/bin/sh"
          "-c"
          ''
            GH_TOKEN_VAL="$(/usr/bin/security find-generic-password -s github-api-token -w 2>/dev/null || true)"
            [ -n "$GH_TOKEN_VAL" ] && export GH_TOKEN="$GH_TOKEN_VAL"
            unset GH_TOKEN_VAL
            exec "${localPkgs.goose-host-report}/bin/goose-host-report" publish --host mac --goose-bin "${config.home.profileDirectory}/bin/goose" --honk-bin "${config.home.profileDirectory}/bin/honk"
          ''
        ];
        EnvironmentVariables = {
          HOME = config.home.homeDirectory;
        };
        RunAtLoad = false;
        StartCalendarInterval = [ { Minute = 25; } ];
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/goose-host-report.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/goose-host-report.err.log";
      };
    };

    # goose ACP server: the backend honkd (below) fronts for pigeon and honk chat.
    # Same patched goose package as the CLI on PATH (users/dev/goose-config.nix)
    # and every Linux host (pkgs/goose): one binary per host, because the serve
    # and the CLI share ~/.local/share/goose/sessions/sessions.db. Until
    # workstation-6w7i.17 this ran a hand-installed stock goose 1.48.0 from
    # ~/.local/bin; goose-config.nix now warns on every switch while that exists.
    #
    # Provider config mirrors cloudbox's goose-serve (hosts/cloudbox), minus what
    # a laptop lacks: gcp_vertex_ai pinned by env; Claude and Gemini through this
    # Mac's cfp (:8789) when the Max pool is seeded (the same gate opencode's
    # Vertex baseURL uses), else straight to Vertex. With cfp >= v0.16.0 and
    # CFP_GEMINI_AGY_ENABLED=true, cfp sends gemini-4-neon streaming turns to the
    # Gemini Enterprise seat (agy) first and passes everything else to Vertex.
    #
    # RESTARTS: home-manager reloads a launchd agent whose plist changed, and the
    # plist names this script's store path, so a goose bump or any edit here
    # restarts goose-serve on `home-switch` and drops in-flight goose turns
    # (honkd reconnects with backoff). Check for running goose sessions first.
    goose-serve = {
      enable = true;
      config = {
        ProgramArguments = [
          "${pkgs.writeShellScript "goose-serve-start" ''
            set -u
            SEC="/usr/bin/security"
            SECRET="$($SEC find-generic-password -s pigeon-goose-acp-token -w 2>/dev/null || true)"
            if [ -z "$SECRET" ]; then
              echo "goose-serve: pigeon-goose-acp-token not found in Keychain; exiting" >&2
              exit 1
            fi
            export GOOSE_SERVER__SECRET_KEY="$SECRET"
            unset SECRET
            GCP_PROJECT_ID="$($SEC find-generic-password -s google-cloud-project -w 2>/dev/null || true)"
            if [ -z "$GCP_PROJECT_ID" ]; then
              echo "goose-serve: google-cloud-project not found in Keychain; Vertex turns would fail" >&2
              exit 1
            fi
            export GCP_PROJECT_ID
            # Tool shells: the same two Keychain reads the opencode serves make.
            export GOOGLE_CLOUD_PROJECT="$GCP_PROJECT_ID"
            GH_TOKEN_VAL="$($SEC find-generic-password -s github-api-token -w 2>/dev/null || true)"
            [ -n "$GH_TOKEN_VAL" ] && export GH_TOKEN="$GH_TOKEN_VAL"
            unset GH_TOKEN_VAL

            # Claude + Gemini: route through cfp under the same two conditions
            # its own wrapper starts on (a seeded Max pool and a proxy apiKey);
            # otherwise straight to Vertex. With cfp >= v0.16.0 and
            # CFP_GEMINI_AGY_ENABLED=true, cfp sends gemini-4-neon streaming
            # turns to the Gemini Enterprise seat (agy, $200/day default) and
            # passes everything else unchanged to Vertex.
            # Read at start only: this Mac has no nightly restart, so after seeding
            # or un-seeding teamclaude, kickstart goose-serve.
            if ${localPkgs.teamclaude}/bin/teamclaude-seeded \
              && [ -n "$(${pkgs.jq}/bin/jq -r '.proxy.apiKey // empty' "$TEAMCLAUDE_CONFIG" 2>/dev/null || true)" ]; then
              export GCP_VERTEX_HOST=http://127.0.0.1:8789
              export GCP_VERTEX_GEMINI_HOST=http://127.0.0.1:8789
            fi

            cfg="$HOME/.config/goose/config.yaml"
            if [ ! -r "$cfg" ]; then
              echo "goose-serve: $cfg missing or unreadable; goose cannot resolve its extensions" >&2
              exit 1
            fi
            if [ ! -r "$GOOGLE_APPLICATION_CREDENTIALS" ]; then
              echo "goose-serve: $GOOGLE_APPLICATION_CREDENTIALS missing; run: gcloud auth application-default login" >&2
              exit 1
            fi

            cd "$HOME"
            exec ${gooseCli}/bin/goose serve --port 4080
          ''}"
        ];
        EnvironmentVariables = {
          HOME = config.home.homeDirectory;
          GOOSE_MODE = "auto";
          GOOSE_DISABLE_KEYRING = "true";
          GOOSE_PROVIDER = "gcp_vertex_ai";
          # Default for NEW sessions only (each can switch, and pigeon's
          # `/launch --model <id>` picks another). By env, as on devbox: this
          # Mac's config.yaml was left on gemini-2.5-flash by `goose configure`.
          # Neon since 2026-11-30 (Jonathan: "make neon the default model"),
          # matching the fleet model-switch default (`model-switch status`), so
          # a new session starts on the model the follower controller would
          # move it to anyway instead of paying one Opus cache warm first.
          # Rollback: set back to "claude-opus-5-5" and home-switch.
          GOOSE_MODEL = "gemini-4-neon";
          GCP_LOCATION = "global";
          GOOGLE_APPLICATION_CREDENTIALS = "${config.home.homeDirectory}/.config/gcloud/application_default_credentials.json";
          GCP_VERTEX_GEMINI_HOST = "https://aiplatform.googleapis.com";
          # cfp's session stickiness and a delegated subagent's parent; see
          # hosts/cloudbox. Needs goose >= patched-1.54.0.13 (comma list).
          GCP_VERTEX_SESSION_HEADER = "x-opencode-session,x-session-id";
          GCP_VERTEX_PARENT_SESSION_HEADER = "x-parent-session-id";
          # Thinking parity with opencode's SDD agents (bead workstation-6w7i.18;
          # rationale in hosts/cloudbox). Serve-wide, not in config.yaml.
          GOOSE_THINKING_EFFORT = "high";
          # Preserve 1.54 auto-compact threshold (0.8 * 1M context = 800k tokens on Opus)
          # instead of 1.60's default 225k limit. Inert on 1.54.
          GOOSE_AUTO_COMPACT_TOKEN_LIMIT = "800000";
          GCP_AUTH_SCOPES = "https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email";
          # Tool shells: no editor or pager can hang an unattended turn.
          GIT_EDITOR = ":";
          GIT_SEQUENCE_EDITOR = ":";
          EDITOR = ":";
          GIT_PAGER = "cat";
          GOOGLE_CLOUD_LOCATION = "global";
          # Pinned like the cfp and teamclaude agents, so the cfp gate above
          # reads the same file they do.
          TEAMCLAUDE_CONFIG = "${config.home.homeDirectory}/.config/teamclaude.json";
          PATH = lib.concatStringsSep ":" [
            "${config.home.homeDirectory}/.nix-profile/bin"
            "/run/current-system/sw/bin"
            "/nix/var/nix/profiles/default/bin"
            "${config.home.homeDirectory}/.local/bin"
            "/usr/bin"
            "/bin"
            "/usr/sbin"
            "/sbin"
          ];
        };
        RunAtLoad = true;
        KeepAlive = true;
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/goose-serve.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/goose-serve.err.log";
      };
    };

    # honkd: the durable ACP relay in front of goose-serve, as on cloudbox and
    # devbox (users/dev/home.cloudbox.nix has the full flag rationale). pigeon
    # talks to it at :4280 (PIGEON_GOOSE_ACP_URL below), so a goose turn survives
    # a pigeon or honkd restart, every client's turns reach the session's
    # Slack channel (--turn-hook-url), and goose sessions get swarm tools
    # (--swarm-default) and MCP servers per session (--mcp-catalog,
    # --mcp-self-grant, --project-mcp) from ~/.config/honk/mcp-catalog.json.
    #
    # Mac differences: the shared secret lives in the Keychain, so the wrapper
    # writes it to the two files honkd reads (0600, rewritten each start).
    # state/honk/secret is honkd's DOWNSTREAM secret, which pigeon and `honk`
    # present; absent, honkd mints a random one and pigeon's token stops
    # matching. No token flags for pigeon: this Mac's daemon runs without
    # PIGEON_DAEMON_AUTH_TOKEN. No memory cap (launchd has no MemoryMax).
    #
    # RESTARTS: as for goose-serve, a honk bump (flake input) changes this plist
    # and restarts honkd on `home-switch`, dropping attached streams.
    #
    # ROTATING pigeon-goose-acp-token: restart goose-serve, then honkd, then
    # pigeon-daemon (each reads it only at start), e.g.
    #   launchctl kickstart -k gui/$(id -u)/org.nix-community.home.goose-serve
    honkd = {
      enable = true;
      config = {
        ProgramArguments = [
          "${pkgs.writeShellScript "honkd-start" ''
            set -u
            SECRET="$(/usr/bin/security find-generic-password -s pigeon-goose-acp-token -w 2>/dev/null || true)"
            if [ -z "$SECRET" ]; then
              echo "honkd: pigeon-goose-acp-token not found in Keychain; not starting" >&2
              exit 0
            fi
            state="$HOME/.local/state/honk"
            umask 077
            mkdir -p "$state"
            chmod 700 "$state"
            for f in upstream-secret secret; do
              printf '%s' "$SECRET" > "$state/.$f.tmp"
              mv -f "$state/.$f.tmp" "$state/$f"
            done
            unset SECRET
            exec ${honkPkg}/bin/honkd \
              --state-dir "$state" \
              --listen 127.0.0.1:4280 \
              --models-file ${import ./honk-models.nix { inherit pkgs; }} \
              --upstream http://127.0.0.1:4080/acp \
              --allow-production-upstream \
              --upstream-secret-file "$state/upstream-secret" \
              --turn-hook-url http://127.0.0.1:4731/goose/turn-event \
              --mcp-catalog ${config.home.homeDirectory}/.config/honk/mcp-catalog.json \
              --mcp-no-confirm slack-ro,figma \
              ${import ./honk-mcp-allow-tools.nix { inherit lib; }} \
              --mcp-remote-bin ${config.home.homeDirectory}/.nix-profile/bin/mcp-remote \
              --mcp-self-grant \
              --swarm-default \
              --project-mcp \
              --session-tags-bin ${config.home.homeDirectory}/.nix-profile/bin/session-tags \
              --swarm-mcp-bin ${config.home.homeDirectory}/.nix-profile/bin/honk \
              --swarm-pigeon-url http://127.0.0.1:4731 \
              --on-load-model-cmd ${config.home.homeDirectory}/Code/eng-agent-platform/stallwatch/model-switch-on-load.sh
          ''}"
        ];
        EnvironmentVariables = {
          HOME = config.home.homeDirectory;
          PATH = lib.concatStringsSep ":" [
            "${config.home.homeDirectory}/.nix-profile/bin"
            "/run/current-system/sw/bin"
            "/usr/bin"
            "/bin"
          ];
        };
        RunAtLoad = true;
        # Always respawn, at most every 30s: honkd exits when goose is not up
        # yet (login), and exits 0 on SIGTERM, so SuccessfulExit=false could
        # leave it down for good while pigeon still offers goose. Without a
        # Keychain secret this costs one cheap exit per 30s.
        KeepAlive = true;
        ThrottleInterval = 30;
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/honkd.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/honkd.err.log";
      };
    };

    # Fleet model-switch follower sync (bead eng-agent-platform-ul4.28.16):
    # pulls cloudbox's published fleet-state.json (branch `model-switch` of
    # johnnymo87/quota-telemetry) every 2 minutes and imports it into
    # ~/.local/state/model-switch/ while preserving Mac-local pins (prod-data
    # Opus pins, revert pins).
    model-switch-sync = {
      enable = true;
      config = {
        ProgramArguments = [
          "${pkgs.writeShellScript "model-switch-sync" ''
            set -euo pipefail

            STATE_DIR="$HOME/.local/state/model-switch"
            REPO_DIR="$STATE_DIR/fleet-repo"
            ENG_REPO="$HOME/Code/eng-agent-platform"
            REMOTE="git@github.com:johnnymo87/quota-telemetry.git"
            BRANCH="model-switch"

            if [ ! -f "$ENG_REPO/stallwatch/modelswitch.py" ]; then
              echo "model-switch-sync: $ENG_REPO not ready; skipping" >&2
              exit 0
            fi

            mkdir -p "$STATE_DIR"
            chmod 700 "$STATE_DIR"

            if ! ${pkgs.git}/bin/git -C "$REPO_DIR" rev-parse --verify -q HEAD >/dev/null 2>&1; then
              rm -rf "''${REPO_DIR:?}"
              ${pkgs.coreutils}/bin/timeout 60 ${pkgs.git}/bin/git clone --quiet --depth 1 --branch "$BRANCH" "$REMOTE" "$REPO_DIR"
            else
              ${pkgs.coreutils}/bin/timeout 60 ${pkgs.git}/bin/git -C "$REPO_DIR" fetch --quiet --depth 1 origin "$BRANCH"
              ${pkgs.git}/bin/git -C "$REPO_DIR" update-ref "refs/heads/$BRANCH" FETCH_HEAD
              ${pkgs.git}/bin/git -C "$REPO_DIR" reflog expire --expire=now --all
              ${pkgs.git}/bin/git -C "$REPO_DIR" prune --expire=now
            fi

            TMP_FILE="$(${pkgs.coreutils}/bin/mktemp "$STATE_DIR/.fleet-state.XXXXXX")"
            trap 'rm -f "$TMP_FILE"' EXIT
            ${pkgs.git}/bin/git -C "$REPO_DIR" show "HEAD:fleet-state.json" > "$TMP_FILE"

            export PYTHONPATH="$ENG_REPO''${PYTHONPATH:+:$PYTHONPATH}"
            ${pkgs.python3}/bin/python3 -m stallwatch.modelswitch import-fleet "$TMP_FILE"
          ''}"
        ];
        EnvironmentVariables = {
          HOME = config.home.homeDirectory;
          PATH = "${pkgs.git}/bin:${pkgs.coreutils}/bin:/usr/bin:/bin";
          GIT_SSH_COMMAND = "/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=3";
        };
        RunAtLoad = true;
        StartInterval = 120;
        ProcessType = "Background";
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/model-switch-sync.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/model-switch-sync.err.log";
      };
    };

    # Fleet model-switch controller in follower mode (bead eng-agent-platform-ul4.28.16):
    # runs every 60s against local goose sessions.db + honkd (:4280) to move
    # idle sessions at cold-cache boundary and apply all reverts (error,
    # toolcap, cache-stuck, false-completion). Never flips fleet state.json or
    # pages the coordinator on cap trip (cloudbox owns fleet state).
    model-switch-ctl = {
      enable = true;
      config = {
        ProgramArguments = [
          "${pkgs.writeShellScript "model-switch-ctl-darwin" ''
            set -euo pipefail
            ENG_REPO="$HOME/Code/eng-agent-platform"
            if [ ! -f "$ENG_REPO/stallwatch/modelswitchctl.py" ]; then
              exit 0
            fi
            cd "$ENG_REPO"
            export PYTHONPATH="$ENG_REPO''${PYTHONPATH:+:$PYTHONPATH}"
            exec ${pythonWithWebsockets}/bin/python3 -m stallwatch.modelswitchctl --apply --follower
          ''}"
        ];
        EnvironmentVariables = {
          HOME = config.home.homeDirectory;
          PATH = lib.concatStringsSep ":" [
            "${config.home.homeDirectory}/.nix-profile/bin"
            "/run/current-system/sw/bin"
            "/usr/bin"
            "/bin"
          ];
        };
        RunAtLoad = false;
        StartInterval = 60;
        ProcessType = "Background";
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/model-switch-ctl.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/model-switch-ctl.err.log";
      };
    };

    # Pigeon daemon launchd agent — secrets from macOS Keychain
    # Run `pigeon-setup-secrets` once in a terminal to populate Keychain
    pigeon-daemon = {
      enable = true;
      config = {
        ProgramArguments = [
          "/bin/sh" "-c"
          ''
            SEC="/usr/bin/security"
            export CCR_WORKER_URL="$($SEC find-generic-password -s ccr-worker-url -w)"
            # This machine's own worker key (pigeon-k0qn.8). The
            # use-shared-worker-key file switches to the shared key, which is
            # DEAD as a rollback: macbook is in the worker's
            # SHARED_KEY_REFUSED_MACHINES, and since Telegram's deletion
            # (pigeon-4ogz.13) the shared key cannot post anywhere either.
            k="$($SEC find-generic-password -s pigeon-worker-key -w 2>/dev/null || true)"
            if [ -n "$k" ] && [ ! -e "$HOME/.config/pigeon/use-shared-worker-key" ]; then
              export CCR_API_KEY="$k"
            else
              export CCR_API_KEY="$($SEC find-generic-password -s pigeon-ccr-api-key -w)"
            fi
            unset k
            export PIGEON_GOOSE_ACP_TOKEN="$($SEC find-generic-password -s pigeon-goose-acp-token -w 2>/dev/null || true)"
            # No token: disable the goose backend rather than half-configure it
            # (pigeon's capability gate keys off the URL alone; as on cloudbox).
            if [ -z "$PIGEON_GOOSE_ACP_TOKEN" ]; then
              echo "pigeon-daemon: pigeon-goose-acp-token not in Keychain; disabling the goose backend" >&2
              unset PIGEON_GOOSE_ACP_TOKEN PIGEON_GOOSE_ACP_URL
            fi
            # Slack direct-fallback alarm (pigeon-4ogz.17): the #alerts incoming
            # webhook of the pigeon-macbook workspace, for when the worker is
            # unreachable. A credential, so it is read here and never put in
            # EnvironmentVariables (the plist is world-readable). Degrade, never
            # die: without it the daemon keeps whatever other alarm path it has.
            w="$($SEC find-generic-password -s pigeon-slack-alarm-webhook -w 2>/dev/null || true)"
            if [ -n "$w" ]; then
              export PIGEON_SLACK_ALARM_WEBHOOK_URL="$w"
            else
              echo "pigeon-daemon: pigeon-slack-alarm-webhook not in Keychain; no Slack direct-fallback alarm" >&2
            fi
            unset w
            ${pigeonNativeCheck}
            cd "${config.home.homeDirectory}/Code/pigeon/packages/daemon"
            exec ${pkgs.nodejs}/bin/node \
              "${config.home.homeDirectory}/Code/pigeon/node_modules/tsx/dist/cli.mjs" \
              src/index.ts
          ''
        ];
        EnvironmentVariables = {
          HOME = config.home.homeDirectory;
          NODE_ENV = "production";
          CCR_MACHINE_ID = "macbook";
          # frontdoor-exempt(D2): pigeon is the router the door depends on; door->pigeon->door is a startup cycle
          OPENCODE_URL = "http://127.0.0.1:4096";
          PIGEON_SERVE_ENDPOINTS = servePool.endpointsCsv;
          PIGEON_SERVE_LIVENESS = "self";
          PIGEON_DAEMON_DB_PATH = routingDbPath;
          # honkd (:4280), the durable relay in front of goose-serve (:4080),
          # as on cloudbox and devbox. Same token as goose (honkd's downstream
          # secret is written from the same Keychain item).
          PIGEON_GOOSE_ACP_URL = "ws://127.0.0.1:4280/acp";
          # A human /launch without --backend starts a goose session on this
          # machine, as on devbox (pigeon#259). Jonathan, 2026-11-30: "make goose
          # the default harness run on this macbook". `--backend opencode` still
          # works per launch. If goose is unconfigured (no Keychain token unsets
          # the URL above), unnamed launches are refused in chat, never silently
          # sent to opencode. (`swarm_launch` also starts goose since pigeon#272.)
          # Rollback: delete this line and home-switch (restarts pigeon-daemon).
          PIGEON_LAUNCH_DEFAULT_BACKEND = "goose";
          # Who may prompt a topic-bound goose session or leave a message for a
          # pull-mode session (pigeon config.ts pullAllowedUserIds): the owner's
          # user id in the pigeon-macbook Slack workspace (pigeon-4ogz.17); the
          # Telegram id went with Telegram (pigeon-4ogz.13). Empty would mean a
          # bound goose session accepts no prompts and a pull-mode session banks
          # nothing.
          PIGEON_PULL_ALLOWED_USER_IDS = "U0CKKHX34MR";
          # His pigeon-macbook Slack user id (not a secret). The direct-fallback
          # alarm prefixes <@id> only when PIGEON_SLACK_NOTIFY_OWNER=1, which is
          # deliberately NOT set: Jonathan wants no pushes for now (pigeon design
          # PR #231). Adding that line later turns the alarm mention on.
          PIGEON_SLACK_OWNER_USER_ID = "U0CKKHX34MR";
          # workstation-debug: widen the heartbeat-staleness window before a serve
          # is flagged "dead". opencode serve is single-threaded; a CPU-heavy turn
          # (or GC/swap stall) blocks its event loop and starves the 5s heartbeat
          # fiber, so the default 15s falsely declares a live, busy serve dead and
          # ServeHealthPoller.sweepStale → reassignFromDeadServe migrates its
          # sessions (churn + historically killed in-flight runs). The real fix is
          # pigeon-side (reassignFromDeadServe now skips sessions whose lease is
          # still valid); this is defense-in-depth churn reduction. CEILING: keep
          # <= serveLeaseTtl(30s) − serveRenewInterval(10s) = 20s, else a dead
          # serve can linger in listHealthy past its lease expiry and get re-picked.
          PIGEON_SERVE_STALE_MS = "20000";
          # /model provider allowlist. macbook has Vertex creds connected, so opt
          # this machine into the two Vertex families on top of the
          # anthropic/openai default. (devbox has no Vertex creds and keeps the
          # default.) Parsed by packages/daemon/src/config.ts.
          PIGEON_ALLOWED_PROVIDERS = "anthropic,openai,google-vertex,google-vertex-anthropic";
          # Cross-machine swarm relay (pigeon-k0qn.11). ACCEPT_FROM: machines whose
          # swarm messages this daemon takes from the worker; SEND=1: relay a
          # message whose target is on another machine instead of failing it.
          # Receive is safe only because every machine is in the worker's
          # SHARED_KEY_REFUSED_MACHINES (per-machine keys). Rollback: delete both
          # lines and rebuild; queued relays then come back to their senders as
          # delivery.failed (never_collected), nothing is lost silently.
          PIGEON_SWARM_RELAY_ACCEPT_FROM = "cloudbox,devbox";
          PIGEON_SWARM_RELAY_SEND = "1";
          # Remote launch (pigeon-k0qn.18, switched to goose in pigeon#272).
          # FROM: machines whose agents may start a fresh headless goose
          # session HERE, with any prompt in any directory
          # (pigeon's swarm_launch tool; no per-launch approval, by Jonathan's choice,
          # so listing a machine trusts it with a shell here). SEND=1: agents here may
          # launch on machines that list this one. Receiving also needs the relay SEND
          # above, since the launched session reports back by swarm. Every launch posts
          # a notice to #alerts from this machine. Rollback: delete both lines
          # and rebuild; launches queued for this machine return to their requesters
          # as never_collected.
          PIGEON_REMOTE_LAUNCH_FROM = "cloudbox,devbox";
          PIGEON_REMOTE_LAUNCH_SEND = "1";
          # mn9r M2: pin opencode.db to one absolute file (see home.base.nix
          # sessionVariables for rationale). pigeon revive spawns opencode that
          # must hit the same DB; a launchd agent doesn't source ~/.profile.
          # macOS data dir = ~/.local/share/opencode (xdg-basedir fallback).
          OPENCODE_DB = "${config.home.homeDirectory}/.local/share/opencode/opencode.db";
          OPENCODE_DISABLE_CHANNEL_DB = "1";
          PATH = lib.concatStringsSep ":" [
            "${pkgs.nodejs}/bin"
            "${pkgs.neovim}/bin"
            "/usr/bin"
            "/bin"
          ];
        };
        RunAtLoad = true;
        KeepAlive = true;
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/pigeon-daemon.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/pigeon-daemon.err.log";
      };
    };

    # Nix OpenSSH 10.6p2 ssh-agent on a fixed socket path so hybrid PQ keys
    # (ssh-mldsa44-ed25519) work across interactive shells and launchd tunnels
    # (macOS's built-in Apple ssh-agent does not support ML-DSA hybrid keys).
    # If ~/.ssh/id_mldsa44_ed25519 exists and a passphrase is stored in macOS
    # Keychain under service `ssh-mldsa44-ed25519-passphrase`, it is unlocked
    # automatically on login so persistent tunnels survive reboots.
    nix-ssh-agent = {
      enable = true;
      config = {
        ProgramArguments = [
          "/bin/sh"
          "-c"
          ''
            sock="${config.home.homeDirectory}/.ssh/nix-agent.sock"
            mkdir -p "${config.home.homeDirectory}/.ssh"
            chmod 700 "${config.home.homeDirectory}/.ssh"
            rm -f "$sock"
            (
              i=0
              while [ ! -S "$sock" ] && [ "$i" -lt 10 ]; do
                sleep 1
                i=$((i + 1))
              done
              key="${config.home.homeDirectory}/.ssh/id_mldsa44_ed25519"
              if [ -S "$sock" ] && [ -f "$key" ]; then
                sentinel="$(${pkgs.coreutils}/bin/mktemp "/tmp/nix-ssh-askpass.XXXXXX")"
                askpass="${pkgs.writeShellScript "ssh-askpass-keychain" ''
                  # Answer at most once so a stale Keychain passphrase cannot
                  # trigger an infinite ssh-add retry loop.
                  [ -f "$NIX_SSH_ASKPASS_ONCE" ] || exit 0
                  rm -f "$NIX_SSH_ASKPASS_ONCE"
                  exec /usr/bin/security find-generic-password -s ssh-mldsa44-ed25519-passphrase -w
                ''}"
                if NIX_SSH_ASKPASS_ONCE="$sentinel" \
                     SSH_AUTH_SOCK="$sock" \
                     SSH_ASKPASS="$askpass" \
                     SSH_ASKPASS_REQUIRE=force \
                     ${pkgs.coreutils}/bin/timeout 15 \
                     ${pkgs.openssh}/bin/ssh-add "$key" </dev/null >/dev/null; then
                  # Export Nix OpenSSH's agent into the user's GUI launchd domain
                  # once the hybrid key is loaded so GUI apps and child shells
                  # pick up ~/.ssh/nix-agent.sock automatically.
                  /bin/launchctl setenv SSH_AUTH_SOCK "$sock" || true
                else
                  echo "nix-ssh-agent: failed to auto-load $key (wrong/missing Keychain item ssh-mldsa44-ed25519-passphrase?)" >&2
                fi
                rm -f "$sentinel"
              fi
            ) &
            exec ${pkgs.openssh}/bin/ssh-agent -D -a "$sock"
          ''
        ];
        RunAtLoad = true;
        KeepAlive = true;
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/nix-ssh-agent.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/nix-ssh-agent.err.log";
      };
    };

    # Persistent SSH tunnels for development port forwarding.
    # Keeps LocalForward ports (dev servers, OAuth callbacks) and RemoteForward
    # ports (CDP, chatgpt-relay) alive without a dedicated terminal tab.
    # Uses the *-tunnel SSH hosts defined in update-ssh-config.sh.
    devbox-dev-tunnel = {
      enable = true;
      config = {
        ProgramArguments = [
          "/bin/sh"
          "-c"
          (sshTunnelCommand { host = "devbox-tunnel"; })
        ];
        RunAtLoad = true;
        KeepAlive = true;
        StartInterval = 30;  # Safety net if activation leaves the agent loaded but idle
        ThrottleInterval = 120;  # Outlast server-side ClientAliveInterval cleanup (~90s)
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/devbox-dev-tunnel.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/devbox-dev-tunnel.err.log";
      };
    };

    cloudbox-dev-tunnel = {
      enable = true;
      config = {
        ProgramArguments = [
          "/bin/sh"
          "-c"
          (sshTunnelCommand {
            host = "cloudbox-tunnel";
            fallbackHost = "cloudbox-tunnel-direct";
            iapConfig = "${config.home.homeDirectory}/.config/gcloud-tunnel/config";
          })
        ];
        RunAtLoad = true;
        KeepAlive = true;
        StartInterval = 30;  # Safety net if activation leaves the agent loaded but idle
        ThrottleInterval = 120;  # Outlast server-side ClientAliveInterval cleanup (~90s)
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/cloudbox-dev-tunnel.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/cloudbox-dev-tunnel.err.log";
      };
    };

    # Grafana OSS on cloudbox, reachable at http://127.0.0.1:3001 on this Mac.
    #
    # SOCKET-ACTIVATED: launchd owns :3001 and spawns one `ssh -W` per accepted
    # connection, so nothing is connected while nobody is looking at Grafana.
    #
    # Grafana on cloudbox listens on 127.0.0.1:3000 only (hosts/cloudbox/grafana.nix).
    # Mac port 3001 avoids colliding with any local service on 3000.
    # Grafana's server.root_url is configured as http://127.0.0.1:3001/, so links
    # it generates (and quota-watch alert payloads) assume this local port.
    #
    # Uses the `cloudbox-chart` ssh host block and its dedicated ControlMaster/
    # ControlPath (`cloudboxChartForward` above) to avoid paying the ~2-3s IAP
    # handshake on concurrent cold browser requests.
    #
    # StandardErrorPath is load-bearing, not logging garnish. In nowait inetd
    # mode launchd hands the accepted socket to stdin, stdout AND stderr, so
    # without this redirect ssh's own chatter would be written into the HTTP
    # response. Deliberately no StandardOutPath: stdout must stay the socket.
    cloudbox-grafana-tunnel = {
      enable = true;
      config = {
        ProgramArguments = [ "/bin/sh" "-c" (cloudboxChartForward 3000) ];
        inetdCompatibility = { Wait = false; };
        Sockets = {
          Listeners = {
            SockNodeName = "127.0.0.1";
            SockServiceName = "3001";
            SockType = "stream";
            SockFamily = "IPv4";
          };
        };
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/cloudbox-grafana-tunnel.err.log";
      };
    };

    # gclpr clipboard server.
    # Exposes macOS pbcopy/pbpaste over signed TCP so remote sessions (via SSH
    # RemoteForward) can copy/paste to the local clipboard through mosh.
    gclpr-server = {
      enable = true;
      config = {
        ProgramArguments = [
          "${localPkgs.gclpr}/bin/gclpr"
          "server"
        ];
        EnvironmentVariables = {
          HOME = config.home.homeDirectory;
          LANG = "en_US.UTF-8";
          LC_CTYPE = "en_US.UTF-8";
          # gclpr reads ~/.gclpr/trusted only at startup; hashing it into the
          # plist triggers setupLaunchAgents to bootout/bootstrap on key changes.
          GCLPR_TRUSTED_SHA256 = builtins.hashString "sha256" gclprTrusted;
        };
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 30;
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/gclpr-server.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/gclpr-server.err.log";
      };
    };

    # codex-lb (ChatGPT/Codex rotator) — darwin/launchd flavor of the systemd
    # unit in codex-lb.nix (which is NixOS-only). Opt-in per host: the wrapper
    # exits 0 when the marker is absent, and KeepAlive.SuccessfulExit=false means
    # launchd does NOT respawn a clean exit — so no marker => stays down; marker
    # present => runs, and a crash (non-zero) is restarted. Bootstrap:
    #   1. touch ~/.codex-lb/enabled
    #   2. launchctl kickstart -k gui/$(id -u)/org.nix-community.home.codex-lb
    #   3. open http://127.0.0.1:2455 and log in ChatGPT account(s)
    #   4. home-switch  (wires opencode via injectCodexLbBaseUrlDarwin)
    codex-lb = {
      enable = true;
      config = {
        ProgramArguments = [
          "/bin/sh" "-c"
          ''
            [ -e "$HOME/.codex-lb/enabled" ] || exit 0
            # --python 3.13, and the version pin: see codex-lb.nix, which holds
            # the rationale for BOTH flavors. KEEP THE VERSION HERE IN SYNC WITH
            # IT — these are two copies of one decision, and they drifted once
            # already (this flavor sat on 1.20.1 with the retired aiohttp<3.14
            # pin after the NixOS side moved to 1.24.0).
            exec ${pkgs.uv}/bin/uvx --python 3.13 --with 'aiohttp<3.15' --from codex-lb==1.24.0 codex-lb --host 127.0.0.1 --port 2455
          ''
        ];
        EnvironmentVariables = {
          HOME = config.home.homeDirectory;
          # bare launchd service has no CA bundle -> httpx CERTIFICATE_VERIFY_FAILED
          SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
          # uvx-generated wrapper shells out to realpath/dirname
          PATH = lib.concatStringsSep ":" [ "${pkgs.coreutils}/bin" "/usr/bin" "/bin" ];
          # Upstream defaults telemetry ON; off here for the same reason as the
          # NixOS flavor (see codex-lb.nix).
          CODEX_LB_TELEMETRY_ENABLED = "false";
        };
        RunAtLoad = true;
        KeepAlive = { SuccessfulExit = false; };
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/codex-lb.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/codex-lb.err.log";
      };
    };

    # teamclaude (Claude Max rotator) — darwin/launchd flavor of the systemd unit
    # in home.devbox.nix. Same opt-in wrapper pattern as codex-lb.
    #
    # THE GATE IS `teamclaude-seeded`, NOT FILE EXISTENCE. This wrapper used to
    # test `[ -e "$HOME/.config/teamclaude.json" ]`, which is not the same
    # question: teamclaude writes a default config with `accounts: []` on almost
    # any CLI invocation, including at the top of `teamclaude login` BEFORE the
    # OAuth flow. So an aborted login left a file that passed the test while the
    # server exited 1 -- and with `KeepAlive.SuccessfulExit = false` below,
    # launchd respawns a non-zero exit, so this WOULD BE an unbounded respawn
    # loop (launchd's default ThrottleInterval is 10s) appending "No accounts
    # configured" to the error log forever. Stated from the specs of the two
    # mechanisms, not from an observation on a Mac -- nothing here can watch
    # that host. Exiting 0 instead is a clean "nothing to do" that KeepAlive
    # does not retry.
    #
    # NOTE THIS ONLY NARROWS THE LOOP, it does not remove it. The check reads
    # the config file; an account list that is non-empty but whose entries are
    # all disabled or unusable still gets past it, and the server still exits 1
    # at runtime and still respawns forever. Only a zero-length list is covered.
    #
    # `teamclaude-seeded` is the single shared implementation of that check --
    # the devbox unit's ExecCondition and injectTeamclaudeBaseUrlDarwin call the
    # same binary, so the three sites cannot drift apart again. Bootstrap:
    #   1. teamclaude login    # PKCE OAuth, needs TTY + browser; repeat per account
    #   2. launchctl kickstart -k gui/$(id -u)/org.nix-community.home.teamclaude
    #   3. home-switch  (wires opencode via injectTeamclaudeBaseUrlDarwin)
    teamclaude = {
      enable = true;
      config = {
        ProgramArguments = [
          "/bin/sh" "-c"
          ''
            ${localPkgs.teamclaude}/bin/teamclaude-seeded || exit 0
            /bin/mkdir -p "$HOME/.local/state/teamclaude"
            exec ${localPkgs.teamclaude}/bin/teamclaude server --headless
          ''
        ];
        EnvironmentVariables = {
          HOME = config.home.homeDirectory;
          TEAMCLAUDE_CONFIG = "${config.home.homeDirectory}/.config/teamclaude.json";
          # Per-response usage ledger (teamclaude#6), exported hourly to
          # johnnymo87/quota-telemetry by quota-telemetry.nix (bead
          # workstation-ynoq.2). No TEAMCLAUDE_CACHE_TTL_FILE here on purpose:
          # the 1h cache-TTL experiment is devbox-only.
          TEAMCLAUDE_USAGE_LOG = "${config.home.homeDirectory}/.local/state/teamclaude/usage.jsonl";
          PATH = "/usr/bin:/bin";
        };
        RunAtLoad = true;
        KeepAlive = { SuccessfulExit = false; };
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/teamclaude.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/teamclaude.err.log";
      };
    };

    # claude-failover-proxy (cfp) -- darwin/launchd flavor of the cloudbox
    # systemd unit in hosts/cloudbox/configuration.nix.
    #
    # WHAT IT BUYS ON THIS MAC: the same budget-gated chain as cloudbox. Claude
    # goes to work-billed Vertex up to $100/day (this Mac's own ledger,
    # separate from cloudbox's), then to the personal Max pool, and to Max
    # first for an account in its final 24h before weekly reset. Mac volume
    # has historically been far below $100/day, so in practice the gate rarely
    # binds here and Max is mainly the final-window sink and the Vertex
    # fallback. (Until 2026-11-17 this host ran CFP_OPUS_MAX_FIRST, i.e. Opus
    # Max-first; see the routing comment below.)
    #
    # VERTEX LEG IS DIRECT, not via an aigateway. cloudbox points
    # CFP_AIGATEWAY_URL at a loopback cost-capture proxy; a laptop has none, and
    # tunnelling to cloudbox's was rejected deliberately -- this Mac must not
    # depend on cloudbox at runtime. The cost is that Mac Claude traffic does
    # not appear in that per-request ledger; cfp's own spend.json/stats.json
    # still meter it, which is what the budget gate actually reads.
    #
    # An HTTPS upstream only works at all because of cfp's C1 fix (v0.9.3,
    # `out.delete('host')` in sanitizeRequestHeaders): Bun's fetch honours a
    # caller-supplied Host for TLS SNI, so forwarding the inbound
    # `127.0.0.1:8789` made every HTTPS Vertex call fail certificate
    # verification. Invisible on cloudbox, which only ever talks plaintext
    # loopback. Do not "restore" header forwarding.
    #
    # The gate is `teamclaude-seeded`, the same marker binary the teamclaude
    # agent above uses -- a liveness probe would be the wrong shape here (see
    # the long comment there) and cfp without a Max pool is pointless anyway.
    claude-failover-proxy = {
      enable = true;
      config = {
        ProgramArguments = [
          "${pkgs.writeShellScript "claude-failover-proxy-start" ''
            set -u

            # No Max pool -> nothing to fail over TO. Exit 0 ("nothing to do")
            # rather than non-zero, which KeepAlive.SuccessfulExit=false would
            # respawn every 10s forever.
            ${localPkgs.teamclaude}/bin/teamclaude-seeded || exit 0

            # cfp REQUIRES this to be non-empty (config.ts throws otherwise) and
            # a throw here is exactly the unbounded-respawn shape described
            # above, so validate before exec'ing rather than after.
            #
            # Loopback callers are in fact exempt from teamclaude's key check,
            # so this is future-proofing against `proxy.trustLoopback: false`
            # rather than something the request path needs today.
            key="$(${pkgs.jq}/bin/jq -r '.proxy.apiKey // empty' \
              "${config.home.homeDirectory}/.config/teamclaude.json" 2>/dev/null || true)"
            if [ -z "$key" ]; then
              echo "cfp: no .proxy.apiKey in teamclaude.json; not starting" >&2
              exit 0
            fi
            export CFP_TEAMCLAUDE_API_KEY="$key"

            exec ${localPkgs.claude-failover-proxy}/bin/claude-failover-proxy
          ''}"
        ];
        EnvironmentVariables = {
          HOME = config.home.homeDirectory;
          PATH = "/usr/bin:/bin";

          # Pinned for the same reason the teamclaude agent and both activations
          # pin it: this wrapper resolves `teamclaude-seeded` against a config
          # path, and if any of those four sites resolved a DIFFERENT file they
          # would disagree about whether a Max pool exists.
          TEAMCLAUDE_CONFIG = "${config.home.homeDirectory}/.config/teamclaude.json";

          CFP_LISTEN_HOST = "127.0.0.1";
          CFP_LISTEN_PORT = "8789";
          CFP_TEAMCLAUDE_URL = "http://127.0.0.1:3456";

          # Direct Vertex. cfp re-bases the inbound Vertex-shaped path onto this
          # origin and forwards the caller's Authorization verbatim, so
          # opencode's own ADC credentials do the authenticating.
          CFP_AIGATEWAY_URL = "https://aiplatform.googleapis.com";

          # Routing matches cloudbox (hosts/cloudbox/configuration.nix, the
          # claude-failover-proxy unit): Opus to Vertex up to CFP_BUDGET_DOLLARS
          # a day, then to the Max pool. CFP_OPUS_MAX_FIRST is deliberately
          # UNSET (unset is off, with no startup warning). It was "true" here
          # until 2026-11-17; cloudbox turned it off on 2026-10-20 because,
          # with Fable unused since Opus 5.5, it put all Claude load on Max and
          # left the Vertex budget idle. Re-enable both hosts together if a new
          # Fable model makes the family split real again.
          #
          # Use-it-or-lose-it (cfp >= v0.11.0, bead claude-failover-proxy-fs1):
          # Opus goes to Max ahead of Vertex while TeamClaude's next target is
          # an account in its final 24h before weekly reset. INERT unless
          # ~/.config/teamclaude.json sets `finalWindowHours` (24, as on
          # cloudbox; it hot-reloads, and a value above 24 disables this with
          # only a teamclaude log warning) -- cfp reads the per-account `finalWindow` flag from
          # teamclaude's status, which is always false at the default of 0.
          # Off = remove the line.
          CFP_OPUS_MAX_FINAL_WINDOW = "true";

          # Gemini through cfp (cfp >= v0.16.0, bead eng-agent-platform-ul4.28.16):
          # goose-serve's GCP_VERTEX_GEMINI_HOST points at cfp, which sends
          # gemini-4-neon streamGenerateContent to the Gemini Enterprise seat
          # (agy) under CFP_GEMINI_AGY_BUDGET_DOLLARS (default $200/day, list
          # price, spend-agy-gemini.json), and forwards everything else
          # unchanged to Vertex (CFP_AIGATEWAY_URL). Seat turns emit `agy`
          # usage events into CFP_EVENTS_PATH, exported hourly by
          # quota-telemetry-export into cloudbox's fleet Neon ledger and cap.
          CFP_GEMINI_AGY_ENABLED = "true";

          CFP_BUDGET_DOLLARS = "100";
          CFP_IDLE_MIGRATE_SECONDS = "300";
          CFP_RESET_HOUR = "0";

          # PINNED, not inherited. cfp otherwise takes the system timezone
          # (Intl.DateTimeFormat), and this machine travels -- a timezone change
          # would silently move the ledger's day boundary, so the daily budget
          # would reset early or late depending on where you opened the laptop.
          CFP_TZ = "America/New_York";

          CFP_STATE_PATH = "${config.home.homeDirectory}/.local/state/claude-failover-proxy/spend.json";

          # Per-request route+usage telemetry (same shape as cloudbox) so
          # quota-telemetry-export --cfp-events exports Mac cash rows
          # (backend <> 'max') to johnnymo87/quota-telemetry (bead
          # eng-agent-platform-ul4.26.9).
          CFP_EVENTS_PATH = "${config.home.homeDirectory}/.local/state/claude-failover-proxy/events.jsonl";
          CFP_EVENTS_RETENTION_DAYS = "30";

          # CFP_ENTERPRISE_API_KEY is deliberately UNSET, as on cloudbox since
          # workstation #820: no enterprise API-key tier, so the chain is
          # Vertex -> Max. cfp logs "enterprise tier: off".
        };
        RunAtLoad = true;
        KeepAlive = { SuccessfulExit = false; };

        # Retry every 30s so the agent SELF-HEALS after the pool is first seeded.
        # Without this there is a real hole: the wrapper exits 0 when teamclaude
        # is unseeded, home-manager skips re-bootstrapping an agent whose plist
        # is unchanged, and nothing else starts it -- so the sequence
        # `teamclaude login` -> `home-switch` would leave activation
        # pointing opencode at :8789 (marker says seeded) while cfp is still not
        # running, and every Claude request would get ECONNREFUSED until someone
        # ran `launchctl kickstart` by hand. While unseeded this costs one exit-0
        # wrapper run per 30s; once cfp is up, launchd will not start a second
        # copy of a running agent. Same RunAtLoad+StartInterval combination the
        # devbox-dev-tunnel agent uses.
        StartInterval = 30;

        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/claude-failover-proxy.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/claude-failover-proxy.err.log";
      };
    };

    # opencode-frontdoor (darwin convergence, workstation-r7uh). Binds
    # 127.0.0.1:4700. See the long rationale at the `opencode-frontdoor` binding
    # in the `let` above for why darwin gets a door rather than a host-special
    # FRONTDOOR_URL default.
    #
    # NO ORDERING DEPENDENCY on the serve pool, and none is needed: launchd has
    # no After= analog, and the door is stateless and degrades-to-anchor (:4096)
    # while pigeon (:4731) or the pool is still coming up. KeepAlive is the
    # Restart=always analog. Unlike the systemd hosts there is deliberately NO
    # X-SwitchMethod=keep-old equivalent -- home-manager's setupLaunchAgents
    # bootouts and re-bootstraps an agent whose plist CHANGED, so a switch that
    # does not alter this plist leaves the running door untouched (which is the
    # property keep-old buys there), and a switch that does alter it applies
    # immediately. The cost is that a door-affecting switch drops in-flight SSE
    # legs; the benefit is that darwin cannot accumulate the stale-door drift
    # that keep-old made possible on cloudbox and devbox.
    #
    # Note the skew direction is INVERTED from devbox's, and the canary's drift
    # text says so. This plist embeds ${opencode-frontdoor}, so any nixpkgs bump
    # that moves the door's closure restarts it on switch -- whereas the serve
    # plists below exec `opencode` off the stable profile path, so an opencode
    # bump does NOT restart them. Darwin's skew risk is therefore door-new /
    # serve-old, not the door-stale / serves-fresh that keep-old produces
    # elsewhere.
    #
    # The canary below still catches the two ways this can go wrong anyway: a
    # failed BOOTOUT pages as version drift, and a failed BOOTSTRAP pages as
    # installed-but-not-loaded. Activation treats neither as an error.
    opencode-frontdoor = {
      # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
      enable = false;
      config = {
        ProgramArguments = [ "${opencode-frontdoor}/bin/opencode-frontdoor" ];
        EnvironmentVariables = {
          HOME = config.home.homeDirectory;
          FRONTDOOR_PORT = "4700";
          PIGEON_DAEMON_URL = "http://127.0.0.1:4731";
          # frontdoor-exempt(C12): the door's own upstream anchor -- it cannot route through itself.
          OPENCODE_ANCHOR_URL = "http://127.0.0.1:4096";
          # Builtins-only app (nothing reads NODE_ENV today) -- set for
          # convention/consistency with the other two hosts.
          NODE_ENV = "production";
        };
        RunAtLoad = true;
        KeepAlive = true;
        # The door doubles connection count (client socket + upstream socket per
        # proxied request); raise the fd ceiling well above launchd's default.
        SoftResourceLimits = { NumberOfFiles = 65536; };
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/opencode-frontdoor.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/opencode-frontdoor.err.log";
      };
    };

    # opencode-frontdoor's own liveness canary. Port of the cloudbox SYSTEM
    # oneshot / devbox systemd.user oneshot to launchd (StartInterval=60 is the
    # OnCalendar=minutely analog). Same decision table, so that a reader of any
    # of the three can read the other two:
    #
    #   no HTTP response x2  -> door-side wedge      -> forensics + restart
    #   503 + anchor healthy x2 -> door-side sickness -> forensics + restart
    #   503 + anchor also down  -> real backend outage -> leave the door alone
    #   200 + version drift x2  -> PAGE a human (never auto-restart)
    #
    # Two host-specific departures, both forced:
    #
    # 1. FORENSICS. There is no /proc on darwin, so the cgroup/wchan/thread
    #    dumps have no analog. `sample` is the closest equivalent that works on
    #    a wedged JS loop without privileges, and it is what actually answers
    #    "where was it stuck" for a node process. It is bounded to 3s so the
    #    canary cannot itself become the thing that overruns.
    #
    # 2. NO reset-workspace LOCK GUARD. The other two hosts skip a run while
    #    /tmp/reset-workspace.lock is held, because a deliberate pool bounce
    #    makes the door legitimately 503 and would be misread as sickness.
    #    reset-workspace is Linux-only (home.base.nix:645-650 gates it on
    #    isLinux), so darwin has no analogous lock to check.
    #
    #    Darwin is NOT bounce-free, though -- `opencode-serve-pool-restart`
    #    below does exactly that by hand. What makes the missing guard safe is
    #    narrower than "no bounces happen": the door's /healthz is `pigeon ||
    #    anchor` (pkgs/opencode-frontdoor/src/healthz.ts), so a SERVE-only bounce
    #    still answers 200 and the sickness branch cannot fire at all. The guard
    #    becomes necessary the day anything here bounces PIGEON alongside the
    #    serves, or reset-workspace is ported. Port it WITH them; the failure
    #    mode is a canary restart stacked on top of a deliberate reset.
    opencode-frontdoor-canary = {
      # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
      enable = false;
      config = {
        ProgramArguments = [
          "${pkgs.writeShellScript "opencode-frontdoor-canary" ''
            set -u
            # A launchd agent's PATH is minimal -- be explicit. /bin and
            # /usr/bin are appended for launchctl and sample, which are OS
            # binaries with no nixpkgs equivalent.
            export PATH="${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.gnugrep pkgs.gnused pkgs.findutils ]}:/bin:/usr/bin"
            STATE=/tmp/opencode-frontdoor-canary
            mkdir -p "$STATE"
            LABEL=${frontdoorLabel}
            PLIST=${frontdoorPlist}
            PORT=4700
            DOMAIN="gui/$(id -u)"
            FAILFILE="$STATE/fails"
            SICKFILE="$STATE/sick"

            # Only police the door when it's supposed to be up. An agent nobody
            # asked to run must not accrue failures. But "not loaded" splits into
            # two cases that look identical to launchctl and are opposite in
            # meaning, and conflating them reintroduces exactly the silent dead
            # :4700 this whole change exists to kill:
            #
            #   plist ABSENT  -> nobody asked for a door here. Clear and exit.
            #   plist PRESENT -> home-manager installed it and the bootstrap did
            #                    not take. setupLaunchAgents installs the plist
            #                    BEFORE bootstrapping and runs under `set +e`
            #                    ("continue processing even if this agent
            #                    fails"), so a failed bootstrap leaves precisely
            #                    this state and activation reports success.
            #
            # Note the asymmetry with the drift branch, which is easy to get
            # backwards: a failed BOOTOUT pages as drift (old process still
            # serving, new plist installed), a failed BOOTSTRAP cannot -- there
            # is no process to report a stale version. Only this branch sees it.
            AGENT_STATE=$(launchctl print "$DOMAIN/$LABEL" 2>/dev/null)
            if [ -z "$AGENT_STATE" ]; then
              rm -f "$FAILFILE" "$SICKFILE"
              if [ ! -f "$PLIST" ]; then
                rm -f "$STATE/notloaded" "$STATE/notloaded-alerted"
                exit 0
              fi
              NOTLOADED=$(( $(cat "$STATE/notloaded" 2>/dev/null || echo 0) + 1 ))
              echo "$NOTLOADED" > "$STATE/notloaded"
              echo "WARNING: $PLIST is installed but $LABEL is not loaded ($NOTLOADED/2 consecutive)"
              # Dampened to 2 minutely passes: home-manager's own bootout ->
              # install -> bootstrap window is ~1-2s, so a switch in flight
              # cannot page.
              if [ "$NOTLOADED" -ge 2 ]; then
                NOTLOADED_TEXT=$(cat <<EOF
opencode-frontdoor is NOT RUNNING on the Mac, and nothing is listening on :4700.

home-manager installed its launchd plist but the bootstrap did not take, which activation does not treat as a failure. Every opencode client defaults FRONTDOOR_URL to http://127.0.0.1:4700 -- attach, oc-auto-attach and opencode-launch are all broken until this is fixed, and oc-auto-attach will fail by STALLING for 30s rather than by saying anything useful.

To fix, run:
launchctl bootstrap gui/\$(id -u) $PLIST

If that errors, boot it out first and retry:
launchctl bootout gui/\$(id -u)/$LABEL
launchctl bootstrap gui/\$(id -u) $PLIST

Plist: $PLIST
EOF
)
                ${driftAlert} "$STATE/notloaded-alerted" "notloaded|$PLIST" "$NOTLOADED_TEXT" 900 14400
              fi
              exit 0
            fi
            rm -f "$STATE/notloaded" "$STATE/notloaded-alerted"
            PID=$(printf '%s' "$AGENT_STATE" | sed -n 's/^[[:space:]]*pid = \([0-9]*\).*/\1/p' | head -1)

            capture_and_restart() {
              reason="''${1:-unknown}"
              TS=$(date +%Y%m%dT%H%M%S)
              DUMP="$STATE/wedge-$TS"
              mkdir -p "$DUMP"
              # Bound persistent forensics: keep only the 10 newest wedge dumps.
              ls -dt "$STATE"/wedge-* 2>/dev/null | tail -n +11 | xargs rm -rf 2>/dev/null || true

              printf '%s\n' "$AGENT_STATE" > "$DUMP/launchctl-print" 2>/dev/null || true
              if [ -n "$PID" ] && [ "$PID" != "0" ]; then
                ps -o pid,stat,%cpu,%mem,rss,etime,command -p "$PID" > "$DUMP/ps" 2>/dev/null || true
                # 3s user-space sample. The one thing that can tell a wedged JS
                # event loop from a merely busy one, and the /proc-free analog of
                # the wchan/thread dumps the systemd hosts take.
                sample "$PID" 3 -file "$DUMP/sample.txt" >/dev/null 2>&1 || true
              fi

              echo "RESTARTING $LABEL (reason: $reason, pid=$PID); forensics in $DUMP"
              # -k SIGKILLs the existing process first; a wedged loop will not
              # answer a polite stop, which is the case this branch exists for.
              #
              # BOUNDED. `kickstart -k` blocks until launchd has restarted the
              # job, and inside a ThrottleInterval that has been observed here to
              # take ~2 minutes (see the note on opencode-serve-pool-restart
              # below, where the same timeout is called load-bearing). Unbounded,
              # this canary run would still be sitting here when the next
              # StartInterval fires.
              timeout 15 launchctl kickstart -k "$DOMAIN/$LABEL" || true
              rm -f "$FAILFILE" "$SICKFILE"
            }

            BODY_FILE=$(mktemp)
            trap 'rm -f "$BODY_FILE"' EXIT

            # Probe /healthz WITHOUT -f, capturing body + HTTP status. --max-time
            # 5s MUST stay above the door's FRONTDOOR_ROUTE_TIMEOUT_MS (3000ms),
            # or a healthy-but-degraded 503 is misread as a wedge.
            HTTP_CODE=$(curl -s --max-time 5 --connect-timeout 3 -o "$BODY_FILE" -w "%{http_code}" "http://127.0.0.1:$PORT/healthz")
            CURL_EXIT=$?

            # 1. No HTTP response (frozen loop / dead process)
            if [ "$CURL_EXIT" -ne 0 ] || [ -z "$HTTP_CODE" ] || [ "$HTTP_CODE" -eq 0 ]; then
              rm -f "$SICKFILE"
              THRESHOLD=2
              FAILS=$(( $(cat "$FAILFILE" 2>/dev/null || echo 0) + 1 ))
              echo "$FAILS" > "$FAILFILE"
              echo "WARNING: $LABEL failed /healthz ($FAILS/$THRESHOLD consecutive timeouts/failures)"
              if [ "$FAILS" -ge "$THRESHOLD" ]; then
                capture_and_restart "no response"
              fi
              exit 0
            fi

            # 2. HTTP 200 -> healthy (+ version-drift check)
            if [ "$HTTP_CODE" -eq 200 ]; then
              rm -f "$FAILFILE" "$SICKFILE"
              RUNNING_VER=$(grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$BODY_FILE" | sed -n 's/.*"[[:space:]]*:[[:space:]]*"\([^"]*\)"/\1/p')
              # The darwin analog of `systemctl show -p ExecStart`: the plist in
              # ~/Library/LaunchAgents is what launchd would start, and
              # home-manager's setupLaunchAgents installs it there on every
              # switch that changes it. Read at RUNTIME rather than baking
              # ''${opencode-frontdoor} into this script, deliberately -- a baked
              # path makes a stale canary compare stale-against-stale and report
              # a reassuring "no drift", which is the exact failure class this
              # check exists to catch.
              INSTALLED_PATH=$(grep -o '/nix/store/[^< ]*opencode-frontdoor[^< ]*' "$PLIST" 2>/dev/null | head -1)

              # Both sides must be KNOWN before comparing (cloudbox bead
              # workstation-bcmi). An unparseable side must never alert: this
              # branch PAGES, so a parse failure would page forever about a
              # perfectly healthy door.
              if [ -z "$RUNNING_VER" ]; then
                echo "WARNING: could not parse version from /healthz response"
              elif [ -z "$INSTALLED_PATH" ]; then
                echo "WARNING: could not parse the frontdoor store path out of $PLIST; treating as unknown (no alert)"
              else
                case "$INSTALLED_PATH" in
                  "$RUNNING_VER"*)
                    # Clear throttle + dampener ONLY on confirmed resolution.
                    # Do NOT clear on an unparseable probe: unknown state can
                    # flap and would storm.
                    rm -f "$STATE/drift-alerted" "$STATE/drift-pending"
                    ;;
                  *)
                    echo "WARNING: version drift: running=$RUNNING_VER installed=$INSTALLED_PATH"
                    DRIFT_PENDING=$(( $(cat "$STATE/drift-pending" 2>/dev/null || echo 0) + 1 ))
                    echo "$DRIFT_PENDING" > "$STATE/drift-pending"

                    # Dampened to 2 consecutive minutely passes so a switch that
                    # is mid-bootstrap (plist already installed, process not yet
                    # replaced) can't page.
                    if [ "$DRIFT_PENDING" -ge 2 ]; then
                      DRIFT_TEXT=$(cat <<EOF
opencode-frontdoor is running stale code on the Mac.

To fix, run:
launchctl kickstart -k gui/\$(id -u)/$LABEL

IMPORTANT: Also check the serve pool. Restarting only the front door creates dangerous version skew if the serves remain on old code -- an old serve 404s the door's session-scoped routes. Both are launchd agents; \`launchctl kickstart -k\` each of org.nix-community.home.opencode-serve-0/-1 too if they are also stale.

If a kickstart does not clear this, the installed plist itself is stale (home-manager's bootstrap failed). Re-run: home-switch

Running store path: $RUNNING_VER
Installed store path: $INSTALLED_PATH

Note: restarting opencode-frontdoor drops in-flight SSE legs, so pick an appropriate moment.
EOF
)
                      # Auto-restart is intentionally omitted, matching cloudbox
                      # and devbox: restarting the door drops all in-flight SSE
                      # connections, and restarting it ALONE manufactures exactly
                      # the door/serve skew warned about above. A human decides.
                      # Backoff base 15m, cap 4h.
                      ${driftAlert} "$STATE/drift-alerted" "$RUNNING_VER|$INSTALLED_PATH" "$DRIFT_TEXT" 900 14400
                    fi
                    ;;
                esac
              fi
              exit 0
            fi

            # 3. HTTP 503 -> cross-probe the anchor (:4096) directly
            if [ "$HTTP_CODE" -eq 503 ]; then
              # frontdoor-exempt(C13): cross-probe the anchor directly, so a door 503 can be
              # distinguished from a genuinely sick pool.
              ANCHOR_CODE=$(curl -s --max-time 5 --connect-timeout 3 -o /dev/null -w "%{http_code}" "http://127.0.0.1:4096/global/health")
              if [ "$ANCHOR_CODE" -eq 200 ]; then
                rm -f "$FAILFILE"
                SICK_THRESHOLD=2
                SICK=$(( $(cat "$SICKFILE" 2>/dev/null || echo 0) + 1 ))
                echo "$SICK" > "$SICKFILE"
                echo "WARNING: door reports 503 but anchor healthy directly ($SICK/$SICK_THRESHOLD consecutive): door-side sickness"
                if [ "$SICK" -ge "$SICK_THRESHOLD" ]; then
                  capture_and_restart "door-side sickness (anchor healthy but door reports 503)"
                fi
              else
                rm -f "$FAILFILE" "$SICKFILE"
                echo "both backends genuinely down (anchor unreachable directly too, status=$ANCHOR_CODE); door alive, not restarting"
              fi
              exit 0
            fi

            # 4. Any other status -> loop alive, log it
            echo "WARNING: unexpected /healthz HTTP status: $HTTP_CODE (loop alive, not restarting)"
            rm -f "$FAILFILE" "$SICKFILE"
            exit 0
          ''}"
        ];
        RunAtLoad = false;
        StartInterval = 60;
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/opencode-frontdoor-canary.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/opencode-frontdoor-canary.err.log";
      };
    };
  } // (builtins.listToAttrs (lib.imap0 (i: port: {
    name = "opencode-serve-${toString i}";
    value = {
      # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
      enable = false;
      config = {
        ProgramArguments = [
          "${pkgs.writeShellScript "opencode-serve-start-${toString i}" ''
            export HOME="${config.home.homeDirectory}"
            # mn9r M2: pin opencode.db to one absolute file (see home.base.nix
            # sessionVariables for rationale). A launchd agent doesn't source
            # ~/.profile, so the sessionVariables copy doesn't reach it.
            export OPENCODE_DB="${config.home.homeDirectory}/.local/share/opencode/opencode.db"
            export OPENCODE_DISABLE_CHANNEL_DB=1
            export PATH="${lib.concatStringsSep ":" [
              "${pkgs.git}/bin"
              "${pkgs.openssh}/bin"
              "${pkgs.fzf}/bin"
              "${pkgs.ripgrep}/bin"
              "${pkgs.gh}/bin"
              "${pkgs.bun}/bin"
              # The home profile, wherever this mode of home-manager puts
              # it: ~/.nix-profile standalone (now), /etc/profiles/per-user/
              # $USER as a nix-darwin module (before). Was hardcoded to the
              # latter, which would have left every serve unable to find
              # `opencode` the moment that directory disappeared.
              "${config.home.profileDirectory}/bin"
              "/usr/bin"
              "/bin"
            ]}"

            # GitHub API token from macOS Keychain
            GH_TOKEN_VAL="$(/usr/bin/security find-generic-password -s github-api-token -w 2>/dev/null)" \
              && export GH_TOKEN="$GH_TOKEN_VAL"

            # Google Vertex AI: project from Keychain, ADC from gcloud config
            GCP_VAL="$(/usr/bin/security find-generic-password -s google-cloud-project -w 2>/dev/null)" \
              && export GOOGLE_CLOUD_PROJECT="$GCP_VAL"
            export GOOGLE_APPLICATION_CREDENTIALS="$HOME/.config/gcloud/application_default_credentials.json"
            export GOOGLE_CLOUD_LOCATION="global"

            # mn9r M5/M4 activation: each serve runs the per-session lease CAS against
            # pigeon's routing DB (the SAME file as pigeon's PIGEON_DAEMON_DB_PATH, DM5-1).
            export OPENCODE_ROUTING_DB="${routingDbPath}"
            export OPENCODE_SERVE_ID="serve-${toString i}"

            # REGISTRY PORT FENCE (bead pigeon-13p) -- see the long rationale in
            # hosts/cloudbox/configuration.nix. Exported so children inherit this
            # slot's DECLARED port; a throwaway `opencode serve` spawned from a
            # session binds a different port and is refused (exit 20). Unset =
            # unarmed, so the binary release and this rebuild are order-independent.
            export OPENCODE_SERVE_EXPECTED_PORT="${toString port}"
            # REGISTRY PID FENCE (bead workstation-4b1q). The port fence above is
            # port-ONLY: it has no interface check, so a nested
            # `opencode serve --hostname ::1 --port <port>` binds alongside the real
            # serve on 127.0.0.1:<port>, passes the port fence, and claims the slot.
            # $$ closes that (and the socket/host variants) at once: a child inherits
            # this VARIABLE but can never inherit this PID.
            #
            # LOAD-BEARING: `exec` below. It makes the serve REPLACE this shell, so
            # the serve's own pid IS $$. Drop the `exec` and the serve becomes a
            # child with a different pid and refuses to register (exit 21). That is
            # not a comment you may trust -- users/dev/test-serve-pid-fence.sh
            # asserts it at build time via `nix flake check`.
            #
            # Unset = fence unarmed (serve logs a warning and behaves as before), so
            # the opencode-patched release and this rebuild can land in either order.
            export OPENCODE_SERVE_EXPECTED_PID=$$

            exec opencode serve --port ${toString port} --hostname 127.0.0.1
          ''}"
        ];
        RunAtLoad = true;
        KeepAlive = true;
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/opencode-serve-${toString i}.out.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/opencode-serve-${toString i}.err.log";
      };
    };
  }) servePool.ports));

  # Bash (Darwin-specific layer on top of home.base.nix).
  programs.bash = {
    # Homebrew bash (used by iTerm2 Custom Command) doesn't have SYS_BASHRC
    # compiled in, so it skips /etc/bashrc for non-login interactive shells.
    # Source it explicitly to pick up nix-darwin's set-environment (PATH with
    # ~/.nix-profile/bin and the system profile, TERMINFO_DIRS, XDG_*, etc.).
    # mkBefore so it runs before home.base.nix's initExtra and the
    # mkAfter block below (Keychain reads depend on /usr/bin/security on PATH).
    initExtra = lib.mkMerge [
      (lib.mkBefore ''
        if [ -z "$__ETC_BASHRC_SOURCED" ] && [ -r /etc/bashrc ]; then
          source /etc/bashrc
        fi
      '')
      (lib.mkAfter ''
      # GitHub API token for gh CLI (from macOS Keychain)
      GH_TOKEN_VAL="$(/usr/bin/security find-generic-password -s github-api-token -w 2>/dev/null)" && export GH_TOKEN="$GH_TOKEN_VAL"
      unset GH_TOKEN_VAL

      # DoltHub REST API token for creating DoltHub databases (from macOS Keychain)
      DOLTHUB_VAL="$(/usr/bin/security find-generic-password -s dolthub-api-token -w 2>/dev/null)" && export DOLTHUB_API_TOKEN="$DOLTHUB_VAL"
      unset DOLTHUB_VAL

      # Atlassian config (from macOS Keychain)
      ATLASSIAN_SITE_VAL="$(/usr/bin/security find-generic-password -s atlassian-site -w 2>/dev/null)" && export ATLASSIAN_SITE="$ATLASSIAN_SITE_VAL"
      unset ATLASSIAN_SITE_VAL

      ATLASSIAN_EMAIL_VAL="$(/usr/bin/security find-generic-password -s atlassian-email -w 2>/dev/null)" && export ATLASSIAN_EMAIL="$ATLASSIAN_EMAIL_VAL"
      unset ATLASSIAN_EMAIL_VAL

      ATLASSIAN_CLOUD_ID_VAL="$(/usr/bin/security find-generic-password -s atlassian-cloud-id -w 2>/dev/null)" && export ATLASSIAN_CLOUD_ID="$ATLASSIAN_CLOUD_ID_VAL"
      unset ATLASSIAN_CLOUD_ID_VAL

      # Atlassian API token for nvim Atlassian commands (from macOS Keychain)
      ATLASSIAN_VAL="$(/usr/bin/security find-generic-password -s atlassian-api-token -w 2>/dev/null)" && export ATLASSIAN_API_TOKEN="$ATLASSIAN_VAL"
      unset ATLASSIAN_VAL

      # BuildBuddy CLI + bb-test-log helper (from macOS Keychain).
      # BUILDBUDDY_HOST is the org-branded subdomain (no scheme, no path),
      # BUILDBUDDY_API_KEY is the org read API key. Provision with:
      #   security add-generic-password -a "$USER" -s buildbuddy-host -w 'your-org.buildbuddy.io'
      #   security add-generic-password -a "$USER" -s buildbuddy-api-key -w 'YOUR_KEY'
      BUILDBUDDY_HOST_VAL="$(/usr/bin/security find-generic-password -s buildbuddy-host -w 2>/dev/null)" && export BUILDBUDDY_HOST="$BUILDBUDDY_HOST_VAL"
      unset BUILDBUDDY_HOST_VAL

      BUILDBUDDY_API_KEY_VAL="$(/usr/bin/security find-generic-password -s buildbuddy-api-key -w 2>/dev/null)" && export BUILDBUDDY_API_KEY="$BUILDBUDDY_API_KEY_VAL"
      unset BUILDBUDDY_API_KEY_VAL

      # Azure DevOps PAT for private artifact registry (from macOS Keychain)
      AZDO_VAL="$(/usr/bin/security find-generic-password -s azure-devops-pat -w 2>/dev/null)" && export SYSTEM_ACCESSTOKEN="$AZDO_VAL"
      unset AZDO_VAL
      if [ -n "$SYSTEM_ACCESSTOKEN" ]; then
        export ADO_NPM_PAT_B64="$(printf '%s' "$SYSTEM_ACCESSTOKEN" | base64)"
      fi

      # GCP project for Vertex AI (from macOS Keychain)
      GCP_VAL="$(/usr/bin/security find-generic-password -s google-cloud-project -w 2>/dev/null)" && export GOOGLE_CLOUD_PROJECT="$GCP_VAL"
      unset GCP_VAL

      # Bundler private gem source credentials (from macOS Keychain)
      BUNDLE_VAL="$(/usr/bin/security find-generic-password -s bundle-gem-fury-io -w 2>/dev/null)" && export BUNDLE_GEM__FURY__IO="$BUNDLE_VAL"
      unset BUNDLE_VAL
      BUNDLE_VAL="$(/usr/bin/security find-generic-password -s bundle-enterprise-contribsys-com -w 2>/dev/null)" && export BUNDLE_ENTERPRISE__CONTRIBSYS__COM="$BUNDLE_VAL"
      unset BUNDLE_VAL
      BUNDLE_VAL="$(/usr/bin/security find-generic-password -s bundle-gems-graphql-pro -w 2>/dev/null)" && export BUNDLE_GEMS__GRAPHQL__PRO="$BUNDLE_VAL"
      unset BUNDLE_VAL
      # Vendor-encoded private gem source: Bundler env var name is
      # BUNDLE_<HOST_UPPER_WITH_DOTS_AS_DOUBLE_UNDERSCORES>. Compose dynamically
      # from a Keychain-stored host so the vendor name doesn't appear in source.
      # Provision with:
      #   security add-generic-password -a "$USER" -s bundle-source-host  -w 'fury.example.com'
      #   security add-generic-password -a "$USER" -s bundle-source-token -w 'TOKEN'
      _bundle_host="$(/usr/bin/security find-generic-password -s bundle-source-host -w 2>/dev/null)"
      _bundle_token="$(/usr/bin/security find-generic-password -s bundle-source-token -w 2>/dev/null)"
      if [ -n "$_bundle_host" ] && [ -n "$_bundle_token" ]; then
        _bundle_var="BUNDLE_$(printf '%s' "$_bundle_host" | tr '[:lower:]' '[:upper:]' | sed 's/\./__/g')"
        export "$_bundle_var=$_bundle_token"
        unset _bundle_var
      fi
      unset _bundle_host _bundle_token

      # Datadog CLI credentials (from macOS Keychain): Personal Access Token
      # (DD_PAT, Bearer auth).
      export DD_SITE="us3.datadoghq.com"
      DD_PAT_VAL="$(/usr/bin/security find-generic-password -s dd-pat -w 2>/dev/null)" && export DD_PAT="$DD_PAT_VAL"
      unset DD_PAT_VAL

      # ba CLI credentials (from macOS Keychain)
      # GITHUB_API_TOKEN is the GoBA token ba uses for self-updates (same token as GH_TOKEN)
      GITHUB_API_TOKEN_VAL="$(/usr/bin/security find-generic-password -s github-api-token -w 2>/dev/null)" && export GITHUB_API_TOKEN="$GITHUB_API_TOKEN_VAL"
      unset GITHUB_API_TOKEN_VAL
      JENKINS_API_TOKEN_VAL="$(/usr/bin/security find-generic-password -s jenkins-api-token -w 2>/dev/null)" && export JENKINS_API_TOKEN="$JENKINS_API_TOKEN_VAL"
      unset JENKINS_API_TOKEN_VAL
      JENKINS_USER_VAL="$(/usr/bin/security find-generic-password -s jenkins-user -w 2>/dev/null)" && export JENKINS_USER="$JENKINS_USER_VAL"
      unset JENKINS_USER_VAL
      # Jenkins hostname (org-identifying; see the reading-jenkins-builds skill).
      # Also read by scripts/update-ssh-config.sh for the cloudbox RemoteForward.
      JENKINS_HOST_VAL="$(/usr/bin/security find-generic-password -s jenkins-host -w 2>/dev/null)" && export JENKINS_HOST="$JENKINS_HOST_VAL"
      unset JENKINS_HOST_VAL

      # Point interactive shells at Nix OpenSSH 10.6's ssh-agent once the hybrid
      # ML-DSA key is actually loaded in it (same gate as the persistent tunnels,
      # so generating a key before servers authorize it cannot disrupt existing keys).
      if [ -S "$HOME/.ssh/nix-agent.sock" ]; then
        _nix_agent_keys="$(SSH_AUTH_SOCK="$HOME/.ssh/nix-agent.sock" ${pkgs.openssh}/bin/ssh-add -l 2>/dev/null || true)"
        case "$_nix_agent_keys" in
          *MLDSA44-ED25519*) export SSH_AUTH_SOCK="$HOME/.ssh/nix-agent.sock" ;;
        esac
        unset _nix_agent_keys
      fi
    '')
    ];
    profileExtra = lib.mkAfter ''
      # Point login shells (including non-interactive `bash -l -c`) at Nix
      # OpenSSH 10.6's ssh-agent once the hybrid ML-DSA key is loaded in it.
      if [ -S "$HOME/.ssh/nix-agent.sock" ]; then
        _nix_agent_keys="$(SSH_AUTH_SOCK="$HOME/.ssh/nix-agent.sock" ${pkgs.openssh}/bin/ssh-add -l 2>/dev/null || true)"
        case "$_nix_agent_keys" in
          *MLDSA44-ED25519*) export SSH_AUTH_SOCK="$HOME/.ssh/nix-agent.sock" ;;
        esac
        unset _nix_agent_keys
      fi
    '';
    shellAliases = {
      ssdb = "screenshot-to-devbox";
      # Why `mosh` is not the real mosh here: see mosh-via-ssh-config.
      mosh = "mosh-via-ssh-config";
    };
  };

  # SSH: manages .ssh/config
  programs.ssh.enable = lib.mkForce false;

  home.sessionVariables = {
    # Enable Exa AI-backed websearch and codesearch tools in OpenCode.
    # These call mcp.exa.ai with no API key (free tier). If rate-limited (429),
    # obtain a free key at exa.ai and set OPENCODE_ENABLE_EXA=https://mcp.exa.ai/mcp?exaApiKey=<key>
    OPENCODE_ENABLE_EXA = "1";
  };

  # Ensure ~/.ssh/config starts with `IgnoreUnknown UseKeychain` BEFORE Nix
  # OpenSSH 10.6p2 lands on PATH, so interactive ssh/scp/git/mosh never fail
  # on macOS's Apple-only `UseKeychain` directive during or after home-switch,
  # and route cloudbox/devbox directly to ~/.ssh/nix-agent.sock via IdentityAgent
  # so clean or non-bash login shells (`zsh -l`, `env -i`, scripts, GUI apps)
  # authenticate with the hybrid ML-DSA key even without SSH_AUTH_SOCK exported.
  home.activation.sshNixCompat = lib.hm.dag.entryAfter ["writeBoundary"] ''
    ssh_cfg="${config.home.homeDirectory}/.ssh/config"
    marker_start="# BEGIN nix-openssh-compat managed block"
    marker_end="# END nix-openssh-compat managed block"
    agent_start="# BEGIN nix-agent-hosts managed block"
    agent_end="# END nix-agent-hosts managed block"
    if [ -f "$ssh_cfg" ]; then
      if ! ${pkgs.gnugrep}/bin/grep -qxF "$marker_start" "$ssh_cfg"; then
        tmp="$(${pkgs.coreutils}/bin/mktemp "''${ssh_cfg}.tmp.XXXXXX")"
        {
          printf '%s\n' "$marker_start"
          printf '# Nix OpenSSH 10.6p2 does not recognise Apple UseKeychain; ignoring it\n'
          printf '# here keeps both Nix ssh and /usr/bin/ssh working on one ~/.ssh/config.\n'
          printf 'IgnoreUnknown UseKeychain\n'
          printf '%s\n\n' "$marker_end"
          cat "$ssh_cfg"
        } > "$tmp"
        chmod 600 "$tmp"
        mv "$tmp" "$ssh_cfg"
      fi

      agent_hosts="cloudbox cloudbox-* devbox devbox-*"
      for _h in cloudbox devbox; do
        _ip="$(${pkgs.gawk}/bin/awk -v h="$_h" '$1=="Host" && $2==h{f=1; next} f && $1=="Host"{f=0} f && $1=="HostName"{print $2; exit}' "$ssh_cfg" 2>/dev/null || true)"
        if [ -n "$_ip" ]; then
          agent_hosts="$agent_hosts $_ip"
        fi
      done

      _n_as="$(${pkgs.gnugrep}/bin/grep -cxF "$agent_start" "$ssh_cfg" || true)"
      _n_ae="$(${pkgs.gnugrep}/bin/grep -cxF "$agent_end" "$ssh_cfg" || true)"
      _n_ce="$(${pkgs.gnugrep}/bin/grep -cxF "$marker_end" "$ssh_cfg" || true)"
      if [ "$_n_as" -eq "$_n_ae" ] && [ "$_n_ce" -ge 1 ]; then
        tmp="$(${pkgs.coreutils}/bin/mktemp "''${ssh_cfg}.tmp.XXXXXX")"
        ${pkgs.gawk}/bin/awk \
          -v cs="$marker_end" \
          -v as="$agent_start" \
          -v ae="$agent_end" \
          -v hosts="$agent_hosts" '
          $0 == as { skip = 1; next }
          $0 == ae { skip = 0; next }
          !skip { print }
          $0 == cs {
            print as
            print "# Route NixOS hosts that require ssh-mldsa44-ed25519 directly to the"
            print "# Nix OpenSSH ssh-agent so plain ssh works in zsh/clean/GUI shells too."
            print "Host " hosts
            print "    IdentityAgent ~/.ssh/nix-agent.sock"
            print "Host *"
            print ae
          }
        ' "$ssh_cfg" > "$tmp"
        chmod 600 "$tmp"
        mv "$tmp" "$ssh_cfg"
      else
        echo "sshNixCompat: skipping nix-agent-hosts update due to unbalanced markers in $ssh_cfg" >&2
      fi
    fi
  '';

  # On Darwin, dotfiles creates symlinks that HM also wants to manage.
  # Remove dotfiles symlinks before HM tries to create its own.
  # Also clean up renamed/removed skills and commands.
  home.activation.ensureProjects = let
    mkLine = name: p: ''
      ensure_repo ${lib.escapeShellArg name} ${lib.escapeShellArg p.url}
    '';
    lines = lib.concatStringsSep "\n" (lib.mapAttrsToList mkLine projects);
  in lib.hm.dag.entryAfter ["writeBoundary"] ''
    ensure_repo() {
      local name="$1"
      local url="$2"
      local dir="${config.home.homeDirectory}/Code/$name"

      if [ -d "$dir/.git" ]; then
        return 0
      fi

      echo "Cloning $name to ~/Code ..."
      GIT_SSH_COMMAND="/usr/bin/ssh" ${pkgs.git}/bin/git clone --recursive "$url" "$dir"
    }

    mkdir -p "${config.home.homeDirectory}/Code"
    ${lines}

    # gcloud reauth harness: COPIED, deliberately not home.file-symlinked.
    #
    # node resolves a bare import like `puppeteer-core` by walking up from the
    # file's REALPATH, so a symlink into the nix store sends it hunting for
    # node_modules under /nix/store and it never finds the one npm put next to
    # the link. Tried it that way first: the probe died with ERR_MODULE_NOT_FOUND
    # on the first run after switching. Real files keep resolution local.
    #
    # `cp` unconditionally so an edit to the asset actually lands, and npm
    # install afterwards (idempotent; no-ops when already satisfied).
    reauthLib="${config.home.homeDirectory}/.local/lib/gcloud-reauth"
    mkdir -p "$reauthLib"
    cp -f "${assetsPath}/gcloud-reauth/e2e.mjs" \
          "${assetsPath}/gcloud-reauth/idp-session-probe.mjs" \
          "${assetsPath}/gcloud-reauth/bg-page.mjs" \
          "${assetsPath}/gcloud-reauth/raise-signin.mjs" \
          "${assetsPath}/gcloud-reauth/package.json" \
          "$reauthLib/"
    chmod u+w "$reauthLib"/*.mjs "$reauthLib/package.json"
    (cd "$reauthLib" \
      && PATH="${pkgs.nodejs}/bin:$PATH" ${pkgs.nodejs}/bin/npm install --no-audit --no-fund --silent) \
      || echo "⚠ gcloud-reauth: npm install failed; the reauth harness will not run"

    # Keychain item naming the remote host the reauth drives (public repo).
    if ! /usr/bin/security find-generic-password -s gcloud-reauth-remote -w >/dev/null 2>&1; then
      echo ""
      echo "⚠ Keychain item gcloud-reauth-remote not set. Run:"
      echo "    security add-generic-password -a \"$USER\" -s gcloud-reauth-remote -w <ssh-host-alias>"
      echo ""
    fi

    # Post-clone: install pigeon dependencies
    if [ -d "${config.home.homeDirectory}/Code/pigeon" ] && [ ! -d "${config.home.homeDirectory}/Code/pigeon/node_modules" ]; then
      echo "Installing pigeon dependencies ..."
      (cd "${config.home.homeDirectory}/Code/pigeon" && PATH="${pkgs.nodejs}/bin:$PATH" ${pkgs.nodejs}/bin/npm install)
    fi

    # Check if pigeon Keychain secrets are populated
    if ! /usr/bin/security find-generic-password -s pigeon-ccr-api-key -w >/dev/null 2>&1; then
      echo ""
      echo "⚠ Pigeon Keychain secrets not found. Run: pigeon-setup-secrets"
      echo ""
    fi
  '';

  # Deploy the shared DoltHub credential used by `bd dolt push/pull` to back up
  # the git-free beads issue DB (remote configured in .beads/config.yaml). macOS
  # has no sops, so the Ed25519 JWK keypair lives in the Keychain. Populate it
  # once with (the value is the single-line JWK from ~/.dolt/creds/<keyid>.jwk):
  #   security add-generic-password -a "$USER" -s dolthub-jwk -w '<jwk-json>'
  # This writes a real 0600 ~/.dolt/creds/<keyid>.jwk and points
  # config_global.json at it. Skips cleanly if the Keychain entry is absent.
  home.activation.deployDoltCreds = lib.hm.dag.entryAfter [ "writeBoundary" "linkGeneration" ] ''
    set -euo pipefail

    keyid="6fnahnt9ls5iud8ac4eulmqf535p13co1jcjrluch86ve"
    jwk="$(/usr/bin/security find-generic-password -s dolthub-jwk -w 2>/dev/null || true)"

    if [ -z "$jwk" ]; then
      echo "deployDoltCreds: skipping (dolthub-jwk not in Keychain; run: security add-generic-password -a \"\$USER\" -s dolthub-jwk -w '<jwk-json>')"
    else
      creds_dir="$HOME/.dolt/creds"
      mkdir -p "$creds_dir"

      tmp="$(mktemp "$creds_dir/$keyid.jwk.tmp.XXXXXX")"
      printf '%s' "$jwk" > "$tmp"
      mv "$tmp" "$creds_dir/$keyid.jwk"
      chmod 600 "$creds_dir/$keyid.jwk"

      # Point dolt at this credential without dropping any other config keys.
      cfg="$HOME/.dolt/config_global.json"
      existing="{}"
      [ -f "$cfg" ] && existing="$(cat "$cfg")"
      ctmp="$(mktemp "$HOME/.dolt/config_global.json.tmp.XXXXXX")"
      printf '%s' "$existing" | ${pkgs.jq}/bin/jq --arg k "$keyid" '.["user.creds"] = $k' > "$ctmp"
      mv "$ctmp" "$cfg"

      echo "deployDoltCreds: dolt credential deployed"
    fi
  '';

  # 1Password's Touch ID unlock in a Chrome started with --user-data-dir.
  # The extension unlocks by asking the desktop app over native messaging, and
  # Chrome looks for the host manifest under <user-data-dir>/NativeMessagingHosts
  # rather than the default profile's directory. Symlinked, not copied: 1Password
  # rewrites the default-dir manifest when it starts. Chrome-gcloud is left alone
  # (nobody browses in it), and Chrome-Agent is explicitly unlinked so its
  # 1Password extension runs standalone against a dedicated agent vault.
  home.activation.linkOnePasswordNativeHost = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    appsup="$HOME/Library/Application Support"
    manifest="$appsup/Google/Chrome/NativeMessagingHosts/com.1password.1password.json"
    agent_manifest="$appsup/Chrome-Agent/NativeMessagingHosts/com.1password.1password.json"
    if [ -L "$agent_manifest" ] || [ -e "$agent_manifest" ]; then
      run rm -f "$agent_manifest"
    fi
    if [ ! -e "$manifest" ]; then
      echo "linkOnePasswordNativeHost: skipping ($manifest missing; is the 1Password app installed?)"
    else
      for p in Chrome-VQA-Citadels; do
        [ -d "$appsup/$p" ] || continue
        run mkdir -p "$appsup/$p/NativeMessagingHosts"
        run ln -sfn "$manifest" "$appsup/$p/NativeMessagingHosts/com.1password.1password.json"
      done
    fi
  '';

  home.activation.prepareForHM = lib.hm.dag.entryBefore ["checkLinkTargets"] ''
    if [ -L ~/.bashrc ]; then rm -f ~/.bashrc; fi
    if [ -L ~/.bash_profile ]; then rm -f ~/.bash_profile; fi
    if [ -L ~/.profile ]; then rm -f ~/.profile; fi
    if [ -L ~/.bashrc.d ]; then rm -f ~/.bashrc.d; fi
    rm -f ~/.gnupg/gpg.conf 2>/dev/null || true
    rm -f ~/.gnupg/gpg-agent.conf 2>/dev/null || true
    rm -f ~/.gnupg/dirmngr.conf 2>/dev/null || true
    rm -f ~/.gnupg/common.conf 2>/dev/null || true
    # Neovim: remove dotfiles-managed files before HM takes over
    rm -f ~/.config/nvim/init.lua 2>/dev/null || true
    rm -rf ~/.config/nvim/lua/user 2>/dev/null || true
    rm -rf ~/.config/nvim/lua/config 2>/dev/null || true
    rm -rf ~/.config/nvim/lua/plugins 2>/dev/null || true
    rm -f ~/.config/nvim/lua/ccremote.lua 2>/dev/null || true
    rm -f ~/.config/nvim/lua/pigeon.lua 2>/dev/null || true
    rm -f ~/.bazelrc 2>/dev/null || true
  '';

  # cloudbox-grafana-tunnel is deliberately NOT in this list: it is
  # socket-activated, so launchd starts it when something connects to :3001.
  # Kick-starting it would force-run an `ssh -W` with no accepted socket on
  # stdin, which just exits.
  #
  # Plain `kickstart`, NOT `kickstart -k`. This block exists to start a tunnel
  # that is not running; without -k that is exactly what it does, and on a
  # running agent it is a no-op (verified: same pid, same `runs` count).
  #
  # `-k` killed a HEALTHY tunnel on every home-switch, plist changed or not.
  # The far end does not notice the dead client at once: sshd keeps the old
  # session's RemoteForwards (2850 gclpr, 9222, 3033) bound until its
  # ClientAlive check reaps it (~90-120s). Until then every reconnect dies on
  # ExitOnForwardFailure, the retry loop backs off and detours through the
  # direct transport, and the result was a 2-5 minute clipboard/CDP outage
  # after each switch. A plist that DID change is still restarted by
  # setupLaunchAgents' own bootout/bootstrap, which is the only restart needed.
  #
  # The `timeout` stays as a cheap bound. It was added because `kickstart -k`
  # blocked activation for ~2 minutes once (likely ThrottleInterval); plain
  # kickstart should not block, but the bound costs nothing.
  home.activation.startDevTunnels = lib.hm.dag.entryAfter [ "setupLaunchAgents" ] ''
    for agent in devbox-dev-tunnel cloudbox-dev-tunnel; do
      ${pkgs.coreutils}/bin/timeout 10 /bin/launchctl kickstart "gui/$UID/org.nix-community.home.$agent" 2>/dev/null || true
    done
  '';

  # Default model hook for `honk launch` when `--model` is omitted (honk#59,
  # parity with cloudbox in home.cloudbox.nix).
  xdg.configFile."honk/default-model-cmd" = {
    executable = true;
    text = ''
      #!/bin/sh
      exec "${config.home.homeDirectory}/Code/eng-agent-platform/stallwatch/model-switch-on-launch.sh" "$@"
    '';
  };

  # Tmux extra config (disable if you have existing tmux config)
  # Uncomment if tmux conflicts:
  # xdg.configFile."tmux/extra.conf".enable = lib.mkForce false;

  # Auto-expire old home-manager generations (same as Linux)
  # store.options also expires the user nix profile's generations, which
  # nothing else does -- see the matching block in home.devbox.nix.
  services.home-manager.autoExpire = {
    enable = true;
    frequency = "daily";
    timestamp = "-7 days";
    store.cleanup = true;
    store.options = "--delete-older-than 7d";
  };
}
