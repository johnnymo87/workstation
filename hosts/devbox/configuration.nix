# NixOS system configuration for devbox
{ config, pkgs, lib, ... }:

let
  # mn9r M5: serve-pool descriptor (single source of truth in
  # users/dev/serve-pool.nix). devbox = K=2 on ports 4096/4097, serve-0 == :4096.
  # routingDbPath is the file BOTH the serves (OPENCODE_ROUTING_DB, set in the
  # systemd.user opencode-serve@ pool in users/dev/home.devbox.nix) and pigeon
  # (PIGEON_DAEMON_DB_PATH, below) open for the session-lease CAS (DM5-1). It is
  # pigeon's EXISTING unified daemon DB (this service's WorkingDirectory/data/
  # pigeon-daemon.db default — verified present), which holds pigeon's swarm/
  # outbox state AND the routing tables in one file; a fresh path would orphan
  # that state. pigeon already created the routing schema there (checksum
  # e5c8e409..., version 1) so serves boot-assert clean.
  servePool = (import ../../users/dev/serve-pool.nix).forHost.devbox;
  # pigeon-odrg: rebuild better-sqlite3 at start if a switch changed the
  # daemon's Node ABI. See users/dev/pigeon-native-check.nix.
  pigeonNativeCheck = import ../../users/dev/pigeon-native-check.nix {
    inherit pkgs;
    repo = "/home/dev/projects/pigeon";
  };
  routingDbPath = "/home/dev/projects/pigeon/packages/daemon/data/pigeon-daemon.db";

  # goose itself is NOT bound here: goose-serve runs /var/lib/goose/current,
  # the approved binary (modules/goose-current.nix).
  agent-secret-env-sh = pkgs.callPackage ../../pkgs/agent-secret-env-sh { };
  # GOOSE_SHELL for goose-serve's tool shells (workstation-pp9r.4), each
  # command in its own capped user scope under goose-agent.slice
  # (workstation-6w7i.7; sizes and slice name in lib/goose-agent.nix, the
  # slice itself ships from users/dev/goose-agent.nix).
  gooseAgent = import ../../lib/goose-agent.nix;
  goose-tool-shell = pkgs.callPackage ../../pkgs/goose-tool-shell {
    inherit (gooseAgent) sliceName;
    inherit (gooseAgent.hosts.devbox) scopeMemoryMax scopeMemorySwapMax;
  };
  cfp-shaper = (pkgs.callPackage ../../pkgs/claude-failover-proxy { }).shaper;

  # lgtm author-side shepherd for devbox-owned repos (lgtm-5ksr.5). Retired in
  # eng-agent-platform-0q1b.73/.43: cloudbox's single shepherd now sweeps all
  # repos (including eternal-machinery, my-podcasts, and yt-to-lichess), reading
  # the single cloudbox agent-wait owner registry and routing wakes/merge notices
  # to cloudbox, devbox, or macOS sessions via pigeon. To roll back, flip back
  # to true AND restore devbox ownership in shepherd/lgtm.yml AND restore
  # agentwait's devbox local owner store (eap#593 removed both). Note: devbox's
  # stall-watch (`evidence.py --shepherd-state`) reads local shepherd state and
  # gets exit 3 (unknown, safe fallback) once devbox state is moved aside.
  enableLgtmShepherd = false;
  # The shepherd's code: eng-agent-platform's shepherd/ package, in that repo's
  # root checkout (as agent-wait runs here). Moved from the deprecated lgtm repo
  # in lgtm-0q1b.68 (plan: eng-agent-platform
  # docs/plans/2026-12-05-shepherd-move-plan.md).
  shepherdDir = "/home/dev/projects/eng-agent-platform/shepherd";
  # Its config is that package's own lgtm.yml (lgtm-0q1b.70), the same file
  # cloudbox reads. Each box reads its own root checkout, so an ownership change
  # takes effect on a box only once that box is deployed: deploy both together.
  # The shepherd no longer needs the ~/projects/lgtm-deploy clone it used to
  # run from.
  shepherdConfig = "${shepherdDir}/lgtm.yml";
  # Shared alert helper (pkgs/opencode-drift-alert), as cloudbox uses it.
  driftAlert = pkgs.callPackage ../../pkgs/opencode-drift-alert { };
in
{
  # Guard: abort activation if applying the wrong host's config.
  # Devbox and cloudbox share arch and user — applying the wrong flake target
  # overwrites system identity, secrets paths, and service configs.
  # Skipped when /etc/hostname doesn't exist yet (fresh nixos-anywhere install).
  system.activationScripts.assertHostname = ''
    expected="devbox"
    current="$(cat /etc/hostname 2>/dev/null || echo "")"
    if [ -n "$current" ] && [ "$current" != "$expected" ]; then
      echo "FATAL: flake target #$expected is being applied on host '$current'." >&2
      echo "This would overwrite $current's system config with $expected's." >&2
      echo "Use: sudo nixos-rebuild switch --flake .#$current" >&2
      exit 1
    fi
  '';

  # Allow unfree packages
  nixpkgs.config.allowUnfree = true;

  # sops-nix configuration
  # Secrets live in the private johnnymo87/workstation-secrets repo, checked out
  # at /var/lib/workstation-secrets (0700 dev:dev) and encrypted with PQ-hybrid
  # age1pq1... (ML-KEM-768+X25519) recipients. Quoted string + validateSopsFiles=false
  # keeps secret files out of /nix/store and out of this public repo.
  sops = {
    defaultSopsFile = "/var/lib/workstation-secrets/devbox.yaml";
    validateSopsFiles = false;
    age = {
      # Key will be at this path on the devbox
      keyFile = "/persist/sops-age-key.txt";
      sshKeyPaths = [ ];
      generateKey = false;
    };
    secrets = {
      # gclpr clipboard bridge private key (NaCl key for signed clipboard requests)
      gclpr_private_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      github_ssh_key = {
        owner = "dev";
        group = "dev";
        mode = "0600";
        path = "/home/dev/.ssh/id_ed25519_github";
      };
      # DoltHub credential (Ed25519 JWK keypair) used by `bd dolt push/pull`
      # to back up the git-free beads issue DB to DoltHub. The same keypair is
      # shared across all hosts; home.activation.deployDoltCreds materializes it
      # at ~/.dolt/creds/<keyid>.jwk and points config_global.json at it.
      dolthub_jwk = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # DoltHub REST API token (distinct from the dolthub_jwk push/pull cred):
      # authenticates the v1alpha1 REST API used to *create* DoltHub databases
      # (POST /api/v1alpha1/database). Exported as DOLTHUB_API_TOKEN.
      dolthub_api_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      cloudflared_tunnel_token = {
        owner = "cloudflared";
        group = "cloudflared";
        mode = "0400";
      };
      cloudflare_api_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # claude_personal_oauth_token was declared here until 2026-09-02. Dropped
      # because nothing on devbox consumed it. The comment that used to sit here
      # asserted the @ex-machina/opencode-anthropic-auth plugin did; that is
      # false -- the shipped dist has zero references to CLAUDE_CODE_OAUTH_TOKEN,
      # and on devbox the plugin is deliberately in shape-only mode with a dummy
      # credential (see injectTeamclaudeBaseUrl) while TeamClaude owns the real
      # tokens. The single real consumer was an undeclared `npm i -g
      # @anthropic-ai/claude-code`, since uninstalled.
      #
      # The encrypted value is still in secrets/devbox.yaml, so restoring this
      # is a one-block revert. cloudbox keeps its own copy -- unverified from
      # here, tracked in workstation-bs9g.
      openai_api_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Bot token of the tec-codex Discord bot "TEC Lookup" (app
      # 1574119633336795317; private, no privileged intents, installed only in
      # Jonathan's private test server). Its appearance at
      # /run/secrets/discord_bot_token starts tec-codex-bot.path ->
      # tec-codex-bot (users/dev/tec-codex-bot.nix). tec-codex-toi.9.6.
      discord_bot_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # The tec-codex bot API's own OpenAI key (tec-codex-toi.9.30): restricted
      # service-account key in project tec-codex-bot (text-embedding-3-small
      # only, $5/month enforced hard limit, 60 RPM / 60k TPM). Read by
      # tec-codex-bot-api via CODEX_BOT_OPENAI_API_KEY_FILE
      # (users/dev/tec-codex-bot.nix); separate from the agents' openai_api_key.
      tec_codex_bot_openai_api_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Google Gemini API key for OpenCode (direct API, not enterprise/Code Assist)
      gemini_api_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      r2_account_id = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      r2_access_key_id = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      r2_secret_access_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # reading-archive's READ-ONLY R2 key for the my-podcasts bucket (it reads
      # inbox/raw/*.eml; Cloudflare token "reading-archive R2 read-only
      # (my-podcasts bucket)"). Never substitute the read-write r2_* keys above.
      reading_archive_r2ro_access_key_id = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      reading_archive_r2ro_secret_access_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # GitHub API token (for gh CLI, GH_TOKEN)
      github_api_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Exa API key (for web search in Things Happen digest)
      exa_api_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # CCR worker URL (used by pigeon-daemon)
      ccr_worker_url = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Pigeon daemon secrets (replaces op run)
      ccr_api_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # This machine's own worker key (pigeon-k0qn.8). Only the daemon start
      # script reads it; anything else that talks to the worker keeps
      # ccr_api_key. See pigeon docs/runbooks/per-machine-credentials.md.
      pigeon_worker_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Incoming-webhook URL for #alerts in the devbox Slack workspace
      # (pigeon-4ogz.7/.15). Only the daemon start script reads it, as
      # PIGEON_SLACK_ALARM_WEBHOOK_URL: the direct-fallback alarm for when the
      # worker is unreachable. It can post to that one channel and nothing else.
      # A credential, so it is exported in the start script, never Environment=.
      pigeon_slack_alarm_webhook = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Bearer token for the pigeon daemon's HTTP API. Parity with cloudbox
      # (hosts/cloudbox/configuration.nix), which has had this since the dx8p
      # work; devbox never got it, and that gap is what made the daemon
      # anonymous. `checkAuth` (pigeon/packages/daemon/src/auth.ts:6) is
      # `if (!authToken) return null` -- with no token, auth is not merely weak,
      # it is skipped, and every route answers unauthenticated.
      #
      # owner=dev, NOT the sops-nix root:0400 default: pigeon, the serves and
      # the front door all run as dev and read this file at CALL TIME. A
      # root-only file makes every client silently fall back to sending no
      # header and 401 against an armed daemon.
      pigeon_daemon_auth_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Shared secret between goose-serve and the pigeon daemon's goose runner:
      # goose's GOOSE_SERVER__SECRET_KEY on one side, pigeon's
      # PIGEON_GOOSE_ACP_TOKEN on the other.
      #
      # DELIBERATELY NO restartUnits (parity with cloudbox): goose-serve sets
      # restartIfChanged = false so it does not bounce mid-turn. Listing both
      # units here would restart pigeon-daemon only, creating a split-brain.
      #
      # ROTATING THIS SECRET is therefore a manual, three-unit operation:
      #   sudo systemctl restart goose-serve
      #   systemctl --user restart honkd
      #   sudo systemctl restart pigeon-daemon
      pigeon_goose_acp_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Cloudflare Queue ID (used by my-podcasts-consumer)
      cloudflare_queue_id = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Google Workspace CLI - default account (jonathan.mohrbacher@gmail.com)
      gws_default_client_id = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      gws_default_client_secret = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      gws_default_refresh_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      gws_default_project_id = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Google Workspace CLI - alt account (johnnymo87@gmail.com)
      gws_alt_client_id = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      gws_alt_client_secret = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      gws_alt_refresh_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      gws_alt_project_id = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Lichess personal access token (full-access scope) for the Lichess API.
      lichess_pat = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # TypeSafe AI API key (jev decision model). Read by typesafe-sdk as
      # TYPESAFE_API_KEY; exported in home.devbox.nix and shell-env.ts.
      typesafe_api_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Hetzner Cloud API token (Read & Write, project holding devbox). Lets
      # devbox manage its own volumes/servers with hcloud; read as
      # HCLOUD_TOKEN, exported in home.devbox.nix and shell-env.ts.
      hcloud_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # call-copilot runtime secrets (call-copilot-729.22, design §8.9).
      # These can place REAL PSTN calls (LiveKit SIP trunk -> Twilio), so:
      #   * root:root 0400 (the sops-nix default) -- NOT owner=dev like the
      #     agent-facing secrets above;
      #   * NEVER exported in home.devbox.nix, shell-env.ts, agent-secret-env
      #     or goose-serve/opencode-serve env;
      #   * consumed only via the root-only rendered env file below, which
      #     systemd (PID 1) reads for the call-copilot unit's EnvironmentFile
      #     (unit lands in T13, call-copilot-729.23).
      # DELIBERATELY NO restartUnits: a secret change must never bounce the
      # unit mid-call (T13 sets restartIfChanged = false for the same reason).
      # After rotating one, restart call-copilot by hand between calls.
      # Caller ID and trunk ID stay here, not in public .nix.
      call_copilot_livekit_url = { };
      call_copilot_livekit_api_key = { };
      call_copilot_livekit_api_secret = { };
      call_copilot_livekit_sip_trunk_id = { };
      call_copilot_deepgram_api_key = { };
      call_copilot_caller_id = { };
    };

    # EnvironmentFile for the call-copilot unit (T13): root:root 0400, read by
    # PID 1 before the service starts. OPENAI/GEMINI reuse the existing keys.
    templates."call-copilot.env" = {
      mode = "0400";
      content = ''
        LIVEKIT_URL=${config.sops.placeholder.call_copilot_livekit_url}
        LIVEKIT_API_KEY=${config.sops.placeholder.call_copilot_livekit_api_key}
        LIVEKIT_API_SECRET=${config.sops.placeholder.call_copilot_livekit_api_secret}
        LIVEKIT_SIP_TRUNK_ID=${config.sops.placeholder.call_copilot_livekit_sip_trunk_id}
        DEEPGRAM_API_KEY=${config.sops.placeholder.call_copilot_deepgram_api_key}
        CALL_COPILOT_CALLER_ID=${config.sops.placeholder.call_copilot_caller_id}
        OPENAI_API_KEY=${config.sops.placeholder.openai_api_key}
        GEMINI_API_KEY=${config.sops.placeholder.gemini_api_key}
      '';
    };

  };

  # cloudflared service user
  users.groups.cloudflared = {};
  users.users.cloudflared = {
    isSystemUser = true;
    group = "cloudflared";
    description = "Cloudflare Tunnel daemon user";
  };

  # Cloudflare Tunnel (dashboard-managed with token).
  #
  # NOT "for CCR webhooks", which is what this said until 2026-09-12 and which
  # was actively misleading: the CCR webhook architecture is dead. Slack
  # posts to the Worker (`ccr-router.<...>.workers.dev/slack/<machine>/...`),
  # and this box only calls out: it POLLS the Worker and posts to Slack webhooks
  # (`pigeon/packages/daemon/src/index.ts`). Nothing is pushed in.
  #
  # What the tunnel actually serves is dashboard-managed and invisible to this
  # repo. As of 2026-09-24 it is:
  #   coffee.mohrbacher.dev -> http://127.0.0.1:18473
  #   http_status:404 catch-all
  # Every origin here must also be allowlisted in nixos-fw-cflared-lo below, or
  # it fails closed with 502.
  #
  # Reading it: `curl -s http://127.0.0.1:20241/config` USED to work without a
  # credential, but now times out -- cloudflared's replies to your curl leave
  # on `lo` toward an ephemeral port, and nixos-fw-cflared-lo rejects them. Do
  # not open ephemeral ports to fix a diagnostic. Read it from the dashboard
  # (Zero Trust -> Networks -> Tunnels -> devbox) or with a token holding
  # Cloudflare Tunnel: Read. The API token in sops is 1001-denied on
  # /cfd_tunnel/{id}/configurations.
  systemd.services.cloudflared-tunnel = {
    description = "Cloudflare Tunnel (devbox: coffee)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    serviceConfig = {
      Type = "simple";
      User = "cloudflared";
      Group = "cloudflared";
      OOMScoreAdjust = "500";
      # --token-file, NOT --token "$(cat ...)". Passing the token as an argv
      # element put it in /proc/<pid>/cmdline, which is mode 444 -- so every
      # local uid, including any agent subprocess, could read the full tunnel
      # token despite the sops file being 0400 cloudflared:cloudflared. The
      # file permission was defeated by the command line. A tunnel token alone
      # lets the holder register a new connector from anywhere and serve every
      # hostname on the tunnel.
      #
      # Verified on cloudflared 2025.11.1 and 2026.10.4:
      # `--token-file value [$TUNNEL_TOKEN_FILE]`. pkgs.cloudflared is
      # overridden by overlays/cloudflared.nix (eMudhra security release).
      # EnvironmentFile= is the wrong tool here -- the sops file is a bare
      # token, not KEY=value, so it would need a template. The secret has no
      # trailing newline (184 bytes, checked), so the file is read as-is.
      # Failure mode is loud, never silent: a bad path or flag exits non-zero
      # into the Restart=on-failure loop.
      ExecStart = "${pkgs.writeShellScript "cloudflared-run" ''
        exec ${pkgs.cloudflared}/bin/cloudflared tunnel --no-autoupdate run \
          --token-file ${config.sops.secrets.cloudflared_tunnel_token.path}
      ''}";
      Restart = "on-failure";
      RestartSec = 5;
    };
  };

  # Pigeon daemon service.
  #
  # Deliberately does NOT depend on cloudflared-tunnel.service. It used to
  # (`after=` + `requires=`), which was a rename artifact: commit 58ff034
  # renamed `ccr-webhooks` -> `pigeon-daemon` and carried the dependency across
  # verbatim. The daemon binds loopback and initiates every connection it
  # makes -- it polls the CCR Worker outbound and never receives a push -- so it
  # does not need the tunnel at all. `requires=` was also actively harmful: a
  # cloudflared failure would STOP the daemon, coupling the whole chat
  # notification path to a tunnel it does not use.
  #
  # Boot behaviour is unchanged: the pigeon-stack target still `wants` both
  # units, so both still start.
  systemd.services.pigeon-daemon = {
    description = "Pigeon daemon service";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" "goose-serve.service" ];
    after = [ "network-online.target" "goose-serve.service" ];

    path = [ pkgs.nodejs pkgs.bash pkgs.coreutils pkgs.neovim ];

    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = "dev";
      OOMScoreAdjust = "500";
      WorkingDirectory = "/home/dev/projects/pigeon/packages/daemon";
      Environment = [
        "HOME=/home/dev"
        "NODE_ENV=production"
        "CCR_MACHINE_ID=devbox"
        # mn9r M2: pin opencode.db to one absolute file (see home.base.nix
        # sessionVariables for full rationale). pigeon revive spawns opencode
        # that must hit the same DB; a system service doesn't source ~/.profile.
        "OPENCODE_DB=/home/dev/.local/share/opencode/opencode.db"
        "OPENCODE_DISABLE_CHANNEL_DB=1"
        # mn9r M5: the K serve endpoints in port order (index i -> serve-<i>, so
        # this MUST match servePool.ports ordering — both come from
        # users/dev/serve-pool.nix). PIGEON_SERVE_LIVENESS=self flips pigeon off
        # its HTTP health-poller onto the serves' own heartbeats (M4 D1a), and
        # PIGEON_DAEMON_DB_PATH pins the routing DB to the same file the serves
        # open as OPENCODE_ROUTING_DB (DM5-1). Mirrors the cloudbox pigeon config.
        # frontdoor-exempt(C9): pigeon's data-plane fan-out; it must address every serve to route and reconcile them
        "PIGEON_SERVE_ENDPOINTS=${servePool.endpointsCsv}"
        "PIGEON_SERVE_LIVENESS=self"
        "PIGEON_DAEMON_DB_PATH=${routingDbPath}"
        # Goose ACP server endpoint for pigeon goose runner (points at honkd proxy)
        "PIGEON_GOOSE_ACP_URL=ws://127.0.0.1:4280/acp"
        # A human /launch without --backend starts a goose session on this machine
        # (pigeon#259; workstation-6w7i.11). Jonathan, 2026-11-23, accepting the
        # Slack gaps (no /interrupt, attachments or /launch --mcp, bead .13): "Yes".
        # `--backend opencode` still works per launch. If goose is unconfigured
        # here (token missing unsets the URL below), unnamed launches are refused
        # in chat, never silently sent to opencode. swarm_launch is unaffected.
        # Rollback: delete this line and rebuild (restarts pigeon-daemon).
        "PIGEON_LAUNCH_DEFAULT_BACKEND=goose"
        # Who may leave a message for a pull-mode session or prompt a topic-bound
        # goose session: the owner's user id in the devbox Slack workspace
        # (pigeon-4ogz.15). The Telegram id went with Telegram (pigeon-4ogz.13).
        "PIGEON_PULL_ALLOWED_USER_IDS=U0CKTGLSULR"
        # His devbox-workspace Slack user id (not a secret). The direct-fallback
        # alarm prefixes <@id> only when PIGEON_SLACK_NOTIFY_OWNER=1, which is
        # deliberately NOT set: Jonathan wants no pushes for now (pigeon design
        # PR #231). Adding that line later turns the alarm mention on.
        "PIGEON_SLACK_OWNER_USER_ID=U0CKTGLSULR"
        # workstation-debug: widen the heartbeat-staleness window before a serve
        # is flagged "dead". opencode serve is single-threaded; a CPU-heavy turn
        # (or GC/swap stall) blocks its event loop and starves the 5s heartbeat
        # fiber, so the default 15s falsely declares a live, busy serve dead and
        # ServeHealthPoller.sweepStale → reassignFromDeadServe migrates its
        # sessions (churn + historically killed in-flight runs). The real fix is
        # pigeon-side (reassignFromDeadServe now skips sessions whose lease is
        # still valid); this is defense-in-depth churn reduction. CEILING: keep
        # <= serveLeaseTtl(30s) − serveRenewInterval(10s) = 20s, else a dead serve
        # can linger in listHealthy past its lease expiry and get re-picked.
        "PIGEON_SERVE_STALE_MS=20000"
        # Cross-machine swarm relay (pigeon-k0qn.11). ACCEPT_FROM: machines whose
        # swarm messages this daemon takes from the worker; SEND=1: relay a
        # message whose target is on another machine instead of failing it.
        # Receive is safe only because every machine is in the worker's
        # SHARED_KEY_REFUSED_MACHINES (per-machine keys). Rollback: delete both
        # lines and rebuild; queued relays then come back to their senders as
        # delivery.failed (never_collected), nothing is lost silently.
        "PIGEON_SWARM_RELAY_ACCEPT_FROM=cloudbox,macbook"
        "PIGEON_SWARM_RELAY_SEND=1"
        # Remote launch (pigeon-k0qn.18). FROM: machines whose agents may start a
        # fresh headless opencode session HERE, with any prompt in any directory
        # (pigeon's swarm_launch tool; no per-launch approval, by Jonathan's choice,
        # so listing a machine trusts it with a shell here). SEND=1: agents here may
        # launch on machines that list this one. Receiving also needs the relay SEND
        # above, since the launched session reports back by swarm. Every launch posts
        # a notice to #alerts from this machine. Rollback: delete both lines
        # and rebuild; launches queued for this machine return to their requesters
        # as never_collected.
        "PIGEON_REMOTE_LAUNCH_FROM=cloudbox,macbook"
        "PIGEON_REMOTE_LAUNCH_SEND=1"
      ];
      ExecStart = "${pkgs.writeShellScript "pigeon-daemon-start" ''
        set -euo pipefail
        export CCR_WORKER_URL="$(cat /run/secrets/ccr_worker_url)"
        # This machine's own worker key. The use-shared-worker-key file switches to
        # the shared key, which is DEAD as a rollback: every machine is in the
        # worker's SHARED_KEY_REFUSED_MACHINES, and since Telegram's deletion
        # (pigeon-4ogz.13) the shared key cannot post anywhere either.
        if [ -s /run/secrets/pigeon_worker_key ] && [ ! -e "$HOME/.config/pigeon/use-shared-worker-key" ]; then
          export CCR_API_KEY="$(cat /run/secrets/pigeon_worker_key)"
        else
          export CCR_API_KEY="$(cat /run/secrets/ccr_api_key)"
        fi
        # Slack direct-fallback alarm (pigeon-4ogz.15): #alerts incoming webhook.
        # Degrade, never die: a missing secret leaves the daemon on whatever
        # other alarm path it has, instead of `set -e` killing it.
        if [ -s ${config.sops.secrets.pigeon_slack_alarm_webhook.path} ]; then
          export PIGEON_SLACK_ALARM_WEBHOOK_URL="$(cat ${config.sops.secrets.pigeon_slack_alarm_webhook.path})"
        else
          echo "pigeon-daemon: ${config.sops.secrets.pigeon_slack_alarm_webhook.path} missing or empty; no Slack direct-fallback alarm" >&2
        fi
        # Must match goose-serve's GOOSE_SERVER__SECRET_KEY. Degrade gracefully
        # if missing/empty (disables goose backend rather than killing pigeon-daemon).
        if [ -r /run/secrets/pigeon_goose_acp_token ]; then
          PIGEON_GOOSE_ACP_TOKEN="$(cat /run/secrets/pigeon_goose_acp_token)"
          if [ -n "$PIGEON_GOOSE_ACP_TOKEN" ]; then
            export PIGEON_GOOSE_ACP_TOKEN
          else
            echo "pigeon-daemon: /run/secrets/pigeon_goose_acp_token is EMPTY; disabling the goose backend" >&2
            unset PIGEON_GOOSE_ACP_TOKEN PIGEON_GOOSE_ACP_URL
          fi
        else
          echo "pigeon-daemon: /run/secrets/pigeon_goose_acp_token missing or unreadable; disabling the goose backend" >&2
          unset PIGEON_GOOSE_ACP_URL
        fi
        # Arms the daemon's bearer auth. Without this the daemon answers EVERY
        # route unauthenticated (auth.ts:6 short-circuits on a falsy token), and
        # on 2026-09-12 it was doing so to the public internet through this
        # tunnel's `ccr` hostname -- `POST /swarm/send` returned 400 (body
        # validation) rather than 401, i.e. auth was never entered.
        #
        # Every client resolves the token at CALL TIME from this same path, so
        # no serve-pool bounce or front-door restart is needed to adopt it.
        #
        # NOTE: /health and /outbox/stats stay anonymous BY DESIGN (auth.ts:11-14)
        # so monitoring can probe them. A 200 from /health therefore proves
        # nothing about whether auth is on -- test an authenticated route like
        # /swarm/send and require 401. An earlier review mistook that 200 for a
        # missing-auth finding.
        #
        # ROLLBACK: delete this line, rebuild, restart pigeon. Every client's
        # Authorization header becomes a harmless no-op again.
        export PIGEON_DAEMON_AUTH_TOKEN="$(cat /run/secrets/pigeon_daemon_auth_token)"
        # frontdoor-exempt(C1): pigeon is the router the door DEPENDS on; door->pigeon->door is a startup cycle
        export OPENCODE_URL="http://127.0.0.1:4096"
        ${pigeonNativeCheck}
        exec ${pkgs.nodejs}/bin/node /home/dev/projects/pigeon/node_modules/tsx/dist/cli.mjs /home/dev/projects/pigeon/packages/daemon/src/index.ts
      ''}";
      Restart = "on-failure";
      RestartSec = 5;
      # 78 = pigeonNativeCheck: better-sqlite3 does not load and a rebuild did
      # not fix it. Restarting cannot help, so stop and show as failed. Fix
      # node_modules (the journal names the command), then restart by hand.
      RestartPreventExitStatus = 78;

      # workstation-9f7a: pigeon's logs get their own journal, so its retention
      # stops being decided by whichever unit on the box is noisiest.
      #
      # WHY: the 2026-07-14 pigeon outage went undiagnosed for 16+ days, and by
      # then the evidence was gone. Not for want of persistence -- Storage was
      # already persistent -- but because the SHARED journal sits at its 4G cap
      # and evicts oldest-first, giving ~6 days. pigeon-daemon writes 2.6 MB/day;
      # opencode-frontdoor was writing 203 MB/day (57% of the whole journal), so
      # pigeon's forensics were collateral damage from a 78x noisier neighbour.
      # The companion commit cuts the door's volume ~88%, but that only buys time
      # until the next noisy unit. A namespace makes pigeon structurally immune:
      # its own directory, its own cap, its own 90-day retention (see
      # environment.etc."systemd/journald@pigeon.conf" below). At 2.6 MB/day,
      # 90 days is ~230 MB.
      #
      # !! ERGONOMIC BREAK, READ THIS !!
      #   journalctl -u pigeon-daemon.service                       <- NO APP OUTPUT
      #   journalctl --namespace=pigeon -u pigeon-daemon.service    <- correct
      # It does NOT error, and it is worse than empty. PID 1 is not namespaced, so
      # systemd's OWN lifecycle lines (Started/Stopped/Consumed ... CPU time) still
      # land in the DEFAULT journal while every application line goes to the
      # namespace. Measured at the 2026-08-11 cutover: 5 systemd lines in the
      # default journal, 0 in the namespace, and 0 application lines in the default
      # journal afterwards. A query returning a few plausible lines is far more
      # convincing than one returning none, so "running but logging nothing, must
      # be wedged" is an easy wrong call -- the exact false-negative-instrument
      # shape that has already misled investigations here.
      # Audited before landing: no automated consumer in this repo reads
      # pigeon's journal -- the six `journalctl` sites in deployable Nix all
      # target other units -- so nothing AUTOMATED silently goes blind.
      #
      # The consumers that DO break are agent-facing: this repo's
      # troubleshooting-nixos-host skill (updated here) and the pigeon repo's
      # daemon-operations / daemon-troubleshooting / swarm-operations /
      # cross-device-deployment skills, which are updated in a companion PR
      # there. Those skills are exactly what gets reached for during the kind of
      # incident this change exists to make diagnosable, so they must land before
      # or with this. (This originally also carved out the chromebook, which ran
      # pigeon as a USER service and was NOT namespaced. That host has since
      # been decommissioned, so no such carve-out is needed anymore.)
      #
      # NOTE this captures oc-auto-attach too, which pigeon spawns and which
      # inherits the unit's stdio. Deliberate -- it is pigeon's story -- and the
      # 2.6 MB/day figure already includes it, being measured per-unit. (The tmux
      # PANES it opens are NOT affected: a pane's stdio is its pty, so pane output
      # was never in the journal to begin with.)
      #
      # A subtler consequence: LogNamespace implies PrivateMounts=yes. If a tmux
      # SERVER is ever started by oc-auto-attach before a human has one running,
      # that server forks from this unit and inherits the namespace and the
      # private mount namespace for its whole lifetime -- every pane in it would
      # then log into pigeon's namespace and see host-invisible mounts. Today the
      # tmux server is started from a login session, so this does not arise; if
      # panes ever start behaving oddly, check which cgroup tmux is in.
      #
      # Existing history does NOT migrate: logs written before this change stay
      # in the default journal. For ~6 days after deploy, old evidence is in one
      # place and new evidence in the other.
      #
      # ROLLBACK: delete this line and rebuild; pigeon logs to the default journal
      # again from its next restart. Note the namespace directory is then ORPHANED
      # -- systemd-journald@pigeon never runs again, so MaxRetentionSec stops being
      # enforced and the data sits there indefinitely. Remove it by hand:
      #   sudo rm -rf /var/log/journal/$(cat /etc/machine-id).pigeon
      LogNamespace = "pigeon";

      # Without this the identifier is `<nix-store-hash>-pigeon-daemon-start`,
      # which CHANGES ON EVERY REBUILD -- so `journalctl -t pigeon-daemon` has
      # never worked, and no identifier-based filter could survive a deploy.
      SyslogIdentifier = "pigeon-daemon";
    };
  };

  # cfp-shaper: request shaper frontend for TeamClaude (Anthropic Max pool).
  # TeamClaude rotates personal Max accounts and injects OAuth bearer tokens,
  # but does not shape requests. Anthropic refuses unshaped Claude Max subscription
  # traffic (requires Claude Code headers/beta tags); cfp-shaper adapts standard
  # Anthropic requests into Claude-Code-shaped requests before forwarding them to
  # TeamClaude on 127.0.0.1:3456. Binds loopback only (127.0.0.1:3457) and runs
  # keyless (TeamClaude exempts localhost from API keys).
  #
  # Defined as a NixOS system service (not home-manager) to keep cfp-shaper
  # out of the home-dev closure, keeping home-dev public and cached in CI.
  systemd.services.cfp-shaper = {
    description = "Claude failover proxy traffic shaper for TeamClaude";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = "dev";
      Environment = [
        "CFP_SHAPER_HOST=127.0.0.1"
        "CFP_SHAPER_PORT=3457"
        "CFP_TEAMCLAUDE_URL=http://127.0.0.1:3456"
      ];
      ExecStart = "${cfp-shaper}/bin/cfp-shaper";
      Restart = "always";
      RestartSec = 5;
    };
  };

  systemd.services.goose-serve = {
    description = "Goose ACP server (backend for pigeon /launch --backend goose)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" "cfp-shaper.service" ];
    after = [ "network-online.target" "cfp-shaper.service" ];

    # Bouncing kills in-flight turns, so do NOT restart on unrelated rebuilds.
    # See hosts/cloudbox/configuration.nix for full rationale.
    restartIfChanged = false;

    # Full path so tools spawned by goose's developer extension have access
    # to all standard CLI tools, matching cloudbox / opencode-serve.
    path = [ "/run/wrappers" config.system.path "/home/dev/.nix-profile" "/home/dev/.local" ];

    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = "dev";
      WorkingDirectory = "/home/dev";
      Environment = [
        "HOME=/home/dev"
        "GOOSE_MODE=auto"
        "GOOSE_DISABLE_KEYRING=true"
        # Default provider/model for NEW sessions. Note: GOOSE_PROVIDER/GOOSE_MODEL
        # are only defaults; goose 1.54 switches provider/model per session via
        # ACP set_config_option.
        "GOOSE_PROVIDER=anthropic"
        "GOOSE_MODEL=claude-opus-5-5"
        # Route Anthropic requests through cfp-shaper -> TeamClaude.
        "ANTHROPIC_HOST=http://127.0.0.1:3457"
        # Goose requires a non-empty key; cfp-shaper discards it and TeamClaude
        # injects the OAuth token from the active personal Max account.
        "ANTHROPIC_API_KEY=teamclaude-managed"
        # Preserve 1.54 auto-compact threshold (0.8 * 1M context = 800k tokens on Opus)
        # instead of 1.60's default 225k limit. Inert on 1.54.
        "GOOSE_AUTO_COMPACT_TOKEN_LIMIT=800000"

        # Tool-shell environment (non-interactive git defaults), matching cloudbox.
        "GIT_EDITOR=:"
        "GIT_SEQUENCE_EDITOR=:"
        "EDITOR=:"
        "GIT_PAGER=cat"

        # Run the shell tool through a bash that raises its own oom_score_adj
        # to 500, so at MemoryMax the OOM killer takes a tool command (or one of
        # its workers) rather than goose and every turn it hosts. Unit-level
        # OOMScoreAdjust cannot do this: the shells would inherit it. Keep any
        # future OOMScoreAdjust here BELOW 500, or the raise-only wrapper no-ops
        # and goose ties with its shells. pkgs/goose-tool-shell; bead
        # workstation-pp9r.4.
        #
        # Since workstation-6w7i.7 the same wrapper also runs each command in
        # its own transient user scope under goose-agent.slice (per-command and
        # aggregate caps in lib/goose-agent.nix), so tool commands no longer
        # count against this unit's MemoryMax at all; the floor above now
        # matters only on the wrapper's degrade path (no user manager), where
        # commands run in this cgroup as before. Like the floor, this reaches
        # goose at its next restart (environment), nightly at the latest.
        "GOOSE_SHELL=${goose-tool-shell}/bin/bash"
      ];
      # Tool commands no longer live in this cgroup, so stopping the unit no
      # longer kills them; without this they would outlive goose and the turn
      # that started them. Stopping every goose-agent scope keeps the
      # pre-6w7i.7 semantics on every stop or restart (deploy, crash, nightly).
      # The SCOPES, not the slice: a slice with a stop job still queued makes
      # systemd refuse new scopes in it, which would fail goose's first tool
      # calls after the restart. Scopes carry TimeoutStopSec=30 (the wrapper),
      # inside this 60s bound. `-` prefix: never fail the stop over it. Runs as
      # dev (User=), which needs the user bus at /run/user/<uid>.
      ExecStopPost = "-${pkgs.writeShellScript "goose-serve-stop-tools" ''
        export XDG_RUNTIME_DIR="/run/user/$(${pkgs.coreutils}/bin/id -u)"
        exec ${pkgs.coreutils}/bin/timeout 60 ${pkgs.systemd}/bin/systemctl --user stop 'goose-agent-*.scope'
      ''}";
      ExecStart = "${pkgs.writeShellScript "goose-serve-start" ''
        set -euo pipefail

        read_secret() {
          local path="$1" val
          if [ ! -r "$path" ]; then
            echo "goose-serve: $path missing or unreadable (sops not decrypted?)" >&2
            exit 1
          fi
          val="$(cat "$path")"
          if [ -z "$val" ]; then
            echo "goose-serve: $path is empty" >&2
            exit 1
          fi
          printf '%s' "$val"
        }

        GOOSE_SERVER__SECRET_KEY="$(read_secret /run/secrets/pigeon_goose_acp_token)"
        export GOOSE_SERVER__SECRET_KEY

        # Export OPENAI_API_KEY so sessions can still be switched to OpenAI models.
        if [ -r /run/secrets/openai_api_key ]; then
          OPENAI_API_KEY="$(cat /run/secrets/openai_api_key)"
          if [ -n "$OPENAI_API_KEY" ]; then
            export OPENAI_API_KEY
          fi
        fi

        # Source CLI/tool credentials for goose's tool shells (matching cloudbox).
        source ${agent-secret-env-sh}
        AGENT_SECRET_ENV_SKIP="CLAUDE_CODE_OAUTH_TOKEN GOOGLE_GENERATIVE_AI_API_KEY GEMINI_API_KEY" \
          agent_secret_env_export

        # Preflight config.yaml
        cfg="$HOME/.config/goose/config.yaml"
        if [ ! -r "$cfg" ]; then
          echo "goose-serve: $cfg missing or unreadable; goose cannot resolve its extensions" >&2
          exit 1
        fi

        # The APPROVED goose, not the pin: /var/lib/goose/current (L6,
        # modules/goose-current.nix). A merged pkgs/goose bump does not reach
        # this serve until goose-link moves the link (the cutover, or
        # `sudo goose-link rollback`), so a nightly or crash restart reruns the
        # binary that was running. `goose-link status` compares it to the pin.
        goose=/var/lib/goose/current/bin/goose
        if [ ! -x "$goose" ]; then
          echo "goose-serve: $goose missing or not executable (see modules/goose-current.nix; sudo goose-link status)" >&2
          exit 1
        fi
        exec "$goose" serve --port 4080
      ''}";
      Restart = "always";
      RestartSec = 5;

      # MEMORY CAP (workstation-pp9r.3). Until 2026-11 this unit was uncapped,
      # and it sits in system.slice, OUTSIDE user-1000.slice's 20G cap, so a
      # runaway here (goose itself, or anything a goose tool shell runs: every
      # one is a child in this cgroup) could take the whole 30G host.
      #
      # 6G = what each opencode-serve@'s cap was when this was set (8G since
      # 2026-11-20, users/dev/home.devbox.nix; devbox has
      # no per-command scopes, so there both caps hold the tool commands too). Measured
      # peak over the 45 days to 2026-11-05: 565M (the Nov 4-5 run), so this is
      # 10x headroom for the coordinators this serve hosts.
      #
      # 10G since 2026-11-23 (workstation-6w7i.30): devbox's program WORKERS
      # moved here from opencode-serve@ (worker_harness = "goose"), so their
      # tool commands (mix test, the TEC python suite, pytest) now run in this
      # cgroup. Coordinators alone reached the 6G cap on Nov 11, 18, 20 and 23
      # (7.5-9G read from disk on those days: cache thrash at the cap), and two
      # probe workers took the day's peak from 3.1G to 4.2G. Worst case with the
      # user slice at its 20G cap is 30G of 30G RAM. Swap is zram, inside that
      # RAM, so it is not extra room; the real backstop is earlyoom at <10%
      # MemAvailable, which ranks goose tool commands (adj 500) first. The sum
      # overstates use: both caps count page cache, and the user slice's anon
      # was 8.6G of 20G on 2026-11-21.
      #
      # Max-only, no MemoryHigh, for the reason the opencode serves dropped it:
      # memory.high throttles instead of killing and produced multi-minute
      # silent stalls (workstation-94g8). MemorySwapMax=1G so the cap cannot be
      # relieved into zram indefinitely (the cloudbox h1y6 measurement).
      MemoryMax = "10G";
      MemorySwapMax = "1G";
      # OOMPolicy=continue, NOT systemd's default stop: tool shells live in this
      # cgroup, and with `stop` ANY oom kill in it would end every goose turn on
      # the host, the coordinators' included. With `continue`, a killed child
      # fails one tool call. The cgroup OOM killer picks the highest badness
      # (roughly RSS + oom_score_adj * cap / 1000). Tool shells run at adj 500
      # (GOOSE_SHELL above), so any process a tool command starts outranks goose
      # at 0, even a many-worker job whose workers are each smaller than goose.
      # NOT covered: goose's stdio MCP extensions, which run at goose's value,
      # and a descendant that lowers its own adj again. The flip side: when
      # goose's own heap is what fills the cap, in-flight tool commands are
      # killed one by one before goose is. Were goose killed anyway, the unit
      # exits and Restart=always brings it back (same as `stop`).
      #
      # GOOSE_SHELL, unlike the cgroup limits, is NOT live at switch: it is
      # environment, read when goose starts (next restart, nightly at latest).
      #
      # LIVE AT SWITCH, despite restartIfChanged=false: the switch's
      # daemon-reload re-realizes cgroup limits on the running unit. Check
      # /sys/fs/cgroup/system.slice/goose-serve.service/memory.current first.
      OOMPolicy = "continue";
      # Soft open-files limit (workstation-6w7i.30). systemd's default is 1024
      # soft / 524288 hard, and goose's tool shells inherit the soft one, while
      # opencode bash gets 524288. Measured 2026-11-23 on devbox: eternal-machinery's
      # TEC suite (1980 tests) passes under opencode and errors once under goose
      # with "Too many open files". Applies when goose starts (restart or the
      # nightly), not at switch.
      LimitNOFILE = 524288;
    };
  };

  # workstation-9f7a: the `pigeon` journal namespace declared by
  # systemd.services.pigeon-daemon (LogNamespace = "pigeon").
  #
  # systemd auto-starts systemd-journald@pigeon.service for any unit naming the
  # namespace; NixOS ships the upstream systemd-journald@.service template
  # (verified present at /etc/systemd/system/systemd-journald@.service), so no
  # unit definition is needed here -- only its config.
  #
  # A namespace gets its OWN directory (/var/log/journal/<machine-id>.pigeon)
  # and its OWN size accounting, so these limits are independent of the main
  # journal's. Without a config file it would inherit the same default cap that
  # caused the problem (min(10% of fs, 4G)) and, more importantly, would not be
  # bounded by TIME at all.
  #
  # MaxRetentionSec is the limit that actually matters here. SystemMaxUse=2G is
  # slack: at pigeon's measured 2.6 MB/day, 90 days is ~230 MB, so the size cap
  # should never bind and the age limit is what expires entries. If pigeon ever
  # becomes 20x noisier, the 2G cap stops it eating the disk -- retention then
  # degrades gracefully instead of the disk filling.
  environment.etc."systemd/journald@pigeon.conf".text = ''
    [Journal]
    Storage=persistent
    SystemMaxUse=2G
    MaxRetentionSec=90day
    # 2G would otherwise imply a 256M SystemMaxFileSize, i.e. roughly ONE file
    # for 90 days of data -- coarse rotation and a wide blast radius if a file
    # is ever corrupted. 32M keeps rotation granular.
    SystemMaxFileSize=32M
  '';

  # Optional: Stack target to start/stop both together
  systemd.targets.pigeon = {
    description = "Pigeon stack (cloudflared + daemon)";
    wants = [ "cloudflared-tunnel.service" "pigeon-daemon.service" ];
  };

  # ---------------------------------------------------------------------------
  # lgtm author-side PR shepherd, devbox half (lgtm-5ksr.5; design in lgtm
  # docs/plans/2026-10-02-multi-box-ownership-design.md).
  #
  # RETIRED in eng-agent-platform-0q1b.73/.43 (enableLgtmShepherd = false
  # above): cloudbox's single shepherd now sweeps all repos (including
  # johnnymo87/eternal-machinery, my-podcasts, yt-to-lichess) and routes wakes
  # and merge notices to devbox/Mac sessions over pigeon using cloudbox's
  # agent-wait owner registry. Kept gated here for rollback (rollback also
  # requires reverting eap#593's shepherd/lgtm.yml + agentwait local-store
  # changes).
  #
  # Historical notes (when enabled):
  # Shepherd ONLY. Devbox reviews nothing: no lgtm-run, no reviewer PATs in
  # ~/.config/lgtm/tokens (boxes.devbox.reviewers is [] in lgtm.yml).
  #
  # No OPENCODE_URL and no front-door exemption, on purpose: the shepherd never
  # talks to a serve. It reads ~/.local/share/opencode/opencode.db directly for
  # attribution and liveness, and wakes sessions through pigeon's /swarm/send
  # (PIGEON_DAEMON_URL default, loopback :4731; bearer token read at call time
  # from /run/secrets/pigeon_daemon_auth_token). Alerts go to this box's own
  # pigeon /alert, i.e. devbox's Slack #alerts.
  #
  # Runs eng-agent-platform's shepherd/ from that repo's root checkout
  # (shepherdDir); deploy it with shepherd/src/deployMain.ts. Reads that
  # package's lgtm.yml (shepherdConfig).
  # ---------------------------------------------------------------------------
  systemd.services.lgtm-shepherd = lib.mkIf enableLgtmShepherd {
    description = "LGTM author-side PR shepherd sweep (devbox-owned repos)";
    onFailure = [ "lgtm-shepherd-failure.service" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    # A switch never kills a running sweep (a sweep killed between sending a
    # wake and saving the state that records it can send it twice); the next
    # tick runs the new code. See cloudbox's unit. To stop a running sweep at
    # once, `systemctl stop lgtm-shepherd`.
    restartIfChanged = false;
    # No kubectl/azure-cli: rollout watching is off on devbox (no clusters).
    path = [ pkgs.nodejs pkgs.git pkgs.gh pkgs.jq pkgs.curl pkgs.coreutils pkgs.bash ];
    serviceConfig = {
      Type = "oneshot";
      # Type=oneshot defaults to TimeoutStartSec=infinity, and a timer will not
      # start a unit still activating, so one hang would stop the shepherd for
      # good. 1500s copies cloudbox (see its comment); the bound is there for the
      # synchronous opencode.db attribution scan, not GitHub. Not 1200: that is
      # exactly two timer periods and would race the next fire.
      TimeoutStartSec = 1500;
      # Capped because an uncapped job froze this box for 12h on 2026-10-11.
      # Measured 2026-10-13: a steady-state sweep peaks at ~145 MB. The first
      # live sweep (cold, no attribution cache, 4.5 GB opencode.db) peaked at
      # 1.6G, but that is mostly page cache from 1.5G read off disk; clean file
      # pages are reclaimed at the cap before anything is OOM-killed.
      MemoryMax = "2G";
      MemorySwapMax = 0;
      User = "dev";
      Group = "dev";
      WorkingDirectory = shepherdDir;
      Environment = [
        "HOME=/home/dev"
        "LGTM_PROJECTS_DIR=/home/dev/projects"
        # The shepherd package's own config. Explicit, although it is also the
        # loader's default (lgtm.yml in the cwd).
        "LGTM_CONFIG=${shepherdConfig}"
        # Which box this is. lgtm.yml has an `ownership:` block, so the shepherd
        # refuses to start without it.
        "LGTM_BOX=devbox"
        # Kill switch, as on cloudbox. Flipping this (or enableLgtmShepherd)
        # off is the whole rollback story.
        "LGTM_ENABLE_SHEPHERD=1"
        # Wake the authoring session about review threads waiting on it, red
        # CI, merge conflicts and a moved base, instead of texting the human.
        # Bounded in shepherd/src/agentRouting.ts.
        "LGTM_ENABLE_AGENT_ROUTING=1"
        # Tell the authoring session its PR merged. With rollout off, the
        # shepherd writes the pending markers itself (lgtm-5ksr.3.1), so this works
        # without LGTM_ENABLE_ROLLOUT.
        "LGTM_ENABLE_MERGE_NOTICE=1"
        # LGTM_ENABLE_ROLLOUT deliberately unset: no Kubernetes on devbox.
      ];
      ExecStart = "${pkgs.writeShellScript "lgtm-shepherd" ''
        set -euo pipefail
        export PATH="/home/dev/.nix-profile/bin:/home/dev/.local/bin:$PATH"
        if [ ! -f ${shepherdDir}/src/shepherdMain.ts ]; then
          echo "shepherd code missing at ${shepherdDir}; see hosts/devbox/configuration.nix" >&2
          exit 1
        fi
        if [ ! -f ${shepherdConfig} ]; then
          echo "lgtm.yml missing at ${shepherdConfig}; see hosts/devbox/configuration.nix" >&2
          exit 1
        fi
        # `gh search prs --author @me` resolves @me from this token, so the PRs
        # swept are exactly the ones this identity authored.
        export GH_TOKEN="$(cat ${config.sops.secrets.github_api_token.path})"
        # Install only on a fresh checkout; a changed lockfile is deployMain's
        # job (npm ci deletes node_modules first). Warn when what runs is not
        # what merged.
        if [ ! -d ${shepherdDir}/node_modules ]; then
          cd ${shepherdDir}
          ${pkgs.nodejs}/bin/npm ci --no-audit --no-fund
        fi
        if [ ${shepherdDir}/node_modules/.package-lock.json -ot ${shepherdDir}/package-lock.json ]; then
          echo "WARNING: ${shepherdDir}/node_modules is older than package-lock.json; deploy with shepherd/src/deployMain.ts" >&2
        fi
        branch="$(git -C ${shepherdDir} symbolic-ref --short -q HEAD || echo detached)"
        if [ "$branch" != main ]; then
          echo "WARNING: ${shepherdDir} is on $branch, not main" >&2
        fi
        exec ${pkgs.nodejs}/bin/node \
          ${shepherdDir}/node_modules/tsx/dist/cli.mjs \
          ${shepherdDir}/src/shepherdMain.ts
      ''}";
    };
  };

  # Every 10 minutes at :07 (+ up to 60s jitter), around the clock. The phase is
  # load-bearing (lgtm-0re): every lgtm timer on both boxes searches GitHub as
  # the same user, and a shared minute spends one allowance twice -- measured as
  # 5 of 6 discovery legs returning 403 secondary rate limit, silently. Cloudbox
  # runs lgtm-run at :00 and, since lgtm-0q1b.48, its shepherd at :04 and :08
  # with no jitter, so this :07-:08 window shares the :08 minute with it (8
  # searches; accepted there, see the cloudbox timer). Moving this to *:6/10
  # with no jitter would put it two minutes from both cloudbox slots. Do not raise the jitter past ~2 minutes
  # without re-checking.
  #
  # Persistent=false: a missed sweep is worthless, the next one re-derives
  # everything from live GitHub state.
  systemd.timers.lgtm-shepherd = lib.mkIf enableLgtmShepherd {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:7/10";
      Persistent = false;
      RandomizedDelaySec = 60;
      # AccuracySec defaults to 1min and is applied ON TOP of the jitter, which
      # would let this drift toward :09 and cloudbox's :05 shepherd toward :07.
      # Pin it so the window really is :07:00-:08:00.
      AccuracySec = "1s";
    };
  };

  # A failing sweep is silent by nature (the symptom is an author never told),
  # so failure must reach a human. Same helper and backoff as cloudbox.
  systemd.services.lgtm-shepherd-failure = lib.mkIf enableLgtmShepherd {
    description = "Alert that the LGTM shepherd sweep failed";
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      StateDirectory = "lgtm-failure";
      TimeoutStartSec = 60;
      ExecStart = "${pkgs.writeShellScript "lgtm-shepherd-failure" ''
        set -u
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq pkgs.systemd ]}
        RESULT="$(systemctl show lgtm-shepherd -p Result --value 2>/dev/null || echo unknown)"
        ${driftAlert} /var/lib/lgtm-failure/alert-shepherd "lgtm-shepherd:''$RESULT" \
          "devbox LGTM shepherd sweep FAILED (Result=''$RESULT).

While it is failing, nobody is told about PRs in devbox-owned repos
(eternal-machinery, my-podcasts, yt-to-lichess): no author wakes and no
merge notices. Cloudbox does not cover these repos.

Result=timeout means the sweep hit TimeoutStartSec=1500 (likely the opencode.db
attribution scan). Result=oom-kill means it hit MemoryMax=2G. Result=exit-code
means it crashed, or the code at ${shepherdDir} or its config ${shepherdConfig}
is missing.

Check:
  systemctl show lgtm-shepherd -p Result --value
  journalctl -u lgtm-shepherd -n 80 --no-pager" \
          900 14400
      ''}";
    };
  };

  # opencode-serve now runs as a systemd USER service (under user@1000.service),
  # NOT a system service. It was moved so that sessions it spawns are already
  # inside the user manager's cgroup, which lets
  # ~/projects/eternal-machinery/bin/devenv-up place devenv into dev-daemons.slice
  # via `systemd-run --user --scope` (its "Context B" branch) instead of trying
  # to cross from a system service into the dev@ user bus via
  # `--machine=dev@.host` (which fails with "Permission denied"). mn9r M5: serve
  # is now a K-instance pool (templated systemd.user.services."opencode-serve@"
  # behind systemd.user.targets.opencode-serve-pool) defined in
  # users/dev/home.devbox.nix. Linger (users.users.dev.linger below) keeps
  # user@1000.service up at boot so the pool starts without a login.

  # Daily 3 AM workspace reset (cloudbox parity). reset-workspace SIGKILLs all
  # nvims and restarts the opencode-serve-pool.target (each serve leaks
  # ~350 MB -> 8-13 GB over days). No TUI is captured or reopened.
  # devbox nvim is disposable (an opencode-tab host only), so the SIGKILL is
  # safe. Every opencode TUI is hosted under nvim (directly or via an nvim
  # :terminal bash), so the SIGKILL reaps them all via PTY hangup; this is the
  # sole cleanup mechanism (the old age-based reap-stale-opencode timer, which
  # surprise-killed live interactive sessions, has been removed).
  #
  # Runs as User=dev so reset-workspace's `systemd-run --user --scope` re-exec
  # and `systemctl --user restart opencode-serve-pool.target` work (the pool is
  # a USER target on devbox; linger keeps user@1000 up). pigeon-daemon (a SYSTEM unit) is
  # restarted FIRST via passwordless sudo so every session created after the
  # reset registers with a fresh daemon.
  systemd.services.nightly-restart-background = {
    description = "Nightly workspace reset (kill nvims, restart opencode-serve-pool)";
    # Parity with cloudbox: never stop/restart mid-run on an unrelated rebuild.
    restartIfChanged = false;
    stopIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      Environment = [
        "TMUX_TMPDIR=/tmp"
        "PATH=/run/current-system/sw/bin:/home/dev/.nix-profile/bin"
        # mn9r M2: pin opencode.db to one absolute file (see home.base.nix
        # sessionVariables for rationale). The restarted serve pool must hit
        # the same DB the interactive sessions use.
        "OPENCODE_DB=/home/dev/.local/share/opencode/opencode.db"
        "OPENCODE_DISABLE_CHANNEL_DB=1"
        # This oneshot already runs in its own system-slice cgroup, so it does
        # NOT need reset-workspace's `systemd-run --user --scope` survival
        # re-exec. Skipping it also removes a failure mode: a full runtime tmpfs
        # (/run/user/1000) makes every `systemd-run --user` fail with ENOSPC,
        # which previously hard-exited the whole nightly run before any reset
        # work happened (2026-07 devbox outage). See pkgs/reset-workspace.
        "RESET_WORKSPACE_NO_DETACH=1"
        # With NO_DETACH set (above), reset-workspace no longer re-execs via
        # `systemd-run --user --scope`, which was the only thing that provided
        # XDG_RUNTIME_DIR. Running in-place in this system service's clean env,
        # `systemctl --user` (used by pool_scope() to detect the devbox USER
        # pool target) can't reach the user manager and misdetects "system",
        # then dies restarting a nonexistent system target. Supply the runtime
        # dir explicitly so pool_scope() correctly returns "user". (dev = uid
        # 1000; linger keeps /run/user/1000 up.) Regression from 6bd6575.
        "XDG_RUNTIME_DIR=/run/user/1000"
      ];
    };
    script = ''
      /run/wrappers/bin/sudo systemctl restart pigeon-daemon.service
      # Sync /var/lib/goose/current to the merged pkgs/goose pin on origin/main
      # before reset-workspace restarts goose-serve. Fast no-op when already on
      # the pinned store path; realises packages.aarch64-linux.goose without an
      # unattended nixos-rebuild, flips goose-link, probes goose-serve, and
      # rolls back automatically on failure. Never blocks the nightly reset.
      if ! /run/wrappers/bin/sudo ${pkgs.util-linux}/bin/flock -n /var/lib/goose-cutover/run.lock true 2>/dev/null; then
        echo "nightly-restart-background: goose-cutover run.lock is busy; skipping nightly goose sync"
      else
        echo "nightly-restart-background: checking for pending goose pin via goose-cutover@sync-nightly-1.service"
        if ! /run/wrappers/bin/sudo systemctl start goose-cutover@sync-nightly-1.service; then
          echo "WARNING: goose-cutover@sync-nightly-1.service failed (continuing with nightly reset)" >&2
        fi
      fi
      /home/dev/.nix-profile/bin/reset-workspace --yes
    '';
  };

  systemd.timers.nightly-restart-background = {
    description = "Nightly restart of background services at 3 AM ET";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:00:00";
      Persistent = true;
    };
  };

  systemd.services.my-podcasts-consumer = {
    description = "My Podcasts queue consumer";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    path = [ pkgs.python314 pkgs.ffmpeg pkgs.uv pkgs.bash pkgs.coreutils ];

    # /persist is a Hetzner network-attached volume mounted `nofail`, and its
    # mount unit is ordered Before=umount.target ONLY -- nothing holds it before
    # local-fs.target. Without this, a slow volume attach at boot lets the
    # consumer start with /persist absent, silently create a phantom
    # /persist/my-podcasts on the root fs, and open a FRESH EMPTY
    # state.sqlite3: episode dedupe gone, lookback maxed, duplicate publishes,
    # and no alert. The mount never retries, so the shadow state would persist
    # until the next reboot. WorkingDirectory only gets us an implicit
    # RequiresMountsFor on the project dir, which is a different filesystem.
    unitConfig.RequiresMountsFor = "/persist/my-podcasts";

    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = "dev";
      OOMScoreAdjust = "500";
      WorkingDirectory = "/home/dev/projects/my-podcasts";
      Environment = [
        "HOME=/home/dev"
        "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      ];
      ExecStartPre = "${pkgs.writeShellScript "my-podcasts-consumer-setup" ''
        set -euo pipefail
        cd /home/dev/projects/my-podcasts
        ${pkgs.uv}/bin/uv sync --frozen
      ''}";
      ExecStart = "${pkgs.writeShellScript "my-podcasts-consumer-start" ''
        set -euo pipefail
        export PYTHONUNBUFFERED=1
        export CLOUDFLARE_QUEUE_ID="$(cat /run/secrets/cloudflare_queue_id)"
        export OPENAI_API_KEY="$(cat /run/secrets/openai_api_key)"
        export R2_ACCOUNT_ID="$(cat /run/secrets/r2_account_id)"
        export R2_ACCESS_KEY_ID="$(cat /run/secrets/r2_access_key_id)"
        export R2_SECRET_ACCESS_KEY="$(cat /run/secrets/r2_secret_access_key)"
        export CLOUDFLARE_API_TOKEN="$(cat /run/secrets/cloudflare_api_token)"
        export EXA_API_KEY="$(cat /run/secrets/exa_api_key)"
        export GEMINI_API_KEY="$(cat /run/secrets/gemini_api_key)"
        cd /home/dev/projects/my-podcasts
        exec ${pkgs.uv}/bin/uv run python -m pipeline consume
      ''}";
      # `uv sync --frozen` on a cold cache can exceed the 90s default. (The
      # bounded punkt_tab download that used to run here is gone: my-podcasts
      # stopped using nltk when its in-repo TTS renderer replaced ttsjoin.)
      TimeoutStartSec = 180;
      Restart = "on-failure";
      RestartSec = 30;
    };
  };

  systemd.services.fp-digest = {
    description = "Foreign Policy Digest daily podcast generation";
    # opencode-serve is a USER service now (see users/dev/home.devbox.nix); a
    # system service cannot order against a user unit, so the dependency is
    # dropped. fp-digest reaches opencode over its HTTP port (127.0.0.1:4096),
    # which is up continuously thanks to linger + Restart=always on the user
    # service — so the explicit ordering is no longer needed.
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    path = [ pkgs.python314 pkgs.ffmpeg pkgs.uv pkgs.bash pkgs.coreutils ];

    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      WorkingDirectory = "/home/dev/projects/my-podcasts";
      Environment = [
        "HOME=/home/dev"
        "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      ];
      ExecStart = "${pkgs.writeShellScript "fp-digest-start" ''
        set -euo pipefail
        export PYTHONUNBUFFERED=1
        export OPENAI_API_KEY="$(cat /run/secrets/openai_api_key)"
        export GEMINI_API_KEY="$(cat /run/secrets/gemini_api_key)"
        export EXA_API_KEY="$(cat /run/secrets/exa_api_key)"
        export R2_ACCOUNT_ID="$(cat /run/secrets/r2_account_id)"
        export R2_ACCESS_KEY_ID="$(cat /run/secrets/r2_access_key_id)"
        export R2_SECRET_ACCESS_KEY="$(cat /run/secrets/r2_secret_access_key)"
        export CLOUDFLARE_API_TOKEN="$(cat /run/secrets/cloudflare_api_token)"
        cd /home/dev/projects/my-podcasts
        exec ${pkgs.uv}/bin/uv run python -m pipeline fp-digest
      ''}";
      TimeoutStartSec = 600;
    };
  };

  systemd.timers.fp-digest = {
    description = "Run FP Digest daily at 4:30 AM ET Mon-Fri";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "Mon..Fri *-*-* 04:30:00";
      Persistent = true;
      RandomizedDelaySec = "5min";
    };
  };

  systemd.services.the-rundown = {
    description = "The Rundown daily podcast generation";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    path = [ pkgs.python314 pkgs.ffmpeg pkgs.uv pkgs.bash pkgs.coreutils ];

    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      WorkingDirectory = "/home/dev/projects/my-podcasts";
      Environment = [
        "HOME=/home/dev"
        "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      ];
      ExecStart = "${pkgs.writeShellScript "the-rundown-start" ''
        set -euo pipefail
        export PYTHONUNBUFFERED=1
        export OPENAI_API_KEY="$(cat /run/secrets/openai_api_key)"
        export GEMINI_API_KEY="$(cat /run/secrets/gemini_api_key)"
        export EXA_API_KEY="$(cat /run/secrets/exa_api_key)"
        export R2_ACCOUNT_ID="$(cat /run/secrets/r2_account_id)"
        export R2_ACCESS_KEY_ID="$(cat /run/secrets/r2_access_key_id)"
        export R2_SECRET_ACCESS_KEY="$(cat /run/secrets/r2_secret_access_key)"
        export CLOUDFLARE_API_TOKEN="$(cat /run/secrets/cloudflare_api_token)"
        cd /home/dev/projects/my-podcasts
        exec ${pkgs.uv}/bin/uv run python -m pipeline the-rundown
      ''}";
      TimeoutStartSec = 600;
    };
  };

  systemd.timers.the-rundown = {
    description = "Run The Rundown daily at 4:30 AM ET Mon-Fri";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "Mon..Fri *-*-* 04:30:00";
      Persistent = true;
      RandomizedDelaySec = "5min";
    };
  };

  systemd.services.sync-sources = {
    description = "Sync podcast source caches (Zvi, Semafor, Antiwar)";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    path = [ pkgs.python314 pkgs.uv pkgs.bash pkgs.coreutils ];

    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      WorkingDirectory = "/home/dev/projects/my-podcasts";
      Environment = [
        "HOME=/home/dev"
        "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      ];
      ExecStart = "${pkgs.writeShellScript "sync-sources-start" ''
        set -euo pipefail
        export PYTHONUNBUFFERED=1
        export GEMINI_API_KEY="$(cat /run/secrets/gemini_api_key)"
        cd /home/dev/projects/my-podcasts
        exec ${pkgs.uv}/bin/uv run python -m pipeline sync-sources
      ''}";
      TimeoutStartSec = 300;
    };
  };

  systemd.timers.sync-sources = {
    description = "Sync source caches twice daily (4:00 AM and 8:00 PM ET)";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # 04:00 ET: final catch-up just before the daily podcast jobs run.
      # 20:00 ET: capture Semafor's daytime publishing so the next morning's
      # lookback window has a full prior-day corpus to draw from.
      OnCalendar = [
        "*-*-* 04:00:00"
        "*-*-* 20:00:00"
      ];
      Persistent = true;
      RandomizedDelaySec = "5min";
    };
  };

  # System identity
  networking.hostName = "devbox";
  time.timeZone = "America/New_York";
  i18n.defaultLocale = "en_US.UTF-8";

  # Default editor: nvim, not nano.
  #
  # nixpkgs' programs/environment.nix sets `environment.variables.EDITOR =
  # lib.mkDefault "nano"`, which renders into /etc/set-environment (sourced by
  # /etc/profile). Anything that sources /etc/profile but NOT the user's
  # ~/.profile -- notably the tmux server when it's first started outside an
  # interactive login shell -- inherits EDITOR=nano. That leaks into the
  # `opencode attach` TUIs that oc-auto-attach spawns inside tmux/nvim, so
  # ctrl+x x / `/export` (which resolve `process.env.VISUAL || EDITOR`) opened
  # nano. A plain assignment (priority 100) overrides the mkDefault (1000)
  # without mkForce. NOTE: takes effect for tmux servers started AFTER the next
  # `nixos-rebuild switch` + tmux-server restart; the nvims wrapper
  # (pkgs/nvims) also forces EDITOR/VISUAL=nvim as a cross-platform, restart-
  # free belt-and-suspenders for the auto-attach path.
  environment.variables.EDITOR = "nvim";

  # Enable running dynamically linked binaries (needed for npm packages).
  #
  # The library set below is the Electron/Chromium runtime closure required by
  # the prebuilt npm Cypress binary (bundled Electron) so it can run headless
  # browser e2e tests on NixOS (e.g. internal-frontends Cypress suites).
  # Without it the prebuilt binary dies with
  #   "error while loading shared libraries: libglib-2.0.so.0 ..."
  # (glib is just the first of the full Electron runtime set).
  # The list mirrors nixpkgs' own `cypress` derivation buildInputs/
  # runtimeDependencies plus the standard Electron deps. nix-ld feeds these
  # through `lib.makeLibraryPath`/`getLib`, so plain package names resolve to
  # the correct lib output. Paired with `xorg.xvfb` in environment.systemPackages
  # below — Cypress spawns `Xvfb` directly for its virtual display.
  programs.nix-ld.enable = true;
  programs.nix-ld.libraries = with pkgs; [
    # Common libraries for npm native binaries
    stdenv.cc.cc.lib
    # Electron / Chromium runtime libraries (prebuilt Cypress binary)
    glib nss nspr atk at-spi2-atk at-spi2-core cups dbus gtk3
    gdk-pixbuf pango cairo expat libdrm libgbm libxkbcommon
    alsa-lib libnotify libsecret udev libGL fontconfig freetype
    libx11 libxcomposite libxdamage libxext
    libxfixes libxrandr libxcb libxscrnsaver
    libxtst libxshmfence libxrender libxi
  ];

  # Nix settings
  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
    trusted-users = [ "root" "@wheel" ];
    auto-optimise-store = true;
    max-jobs = 8;   # Half of 16 cores — leave capacity for interactive work
    cores = 2;      # Max 2 cores per individual build derivation
    extra-substituters = [
      "https://devenv.cachix.org"
    ];
    extra-trusted-public-keys = [
      "devenv.cachix.org-1:w1cLUi8dv3hnoSPGAuibQv+f9TZLr6cv/Hm9XgU50cw="
    ];

    # Reactive GC floor, added 2026-09-13 after the root filesystem filled on
    # 2026-09-11/12 (see nix.gc below and users/dev/disk-cleanup.nix).
    #
    # WHAT THESE DO: during a build, whenever free space on the store's
    # filesystem drops below min-free, the daemon garbage-collects until it is
    # above max-free. It is the only nix mechanism that reacts to the disk
    # rather than to the calendar.
    #
    # WHAT THEY DO NOT DO, stated plainly so nobody mistakes this for the fix:
    # this only ever runs INSIDE a nix build. The 2026-09-11/12 fill was not
    # caused by nix -- measured afterwards, the store was 44G of a 119G-used
    # 149G root, while ~/.local/share held 25G, ~/projects 23G and
    # ~/.npm/_cacache 12G. min-free would not have prevented that incident. It
    # is here because a `nixos-rebuild` on an already-tight disk is a plausible
    # way to take the last few gigabytes, and this makes that specific path
    # self-limiting. The thing that would actually have helped is the alarm
    # (disk-watch, now enabled for devbox).
    #
    # HOW MUCH IT ACTUALLY YIELDS, measured rather than assumed: not much, and
    # the comment should not imply otherwise. Because the store is already
    # collected nightly (nix.gc weekly + home-manager autoExpire daily), the
    # dead set mid-day is small -- `nix-store --gc --print-dead` was 2862 paths
    # / 2.3G at 12:40 on 2026-09-13. max-free is a target the daemon works
    # toward, not a promise; nix also stops early once a collection stops making
    # progress. So this buys roughly a couple of gigabytes at the moment a build
    # would otherwise have taken the last of the disk. That is worth having as a
    # backstop and is not worth describing as a solution.
    #
    # CORRECTION, 2026-10-14: "the dead set mid-day is small" stopped being
    # true. Every `nix flake check` on devbox realises checks.home-cloudbox,
    # ~10G of closure that is dead the moment the check ends; on 2026-10-13 a
    # plain GC found 8.5G dead mid-day after free space fell 34G -> 19G and
    # em-ci-monitor paged. Collecting that between builds is
    # hosts/devbox/nix-gc-floor.nix (25G trigger, I/O-throttled), not this setting.
    #
    # TENSION WITH THE disk-watch COMMENT, acknowledged rather than ignored:
    # users/dev/disk-cleanup.nix argues that auto-running a GC above ~90% full
    # is hazardous, because the cleaning-disk skill records a GC generating
    # enough I/O that socket-activated sshd stopped answering. min-free fires at
    # 10G free on a 149G root, which is ~93% -- deeper into that zone. Two
    # things make it a different operation, and if either turns out to be wrong
    # this setting should go rather than the alarm:
    #   - The incident behind that warning was a foreground, normal-priority
    #     `nix-collect-garbage`. This runs in nix-daemon, which this host puts
    #     at daemonCPUSchedPolicy=batch / daemonIOSchedClass=idle (below), so it
    #     yields to sshd rather than competing with it.
    #   - It collects ~2G, not the 80-90G a full nightly reclaim moves. The
    #     hazard scales with the I/O, and this is two orders of magnitude less.
    # The disk-watch alarm remains warn-only for exactly the reason above; that
    # position is unchanged.
    min-free = 10 * 1024 * 1024 * 1024;   # 10 GiB
    max-free = 25 * 1024 * 1024 * 1024;   # 25 GiB
  };

  # Nix daemon scheduling — treat builds as batch work so interactive
  # sessions (mosh, tmux, opencode) always get CPU/IO priority.
  nix.daemonCPUSchedPolicy = "batch";
  nix.daemonIOSchedClass = "idle";

  # NO CREDENTIAL IN THE NIX-DAEMON (bead eternal-machinery-9zwwd, 2026-12).
  # It used to carry GITHUB_TOKEN for the private cfp-shaper asset, readable by
  # any FOD, including one from an em-ci runner container through the daemon
  # socket. The asset is now seeded by the dev user (modules/cfp-prefetch.nix);
  # see hosts/cloudbox/configuration.nix and flake.nix ci-runners-wiring.
  # Root's nix still goes through the daemon, so one builder does every build.
  environment.etc."nix-remote-daemon.env".text = "NIX_REMOTE=daemon\n";
  security.sudo.extraConfig = ''
    Defaults env_file = /etc/nix-remote-daemon.env
  '';

  # Garbage collection.
  #
  # LEFT UNCHANGED ON PURPOSE, 2026-09-13. The 2026-09-11/12 disk-full incident
  # prompted a review of whether devbox needed an automatic GC policy. It
  # already had one, identical to cloudbox's, and it was working: nix-gc.service
  # ran 2026-09-07 00:00 and freed 5698 MiB, and the daily home-manager
  # generation expiry (users/dev/home.devbox.nix, autoExpire with
  # store.cleanup) freed a further 5912 MiB on 2026-09-13 00:01. Between them
  # the store is collected daily, so raising the cadence here would add churn
  # without adding reclamation.
  #
  # CORRECTION, 2026-10-01: "collected daily" was true only of paths that were
  # already dead. The user nix profile's generations were never expired by
  # either job (this one runs as root; the HM cleanup ran a bare
  # nix-collect-garbage), so every past home-manager-path stayed live. 845
  # generations had piled up; expiring them freed 7.6G. Fixed in
  # users/dev/home.devbox.nix via autoExpire store.options -- not here.
  #
  # The gap this incident exposed was not cadence, it was that a calendar
  # schedule has no floor and nothing was watching between runs -- the disk
  # filled on the 11th/12th, mid-window, with the next weekly run due on the
  # 14th. That is addressed by min-free/max-free above (reactive, but only
  # during builds) and by disk-watch (the alarm, users/dev/disk-cleanup.nix).
  # Dead paths that pile up BETWEEN builds (flake checks) are collected by
  # hosts/devbox/nix-gc-floor.nix.
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 7d";
  };

  # System packages
  environment.systemPackages = with pkgs; [
    git curl wget htop jq unzip
    ripgrep fd fzf
    gnumake gcc
    tmux direnv
    # NOTE: neovim intentionally NOT here. The dev user gets nvim via
    # home-manager (programs.neovim with the full plugin set, including
    # nvim-treesitter). Putting bare `neovim` on the system path shadowed
    # the home-manager wrapper in non-login shells (system-path beats
    # ~/.nix-profile in PATH order), causing init.lua to fail with
    # `module 'nvim-treesitter.configs' not found` and breaking
    # :FetchJiraTicket / oc-auto-attach. Pigeon's systemd `path` still
    # references pkgs.neovim explicitly for its `nvim --server` RPC client,
    # which doesn't need the plugin set.
    gh gnupg pinentry-curses
    python314 ffmpeg uv
    xvfb  # Provides `Xvfb`; prebuilt Cypress spawns it for headless e2e
  ];

  # SSH server
  services.openssh = {
    enable = true;
    openFirewall = true;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      AllowUsers = [ "dev" ];
      X11Forwarding = false;
      StreamLocalBindUnlink = "yes";
      # Detect dead clients so stale sessions don't hold remote-forwarded
      # ports (gclpr 2850, CDP 9222/9223, etc.) after a VPN cycle or
      # network drop.  Without this, orphaned sshd sessions linger
      # indefinitely and block new tunnel connections from binding.
      ClientAliveInterval = 30;
      ClientAliveCountMax = 3;
    };
  };

  networking.firewall.enable = true;
  # Mosh (mobile shell) uses UDP for its stateful transport.
  # Range is generous; each session uses one port.
  networking.firewall.allowedUDPPortRanges = [{ from = 60000; to = 61000; }];

  # Tailscale: outbound only, so devbox can reach gamebox (a physical PC that
  # moves between networks). gamebox is addressed by its stable tailnet IP
  # (programs.ssh.settings.gamebox in home.devbox.nix), so MagicDNS is not
  # accepted and devbox's resolver is left alone.
  #
  # Inbound is blocked by --shields-up, NOT by nixos-fw: tailscaled installs
  # its own ts-input chain at the top of INPUT that ends in
  # `-i tailscale0 -j ACCEPT`, which would otherwise expose every 0.0.0.0
  # listener (and Docker-published ports, whose DOCKER-USER guard matches
  # enp1s0 only) to every tailnet peer. First join:
  #   sudo tailscale up --accept-dns=false --shields-up
  services.tailscale = {
    enable = true;
    openFirewall = true; # UDP 41641, for direct (non-relayed) connections
    extraSetFlags = [ "--shields-up" "--accept-dns=false" ];
  };

  # Persistent volume for state that survives rebuilds
  fileSystems."/persist" = {
    device = "/dev/disk/by-id/scsi-0HC_Volume_104378953";
    fsType = "ext4";
    options = [ "nofail" ];
    neededForBoot = true;  # Mount in initrd, before sops-nix decrypts secrets using /persist/sops-age-key.txt
  };

  systemd.tmpfiles.rules = [
    # Projects directory on local SSD (not cloud volume)
    "d /home/dev/projects 0755 dev dev -"
    # SSH directory on persistent volume (for devbox key)
    "d /persist/ssh 0700 dev dev -"
    "L+ /home/dev/.ssh - - - - /persist/ssh"
    # My Podcasts persistent state
    "d /persist/my-podcasts 0755 dev dev -"
    # reading-archive data root (users/dev/reading-archive.nix). Directory only:
    # its .archive-root sentinel is created by hand, never here, so an
    # unmounted /persist makes `ra` refuse instead of filling the root fs.
    "d /persist/reading-archive 0755 dev dev -"
    # Private PQ-hybrid sops secrets checkout (johnnymo87/workstation-secrets).
    "d /var/lib/workstation-secrets 0700 dev dev -"
  ];

  # User account with stable UID/GID for persistent volume ownership
  users.groups.dev = { gid = 1000; };

  users.users.dev = {
    isNormalUser = true;
    uid = 1000;
    group = "dev";
    description = "Development user";
    extraGroups = [ "wheel" "docker" ];
    shell = pkgs.bashInteractive;
    linger = true;  # Allow user services to run without active login
    openssh.authorizedKeys.keys = [
      (import ../ssh-keys.nix).jonathanMldsa
    ];
  };

  security.sudo.wheelNeedsPassword = false;

  # Docker daemon for local dev stacks (e.g. Supabase `supabase start` for the
  # BoldCo project). The daemon runs as a system service (docker.service),
  # independent of the user-1000.slice TasksMax cap below. User `dev` is added
  # to the `docker` group above so it can reach the socket without sudo — note
  # that group membership only takes effect on NEW logins, so existing sessions
  # need `sg docker -c ...` (or an opencode-serve restart) until then.
  virtualisation.docker.enable = true;

  # Docker's published ports BYPASS networking.firewall. This is not a
  # misconfiguration of ours -- it is how Docker works, and it is silent:
  # `iptables -S nixos-fw` shows the port blocked, `ss` shows it bound to
  # 0.0.0.0, and the internet can reach it anyway.
  #
  # Mechanism: nixos-fw is hooked into INPUT only. A published port is
  # implemented as `nat PREROUTING -m addrtype --dst-type LOCAL -j DOCKER`,
  # which DNATs the packet to the container's address BEFORE the INPUT
  # decision. The packet is then routed as forwarded traffic and traverses
  # FORWARD (policy ACCEPT) -> DOCKER-USER -> DOCKER, where Docker has
  # already installed an explicit ACCEPT with source 0.0.0.0/0. INPUT, and
  # therefore nixos-fw, is never consulted.
  #
  # Found 2026-09-12: the BoldCo Supabase stack (`supabase start` in
  # ~/projects/boldco) had been publishing to 0.0.0.0 for two weeks --
  # Postgres on 54322 with Supabase's fixed default `postgres:postgres`
  # superuser credentials, Kong on 54321 carrying the publicly-documented
  # `service_role` JWT that bypasses RLS, and Studio on 54323 with no auth
  # at all. Reachable from the public internet with no code execution and
  # no credentials worth the name. The database happened to be empty, but
  # Postgres superuser implies `COPY ... FROM PROGRAM`, i.e. a shell in the
  # container -- so this was an entry point, not merely data exposure.
  #
  # Two independent layers, because either one alone has a hole:

  # Layer 1: make loopback the DEFAULT publish address, so a bare
  # `-p 59999:80` cannot reach the wire. Verified: such a container now binds
  # 127.0.0.1:59999 rather than 0.0.0.0:59999.
  #
  # This layer does NOT cover the Supabase case that motivated the fix.
  # Measured after recreating the stack under this setting: every container
  # still published on 0.0.0.0, because the Supabase CLI passes an explicit
  # host IP of 0.0.0.0 and an explicit bind overrides the daemon default.
  # Layer 1 is therefore a guard against FUTURE careless `-p` usage, and
  # layer 2 is what actually closed this hole. Do not drop layer 2 on the
  # theory that layer 1 subsumes it -- for this stack it does not.
  virtualisation.docker.daemon.settings.ip = "127.0.0.1";

  # Layer 2: drop internet-originated traffic at DOCKER-USER, which Docker
  # consults BEFORE its own ACCEPTs and never flushes. This is the layer that
  # actually contains an explicit 0.0.0.0 publish.
  #
  # The interface is enp1s0. An earlier draft of this fix said `eth0`, which
  # does not exist on this host -- the rule would have loaded fine, matched
  # nothing, and left the exposure wide open while looking like a fix. Check
  # `ip -br addr` before editing this.
  #
  # The conntrack ACCEPT must come first and is load-bearing: reply packets
  # for connections a container ORIGINATED also arrive on enp1s0 and are
  # forwarded, so a bare DROP would break all outbound container networking
  # (DNS, image pulls, any API call) rather than just blocking inbound.
  #
  # No IPv6 counterpart: this host has no public IPv6, only link-local
  # (fe80::/64) on enp1s0. Docker's ip6tables NAT is off by default, so the
  # `[::]` binds are userland docker-proxy listeners on the host itself,
  # which do traverse INPUT and are therefore already covered by nixos-fw.
  #
  # firewall-start runs under `bash -e`, so every command here must succeed:
  # create the chain if Docker has not yet (firewall.service can start before
  # docker.service), and test with -C before inserting so a firewall reload
  # does not stack duplicates.
  #
  # The cloudflared rules below are a SECOND, unrelated firewall-bypass of the
  # same shape, found the same day. A Cloudflare tunnel dials OUT from this box,
  # so an ingress rule reaches any loopback port without traversing nixos-fw at
  # all -- the host firewall is not bypassed so much as irrelevant. On
  # 2026-09-12 the tunnel's `ccr` hostname pointed at the pigeon daemon on
  # 127.0.0.1:4731, which had no auth token, exposing `/swarm/send` and
  # `/injected-prompts` (prompt injection into an opencode session running as
  # dev, with docker group and passwordless sudo) to the internet.
  #
  # Deliberately a DEFAULT-DENY with allowlisted ports, not a block on 4731.
  # Blocking the one known-bad port requires a new rule for every future
  # ingress rule someone adds in the dashboard; default-deny means a new ingress
  # rule pointing anywhere else fails CLOSED (as a 502). Keep the allowlist
  # below in sync with the live ingress list (see the cloudflared-tunnel unit
  # above for how to read it). Today: coffee -> 127.0.0.1:18473
  # (boldco -> :3000 was retired 2026-10-26).
  #
  # `-o lo` rather than `-d 127.0.0.1/8`: the loopback INTERFACE also carries
  # traffic addressed to this host's own public IP (the hairpin path that made
  # the Docker verification above lie), so matching the interface covers a case
  # matching the destination address does not.
  #
  # Both families. Nothing listens on ::1:4731 today, but cloudflared resolves
  # its `http://localhost:PORT` ingress target dual-stack and tries ::1 FIRST
  # (visible in its journal as `dial tcp [::1]:4731: connect: connection
  # refused`). So the v6 leg is currently protected only by pigeon's bind
  # address -- one `localhost`-instead-of-127.0.0.1 change in pigeon's listen
  # config would silently reopen it with no rule in the way.
  #
  # !!! READ BEFORE EDITING ANYTHING IN extraCommands !!!
  #
  # `extraCommands` is spliced into firewall-start BEFORE its final
  # `ip46tables -A INPUT -j nixos-fw` ("Enable the firewall"), and the script
  # runs under `bash -e`. The script has ALSO already removed the previous
  # INPUT hook near the top. So a single failing command here does not merely
  # skip its own rule -- it aborts the script before the firewall is enabled
  # and leaves the host with `-P INPUT ACCEPT` and no rules at all. Every
  # 0.0.0.0-bound service becomes internet-reachable and the only signal is a
  # failed systemd unit.
  #
  # That is not hypothetical. On 2026-09-12 a `--reject-with tcp-reset` without
  # a matching `-p tcp` (invalid: the reset reject type requires tcp) did
  # exactly this, and the box sat fully unfirewalled until it was noticed.
  #
  # Hence three structural defences below:
  #   1. Each group is ONE explicit `&&` chain, followed by `|| { fallback }`.
  #      A failing command stops its group, the fallback runs, and the script
  #      continues on to enable the firewall. A broken defence-in-depth rule
  #      must never cost us the primary firewall.
  #
  #      The `&&` is load-bearing. The previous form, `{ a; b; c; } || echo`,
  #      did NOT do this: bash disables `set -e` for every command inside a
  #      compound that is the left operand of `||`. A failing `a` was ignored,
  #      `b` and `c` still ran, the group exited with `c`'s status, and the
  #      warning never printed. Reproduce with
  #        bash -e -c '{ false; echo continued; } || echo WARNING'
  #      which prints "continued" and no warning. Every command in the fallback
  #      carries `|| true` for the same reason in reverse: the fallback is NOT
  #      exempt from `set -e`, and a failure there would abort the script.
  #   2. Fallbacks ATTEMPT to fail closed. An aborted group can leave its chain
  #      flushed without its terminal REJECT/DROP while a hook still jumps to
  #      it; the chain then falls through and the protection is simply gone
  #      (cloudflared reaches every loopback port; published container ports
  #      are reachable from the internet). So each fallback re-adds the
  #      terminal deny and the hook, then CHECKS both and prints CRITICAL if
  #      either is missing. Recovery is best-effort, not guaranteed -- the
  #      CRITICAL line is how you find out. `journalctl -u firewall` after a
  #      switch; a WARNING there means a group failed even if the unit is green.
  #   3. Rules live in their own chains, filled with flush-then-append. No
  #      `-I <index>` arithmetic (which breaks as soon as rule counts change)
  #      and no per-rule `-C` probe: `-F` then `-A` is idempotent by
  #      construction, so a firewall reload cannot stack duplicates.
  #
  # After ANY edit here, verify the firewall actually came up -- the rules being
  # present does not imply it did:
  #   sudo iptables -S INPUT | grep -q 'j nixos-fw' && echo ENABLED || echo OPEN
  networking.firewall.extraCommands = ''
    # Fallback fails CLOSED like the cloudflared ones: it tries to leave a
    # terminal DROP and the hook in place. If the conntrack RETURN is what
    # failed, containers lose inbound replies on enp1s0 (their outbound
    # internet breaks) -- loud and safe, versus 0.0.0.0-published container
    # ports open to the internet. The final check reports whether that
    # actually worked, since every recovery step is best-effort.
    { iptables -w -N nixos-fw-docker-ext 2>/dev/null || true; } \
      && iptables -w -F nixos-fw-docker-ext \
      && iptables -w -A nixos-fw-docker-ext -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN \
      && iptables -w -A nixos-fw-docker-ext -j DROP \
      && { iptables -w -N DOCKER-USER 2>/dev/null || true; } \
      && { iptables -w -C DOCKER-USER -i enp1s0 -j nixos-fw-docker-ext 2>/dev/null \
           || iptables -w -I DOCKER-USER 1 -i enp1s0 -j nixos-fw-docker-ext; } \
      || {
        echo "WARNING: docker external-ingress rules failed to apply; attempting fail-closed recovery" >&2 || true
        iptables -w -N nixos-fw-docker-ext 2>/dev/null || true
        iptables -w -C nixos-fw-docker-ext -j DROP 2>/dev/null \
          || iptables -w -A nixos-fw-docker-ext -j DROP || true
        iptables -w -N DOCKER-USER 2>/dev/null || true
        iptables -w -C DOCKER-USER -i enp1s0 -j nixos-fw-docker-ext 2>/dev/null \
          || iptables -w -I DOCKER-USER 1 -i enp1s0 -j nixos-fw-docker-ext || true
        { iptables -w -C nixos-fw-docker-ext -j DROP 2>/dev/null \
            && iptables -w -C DOCKER-USER -i enp1s0 -j nixos-fw-docker-ext 2>/dev/null; } \
          || echo "CRITICAL: docker external-ingress recovery FAILED; published container ports may be internet-reachable" >&2 || true
      }

    # IPv4 allowlist, one ACCEPT per tunnel ingress rule (see comment above):
    #   18473 coffee.mohrbacher.dev  -> http://127.0.0.1:18473
    # coffee is pinned to 127.0.0.1 in BOTH the ingress rule and here, so it is
    # deliberately absent from the IPv6 chain below: cloudflared never dials
    # ::1 for a numeric IPv4 origin. 18473 rather than a common port like 8080
    # because this matches a PORT, not a process: if coffee is down, whatever
    # else binds the port is what coffee.mohrbacher.dev serves.
    { iptables -w -N nixos-fw-cflared-lo 2>/dev/null || true; } \
      && iptables -w -F nixos-fw-cflared-lo \
      && iptables -w -A nixos-fw-cflared-lo -d 127.0.0.1/32 -p tcp --dport 18473 -j ACCEPT \
      && iptables -w -A nixos-fw-cflared-lo -p tcp -j REJECT --reject-with tcp-reset \
      && iptables -w -A nixos-fw-cflared-lo -j REJECT \
      && { iptables -w -C OUTPUT -o lo -m owner --uid-owner cloudflared -j nixos-fw-cflared-lo 2>/dev/null \
           || iptables -w -I OUTPUT 1 -o lo -m owner --uid-owner cloudflared -j nixos-fw-cflared-lo; } \
      || {
        echo "WARNING: cloudflared v4 loopback rules failed to apply; attempting fail-closed recovery" >&2 || true
        iptables -w -N nixos-fw-cflared-lo 2>/dev/null || true
        iptables -w -F nixos-fw-cflared-lo || true
        iptables -w -A nixos-fw-cflared-lo -j REJECT || true
        iptables -w -C OUTPUT -o lo -m owner --uid-owner cloudflared -j nixos-fw-cflared-lo 2>/dev/null \
          || iptables -w -I OUTPUT 1 -o lo -m owner --uid-owner cloudflared -j nixos-fw-cflared-lo \
          || true
        { iptables -w -C nixos-fw-cflared-lo -j REJECT 2>/dev/null \
            && iptables -w -C OUTPUT -o lo -m owner --uid-owner cloudflared -j nixos-fw-cflared-lo 2>/dev/null; } \
          || echo "CRITICAL: cloudflared v4 recovery FAILED; the tunnel may reach any loopback port" >&2 || true
      }

    { ip6tables -w -N nixos-fw-cflared-lo 2>/dev/null || true; } \
      && ip6tables -w -F nixos-fw-cflared-lo \
      && ip6tables -w -A nixos-fw-cflared-lo -p tcp -j REJECT --reject-with tcp-reset \
      && ip6tables -w -A nixos-fw-cflared-lo -j REJECT \
      && { ip6tables -w -C OUTPUT -o lo -m owner --uid-owner cloudflared -j nixos-fw-cflared-lo 2>/dev/null \
           || ip6tables -w -I OUTPUT 1 -o lo -m owner --uid-owner cloudflared -j nixos-fw-cflared-lo; } \
      || {
        echo "WARNING: cloudflared v6 loopback rules failed to apply; attempting fail-closed recovery" >&2 || true
        ip6tables -w -N nixos-fw-cflared-lo 2>/dev/null || true
        ip6tables -w -F nixos-fw-cflared-lo || true
        ip6tables -w -A nixos-fw-cflared-lo -j REJECT || true
        ip6tables -w -C OUTPUT -o lo -m owner --uid-owner cloudflared -j nixos-fw-cflared-lo 2>/dev/null \
          || ip6tables -w -I OUTPUT 1 -o lo -m owner --uid-owner cloudflared -j nixos-fw-cflared-lo \
          || true
        { ip6tables -w -C nixos-fw-cflared-lo -j REJECT 2>/dev/null \
            && ip6tables -w -C OUTPUT -o lo -m owner --uid-owner cloudflared -j nixos-fw-cflared-lo 2>/dev/null; } \
          || echo "CRITICAL: cloudflared v6 recovery FAILED; the tunnel may reach any loopback port" >&2 || true
      }
  '';

  # Verifying this from the host itself does not work. Connecting to the
  # machine's own public IP is a hairpin: the packet is delivered locally and
  # arrives with `-i lo`, so it never matches the enp1s0 rules and reports
  # OPEN while the internet sees nothing. Use an off-host vantage point, e.g.
  #   curl -s -H 'Accept: application/json' \
  #     'https://check-host.net/check-tcp?host=<ip>:54322&max_nodes=12'
  #   # then GET https://check-host.net/check-result/<request_id>
  # and always include a NEGATIVE CONTROL -- a port with nothing listening.
  # One node (ua3) reported a bogus 2 ms "open" for an unused port during the
  # 2026-09-12 verification; without the control that single node reads as a
  # live exposure. Confirm port 22 answers too, to prove the prober works and
  # the rule is specific rather than blackholing the host.
  #
  # For the cloudflared rules, verify from OUTSIDE and against an AUTHENTICATED
  # route -- `/health` is anonymous by design (auth.ts:11-14), so a 200 there
  # says nothing. `curl -X POST https://<host>/swarm/send -d '{}'` must return
  # 502 (origin unreachable, this rule) or 401 (armed daemon), never 400.
  #
  # For coffee, the equivalent is `curl https://coffee.mohrbacher.dev/api/auth/me`:
  # 401 JSON means the origin is reachable (unauthenticated, as expected); 502
  # means this rule, or the stack, is blocking it. Also check a port that is
  # listening but NOT allowlisted is refused as the cloudflared user, e.g.
  #   sudo -u cloudflared curl -s -m 3 http://127.0.0.1:<port>/ ; echo $?
  # must print 7 (connection refused), proving the default-deny still bites.
  #
  # Check which connectors exist before trusting a single probe. When a tunnel
  # has more than one, Cloudflare load-balances between them and a fix applied
  # to one origin leaves the hostname answering from the other; repeat a probe
  # ~8 times and look at the distribution. As of 2026-09-24 the `devbox` tunnel
  # has exactly one connector, this box (cloudbox's was removed; see
  # hosts/cloudbox/configuration.nix). Re-check rather than trust that:
  #   GET /accounts/<acct>/cfd_tunnel/<id>/connections
  # Every line here is `|| true`: firewall-stop also runs under `bash -e`, and a
  # failed stop leaves the tree in a half-torn-down state.
  networking.firewall.extraStopCommands = ''
    iptables -w -D DOCKER-USER -i enp1s0 -j nixos-fw-docker-ext 2>/dev/null || true
    iptables -w -F nixos-fw-docker-ext 2>/dev/null || true
    iptables -w -X nixos-fw-docker-ext 2>/dev/null || true

    iptables -w -D OUTPUT -o lo -m owner --uid-owner cloudflared -j nixos-fw-cflared-lo 2>/dev/null || true
    iptables -w -F nixos-fw-cflared-lo 2>/dev/null || true
    iptables -w -X nixos-fw-cflared-lo 2>/dev/null || true

    ip6tables -w -D OUTPUT -o lo -m owner --uid-owner cloudflared -j nixos-fw-cflared-lo 2>/dev/null || true
    ip6tables -w -F nixos-fw-cflared-lo 2>/dev/null || true
    ip6tables -w -X nixos-fw-cflared-lo 2>/dev/null || true
  '';

  # --- OOM mitigation (P0-P4) ---
  # Context: 16 GB RAM + 7.6 GB zram, opencode sessions leak to 8-13 GB,
  # triggering global OOM kills that cascade into user@1000.service collapse.

  # P0: earlyoom — kill the fattest process before the kernel OOM killer fires.
  # Prevents the cascade that tears down the entire user session.
  services.earlyoom = {
    enable = true;
    freeMemThreshold = 10;        # SIGTERM when <10% RAM free (~1.6 GB)
    freeSwapThreshold = 100;      # Trigger on RAM alone (ignore swap)
    freeMemKillThreshold = 5;     # SIGKILL when <5% RAM free (~800 MB)
    freeSwapKillThreshold = 100;
    reportInterval = 15;
    # Victim selection: kernel /proc/<pid>/oom_score (+300 for --prefer,
    # -300 for --avoid). The opencode serves (comm .opencode-wrapp) are
    # deliberately NOT in --prefer (matching cloudbox workstation-o5s1.5):
    # the serve is the most stateful process on the box, and under the
    # pressure that brings earlyoom in, its JS event loop is too stalled to
    # run its SIGTERM handler.
    #
    # Evidence (2026-10-11 incident): earlyoom chose serve :4096 (oom_score
    # 1309, including the +300 preference) when it was too frozen to exit,
    # and retried with "kill failed: Timer expired" every 10 s for an hour.
    # No earlyoom option bounds retries on a frozen victim; earlyoom is left
    # as is, as the whole-host backstop.
    #
    # beam.smp is deliberately not in --prefer because it would match the main
    # dev BEAM and docker BEAMs, not just runaway test jobs.
    #
    # NixOS 26.05 made dbus-broker the default bus, so the bus process is
    # dbus-broker (plus its launcher, whose 15-char comm is dbus-broker-lau)
    # rather than dbus-daemon. Both names are listed so the avoid rule holds
    # on either implementation.
    extraArgs = [
      "--prefer" "(^|/)(node|bun|headless_shell|nix-build)$"
      "--avoid" "(^|/)(sshd|systemd|systemd-journald|systemd-logind|dbus-daemon|dbus-broker|dbus-broker-lau|agetty|dhcpcd|cloudflared)$"
    ];
  };

  # systemd-oomd on user slices, DRY-RUN ONLY (2026-10-11 design, §2).
  # oomd logs "Would have killed …" but kills nothing. Kill mode is a
  # separate decision based on those logs: its pgscan-based victim choice
  # likely points at file-cache holders (the serves, tmux panes) once the
  # slice's swap is exhausted, and ManagedOOMPreference is ignored on the
  # /user.slice path (owner mismatch). See the design doc.
  systemd.oomd.enableUserSlices = true;
  systemd.services.systemd-oomd.serviceConfig.ExecStart = [
    ""  # clear the upstream ExecStart
    "${config.systemd.package}/lib/systemd/systemd-oomd --dry-run"
  ];

  # P1: sshd's LISTENER is protected from the OOM killer by sshd itself, not
  # by systemd. Do NOT add OOMScoreAdjust = "-1000" here (workstation-aj1m,
  # devbox mirror of cloudbox's workstation-o5s1.29 / PR #608).
  #
  # OpenSSH is built with LINUX_OOM_ADJUST: at startup the listener saves its
  # inherited oom_score_adj and sets itself to -1000 (platform_pre_listen ->
  # oom_adjust_setup), and every connection child writes the SAVED value back
  # before becoming sshd-session (platform_post_fork_child ->
  # oom_adjust_restore). Setting -1000 in systemd makes the saved value -1000,
  # so every login shell, mosh-server, tmux client, and anything started from
  # them ran at -1000: immune to both the kernel OOM killer and earlyoom
  # (which skips -1000 outright).
  #
  # Related: users/dev/home.devbox.nix (tmux-spawn-.scope.d,
  # OOMPolicy=continue). On devbox the tmux server is tmux-main.service
  # (adj 200), so panes were already killable and that drop-in stands on its
  # own; it is not a consequence of this change as it was on cloudbox.
  #
  # If you ever see the LISTENER at 0, the binary lost LINUX_OOM_ADJUST --
  # check `strings $(which sshd) | grep oom_adjust`.
  #
  # CPUWeight > default (100) ensures SSH remains responsive under load.
  systemd.services.sshd.serviceConfig = {
    CPUWeight = 200;
  };

  # P2: Kernel memory reserves — keep enough free for root recovery.
  boot.kernel.sysctl = {
    "vm.min_free_kbytes" = 131072;        # 128 MiB — kernel allocation reserve
    "vm.admin_reserve_kbytes" = 131072;   # 128 MiB — root/admin recovery reserve
    "vm.user_reserve_kbytes" = 65536;     # 64 MiB — user recovery reserve
  };

  # P4: Aggregate cap on user slice — hard kill (MemoryMax, not MemoryHigh)
  # when the dev workload exceeds the ceiling. Sized 2026-07-03 (workstation-94g8)
  # for the CURRENT 30G host (the old 12G value dated from the 16G box):
  # 20G leaves ~10G for system/kernel/buffers and comfortably contains the
  # opencode serve pool worst case (K=2 x MemoryMax=8G since 2026-11-20,
  # users/dev/home.devbox.nix) plus editors/BEAM/tools.
  #
  # MemoryHigh was replaced with MemoryMax following the 2026-10-11 incident:
  # a runaway systemd-run --user test job landed in unmetered app.slice and pinned
  # user-1000.slice to its High/SwapMax ceiling, where direct reclaim throttled
  # allocating threads without ever killing, crawling both opencode serves and
  # SSH logins for ~12 h (see docs/plans/2026-10-11-oom-containment-design.md).
  # A fast allocator is now OOM-killed within seconds of reaching the slice's
  # RAM+swap cap (20G + 6G swap). A slow leak can still thrash at Max because
  # the kernel retries the charge as long as reclaim makes progress; closing
  # that needs a pressure killer (systemd-oomd), which is gated on soak data.
  # Also cap user swap usage so the zram device doesn't saturate.
  systemd.slices."user-1000" = {
    description = "User slice for UID 1000 (dev)";
    sliceConfig = {
      MemoryMax = "20G";
      MemorySwapMax = "6G";
      # TasksMax bumped from 512 -> 2048 after evidence (eternal-machinery
      # bead hedl, 2026-04-18) that 512 was too low for the real dev
      # workload: main BEAM (~48 threads) + Letta (~40) + tec-mcp (~20) +
      # Codex (~15) + editor + elixir-ls (~20) + concurrent opencode agents
      # routinely hit 475+/512, and starting a second BEAM (./bin/parlor)
      # failed with EAGAIN mid-boot. Kernel cgroup pids.events at
      # user-1000.slice showed 1422 historical fork denials on this cap.
      # 2048 still provides the "prevent runaway subagent fan-out" safety
      # property (it is ~18x smaller than systemd's own default per-unit
      # cap of ~37458 on this box), but leaves real headroom for legitimate
      # work. Follow-up: move agent processes into a sibling agents.slice
      # with its own tighter cap so fan-out is fenced, not starving dev
      # daemons. See docs/plans/research/2026-04-18-devbox-taskmax-devenv-vs-docker-answer.md
      # in the eternal-machinery repo for full analysis.
      TasksMax = 2048;
    };
  };

  # NOTE: Home-manager runs standalone, not as NixOS module
  # Run: home-manager switch --flake .#dev

  system.stateVersion = "25.11";
}
