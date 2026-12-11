# NixOS system configuration for cloudbox (GCP ARM devbox)
#
# Differences from devbox (Hetzner):
#   - No /persist volume or bind mounts (single persistent boot disk)
#   - SSH via GCP OS Login (handled by google-compute-config.nix in hardware.nix)
#   - No my-podcasts consumer (personal project)
#   - claude_personal_oauth_token IS present (mirrors devbox so opencode-serve
#     can authenticate as the personal Anthropic subscription via the
#     @ex-machina/opencode-anthropic-auth opencode plugin; Claude Code itself
#     is not installed)
#   - No R2/OpenAI secrets (not needed here)
#   - Pigeon uses CCR_MACHINE_ID=cloudbox
#   - Host firewall enabled (SSH TCP 22, Mosh UDP 60000-61000, plus DOCKER-USER eth0 drop)
{ config, pkgs, lib, ... }:

let
  # Retired 2026-12-05 (lgtm-oqw2.94): legacy reviews nothing, mono lgtm
  # (lgtm-mono.service) owns all review. Rollback = revert the retiring commit
  # + switch (it also restores the host lgtm-gh/lgtm-review packages), not just
  # this flag; ~/projects/lgtm must still exist.
  enableLgtm = false;

  # Persistent operator intent for aigateway.service. The unit gates on this
  # path (ConditionPathExists), the aigateway-canary decides whether a down
  # gateway is a breakage or a legitimate opt-out from it, and the
  # home-manager `injectAigatewayBaseUrl` activation reads it to decide
  # whether opencode's gemini provider points at the gateway. One file, three
  # readers, all agreeing — see the long comment on the unit below for why
  # runtime state (`is-active`) could not be that signal, and the header of
  # aigateway-flag.nix for why the path is not just a string literal here.
  aigatewayFlag = import ./aigateway-flag.nix;

  # Operator-facing enable/disable for the gateway (on the system path below).
  # These exist so the intent flag and the unit state are always changed
  # together — flipping one without the other is the confusion this whole
  # arrangement is meant to end. Of the two mismatches, only one is benign:
  #   flag set + unit stopped   -> canary starts it within a minute.
  #   flag clear + unit running -> opencode is pointed at direct Vertex while a
  #                                gateway burns CPU and collects no ledger,
  #                                and nothing anywhere reports that.
  aigatewayEnable = pkgs.writeShellScriptBin "aigateway-enable" ''
    set -euo pipefail
    # The directory is a dev-owned tmpfiles rule, created at boot, so the
    # touch needs no privilege. It is deliberately NOT `mkdir -p`'d here:
    # /var/lib is root-owned, so a dev-run mkdir would fail and abort under
    # `set -e` rather than help. If the directory is missing, tmpfiles has not
    # run and that is the thing to fix.
    touch ${aigatewayFlag}
    exec sudo systemctl start aigateway.service
  '';
  aigatewayDisable = pkgs.writeShellScriptBin "aigateway-disable" ''
    set -euo pipefail
    # Clear the flag BEFORE stopping. The canary acts only while the flag is
    # present, so the reverse order races it into restarting what you just
    # stopped — and it would be right to.
    rm -f ${aigatewayFlag}
    exec sudo systemctl stop aigateway.service
  '';

  # Health endpoint the canary probes. Spring Boot actuator, unauthenticated
  # (verified 2026-09-13: `/` and `/v1beta1` return 401, this returns 200
  # {"status":"UP"}). A TCP connect is NOT enough — the Spring listener binds
  # before the app is serving, and the cfp canary already learned that lesson.
  #
  # The AGGREGATE endpoint, not /actuator/health/liveness. Liveness is only
  # `livenessState` — it stays UP with the ledger's postgres dead, which is a
  # state the canary's `compose stop` + `up --no-recreate` would actually heal
  # (no recreate, so the ledger survives). The aggregate covers r2dbc, redis,
  # ssl and diskSpace, and returns 503 when any is DOWN, which `curl -f`
  # already treats as failure.
  #
  # Accepted false-positive vector: `diskSpace` goes DOWN under 10 MB free, so
  # a full disk would make this restart a gateway that is not the problem. The
  # 30-minute loop detection below caps that at one restart per ~33 min and
  # pages instead, which is the right outcome for a full disk anyway.
  aigatewayHealthUrl = "http://127.0.0.1:8080/actuator/health";

  # Author-side PR shepherd (see systemd.services.lgtm-shepherd below). A
  # separate flag from enableLgtm on purpose: the shepherd watches PRs *I*
  # authored and is a different blast radius from the reviewer that handles
  # work PRs, so each must be switchable without the other.
  enableLgtmShepherd = true;

  # Where lgtm-shepherd's code lives: the shepherd/ package in the
  # eng-agent-platform ROOT checkout, which is how stall-watch and agent-wait
  # deploy too (no auto-pull; shepherd/src/deployMain.ts is the deploy). Moved
  # from the deprecated lgtm repo in lgtm-0q1b.68 (plan: eng-agent-platform
  # docs/plans/2026-12-05-shepherd-move-plan.md). Its config is that package's
  # own lgtm.yml (shepherdConfig; lgtm-0q1b.70), so it no longer needs the
  # ~/projects/lgtm checkout.
  shepherdDir = "/home/dev/projects/eng-agent-platform/shepherd";
  shepherdConfig = "${shepherdDir}/lgtm.yml";

  # The units' start-up guard, shared by lgtm-shepherd and lgtm-rollout-validate.
  # Installs dependencies only on a fresh checkout: a changed lockfile is
  # deployMain's job, never a sweep's (npm ci deletes node_modules first, so a
  # sweep doing it would race the other unit and stall-watch's reads). Warns,
  # without failing, when the install is older than the lockfile or the root
  # checkout is off main, since either means what runs is not what merged.
  shepherdPreflight = ''
    if [ ! -f ${shepherdDir}/src/shepherdMain.ts ]; then
      echo "shepherd code missing at ${shepherdDir}; see hosts/cloudbox/configuration.nix (shepherdDir)" >&2
      exit 1
    fi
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
  '';

  # oc-auto-attach is a self-packaged shell tool (pkgs/oc-auto-attach) that the
  # pigeon daemon shells out to after a `/launch` chat command, to open the
  # new session in the right tmux+nvim window. We pin its absolute path here
  # because the daemon runs under systemd with a locked-down PATH that does NOT
  # include ~/.nix-profile/bin (where home-manager installs it for the user).
  # Without this, the spawn returns ENOENT and is silently swallowed — sessions
  # launched from the chat never auto-attach. The same package is *also*
  # installed into the user's profile via users/dev/home.base.nix, so the CLI
  # `opencode-launch` keeps working as before.
  oc-auto-attach = pkgs.callPackage ../../pkgs/oc-auto-attach { };

  # nvims is the nvim launcher (pkgs/nvims) that oc-auto-attach spawns when it
  # needs to create a new tmux window for a launched session. Same locked-down
  # PATH problem as oc-auto-attach above: without an absolute path injected
  # into the pigeon-daemon service env, `command -v nvims` returns empty and
  # the script's "tmux new-window -- nvims" branch silently skips. End result:
  # /launch into a project with no existing nvim pane runs headlessly inside
  # opencode-serve with no plugin loaded, completes with no chat
  # notification, and the user is left hanging. See workstation-1lp.
  nvims = pkgs.callPackage ../../pkgs/nvims { };

  # claude-failover-proxy (cfp): the budget-gated Vertex->Max failover router
  # (8fe.14 / T13). Packaged from the private GitHub release asset; see
  # pkgs/claude-failover-proxy/default.nix. NixOS configs don't receive the
  # flake's localPkgs, so callPackage it directly here for the systemd service.
  claude-failover-proxy = pkgs.callPackage ../../pkgs/claude-failover-proxy { };

  # teamclaude: the personal Claude Max rotator (upstream KarpelesLab/teamclaude,
  # tagged release). Same rationale as above — NixOS configs don't receive the
  # flake's localPkgs, so callPackage pkgs/teamclaude directly for the service.
  teamclaude = pkgs.callPackage ../../pkgs/teamclaude { };

  # opencode-frontdoor: the opaque single-port reverse proxy for the serve pool.
  # Same rationale as above — callPackage pkgs/opencode-frontdoor directly here.
  opencode-frontdoor = pkgs.callPackage ../../pkgs/opencode-frontdoor { };

  # goose itself is NOT bound here: goose-serve runs /var/lib/goose/current,
  # the approved binary (modules/goose-current.nix, which also carries the
  # pkgs.goose name-collision warning).

  # Shared shell resolver for the opencode serve HTTP Basic credential
  # (workstation-km5f). Sourced by the serve canary and the frontdoor canary so
  # both probe the serves with the same credential the real clients use, and so
  # all callers obey one canonical resolution rule (env -> *_FILE ->
  # /run/secrets/opencode_server_password, trimmed, empty == auth off).
  opencode-serve-auth-sh = pkgs.callPackage ../../pkgs/opencode-serve-auth-sh { };

  # CLI/tool credentials (gh, Atlassian, BuildBuddy, Datadog, Jenkins, ...) for
  # agent shells that have no opencode shell-env plugin -- goose-serve sources
  # it so goose's tool shells see what opencode's bash tool sees. The table is
  # asserted equal to shell-env.ts's by pkgs/agent-secret-env-sh/test.sh.
  agent-secret-env-sh = pkgs.callPackage ../../pkgs/agent-secret-env-sh { };
  # GOOSE_SHELL for goose-serve's tool shells (workstation-pp9r.4), each
  # command in its own capped user scope under goose-agent.slice
  # (workstation-6w7i.7; sizes and slice name in lib/goose-agent.nix, the
  # slice itself ships from users/dev/goose-agent.nix).
  gooseAgent = import ../../lib/goose-agent.nix;
  goose-tool-shell = pkgs.callPackage ../../pkgs/goose-tool-shell {
    inherit (gooseAgent) sliceName;
    inherit (gooseAgent.hosts.cloudbox) scopeMemoryMax scopeMemorySwapMax;
  };

  # Store-path reduction for the serve-canary's staleness comparison. Extracted
  # 2026-08-01 (workstation-jj5x) so the comparison is unit-testable: the logic
  # was correct but untested, and an untested comparison is one refactor away
  # from the full-path form that reports STALE unconditionally.
  # See pkgs/opencode-store-prefix-sh/test.sh.
  opencode-store-prefix-sh = pkgs.callPackage ../../pkgs/opencode-store-prefix-sh { };

  # Windowing/rotation/partial-line/probe-table logic for the plugin-load canary
  # (E2, workstation-5yox). Extracted for the same reason as the library above:
  # byte-offset arithmetic over a shared 668MB log cannot be verified by looking
  # at a green timer. See pkgs/opencode-plugin-canary-sh/test.sh, wired into
  # `nix flake check`.
  opencode-plugin-canary-sh = pkgs.callPackage ../../pkgs/opencode-plugin-canary-sh { };

  # mn9r M5: serve-pool descriptor (single source of truth in
  # users/dev/serve-pool.nix). cloudbox = K=4 on ports 4096..4099, serve-0 ==
  # :4096. routingDbPath is the file BOTH the serves (OPENCODE_ROUTING_DB) and
  # pigeon (PIGEON_DAEMON_DB_PATH) open for the session-lease CAS (DM5-1). It is
  # pigeon's EXISTING unified daemon DB (the pigeon service's
  # WorkingDirectory/data/pigeon-daemon.db default) — that single file holds
  # pigeon's swarm/outbox state AND the routing tables, so we point both env
  # vars at it rather than a fresh path (a fresh path would orphan pigeon's
  # swarm/outbox state and force a re-seed). pigeon already created the routing
  # schema there (checksum e5c8e409..., version 1), so serves boot-assert clean.
  servePool = (import ../../users/dev/serve-pool.nix).forHost.cloudbox;
  # pigeon-odrg: rebuild better-sqlite3 at start if a switch changed the
  # daemon's Node ABI. See users/dev/pigeon-native-check.nix.
  pigeonNativeCheck = import ../../users/dev/pigeon-native-check.nix {
    inherit pkgs;
    repo = "/home/dev/projects/pigeon";
  };
  routingDbPath = "/home/dev/projects/pigeon/packages/daemon/data/pigeon-daemon.db";
  # port -> OPENCODE_SERVE_ID lookup for the templated unit's ExecStart, where
  # the systemd instance specifier %i is the port. Generated from the same list
  # as PIGEON_SERVE_ENDPOINTS so serve-<i> can never drift from endpoint i.
  serveIdCase = lib.concatStringsSep "\n" (lib.imap0
    (i: port: "          ${toString port}) export OPENCODE_SERVE_ID=serve-${toString i} ;;")
    servePool.ports);

  # Shared alert helper for canaries (opencode-frontdoor-canary and serve pool canary).
  # Extracted to pkgs/opencode-drift-alert so devbox's frontdoor-canary uses the SAME
  # escalation logic instead of a fork -- devbox had detection without escalation and
  # repeated this host's 2026-07-24 incident on 2026-07-29/30. The full incident history
  # and the backoff/severity rationale now live in that package's header comment.
  driftAlert = pkgs.callPackage ../../pkgs/opencode-drift-alert { };

  # Pool-canary account classification (HEALTHY / SERVING), shared by
  # teamclaude-pool-canary and teamclaude-relogin-reminder. Tested by
  # hosts/cloudbox/test-teamclaude-healthy.sh (checks.teamclaude-healthy).
  teamclaudeHealthyJq = ./teamclaude-healthy.jq;

  # Drift canary (workstation-4ze8), layer 2 for the stale-deploy gate. The
  # library holds the predicates; the runner is a FILE rather than shell inside
  # this module so pkgs/hm-deploy-canary-sh/test-behaviour.sh can drive it
  # as-shipped. Layer 1 failed exactly once in the glue, and only a behavioural
  # test could see it.
  hmCanaryLib = pkgs.callPackage ../../pkgs/hm-deploy-canary-sh { };
  hmGateLib = pkgs.callPackage ../../pkgs/hm-deploy-gate-sh { };
  hmCanaryRunner = pkgs.writeShellScript "hm-deploy-canary"
    (builtins.readFile ../../pkgs/hm-deploy-canary-sh/canary.sh);
in
{
  imports = [
    ../../modules/goose-cutover.nix
    ./llm-ledger.nix
    ./llm-fleet.nix
    ./grafana.nix
  ];

  # Guard: abort activation if applying the wrong host's config.
  # Devbox and cloudbox share arch and user — applying the wrong flake target
  # overwrites system identity, secrets paths, and service configs.
  # Skipped when /etc/hostname doesn't exist yet (fresh nixos-anywhere install).
  system.activationScripts.assertHostname = ''
    expected="cloudbox"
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
    defaultSopsFile = "/var/lib/workstation-secrets/cloudbox.yaml";
    validateSopsFiles = false;
    age = {
      # Age key lives on root disk (no separate /persist on GCP)
      keyFile = "/var/lib/sops-age-key.txt";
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
      # 1Password guest credentials for the standalone Chrome-Agent vault
      onepassword_agent_guest = {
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
      cloudflare_api_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Personal Anthropic subscription token. Consumed by the
      # @ex-machina/opencode-anthropic-auth opencode plugin (loaded by
      # opencode-serve below) to authenticate against the Anthropic API as
      # the personal subscription. Despite the secret name and the
      # CLAUDE_CODE_OAUTH_TOKEN env-var name (which the plugin requires
      # verbatim), Claude Code itself is not installed.
      claude_personal_oauth_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # TeamClaude proxy.apiKey. This is a COPY of proxy.apiKey in the
      # writable runtime config at /home/dev/.config/teamclaude.json (which
      # TeamClaude owns and rewrites on OAuth-token refresh). The two MUST
      # match. The teamclaude.service reads its apiKey from that config file,
      # NOT from here — this secret exists so (a) the verification curl can
      # authenticate and (b) the claude-failover-proxy router can send it as
      # CFP_TEAMCLAUDE_API_KEY (8fe.14 / T13). Rotating means regenerating in
      # both places.
      teamclaude_api_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Pigeon daemon secrets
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
      # Incoming-webhook URL for #alerts in the cloudbox Slack workspace
      # (pigeon-4ogz.10). Only the pigeon-daemon start script reads it, as
      # PIGEON_SLACK_ALARM_WEBHOOK_URL: the direct-fallback alarm for when the
      # worker is unreachable. It can post to that one channel and nothing else.
      # A credential, so it is exported in the start script, never Environment=.
      pigeon_slack_alarm_webhook = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
        # dx8p Stage 1: the pigeon bearer token. owner=dev is LOAD-BEARING, not
        # boilerplate -- sops-nix defaults to root:0400, but pigeon, the four
        # serves, and the front door all run as dev and read this file at CALL
        # TIME (see docs/plans/2026-07-26-dx8p-stage1-pigeon-token.md). If this
        # is root-only, every client silently falls back to sending no header
        # and 401s against an armed pigeon.
        pigeon_daemon_auth_token = {
          owner = "dev";
          group = "dev";
          mode = "0400";
        };
      # Google Gemini API key for OpenCode (direct API)
      gemini_api_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # TypeSafe AI API key (jev decision model). Read by typesafe-sdk as
      # TYPESAFE_API_KEY; exported in home.cloudbox.nix and shell-env.ts.
      # Work host: TypeSafe offers Zero Data Retention only on enterprise
      # plans, so anything sent from here is retained under their DPA.
      typesafe_api_key = {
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
      # lgtm multi-reviewer PATs (classic, repo + read:org, SSO-authorized),
      # one per reviewer GitHub login. Decrypted to /run/secrets and then
      # materialized to ~/.config/lgtm/tokens/<login>.pat (chmod 600, owner
      # dev) by home.activation.deployLgtmTokens, where the `lgtm-gh`
      # wrapper reads them. The wrapper resolves the login from a
      # worktree's .lgtm-reviewer and execs `gh` with GH_TOKEN set so a review
      # posts under that identity. See lgtm:
      # docs/plans/2026-04-30-multi-reviewer-identity-design.md and the
      # workstation managing-secrets skill. Rotating a token: re-run
      # `sops set secrets/cloudbox.yaml '["lgtm_token_<login>"]' '"<pat>"'`
      # then a home-manager switch re-materializes the file.
      lgtm_token_johnnymo87 = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      lgtm_token_Krosantos = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      lgtm_token_jamesvec = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Atlassian API token (for nvim FetchJiraTicket/FetchConfluencePage)
      atlassian_api_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Atlassian org config (non-secret but org-identifying)
      atlassian_site = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      atlassian_email = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      atlassian_cloud_id = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # BuildBuddy host + org API key (read-only). Used by `bb` CLI and the
      # bb-test-log helper to fetch raw test logs from the BuildBuddy
      # enterprise API. See assets/opencode/skills/using-buildbuddy.
      buildbuddy_host = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      buildbuddy_api_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Azure DevOps PAT (for private Maven/artifact registry)
      azure_devops_pat = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Datadog Personal Access Token (Bearer auth for dd-cli / MCP).
      dd_pat = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Slack MCP token (xoxp User OAuth via registered Slack app)
      slack_mcp_xoxp_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Deps lane's own Slack bot token (xoxb), used instead of the xoxp above
      # for the lane's posts when present.
      deps_lane_slack_bot_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # PagerDuty MCP User API token
      pagerduty_user_api_key = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Rollbar MCP project access token (read scope)
      rollbar_access_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # LGTM Slack app bot token (app A0CH0AN8QFN, bot @lgtm2/"lgtm",
      # chat:write only; IT ETSD-35832). lgtm posts its alerts to #lgtm
      # (C0CGT0TDDPY) with it. Plan: johnnymo87/lgtm docs/plans/2026-11-10-lgtm-offbox-design.md.
      lgtm_slack_bot_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Figma MCP (Framelink) personal access token, `file_content:read` only.
      # Figma caps PATs at 90 days: see the figma-mcp-setup skill for rotation.
      figma_access_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # GCP project name (org-identifying)
      google_cloud_project = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Shared secret between goose-serve and the pigeon daemon's goose runner:
      # goose's GOOSE_SERVER__SECRET_KEY on one side, pigeon's
      # PIGEON_GOOSE_ACP_TOKEN on the other. They must never disagree, because
      # a mismatch is not a degraded state -- pigeon's ACP preflight treats 401
      # as PERMANENT and never retries, so every goose launch stays dead until
      # a human intervenes.
      #
      # DELIBERATELY NO restartUnits, which is not the obvious choice and was
      # wrong in the first draft of this file. sops-nix writes changed secrets'
      # units to /run/nixos/activation-restart-list, but
      # switch-to-configuration skips any unit carrying
      # X-RestartIfChanged=false -- which goose-serve sets, below, so it does
      # NOT survive a turn in flight. Listing both units here would therefore
      # restart pigeon-daemon ONLY, handing it a new token while goose-serve
      # kept the old key: precisely the split-brain the listing appears to
      # prevent. Half an automatic restart is worse than none.
      #
      # ROTATING THIS SECRET is therefore a manual, three-unit operation. honkd
      # (user unit, reads this file through ~/.local/state/honk/secret) sits
      # between them, and goose comes FIRST: a honkd that starts against goose's
      # old key fails, and its restart backoff (RestartSteps) can then hold it
      # down for up to 5 minutes.
      #   sudo systemctl restart goose-serve
      #   systemctl --user restart honkd
      #   sudo systemctl restart pigeon-daemon
      # Do it in a window: bouncing the serve kills any in-flight turn.
      pigeon_goose_acp_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # aigateway dev-checkout path (org-identifying directory name, treated as a secret to keep it out of public source)
      aigateway_dir = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # ba CLI GitHub repo path (org/repo, org-identifying)
      ba_cli_repo = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Jenkins credentials (for ba login)
      jenkins_api_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      jenkins_user = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Jenkins hostname. Org-identifying, so it is a secret rather than a
      # literal: it feeds the /etc/hosts template below (via sops.templates,
      # rendered at activation) and the JENKINS_HOST env var. See the
      # reading-jenkins-builds skill's INTERNAL.md for the value and the path.
      jenkins_host = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Google Workspace CLI (gws) OAuth credentials
      gws_client_id = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      gws_client_secret = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      gws_refresh_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # CCR Worker URL for Pigeon daemon
      ccr_worker_url = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Azure DevOps npm registry URL (org-identifying)
      ado_npm_registry_url = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Bundler private gem source credentials
      bundle_gem_fury_io = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      bundle_enterprise_contribsys_com = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      bundle_gems_graphql_pro = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Generic-named per scrubbing-company-references skill: the host name
      # (which encodes the vendor) is itself stored as a separate secret and
      # composed at activation time into the Bundler-required env var name.
      bundle_source_host = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      bundle_source_token = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
      # Bazel remote cache URL — the bucket name encodes the GCP project, so
      # it lives in sops rather than in source. CURRENTLY UNUSED: ~/.bazelrc
      # no longer sets --remote_cache at all (see users/dev/home.base.nix —
      # the bucket was never reachable without --google_default_credentials,
      # and setting an https cache there broke mono's gRPC remote downloader).
      # Kept declared so restoring it needs no re-encryption; safe to drop.
      bazel_remote_cache_url = {
        owner = "dev";
        group = "dev";
        mode = "0400";
      };
    };
  };

  # NO cloudflared here, deliberately. Removed 2026-09-13; do not restore it by
  # copying the devbox block.
  #
  # This host ran a second connector on the SAME tunnel as devbox, sharing one
  # token. It served exactly two hostnames, and both reasons are now gone:
  #   - `ccr.mohrbacher.dev` fronted the pigeon daemon. It was a dead relic of
  #     the CCR webhook architecture (the chat now posts to the Worker and the
  #     daemon POLLS outbound), and it was exposing pigeon unauthenticated to
  #     the internet -- see #502. The tunnel was deleted outright on 2026-09-13.
  #   - `boldco.mohrbacher.dev` was a DEVBOX-only service (retired 2026-10-26).
  #     It never had an origin here.
  # No cloudbox-specific hostname has ever existed in the mohrbacher.dev zone.
  #
  # Removing the service rather than fixing it also deletes, rather than
  # mitigates, the token-in-argv bug: this host still passed the tunnel token as
  # a command-line argument, where /proc/<pid>/cmdline (mode 444) made it
  # readable by any local uid despite the sops file being 0400. devbox got
  # `--token-file` in #502; cloudbox never needs the fix because it no longer
  # holds a token at all.
  #
  # Any future tunnel token goes to devbox ONLY; there is no longer a
  # two-host coordination problem.
  #
  # The sops ENTRY for cloudflared_tunnel_token is removed from this host's
  # declarations below, so it stops being decrypted into /run/secrets. The
  # ciphertext still sits in secrets/cloudbox.yaml; clearing it needs cloudbox's
  # own age key (/var/lib/sops-age-key.txt) and so must be done on that host.

  # Goose ACP server, the backend behind `/launch --backend goose`.
  #
  # Mirrors hosts/devbox/configuration.nix (#567) -- same port, same secret
  # name, same GOOSE_MODE -- with three deliberate differences, all of which
  # devbox and macOS should eventually adopt (tracked separately):
  #
  #  1. It runs the PACKAGED goose (pkgs/goose), not /home/dev/.local/bin/goose
  #     -- since L6, the approved one at /var/lib/goose/current, which a pin
  #     bump does not move (modules/goose-current.nix).
  #     The upstream asset is byte-identical to the hand-installed binary
  #     (sha256 a261d5b7...0830, verified on cloudbox 2026-09-21), so this
  #     changes provenance rather than behaviour, while turning two invisible
  #     runtime dependencies -- a 296 MB file in $HOME and nix-ld supplying
  #     /lib/ld-linux-aarch64.so.1 -- into a tracked store path.
  #
  #  2. There is NO ConditionPathExists. A false Condition is a SILENT skip:
  #     systemd marks the unit "done", does not restart it, and raises nothing.
  #     A preflight that exits non-zero is better -- but BE HONEST ABOUT HOW
  #     MUCH better, because an earlier draft of this comment claimed it "fails
  #     LOUDLY" and that is the same overclaim this file already had to retract
  #     for teamclaude (see the StartLimitBurst note further down). With
  #     Restart=always and RestartSec=5 the unit loops in
  #     `activating (auto-restart)` forever: it never reaches `failed`, so it
  #     never appears in `systemctl --failed` and never trips anything watching
  #     for a failed unit. What the preflight actually buys is a journal entry
  #     naming the cause, on a loop, instead of a unit that sits "done" and
  #     says nothing. That is a real improvement in diagnosis and NOT an alarm.
  #
  #     Either way pigeon still advertises goose while the serve is down --
  #     its gate reads its own env, not the serve's health -- so the genuine
  #     fix for the advertise-while-dead window belongs on the pigeon side.
  #     Tracked separately; do not mistake this unit for having closed it.
  #
  #  3. Restart=always, not on-failure. systemd counts death by SIGTERM/SIGINT
  #     as a CLEAN exit, so an external `kill` (or an OOM sweep) under
  #     on-failure leaves pigeon with no serve until someone notices. The
  #     opencode-serve units use `always` for the same reason.
  #
  # PROVIDER: cloudbox resolves models through GCP Vertex (active_provider:
  # gcp_vertex_ai in ~/.config/goose/config.yaml), NOT OpenAI as devbox does.
  # GCP_PROJECT_ID is org-identifying, so it comes from sops rather than being
  # written into this public file; GCP_LOCATION is not sensitive.
  #
  # CONFIG ROOT is deliberately left imperative (~/.config/goose/config.yaml).
  # goose WRITES to that file (`goose configure`, extension toggles, read
  # migrations), so a read-only home-manager symlink would break the
  # interactive CLI; and since the user file is the TOP layer of goose's config
  # precedence, a nix-generated /etc/goose/config.yaml could not override it
  # anyway. Environment variables ARE above the file -- goose's Config::get_param
  # checks env before the file -- so the unit pins every scalar it cares about
  # here and lets the file supply only `extensions:` and `active_provider`.
  # The `enabled` flags under `extensions:` are re-applied from
  # gooseExtensionsEnabled in users/dev/home.cloudbox.nix on every home-manager
  # switch (pkgs/goose-config-enforce); the file itself stays writable.
  systemd.services.goose-serve = {
    description = "Goose ACP server (backend for pigeon /launch --backend goose)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    # A bounce kills any in-flight turn, and goose 1.48.0 has no cancel -- the
    # turn dies silently rather than reporting. So do NOT let an unrelated
    # rebuild restart this; restart it deliberately, in a window:
    #   sudo systemctl restart goose-serve
    # reset-workspace does exactly that every night at 03:00 (Step 6), so
    # changes to this unit land by the next morning without a manual bounce.
    # NOT a rotation of pigeon_goose_acp_token, though: the nightly run never
    # restarts honkd, which reads the secret only at startup. Rotation still
    # needs the three-unit runbook on that secret above.
    #
    # This is also why the shared ACP secret above carries no restartUnits:
    # this very line is what would make such a listing fire for pigeon-daemon
    # but NOT for this unit, rotating one side of a shared secret. See the
    # comment on pigeon_goose_acp_token for the full reasoning.
    restartIfChanged = false;

    # goose's bundled `developer` extension spawns shells for its tools, and
    # those tools inherit THIS process's PATH -- pigeon's ACP client does not
    # send goose/useLoginShellPath, so nothing recovers a login PATH later.
    #
    # An explicit short list here (bash/coreutils/git/ripgrep) looks tidy and is
    # a trap: it silently removes ssh, nix, node, gh, bd, sudo and python from
    # every tool call the agent makes. The session would handshake fine and die
    # on its first real command -- "accepted, then dead", the shape this whole
    # effort exists to eliminate. Use the same full path the opencode serves
    # use (see opencode-serve@ below), wrappers first so setuid binaries
    # resolve before their plain counterparts.
    path = [ "/run/wrappers" config.system.path "/home/dev/.nix-profile" "/home/dev/.local" ];

    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = "dev";
      # Dedicated serve WorkingDirectory (not /home/dev) so goose-serve's
      # process-cwd HookManager::load() discovers serve-only plugins from
      # /home/dev/.local/state/goose-serve/.agents/plugins/ (users/dev/goose-poll-guard.nix)
      # without creating user-scope ~/.agents/plugins (which standalone `goose run`
      # lanes and interactive CLI `goose` would also see). Pre-created by
      # systemd.tmpfiles.rules below; every ACP session still uses its own
      # per-session working_dir from session/new, and global hints/skills still
      # resolve from HOME=/home/dev.
      WorkingDirectory = "/home/dev/.local/state/goose-serve";
      Environment = [
        "HOME=/home/dev"
        # Approved for this integration (design doc 36.5): the human's
        # interactive agent config already permits every tool, so a
        # per-call approval prompt would block an unattended ACP turn forever.
        # Overrides GOOSE_MODE: smart_approve in the user's config.yaml.
        "GOOSE_MODE=auto"
        "GOOSE_DISABLE_KEYRING=true"
        # Pin the provider by ENV rather than trusting the user's config file.
        # goose resolves GOOSE_PROVIDER above the file's `active_provider` key,
        # so this makes an interactive `goose configure` -- which rewrites that
        # file -- unable to repoint the serve at a different backend. Strictly
        # better than detecting the drift and refusing to start, which is what
        # the first draft did.
        "GOOSE_PROVIDER=gcp_vertex_ai"
        "GCP_LOCATION=global"
        "GOOGLE_APPLICATION_CREDENTIALS=/home/dev/.config/gcloud/application_default_credentials.json"
        # Send Claude-on-Vertex through claude-failover-proxy like every other agent
        # on this host, keyed by goose's session id so cfp's stickiness keeps a
        # session on one backend (and therefore one prompt cache). Needs the patched
        # goose in pkgs/goose; stock goose ignores both variables.
        # A cfp restart (it has no restartIfChanged=false) drops any goose turn with a
        # model request in flight, as it does for opencode; goose does not retry a
        # refused or cut connection. Accepted: same exposure as every other agent here.
        "GCP_VERTEX_HOST=http://127.0.0.1:8789"
        # Comma-separated (goose >= patched-1.54.0.13; older goose rejects the list
        # and fails every Vertex turn, so this ships with the pkgs/goose bump):
        # x-opencode-session for cfp's stickiness, x-session-id for aigateway's
        # ledger (cfp forwards request headers on its Vertex leg, so Claude rows
        # carry it too). x-parent-session-id names a delegated subagent's parent.
        # The gateway records both only from mono#5865 on; before that it ignores
        # them. Bead workstation-tzzk.
        "GCP_VERTEX_SESSION_HEADER=x-opencode-session,x-session-id"
        "GCP_VERTEX_PARENT_SESSION_HEADER=x-parent-session-id"
        # Thinking parity with opencode's SDD agents (variant high: Gemini
        # thinkingConfig {thinkingLevel: high, includeThoughts: true}). Unset,
        # goose sends Gemini 3 no thinkingConfig, and Vertex's default for
        # gemini-3.8-flash measured about medium (bead workstation-6w7i.18).
        # Recipes have no per-role effort field, so this is serve-wide. For
        # claude-opus-5-5 (always-on adaptive) it changes nothing: goose already
        # maps an unset effort to adaptive `high`. It WOULD turn thinking on for
        # adaptive-mode or non-adaptive Claude models (opus-5, sonnet, haiku-4-5),
        # which is why it is set here and not in config.yaml: the CLI and honk's
        # test sandbox (haiku-4-5) keep their old behaviour. Not `medium`: that
        # would lower every Opus lead here, stall-watch's coordinators included,
        # and delegates inherit the lead's effort (goose-provider-types model.rs
        # INHERITED_SESSION_PARAM_KEYS). Each session persists the effort it
        # started with, so removing this affects new sessions only. Live at the
        # next goose-serve restart (restartIfChanged = false).
        "GOOSE_THINKING_EFFORT=high"
        # Preserve 1.54 auto-compact threshold (0.8 * 1M context = 800k tokens on Opus)
        # instead of 1.60's default 225k limit. Inert on 1.54.
        "GOOSE_AUTO_COMPACT_TOKEN_LIMIT=800000"
        # GCP_VERTEX_GEMINI_HOST (Gemini-only host override) is set in ExecStart
        # from the aigateway intent flag, like opencode's gemini baseURL.
        # cfp's Vertex leg goes through a gateway that attributes each request by the
        # caller's identity, so goose's token must carry the email scope as gcloud's
        # does; with cloud-platform alone the gateway answers 503.
        #
        # QUOTED because the value contains a space. Entries in this list are written
        # into the unit verbatim, and systemd splits an unquoted Environment= line at
        # whitespace: it kept GCP_AUTH_SCOPES=<cloud-platform> and dropped the email
        # scope as an "Invalid environment assignment" (a journal warning on every
        # daemon-reload, nothing louder). So goose-serve ran with cloud-platform alone
        # from the day this was added, and every request cfp routed to Vertex got the
        # 503 above. It went unnoticed while Opus went to Max first; once that was
        # turned off, new goose sessions sat silent. Any future entry here whose value
        # has a space needs the same escaped quotes.
        "\"GCP_AUTH_SCOPES=https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email\""

        # ---- Tool-shell environment, NOT goose's provider config. ----
        # Everything below exists for the shells goose's developer extension
        # spawns (they inherit this unit's env and nothing else), so they get the
        # CLI credentials and git defaults an opencode bash tool call gets. NOT
        # covered: OPENCODE_HOSTNAME and the per-session KUBECONFIG overlay
        # (goose shells use ~/.kube/config directly). goose reads none of these: its
        # provider is pinned by the GOOSE_*/GCP_* lines above. The secrets half
        # is sourced in ExecStart (agent-secret-env-sh).
        #
        # Same non-interactive git defaults as shell-env.ts, so a `git commit`
        # without -m or a `git rebase --continue` cannot hang a turn on an editor.
        "GIT_EDITOR=:"
        "GIT_SEQUENCE_EDITOR=:"
        "EDITOR=:"
        "GIT_PAGER=cat"
        # Same values opencode-serve@ sets for its children (gcloud/Vertex SDK
        # tooling, dd-cli).
        "GOOGLE_CLOUD_LOCATION=global"
        "DD_SITE=us3.datadoghq.com"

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

        # Worker poll-guard PreToolUse hook (users/dev/goose-poll-guard.nix,
        # pkgs/goose-poll-guard). Env-gated so standalone `goose run` lanes and
        # interactive CLI sessions exit 0 immediately; inside goose-serve,
        # coordinators and untagged/exempt sessions are skipped by the hook.
        # Phase 1: log-only (records would-redirect events to
        # ~/.local/state/poll-guard/events.jsonl, never blocks). Instant kill-
        # switch: `touch ~/.local/state/poll-guard/disabled`. Live at next
        # goose-serve restart (restartIfChanged = false; nightly at latest).
        "WORKER_GUARD=1"
        "POLL_GUARD_MODE=log-only"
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

        # Read a secret, or die saying which one. NOT a paranoid flourish:
        # `export VAR="$(cat missing)"` does NOT abort under `set -e`, because
        # export's own exit status is 0 regardless of the substitution. Verified
        # on bash 5.3 -- the script sails on with VAR empty. goose does reject an
        # empty secret key, but reports it as "secret key required", pointing at
        # the wrong thing; and the same silent-empty read on the pigeon side
        # would leave it advertising goose while every connect 401s.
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
        GCP_PROJECT_ID="$(read_secret /run/secrets/google_cloud_project)"
        export GOOSE_SERVER__SECRET_KEY GCP_PROJECT_ID

        # Gemini (the sonnet-tier subagent roles, pkgs/goose-roles) must not follow
        # GCP_VERTEX_HOST blindly. With the aigateway intent flag set it goes
        # through cfp to the gateway (see below), which ledgers and prices it
        # like opencode's Gemini (same rule as injectAigatewayBaseUrl: flag set but gateway down fails
        # loud, and the canary restarts the gateway). Flag absent: straight to
        # Vertex's global endpoint. Read at start only; the flag changing takes
        # effect at the next goose-serve restart (nightly). Bead workstation-tzzk.
        #
        # With the flag set, Gemini goes to cfp (:8789), not straight to the
        # gateway: cfp >= v0.16.0 sends gemini-4-neon streamGenerateContent to the
        # Gemini Enterprise seat (agy) under CFP_GEMINI_AGY_BUDGET_DOLLARS and
        # passes everything else, unchanged, to the gateway (CFP_AIGATEWAY_URL).
        # That spreads Neon across the seat and Vertex. Seat turns are ledgered
        # from cfp events (backend agy), Vertex turns by the gateway as before.
        # Rollback: point this back at :8080. Bead eng-agent-platform-ul4.28.9.
        if [ -e ${aigatewayFlag} ]; then
          GCP_VERTEX_GEMINI_HOST=http://127.0.0.1:8789
        else
          GCP_VERTEX_GEMINI_HOST=https://aiplatform.googleapis.com
        fi
        export GCP_VERTEX_GEMINI_HOST

        # CLI/tool credentials for goose's tool shells: the same table opencode's
        # shell-env plugin injects into every bash tool call (GH_TOKEN, Atlassian,
        # BuildBuddy, DD_PAT, Jenkins, Cloudflare, GOOGLE_CLOUD_PROJECT, ...).
        # All optional; a missing secret exports nothing and never fails start.
        #
        # SKIPPED: model-provider credentials. goose's provider is Vertex via ADC
        # (above) and no tool a goose shell runs needs them, so this is least
        # privilege (goose itself reads none of these three names).
        #
        # READ ONCE, AT START. opencode re-reads /run/secrets on every bash call;
        # goose shells get what was there when this unit last started. A rotated
        # or newly added secret reaches goose only after
        # `sudo systemctl restart goose-serve`.
        #
        # REACH: every goose session on this serve gets these -- pigeon's goose
        # launches, the stall-watch coordinator and the maven-renovate recipe
        # lanes alike -- the same exposure every opencode session already has.
        source ${agent-secret-env-sh}
        AGENT_SECRET_ENV_SKIP="CLAUDE_CODE_OAUTH_TOKEN GOOGLE_GENERATIVE_AI_API_KEY GEMINI_API_KEY" \
          agent_secret_env_export

        # Preflight for the imperative state this unit CANNOT generate. Each
        # check is here because its absence fails late -- on the first real
        # turn, inside a user's launch, minutes or hours after a green start --
        # rather than at startup where the journal will name it.
        #
        # The provider itself is no longer checked: GOOSE_PROVIDER above
        # overrides the file outright, so there is nothing to drift.
        cfg="$HOME/.config/goose/config.yaml"
        if [ ! -r "$cfg" ]; then
          echo "goose-serve: $cfg missing or unreadable; goose cannot resolve its extensions" >&2
          exit 1
        fi
        # Vertex authenticates with ambient application-default credentials.
        # Absent, goose starts happily and every turn fails to authenticate.
        adc="$HOME/.config/gcloud/application_default_credentials.json"
        if [ ! -r "$adc" ]; then
          echo "goose-serve: $adc missing or unreadable; Vertex turns will fail to authenticate" >&2
          echo "goose-serve: re-create it with: gcloud auth application-default login" >&2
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

      # MEMORY CAP (workstation-pp9r.3). Until 2026-11 this unit was uncapped
      # in system.slice. Every goose tool shell is a child in this cgroup, so
      # its usage is goose plus whatever its sessions run.
      #
      # 14G + MemorySwapMax=1G: the opencode-serve@ numbers below, for the same
      # Max-only reasons (h1y6: memory.high stalls instead of killing;
      # unbounded swap lets the cap relocate into zram). Not true parity: an
      # opencode tool command runs in its own oc-agent scope (10G), outside its
      # serve's 14G, while goose's 14G holds goose AND every tool command.
      # Nightly peaks over the 30 days to 2026-11-05 were 0.9-3.3G; the one
      # outlier was 28.6G (Oct 20, 133.8G written: a session building, and
      # memory.peak counts page cache, so less of it was unreclaimable). 14G
      # sits 4x above the routine.
      MemoryMax = "14G";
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

  # Pigeon daemon service.
  #
  # Deliberately does NOT depend on cloudflared-tunnel.service -- see the
  # matching comment in hosts/devbox/configuration.nix. The dependency was a
  # rename artifact (commit 58ff034, `ccr-webhooks` -> `pigeon-daemon`); the
  # daemon polls the CCR Worker outbound and never receives an inbound push, and
  # `requires=` meant a cloudflared failure would stop the notification path.
  # The pigeon-stack target still `wants` both units, so boot is unchanged.
  systemd.services.pigeon-daemon = {
    description = "Pigeon daemon service";
    wantedBy = [ "multi-user.target" ];
    # goose-serve is wanted, NOT required: pigeon must keep serving opencode
    # sessions even if the goose backend is down. `after` only orders startup,
    # so a slow goose does not delay pigeon past its own readiness.
    wants = [ "network-online.target" "goose-serve.service" ];
    after = [ "network-online.target" "goose-serve.service" ];

    # NO neovim here, deliberately -- see NVIM_BIN below.
    #
    # This list does not stay inside the daemon. oc-auto-attach spawns tmux
    # panes on pigeon's behalf, and tmux stamps the spawning process's PATH
    # into every pane it creates, so anything here becomes what the user's
    # editor pane resolves. A bare pkgs.neovim used to sit in this list (for
    # the daemon's own `nvim --server` RPC client) and consequently shadowed
    # the home-manager-wrapped nvim in that pane, failing at startup with
    # `module 'nvim-treesitter.configs' not found` -- the same landmine the
    # note on environment.systemPackages below already warned about, re-trodden
    # one layer down. Treat this list as user-visible, not unit-private.
    #
    # This is the systemd half of workstation-v8t5; the PATH half lives in
    # pkgs/oc-auto-attach/canonical-path.sh.
    path = [ pkgs.nodejs pkgs.bash pkgs.coreutils ];

    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = "dev";
      WorkingDirectory = "/home/dev/projects/pigeon/packages/daemon";
      Environment = [
        "HOME=/home/dev"
        "NODE_ENV=production"
        "CCR_MACHINE_ID=cloudbox"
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
        # open as OPENCODE_ROUTING_DB (DM5-1).
        # frontdoor-exempt(C9): pigeon's data-plane fan-out; it must address every serve to route and reconcile them
        "PIGEON_SERVE_ENDPOINTS=${servePool.endpointsCsv}"
        "PIGEON_SERVE_LIVENESS=self"
        "PIGEON_DAEMON_DB_PATH=${routingDbPath}"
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
        # /model provider allowlist. cloudbox has Vertex creds connected, so opt
        # this machine into the two Vertex families on top of the anthropic/openai
        # default. (devbox has no Vertex creds and keeps the default.) Parsed by
        # packages/daemon/src/config.ts.
        "PIGEON_ALLOWED_PROVIDERS=anthropic,openai,google-vertex,google-vertex-anthropic"
        # Who may leave a message for a pull-mode session (a goose lane, which
        # cannot be pushed to; pigeon #165). Empty means nobody, and such a
        # session answers "not reachable". It also gates who may prompt a
        # topic-bound goose session. The id is the owner's user id in the
        # cloudbox Slack workspace (pigeon-4ogz.10); the Telegram id went with
        # Telegram (pigeon-4ogz.13).
        # It is half of a two-part switch: the lane only reads banked messages
        # when its own flag file exists, so set and unset the two together.
        "PIGEON_PULL_ALLOWED_USER_IDS=U0CKLESTD45"
        # His cloudbox-workspace Slack user id (not a secret). The direct-fallback
        # alarm prefixes <@id> only when PIGEON_SLACK_NOTIFY_OWNER=1, which is
        # deliberately NOT set: Jonathan wants no pushes for now (pigeon design
        # PR #231). Adding that line later turns the alarm mention on.
        "PIGEON_SLACK_OWNER_USER_ID=U0CKLESTD45"
        # Cross-machine swarm relay (pigeon-k0qn.11). ACCEPT_FROM: machines whose
        # swarm messages this daemon takes from the worker; SEND=1: relay a
        # message whose target is on another machine instead of failing it.
        # Receive is safe only because every machine is in the worker's
        # SHARED_KEY_REFUSED_MACHINES (per-machine keys). Rollback: delete both
        # lines and rebuild; queued relays then come back to their senders as
        # delivery.failed (never_collected), nothing is lost silently.
        "PIGEON_SWARM_RELAY_ACCEPT_FROM=devbox,macbook"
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
        "PIGEON_REMOTE_LAUNCH_FROM=devbox,macbook"
        "PIGEON_REMOTE_LAUNCH_SEND=1"
        # Absolute path to oc-auto-attach so launch-ingest.ts can find it
        # despite the locked-down systemd PATH. See let-binding above.
        "OC_AUTO_ATTACH_BIN=${oc-auto-attach}/bin/oc-auto-attach"
        # Absolute path to nvims so oc-auto-attach can spawn it when it has
        # to create a fresh tmux window. Same locked-down-PATH reasoning.
        "OC_NVIMS_BIN=${nvims}/bin/nvims"
        # Absolute path to a BARE neovim for the daemon's own `nvim --server`
        # RPC client (adapters/nvim-rpc.ts, honored since pigeon-d45j). Pinned
        # here rather than placed on `path` above precisely so it cannot leak
        # into the tmux panes oc-auto-attach creates and shadow the user's
        # plugin-wrapped nvim (workstation-v8t5).
        #
        # Bare is correct, not a compromise: `nvim --headless --server X
        # --remote-expr` does not source init.lua, so the RPC client never
        # needs the plugin set.
        "NVIM_BIN=${pkgs.neovim}/bin/nvim"
        # Absolute paths to tmux/pgrep so the /current-state command's
        # main-session enumeration (main-session-allowlist.ts) can shell out
        # to them despite the locked-down systemd PATH. Same reasoning as
        # OC_AUTO_ATTACH_BIN above. The daemon shares the host /tmp
        # (PrivateTmp=no) and runs as dev (uid 1000) with no TMUX_TMPDIR
        # override, so it reaches the user's default tmux socket at
        # /tmp/tmux-1000/default where the `main` session lives.
        "TMUX_BIN=${pkgs.tmux}/bin/tmux"
        "PGREP_BIN=${pkgs.procps}/bin/pgrep"
        # Goose ACP endpoint for pigeon's goose runner. Setting this is what
        # makes the daemon advertise `goose` in its X-Pigeon-Backends poll
        # header (canLaunchGoose = gooseRunners && gooseAcpUrl), which is what
        # lets the worker accept `/launch --backend goose` for this machine.
        #
        # The path MUST be /acp -- /ws does not serve the ACP protocol. The
        # token travels as a QUERY PARAMETER, not a bearer header (a Bearer
        # header gets 401); pigeon appends it from PIGEON_GOOSE_ACP_TOKEN
        # below, which is why it is absent from this URL.
        #
        # Points at honkd (:4280), the durable relay in front of goose-serve
        # (:4080), so a turn survives a pigeon or honkd restart. honkd's
        # downstream secret is a symlink to the same token. Rollback: set this
        # back to :4080, switch, and repoint session rows
        # (see the honk repo's docs/plans/2026-10-11-honk-m1-cutover.md).
        "PIGEON_GOOSE_ACP_URL=ws://127.0.0.1:4280/acp"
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
        # Slack direct-fallback alarm (pigeon-4ogz.10): #alerts incoming webhook.
        # Degrade, never die: a missing secret leaves the daemon on whatever
        # other alarm path it has, instead of `set -e` killing it.
        if [ -s ${config.sops.secrets.pigeon_slack_alarm_webhook.path} ]; then
          export PIGEON_SLACK_ALARM_WEBHOOK_URL="$(cat ${config.sops.secrets.pigeon_slack_alarm_webhook.path})"
        else
          echo "pigeon-daemon: ${config.sops.secrets.pigeon_slack_alarm_webhook.path} missing or empty; no Slack direct-fallback alarm" >&2
        fi
        # Must match goose-serve's GOOSE_SERVER__SECRET_KEY. Same sops secret,
        # but NOT auto-restarted on rotation -- see pigeon_goose_acp_token
        # above -- so rotating it means restarting both units by hand.
        #
        # Guarded rather than a bare `export X="$(cat ...)"`, which does NOT
        # abort under `set -e` (export returns 0 whatever the substitution did,
        # verified on bash 5.3). An empty token is the worst shape available:
        # pigeon's capability gate keys off PIGEON_GOOSE_ACP_URL alone, so it
        # would keep advertising `goose` as launchable while every ACP connect
        # got 401 -- and pigeon treats 401 as permanent, so it never retries.
        #
        # DEGRADE, do not die. An earlier draft exited 1 here, which was the
        # wrong trade twice over: pigeon is the router every session depends
        # on, and this is a GOOSE-only secret, so a missing goose token would
        # have taken down opencode routing too -- contradicting the
        # wants-not-requires choice made deliberately above. Dropping the URL
        # instead makes the daemon advertise `opencode` only, which is the
        # truthful answer, and leaves everything else working.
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
          # dx8p Stage 1: ARMS pigeon's auth. Until this line exists, checkAuth's
          # falsy-token branch keeps every route anonymous (back-compat). Once it
          # exists, EVERY route except GET /health requires a bearer.
          #
          # This is the ONLY line in the rollout that changes live behaviour. Every
          # client-side change (the door, opencode-launch, oc-*-attach, the drift
          # alert, the pigeon plugin, lgtm) already landed and is a no-op until now,
          # and each resolves the token at CALL TIME -- so no pool bounce and no
          # door restart are needed, which is what keeps ~20 live SSE legs intact.
          #
          # ROLLBACK: delete this line, `nixos-rebuild switch`, restart pigeon.
          # Anonymous service resumes immediately and every client's header
          # becomes a harmless no-op again.
          export PIGEON_DAEMON_AUTH_TOKEN="$(cat /run/secrets/pigeon_daemon_auth_token)"
        # front-door INFRA/CONTROL-PLANE EXEMPTION (Phase 7.8): pigeon is the
        # session-aware router the front door DEPENDS ON. Its own opencode
        # reads/fallbacks must hit the raw anchor (:4096), NOT the front door
        # (:4700) — routing the control plane through the data plane it feeds
        # is a circular dependency + a startup cycle. Do NOT repoint this to
        # FRONTDOOR_URL. Enforced by the test-pool-route-clients grep-guard.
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

  # Stack target to start/stop the pigeon daemon.
  # cloudflared dropped from this list 2026-09-13 along with the service itself
  # (see the note above the pigeon-daemon service); the daemon never used it.
  systemd.targets.pigeon = {
    description = "Pigeon stack (daemon)";
    wants = [ "pigeon-daemon.service" ];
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


  # LGTM v2 — context-aware AI PR review via OpenCode
  # Gated behind enableLgtm flag (default: false). Flip the let-binding
  # at the top of this file to activate. The service exists in the config
  # only when enabled, so flake evaluation is unaffected when disabled.
  systemd.services.lgtm-run = lib.mkIf enableLgtm {
    description = "LGTM PR review cycle";
    # Without this, TimeoutStartSec above only converts "hangs silently forever"
    # into "fails silently in the journal". The failure still has to reach a human.
    onFailure = [ "lgtm-run-failure.service" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" "opencode-serve-pool.target" ];
    # `openssh` is defense-in-depth: lgtm's `git fetch` passes
    # `--recurse-submodules=no` so submodule recursion never invokes
    # ssh, but if any other code path (or a future regression) tries
    # to ssh, this at least keeps the binary discoverable. Without it
    # git fails with `cannot run ssh: No such file or directory` and
    # surfacing that error is harder to debug than an auth failure.
    # Real-world trigger: food-truck/mono#2841, where a submodule
    # gitlink + missing ssh broke every cycle on 2026-04-23.
    path = [ pkgs.nodejs pkgs.git pkgs.gh pkgs.jq pkgs.curl pkgs.coreutils pkgs.bash pkgs.openssh ];
    serviceConfig = {
      Type = "oneshot";
      # Type=oneshot defaults to TimeoutStartSec=infinity, and a timer will not
      # start a unit that is still activating -- so ONE hang stops lgtm-run
      # permanently, with nothing logged and nothing alerting. (RuntimeMaxSec is
      # not an option: systemd.service(5) says it has no effect on Type=oneshot.)
      #
      # 1140s is ~2.4x the max over the FULL 12-day journal (481s, n=1679).
      # Not the 600s timer period: this cycle's cost is integer-valued in
      # DISPATCHES at ~190s each (40s context packet + up to
      # GATHER_TIMEOUT_MS=120s gather + ~30s launch) with no per-cycle cap, and
      # 3-dispatch cycles already run 348-482s. Bounding at the period would
      # kill legitimate bursts.
      #
      # Not 1200s either, and this is the non-obvious part: 1200 is EXACTLY two
      # timer periods, so a timeout would land on the same second as the next
      # fire. If the fire wins that race it resets Result to success, and the
      # onFailure unit below would report "FAILED (Result=success)". 1140 is
      # 1.9 periods, so the two never coincide.
      #
      # A hung cycle now costs 1-2 dropped fires instead of forever. Kills stay
      # cheap: dispatchFresh persists its marker and outcome per PR before
      # starting the next, so a mid-burst kill loses at most the one in flight
      # (the ~30s launch window in lgtm-4wq), not the burst.
      TimeoutStartSec = 1140;
      # NB: default KillMode=control-group is correct here. The old
      # KillMode=process was a run-mode artifact (lgtm-a3r removed run mode):
      # it kept systemd from SIGKILLing detached `opencode run` review children
      # when the oneshot ExecStart exited. Serve mode spawns no such children —
      # opencode-launch is pure HTTP to the serve pool and the sessions run in
      # opencode-serve-pool.target's own cgroup. (lgtm-j6k)
      #
      # But the control-group kill does NOT reach everything the cycle starts,
      # and the gap is exactly the one that turned one stall into a 3h outage
      # on 2026-10-16 (lgtm-jeyw). The bazel shim runs every bazel client in its
      # own `systemd-run --scope` under bazel.slice, OUTSIDE this cgroup. When a
      # timeout killed the cycle, its stuck bazel clients survived, kept their
      # server busy, and every later cycle queued behind them. Nothing the cycle
      # starts is MEANT to outlive it; the bazel clients are the processes that
      # do anyway. lgtm forwards SIGTERM to them itself (lgtm#181), and
      # ExecStopPost below is the backstop for when it could not.
      #
      # ExecStopPost: SIGTERM each bazel client process group that THIS run
      # recorded in lgtm's registry (<state>/bazel-pgids/<pgid>.json, written by
      # lgtm's src/bazelRun.ts), matched on this unit's INVOCATION_ID. TERM and
      # NOT KILL, deliberately: on SIGTERM the client tells its server to cancel
      # the command, while a SIGKILLed client leaves the server running the
      # abandoned command with nothing left to prove whose it was. A client
      # that survives the TERM stays a LIVE orphan, which lgtm's next call on
      # that output base can attribute and clean up (lgtm-jeyw.5). Never by
      # scope: the scope also holds the server, which review sessions and
      # humans share. A group is signalled only if its leader is alive and is
      # the very process recorded (start time), so a reused pgid is left alone.
      # It runs on every stop and is a no-op when the registry has nothing for
      # this run, which is the normal case. Its wait for survivors (<=10s) runs
      # inside the stop phase, i.e. out of the ~60s between TimeoutStartSec=1140
      # and the next fire that the comment above relies on; keep it short.
      ExecStopPost = "${pkgs.writeShellScript "lgtm-run-stop-post" ''
        set -u
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.jq ]}
        reg="''${LGTM_STATE_DIR:-$HOME/.local/state/lgtm}/bazel-pgids"
        [ -d "$reg" ] || exit 0
        if [ -z "''${INVOCATION_ID:-}" ]; then
          echo "lgtm-run stop-post: no INVOCATION_ID; leaving bazel client groups alone" >&2
          exit 0
        fi
        # /proc/<pid>/stat field 22 (start time). comm (field 2) can contain
        # spaces and parens, so count from the LAST ") ".
        starttime() {
          local s
          s="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1
          s="''${s##*) }"
          set -- $s
          [ -n "''${20:-}" ] || return 1
          echo "''${20}"
        }
        signalled=()
        for f in "$reg"/*.json; do
          [ -e "$f" ] || continue
          line="$(jq -r '[.pgid, .leaderPid, .leaderStartTime, .invocationId, .cwd] | map(tostring) | join("\t")' "$f" 2>/dev/null)" || continue
          IFS=$'\t' read -r pgid leader lstart inv cwd <<< "$line"
          [ "$inv" = "$INVOCATION_ID" ] || continue
          case "$pgid" in "" | *[!0-9]*) continue ;; esac
          if [ "$pgid" -le 1 ] || [ "$leader" != "$pgid" ]; then continue; fi
          if ! now="$(starttime "$pgid")"; then
            echo "lgtm-run stop-post: bazel group $pgid ($cwd): leader gone, leaving it alone" >&2
            continue
          fi
          if [ "$now" != "$lstart" ]; then
            echo "lgtm-run stop-post: bazel group $pgid ($cwd): leader start time changed (pgid reused), leaving it alone" >&2
            continue
          fi
          if kill -TERM -- "-$pgid" 2>/dev/null; then
            echo "lgtm-run stop-post: SIGTERMed bazel client group $pgid left running by this cycle ($cwd)" >&2
            signalled+=("$pgid")
          fi
        done
        [ "''${#signalled[@]}" -gt 0 ] || exit 0
        for _ in $(seq 1 50); do
          left=()
          for g in "''${signalled[@]}"; do kill -0 -- "-$g" 2>/dev/null && left+=("$g"); done
          [ "''${#left[@]}" -eq 0 ] && exit 0
          sleep 0.2
        done
        echo "lgtm-run stop-post: WARNING bazel client group(s) ''${left[*]} survived SIGTERM; left for lgtm to attribute as orphans (lgtm-jeyw.5)" >&2
        exit 0
      ''}";
      User = "dev";
      Group = "dev";
      WorkingDirectory = "/home/dev/projects/lgtm";
      Environment = [
        "HOME=/home/dev"
        # front-door cutover (Phase 7.1, corrected per fable M2 #5): lgtm-run's
        # children (opencode-launch et al.) treat $OPENCODE_URL as the raw-anchor
        # DEGRADE FALLBACK for serve_url, so it MUST stay :4096 — setting it to
        # the door poisons that fallback (a pigeon hiccup would degrade to :4700,
        # where MCP-connect is denied and attach hints point at the door). The
        # children reach the door via their own FRONTDOOR_URL default; we export
        # FRONTDOOR_URL/OPENCODE_ANCHOR_URL here explicitly for clarity. The lgtm
        # daemon's own session reads hit the anchor directly (a shared-db read;
        # this unit is gated off via enableLgtm=false, and the out-of-repo daemon
        # is repointed in the Phase 9 consumer audit).
        # frontdoor-exempt(C2): children read this as their raw-anchor degrade fallback; the door would poison it
        "OPENCODE_URL=http://127.0.0.1:4096"
        "FRONTDOOR_URL=http://127.0.0.1:4700"
        # frontdoor-exempt(C3): the door's own upstream; it cannot proxy through itself
        "OPENCODE_ANCHOR_URL=http://127.0.0.1:4096"
        "LGTM_PROJECTS_DIR=/home/dev/projects"
        # Which box this is, for lgtm's multi-box ownership (lgtm-5ksr; design
        # in lgtm docs/plans/2026-10-02-multi-box-ownership-design.md). Inert
        # until lgtm.yml carries an `ownership:` block; once it does, every
        # dispatching lgtm invocation without it throws, so this must be live
        # before that block merges.
        "LGTM_BOX=cloudbox"
        # lgtm's goose review backend runs the APPROVED goose (L6,
        # modules/goose-current.nix), not whatever `goose` PATH resolves to:
        # through PATH it finds the profile's wrapper, whose store path keys
        # lgtm's preflight cache and its per-turn gooseStorePath, and that path
        # does not change when goose-link moves the link. realpath of this one
        # does, so a cutover or rollback re-runs the preflight.
        "LGTM_GOOSE_BIN=/var/lib/goose/current/bin/goose"
        # NB: OPENCODE_DB / OPENCODE_DISABLE_CHANNEL_DB intentionally omitted
        # (lgtm-j6k). Those pinned the shared opencode.db for the run-era
        # detached `opencode run` children this service used to spawn. lgtm-a3r
        # removed run mode: the daemon (tsx src/index.ts) only reads sessions
        # over HTTP via OPENCODE_URL and opencode-launch is pure curl/jq — no
        # local opencode process inherits this env. The serve pool owns the DB
        # pin (see opencode-serve-pool env).
        # NB: no LGTM_AUTO_APPROVE_AUTHORS. It used to carry
        # "dependabot[bot],renovate[bot]" into the review prompt's Phase 4,
        # which appended `lgtm-gh pr merge --auto --squash` after an APPROVE
        # for a listed author. lgtm#110 deleted Phase 4 and the config field
        # behind it: the REVIEW lane can no longer merge anything, for anyone,
        # and `loadConfig()` produces no `autoApproveAuthors` property at all
        # (pinned by lgtm's tests/config.test.ts). Setting it here did nothing
        # but suggest a grant that no longer exists.
        #
        # Assist is the one lane that still merges, and it does NOT read this:
        # its authority comes from ASSIST_REPO_ALLOWLIST in lgtm's
        # src/discover.ts (blueapron/culinary-operations-server and
        # blueapron/internal-frontends). Re-adding this variable would not
        # widen that, and removing it does not narrow it.
      ];
      ExecStart = "${pkgs.writeShellScript "lgtm-run" ''
        set -euo pipefail
        export PATH="/home/dev/.nix-profile/bin:/home/dev/.local/bin:$PATH"
        export GH_TOKEN="$(cat /run/secrets/github_api_token)"
        # Atlassian credentials for buildContextPacket's Jira/Confluence fetch
        # (lgtm-wa9). The pure-TS path early-exits when ATLASSIAN_API_TOKEN is
        # absent, so the daemon still runs degraded; these exports are what
        # turn the feature on. Mirrors opencode-serve.service's pattern above.
        # Secrets are already declared in sops.secrets; this just plumbs them in.
        if [ -r /run/secrets/atlassian_api_token ]; then
          export ATLASSIAN_API_TOKEN="$(cat /run/secrets/atlassian_api_token)"
        fi
        if [ -r /run/secrets/atlassian_site ]; then
          export ATLASSIAN_SITE="$(cat /run/secrets/atlassian_site)"
        fi
        if [ -r /run/secrets/atlassian_email ]; then
          export ATLASSIAN_EMAIL="$(cat /run/secrets/atlassian_email)"
        fi
        if [ -r /run/secrets/atlassian_cloud_id ]; then
          export ATLASSIAN_CLOUD_ID="$(cat /run/secrets/atlassian_cloud_id)"
        fi
        if [ ! -d /home/dev/projects/lgtm/node_modules ]; then
          cd /home/dev/projects/lgtm
          ${pkgs.nodejs}/bin/npm install
        fi
        exec ${pkgs.nodejs}/bin/node \
          /home/dev/projects/lgtm/node_modules/tsx/dist/cli.mjs \
          /home/dev/projects/lgtm/src/index.ts
      ''}";
    };
  };

  systemd.timers.lgtm-run = lib.mkIf enableLgtm {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/10";
      Persistent = true;
    };
  };

  # Author-side PR shepherd (lgtm-afm). Watches MY open PRs. Review threads
  # waiting, red CI, merge conflicts and a moved base wake the session that
  # wrote the PR (LGTM_ENABLE_AGENT_ROUTING below); ready-to-merge, gone quiet,
  # and anything it cannot route to a session go to the human as one chat
  # line. It replaces the agent-side watchdog that workstation#398
  # disabled, where the authoring agent woke ITSELF on a backoff schedule all
  # night — a cold LLM turn per check, almost always to learn nothing had
  # changed. Doing the same watching in a program costs nothing, so the model
  # is only involved when there is something to say.
  #
  # Deliberately a SEPARATE unit from legacy lgtm-run (retired 2026-12-05) rather
  # than another phase inside it: a bug in the author-side lane must not stop
  # work PRs being reviewed. Its code is eng-agent-platform's shepherd/
  # (shepherdDir above); it shares only the state directory
  # (~/.local/state/lgtm) and lgtm.yml with legacy lgtm-run.
  #
  # Merges nothing. Each kind of session wake has its own switch in
  # Environment below. Agent routing off sends those signals to the human
  # instead; rollout or merge notice off turns that feature off outright. See
  # lgtm's docs/plans/2026-08-21-author-side-shepherd-design.md and
  # eng-agent-platform shepherd/README.md.
  systemd.services.lgtm-shepherd = lib.mkIf enableLgtmShepherd {
    description = "LGTM author-side PR shepherd sweep";
    onFailure = [ "lgtm-shepherd-failure.service" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    # A switch that lands mid-sweep must not stop it and start it again: a
    # sweep killed after sending a wake but before saving the state recording
    # it can send that wake twice, and the restart is an off-slot sweep that
    # can hit lgtm-run's search window (see the timer). With this, a running
    # sweep finishes on the old code and the next tick runs the new one. So a
    # flipped switch below takes effect at the next tick; to stop a running
    # sweep at once, `systemctl stop lgtm-shepherd` as well.
    restartIfChanged = false;
    # kubectl/kubelogin/azure-cli/python3 are for the rollout watcher (below).
    # They are ALSO on ~/.nix-profile/bin, which the ExecStart wrapper prepends
    # -- so in practice the profile copies win. These are a declarative
    # backstop: the profile is imperative state that a fresh machine, a failed
    # home-manager switch, or a GC could leave without them, and the failure
    # would otherwise be a feature that silently never wakes anyone.
    path = [
      pkgs.nodejs pkgs.git pkgs.gh pkgs.jq pkgs.curl pkgs.coreutils pkgs.bash
      pkgs.kubectl pkgs.kubelogin pkgs.azure-cli pkgs.python3
    ];
    serviceConfig = {
      Type = "oneshot";
      # See lgtm-run above for why Type=oneshot needs this at all. The shepherd
      # is the worse case to leave unbounded: a hang stops rollout watching,
      # merge notices AND every author wake simultaneously.
      #
      # 1500s, anchored on the max over the FULL 12-day journal: 690s
      # (2026-08-31 16:20, n=1175, median 35s / p90 127s / p99 219s). An earlier
      # 24h sample showed max 332s and would have justified 900s; that sample
      # was too short and missed all three >480s runs, which fell on one day.
      #
      # The anchor is NOT MAX_ROLLOUT_SWEEP_MS (480s), and NOT the open-PR loop.
      # The 690s run spent ~11 minutes before its first PR log line, consuming
      # 20.7s CPU while reading 8.4 GB from disk with 1 MB of network traffic:
      # that is the SYNCHRONOUS sqlite attribution scan (prAttribution.ts doing
      # an unindexed scan of opencode.db), disk-bound, not GitHub. The network
      # figure is what rules GitHub out -- 42 gh calls do not move 1 MB.
      #
      # Per-call timeouts cannot help here at all: synchronous work is not
      # interruptible by a timeout or an AbortSignal. Only this bound covers it.
      #
      # 1500s is ~2.2x that 690s. Headroom is deliberately generous because the
      # scan cost scales with opencode.db (8.85 GB and growing) and with page
      # cache coldness, so the tail moves on its own without any code change. A
      # kill lands BEFORE any PR work, wasting the whole sweep, so a too-tight
      # bound here is worse than a slow sweep. Track the scan itself in the
      # follow-up bead rather than by tightening this.
      TimeoutStartSec = 1500;
      User = "dev";
      Group = "dev";
      WorkingDirectory = shepherdDir;
      Environment = [
        "HOME=/home/dev"
        "LGTM_PROJECTS_DIR=/home/dev/projects"
        # The shepherd package's own config. Explicit, although it is also the
        # loader's default (lgtm.yml in the cwd).
        "LGTM_CONFIG=${shepherdConfig}"
        # Which box this is, for lgtm's multi-box ownership (lgtm-5ksr; design
        # in lgtm docs/plans/2026-10-02-multi-box-ownership-design.md). Inert
        # until lgtm.yml carries an `ownership:` block; once it does, every
        # dispatching lgtm invocation without it throws, so this must be live
        # before that block merges.
        "LGTM_BOX=cloudbox"
        # The kill switch. Flipping this (or enableLgtmShepherd) off is the
        # whole rollback story: nothing else reads shepherd state.
        "LGTM_ENABLE_SHEPHERD=1"
        # Wakes the session that WROTE a PR, instead of texting the human to go
        # chase that session, for four signals: review threads waiting on a
        # reply (needs_reply), red CI (ci_red), merge conflicts (conflicted) and
        # a moved base (base_merged). landable and idle still go to the chat.
        #
        # Its own switch, separate from the one above, because the failure modes
        # differ in kind: the shepherd going wrong costs a noisy chat post, this
        # going wrong costs tokens. Turning it off leaves the shepherd running
        # and those four signals fall back to the human, which is simply
        # the behaviour of the previous release.
        #
        # Bounded by design (shepherd/src/agentRouting.ts; read the numbers there,
        # they move): per PR, 12 wakes per signal and 18 in total for its
        # lifetime, with a few slots earned back by wakes that shrink the
        # conversation and a hard ceiling of 23; 2 per sweep; one per session
        # per sweep; 10 minutes between wakes for one PR; never while lgtm is
        # mid-review, never a session that is busy or whose worktree is gone,
        # and a rebase never on a branch with commits by another GitHub login.
        "LGTM_ENABLE_AGENT_ROUTING=1"
        # Post-merge rollout watching: after a merge, ask Kubernetes what the
        # merge actually did, and wake an agent once with a self-contained
        # payload.
        #
        # Replaces the check-run "settled" signal, which inferred from CI and
        # was wrong 58% of the time -- on one PR it reported work still in
        # flight while the code was deployed and healthy in both UAT and PROD.
        #
        # Its own switch, and the whole rollback story: unset this and the
        # state files it wrote are inert. Note the shepherd's own kill switch
        # above does NOT need touching to disable just this.
        #
        # Unsetting it keeps merge notices working: with rollout off, the
        # shepherd writes the notice's pending markers itself (lgtm-5ksr.3.1;
        # devbox runs this way). See the comment on the notice loop in
        # shepherd/src/shepherdRun.ts.
        "LGTM_ENABLE_ROLLOUT=1"
        # Tell the AUTHORING session that its PR merged, for every repo in
        # scope -- not only the ones with a rollout to watch.
        #
        # The rollout watcher above only speaks when Kubernetes has something
        # to say. Merges that deploy nothing end silently at classification
        # time, so the agent that wrote the PR is never told it landed and
        # sits idle waiting for news that is not coming. Observed live.
        #
        # Default-on per repo, config-to-override: a repo absent from
        # rollout.yml is not classified at all (no API call, no alarm) and
        # simply gets the notice. So this covers all nine repos in lgtm.yml,
        # while LGTM_ROLLOUT_CONFIG still names only the watched one.
        #
        # Its own switch, like the rollout above: unset it and the `notice`
        # markers already written to state files are inert, because nothing
        # else reads them.
        #
        # The two switches are independent. With rollout on, the markers come
        # from the rollout sweep; with it off, lgtm writes them itself. One
        # catch: rollout ON but broken (config fails to load, sweep throws)
        # writes no markers, so a notice is missed rather than a merge wrongly
        # marked unwatched.
        "LGTM_ENABLE_MERGE_NOTICE=1"
        # The watched targets: cluster contexts, namespaces and deployment
        # names. Deliberately a path to a file OUTSIDE this repository, which
        # is public -- that list is exactly the topology the Confluence-fetched
        # INTERNAL.md exists to keep out of source control.
        #
        # Provisioned by hand on cloudbox, alongside the reviewer tokens in the
        # same directory, and survives the nightly reset for the same reason
        # they do: the reset clears sessions and editors, not ~/.config.
        # An absent file disables the feature and logs loudly rather than
        # silently watching nothing.
        "LGTM_ROLLOUT_CONFIG=/home/dev/.config/lgtm/rollout.yml"
        # The watcher script, deployed by users/dev/opencode-skills.nix. Stated
        # explicitly so a change to the built-in default (shepherd/src/rollout.ts
        # ROLLOUT_SCRIPT) cannot silently move it. The path is also quoted into
        # wake payloads, so a stale value would both fail the sweep (exit 2 ->
        # BLIND) and tell agents to run a dead path.
        "LGTM_ROLLOUT_SCRIPT=/home/dev/.agents/skills/monitoring-deployments/monitor-rollout.py"
        # kubectl resolves this from HOME by default; stated explicitly so the
        # dependency is visible. The file itself is IMPERATIVE state, created
        # by `az aks get-credentials`, and is not managed by nix -- if it is
        # missing the watcher exits 2 on every merge, which surfaces as one
        # BLIND alarm rather than silence.
        "KUBECONFIG=/home/dev/.kube/config"
        # The rollout drift guard's watchdog (lgtm-jbcr): page if
        # lgtm-rollout-validate (daily, below) has not completed a run in this
        # many hours. 50 = two missed days plus slack, so one late fire or a
        # reboot over the 10:17 slot does not page. Unset to turn it off.
        "LGTM_ROLLOUT_VALIDATE_MAX_AGE_HOURS=50"
      ];
      ExecStart = "${pkgs.writeShellScript "lgtm-shepherd" ''
        set -euo pipefail
        export PATH="/home/dev/.nix-profile/bin:/home/dev/.local/bin:$PATH"
        # `gh pr list --author @me` resolves @me from this token, so the PRs
        # swept are exactly the ones this identity authored.
        export GH_TOKEN="$(cat /run/secrets/github_api_token)"
        ${shepherdPreflight}
        if [ ! -f ${shepherdConfig} ]; then
          echo "lgtm.yml missing at ${shepherdConfig}; see hosts/cloudbox/configuration.nix (shepherdConfig)" >&2
          exit 1
        fi
        exec ${pkgs.nodejs}/bin/node \
          ${shepherdDir}/node_modules/tsx/dist/cli.mjs \
          ${shepherdDir}/src/shepherdMain.ts
      ''}";
    };
  };

  # Every 4-6 minutes (:04, :08, :14, :18, ...), around the clock. Evaluation
  # is free and must keep running overnight so a state change is observed when
  # it happens. There is no quiet window: lgtm removed its 21:00-09:00
  # America/New_York delivery gate (shepherd/src/shepherdRun.ts), so quiet hours are
  # the phone's job.
  #
  # Persistent=false on purpose, unlike lgtm-run: a sweep missed while the host
  # was down is worthless, because the next tick re-derives everything from
  # live GitHub state. Replaying it would only risk a catch-up burst.
  #
  # WHY 4-6 MINUTES, NOT 10 (lgtm-0q1b.48). Prompt caches expire 5 minutes
  # after a session's last call. A merge notice reaches its session one sweep
  # (plus ~100s of sweep) after the merge, and at a 10-minute period that often
  # put it past the cache, so the session re-read its whole context at full
  # price. The fleet audit (eng-agent-platform docs/research/2026-11-29-timer-
  # cache-alignment) measured 30 of 31 shepherd wakes landing 5-10 minutes idle
  # as cold. Replaying 14 days of merge notices against this schedule moves 7
  # of 82 under the 5-minute line, and the mean wait for every signal halves
  # (about 5 minutes to about 2.6). Agent wakes for review threads, red CI and
  # conflicts do NOT get warmer from this: lgtm holds them until the session
  # has been idle MIN_WAKE_IDLE_MS (5 min), so they land past the cache at any
  # cadence. That rule is a separate decision (lgtm-0q1b.49).
  #
  # Rules lgtm used to count in sweeps (red-CI confirmation, judging a wake's
  # outcome, the per-PR rollout tooling alarm) are timed since lgtm-0q1b.48,
  # so twice the sweeps do not make them fire sooner. Per-sweep caps (2 agent
  # wakes, 5 human lines) are burst limits and stay per sweep, so their hourly
  # ceilings double; the per-PR spacing (10 min), busy override (15 min),
  # re-wake (30 min) and wake budgets are time or wake counts.
  #
  # GitHub cost, measured on the live token 2026-11-29: a sweep spends ~36
  # core REST requests, ~24 GraphQL points and 6 searches, so 12 sweeps an
  # hour are ~430 core and ~290 GraphQL of the 5,000/h each (the shared token
  # was at ~3,100 core that hour). Sweeps since 2026-11-21: p50 79s, p99 181s,
  # max 222s. Type=oneshot means a sweep longer than the gap (the 480s rollout
  # budget, or a slow attribution scan -- 1352s on 2026-11-19) makes systemd
  # skip the next tick; it never overlaps.
  #
  # FIXED SLOTS, NO JITTER, CLEAR OF LEGACY lgtm-run'S SEARCHES (lgtm-0re;
  # lgtm-run retired 2026-12-05, slot offset retained).
  #
  # lgtm-run fires at :00/:10 as the SAME GitHub user and issues 8 `gh search`
  # calls per cycle: 6 a few seconds in, then 2 ("Tier 1") at 1:30-3:00 into
  # the cycle in 92% of cycles over 14 days (6% later, 2% after 3:30). The
  # shepherd issues 6 (3 owners x 2 discovery legs) in its first ~10 seconds.
  # Measured on the live timer 2026-09-15, a shepherd 45 seconds BEHIND
  # lgtm-run got HTTP 403 secondary rate limit on 5 of 6 discovery legs,
  # silently -- discovery fails soft per leg, so the sweep reports `errors 0`.
  # A manual run four minutes clear had all six legs succeed. :04 runs after
  # lgtm-run's Tier 1 batch in ~98% of cycles (:03 would have landed within a
  # minute of it about half the time); :08 runs two minutes AHEAD of the next
  # lgtm-run. (devbox's shepherd at *:7/10 was retired in
  # eng-agent-platform-0q1b.73/.43; cloudbox now sweeps all repos alone.) Fallback
  # if 403s show up (journalctl -u lgtm-shepherd | grep 'secondary rate limit',
  # grouped by minute within the cycle): :04/:07.
  #
  # RandomizedDelaySec is gone and AccuracySec pinned, because jitter was the
  # cache leak's other half: the default 1-minute accuracy plus 60s of jitter
  # stretched a 10-minute gap to as much as 12. Do not reintroduce jitter.
  systemd.timers.lgtm-shepherd = lib.mkIf enableLgtmShepherd {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = [ "*:04/10" "*:08/10" ];
      Persistent = false;
      AccuracySec = "1s";
    };
  };

  # Rollout config drift guard (lgtm-jbcr; follow-up B of lgtm-3woq). The
  # shepherd's rollout watcher classifies a mono merge using
  # ~/.config/lgtm/rollout.yml, whose per-service triggers are HAND-COPIED from
  # each pipeline's trigger.paths.include. Mono keeps adding includes, the copy
  # goes stale, and the symptom is merge notices wrongly saying "unwatched" (or,
  # worse, a deploy nobody watches) weeks later. lgtm's
  # `--validate-rollout-config` detects that drift; this runs it once a day
  # against a freshly fetched origin/main.
  #
  # The shepherd owns the logic (eng-agent-platform
  # shepherd/src/rolloutValidateMain.ts), including the page. It
  # pages Jonathan on drift, a missing rollout.yml, a failed fetch, or a
  # validator crash, and exits 0 once the page is delivered. Exit 1 means the
  # page could NOT be delivered (or it crashed), which is what OnFailure= below
  # is for. The page carries mono dirs and counts ONLY: the config's cluster,
  # namespace and deployment values never leave the host (the full report is
  # 0600 under ~/.local/state/lgtm/rollout-validate/last.json).
  #
  # A timer that stops firing is silent by nature, so every run writes
  # last-run.json and lgtm-shepherd (every 4-6 min) pages if it goes stale; see
  # LGTM_ROLLOUT_VALIDATE_MAX_AGE_HOURS below.
  #
  # Gated on enableLgtmShepherd, not enableLgtm: it guards the shepherd's config.
  systemd.services.lgtm-rollout-validate = lib.mkIf enableLgtmShepherd {
    description = "LGTM rollout config drift guard (rollout.yml vs mono origin/main)";
    onFailure = [ "lgtm-rollout-validate-failure.service" ];
    # As lgtm-shepherd: a switch never kills a running check.
    restartIfChanged = false;
    wants = [ "network-online.target" ];
    # pigeon: a Persistent=true catch-up fires early in boot, and its page goes
    # through pigeon's /alert.
    after = [ "network-online.target" "pigeon-daemon.service" ];
    path = [ pkgs.nodejs pkgs.git pkgs.gh pkgs.coreutils pkgs.bash pkgs.openssh ];
    serviceConfig = {
      Type = "oneshot";
      # A clean run is seconds (git show of ~50 pipeline files) plus the fetch,
      # which lgtm bounds at 600s itself. This bound only covers a wedge outside
      # that, and must leave room for it.
      TimeoutStartSec = 900;
      User = "dev";
      Group = "dev";
      WorkingDirectory = shepherdDir;
      # Below the shepherd, which this must never slow down.
      Nice = 10;
      Environment = [
        "HOME=/home/dev"
        # The SAME file lgtm-shepherd loads; validating any other copy would
        # answer a question nobody asked.
        "LGTM_ROLLOUT_CONFIG=/home/dev/.config/lgtm/rollout.yml"
      ];
      ExecStart = "${pkgs.writeShellScript "lgtm-rollout-validate" ''
        set -euo pipefail
        export PATH="/home/dev/.nix-profile/bin:/home/dev/.local/bin:$PATH"
        # mono's origin is https; git's credential helper is `gh auth
        # git-credential`, which reads this.
        export GH_TOKEN="$(cat /run/secrets/github_api_token)"
        ${shepherdPreflight}
        # The three pipeline-file spellings mono uses; build.yaml covers the
        # build->release chains (see rollout.yml's header and lgtm-3woq).
        exec ${pkgs.nodejs}/bin/node \
          ${shepherdDir}/node_modules/tsx/dist/cli.mjs \
          ${shepherdDir}/src/rolloutValidateMain.ts \
          /home/dev/projects/mono --ref origin/main \
          --pipeline-file .azure/deploy.yml \
          --pipeline-file .azure/deploy.yaml \
          --pipeline-file .azure/build.yaml
      ''}";
    };
  };

  # Daily at 10:17 America/New_York (the host's zone): inside working hours so
  # a page lands when someone can act, and off lgtm-run's :x0 and the
  # shepherd's :x4/:x8 minutes. Persistent=true: unlike a shepherd sweep, a missed
  # day is worth catching up -- the drift it would have found is still there.
  systemd.timers.lgtm-rollout-validate = lib.mkIf enableLgtmShepherd {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 10:17:00";
      Persistent = true;
    };
  };

  # ---------------------------------------------------------------------------
  # Failure alerts for the two lgtm timers (lgtm-4im / F9).
  #
  # These exist because TimeoutStartSec on its own is only half a fix. Before it,
  # a hung sweep stopped the unit forever and said nothing. With a bound but no
  # alert, it fails every 10 minutes and still says nothing to a human -- the
  # 2026-07-24 frontdoor incident in exactly this shape (detection worked for 70
  # minutes; nobody was told) is why driftAlert exists at all.
  #
  # The signature includes Result so a hang episode (timeout) and a crash episode
  # (exit-code) are distinct, and so backoff restarts when the character changes
  # rather than suppressing a new problem under an old episode's TTL.
  # ---------------------------------------------------------------------------
  systemd.services.lgtm-run-failure = lib.mkIf enableLgtm {
    description = "Alert that the LGTM review cycle failed";
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      StateDirectory = "lgtm-failure";
      # The alerter must not become the thing that hangs. `systemctl show` can
      # block on a wedged dbus, and this unit is what a silent failure depends
      # on to become visible at all.
      TimeoutStartSec = 60;
      ExecStart = "${pkgs.writeShellScript "lgtm-run-failure" ''
        set -u
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq pkgs.systemd ]}
        # ONE systemctl call, so Result and InvocationID describe the same run.
        # If the next timer fire was queued while the unit was stopping, it
        # starts the moment the unit goes failed, with a NEW InvocationID; read
        # separately, the alert could name the new run's PR as the one that died.
        SHOW="$(systemctl show lgtm-run -p ActiveState -p Result -p InvocationID 2>/dev/null || true)"
        STATE=""; RESULT=""; INV=""
        while IFS='=' read -r k v; do
          case "$k" in
            ActiveState) STATE="$v" ;;
            Result) RESULT="$v" ;;
            InvocationID) INV="$v" ;;
          esac
        done <<< "$SHOW"
        [ -n "$RESULT" ] || RESULT=unknown
        NEXT="This alert found no breadcrumb for the run. If lgtm left one, its next
cycle alerts naming the PR or cycle phase and, if it names a PR, defers it."
        # Which PR was in flight when the run died: lgtm's breadcrumb
        # (<state>/inflight/<runId>.json, lgtm-jeyw.1), matched on the failed
        # run's InvocationID. It must be read BEFORE the next cycle, which
        # claims and deletes a dead run's crumb when it records the strike.
        if [ -z "$STATE" ]; then
          INFLIGHT="unknown: systemctl show lgtm-run failed"
        elif [ "$STATE" != failed ]; then
          INFLIGHT="unknown: lgtm-run is already '$STATE' again, so its InvocationID is no longer the failed run's"
        elif [ -z "$INV" ]; then
          INFLIGHT="unknown: lgtm-run's InvocationID was unreadable"
        else
          # Since lgtm-jeyw.7 a run keeps a crumb for the whole cycle, so a
          # missing one means it died before arming it, or crashed and removed
          # it on the way out.
          if [ "$RESULT" = exit-code ]; then
            INFLIGHT="no in-flight breadcrumb for this run (it crashed, and lgtm removes its crumb on the way out -- the journal has the error)"
          else
            INFLIGHT="no in-flight breadcrumb for this run (killed before lgtm armed one, outside per-PR work on an lgtm older than lgtm-jeyw.7, or after lgtm dropped one it could not rewrite, e.g. a full disk)"
          fi
          for f in /home/dev/.local/state/lgtm/inflight/*.json; do
            [ -e "$f" ] || continue
            if [ "$(jq -r '.invocationId // empty' "$f" 2>/dev/null)" = "$INV" ]; then
              # repo is null while no PR is in flight (a cycle-phase crumb).
              INFLIGHT="$(jq -r 'if .repo == null
                then "no PR: cycle phase \(.cyclePhase // .phase)\(if .cycleDetail then " (\(.cycleDetail))" else "" end) since \(.cyclePhaseSince // .phaseSince // .since)"
                else "\(.repo)#\(.number), phase \(.phase) since \(.phaseSince // .since) (lane \(.lane), head \(.head // "unknown")\(if .cyclePhase then ", cycle phase \(.cyclePhase)" else "" end))"
                end' "$f" 2>/dev/null || echo "unreadable breadcrumb $f")"
              # From the string already read: a second read races the next
              # cycle claiming the crumb.
              case "$INFLIGHT" in
                "no PR:"*)
                  NEXT="No PR was in flight, so lgtm defers or quarantines nothing: it alerts
naming the cycle phase, and escalates if the same phase dies again." ;;
                "unreadable breadcrumb"*) ;;
                *)
                  NEXT="lgtm acts on the PR named above itself: next cycle it runs it last, and a
second death at the same head and phase quarantines it for 6 cycles; the
quarantine alert says how to clear it." ;;
              esac
              break
            fi
          done
        fi
        ${driftAlert} /var/lib/lgtm-failure/alert-run "lgtm-run:''$RESULT" \
          "LGTM review cycle FAILED (Result=''$RESULT).
In flight when it died: ''$INFLIGHT

While it is failing, no PR is being reviewed.

Result=timeout means the cycle hit TimeoutStartSec=1140 -- a STALL or a
legitimate dispatch burst (~190s each; observed max is 4 per cycle). Do not
assume a burst: on 2026-10-16 a stalled bazel server hung 8 consecutive cycles
(lgtm-jeyw), and a PR stuck in phase context or owners is that shape. A burst
looks like phase gather/dispatch after several dispatches in the journal.
Result=exit-code means it crashed; the journal has the error.

''$NEXT
If lgtm's OWN bazel timeout fired
before the kill, it saved the server's thread dump under
~/.local/state/lgtm/bazel-dumps/ (lgtm#182); otherwise any dump is still in
the output base's server/jvm.out, until that server restarts.

Check:
  systemctl status lgtm-run.service --no-pager
  journalctl -u lgtm-run.service -n 80 --no-pager

After a timeout kill, also look for a PR left with a dispatched marker but no
outcome file in ~/.lgtm -- that is the double-dispatch window (bead lgtm-4wq)." \
          900 14400
      ''}";
    };
  };

  systemd.services.lgtm-shepherd-failure = lib.mkIf enableLgtmShepherd {
    description = "Alert that the LGTM shepherd sweep failed";
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      StateDirectory = "lgtm-failure";
      # See lgtm-run-failure above: the alerter itself needs a bound.
      TimeoutStartSec = 60;
      ExecStart = "${pkgs.writeShellScript "lgtm-shepherd-failure" ''
        set -u
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq pkgs.systemd ]}
        RESULT="$(systemctl show lgtm-shepherd -p Result --value 2>/dev/null || echo unknown)"
        ${driftAlert} /var/lib/lgtm-failure/alert-shepherd "lgtm-shepherd:''$RESULT" \
          "LGTM shepherd sweep FAILED (Result=''$RESULT).

While it is failing, NOBODY is woken about their own PRs: no author wakes,
no rollout watching, and no merge notices. This fails quietly by nature -- the
symptom is an author who is simply never told, so it will not self-report.

Result=timeout means the sweep hit TimeoutStartSec=1500. The most likely cause is
the synchronous sqlite attribution scan, not GitHub: the worst run on record
(690s) spent 11 minutes before its first PR line, reading 8.4 GB from disk while
moving only 1 MB over the network. Result=exit-code means it crashed.

Check, in this order:
  systemctl show lgtm-shepherd -p Result --value
  journalctl -u lgtm-shepherd -n 80 --no-pager
  # 'read from disk' on the Consumed line is the cheapest tell for the scan:
  journalctl -u lgtm-shepherd --no-pager | grep 'read from disk' | tail -5
  # a day with fewer than 288 runs means fires were swallowed by a long run:
  journalctl -u lgtm-shepherd --no-pager -o short-iso | grep -c Starting" \
          900 14400
      ''}";
    };
  };

  systemd.services.lgtm-rollout-validate-failure = lib.mkIf enableLgtmShepherd {
    description = "Alert that the LGTM rollout config drift guard failed";
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      StateDirectory = "lgtm-failure";
      # See lgtm-run-failure above: the alerter itself needs a bound.
      TimeoutStartSec = 60;
      ExecStart = "${pkgs.writeShellScript "lgtm-rollout-validate-failure" ''
        set -u
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq pkgs.systemd ]}
        RESULT="$(systemctl show lgtm-rollout-validate -p Result --value 2>/dev/null || echo unknown)"
        # Daily unit: a flat once-a-day nag is the right rate, so no backoff.
        ${driftAlert} /var/lib/lgtm-failure/alert-rollout-validate "lgtm-rollout-validate:''$RESULT:$(date +%F)" \
          "LGTM rollout config drift guard FAILED (Result=''$RESULT).

Today nobody checked whether ~/.config/lgtm/rollout.yml still matches mono's
pipeline triggers. lgtm pages drift, a missing config and a failed fetch
itself and exits 0 once delivered, so reaching this alert means it crashed,
timed out, or could not deliver its own page (pigeon down?).

Check:
  journalctl -u lgtm-rollout-validate -n 60 --no-pager
  cat ~/.local/state/lgtm/rollout-validate/last-run.json" \
          0
      ''}";
    };
  };

  # mn9r M5: K-serve pool. Templated unit (instance %i = port) so one restart of
  # opencode-serve-pool.target fans out to all K serves. serve-0 binds 4096, the
  # permanent anchor: clients create new sessions on it and fall back to it, while
  # M7 routes session-targeted traffic to the owning serve via pigeon /route
  # (opencode-launch/-send, reset-workspace, opencode-llm-audit, my-podcasts, the
  # chat /launch path). The hand-typed `opencode attach` TUI still resolves
  # :4096 directly (tracked in 7zr7); lgtm run-mode is disabled. Setting
  # OPENCODE_ROUTING_DB (in Environment below) activates the dormant M4 serve-side
  # session-lease path.
  systemd.services."opencode-serve@" = {
    description = "OpenCode headless serve (pool instance, port %i)";
    after = [ "network.target" "sops-nix.service" "aigateway.service" "pigeon-daemon.service" ];
    # DM5-2: a serve fails closed until pigeon has seeded the routing schema
    # (pigeon creates it when it inits the router). Order after pigeon and lean
    # on Restart=always so a too-early serve just retries until the schema is up.
    wants = [ "aigateway.service" "pigeon-daemon.service" ];
    # DM5-7: do NOT bounce the pool on routine home/system rebuilds (that would
    # kill all K serves and their live sessions). Restarts happen only via the
    # explicit opencode-serve-pool.target fan-out (M5.8 hooks / M6 cutover).
    restartIfChanged = false;
    # M5.8/M6 fan-out: a systemd target's Wants= does NOT propagate restart to
    # its units, so `systemctl restart opencode-serve-pool.target` alone is a
    # no-op on the serves. PartOf makes the target propagate stop/restart down
    # to every instance, so ONE target restart bounces all K serves (and a
    # target stop drains the pool). Start is still via the target's Wants=.
    partOf = [ "opencode-serve-pool.target" ];
    # NOTE: NixOS treats each `path` entry as a package directory and
    # auto-appends `/bin` and `/sbin` when composing PATH. So pass
    # `/home/dev/.local` (NOT `/home/dev/.local/bin`) — it expands to
    # `/home/dev/.local/bin` and `/home/dev/.local/sbin`. Appended LAST
    # so nix-managed binaries always win on name collisions.
    #
    # `~/.local/bin` is KEPT (not the temporary lgtm-gh stub workaround it was
    # originally added for in aafe051 — lgtm-gh's launcher now ships
    # nix-managed to ~/.nix-profile/bin, already on this PATH via the
    # /home/dev/.nix-profile entry). It stays because several user-bin tools are deployed there *only*
     # (via home.file, never into the nix profile) and headless sessions running
     # inside this serve legitimately invoke them — notably `oc-search`,
     # `lgtm-sessions`, and `ba`. (Swarm messaging no longer uses CLIs: it goes
     # through the swarm_send/swarm_read/swarm_list plugin tools.) Removing it
     # would silently ENOENT those from dispatched/launched
    # sessions; keeping it just mirrors the interactive-shell PATH and is
    # collision-safe (appended last). See workstation-4hm for the rationale.
    #
    # `/run/wrappers` MUST come before `config.system.path`. NixOS ships the
    # plain binary in the package (so, in system-path) and the setuid shim in
    # /run/wrappers/bin, for all 12 wrappers: fusermount{,3}, mount, newgidmap,
    # newgrp, newuidmap, sg, su, sudo, sudoedit, umount, unix_chkpwd. With
    # system-path first, the non-setuid copy wins and `sudo` fails with
    #   sudo: .../system-path/bin/sudo must be owned by uid 0 and have the
    #   setuid bit set
    # which reads like a broken wrapper install or a tampered host rather than
    # a PATH-order bug. Interactive shells are unaffected (a login PATH puts
    # /run/wrappers/bin first), so this only ever bit commands issued from an
    # opencode bash tool call. Matches the order documented in
    # users/dev/home.devbox.nix.
    path = [ "/run/wrappers" config.system.path "/home/dev/.nix-profile" "/home/dev/.local" ];
    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = "dev";
      WorkingDirectory = "/home/dev";
      Environment = [
        "HOME=/home/dev"
        # Vertex AI: Gemini 3.x preview models (incl. gemini-3.1-pro-preview used
        # by subagents on cloudbox) are only deployed to the "global" location.
        # Without this, the @ai-sdk/google-vertex provider defaults to a regional
        # endpoint (us-central1) which 404s. Mirrors the bash export in
        # users/dev/home.base.nix:1358 — that one only covers interactive shells,
        # systemd services need it set explicitly. See error:
        #   "Publisher Model projects/<proj>/locations/us-central1/publishers/
        #    google/models/gemini-3.1-pro-preview was not found ..."
        "GOOGLE_CLOUD_LOCATION=global"
        # Raise opencode's default output-token cap from 32k to 64k to match
        # Anthropic's recommendation for high-effort Opus runs. Mirrors
        # the home.sessionVariables entry in users/dev/home.base.nix — that one
        # only covers interactive shells, opencode-serve needs it set
        # explicitly. See full rationale there.
        "OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX=65536"
        # Tell auth plugins there is no local browser. opencode-gemini-auth
        # (installed, v1.3.11) picks its OAuth flow from
        #   !!(SSH_CONNECTION || SSH_CLIENT || SSH_TTY || OPENCODE_HEADLESS)
        # in src/plugin/oauth-authorize.ts:64-69. A systemd unit inherits none
        # of the SSH_* vars, so without this the serve believes it is on a
        # desktop, takes the `method: "auto"` branch, and binds
        # http://localhost:8085/oauth2callback (src/constants.ts:23,
        # src/plugin/server.ts:220) for a redirect that would have to resolve in
        # the USER'S laptop browser — not on cloudbox. It can never complete: it
        # blocks for 5 minutes and fails. With this set, the plugin binds nothing
        # and returns the paste-back `method: "code"` flow, which works remotely.
        #
        # Blast radius is exactly this one plugin: `git grep OPENCODE_HEADLESS`
        # in opencode v1.17.13 core returns zero hits, and no other plugin in the
        # cache reads it. Found during the D4 route audit (workstation-mlve.11);
        # unrelated to the front door, which cannot fix it.
        #
        # NOT live until each serve restarts — restartIfChanged = false above
        # means `nixos-rebuild switch` deploys this WITHOUT bouncing the pool
        # (deliberate: a bounce would kill every live session). The nightly reset
        # picks it up. Do not verify same-day and conclude it failed.
        "OPENCODE_HEADLESS=1"
        # mn9r M2: pin opencode.db to one absolute file (see home.base.nix
        # sessionVariables for full rationale). Required by the K-serve pool —
        # every serve must share one DB. A system service doesn't source
        # ~/.profile, so the sessionVariables copy doesn't reach it.
        "OPENCODE_DB=/home/dev/.local/share/opencode/opencode.db"
        "OPENCODE_DISABLE_CHANNEL_DB=1"
        # mn9r M5/M4 activation: each serve participates in the per-session lease
        # CAS against pigeon's routing DB (the SAME file as the pigeon-daemon's
        # PIGEON_DAEMON_DB_PATH, DM5-1). Until this var was set the M4 serve-lease
        # code shipped in the binary stayed dormant.
        "OPENCODE_ROUTING_DB=${routingDbPath}"
      ];
      ExecStart = "${pkgs.writeShellScript "opencode-serve-start" ''
        set -euo pipefail
        PORT="$1"
        # DM5-4: the serve id must match pigeon's seedServes order (endpoint i ->
        # serve-<i>). Generated from servePool.ports so it cannot drift.
        case "$PORT" in
${serveIdCase}
          *) echo "opencode-serve@: port $PORT not in serve-pool.nix"; exit 1 ;;
        esac
        # REGISTRY PORT FENCE (bead pigeon-13p). Declares which TCP port this slot
        # is supposed to hold. The serve compares it against the port it ACTUALLY
        # bound and refuses to register (exit 20) if they disagree.
        #
        # The value is just "$PORT", but the fence is NOT vacuous: its power comes
        # from being EXPORTED, so it is inherited by every child process. A throwaway
        # `opencode serve` spawned from inside a session hosted by this serve carries
        # this slot's declared port while binding its own random one -- which is
        # exactly the 2026-07-25 hijack signature (slot repointed at :47037, and
        # again at :44407 by a test harness). Comparing against this process's own
        # --port instead would catch nothing, because the throwaway binds the port
        # it asked for.
        #
        # Unset = fence unarmed (serve logs a warning and registers as before), so
        # the opencode-patched release and this rebuild can land in either order.
        export OPENCODE_SERVE_EXPECTED_PORT="$PORT"
        # REGISTRY PID FENCE (bead workstation-4b1q). The port fence above is
        # port-ONLY: it has no interface check, so a nested
        # `opencode serve --hostname ::1 --port $PORT` binds alongside the real
        # serve on 127.0.0.1:$PORT, passes the port fence, and claims the slot.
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
        export GH_TOKEN="$(cat /run/secrets/github_api_token)"
        export CLOUDFLARE_API_TOKEN="$(cat /run/secrets/cloudflare_api_token)"
        # Personal Anthropic subscription auth for the
        # @ex-machina/opencode-anthropic-auth opencode plugin. Lets opencode
        # call Anthropic directly (anthropic/claude-*) using the personal
        # subscription instead of going through google-vertex-anthropic. The
        # default model is still set by opencodeOverlay in
        # users/dev/opencode-config.nix; this just makes the anthropic
        # provider work when the user (or a subagent) selects it. The plugin
        # requires the env var to be named CLAUDE_CODE_OAUTH_TOKEN exactly --
        # don't rename it.
        if [ -r /run/secrets/claude_personal_oauth_token ]; then
          export CLAUDE_CODE_OAUTH_TOKEN="$(cat /run/secrets/claude_personal_oauth_token)"
        fi
        export GOOGLE_GENERATIVE_AI_API_KEY="$(cat /run/secrets/gemini_api_key)"
        if [ -r /run/secrets/google_cloud_project ]; then
          export GOOGLE_CLOUD_PROJECT="$(cat /run/secrets/google_cloud_project)"
        fi
        export GOOGLE_APPLICATION_CREDENTIALS="/home/dev/.config/gcloud/application_default_credentials.json"
        # Atlassian credentials for any opencode-serve-spawned subprocess that
        # needs Jira/Confluence (e.g. lgtm's nvim atlassian fetch in
        # buildContextPacket -- see lgtm-wa9). Mirrors the interactive-shell
        # exports in users/dev/home.cloudbox.nix:77-91; systemd services don't
        # source ~/.bashrc so they need their own copy. The four secrets are
        # already declared in sops.secrets above; this just plumbs them into
        # the service environment.
        if [ -r /run/secrets/atlassian_api_token ]; then
          export ATLASSIAN_API_TOKEN="$(cat /run/secrets/atlassian_api_token)"
        fi
        if [ -r /run/secrets/atlassian_site ]; then
          export ATLASSIAN_SITE="$(cat /run/secrets/atlassian_site)"
        fi
        if [ -r /run/secrets/atlassian_email ]; then
          export ATLASSIAN_EMAIL="$(cat /run/secrets/atlassian_email)"
        fi
        if [ -r /run/secrets/atlassian_cloud_id ]; then
          export ATLASSIAN_CLOUD_ID="$(cat /run/secrets/atlassian_cloud_id)"
        fi
        # BuildBuddy credentials for `bb-test-log` and API helpers launched
        # from OpenCode sessions. Mirrors the interactive-shell exports in
        # users/dev/home.cloudbox.nix; systemd services don't source ~/.bashrc.
        if [ -r /run/secrets/buildbuddy_host ]; then
          export BUILDBUDDY_HOST="$(cat /run/secrets/buildbuddy_host)"
        fi
        if [ -r /run/secrets/buildbuddy_api_key ]; then
          export BUILDBUDDY_API_KEY="$(cat /run/secrets/buildbuddy_api_key)"
        fi
        # Jenkins hostname for the reading-jenkins-builds skill (org-identifying).
        if [ -r /run/secrets/jenkins_host ]; then
          export JENKINS_HOST="$(cat /run/secrets/jenkins_host)"
        fi
        # Datadog credentials for `dd-cli` launched from OpenCode sessions.
        # Mirrors the interactive-shell exports in users/dev/home.cloudbox.nix;
        # systemd services don't source ~/.bashrc. Personal Access Token
        # (DD_PAT, Bearer auth).
        export DD_SITE="us3.datadoghq.com"
        if [ -r /run/secrets/dd_pat ]; then
          export DD_PAT="$(cat /run/secrets/dd_pat)"
        fi
        exec /home/dev/.nix-profile/bin/opencode serve --port "$PORT" --hostname 127.0.0.1
      ''} %i";
      # h1y6 step 2: MAX-ONLY, no MemoryHigh. Deliberately NOT the old
      # 9G-max/7G-high band. `memory.high` does not kill -- it throttles, by
      # putting every allocating thread to sleep in mem_cgroup_handle_over_high
      # for as long as the cgroup stays over the line. Measured on this host
      # 2026-08-02: serve 4099 sat pinned at EXACTLY 7.00G for 13 minutes,
      # pushing 22.4 GiB into zram, 8.1 minutes of it with PSI `full` (every
      # task stopped) -- and the liveness canary passed every single minute
      # while the front door served 4% 503s off that member. `memory.events`
      # across the pool: high=1064918, max=0, oom=0. In other words the band
      # fires constantly and the cap has never once been reached. That is the
      # wedge; a fast kill + 10s restart is strictly better than a silent
      # 13-minute stall that our own detector cannot see.
      #
      # 14G, not 9G, because 9G would kill far more than the pathology. Of the
      # four cap-crossings in a 20.6h sample, three peaked at 9.5-10.8G and
      # were completely clean at the door (zero 5xx, p95 in the tens of ms);
      # only 4099's 28.5G runaway caused user-visible harm. 14G sits above the
      # highest observed benign peak (12.47G) and far below the runaway, so it
      # kills the pathology and leaves the routine bursts alone. The cost
      # asymmetry drives this: a wrong kill orphans ~45 sessions until the
      # 03:00 sweeper (workstation-63wo is still open), while a wrong non-kill
      # costs about a minute of latency before the cap catches it anyway.
      #
      # MemorySwapMax=1G is what makes the cap mean anything. Unbounded, the
      # cgroup relieves cap pressure into 31.3G of zram instead of dying, and
      # the stall simply relocates. It is 1G rather than 0 so that (a) global
      # reclaim can still page out genuinely cold pages -- with 0, a serve
      # could be OOM-killed while the box has free RAM -- and (b) a small
      # overshoot of the cap is absorbed rather than instantly fatal. 1G is far
      # too little to sustain a 22G runaway.
      #
      # NOTE: bash tools spawned by sessions live in the serve's cgroup, so the
      # OOM killer may pick a fat child (a build, an nvim) rather than the serve
      # itself. OOMPolicy=stop stops the whole unit on any kill in its cgroup,
      # and Restart=always brings it back, so the outcome is the same either
      # way -- but it does mean one session's runaway subprocess can restart the
      # serve for everyone on that member.
      MemoryMax = "14G";
      MemorySwapMax = "1G";
      # 0, NOT 500 (workstation-o5s1.5). At 500 the four serves were the top
      # four oom_score entries on the whole host, i.e. earlyoom's and the
      # kernel's FIRST victims -- the most stateful process on the box (a kill
      # orphans every in-flight turn on that member), killed in exactly the
      # state where its JS-level SIGTERM handler cannot run (see
      # TimeoutStopSec below). The per-serve runaway is already bounded by
      # MemoryMax above; host-level OOM ranking should not ALSO single it out.
      #
      # Everything the serve spawns through its bash tool is put back at 500 by
      # pkgs/oc-scoped-shell (the adj is inherited across fork, so without that
      # the serve's children would drop to 0 with it). Processes the serve
      # spawns directly -- LSPs, local MCP servers -- inherit 0; earlyoom's
      # --prefer still ranks them (node) ahead of the serve itself.
      OOMScoreAdjust = "0";
      Restart = "always";
      RestartSec = 10;
      # A wedged serve's SIGTERM handler is a JS-level `process.once` that a
      # frozen event loop provably never runs (workstation-94g8), so the
      # default 90s stop timeout is 90s of dead waiting on every stop of a
      # wedged serve -- including inside the nightly reset. A healthy serve
      # exits in well under a second, so this only ever shortens the SIGKILL
      # wait. Matches devbox.
      #
      # LOAD-BEARING FOR THE PHANTOM-BUSY SWEEPER, which is not obvious from here.
      # That sweeper's stamped gate collects live InvocationIDs from units whose
      # ActiveState is exactly "active", and treats a stamp it does not find as
      # proof the writer is dead. A serve that is running but NOT "active" —
      # stopping, or starting — is therefore invisible to it. That is only safe
      # because both windows are tiny next to the sweeper's 30-minute silence
      # requirement: stopping is bounded by this TimeoutStopSec, and starting is
      # ~instant because Type is "simple" above. Raising this past 30 minutes, or
      # moving to Type=notify with slow readiness, would let the sweeper abort a
      # LIVE turn. Adjust the sweeper's discovery filter first if either changes.
      TimeoutStopSec = 15;
      # Aggregate cap (workstation-le0a). The four per-serve MemoryMax values sum
      # to more than the host has, so this slice is what stops the pool as a
      # WHOLE from taking the machine down while each member individually looks
      # well-behaved.
      #
      # THIS LINE IS DEPLOY-ORDER SENSITIVE AND HAS ALREADY CAUSED THE EXACT
      # FAILURE IT EXISTS TO PREVENT. Read before touching it.
      #
      # The units carry restartIfChanged = false (above) so routine rebuilds do
      # not kill live sessions. That makes deploying this a TWO-step operation,
      # and the gap between the steps is the hazard: on 2026-08-02 a plain
      # `nixos-rebuild switch` re-realized the units as members of the new slice
      # while the PROCESSES stayed in the old one, which dropped `memory` from
      # the old slice's cgroup.subtree_control. The per-serve
      # memory.max/high/swap.max files then ceased to exist and all four serves
      # ran with NO memory limit at all -- while `systemctl show` reported the
      # new values perfectly, so every instrument said it had worked. Reverted in
      # PR #264.
      #
      # So this may only ship in a deploy that bounces the pool IN THE SAME STEP:
      #     nixos-rebuild switch ... && systemctl restart opencode-serve-pool.target
      # (the target's PartOf, set above, is what propagates the restart to every
      # instance -- a target restart without it is a no-op on the serves).
      #
      # AFTERWARDS, VERIFY ON CGROUPFS, NEVER `systemctl show`: the failure mode
      # is a MISSING FILE, and systemctl show cannot see a missing file -- it
      # will happily print the configured value for a limit that is not being
      # enforced. Run ./hosts/cloudbox/verify-serve-slice.sh, which checks exactly
      # that and nothing else.
      #
      # CURRENTLY COMMENTED OUT ON PURPOSE. Uncommenting it is a DEPLOY ACTION,
      # not an edit: the moment it is on `main`, the next `nixos-rebuild switch`
      # by anyone, for any unrelated reason, lands it WITHOUT the bounce and
      # silently unbounds the pool. It was merged in that state on 2026-08-11 and
      # taken back out within the hour for exactly that reason -- the trap is
      # aimed at whoever deploys next, not at whoever wrote it.
      #
      # So uncomment it ONLY in the same operation that bounces the pool, i.e.
      # when you are already at a keyboard running the coupled command above. Do
      # not merge it "ready for later".
      Slice = "opencode-serve.slice";
    };
  };

  # h1y6 step 2: aggregate backstop for the serve pool. The slice is DEFINED here
  # and the attachment on the serve units is written but commented out (see the
  # deploy-order warning there). Defining an unused slice is harmless -- systemd
  # only materializes a slice cgroup when a unit joins it -- so this half can sit
  # on main safely while the attachment waits for a restart window.
  #
  # Per-instance MemoryMax is 14G and there are four of them, so an unbounded
  # parent would permit 56G on a 62 GiB box. This caps the whole pool at 32G
  # (~half the box), comfortably above the observed concurrent pool maximum of
  # 15.5G, and only engages if two members run away at once -- a single runaway
  # is already bounded at 14G by its own cap and cannot reach 32G alone.
  systemd.slices.opencode-serve = {
    description = "OpenCode serve pool (aggregate memory backstop)";
    sliceConfig = {
      MemoryMax = "32G";
      MemorySwapMax = "4G";
    };
  };

  # mn9r M5: the serve-pool target. wantedBy multi-user so the pool boots; it
  # `wants` each templated instance (opencode-serve@<port>.service) so starting
  # the target pulls them all in, and ONE `systemctl restart
  # opencode-serve-pool.target` fans out to all K serves (the M5.8 restart-hook
  # and M6 cutover both bounce the pool through this target).
  systemd.targets.opencode-serve-pool = {
    description = "OpenCode serve pool (K warm serves on one opencode.db)";
    # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
    wantedBy = [ ];
    after = [ "pigeon-daemon.service" ];
    wants = map (p: "opencode-serve@${toString p}.service") servePool.ports;
  };

  # Ported from devbox (users/dev/home.devbox.nix) to cloudbox as SYSTEM units.
  # This timer probes each pool member's /global/health (3s timeout) once a
  # minute; after 7 consecutive failures it dumps cheap root-readable forensics
  # (/proc status/wchan/syscall + cgroup memory.*) to /var/lib/opencode-serve-canary/
  # and restarts that one instance. Runs as root (system service), so no privilege elevation helper is needed.
  # Design notes in .agents/skills/monitoring-serve-pool/SKILL.md;
  # full post-mortem in docs/investigations/2026-07-03-serve-4096-wedge.md.
  systemd.services.opencode-serve-canary = {
    description = "OpenCode serve pool liveness canary (restart wedged serves)";
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "opencode-serve-canary";
      ExecStart = "${pkgs.writeShellScript "opencode-serve-canary" ''
        set -u
        # System-service PATH is minimal — be explicit.
        # gawk: awk is NOT in coreutils (first live wedge lost utime/stime silently).
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.systemd pkgs.util-linux pkgs.curl pkgs.elfutils pkgs.gawk pkgs.findutils ]}

        # Serve HTTP Basic credentials (workstation-km5f). Runs as root, so the
        # sops secret is readable. The resolver reads env then the secret file at
        # CALL time, so a rotated password is picked up without restarting this
        # unit. It deliberately uses bash builtins only -- note the PATH above has
        # no gnused, and a sed-based trim would silently yield an empty password
        # here (see pkgs/opencode-serve-auth-sh/test.sh case 6).
        source "${opencode-serve-auth-sh}"
        serve_auth_load

        # Store-path reduction + reference shape gate for the staleness
        # comparison below. Pure bash, so the minimal PATH above is irrelevant.
        source "${opencode-store-prefix-sh}"

        STATE=/var/lib/opencode-serve-canary
        # Note: /var/lib/opencode-serve-canary is root-owned via StateDirectory
        # (eliminating any /tmp symlink/TOCTOU hazard) and persists across reboots.
        # It's world-readable for human inspection via root umask 022; dev can
        # read forensics but not delete them.
        # workstation-g3iy: 7 (was 2) — the post-boot catalog/credential burn
        # runs ~5-6 min and COMPLETES, leaving a warm stable instance. A
        # threshold-2 (~2-3 min) restart kills the instance mid-burn, the TUI
        # reconnects, re-creates the instance, and re-triggers the burn =
        # restart<->burn thrash loop. 7 (~7-8 min) outlasts one clean burn
        # while still catching permanent wedges.
        # F8b (Phase 7): re-justified for cloudbox. The burn is a property of the
        # opencode binary (catalog/credential load), not the host, so the g3iy
        # rationale carries over from devbox; 7 (~7-8 min) keeps ample margin on
        # cloudbox's aarch64/GCP too. Left at 7.
        THRESHOLD=7

        # Don't fight an in-flight reset-workspace (it stops/starts the pool
        # deliberately). Shared, non-blocking probe of its lock. fd-based form:
        # `flock <file> <cmd>` execvp()s the command, which fails on the
        # minimal service PATH and misreads as "lock held".
        if [ -e /tmp/reset-workspace.lock ]; then
          exec 9< /tmp/reset-workspace.lock
          if ! flock -n -s 9; then
            echo "reset-workspace in progress; skipping this run"
            exit 0
          fi
          exec 9<&-
        fi

        # Compute installed/reference store path prefix ONCE per canary run from
        # the user's profile symlink.
        #
        # WHY profile symlink rather than ExecStart:
        # ExecStart points to opencode-serve-start, a wrapper shell script whose nix hash
        # is independent of the opencode package. The wrapper's final line is:
        # `exec /home/dev/.nix-profile/bin/opencode serve ...`
        # So /home/dev/.nix-profile/bin/opencode is the true reference for what binary
        # would run if the serve instance were restarted right now.
        # INCIDENT 2026-07-25 (bead workstation-bcmi): a non-empty check is NOT enough.
        # `readlink -f` resolves PARENT directories and returns the path even when the
        # FINAL COMPONENT DOES NOT EXIST. During a home-manager switch there is a window
        # where ~/.nix-profile/bin/opencode is missing, so REF_EXE came back as
        # `/nix/store/<hash>-profile/bin/opencode` — non-empty, but pointing at the
        # PROFILE instead of through to the opencode package. Prefix reduction then
        # yielded `…-profile` as REF_PREFIX, which cannot equal any serve's real prefix,
        # so ALL FOUR serves were reported as drifted and escalated to "dangerous …
        # pending alert". The serves were correct; the canary was wrong.
        #
        # Only the 2-consecutive-pass dampening stopped that becoming a false chat
        # page. That is a thin margin: a switch straddling two passes would page with a
        # bogus pool-wide "dangerous drift", and the documented consequence is worse than
        # a missed alert — it teaches the operator to ignore the channel, after which the
        # throttle SUPPRESSES the alert when drift turns genuinely dangerous.
        #
        # So classify anything that is not a *verified* opencode package path as UNKNOWN
        # (REF_PREFIX=""), which the logic below already handles correctly: never alert,
        # never clear throttle state. "Unknown" was previously modelled as "empty"; this
        # failure mode is unknown-but-not-empty.
        # Structural sanity lives in opencode_reference_prefix: the reference MUST be a
        # verified opencode package, not a profile, a wrapper, or anything else a future
        # refactor might resolve to. Anything else yields "" (UNKNOWN) plus a NOTICE on
        # stderr. That gate is load-bearing, not decorative -- see workstation-bcmi above
        # -- and is locked by pkgs/opencode-store-prefix-sh/test.sh.
        REF_EXE=$(readlink -f /home/dev/.nix-profile/bin/opencode 2>/dev/null || true)
        REF_PREFIX=$(opencode_reference_prefix "$REF_EXE")

        # Track drifting ports across the pool to issue ONE aggregated alert per canary pass.
        #
        # WHY pool-level aggregation over per-port alerting:
        # On 2026-07-24, a home-manager switch updated the opencode package system-wide.
        # All K serves became stale simultaneously. Per-port alerting would emit K alerts
        # for a single logical event (4-message alert storm).
        DOOR_ACTIVE=$(systemctl is-active opencode-frontdoor.service 2>/dev/null || echo "inactive")
        DOOR_START_MONOTONIC=$(systemctl show opencode-frontdoor.service -p ActiveEnterTimestampMonotonic --value 2>/dev/null || echo "0")

        DRIFT_PORTS=""
        DRIFT_DETAILS=""
        VERIFIED_COUNT=0
        HAS_SKEW_DRIFT=0
        NOW=$(date +%s)

        # Credential/status drift accumulators (workstation-km5f), aggregated
        # across the pool so one bad password sends ONE alert, not one per port
        # — same rationale as DRIFT_PORTS above (a pool-wide cause produces a
        # pool-wide symptom; per-port alerting turns it into an alert storm).
        # Initialised here because `set -u` is on and they are read after the loop.
        AUTH_DRIFT_PORTS=""
        ODD_STATUS_PORTS=""
        # Count of serves that actually answered something this pass. Used to
        # distinguish "no credential problem" from "we learned nothing" (whole
        # pool stopped, all timing out) before clearing alert state — the same
        # distinction the binary-drift block below draws with VERIFIED_COUNT,
        # for the same reason: clearing throttle state on an uninformative pass
        # re-arms the alert and produces duplicate notifications.
        PROBED_COUNT=0

        # Ports that answered THIS pass, for the stall probe at the end of this
        # script. It probes only these, and that is a correctness requirement
        # rather than an optimisation — see the deadline argument down there.
        ALIVE_PORTS=""

        # Half-wedge probe (2026-11-03, pigeon-0d7). /global/health can keep
        # answering while every route that reads the session DB hangs: devbox
        # :4096 sat like that for 2.5h after a memory-pressure event (health,
        # /config and /session/status in ms; GET /session and /session/<id>
        # never returned), turns froze and every launch timed out at create.
        # So each serve that answers health with 200 also gets a one-row
        # session list on its default instance (~3 ms healthy; 10 s cap). Only
        # NO response counts, on the same FAILFILE/THRESHOLD as health. Guards:
        #  - A serve younger than DB_PROBE_GRACE_S is not DB-probed: the probe
        #    may be the request that creates its default instance, and instance
        #    creation is what re-triggers the post-boot burn (g3iy).
        #  - If EVERY DB-probed serve is stuck (and there are at least two),
        #    the cause is shared (the one opencode.db), a restart cannot fix it,
        #    and restarting the whole pool every few minutes is worse than the
        #    stall. Alert instead, and count nothing.
        # A pre-pass, so that second guard sees the whole pool before any
        # restart decision.
        DB_PROBE_GRACE_S=600
        declare -A DB_STUCK_OF=()
        DB_OK=0
        DB_BAD=0
        UP_S=$(awk '{printf "%d", $1}' /proc/uptime 2>/dev/null || echo 0)
        for PORT in ${lib.concatMapStringsSep " " toString servePool.ports}; do
          UNIT="opencode-serve@$PORT.service"
          [ "$(systemctl is-active "$UNIT")" = "active" ] || continue
          MONO_US=$(systemctl show "$UNIT" -p ActiveEnterTimestampMonotonic --value 2>/dev/null || echo 0)
          if [ -n "$MONO_US" ] && [ "$MONO_US" -gt 0 ] 2>/dev/null && \
             [ $(( UP_S - MONO_US / 1000000 )) -lt "$DB_PROBE_GRACE_S" ]; then
            continue
          fi
          H=$(curl -s --max-time 3 --connect-timeout 3 -o /dev/null -w "%{http_code}" \
                ''${SERVE_AUTH_CURL_ARGS[@]+"''${SERVE_AUTH_CURL_ARGS[@]}"} \
                "http://127.0.0.1:$PORT/global/health" 2>/dev/null)
          [ "$H" = "200" ] || continue
          DB_CODE=$(curl -s --max-time 10 --connect-timeout 3 -o /dev/null -w "%{http_code}" \
                      ''${SERVE_AUTH_CURL_ARGS[@]+"''${SERVE_AUTH_CURL_ARGS[@]}"} \
                      "http://127.0.0.1:$PORT/session?limit=1" 2>/dev/null)
          case "$DB_CODE" in
            ""|000) DB_STUCK_OF[$PORT]=1; DB_BAD=$((DB_BAD + 1)) ;;
            *) DB_OK=$((DB_OK + 1)) ;;
          esac
        done
        if [ "$DB_BAD" -ge 2 ] && [ "$DB_OK" -eq 0 ]; then
          echo "WARNING: every DB-probed serve ($DB_BAD) hangs on /session?limit=1 while answering /global/health; shared cause, NOT restarting"
          ${driftAlert} "$STATE/db-poolwide-alerted" "db-poolwide" "Every opencode serve on cloudbox answers /global/health but hangs on a one-row session list (GET /session?limit=1). The cause is shared (the one opencode.db: a lock, a stuck writer, the disk), so the serve canary is NOT restarting them. Check: journalctl -u opencode-serve-canary; lsof /home/dev/.local/share/opencode/opencode.db*; cat /proc/locks" 900 14400
          DB_STUCK_OF=()
        elif [ "$DB_OK" -gt 0 ]; then
          # A serve answered the DB probe: genuinely resolved. (Not on a pass
          # that probed nothing, which would re-arm the alert for no reason.)
          rm -f "$STATE/db-poolwide-alerted"
        fi

        for PORT in ${lib.concatMapStringsSep " " toString servePool.ports}; do
          UNIT="opencode-serve@$PORT.service"
          FAILFILE="$STATE/$PORT.fails"

          # Only police units that are supposed to be up. Intentional stops,
          # crash-loop backoff, etc. reset the counter.
          if [ "$(systemctl is-active "$UNIT")" != "active" ]; then
            rm -f "$FAILFILE"
            continue
          fi

          # Liveness is graded by STATUS, not by curl's exit code, and liveness
          # means "the event loop answered", NOT "the credential was right".
          #
          # WHY (workstation-km5f): once serves require HTTP Basic, a bare
          # `curl -sf` treats 401 as failure. With THRESHOLD consecutive failures
          # triggering `systemctl restart`, a missing or stale password would
          # restart all ${toString (builtins.length servePool.ports)} serves every
          # ~$((THRESHOLD + 1)) minutes, forever, while doing nothing to fix the
          # actual problem. A restart storm is a far worse outcome than a missed
          # wedge, so anything that proves the HTTP server is answering counts as
          # alive. Credentials are still sent (so 200 remains the normal case);
          # 401 is reported loudly instead of acted on destructively.
          #
          # This does NOT weaken wedge detection. The wedge mode this canary
          # exists for presents as NO response, not a fast 401: auth runs inside
          # the same single-threaded event loop, and the 2026-07-03 wedge failed
          # to answer /global/health within the 3s probe at all
          # (docs/investigations/2026-07-03-serve-4096-wedge.md:43). A timeout or
          # refused connection still reads as dead below.
          #
          # Mirrors the status-grading idiom the frontdoor canary in this same
          # file already uses (search: 'unexpected status'), including its
          # "unknown status -> loop alive, do not restart" bias.
          HEALTH_CODE=$(curl -s --max-time 3 --connect-timeout 3 \
                             -o /dev/null -w "%{http_code}" \
                             ''${SERVE_AUTH_CURL_ARGS[@]+"''${SERVE_AUTH_CURL_ARGS[@]}"} \
                             "http://127.0.0.1:$PORT/global/health" 2>/dev/null)

          # NOTE: no `|| echo 000` here. curl writes %{http_code} (as "000") even
          # when it fails, so an `|| echo` fallback would concatenate and yield
          # "000000". Non-numeric/empty is handled explicitly below instead.
          SERVE_ALIVE=1
          case "$HEALTH_CODE" in
            200)
              ;;
            401)
              # Answering => alive. But the credential is wrong/missing, which
              # after this change nothing else on the box would notice.
              AUTH_DRIFT_PORTS="''${AUTH_DRIFT_PORTS:+$AUTH_DRIFT_PORTS }$PORT"
              echo "WARNING: $UNIT returned 401 on /global/health: serve is alive but the canary's credential was rejected (not restarting)"
              ;;
            ""|000)
              # No HTTP response at all: refused, timed out, or wedged.
              SERVE_ALIVE=0
              ;;
            *)
              ODD_STATUS_PORTS="''${ODD_STATUS_PORTS:+$ODD_STATUS_PORTS }$PORT:$HEALTH_CODE"
              echo "WARNING: $UNIT returned unexpected status $HEALTH_CODE on /global/health: serve is alive (not restarting)"
              ;;
          esac

          # Half-wedge (pigeon-0d7): health answered, but the pre-pass found
          # this serve's session-DB routes hung. It still counts as having
          # answered for the credential bookkeeping (its HTTP server did), but
          # it is kept out of ALIVE_PORTS and the binary-drift check: it may be
          # restarted below, and both would then describe a process that is gone.
          DB_STUCK=0
          if [ "$SERVE_ALIVE" -eq 1 ] && [ "$HEALTH_CODE" = "200" ] && [ -n "''${DB_STUCK_OF[$PORT]:-}" ]; then
            DB_STUCK=1
            PROBED_COUNT=$((PROBED_COUNT + 1))
          fi

          if [ "$SERVE_ALIVE" -eq 1 ] && [ "$DB_STUCK" -eq 0 ]; then
            rm -f "$FAILFILE"
            PROBED_COUNT=$((PROBED_COUNT + 1))
            ALIVE_PORTS="''${ALIVE_PORTS:+$ALIVE_PORTS }$PORT"

            # Stale-binary drift detection for LIVE serves (2026-07-24 incident recovery).
            #
            # Deliberately keyed on SERVE_ALIVE, not on HTTP 200: drift is read
            # from /proc/<pid>/exe, never from the health payload, so a 401 (or
            # any other answered status) carries exactly the same evidence. If
            # this were left inside a 200-only branch, arming auth with a stale
            # credential would silently disable stale-binary detection -- the
            # precise regression the 2026-07-24 incident block below exists to
            # catch.
            #
            # Store-path comparison invariant:
            # /global/health's self-reported "version" field returns upstream semver ("1.17.13"),
            # which remains identical across patched revision builds (patched.1/.2/.3).
            # Comparing store path prefixes (first 4 slash-separated fields) detects patch drift.
            #
            # INVARIANT: This check works because `bin/opencode` execs `bin/.opencode-wrapped` inside
            # the EXACT SAME store path prefix (/nix/store/<hash>-opencode-patched-...).
            # If opencode-patched packaging ever changes to exec a wrapper or binary residing in a
            # DIFFERENT store path (e.g. `exec ''${bun}/bin/bun ...`), readlink /proc/<pid>/exe will
            # resolve to that external store path, causing false-positive drift detection on EVERY serve pass!
            # Next packager: preserve the same store path for the exec target or update this comparison.
            #
            # WHY unknown != drift:
            # If REF_PREFIX is empty (profile symlink briefly missing during home-manager switch)
            # or MainPID /proc/<pid>/exe is missing/unreadable (process died/restarting),
            # opencode_drift_verdict returns UNKNOWN and we skip the check. False-positive
            # alerts during transient state train users to ignore alerts.
            #
            # The `[ -n "$REF_PREFIX" ]` test below is an optimisation (it avoids a
            # `systemctl show` per port), NOT the safety gate: opencode_drift_verdict
            # re-checks it. Deleting this `if` may waste a syscall; it cannot resurrect
            # the workstation-bcmi false-drift storm.
            if [ -n "$REF_PREFIX" ]; then
              PID=$(systemctl show "$UNIT" -p MainPID --value 2>/dev/null || true)
              if [ -n "$PID" ] && [ "$PID" != "0" ]; then
                RUN_EXE=$(readlink "/proc/$PID/exe" 2>/dev/null || true)
                if [ -n "$RUN_EXE" ]; then
                  # The verdict MUST come from a store-path PREFIX comparison, never from
                  # $RUN_EXE vs $REF_EXE: bin/opencode execs bin/.opencode-wrapped, so the
                  # raw paths differ even when the serve is fresh, and full-path equality
                  # would report STALE on every pass, forever. RUN_PREFIX is derived only
                  # for the alert text. Locked by pkgs/opencode-store-prefix-sh/test.sh.
                  RUN_PREFIX=$(opencode_store_prefix "$RUN_EXE")
                  DRIFT_VERDICT=$(opencode_drift_verdict "$REF_PREFIX" "$RUN_EXE")
                  if [ "$DRIFT_VERDICT" != "UNKNOWN" ]; then
                    VERIFIED_COUNT=$((VERIFIED_COUNT + 1))
                    if [ "$DRIFT_VERDICT" = "STALE" ]; then
                      echo "WARNING: $UNIT binary drift: running=$RUN_PREFIX installed=$REF_PREFIX"
                      DRIFT_PORTS="''${DRIFT_PORTS:+$DRIFT_PORTS }$PORT"
                      DRIFT_DETAILS="''${DRIFT_DETAILS}  - port $PORT: $RUN_PREFIX
"
                      SERVE_START_MONOTONIC=$(systemctl show "$UNIT" -p ActiveEnterTimestampMonotonic --value 2>/dev/null || echo 0)
                      if [ "$DOOR_ACTIVE" = "active" ] && [ -n "$DOOR_START_MONOTONIC" ] && [ "$DOOR_START_MONOTONIC" -gt 0 ] 2>/dev/null && [ -n "$SERVE_START_MONOTONIC" ] && [ "$SERVE_START_MONOTONIC" -gt 0 ] 2>/dev/null; then
                        if [ "$SERVE_START_MONOTONIC" -lt "$DOOR_START_MONOTONIC" ]; then
                          HAS_SKEW_DRIFT=1
                        fi
                      fi
                    fi
                  fi
                fi
              fi
            fi

            continue
          fi

          PROBE=/global/health
          [ "$DB_STUCK" -eq 1 ] && PROBE="/session?limit=1 (health OK)"
          FAILS=$(( $(cat "$FAILFILE" 2>/dev/null || echo 0) + 1 ))
          echo "$FAILS" > "$FAILFILE"
          echo "WARNING: $UNIT failed $PROBE ($FAILS/$THRESHOLD consecutive)"
          [ "$FAILS" -lt "$THRESHOLD" ] && continue

          # Wedged. Capture cheap forensics BEFORE the kill destroys them
          # (the 2026-07-03 wedge left no stacks/PSI behind).
          TS=$(date +%Y%m%dT%H%M%S)
          DUMP="$STATE/wedge-$TS-$PORT"
          mkdir -p "$DUMP"
          echo "$PROBE" > "$DUMP/probe"
          # A half-wedge has a FREE event loop, so the busy-loop forensics
          # below will look idle. Record the DB's lock and file state too.
          if [ "$DB_STUCK" -eq 1 ]; then
            cat /proc/locks > "$DUMP/proc-locks" 2>/dev/null || true
            ls -l /home/dev/.local/share/opencode/opencode.db* > "$DUMP/db-files" 2>/dev/null || true
          fi

          # Bound persistent forensics: keep only the 10 newest wedge dumps.
          # lbe2: this needs `xargs`, which is why findutils is on the PATH above
          # -- it was absent, so the whole prune was a silent no-op, and the
          # `|| true` that used to be here hid it. Report failure instead of
          # swallowing it; `set -e` is not on, so a warning cannot abort the
          # forensics capture below.
          if ! ls -dt "$STATE"/wedge-* 2>/dev/null | tail -n +11 | xargs -r rm -rf; then
            echo "canary: WARNING forensics retention prune failed (dumps accumulate)" >&2
          fi

          PID=$(systemctl show "$UNIT" -p MainPID --value)
          CG=$(systemctl show "$UNIT" -p ControlGroup --value)
          if [ -n "$PID" ] && [ "$PID" != "0" ]; then
            for f in status wchan syscall; do
              cat "/proc/$PID/$f" > "$DUMP/$f" 2>/dev/null || true
            done
            # Per-thread kernel wait channels.
            for t in /proc/$PID/task/*/; do
              tid=$(basename "$t")
              printf '%s %s %s\n' "$tid" "$(cat "$t/wchan" 2>/dev/null)" \
                "$(cat "$t/comm" 2>/dev/null)" >> "$DUMP/threads" 2>/dev/null || true
            done
          fi
          if [ -n "$CG" ]; then
            for f in memory.current memory.peak memory.max memory.stat memory.pressure cpu.pressure cgroup.procs; do
              cat "/sys/fs/cgroup$CG/$f" > "$DUMP/$f" 2>/dev/null || true
            done
          fi
          # Deep forensics (workstation-g3iy): today's wedges spin in USERSPACE
          # at ~2G with zero memory pressure, so cheap /proc dumps can't tell
          # GC-thrash from a synchronous bun:sqlite scan. Capture:
          #  - utime/stime split over 2s (pure utime = JS/GC spin; stime = syscall/IO)
          #  - /proc io before/after (read_bytes growth = sqlite paging)
          #  - 3x native thread stacks via eu-stack (as root, no extra privilege needed).
          #    The bun binary is non-PIE ET_EXEC so raw addresses are STABLE across
          #    runs/wedges: identical frames across samples = tight-loop
          #    fingerprint even without symbols.
          #    F8c (Phase 7) VERIFIED on cloudbox: `readelf -h $(readlink -f $(command -v bun))`
          #    reports `Type: EXEC` on AArch64 (not just x86 devbox) — the stable-address
          #    assumption holds here too.
          # All best-effort; a truly frozen loop can't get worse from a brief
          # ptrace stop, and the restart follows immediately anyway.
          if [ -n "$PID" ] && [ "$PID" != "0" ]; then
            {
              wchan_t0=$(date +%s.%N)
              awk '{print "utime="$14, "stime="$15}' "/proc/$PID/stat" 2>/dev/null
              cat "/proc/$PID/io" 2>/dev/null
              # Main-thread wait-channel TIME SERIES, sampled across the same 2s
              # window this sleep already spent (so it costs nothing).
              #
              # A single /proc/PID/wchan snapshot is captured above, but a
              # snapshot cannot discriminate: sampling a healthy serve by hand
              # returns "0" (running) or "do_epoll_wait" depending on when you
              # look. What discriminates is whether the loop EVER returns to
              # epoll across the window:
              #   do_epoll_wait ....... event loop free; an HTTP stall here is
              #                         request serialization, NOT a blocked loop
              #   hrtimer_nanosleep ... solid, never returning to epoll = the
              #                         SQLite busy handler spinning
              #
              # Why that second case matters: bun:sqlite's busy-wait runs on the
              # serve's MAIN JS THREAD, so busy_timeout=5000 means a contended
              # write freezes the event loop for up to 5s. That is not merely
              # similar to the "alive but frozen" wedge signature -- it is a
              # mechanism that produces it exactly. Measured by a peer session
              # (W2a): hrtimer_nanosleep continuously from 0.2s to 3.4s of a 4s
              # contended write, never once back to epoll.
              #
              # /proc/<tid>/syscall would be richer, but yama ptrace_scope=1 is
              # set on this host, so it is unreadable; wchan is not. Plain shell
              # counter rather than `seq` -- coreutils is on the PATH above, but
              # lbe2 was a silent no-op from exactly one assumed-present binary.
              wchan_i=0
              while [ "$wchan_i" -lt 20 ]; do
                printf '%s\n' "$(cat "/proc/$PID/wchan" 2>/dev/null)" \
                  >> "$DUMP/wchan-series" 2>/dev/null || true
                wchan_i=$((wchan_i + 1))
                sleep 0.1
              done
              awk '{print "utime="$14, "stime="$15}' "/proc/$PID/stat" 2>/dev/null
              cat "/proc/$PID/io" 2>/dev/null
              # Report the interval MEASURED, not the 2s it used to assert: the
              # sampling loop above costs a little more than its sleeps, and the
              # utime/stime delta is divided by this number.
              echo "clk_tck=100 interval=$(awk -v a="$wchan_t0" -v b="$(date +%s.%N)" \
                'BEGIN{printf "%.2f", b-a}')s"
            } > "$DUMP/cpu-io-split" 2>/dev/null || true
            for i in 1 2 3; do
              timeout 10 ${pkgs.elfutils}/bin/eu-stack -p "$PID" > "$DUMP/eu-stack.$i" 2>&1 || true
              sleep 1
            done
          fi
          echo "RESTARTING wedged $UNIT (pid=$PID); forensics in $DUMP"
          systemctl restart "$UNIT"
          rm -f "$FAILFILE"
        done

        # Credential drift (workstation-km5f). Deliberately alert-only: a 401 is
        # never a reason to restart a serve (restarting cannot fix a password),
        # and treating it as one is exactly the storm this design avoids.
        #
        # This alert is load-bearing. Once 401 counts as alive, NOTHING else on
        # this box notices a wrong or missing serve password: the serves
        # themselves never log 401s (disableLogger on both transports; the
        # rejection is a silent Effect.succeed), so without this the failure is
        # completely invisible until a human notices clients misbehaving.
        if [ -n "$AUTH_DRIFT_PORTS" ]; then
          AUTH_TEXT=$(cat <<EOF
OpenCode serve rejected the canary's credential (HTTP 401) on port(s): $AUTH_DRIFT_PORTS

The serves are ALIVE and have NOT been restarted — restarting cannot fix a
credential mismatch. But every client using the same credential is being
rejected too, and serves do not log 401s, so this alert is the only signal.

Likely causes:
  - /run/secrets/opencode_server_password missing, unreadable, or empty
  - the secret was rotated but a consumer unit was not restarted
  - OPENCODE_SERVER_PASSWORD armed on the serves but not where clients read it

Check:
  systemctl show opencode-serve@PORT.service -p Environment | tr ' ' '\n' | grep -c OPENCODE_SERVER_PASSWORD
  curl -s -o /dev/null -w '%{http_code}\n' -u "opencode:\$(cat /run/secrets/opencode_server_password)" http://127.0.0.1:PORT/global/health
EOF
)
          ${driftAlert} "$STATE/auth-drift-alerted" "$AUTH_DRIFT_PORTS" "$AUTH_TEXT" 900 14400
        elif [ "$PROBED_COUNT" -gt 0 ]; then
          # At least one serve answered and none rejected us: genuinely resolved.
          rm -f "$STATE/auth-drift-alerted"
        fi

        if [ -n "$ODD_STATUS_PORTS" ]; then
          echo "WARNING: unexpected /global/health status(es) from serve pool: $ODD_STATUS_PORTS (treated as alive; no restart)"
        fi

        if [ -n "$DRIFT_PORTS" ]; then
          if [ -f "$STATE/drift-first-seen" ]; then
            FIRST_SEEN=$(cat "$STATE/drift-first-seen" 2>/dev/null || echo "$NOW")
          else
            FIRST_SEEN="$NOW"
            echo "$FIRST_SEEN" > "$STATE/drift-first-seen"
          fi
          EPISODE_AGE=$((NOW - FIRST_SEEN))

          IS_DANGEROUS=0
          DANGER_REASONS=""
          if [ "$HAS_SKEW_DRIFT" -eq 1 ]; then
            IS_DANGEROUS=1
            DANGER_REASONS="''${DANGER_REASONS}  - Skew shape: drifting serve(s) started before current front door (door restarted after serve) — risk of frozen TUIs / 404s
"
          fi
          if [ "$EPISODE_AGE" -ge 86400 ]; then
            IS_DANGEROUS=1
            AGE_HOURS=$((EPISODE_AGE / 3600))
            DANGER_REASONS="''${DANGER_REASONS}  - Stale across reset: drift persisted ''${AGE_HOURS}h (>24h) — survived nightly 03:00 reset
"
          fi

          if [ "$IS_DANGEROUS" -eq 1 ]; then
            DRIFT_PENDING=$(( $(cat "$STATE/drift-pending" 2>/dev/null || echo 0) + 1 ))
            echo "$DRIFT_PENDING" > "$STATE/drift-pending"

            if [ "$DRIFT_PENDING" -ge 2 ]; then
              DRIFT_TEXT=$(cat <<EOF
OpenCode serve pool is running stale code on port(s): $DRIFT_PORTS

DANGEROUS CONDITION DETECTED:
$DANGER_REASONS
To fix, run:
sudo systemctl restart opencode-serve-pool.target

Running store path(s):
$DRIFT_DETAILS
Installed store path:
$REF_PREFIX

Note: Restarting the serve pool terminates live OpenCode sessions. Pick an appropriate moment to restart.
EOF
)
              # Backoff base 15m, cap 4h (was a flat 86400, which sent one page per episode).
              ${driftAlert} "$STATE/drift-alerted" "$REF_PREFIX|$DOOR_START_MONOTONIC" "$DRIFT_TEXT" 900 14400
            else
              echo "WARNING: dangerous serve pool binary drift detected on port(s): $DRIFT_PORTS ($DRIFT_PENDING/2 consecutive passes) — pending alert"
            fi
          else
            rm -f "$STATE/drift-pending"
            BENIGN_REASON="door predates serves, episode <24h"
            if [ "$DOOR_ACTIVE" != "active" ] || [ -z "$DOOR_START_MONOTONIC" ] || [ "$DOOR_START_MONOTONIC" -eq 0 ] 2>/dev/null; then
              BENIGN_REASON="door inactive/timestamp missing, episode <24h"
            fi
            echo "WARNING: serve pool binary drift detected on port(s): $DRIFT_PORTS (benign: $BENIGN_REASON; nightly reset will reconcile) — no alert sent"
          fi
        elif [ -n "$REF_PREFIX" ] && [ "$VERIFIED_COUNT" -gt 0 ]; then
          # Clear throttle file and state ONLY on confirmed resolution (at least one serve verified and no drift found).
          # Do NOT clear on unverifiable passes (e.g. REF_PREFIX="" mid-home-manager-switch or all serves down),
          # as clearing on unknown state would re-arm the alert and cause duplicate notifications.
          rm -f "$STATE/drift-alerted" "$STATE/drift-pending" "$STATE/drift-first-seen"
        fi

        # ===================================================================
        # STALL PROBE (bead workstation-o5s1.1). OBSERVABILITY ONLY.
        # ===================================================================
        #
        # WHY EVERYTHING ABOVE THIS LINE WAS BLIND. On 2026-09-15 all four
        # serves' main event loops stalled 1-2.6s on disk I/O every 10-30s, ~3%
        # of trivial requests took >250ms, and EVERY canary probe passed. That is
        # not a tuning miss, it is the instrument: a single fast GET
        # /global/health proves the loop was free AT THAT INSTANT and nothing
        # more, and a 7-consecutive-failure threshold over minutely samples
        # cannot see a condition that resolves between samples. The pool was
        # measurably degrading with a clean bill of health.
        #
        # IT MUST NEVER RESTART ANYTHING, and it is placed here — after every
        # restart decision has already been made and acted on — so that is a
        # structural property rather than a promise. A serve that is merely slow
        # is worse off restarted: the restart orphans its in-flight turns, and
        # the conditions that make it slow are the conditions that make the
        # phantom rows expensive to clean up (see workstation-o5s1.2 and the
        # earlyoom coupling in workstation-o5s1.5). Slow is a thing to report to
        # a human, not a thing to page a machine about.
        #
        # TWO INSTRUMENTS, because they fail in opposite directions.
        #
        #   LATENCY tells you the user-visible cost but samples thinly: a 1.5s
        #   stall once per 20s occupies ~7% of the timeline, so any given short
        #   window often sees nothing. It is the number worth reporting and a
        #   poor detector.
        #
        #   WCHAN is the detector. 20 reads of /proc/<mainpid>/wchan say what the
        #   loop is doing rather than how fast it answered: `do_epoll_wait` is
        #   idle and healthy (17-19 of 20 on all four serves once the host
        #   recovered), while `folio_wait_bit_common` or `rq_qos_wait` recurring
        #   with no return to epoll is the loop blocked on disk. It costs four
        #   /proc reads per second and nothing at all on the serve. Note
        #   /proc/<tid>/syscall is NOT readable here (yama ptrace_scope=1) while
        #   wchan is — that asymmetry is why this is the wchan probe.
        #
        # COST, because a probe that only runs on a healthy host is worthless and
        # this one runs on a sick one. ONE curl per serve issues 200 requests
        # paced by `--rate 20/s`, i.e. a sample every 50ms across a 10s window,
        # for a single fork. Serves are probed in PARALLEL, so the block is ~10s
        # of a 60s timer regardless of pool size. The wchan loop runs alongside
        # that curl rather than after it, so both instruments describe the same
        # interval.
        #
        # AN EARLIER VERSION issued 20 bursts of 10 back-to-back requests and
        # claimed the burst would catch stalls a spaced request would miss,
        # because all 10 would queue behind a blocked loop. That was wrong and is
        # recorded rather than quietly deleted: curl reuses ONE keep-alive
        # connection and the requests are SERIAL, so only the request in flight
        # when the stall begins absorbs it, and a 10-request burst spans ~5-10ms.
        # Those 200 "samples" were therefore 20 independent instants wearing a
        # bigger n, and the p99 computed from them was really a p95 of 20. The
        # rate-paced form gives 200 genuinely spaced samples for the same fork.
        #
        # A HARD DEADLINE, because the probe must never compete with the canary's
        # actual job. `--max-time` is PER TRANSFER, so a serve that accepts TCP
        # and then never answers — the 2026-07-03 "alive but frozen" wedge, and
        # every post-restart catalog burn — would cost 200 x 5s. Since this unit
        # is a oneshot on a minutely timer, every minute the probe overruns is a
        # liveness pass that never happens, and a wedged serve would take hours
        # rather than ~7 minutes to reach THRESHOLD. The block's placement after
        # the restart logic makes it harmless WITHIN a run; only the deadline
        # makes it harmless ACROSS runs. Belt and braces: `timeout` bounds the
        # whole curl, and only serves that answered health THIS pass are probed
        # at all (ALIVE_PORTS) — a serve that is down or mid-restart belongs to
        # the liveness leg, and the stall probe has nothing to say about it.
        #
        # `set -e` is not on in this script (see the forensics-retention note
        # above), and this block runs last, so nothing here can abort the canary.
        # OPENCODE_CANARY_STALL_FIXTURE is a TEST SEAM, not configuration. The
        # unit sets no Environment=, so production is byte-identical to a plain
        # mktemp. It exists because the branch that matters — the one that fires
        # when a serve IS stalling — cannot be reached on a healthy host, and a
        # WARNING nobody has ever seen fire is a WARNING nobody should trust. It
        # points at a directory of pre-collected <port>.lat / <port>.wchan
        # samples and skips collection; the analysis below is then the shipped
        # analysis, not a copy of it.
        STALL_COLLECT=1
        STALL_DIR=''${OPENCODE_CANARY_STALL_FIXTURE:-}
        if [ -n "$STALL_DIR" ]; then
          STALL_COLLECT=0
        else
          STALL_DIR=$(mktemp -d /tmp/serve-stall-probe.XXXXXX 2>/dev/null || echo "")
        fi
        if [ -z "$STALL_DIR" ] || [ ! -d "$STALL_DIR" ]; then
          echo "canary: WARNING could not create a temp dir for the stall probe — skipping it (liveness checks above are unaffected)" >&2
        else
          for PORT in $ALIVE_PORTS; do
            [ "$STALL_COLLECT" = 1 ] || break
            UNIT="opencode-serve@$PORT.service"
            SPID=$(systemctl show "$UNIT" -p MainPID --value 2>/dev/null || echo 0)

            (
              LAT="$STALL_DIR/$PORT.lat"
              WCH="$STALL_DIR/$PORT.wchan"
              : > "$LAT"
              : > "$WCH"
              URL="http://127.0.0.1:$PORT/global/health"
              # One -o per URL: curl sends any output it has no -o for to STDOUT,
              # where it would interleave with the -w timings and corrupt every
              # measurement below.
              REQS=()
              I=0
              while [ "$I" -lt 200 ]; do
                REQS+=(-o /dev/null "$URL")
                I=$((I + 1))
              done

              # %{http_code} FIRST, and it is not decoration. A refused or reset
              # connection completes in ~0.0001s and would otherwise enter the
              # percentiles as an exceptionally FAST sample — so a serve that
              # died mid-probe would produce a flawless bill of health, which is
              # the one direction an instrument must never fail in. The analysis
              # below keeps only answered requests in the timings and counts the
              # rest separately.
              #
              # 14s deadline against a 10s nominal window: enough slack for the
              # rate limiter to slip a little, far inside the 60s timer.
              timeout 14 curl -s --rate 20/s --max-time 5 --connect-timeout 2 \
                -w '%{http_code} %{time_total}\n' \
                ''${SERVE_AUTH_CURL_ARGS[@]+"''${SERVE_AUTH_CURL_ARGS[@]}"} \
                "''${REQS[@]}" >> "$LAT" 2>/dev/null &
              CPID=$!

              # wchan sampled ALONGSIDE the curl, and stopping as soon as it
              # exits, so the two instruments cover the same interval whether
              # that interval ran its full 10s or was cut short by the deadline.
              R=0
              while [ "$R" -lt 20 ] && kill -0 "$CPID" 2>/dev/null; do
                R=$((R + 1))
                if [ -n "$SPID" ] && [ "$SPID" != "0" ] && [ -r "/proc/$SPID/wchan" ]; then
                  cat "/proc/$SPID/wchan" 2>/dev/null >> "$WCH"
                  echo "" >> "$WCH"
                fi
                sleep 0.5
              done
              wait "$CPID" 2>/dev/null
            ) &
          done
          wait

          for PORT in ${lib.concatMapStringsSep " " toString servePool.ports}; do
            LAT="$STALL_DIR/$PORT.lat"
            WCH="$STALL_DIR/$PORT.wchan"
            [ -f "$LAT" ] || continue

            # Requests that did not get an HTTP answer are counted, never timed.
            # 401 counts as answered for exactly the reason the liveness check
            # above treats it as alive: the event loop produced it, which is what
            # is being measured.
            NFAIL=$(awk '$1 != "200" && $1 != "401" { c++ } END { print c + 0 }' "$LAT" 2>/dev/null || echo 0)
            case "$NFAIL" in ""|*[!0-9]*) NFAIL=0 ;; esac

            # Percentiles off a sorted stream rather than gawk's asort(), so this
            # does not silently depend on which awk is on the PATH. Ranks are
            # taken consistently (ceil(q*n), clamped), because a p50 and a p99
            # computed by different rules invite exactly the kind of "why is p99
            # below p50 on small n" question nobody should have to answer.
            STALL_LINE=$(awk '$1 == "200" || $1 == "401" { print $2 }' "$LAT" 2>/dev/null |
              sort -n | awk -v nfail="$NFAIL" '
              { v[++n] = $1 + 0 }
              END {
                if (n == 0) { printf "n=0 fail=%d (no answered samples)", nfail; exit }
                pi = int(n * 0.50); if (pi < 1) pi = 1; p50 = v[pi]
                qi = int(n * 0.99); if (qi < 1) qi = 1; if (qi > n) qi = n; p99 = v[qi]
                for (i = 1; i <= n; i++) {
                  if (v[i] > 0.25) g250++
                  if (v[i] > 1.0)  g1000++
                }
                printf "n=%d fail=%d p50=%.3fs p99=%.3fs max=%.3fs >250ms=%d >1s=%d",
                       n, nfail, p50, p99, v[n], g250 + 0, g1000 + 0
              }')

            # FOUR CLASSES, and the splits are easy to get wrong in both
            # directions.
            #
            # `0` means the task is RUNNABLE — on CPU, or queued for one. The
            # first version of this counted it with the named blocking states,
            # which made a busy but perfectly healthy serve read as "other=7",
            # indistinguishable at a glance from what the probe hunts. But the
            # correction has its own edge, and it is NOT "0 is the opposite of
            # stalled": at load 205 a loop starved of CPU also shows `0`, and
            # this instrument cannot tell that from useful work. The latency leg
            # is the only detector for that half of the incident.
            #
            # The io set is matched as a PATTERN, not by equality against the two
            # symbols this one incident happened to produce. WAL commits wait in
            # jbd2_log_wait_commit / ext4_sync_file / file_write_and_wait_range,
            # and the block layer also parks tasks in io_schedule, wbt_wait and
            # blk_mq_get_tag. Under equality every one of those lands in `other`
            # and warns about nothing, which is the failure mode of a detector
            # written from a single sample.
            WCHAN_LINE="wchan=unavailable"
            if [ -s "$WCH" ]; then
              WCHAN_LINE=$(awk '
                NF {
                  t++
                  if ($1 == "do_epoll_wait") e++
                  else if ($1 == "0") r++
                  else if ($1 ~ /^(folio_wait_bit|wait_on_page_bit|rq_qos_wait|io_schedule|wbt_wait|blk_mq_get_tag|jbd2_log_wait_commit|ext4_sync_file|file_write_and_wait_range)/) io++
                  else { o++; seen[$1]++ }
                }
                END {
                  if (t == 0) { printf "wchan=unreadable"; exit }
                  top = ""; topn = 0
                  for (k in seen) if (seen[k] > topn) { topn = seen[k]; top = k }
                  printf "wchan idle=%d run=%d io=%d/%d", e + 0, r + 0, io + 0, t
                  if (o > 0) printf " other=%d top=%s(%d)", o, top, topn
                }' "$WCH")
            fi

            OVER1=$(awk '{ for (i=1;i<=NF;i++) if ($i ~ /^>1s=/) { sub(/^>1s=/,"",$i); print $i + 0 } }' <<<"$STALL_LINE")
            case "$OVER1" in ""|*[!0-9]*) OVER1=0 ;; esac
            OVER250=$(awk '{ for (i=1;i<=NF;i++) if ($i ~ /^>250ms=/) { sub(/^>250ms=/,"",$i); print $i + 0 } }' <<<"$STALL_LINE")
            case "$OVER250" in ""|*[!0-9]*) OVER250=0 ;; esac
            IOBLOCK=$(awk 'NF && $1 ~ /^(folio_wait_bit|wait_on_page_bit|rq_qos_wait|io_schedule|wbt_wait|blk_mq_get_tag|jbd2_log_wait_commit|ext4_sync_file|file_write_and_wait_range)/ { c++ } END { print c + 0 }' "$WCH" 2>/dev/null || echo 0)
            case "$IOBLOCK" in ""|*[!0-9]*) IOBLOCK=0 ;; esac

            # WHY NOT io>=1. The bead's design says io "recurring with NO return
            # to do_epoll_wait", not "seen once". This host's 9.5G DB working set
            # no longer fits in page cache, so a single folio wait in 20 samples
            # during an ordinary sqlite read is unremarkable and carries no
            # user-visible cost. Warning on it would fire every few minutes, and
            # this file already records what that costs (the workstation-bcmi
            # note above): an operator who learns to skip the channel is worse
            # off than one with no channel, because the throttle then suppresses
            # the alert that mattered. 3 of 20 is "recurring"; 1 of 20 paired
            # with a measured slow request is corroborated. Note the io=0 seen on
            # a healthy pool was measured just after a reset, not under ordinary
            # daytime load, so these thresholds deserve revisiting with a week of
            # journal behind them.
            IO_STALL=0
            if [ "$IOBLOCK" -ge 3 ] || { [ "$IOBLOCK" -ge 1 ] && [ "$OVER250" -ge 1 ]; }; then
              IO_STALL=1
            fi

            if [ "$OVER1" -gt 0 ] || [ "$IO_STALL" -eq 1 ]; then
              echo "WARNING: opencode-serve@$PORT.service STALLING (not restarting — observability only): $STALL_LINE $WCHAN_LINE ioblock=$IOBLOCK"
            elif [ "$NFAIL" -gt 0 ]; then
              # Only serves that answered /global/health this pass are probed, so
              # an unanswered request here is new information rather than a
              # restatement of the liveness check. Distinct wording: this is not
              # a slow serve, it is a serve that stopped answering.
              echo "WARNING: opencode-serve@$PORT.service had $NFAIL unanswered request(s) during the stall probe (not restarting — observability only): $STALL_LINE $WCHAN_LINE"
            else
              echo "canary: opencode-serve@$PORT.service stall probe: $STALL_LINE $WCHAN_LINE"
            fi
          done

          # `if`, NOT `[ ... ] && rm -rf ...`. This is the last statement in the
          # script, so its status IS the unit's exit status, and a trailing `&&`
          # whose test is false exits 1 — marking opencode-serve-canary.service
          # FAILED on a run where nothing was wrong. Caught by the fixture tests,
          # which are the only runs where the test is false; production always
          # collects, so this would have been invisible here and would have
          # surfaced only if the mktemp branch ever changed.
          if [ "$STALL_COLLECT" = 1 ]; then
            rm -rf "$STALL_DIR"
          fi
        fi
      ''}";
    };
  };

  systemd.timers.opencode-serve-canary = {
    description = "Minutely OpenCode serve pool liveness canary";
    # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
    wantedBy = [ ];
    timerConfig = {
      OnCalendar = "minutely";
      AccuracySec = "15s";
    };
  };

  # ---------------------------------------------------------------------------
  # Plugin-load canary (E2). Bead workstation-5yox, step 2 of
  # docs/plans/2026-08-01-plugin-loader-hardening-roadmap.md; design in
  # docs/plans/2026-08-04-e2-plugin-canary-design.md.
  #
  # WHAT IT IS FOR: opencode's plugin loader can reject a plugin FILE and leave
  # the serve otherwise healthy, logging one ERROR line and nothing else. That
  # happened on 2026-07-30 and disabled shell-env.ts -- per-session KUBECONFIG
  # and all sops secret injection -- for ~32 hours before a human noticed. There
  # is no health check that would have caught it: /config/providers returned 200
  # the whole time, and upstream's user-visible plugin-error event is commented
  # out, so the log line is quite literally the only signal that exists.
  #
  # WHY BEFORE the loader patch (step 3): that patch makes the loader validate
  # and throw, which converts the LOUD failure shape (poisoned hooks array,
  # every request 500s, impossible to miss) into the QUIET one (one log line).
  # Shipping it without a detector would manufacture more 32-hour silences. This
  # unit is its prerequisite, not merely a cheaper alternative.
  #
  # TWO LEGS, and neither is a backup for the other -- they fail along different
  # axes. Nine plugin files load on this host:
  #   - Leg A (behavioural probe) sees ANY failure shape, including ones we have
  #     never met, but covers self-compact.js by name plus the host-wide LOUD
  #     symptom.
  #   - Leg B (log tail) sees only failures that emit the known string, but
  #     covers all nine -- including opencode-pigeon.ts and superpowers.js, which
  #     are mkOutOfStoreSymlinks into other repos' live checkouts and have NO
  #     build-time cover at all. They change on a `git pull` nobody here reviews.
  # Shared blind cell: a non-logging failure (e.g. an import-time throw, which
  # goes through publishPluginError with no logError) in one of the eight files
  # leg A does not probe. Step 3 closes it by making the loader log per-plugin.
  #
  # DETECT-ONLY. It never restarts anything: a restart cannot fix a bad plugin
  # file, and a restart loop here would fight opencode-serve-canary, whose
  # contract is restart-the-wedged. Separate unit for that reason.
  # ---------------------------------------------------------------------------
  systemd.services.opencode-plugin-canary = {
    description = "OpenCode plugin-load canary (detect-only; alerts via pigeon)";
    onFailure = [ "opencode-plugin-canary-failure.service" ];
    serviceConfig = {
      Type = "oneshot";
      # Runs as dev, not root: it reads dev's opencode log and dev-owned
      # /run/secrets/pigeon_daemon_auth_token (0400 dev), and needs no privilege
      # beyond that. StateDirectory is chowned to User.
      User = "dev";
      Group = "dev";
      StateDirectory = "opencode-plugin-canary";
      Nice = 19;
      IOSchedulingClass = "idle";
      ExecStart = "${pkgs.writeShellScript "opencode-plugin-canary" ''
        set -u
        # System-service PATH is minimal -- be explicit. gawk specifically: awk is
        # NOT in coreutils, and the library's partial-line rule depends on gawk's
        # RT variable.
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.gnused pkgs.curl pkgs.util-linux pkgs.jq ]}

        # Windowing, rotation, partial-line, plugin-key and probe-table logic,
        # with its own tests in `nix flake check` (check `plugin-canary`).
        source "${opencode-plugin-canary-sh}"

        # TEST SEAMS. The four values below are overridable so the whole script can
        # be exercised end to end against a scratch state dir, a scratch log, and a
        # stub alert sink -- which is how the roadmap's three controls are run. This
        # bead exists because a guard was verified as a module and never in the role
        # it actually plays; a canary with no seam can only be "verified" by reading
        # it, or by letting it page the on-call to prove it works. Defaults are
        # production, so the unit below passes none of them.
        STATE="''${PLUGIN_CANARY_STATE:-/var/lib/opencode-plugin-canary}"
        LOG="''${PLUGIN_CANARY_LOG:-/home/dev/.local/share/opencode/log/opencode.log}"
        ALERT="''${PLUGIN_CANARY_ALERT:-${driftAlert}}"

        LATCH="$STATE/latch"
        OFF_FILE="$STATE/logtail.state"

        # Latch key for the detector-degraded condition. Prefixed so the relatch
        # loop can tell it from a plugin name; `!` cannot appear in a plugin key,
        # which is sanitised to [A-Za-z0-9._-].
        OVERSIZE_KEY="!logtail-oversize"

        # Latch key for "the leg is reading nothing at all". Same `!` prefix and
        # same reason: it cannot collide with a sanitised plugin key.
        UNMEASURABLE_KEY="!logtail-unmeasurable"

        # 60 minutely passes. One inert pass is a transient stat failure; an hour
        # of them is a blind detector. Low enough to catch a repointed log before
        # a night of meaningless silence, high enough not to page on a boot race.
        # A seam so the behaviour suite can drive it without sleeping an hour.
        UNMEASURABLE_THRESHOLD="''${PLUGIN_CANARY_UNMEASURABLE_THRESHOLD:-60}"

        # Cloudbox runs the pool as SYSTEM units; devbox runs it as user units.
        # The alert text interpolates this, so each host tells the reader the
        # command that actually works there.
        POOL_RESTART_HINT="sudo systemctl restart opencode-serve-pool.target"

        # The FRONT DOOR, never an individual serve. Both probed routes are
        # global-ro and deliberately NOT poolSafe, so the door forwards them to the
        # anchor; see the notes in pkgs/opencode-frontdoor/src/routes.classification.ts.
        DOOR="''${PLUGIN_CANARY_DOOR:-http://127.0.0.1:4700}"

        # 7, matching opencode-serve-canary, and for its reason (workstation-g3iy):
        # the post-boot catalog/credential burn runs ~5-6 min, and /config/providers
        # IS the provider catalog, so it is legitimately unhealthy for minutes after
        # every restart. A threshold of 2-3 would page on routine restarts, and an
        # operator who learns to ignore this channel is worse than a missed alert.
        THRESHOLD=7

        mkdir -p "$LATCH"

        # PLUGIN_CANARY_LOCK_SKIP_BEFORE_STATE
        # Don't fight an in-flight reset-workspace: it stops and starts the pool
        # deliberately, so probes through that window mean nothing. This MUST come
        # before any state mutation -- in particular before the offset advances --
        # or error lines written during the reset get consumed unexamined. Shared,
        # non-blocking probe; the `flock <file> <cmd>` form execvp()s the command,
        # which fails on this minimal PATH and misreads as "lock held".
        if [ -e /tmp/reset-workspace.lock ]; then
          exec 9< /tmp/reset-workspace.lock
          if ! flock -n -s 9; then
            echo "reset-workspace in progress; skipping this run"
            exit 0
          fi
          exec 9<&-
        fi

        # =====================================================================
        # LEG A -- behavioural probe, level-triggered
        # =====================================================================
        TOOL_BODY="$(mktemp "$STATE/probe.XXXXXX")"
        CHUNK=""
        trap 'rm -f "$TOOL_BODY" ''${CHUNK:+"$CHUNK"}' EXIT

        TOOL_STATUS="$(curl -s -o "$TOOL_BODY" -w '%{http_code}' \
          --max-time 10 --connect-timeout 3 "$DOOR/experimental/tool/ids" 2>/dev/null || true)"
        PROV_STATUS="$(curl -s -o /dev/null -w '%{http_code}' \
          --max-time 20 --connect-timeout 3 "$DOOR/config/providers" 2>/dev/null || true)"

        # The `type == "array"` clause is load-bearing, not defensive noise: jq's
        # index() on a STRING does a substring search, so a body that is a bare JSON
        # string mentioning the tool would report present -- a false negative, in the
        # one direction that fails quiet. Every other malformed shape already reads
        # as absent and alerts.
        # self_compact_and_resume exists ONLY because self-compact.js loaded and its
        # `tool` hook registered. This is a real load-proof, and the only one
        # available over HTTP. Note what this is NOT: `opencode debug info` lists
        # CONFIGURED plugins and reports success for a file the loader rejected, so
        # it must never be substituted here as a "simplification".
        TOOL_PRESENT=no
        if [ "$TOOL_STATUS" = "200" ] \
          && jq -e 'type == "array" and index("self_compact_and_resume") != null' < "$TOOL_BODY" >/dev/null 2>&1; then
          TOOL_PRESENT=yes
        fi

        PROBE_ACTION="$(plugin_canary_probe_action "$TOOL_STATUS" "$TOOL_PRESENT" "$PROV_STATUS")"
        FAILS_FILE="$STATE/probe.fails"
        FAILS="$(cat "$FAILS_FILE" 2>/dev/null || echo 0)"
        # Written without a `'''` empty-string case pattern on purpose: inside a Nix
        # indented string a bare pair of single quotes terminates the string.
        if [ -z "$FAILS" ]; then FAILS=0; fi
        case "$FAILS" in *[!0-9]*) FAILS=0 ;; esac

        case "$PROBE_ACTION" in
          HEALTHY)
            rm -f "$FAILS_FILE" "$STATE/alert-probe"
            ;;
          SKIP)
            # Door or anchor unreachable. That is opencode-serve-canary's
            # jurisdiction and it already pages; alerting here too would make this
            # a duplicate pager for an unrelated fault. The counter is deliberately
            # NOT reset: a fault that alternates unreachable/broken is still a fault.
            echo "probe skipped (tool=$TOOL_STATUS providers=$PROV_STATUS): door or anchor not answering"
            ;;
          *)
            FAILS=$((FAILS + 1))
            printf '%s\n' "$FAILS" > "$FAILS_FILE"
            echo "probe FAILED ($PROBE_ACTION) $FAILS/$THRESHOLD (tool=$TOOL_STATUS present=$TOOL_PRESENT providers=$PROV_STATUS)"
            if [ "$FAILS" -ge "$THRESHOLD" ]; then
              case "$PROBE_ACTION" in
                ALERT:tool-missing)
                  PROBE_SIG="plugin-canary:tool-missing:self_compact_and_resume"
                  PROBE_TEXT="$(cat <<EOF
OpenCode plugin canary: self-compact.js is NOT loaded.

The anchor serve answers HTTP 200 but its tool list no longer contains
self_compact_and_resume, which exists only while that plugin is loaded. A plugin
file was almost certainly rejected at load time. Other plugins may be affected;
this is the one probe that can prove it.

Failed $FAILS consecutive passes (~$FAILS min).

Check:
  grep -hsE '^timestamp=[^ ]+ level=ERROR .*failed to load plugin' /home/dev/.local/share/opencode/log/opencode.log.1 /home/dev/.local/share/opencode/log/opencode.log | tail -5
  curl -s $DOOR/experimental/tool/ids | jq .
EOF
)"
                  ;;
                ALERT:providers-unhealthy)
                  PROBE_SIG="plugin-canary:providers-unhealthy"
                  PROBE_TEXT="$(cat <<EOF
OpenCode plugin canary: /config/providers is 500 through the door.

This is the exact symptom of the 2026-07-30 outage: a plugin factory returned a
non-hook value, the hooks array was poisoned, and every later hook iteration
threw -- so the serve loses its provider catalog and can run NO prompt at all.

Failed $FAILS consecutive passes (~$FAILS min).

Check:
  grep -hsE '^timestamp=[^ ]+ level=ERROR .*(failed to load plugin|hook)' /home/dev/.local/share/opencode/log/opencode.log.1 /home/dev/.local/share/opencode/log/opencode.log | tail -20
  curl -s -o /dev/null -w '%{http_code}\n' $DOOR/config/providers
EOF
)"
                  ;;
                *)
                  PROBE_SIG="plugin-canary:cannot-evaluate:''${PROBE_ACTION#CANNOT_EVALUATE:}"
                  PROBE_TEXT="$(cat <<EOF
OpenCode plugin canary CANNOT EVALUATE the behavioural leg ($PROBE_ACTION).

The door answered, but with a status this canary cannot interpret: tool route
$TOOL_STATUS, providers route $PROV_STATUS. Likely an upstream route change (the
/experimental namespace is unstable and opencode-patched bumps every 8h) or auth
drift. This is NOT a plugin failure report -- it means leg A is blind until fixed,
so treat it as a broken detector rather than a broken plugin.

Failed $FAILS consecutive passes (~$FAILS min).

Check:
  curl -s -o /dev/null -w '%{http_code}\n' $DOOR/experimental/tool/ids
  systemctl status opencode-frontdoor --no-pager | head -20
EOF
)"
                  ;;
              esac
              "$ALERT" "$STATE/alert-probe" "$PROBE_SIG" "$PROBE_TEXT" 3600 21600
            fi
            ;;
        esac

        # =====================================================================
        # LEG B -- log tail. Detection is EDGE, alerting is LEVEL.
        #
        # The body is in the shared library so devbox runs the SAME code rather
        # than a fork of it; see plugin_canary_run_logtail_leg there for the
        # latch-before-offset and relatch-every-pass invariants and why they
        # exist. Everything it needs is set above.
        # =====================================================================
        plugin_canary_run_logtail_leg

        # `ls | wc -l` rather than `find`: findutils is not on this unit's PATH, and
        # a canary whose own summary line errors every minute is training the reader
        # to skim its journal.
        echo "plugin canary pass complete (probe=$PROBE_ACTION latches=$(ls -1 "$LATCH" 2>/dev/null | wc -l))"
      ''}";
    };
  };

  systemd.timers.opencode-plugin-canary = {
    description = "Minutely OpenCode plugin-load canary";
    # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
    wantedBy = [ ];
    timerConfig = {
      OnCalendar = "minutely";
      AccuracySec = "15s";
    };
  };

  # The canary crashing is itself a silent failure -- the exact shape bead
  # workstation-5yox is about. This covers the script-dying half of "nothing
  # watches the watcher"; a masked TIMER is still invisible and is filed as a
  # follow-up.
  systemd.services.opencode-plugin-canary-failure = {
    description = "Alert that the OpenCode plugin-load canary itself failed";
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      StateDirectory = "opencode-plugin-canary";
      ExecStart = "${pkgs.writeShellScript "opencode-plugin-canary-failure" ''
        set -u
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq ]}
        ${driftAlert} /var/lib/opencode-plugin-canary/alert-canary-crashed \
          "plugin-canary:canary-crashed" \
          "OpenCode plugin canary FAILED TO RUN.

opencode-plugin-canary.service exited non-zero, so the plugin-load detector is
down. While it is down, a rejected plugin file produces no signal at all.

Check:
  systemctl status opencode-plugin-canary.service --no-pager
  journalctl -u opencode-plugin-canary.service -n 50 --no-pager" \
          3600 21600
      ''}";
    };
  };

  # =====================================================================
  # Home-manager drift canary (bead workstation-4ze8).
  #
  # LAYER 2 FOR workstation-h0mp. The stale-deploy gate refuses a switch that
  # would drop live commits, but it is deployed BY the thing it guards: every
  # `warn:` path in hm_gate_verdict, the HM_ALLOW_STALE_DEPLOY escape hatch, and
  # a gate that is itself un-deployed by the last-writer-wins race it exists to
  # prevent are all holes it cannot close. This unit is a NixOS SYSTEM unit
  # precisely because `home-manager switch` cannot remove one -- different
  # profile, different switch command. The alert path is out-of-channel for the
  # same reason: pigeon-daemon is a system unit too, so a bad home-manager
  # switch cannot silence the pager.
  #
  # WHAT IT DOES NOT DO, so nobody has to rediscover it:
  #   * It does not alert on "behind origin/main". There is no auto-switch on
  #     this host, so that is the permanent steady state; measured 2026-08-18,
  #     the originally-proposed path-glob predicate matched a commit that
  #     touched only flake.nix's checks and a devbox test file. That predicate
  #     was cut, not tuned.
  #   * It cannot see an ancestor-stale deploy that happened while it was not
  #     running. The transition detector is what sees that shape, and only live.
  #   * It does not check that declared files are still on disk (a hand-deleted
  #     plugin, a dangling mkOutOfStoreSymlink). That needs a different
  #     observable and is filed separately.
  #
  # NOT EVIDENCE OF TEST COVERAGE. The `nix flake check` entries prove the
  # predicates and the runner's glue against local fixtures. The existence of
  # this timer proves neither, and must never be cited as coverage for anything.
  # =====================================================================
  systemd.services.hm-deploy-canary = {
    description = "home-manager stale-deploy drift canary (detect-only; alerts via pigeon)";
    onFailure = [ "hm-deploy-canary-failure.service" ];
    path = [ pkgs.git pkgs.coreutils pkgs.gnugrep pkgs.gnused ];
    serviceConfig = {
      Type = "oneshot";
      # ROOT, deliberately, and this is the one place the choice is not
      # cosmetic. /home/dev is 0700 (verified), so a dedicated canary user
      # cannot stat the beacon at all -- it would report "beacon absent" on
      # every pass forever, and the reflex fix for that is to skip when
      # unreadable, which is the fail-open posture of em-drift-detector.nix that
      # this bead exists to avoid. User=dev is also wrong: StateDirectory is
      # chowned to User, so the transition history would become writable by the
      # very agents the canary polices.
      User = "root";
      StateDirectory = "hm-deploy-canary";
      StateDirectoryMode = "0700";
      Nice = 19;
      IOSchedulingClass = "idle";
      # The mirror is the canary's OWN clone. It must never fetch into
      # /home/dev/projects/workstation: that checkout is shared by ~15 agent
      # sessions, and a canary that mutates the thing it observes is a hazard,
      # not a detector.
      ExecStartPre = "${pkgs.writeShellScript "hm-deploy-canary-init" ''
        set -u
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.git ]}
        REPO=/var/lib/hm-deploy-canary/repo
        if [ ! -e "$REPO/HEAD" ]; then
          git init --quiet --bare "$REPO"
          git -C "$REPO" remote add origin https://github.com/johnnymo87/workstation.git
        fi
      ''}";
      ExecStart = "${hmCanaryRunner}";
      Environment = [
        "HM_CANARY_GATE_LIB=${hmGateLib}"
        "HM_CANARY_LIB=${hmCanaryLib}"
        "HM_CANARY_ALERT=${driftAlert}"
      ];
    };
  };

  systemd.timers.hm-deploy-canary = {
    description = "Drift canary for the home-manager deploy beacon";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # 10 minutes, not the plugin canary's minutely. Measured deploy cadence on
      # 2026-08-18: 5 switches across ~17h, minimum gap 23 minutes. Minutely
      # would be pure waste; hourly would be a one-hour blind window on a
      # fleet-wide regression. The network fetch is throttled separately inside
      # the runner (default hourly), so a 10-minute pass is nearly free.
      OnBootSec = "3min";
      OnUnitActiveSec = "10min";
      AccuracySec = "1min";
      RandomizedDelaySec = "30s";
    };
  };

  # The canary dying is itself a silent failure -- the same "nothing watches the
  # watcher" shape as the plugin canary's failure unit.
  systemd.services.hm-deploy-canary-failure = {
    description = "Alert that the home-manager drift canary itself failed";
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      StateDirectory = "hm-deploy-canary-failure";
      ExecStart = "${pkgs.writeShellScript "hm-deploy-canary-failure" ''
        set -u
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq ]}
        ${driftAlert} /var/lib/hm-deploy-canary-failure/alert-canary-crashed           "hm-canary:canary-crashed"           "The home-manager drift canary FAILED TO RUN.

hm-deploy-canary.service exited non-zero, so the second layer of the stale-deploy
guard is down. While it is down, a switch that drops live configuration is
detected only by the activation gate -- which is exactly the layer that cannot
cover its own holes.

Check:
  systemctl status hm-deploy-canary.service --no-pager
  journalctl -u hm-deploy-canary.service -n 50 --no-pager"           3600 21600
      ''}";
    };
  };

  # Phantom-busy sweeper (workstation-s5gl; step 1 of
  # docs/plans/2026-08-01-cloudbox-serve-reliability-roadmap.md). Ported from
  # devbox (users/dev/home.devbox.nix:1312-1358, workstation-utnw).
  #
  # WHAT IT FIXES. When a serve dies uncleanly (canary SIGKILL, OOM, hard
  # reboot) its in-flight assistant messages are never finalized:
  # `data.time.completed` stays NULL, so every TUI that (re)loads the session
  # renders the "working" shimmer forever — observed burning ~1 CPU core per TUI
  # in a GC storm for hours. Cloudbox had 303 such rows and no sweeper.
  #
  # TWO GATES, and the second one is the whole design:
  #   (a) role=assistant, no time.completed, no error, row untouched >30min (a
  #       streaming turn bumps time_updated on every part append; 30min leaves
  #       headroom for long silent tool calls);
  #   (b) created BEFORE the oldest currently-running pool serve booted.
  # Gate (b) exists because of the 2026-07-05 incident: a row younger than all
  # live serves may belong to a fiber that is alive-but-blocked in a serve's
  # memory. DB-finalizing those does NOT free the session (the in-memory runner
  # still holds the turn) and lies to observers until the serve's own completion
  # write lands over ours. Gate (b) is structurally immune to the stalled-but-
  # alive class: any row a pool serve is executing was created by that serve,
  # hence after its boot, hence after CUTOFF = min(boot). A stall of any length
  # cannot push it below the line.
  #
  # WHY SYSTEM SCOPE, WHEN DEVBOX'S IS A USER UNIT. Cloudbox's serves are system
  # units (User=dev), devbox's are user units. Discovery must therefore query the
  # system bus, and a `systemctl --user` copy-paste finds nothing here — which
  # would silently collapse gate (b) (see the fail-closed handling below). Same
  # scope as the discovery target means one bus and one deploy for the sweeper
  # and the units it reads, and a pool resize in this file lands in the same
  # diff. The earlier "a system unit would create root-owned -wal/-shm" argument
  # was wrong: User=dev applies here exactly as it does to the serves, whose WAL
  # is dev-owned today. No hardening (ProtectHome=true would hide the DB).
  #
  # KNOWN RESIDUAL (do not file as a bug): CUTOFF is the min over the pool, so an
  # intraday single-member kill orphans rows younger than the *other* members'
  # boots, which stay invisible until 03:00 bounces the whole pool via
  # opencode-serve-pool.target and resets every boot epoch. The backlog and the
  # drained-pool case sweep immediately; a fresh intraday orphan can shimmer
  # until ~03:05. Fixing that needs per-session owner attribution (the routing DB
  # has leases) and is deliberately out of scope here.
  systemd.services.opencode-phantom-busy-sweeper = {
    description = "Finalize orphaned in-flight opencode messages (phantom busy)";
    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      ExecStart = "${pkgs.writeShellScript "opencode-phantom-busy-sweeper" ''
        set -u
        # System-service PATH is minimal — be explicit. No procps: boot times come
        # from systemd, not `ps` (see DISCOVERY below).
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.sqlite pkgs.systemd pkgs.gawk ]}

        # Hardcoded, NOT "$HOME": a system unit with User= does not reliably set
        # HOME (the serve template sets it explicitly for the same reason).
        #
        # OPENCODE_SWEEPER_DB is a TEST SEAM, not configuration. The unit sets no
        # Environment=, so production is byte-identical to the old hardcoded path;
        # it exists so the test harness can exercise THIS script against scratch
        # databases instead of re-implementing (and thereby not testing) its logic.
        DB=''${OPENCODE_SWEEPER_DB:-/home/dev/.local/share/opencode/opencode.db}

        DRY=0
        [ "''${1:-}" = "--dry-run" ] && DRY=1

        # An unrecognised argument must not silently perform a WET sweep. This
        # script is now run by hand often enough (test harness, manual probes)
        # that `--dryrun` or `-n` is a realistic typo, and the wrong outcome of
        # that typo is destructive.
        if [ $# -gt 0 ] && [ "$1" != "--dry-run" ]; then
          echo "sweeper: unknown argument '$1' (only --dry-run is accepted) — refusing to run"
          exit 1
        fi

        # Fail closed, not `exit 0`: the path is hardcoded, so a typo here would
        # otherwise be a permanently silent success.
        if [ ! -f "$DB" ]; then
          echo "sweeper: DB not found at $DB — refusing to run"
          exit 1
        fi

        # DISCOVERY. Two independent guards, covering opposite drift directions:
        #   - the EXPECTED list is generated from users/dev/serve-pool.nix, so a
        #     renamed/removed template is caught (LoadState != loaded -> exit 1)
        #     rather than silently matching nothing;
        #   - the running GLOB additionally catches a STRAY instance still
        #     running after its port was dropped from serve-pool.nix (nothing
        #     stops it until 03:00). Its rows must keep protecting themselves.
        # CUTOFF is the min over the union. Boot epochs come from systemd's
        # ActiveEnterTimestamp rather than MainPID+`ps etimes`: no pid race (a pid
        # exiting between the two calls would silently skip a unit and LOOSEN the
        # gate), and truncation rounds the cutoff earlier (conservative) instead
        # of later. Note `systemctl show` exits 0 even for a not-found unit, so
        # LoadState must be checked explicitly — the exit code proves nothing.
        EXPECTED="${lib.concatMapStringsSep " " (p: "opencode-serve@${toString p}.service") servePool.ports}"

        # Note the exit status is checked on `systemctl` ALONE. Piping straight
        # into awk would mask a systemctl failure behind awk's happy exit 0 —
        # the same shape of silent degradation this whole port exists to remove.
        if ! RAW=$(systemctl list-units 'opencode-serve@*.service' --no-legend --plain --state=active); then
          echo "sweeper: systemctl list-units failed — refusing to run"
          exit 1
        fi
        STRAYS=$(printf '%s\n' "$RAW" | awk '{print $1}')

        # awk 'NF' drops blank lines; grep is deliberately NOT on the PATH above.
        UNITS=$(printf '%s\n%s\n' "$EXPECTED" "$STRAYS" | tr ' ' '\n' | awk 'NF' | sort -u)

        NOW=$(date +%s)
        ACTIVE=0
        OLDEST=""
        # Comma-joined, pre-quoted SQL list of the InvocationIDs of every ACTIVE
        # pool unit — the identities a stamped row may name and still be considered
        # owned by a living process. Empty until the discovery loop fills it.
        LIVE_IDS=""
        for u in $UNITS; do
          state=$(systemctl show "$u" --timestamp=unix -p LoadState,ActiveState,ActiveEnterTimestamp,InvocationID)
          ls_=$(printf '%s\n' "$state" | awk -F= '/^LoadState=/{print $2}')
          as_=$(printf '%s\n' "$state" | awk -F= '/^ActiveState=/{print $2}')
          ts_=$(printf '%s\n' "$state" | awk -F= '/^ActiveEnterTimestamp=/{print $2}')
          # NOTE the properties are extracted BY NAME, not positionally. `systemctl
          # show --value -p A -p B` returns values in SYSTEMD's property order, not
          # the order requested, so a positional read silently transposes fields —
          # that mistake reported a 32-hex InvocationID as a pid while measuring
          # this very feature. Name-keyed awk is immune.
          iv_=$(printf '%s\n' "$state" | awk -F= '/^InvocationID=/{print $2}')

          # An EXPECTED unit that is not loaded means the template was renamed or
          # the pool definition drifted. Fail closed: a permissive sweep is the
          # loot-incident class.
          case " $EXPECTED " in
            *" $u "*)
              if [ "$ls_" != "loaded" ]; then
                echo "sweeper: $u LoadState=$ls_ (expected loaded) — refusing to run"
                exit 1
              fi
              ;;
          esac

          [ "$as_" = "active" ] || continue

          # ANY active unit whose boot epoch will not parse is fatal. Skipping it
          # would raise CUTOFF if it happened to be the oldest member, which is
          # exactly the permissive failure gate (b) exists to prevent.
          epoch=''${ts_#@}
          case "$epoch" in
            ""|*[!0-9]*)
              echo "sweeper: $u is active but ActiveEnterTimestamp=''${ts_:-<empty>} — refusing to run"
              exit 1
              ;;
          esac

          # Same fail-closed logic as the epoch, for the same reason. An ACTIVE unit
          # with no usable InvocationID cannot be represented in LIVE_IDS, so a row
          # stamped by it would look dead and the stamped gate would abort a live
          # turn. systemd reports an empty InvocationID for INACTIVE units, which is
          # why this sits after the `active` filter. Format is 32 lowercase hex; it
          # is validated here rather than at interpolation time because this is the
          # only place that knows which unit produced it.
          case "$iv_" in
            "" | *[!0-9a-f]* )
              echo "sweeper: $u is active but InvocationID=''${iv_:-<empty>} — refusing to run"
              exit 1
              ;;
          esac
          if [ ''${#iv_} -ne 32 ]; then
            echo "sweeper: $u InvocationID=$iv_ is not 32 hex chars — refusing to run"
            exit 1
          fi

          ACTIVE=$(( ACTIVE + 1 ))
          [ -n "$OLDEST" ] && [ "$OLDEST" -le "$epoch" ] || OLDEST=$epoch
          # Pre-quoted and comma-joined for direct interpolation into SQL, the same
          # shape the candidate chunker builds. Safe to interpolate because the
          # validation above proves each id is 32 chars of [0-9a-f] — it cannot
          # contain a quote, a comma or a newline.
          LIVE_IDS="''${LIVE_IDS:+$LIVE_IDS,}'$iv_'"
          [ "$DRY" = 1 ] && echo "sweeper: $u active since $epoch invocation $iv_"
        done

        # No live pool serve -> no live-owner risk at all (a drained pool is the
        # one case where sweeping everything stale is maximally correct). This is
        # deliberately distinct from the discovery failures above, which exit 1.
        if [ "$ACTIVE" -eq 0 ]; then
          CUTOFF=$NOW
        else
          CUTOFF=$OLDEST
        fi
        echo "sweeper: db=$DB active=$ACTIVE cutoff=$CUTOFF now=$NOW dry=$DRY"

        # THE FINALIZATION GATE (bead workstation-63wo), built once here and
        # interpolated verbatim into BOTH phases so they cannot drift apart —
        # phase 2's copy is the race protection, and a gate that lived in only one
        # of them would either finalize rows phase 2 rejects (silently doing
        # nothing, the harmless direction) or, far worse, write rows phase 1 never
        # vetted.
        #
        # Since opencode-patched 1.17.13.9 a pool serve stamps its systemd
        # InvocationID into every assistant row it writes, so the question that
        # actually matters — is the process that CREATED this row still alive? — is
        # answerable directly. CUTOFF is only ever a proxy for it.
        #
        # Each branch is CONJUNCTIVE, and the shape is load-bearing:
        #
        #   stamped rows are judged ONLY by the stamp. Never finalized for merely
        #   being older than CUTOFF. The disjunctive form (created < CUTOFF OR
        #   stamp-dead) reads identically on every normal row and differs on
        #   exactly one: a row whose stamp says its writer is ALIVE that also
        #   predates CUTOFF. Normally unreachable — a live serve's rows postdate
        #   its own start — but clock skew or a restored/copied DB produces it, and
        #   the disjunctive form aborts that live turn. Test T8j.
        #
        #   unstamped rows keep the old min-over-pool behaviour unchanged. These
        #   are rows written by something that is NOT a pool serve (the write side
        #   stamps only inside an opencode-serve@<port>.service cgroup, so a
        #   hand-started `opencode serve` writes none) plus everything from before
        #   1.17.13.9. Absence of a stamp is therefore not evidence of death, and
        #   must not be treated as such.
        #
        # A STAMP IS ONLY EVIDENCE OF DEATH IF IT IS SHAPED LIKE AN InvocationID.
        # The live side of the comparison is validated hard (32 lowercase hex, or
        # the run aborts); without this the ROW side would be trusted absolutely,
        # and "not string-equal to any live id" would silently include every
        # malformed value — empty string, JSON null rendered as text, a dashed
        # UUID. Those are not evidence that anything died.
        #
        # This matters because the stamp's format is a CROSS-REPO CONTRACT: it is
        # produced by opencode-patched, which auto-updates every 8 hours. A patch
        # that fails to apply degrades safely (no stamp at all -> conservative
        # branch), but one that applies while rendering the id differently — dashed
        # UUIDs, a restructured $.serve — would make every LIVE row stop matching,
        # and every turn quiet for 30 minutes would be aborted. That is the one
        # mass-casualty failure this script can produce. A shape check turns it
        # into a silent fallback to the old CUTOFF behaviour instead.
        IV="json_extract(data, '\$.serve.invocationId')"
        STAMPED="($IV IS NOT NULL AND length($IV) = 32 AND $IV NOT GLOB '*[^0-9a-f]*')"

        # NOT $STAMPED is a safe negation: `IS NOT NULL` yields 0/1 and never NULL,
        # so the AND-chain is 0 rather than NULL for an absent stamp and the two
        # branches stay exhaustive AND disjoint. Every row is judged by exactly one
        # of them — an unrecognisable stamp is swept by the old CUTOFF rule, not
        # stranded forever between the two.
        #
        # LIVE_IDS empty means no active pool serve at all, where CUTOFF was
        # already set to NOW and sweeping everything stale is maximally correct.
        # It also cannot be interpolated: `NOT IN ()` is a SQL syntax error, which
        # would fail the run closed but noisily, every five minutes, precisely when
        # the pool is down. The pool is up in every test environment, so this
        # branch is unreachable from the harness and is kept trivially simple.
        if [ -n "$LIVE_IDS" ]; then
          GATE="(
                 (NOT $STAMPED
                  AND json_extract(data, '\$.time.created') < $CUTOFF * 1000)
              OR ($STAMPED AND $IV NOT IN ($LIVE_IDS))
               )"
        else
          GATE="(json_extract(data, '\$.time.created') < $CUTOFF * 1000)"
        fi

        # PHASE 0 — ensure the partial index phase 1 depends on (bead
        # workstation-o5s1.2).
        #
        # MEASURED 2026-09-15: every run read 3.4-4.2 GB from disk, burned
        # 11.5-17.0s CPU and peaked at 1.4-1.8G RSS, to find 0 candidates —
        # because the phase 1 predicate is three json_extract() terms that no
        # index could serve, so it full-scanned the 4GB message table every five
        # minutes. Runs of 5m16 and 7m05 exceeded the 5-minute timer and chained
        # back-to-back. On a host whose page cache had been squeezed to 3.6G that
        # scan was entirely disk, queued behind bazel.
        #
        # The fix is selectivity, and it is enormous: of 587,482 message rows,
        # 21 satisfy role=assistant AND no completed AND no error. A PARTIAL
        # index over exactly that predicate, keyed on time_updated, turns the
        # scan into a range search over a near-empty index.
        #
        # WHAT IT COSTS THE WRITE PATH, since that path belongs to the serves and
        # not to us. Every INSERT/UPDATE of a message row now evaluates the three
        # json_extract() terms to decide whether the row belongs in the index —
        # measured at 3-5us per row over 20k inserts/updates of ~4KB rows, which
        # is noise next to rewriting the row itself. The part worth stating is
        # not the cost but the COUPLING: a partial index whose predicate calls
        # json_extract() turns malformed `data` into a write ERROR rather than a
        # quietly-stored bad row. That is unreachable today — drizzle's
        # text({mode:"json"}) always stringifies, and the index building over all
        # 587,482 existing rows proves none are malformed — but it is a
        # constraint this repo has placed on a write path owned by another one,
        # and a future writer that bypasses drizzle would meet it.
        #
        # THE QUERY TEXT IS DELIBERATELY UNCHANGED. SQLite uses a partial index
        # when the query's WHERE clause provably implies the index's, which it
        # does here by term-for-term expression equality. So nothing about the
        # gate, its two branches, or its safety argument moves — every test in
        # hosts/cloudbox/test-phantom-busy-sweeper.sh keeps pinning exactly what
        # it pinned before. The corollary is the hazard: an edit that merely
        # RESHAPES one of those three terms (reordering the operands of a
        # comparison, hoisting a json_extract into a subexpression) silently
        # stops implying the index WHERE, the plan reverts to SCAN, and the 4GB
        # read comes back with no test failing and no log line changing. T10
        # asserts the plan itself for that reason.
        #
        # WHY IT LIVES HERE rather than in an ExecStartPre or a one-shot: the
        # index is not part of opencode's own schema, so a drizzle migration that
        # rebuilds the message table drops it, and there is nothing to notice.
        # Making the consumer responsible for its own index means the next run
        # restores it. It also keeps the test harness — which runs THIS script
        # against scratch databases — exercising the real thing.
        #
        # EXISTENCE IS PROBED READ-ONLY, and the probe is also what reads the
        # stored definition (see the drift check below). `CREATE INDEX IF NOT
        # EXISTS` against an index that already exists turns out NOT to take the
        # write lock at all — verified against a connection holding BEGIN
        # IMMEDIATE, it succeeds with .timeout 0 — so the read-only probe is
        # belt-and-braces on phase 1's no-write-lock invariant (bead
        # workstation-yvxh) rather than the thing that establishes it. It earns
        # its place by making the MISSING case a decision instead of an action.
        #
        # THE BUILD IS THE DANGEROUS PART, AND THIS SCRIPT WILL NOT DO IT
        # UNATTENDED ON A LIVE HOST. CREATE INDEX holds the write lock across a
        # full scan of the message table: measured 3.764s against the production
        # DB with a warm page cache and no load. The serves' busy_timeout is 5s.
        # That margin only exists warm — the very runs this bead is about took
        # 4.5s to 7m05 doing a comparable scan cold and under I/O contention, and
        # at those durations every in-flight turn takes "database is locked".
        # That is precisely the 2026-08-02 incident (workstation-yvxh) that phase
        # 1's read-only connection was introduced to end, and building the index
        # from a five-minute timer would reintroduce it through the back door.
        #
        # So the build is gated on being safe BY CONSTRUCTION — no live serve to
        # block, or a DB small enough that the scan cannot approach the timeout —
        # and otherwise the script reports and hands the operator the statement.
        # The production index was built exactly that way: by hand, during a
        # window verified write-quiet by watching opencode.db-wal hold a constant
        # size for 60s.
        #
        # AN EARLIER VERSION OF THIS COMMENT CLAIMED the unattended branch was
        # safe because it only fires "after a migration rebuilt the table, when
        # the table is new and small". That was false and worth recording: a
        # drizzle table rebuild copies every row forward (__new_message plus
        # INSERT ... SELECT), so the scan is the full 587k rows. A restored or
        # copied DB lands in the same branch for the same reason.
        IDX=message_phantom_busy_idx
        IDX_BODY="$IDX ON message(time_updated)
          WHERE json_extract(data, '\$.role') = 'assistant'
            AND json_extract(data, '\$.time.completed') IS NULL
            AND json_extract(data, '\$.error') IS NULL"
        IDX_SQL="CREATE INDEX IF NOT EXISTS $IDX_BODY;"

        # sqlite stores a CREATE statement verbatim EXCEPT that it drops
        # `IF NOT EXISTS` and the trailing semicolon, so the expected stored text
        # is derivable rather than restated (verified byte-for-byte against the
        # production index).
        IDX_EXPECT="CREATE INDEX $IDX_BODY"

        # COMPARED ON WHITESPACE-NORMALISED TEXT, because "verbatim" makes the
        # naive comparison absurdly brittle: reindenting this nix file would
        # change IDX_EXPECT while every deployed index kept the old text, and
        # every sweeper run on every host would start reporting drift that does
        # not exist. Caught by the test comparing the harness's index against one
        # the shipped script built, which differed by leading spaces alone.
        # Normalising keeps the check aimed at the predicate, which is the actual
        # contract, and blind to layout, which is not.
        normsql() {
          printf '%s\n' "$1" | awk '{ $1=$1; printf "%s%s", sep, $0; sep=" " }'
        }

        if ! IDX_HAVE=$(sqlite3 -init /dev/null -list -noheader -cmd ".timeout 10000" "file:$DB?mode=ro" "
          SELECT sql FROM sqlite_master WHERE type='index' AND name='$IDX';
        "); then
          # Not fatal, and not silent. If sqlite_master is unreadable the
          # candidate query below is about to fail too, and it IS fatal there.
          # Claiming the index is present is the conservative lie: it costs a
          # slow scan, where the other direction costs a write-lock build.
          echo "sweeper: could not probe for $IDX — continuing without it (the scan will be slow)"
          IDX_HAVE="$IDX_EXPECT"
        fi

        if [ -z "$IDX_HAVE" ]; then
          # DB_BYTES gates the small-DB carve-out. A fresh install self-heals;
          # anything of consequential size waits for a human. 256 MiB is chosen
          # so the scan is ~0.2s at the measured throughput — two orders of
          # magnitude inside the busy_timeout, not one.
          DB_BYTES=$(stat -c%s "$DB" 2>/dev/null || echo 0)
          case "$DB_BYTES" in ""|*[!0-9]*) DB_BYTES=0 ;; esac

          if [ "$DRY" = 1 ]; then
            # --dry-run must not write, and a build is the largest write this
            # script can perform. An operator reaching for the "safe" flag to
            # probe an unfamiliar DB is exactly who must not trigger it.
            echo "sweeper: $IDX is MISSING — dry run, NOT building it. Statement: $IDX_SQL"
          elif [ "$ACTIVE" -gt 0 ] && [ "$DB_BYTES" -gt 268435456 ]; then
            echo "sweeper: $IDX is MISSING, $ACTIVE serve(s) are live and the DB is $DB_BYTES bytes — REFUSING to build it here. Building takes the write lock across a full scan and would stall every in-flight turn (bead workstation-yvxh). Build it by hand in a write-quiet window (watch opencode.db-wal hold a constant size): $IDX_SQL"
          else
            echo "sweeper: $IDX is MISSING and building is safe here (active serves: $ACTIVE, db bytes: $DB_BYTES) — building it now"
            if sqlite3 -init /dev/null -cmd ".timeout 10000" "$DB" "$IDX_SQL"; then
              echo "sweeper: $IDX built"
            else
              # Retrying every five minutes is acceptable ONLY because this
              # branch is already gated to the drained-pool or small-DB case. A
              # permanently failing build (one non-JSON `data` row is enough)
              # would otherwise be a write-lock full scan on a loop forever.
              echo "sweeper: $IDX build FAILED — continuing with a full scan (slow but correct)"
            fi
          fi
        elif [ "$(normsql "$IDX_HAVE")" != "$(normsql "$IDX_EXPECT")" ]; then
          # DEFINITION DRIFT. The probe keys on the NAME, so an index whose
          # predicate no longer matches this script's would sit there forever
          # looking present while phase 1 quietly reverts to a full scan — the
          # name is not the contract, the predicate is. Reported rather than
          # repaired: fixing it means DROP plus a rebuild, i.e. the write lock
          # across a full scan, which is the operation this script has just
          # finished refusing to perform unattended.
          echo "sweeper: $IDX EXISTS BUT ITS DEFINITION HAS DRIFTED from this script's — phase 1 may be full-scanning. Drop it and rebuild by hand in a write-quiet window. Found: $IDX_HAVE"
        fi

        # PHASE 1 — find candidates on a READ-ONLY connection.
        #
        # The scan itself was never the problem; holding the WAL write lock
        # while doing it was. SQLite takes that lock at the START of a write
        # statement and holds it for the statement's entire duration EVEN WHEN
        # IT MATCHES 0 ROWS — which is every run in practice (173/173 finalized
        # nothing between 2026-08-01 and 2026-08-03, each still holding the lock
        # ~1.9s, ~288 stalls/day against the serves' 5s busy_timeout). On
        # 2026-08-02 16:05 a cold-cache run held it 17.8s, blew that budget
        # twice, and killed a live turn — stranding exactly the kind of orphan
        # row this sweeper exists to clean up. Bead workstation-yvxh.
        #
        # A read-only connection takes no write lock, so this scan no longer
        # touches the serves. (mode=ro can still create/recover the -shm, which
        # needs a writable DIRECTORY — dev has one. It cannot write the DB.)
        #
        # The predicate is byte-identical to devbox's, including
        # json_extract(data,'$.time.created') where the indexed-looking
        # time_created column would do. They never disagree (verified 360314/
        # 360314 rows), and the choice is now moot for cost: neither variant can
        # be served by (session_id, time_created, id) — this query has no session
        # filter and the table has never been ANALYZEd, so there are no
        # sqlite_stat1 rows for a skip-scan to be costed against — and the
        # selectivity instead comes from the phase 0 partial index. Parity with
        # the month-proven devbox script therefore still costs nothing.
        # Phase 2 repeats it verbatim so the two phases cannot drift apart.
        #
        # DO NOT RESHAPE THE THREE role/completed/error TERMS. They are what makes
        # the phase 0 partial index applicable; see the hazard note there.
        #
        # `-cmd ".timeout N"`, not `PRAGMA busy_timeout=N;`: the pragma RETURNS A
        # ROW, so the old script has been logging a bare "10000" line to the
        # journal every five minutes since it was deployed. Harmless when the
        # output was only ever read by a human; fatal here, where that line would
        # be parsed as a candidate id. The dot-command sets the same timeout
        # silently.
        #
        # `-init /dev/null -list -noheader` for the same reason: phase 1's output
        # format is now load-bearing (it is parsed into a SQL id list), so it is
        # pinned explicitly rather than left to the CLI's defaults, a stray
        # ~/.sqliterc, or a future sqlite bump. Verified that sqlite 3.50.4 does
        # not read an rc file non-interactively — this keeps that true by
        # construction instead of by version.
        if ! CANDIDATES=$(sqlite3 -init /dev/null -list -noheader -cmd ".timeout 10000" "file:$DB?mode=ro" "
          SELECT id FROM message
          WHERE json_extract(data, '\$.role') = 'assistant'
            AND json_extract(data, '\$.time.completed') IS NULL
            AND json_extract(data, '\$.error') IS NULL
            AND time_updated < (strftime('%s','now') - 1800) * 1000
            AND $GATE;
        "); then
          # A failed probe must never be indistinguishable from "nothing to do".
          echo "sweeper: candidate query failed — refusing to run"
          exit 1
        fi

        # These ids get interpolated into a write statement below. They come
        # from our own database, but "our own database" is precisely the thing
        # whose contents we cannot assume when the next step is destructive, so
        # anything that is not shaped like an opencode message id stops the run.
        # This also guarantees the line-oriented chunking below can never be
        # confused by an id containing a newline.
        if ! printf '%s\n' "$CANDIDATES" | awk 'NF && !/^[A-Za-z0-9_.:-]+$/ { exit 1 }'; then
          echo "sweeper: candidate id failed validation — refusing to write"
          exit 1
        fi

        N=$(printf '%s\n' "$CANDIDATES" | awk 'NF' | wc -l)

        # MARGINAL-GAIN ATTRIBUTION — REPORTING ONLY (bead workstation-63wo).
        #
        # The gate above is now ARMED, so this no longer counts hypothetical rows;
        # it counts how many of the candidates just found would NOT have been found
        # by the old min-over-pool gate alone. That is `created >= CUTOFF AND
        # stamped AND not live` — a strict subset of the gate's stamped branch, the
        # part that only arming can reach. Stamped-dead rows OLDER than CUTOFF are
        # excluded on purpose: the old gate caught those already, and counting them
        # would overstate the gain (test T8g).
        #
        # Kept because it is the only number that says what arming actually does,
        # and it costs nothing new — this query already ran every five minutes
        # throughout the shadow period. Renamed from "shadow" in the same change
        # that armed the gate: a line still reading "would be finalized" after the
        # rows are genuinely being finalized is an instrument that lies, which is a
        # worse failure than having no instrument.
        #
        # The 30-minute silence requirement is deliberately kept in the gate — it is
        # the blast-radius cap, and a stamp is not a licence to skip it.
        #
        # This is now purely descriptive: it reports on a decision already made by
        # the gate above and can no longer change what gets written. Its failure is
        # therefore NOT fatal — the sweep proceeds — but it is still reported IN the
        # line rather than beside it, because zeros-because-nothing-happened and
        # zeros-because-the-query-broke look identical to anything grepping for it.
        # A COUNT(*) is used rather than an id list precisely because phase 1's
        # single-bare-id output format is load-bearing for the validation above.
        ATTRIB=0
        ATTRIB_OK=1
        if [ -n "$LIVE_IDS" ]; then
          if ! ATTRIB=$(sqlite3 -init /dev/null -list -noheader -cmd ".timeout 10000" "file:$DB?mode=ro" "
            SELECT COUNT(*) FROM message
            WHERE json_extract(data, '\$.role') = 'assistant'
              AND json_extract(data, '\$.time.completed') IS NULL
              AND json_extract(data, '\$.error') IS NULL
              AND time_updated < (strftime('%s','now') - 1800) * 1000
              AND json_extract(data, '\$.time.created') >= $CUTOFF * 1000
              AND $STAMPED AND $IV NOT IN ($LIVE_IDS);
          "); then
            ATTRIB_OK=0
          fi
          # Non-numeric output is its own failure, and used to be swallowed with no
          # log line at all — the most invisible variant of the problem above.
          case "$ATTRIB" in ""|*[!0-9]*) ATTRIB_OK=0 ;; esac
        fi
        if [ -z "$LIVE_IDS" ]; then
          # Distinct wording on purpose: with no active serve there is nothing to
          # compare stamps against, so the gate fell back to CUTOFF-only. Printing
          # the usual "0 row(s)" here would read as a measurement of zero rather
          # than as a skipped comparison.
          echo "sweeper: stamped-gate ARMED: no active pool serve — stamp comparison skipped, CUTOFF-only sweep (not a zero measurement)"
        elif [ "$ATTRIB_OK" = 1 ]; then
          echo "sweeper: stamped-gate ARMED: $ATTRIB row(s) in this sweep are reachable only via the stamp (live invocations: $LIVE_IDS)"
        else
          echo "sweeper: stamped-gate ARMED: attribution count FAILED — do NOT read this run as a zero (finalization is unaffected)"
        fi

        if [ "$DRY" = 1 ]; then
          echo "sweeper: would finalize $N orphaned message(s) (cutoff=$CUTOFF)"
          exit 0
        fi

        # THE POINT OF ALL THIS: the overwhelmingly common case now ends here,
        # having taken no write lock at all. Said out loud in the log so the
        # behaviour is observable in `journalctl -u
        # opencode-phantom-busy-sweeper`, and so a no-op run is distinguishable
        # from a writing one. Keeps the "finalized N orphaned message(s)"
        # prefix the old script logged, which existing greps rely on.
        if [ "$N" -eq 0 ]; then
          echo "sweeper: finalized 0 orphaned message(s) (cutoff=$CUTOFF) — no candidates, no write lock taken"
          exit 0
        fi

        # PHASE 2 — targeted writes, chunked.
        #
        # Each chunk is its own autocommit transaction resolved through the id
        # primary-key index (EXPLAIN QUERY PLAN: `SEARCH message USING INDEX
        # sqlite_autoindex_message_1 (id=?)`, against `SCAN message` for the old
        # statement), so the lock is held for the time it takes to rewrite at
        # most 500 known rows — not the time to read the whole table — and other
        # writers interleave between chunks. (Chunk size is therefore the knob if
        # a huge backlog of large rows ever makes a single chunk slow; 500 rows
        # of ~4KB JSON is nothing next to the 13GB scan it replaces.) Chunked because SQLite bounds expression
        # depth / bound-variable count, and a drained-pool backlog sweep can
        # legitimately produce thousands of ids.
        #
        # Every predicate is RE-CHECKED inside the UPDATE, $GATE included: a serve
        # may legitimately finish one of these rows between phase 1 and phase 2, and
        # a row that completed on its own must not be overwritten with an abort.
        #
        # $GATE re-checks against the LIVE_IDS snapshot taken at discovery, not a
        # fresh reading, and that is safe in the only direction that matters:
        # invocation death is MONOTONIC. A systemd InvocationID is unique per start,
        # so an id absent from the snapshot can never become live again, and an id
        # present in it can only have died since — which makes the stale snapshot
        # strictly more conservative than a fresh one (we decline to finalize, and
        # the next run five minutes later picks it up). Re-reading systemd here
        # could only ever finalize MORE, never less.
        CHUNKS=$(printf '%s\n' "$CANDIDATES" | awk -v q="'" '
          NF          { buf = buf sep q $0 q; sep = ","; n++ }
          n == 500    { print buf; buf = ""; sep = ""; n = 0 }
          END         { if (n) print buf }')

        OLDIFS=$IFS
        IFS='
'
        set -f
        set -- $CHUNKS
        IFS=$OLDIFS
        set +f

        NCHUNKS=$#
        TOTAL=0
        FAILED=0
        for chunk in "$@"; do
          if got=$(sqlite3 -init /dev/null -list -noheader -cmd ".timeout 10000" "$DB" "
            UPDATE message SET data = json_set(data,
                '\$.time.completed', CAST(strftime('%s','now') AS INTEGER)*1000,
                '\$.error', json('{\"name\":\"MessageAbortedError\",\"data\":{\"message\":\"Aborted (phantom-busy sweeper: owning serve is gone — stamped invocation dead, or row predates all live serves; this labels the orphaned row 30+ min later, it did not stop the turn)\"}}'))
            WHERE id IN ($chunk)
              AND json_extract(data, '\$.role') = 'assistant'
              AND json_extract(data, '\$.time.completed') IS NULL
              AND json_extract(data, '\$.error') IS NULL
              AND time_updated < (strftime('%s','now') - 1800) * 1000
              AND $GATE;
            SELECT changes();
          "); then
            TOTAL=$(( TOTAL + got ))
          else
            FAILED=$(( FAILED + 1 ))
          fi
        done

        echo "sweeper: finalized $TOTAL orphaned message(s) (cutoff=$CUTOFF) — $N candidate(s), $NCHUNKS chunk(s), $FAILED failed"

        # TOTAL < N is normal and benign: it means a serve finished the row
        # itself between the two phases and the re-check correctly declined to
        # clobber it. A chunk that could not be written is NOT benign — surface
        # it as a unit failure. The sweep is idempotent, so the next run retries.
        if [ "$FAILED" -gt 0 ]; then
          echo "sweeper: $FAILED chunk(s) failed to write — see above"
          exit 1
        fi
      ''}";
    };
  };

  systemd.timers.opencode-phantom-busy-sweeper = {
    description = "Periodic phantom-busy message finalization";
    # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
    wantedBy = [ ];
    timerConfig = {
      OnCalendar = "*:0/5";
      AccuracySec = "30s";
    };
  };

  # W2d (bead workstation-yvxh.12): read-only instrumentation of opencode.db
  # write-lock contention, feeding W2's busy_timeout/retry tuning decision.
  # Spec: docs/plans/2026-08-03-w2d-lockprobe-spec.md
  #
  # Measures TWO quantities and never conflates them: hold duration H (from
  # /proc/locks, byte 120 of the -shm file, holder PID visible) and observed
  # main-thread freeze F (from /proc/<pid>/wchan). F is the RESIDUAL hold at
  # contender arrival, not H -- see the spec before quoting either number.
  #
  # Continuous rather than a timer: the quantity is a distribution, so its value
  # accrues with wall-clock coverage. A periodic oneshot would sample a biased
  # slice and miss precisely the rare long holds that matter.
  systemd.services.opencode-lockprobe = {
    description = "Sample opencode.db write-lock holds and serve event-loop freezes (read-only)";
    # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
    wantedBy = [ ];
    # Not Requires=: the probe must keep running (and keep emitting the rollup
    # heartbeat) across a pool restart, precisely so a reset is visible in the
    # data as a PID change rather than as a silent gap.
    after = [ "opencode-serve-pool.target" ];
    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = "dev";
      # /var/lib/opencode-lockprobe, created and chowned by systemd.
      StateDirectory = "opencode-lockprobe";
      ExecStart = "${pkgs.python3}/bin/python3 ${./opencode-lockprobe.py}";
      Environment = [
        # systemctl is needed for serve discovery (a unit GLOB -- no port is
        # ever named, which keeps this clear of the front-door opacity guard
        # by construction rather than by exemption).
        "PATH=${lib.makeBinPath [ pkgs.systemd pkgs.coreutils ]}"
        "LOCKPROBE_OUT=/var/lib/opencode-lockprobe/episodes.jsonl"
      ];
      Restart = "always";
      RestartSec = "10s";
      # This is a measurement of a contended box; it must not become a
      # contributor to that contention. Deprioritised on CPU and IO, and capped
      # on memory so a leak degrades the probe rather than the machine.
      Nice = 10;
      CPUWeight = 20;
      IOWeight = 20;
      MemoryMax = "192M";
      # Read-only observation. It reads procfs and stats the -shm file; the only
      # thing it writes is its own state directory.
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      PrivateTmp = true;
      NoNewPrivileges = true;
      RestrictSUIDSGID = true;
    };
  };

  # TeamClaude: personal Claude Max rotator that the claude-failover-proxy
  # router forwards to when work Claude-on-Vertex spend is over budget
  # (8fe.15 PREREQ). Runs KarpelesLab/teamclaude (zero-dep Node; currently a
  # short local patch series on top of a tagged release, see pkgs/teamclaude)
  # from the nix package, not a ~/projects checkout.
  #
  # CONFIG IS RUNTIME STATE, NOT NIX-MANAGED. TeamClaude reads + REWRITES
  # /home/dev/.config/teamclaude.json (OAuth access/refresh tokens auto-refresh
  # and are written back), so the config must be writable + persistent — it is
  # NOT in the nix store and NOT a read-only sops mount. The OAuth accounts are
  # added out-of-band via the interactive `teamclaude login` flow (see
  # claude-failover-proxy docs/plans/2026-06-19-teamclaude-cloudbox-deploy.md);
  # this unit only RUNS the already-seeded config. With zero accounts the server
  # exits 1 ("No accounts configured") and Restart=always would crash-loop, so
  # accounts must exist before this unit is (re)started.
  #
  # PROACTIVE PROBE (scoped weekly limits): the per-model scoped weekly-limit
  # awareness only populates PROACTIVELY when the background quota probe is on
  # (the reactive 429/SSE backstop is always armed). It is runtime opt-in and
  # also NOT nix-managed (lives as quotaProbeSeconds in the same writable config).
  # After seeding, enable it to match devbox:
  #   TEAMCLAUDE_CONFIG=/home/dev/.config/teamclaude.json \
  #     teamclaude probe 90   # reads /api/oauth/usage every 90s; spends NO quota
  #
  # BIND + AUTH: upstream 1.1.5 binds 127.0.0.1 by DEFAULT (server.listen host is
  # TEAMCLAUDE_HOST || config.proxy.host || '127.0.0.1'), so :3456 is
  # localhost-only unless explicitly widened. The router connects via 127.0.0.1
  # anyway, so no widening is needed (this is a safer default than the old fork,
  # which bound all interfaces). Two further backstops keep it private even if a
  # future config widens the bind: (1) cloudbox runs NO NixOS firewall and relies
  # on GCP's default-deny ingress (3456 is not opened), and (2) TeamClaude's own
  # auth gate (server.js) requires x-api-key === the config proxy.apiKey for any
  # NON-localhost client. The router sends the key anyway.
  #
  # Auto-starts on boot (wantedBy multi-user.target) per the deploy decision.
  #
  # DELIBERATELY HAS NO `ExecCondition = teamclaude-seeded`, unlike the devbox
  # user unit and the macOS launchd agent (whose wrapper gained the same check on
  # 2026-09-13, so a zero-account config is passed over instead of respawning
  # forever). Those are personal boxes where an unseeded teamclaude is an
  # ordinary not-set-up-yet state. Here teamclaude is cfp's `max` tier with four
  # seeded accounts, and a config that has gone missing or empty is a genuine
  # fault rather than a state to pass over quietly.
  #
  # What that buys, precisely: a missing config never reaches `failed`
  # (StartLimitIntervalUSec=10s with StartLimitBurst=5 and RestartUSec=10s is
  # one attempt per 10s, never 5 within 10s), so the unit loops in
  # `activating (auto-restart)` indefinitely. Until workstation-onjr that state
  # paged nobody; the teamclaude-pool canary below now pages on it (and on
  # active-but-not-answering, and on restart loops) after ~10 minutes.
  #
  # That is exactly why ExecCondition must stay OFF here: it would turn a
  # missing or emptied config into `inactive`, which the canary deliberately
  # treats as an operator's stop and does NOT page on, and it would remove the
  # retry that recovers once the config is restored.
  systemd.services.teamclaude = {
    description = "TeamClaude (personal Claude Max rotator for failover)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    # /run/wrappers first so the setuid shims beat the plain copies in
    # system-path (see the opencode-serve@ path comment above).
    path = [ "/run/wrappers" config.system.path "/home/dev/.nix-profile" ];
    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = "dev";
      WorkingDirectory = "/home/dev";
      Environment = [
        "HOME=/home/dev"
        # Pin the config path explicitly so it never depends on XDG_CONFIG_HOME.
        # Matches the default getConfigPath() resolution for the dev user.
        "TEAMCLAUDE_CONFIG=/home/dev/.config/teamclaude.json"
        # Adaptive per-session 1h prompt-cache TTL rule (teamclaude#9, hot-reloaded
        # on mtime change; missing file = off). Same path and rule as devbox.
        "TEAMCLAUDE_CACHE_TTL_FILE=/home/dev/.config/teamclaude-cache-ttl.json"
        # Per-response usage ledger (teamclaude#6): records serving account and
        # 5m/1h cache-write split so llm-ledger can attribute cloudbox Max rows
        # by account and exclude the usage-based seat from k (eng-agent-platform-ul4.26).
        "TEAMCLAUDE_USAGE_LOG=/home/dev/.local/state/teamclaude/usage.jsonl"
      ];
      ExecStart = "${pkgs.writeShellScript "teamclaude-start" ''
        set -euo pipefail
        if [ ! -f /home/dev/.config/teamclaude.json ]; then
          echo "teamclaude config missing at ~/.config/teamclaude.json (seed + login first)" >&2
          exit 1
        fi
        ${pkgs.coreutils}/bin/mkdir -p /home/dev/.local/state/teamclaude
        exec ${teamclaude}/bin/teamclaude server --headless
      ''}";
      Restart = "always";
      RestartSec = 10;
    };
  };

  # TeamClaude pool canary — the alarm that was missing on 2026-07-19.
  #
  # WHY THIS EXISTS. On 2026-07-19/20 the OAuth refresh tokens for two of the
  # three Max accounts expired (invalid_grant, "Refresh token expired").
  # TeamClaude logged "needs re-login" ~2,000x/day for SEVEN DAYS and nobody
  # noticed, because the only health signal anyone consumed was cfp's /stats
  # `maxAvailable` — which is `accounts.some(healthy)`, a BOOLEAN. The surviving
  # standby account kept answering, so `maxAvailable` stayed true and actively
  # MASKED a pool running at 1/3 capacity.
  #
  # That silence is expensive. Max is the only flat-rate tier; on healthy
  # high-demand days it absorbs 46-75% of notional spend (measured over
  # 2026-07-01..07-25). A dark pool roughly doubles the daily paid bill, because
  # everything falls back to Vertex/Enterprise, which are billed at the same
  # token rates as each other.
  #
  # WHAT IT DOES. Every 5 minutes it reads TeamClaude's own status endpoint and
  # alerts (via Pigeon -> Slack #alerts, throttled) when healthy < total, turning a
  # 7-day blind spot into ~10 minutes. It deliberately does NOT auto-remediate:
  # the fix is an interactive `teamclaude login`, which only a human can run.
  #
  # DESIGN NOTES, each learned the hard way:
  #  - Needs no secret: /teamclaude/status is unauthenticated (verified
  #    2026-07-26 — it returns 200 with no, empty, or junk x-api-key). It binds
  #    127.0.0.1 only, so that is tolerable; it also means this canary carries no
  #    credential.
  #  - Trust ONLY the top-level accounts[].status. The per-account
  #    probe.accounts[].error field reports "HTTP 429: Rate limited" for
  #    AUTH-DEAD accounts — actively misleading, and it would send the operator
  #    chasing a quota problem instead of running `teamclaude login`.
  #  - UNKNOWN MUST NEVER ALERT about the POOL (same rule the frontdoor canary
  #    learned): an unparseable body or zero-account roster logs a warning and
  #    exits 0. A teamclaude that is not answering at all is NOT unknown,
  #    though: since workstation-onjr it is the "TEAMCLAUDE ITSELF DOWN" page
  #    below, after the same 2-pass dampening.
  #  - Dampened to 2 consecutive passes (~10 min) so one flaky probe can't page.
  systemd.services.teamclaude-pool-canary = {
    description = "TeamClaude Max pool health canary (alerts when accounts die)";
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "teamclaude-pool-canary";
      ExecStart = "${pkgs.writeShellScript "teamclaude-pool-canary" ''
        set -u
        # System-service PATH is minimal — be explicit.
        # gzip is here for the quota-sample archive-on-trim below.
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.systemd pkgs.curl pkgs.jq pkgs.gzip ]}
        STATE=/var/lib/teamclaude-pool-canary
        PENDING="$STATE/degraded-pending"
        # Persisted so the reminder below can quote the live roster, and so a
        # post-mortem has the last body the canary actually saw.
        BODY="$STATE/last-status.json"

        # EXPECTED pool size, learned rather than declared.
        #
        # Alerting on `healthy < roster length` is wrong and would page daily
        # forever: an account the operator deliberately leaves un-logged-in
        # stays in the roster with status "error" and disabled=false, so roster
        # length never shrinks to match intent.
        #
        # The previous fix was a hardcoded EXPECTED_HEALTHY, and it went stale
        # exactly as its own comment feared. The pool grew 3 -> 5 on 2026-08-12
        # and the constant stayed at 3, so 5->4 and 5->3 became SILENT — the
        # canary would have watched two paid accounts die without a word. Worse,
        # the accounts added on 08-12 carry their own ~30-day refresh-token
        # cohort (~09-11), whose death lands the pool on exactly 3 and would
        # never have paged at all.
        #
        # So: track a HIGH-WATER MARK of the healthy count and alert on any
        # DECREASE from it. Growth raises the mark automatically, so adding an
        # account needs no nix edit and cannot silently go unmonitored.
        #
        # A deliberate SHRINK needs an operator ack, because otherwise a real
        # loss and an intentional downsize are indistinguishable:
        #     echo 3 | sudo tee /var/lib/teamclaude-pool-canary/expected-healthy-ack
        # (the state dir is root-owned, so `sudo echo 3 > ...` does NOT work —
        # the redirect runs as the caller. Use tee.)
        # The ack is CONSUMED once applied, so it lowers the mark exactly once
        # and cannot mask a later real death.
        MARK="$STATE/healthy-high-water"
        ACK="$STATE/expected-healthy-ack"

        # ---- TEAMCLAUDE ITSELF DOWN (workstation-onjr) ----------------------
        #
        # This canary used to exit 0 whenever the unit was not `active`, and
        # again on any non-200 probe ("unknown; not alerting"). Together those
        # made a dead teamclaude completely silent: the unit is Restart=always
        # with RestartSec=10 against the default 5-in-10s start limit, so a
        # broken teamclaude loops in `activating (auto-restart)` forever and
        # never reaches `failed`; and a running one that refuses connections
        # was "unknown". Meanwhile cfp's max probe fails, routing prefers
        # Vertex, and past the $100/day budget its overshoot backstop keeps
        # paying Vertex. Max absorbed $595-$800/day of notional Vertex spend
        # on 2026-11-10..12 (cfp /history savedByFailover), which is roughly
        # what a silent outage costs per day.
        #
        # What counts as DOWN, i.e. pageable after 2 consecutive passes:
        #   - unit `activating` (the auto-restart loop) or `failed`
        #   - unit `active` but /teamclaude/status refused, timed out, or not 200
        # What stays SILENT:
        #   - `inactive`: someone stopped it on purpose. With Restart=always a
        #     crash never lands here; only a stop job does.
        #   - `deactivating`/`reloading`: a job in flight. Neither counted nor
        #     cleared, so a rebuild's stop/start cannot page or reset a streak.
        # The 2-pass (~10 min) dampening absorbs a restart, a rebuild, and
        # teamclaude's own startup.
        #
        # Restart=always and the absent ExecCondition both stay: the unit keeps
        # healing itself, and THIS is what makes the loop loud. Same trade cfp
        # made (#329).
        DOWNFILE="$STATE/down-pending"
        clear_pool_state() { rm -f "$PENDING" "$STATE/degraded-alerted" "$STATE/exhausted-pending"; }
        teamclaude_down() {
          # $1 = human-readable state, used in the log and the page text.
          # Pool counts are unknowable while it is down, so drop their 2-pass
          # streaks -- but NOT degraded-alerted, so one refused probe in the
          # middle of a degraded episode does not restart that nag's backoff.
          rm -f "$PENDING" "$STATE/exhausted-pending" "$STATE/down-clear"
          local n
          n=$(( $(cat "$DOWNFILE" 2>/dev/null || echo 0) + 1 ))
          echo "$n" > "$DOWNFILE"
          echo "WARNING: teamclaude is DOWN: $1 ($n/2 consecutive)"
          [ "$n" -ge 2 ] || exit 0
          DOWN_TEXT=$(cat <<EOF
TeamClaude is DOWN on cloudbox: $1.

cfp cannot reach its Max tier, so every Claude request is going to paid
Vertex, including past the \$100/day budget. Max normally absorbs about
\$600-800 a day of that spend.

The unit is Restart=always and never settles in "failed", so it keeps retrying
on its own; if this is still firing, it cannot start or cannot answer.

Diagnose (on cloudbox):
  systemctl status teamclaude
  journalctl -u teamclaude -n 50 --no-pager
  curl -sS -o /dev/null -w '%{http_code}\n' localhost:3456/teamclaude/status
Usual suspects: ~/.config/teamclaude.json missing or emptied (re-seed and
\`teamclaude login\`), or a bad teamclaude package bump.

If you stopped it on purpose, \`sudo systemctl stop teamclaude\` leaves it
"inactive", which does not page.
EOF
)
          # One signature for every down shape: a crash loop flips between
          # `activating` and refused, and a per-shape signature would re-page
          # on each flip instead of backing off.
          ${driftAlert} "$STATE/down-alerted" "down" "$DOWN_TEXT" 900 14400
          exit 0
        }

        ACTIVE=$(systemctl is-active teamclaude.service 2>/dev/null || true)
        case "$ACTIVE" in
          active) ;;
          inactive)
            # Deliberate stop: quiet, and the next start begins a fresh episode.
            clear_pool_state
            rm -f "$DOWNFILE" "$STATE/down-alerted" "$STATE/loop-window" "$STATE/loop-hit" "$STATE/loop-alerted"
            exit 0
            ;;
          deactivating|reloading)
            echo "NOTE: teamclaude is $ACTIVE (job in flight); skipping this pass"
            exit 0
            ;;
          "")
            # systemctl/D-Bus itself failed: that says nothing about teamclaude.
            echo "WARNING: systemctl is-active returned nothing (unknown; not alerting)"
            exit 0
            ;;
          activating) teamclaude_down "the unit is stuck restarting (activating / auto-restart)" ;;
          failed) teamclaude_down "the unit has failed" ;;
          *) teamclaude_down "the unit is in state '$ACTIVE'" ;;
        esac

        HTTP_CODE=$(curl -sS --max-time 10 --connect-timeout 3 -o "$BODY" -w "%{http_code}" \
          http://127.0.0.1:3456/teamclaude/status 2>/dev/null) || HTTP_CODE=000

        if [ "$HTTP_CODE" != "200" ]; then
          if [ "$HTTP_CODE" = "000" ]; then
            teamclaude_down "the unit is running but its status endpoint refused or timed out"
          fi
          teamclaude_down "the unit is running but its status endpoint returned HTTP $HTTP_CODE"
        fi
        rm -f "$DOWNFILE"
        # The episode (and its backoff) ends only after 3 consecutive healthy
        # passes (~15 min). Clearing on the first one would make a flapper --
        # down, down, up, down, down -- re-page as a fresh warning every cycle
        # instead of backing off and escalating.
        if [ -f "$STATE/down-alerted" ]; then
          CLEAN_N=$(( $(cat "$STATE/down-clear" 2>/dev/null || echo 0) + 1 ))
          if [ "$CLEAN_N" -ge 3 ]; then
            rm -f "$STATE/down-alerted" "$STATE/down-clear"
            echo "NOTE: teamclaude healthy for 3 passes; down episode closed"
          else
            echo "$CLEAN_N" > "$STATE/down-clear"
          fi
        fi

        # ---- RESTART LOOP --------------------------------------------------
        # A teamclaude that comes up, answers for a while and crashes can look
        # healthy on every 5-minute sample; NRestarts still counts the crashes.
        # Not a complete net: the window is tumbling, so fewer than 5 restarts
        # per window (or 5 straddling a reseed) go unseen. Because the down
        # branch exits before this one, the count may also include a crash
        # loop that has since recovered, which the page text allows for. Same
        # detector as claude-failover-proxy-canary: 5+ restarts inside a
        # 15-minute window. Its signature is stable and its alert state is kept
        # until a whole window passes clean, so an ongoing loop backs off
        # (15m .. 4h) instead of re-paging every window.
        LOOP_WINDOW="$STATE/loop-window"
        NOW=$(date +%s)
        NR=$(systemctl show teamclaude.service -p NRestarts --value 2>/dev/null || true)
        case "$NR" in
          ""|*[!0-9]*)
            echo "WARNING: could not read NRestarts for teamclaude (unknown; not checking for a restart loop)"
            ;;
          *)
            W_TS=""; W_NR=""; W_BOOT=""
            if [ -f "$LOOP_WINDOW" ]; then
              { read -r W_TS; read -r W_NR; read -r W_BOOT; } < "$LOOP_WINDOW" || true
            fi
            case "$W_TS" in ""|*[!0-9]*) W_TS="" ;; esac
            case "$W_NR" in ""|*[!0-9]*) W_NR="" ;; esac
            # Re-seed when missing, older than 15 minutes, when NRestarts went
            # backwards (a manual restart zeroes it), or across a reboot (the
            # boot id changes), so counts from two boots are never compared.
            BOOT=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo "")
            if [ -z "$W_TS" ] || [ -z "$W_NR" ] || [ "$((NOW - W_TS))" -ge 900 ] || [ "$NR" -lt "$W_NR" ] || [ "$BOOT" != "$W_BOOT" ]; then
              printf '%s\n%s\n%s\n' "$NOW" "$NR" "$BOOT" > "$LOOP_WINDOW"
              # A window that closed without a loop ends the episode.
              if [ -f "$STATE/loop-hit" ]; then
                rm -f "$STATE/loop-hit"
              else
                rm -f "$STATE/loop-alerted"
              fi
            else
              DELTA=$((NR - W_NR))
              if [ "$DELTA" -ge 5 ]; then
                touch "$STATE/loop-hit"
                echo "WARNING: teamclaude restarted $DELTA times in the last $((NOW - W_TS))s"
                LOOP_TEXT=$(cat <<EOF
TeamClaude restarted $DELTA times in the last $((NOW - W_TS))s on cloudbox.

It is answering right now, so it may be flapping (cfp's Max tier comes and
goes, and requests fall through to paid Vertex in between) or it may have
crash-looped for a few minutes and recovered. systemctl status shows which.

Diagnose (on cloudbox):
  journalctl -u teamclaude -n 100 --no-pager
  systemctl status teamclaude
EOF
)
                ${driftAlert} "$STATE/loop-alerted" "loop" "$LOOP_TEXT" 900 14400
              fi
            fi
            ;;
        esac

        TOTAL=$(jq -r '(.accounts // []) | length' "$BODY" 2>/dev/null || echo "")
        # HEALTHY counts accounts that do NOT need a human; SERVING counts the
        # ones that can take a request right now. The difference is accounts
        # that are merely SPENT (throttled, with a quota reset ahead) -- the
        # routine condition the router exists to absorb, which the canary used
        # to count as degraded: 2026-09-10 13:05-16:15 EDT logged 39
        # consecutive "pool degraded" warnings for one account sitting at
        # u5h=1.00, which recovered by itself (bead claude-failover-proxy-w1w).
        #
        # Still NOT healthy, so still alerting exactly as before: disabled,
        # status=error (dead OAuth grant), and PLAN-LESS (lapsed subscription:
        # status=active forever with no quota -- johnnymo87, 2026-08-28..09-04;
        # workstation PR #465). The 2-pass dampening still absorbs the
        # one-sample all-null blip a weekly window roll produces.
        #
        # The full definition, its backstop for a throttle no quota reset
        # explains, and the global-outage guard live in teamclaude-healthy.jq,
        # shared with the relogin reminder below and tested (against real
        # samples from both incidents) by test-teamclaude-healthy.sh.
        HEALTHY=""; SERVING=""
        read -r HEALTHY SERVING < <(jq -r -f ${teamclaudeHealthyJq} "$BODY" 2>/dev/null || true)

        # Both sides must be KNOWN before comparing.
        case "$TOTAL" in ""|*[!0-9]*) echo "WARNING: could not parse account total (unknown; not alerting)"; exit 0 ;; esac
        case "$HEALTHY" in ""|*[!0-9]*) echo "WARNING: could not parse healthy count (unknown; not alerting)"; exit 0 ;; esac
        case "$SERVING" in ""|*[!0-9]*) echo "WARNING: could not parse serving count (unknown; not alerting)"; exit 0 ;; esac
        if [ "$TOTAL" -eq 0 ]; then
          echo "WARNING: status reported zero accounts (unknown; not alerting)"
          exit 0
        fi

        # QUOTA TIME SERIES — for the pool-sizing question.
        #
        # Account COUNT is not capacity. The 2026-07-08 saturation looked like
        # "3 accounts wasn't enough", but two of the three were sitting at
        # 99-100% usage, so it was really a drawn-down pool of ~1. Judging pool
        # size from saturation events alone repeats that error.
        #
        # Recording per-account quota every pass lets us ask "would N-1 accounts
        # have covered the load we actually saw?" from measured consumption,
        # instead of removing an account and paying for the shortfall on the
        # paid tiers to find out. Note the 5h and 7d windows are ROLLING and
        # STAGGERED per account, so there is no clean weekly boundary to sample
        # at — a continuous series is the only thing that answers it.
        #
        # Sampled on EVERY pass, including healthy ones: the healthy days are
        # the baseline. ~250B/pass at 5-minutely => ~72KB/day, trimmed to ~30d.
        #
        # `healthy` keeps its ORIGINAL meaning (plain count of enabled,
        # status=active accounts) so the series stays comparable across its
        # whole history; it is NOT the number the canary alerts on. That one is
        # recorded beside it as `canary_healthy`, with `canary_serving`, so a
        # reader joining this series against the canary journal can see the
        # exact values the gate compared (bead claude-failover-proxy-mbt).
        #
        # `fwh`, and per-account `fw`/`r7d`/`r5h`, record teamclaude's own
        # finalWindowHours setting, its "in final window" flag, and the
        # weekly/5h reset instants. The finalWindowHours readout
        # (claude-failover-proxy scripts/finalwindow-readout.py, bead tw9) can
        # then observe whether the rule fired instead of inferring it. `fw` is
        # read without `// null` on purpose: jq's `//` treats false as missing.
        SAMPLES="$STATE/quota-samples.jsonl"
        if jq -c --arg ts "$(date -Is)" \
              --argjson canary_healthy "$HEALTHY" --argjson canary_serving "$SERVING" '{
              ts: $ts,
              healthy: ([(.accounts // [])[] | select(.disabled != true and .status == "active")] | length),
              canary_healthy: $canary_healthy,
              canary_serving: $canary_serving,
              roster: ((.accounts // []) | length),
              current: (.currentAccount // null),
              fwh: (.finalWindowHours // null),
              accounts: [(.accounts // [])[] | {
                n: ((.name // "?") | split("@")[0]),
                s: .status,
                u5h: ((.quota // {}).unified5h),
                u7d: ((.quota // {}).unified7d),
                u7dF: ((.quota // {}).unified7dFable),
                fw: .finalWindow,
                r7d: ((.quota // {}).unified7dReset),
                r5h: ((.quota // {}).unified5hReset)
              }]
            }' "$BODY" >> "$SAMPLES" 2>/dev/null; then
          # Keep the WORKING file to roughly the last 30 days of 5-minutely
          # samples, but ARCHIVE what falls off rather than deleting it.
          #
          # The trim used to discard. It had never fired (the series began
          # 2026-07-26) and was due to fire ~2026-08-28, at which point it would
          # have started eating the 07-26..08-02 drain baseline that every
          # cross-era comparison in the balanced-routing work is measured
          # against — while every plan on record said "let history accumulate".
          # A destructive retention policy on the only copy of a baseline is a
          # silent, scheduled data loss.
          #
          # Cost of keeping everything is negligible: ~72KB/day raw, and the
          # first 22 days compressed to 47KB total.
          if [ "$(wc -l < "$SAMPLES" 2>/dev/null || echo 0)" -gt 9500 ]; then
            ARCHIVE="$STATE/archive"
            mkdir -p "$ARCHIVE"
            STAMP=$(date +%Y%m%dT%H%M%S)
            # head -n -N drops the last N lines, leaving exactly what the trim
            # would have destroyed. Archive FIRST, and only trim if it worked.
            if head -n -8640 "$SAMPLES" | gzip -c > "$ARCHIVE/quota-samples-until-$STAMP.jsonl.gz" 2>/dev/null; then
              tail -n 8640 "$SAMPLES" > "$SAMPLES.tmp" 2>/dev/null \
                && mv -f "$SAMPLES.tmp" "$SAMPLES" \
                && echo "NOTE: archived aged quota samples to $ARCHIVE/quota-samples-until-$STAMP.jsonl.gz"
            else
              echo "WARNING: quota-sample archive failed; NOT trimming (keeping history)"
            fi
          fi
        else
          # Never fatal: a lost sample must not cost us the health alert.
          echo "WARNING: quota sample append failed (non-fatal)"
        fi

        # Seed the high-water mark on first run. A fresh mark must never alert:
        # the canary has no idea yet what "normal" is, and the UNKNOWN rule
        # applies to its own state as much as to the probe.
        EXPECTED_HEALTHY=$(cat "$MARK" 2>/dev/null || echo "")
        case "$EXPECTED_HEALTHY" in
          ""|*[!0-9]*)
            EXPECTED_HEALTHY="$HEALTHY"
            echo "$EXPECTED_HEALTHY" > "$MARK"
            echo "NOTE: seeded healthy high-water mark at $EXPECTED_HEALTHY"
            ;;
        esac

        # Operator ack: a DELIBERATE downsize. It is a LATCH, not an immediate
        # command: it applies only when the pool actually SITS at the acked
        # number, and is consumed only when applied.
        #
        # The earlier version applied on `WANT <= HEALTHY` and consumed the file
        # either way. That silently ate a correct ack: on 2026-09-04 the operator
        # removed an account from the config and acked 4 before restarting
        # teamclaude, so the daemon still reported 5 healthy. The ack set the
        # mark to 4, the growth branch below immediately raised it back to 5 in
        # the same pass, and the ack file was gone — leaving the operator
        # believing a downsize was acknowledged when nothing had changed.
        #
        # As a latch it composes with reality instead of racing it: ack now,
        # restart whenever, and the mark drops the moment the pool matches. An
        # ack for a number the pool has NOT reached is held, not consumed, so it
        # also cannot pre-authorise a loss that has not happened yet.
        if [ -f "$ACK" ]; then
          WANT=$(cat "$ACK" 2>/dev/null || echo "")
          case "$WANT" in
            ""|*[!0-9]*)
              echo "WARNING: $ACK is not a number; ignoring"
              ;;
            *)
              if [ "$WANT" -eq "$HEALTHY" ]; then
                EXPECTED_HEALTHY="$WANT"
                echo "$EXPECTED_HEALTHY" > "$MARK"
                rm -f "$ACK"
                echo "NOTE: operator ack accepted; high-water mark now $EXPECTED_HEALTHY"
              else
                echo "NOTE: ack of $WANT held (pool is at $HEALTHY); it applies when the two match"
              fi
              ;;
          esac
        fi

        # WHOLE POOL SPENT: a capacity notice, not a page.
        #
        # One spent account is silent now (see HEALTHY above). EVERY healthy
        # account spent at once is different: nothing is broken and no human
        # can fix it, but all Max traffic is spilling to the paid fallback until
        # the first reset, and that costs real money -- on 2026-09-10 all four
        # were throttled 13:50-14:25 EDT, inside the window that ran Vertex to
        # $372 against a $100/day budget. So: at most ONE notice per day
        # (date-stamped signature, TTL 0), after the same 2-consecutive
        # dampening. Replayed over all history since 2026-07-26 this condition
        # occurred on exactly two days (08-05, 09-10).
        #
        # Blind spot, stated so nobody over-reads the silence: this sees only
        # per-ACCOUNT status. TeamClaude also refuses per MODEL FAMILY (a spent
        # Fable weekly bucket leaves the account "active" but unusable for
        # Fable), so the router can be out for some requests while this reads
        # SERVING > 0. Likewise TeamClaude's other refusals (its own local
        # quota threshold, pause, entitlement) leave status=active. The
        # router's own view is cfp's maxHealthyAccounts.
        #
        # Gated on the pool being at its high-water mark: with an account also
        # DEAD, the degraded page below is the one that matters, and this
        # notice's "nothing is broken" would be false.
        EXHAUSTED="$STATE/exhausted-pending"
        if [ "$SERVING" -eq 0 ] && [ "$HEALTHY" -gt 0 ] && [ "$HEALTHY" -ge "$EXPECTED_HEALTHY" ]; then
          EX_N=$(( $(cat "$EXHAUSTED" 2>/dev/null || echo 0) + 1 ))
          echo "$EX_N" > "$EXHAUSTED"
          echo "NOTE: every healthy account is spent: 0 serving, $HEALTHY waiting on a quota reset ($EX_N/2 consecutive)"
          if [ "$EX_N" -ge 2 ]; then
            EXHAUSTED_TEXT=$(cat <<EOF
TeamClaude Max pool fully SPENT (capacity notice - nothing is broken).

All $HEALTHY healthy accounts are throttled on quota at once, so Max traffic is
going to the paid fallback until the first one resets. Every account will
recover on its own; there is nothing to log in to or fix.

This is sent at most once a day. If it recurs often, the pool is undersized
for the load.

Detail: curl -s localhost:3456/teamclaude/status | jq '[.accounts[] | {name, status, u5h: .quota.unified5h, u7d: .quota.unified7d}]'
EOF
)
            ${driftAlert} "$STATE/exhausted-notified" "exhausted-$(date +%Y-%m-%d)" "$EXHAUSTED_TEXT" 0
          fi
        else
          rm -f "$EXHAUSTED"
        fi

        if [ "$HEALTHY" -ge "$EXPECTED_HEALTHY" ]; then
          # Clear throttle + dampening ONLY on confirmed recovery.
          rm -f "$PENDING" "$STATE/degraded-alerted"
          # Growth raises the mark automatically. Adding an account is not an
          # incident, and requiring a nix edit to monitor it is exactly how the
          # old hardcoded constant went stale and blinded the canary.
          if [ "$HEALTHY" -gt "$EXPECTED_HEALTHY" ]; then
            echo "$HEALTHY" > "$MARK"
            echo "NOTE: pool grew $EXPECTED_HEALTHY -> $HEALTHY; high-water mark raised"
          fi
          exit 0
        fi

        PENDING_N=$(( $(cat "$PENDING" 2>/dev/null || echo 0) + 1 ))
        echo "$PENDING_N" > "$PENDING"
        echo "WARNING: teamclaude pool degraded: $HEALTHY healthy, expected $EXPECTED_HEALTHY (roster $TOTAL) ($PENDING_N/2 consecutive)"
        [ "$PENDING_N" -ge 2 ] || exit 0

        ROSTER=$(jq -r '(.accounts // [])[] | "  - \(.name // "?"): \(.status // "?")"' "$BODY" 2>/dev/null || echo "  (roster unavailable)")

        DEGRADED_TEXT=$(cat <<EOF
TeamClaude Max pool DEGRADED: $HEALTHY healthy, down from $EXPECTED_HEALTHY.

Roster ($TOTAL accounts; some may be intentionally left off):
$ROSTER

Max is the only flat-rate tier - it absorbs 46-75% of notional spend on busy
days, so a dark pool roughly doubles the daily paid bill.

Likely cause: expired OAuth refresh token(s) (~30d TTL). Ignore any
"HTTP 429 / Rate limited" wording in the probe detail - that string is reported
for auth-dead accounts too and is misleading.

To fix (interactive, on cloudbox):
  teamclaude login

If the smaller pool is DELIBERATE, ack it once and this stops (the state dir
is root-owned, so a plain > redirect from your own shell will NOT work):
  echo $HEALTHY | sudo tee /var/lib/teamclaude-pool-canary/expected-healthy-ack

Confirm: curl -s localhost:3456/teamclaude/status | jq '[.accounts[].status]'
EOF
)
        # Signature is healthy-vs-expected so a FURTHER degradation re-pages
        # immediately instead of being swallowed by the 24h throttle.
        ${driftAlert} "$STATE/degraded-alerted" "$HEALTHY/$EXPECTED_HEALTHY" "$DEGRADED_TEXT" 900 14400
        exit 0
      ''}";
    };
  };

  systemd.timers.teamclaude-pool-canary = {
    description = "5-minutely TeamClaude Max pool health canary";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      AccuracySec = "30s";
    };
  };

  # Proactive re-login reminder.
  #
  # The canary above catches a dead account within ~10 minutes, which bounds the
  # damage. This bounds it further by prompting BEFORE the tokens die. Anthropic
  # OAuth refresh tokens appear to carry a ~30-day TTL from issuance: the two
  # accounts added 2026-06-19 18:45 died 2026-07-19 23:55 and 2026-07-20 02:34,
  # ~30 days later and 2.5h apart — a cohort expiry, not usage-related (both had
  # stopped serving on 07-16 yet kept refreshing successfully until death).
  #
  # Fires the 1st and 15th (<=16 days apart, comfortably inside the ~30d TTL).
  # It is deliberately a dumb calendar reminder: token issue dates are NOT
  # recoverable from teamclaude.json (it stores only `expiresAt` for the
  # short-lived ACCESS token), so any "days remaining" figure would be invented.
  # The reminder quotes the live roster so the operator can judge at a glance.
  systemd.services.teamclaude-relogin-reminder = {
    description = "Periodic reminder to re-login TeamClaude accounts (~30d refresh-token TTL)";
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "teamclaude-pool-canary";
      ExecStart = "${pkgs.writeShellScript "teamclaude-relogin-reminder" ''
        set -u
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.jq ]}
        STATE=/var/lib/teamclaude-pool-canary
        BODY="$STATE/last-status.json"
        # Read the canary's learned high-water mark rather than carrying a
        # second copy of the number. The old duplicate constant is precisely how
        # the pair drifted out of sync when the pool grew 3 -> 5.
        EXPECTED_HEALTHY=$(cat "$STATE/healthy-high-water" 2>/dev/null || echo "")
        case "$EXPECTED_HEALTHY" in ""|*[!0-9]*) EXPECTED_HEALTHY="(not yet learned)" ;; esac

        ROSTER="  (no recent status sample)"
        DRIFT=""
        if [ -f "$BODY" ]; then
          ROSTER=$(jq -r '(.accounts // [])[] | "  - \(.name // "?"): \(.status // "?")"' "$BODY" 2>/dev/null || echo "  (roster unavailable)")
          # The SAME count the canary above compares (same file, not a copy):
          # plan-less and dead accounts excluded, merely-spent ones included.
          HEALTHY=""; SERVING=""
          read -r HEALTHY SERVING < <(jq -r -f ${teamclaudeHealthyJq} "$BODY" 2>/dev/null || true)
          # BOTH sides must be known before comparing. Concatenating them into
          # one glob would let an empty operand through on the digits of the
          # other, and `[ "" -ne 5 ]` is a runtime error, not a false.
          if [ -z "$HEALTHY" ] || [ -z "$EXPECTED_HEALTHY" ]; then
            KNOWN=no
          else
            case "$HEALTHY" in *[!0-9]*) KNOWN=no ;; *) KNOWN=yes ;; esac
            case "$EXPECTED_HEALTHY" in *[!0-9]*) KNOWN=no ;; esac
          fi
          case "$KNOWN" in
            no) : ;;
            *) if [ "$HEALTHY" -ne "$EXPECTED_HEALTHY" ]; then
                 DRIFT="
NOTE: $HEALTHY accounts healthy but the canary's high-water mark is
$EXPECTED_HEALTHY. Either re-login the missing account(s), or — if the smaller
pool is deliberate — ack it once (root-owned dir; a plain > redirect fails):
  echo $HEALTHY | sudo tee /var/lib/teamclaude-pool-canary/expected-healthy-ack"
               fi ;;
          esac
        fi

        REMINDER_TEXT=$(cat <<EOF
Scheduled reminder: re-login the TeamClaude Max accounts.

Anthropic OAuth refresh tokens appear to expire ~30 days after issuance. In
July 2026 two accounts died exactly 30 days after being added and the outage
went unnoticed for 7 days, costing the flat-rate tier entirely.

Last known roster (expected healthy: $EXPECTED_HEALTHY):
$ROSTER
$DRIFT

Run on cloudbox (interactive):
  teamclaude login

Confirm: curl -s localhost:3456/teamclaude/status | jq '[.accounts[].status]'
EOF
)
        # Date-stamped signature so the throttle never suppresses a scheduled fire.
        ${driftAlert} "$STATE/relogin-reminded" "reminder-$(date +%Y-%m-%d)" "$REMINDER_TEXT" 0
        exit 0
      ''}";
    };
  };

  systemd.timers.teamclaude-relogin-reminder = {
    description = "Twice-monthly TeamClaude re-login reminder";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-01,15 09:00:00";
      Persistent = true;
      AccuracySec = "1h";
    };
  };

  # Aigateway: local Anthropic-on-Vertex proxy that captures per-request
  # attribution to a Postgres ledger. The path to the dev checkout is held
  # in the `aigateway_dir` sops secret; that dir holds the docker-compose.yml
  # plus the staged server.jar / migrate.jar (Postgres + Redis + Spring Boot
  # on :8080).
  #
  # LIFECYCLE-ONLY, NOT A FROM-SCRATCH BOOTSTRAP. The unit starts/stops the
  # already-deployed stack; it does NOT build code. Initial deploy and code
  # rollouts are the manual `bazel build` + `cp jars` + `docker compose up -d
  # --build` flow documented in the operating-aigateway skill. This unit used
  # to `exec ./start.sh -d` (bazel build then compose up), but start.sh is
  # only tracked on mono `origin/main`; when the working tree sits on any
  # other branch the script vanishes and the unit can't start — so we drive
  # `docker compose` directly instead (no monorepo-branch dependency).
  #
  # LEDGER IS EPHEMERAL: dev-postgres-1 has no named volume, so the
  # gateway_request_log lives only in the container's writable layer.
  # Therefore:
  #   - ExecStop is `docker compose stop` (NEVER `down` — down removes the
  #     container and destroys the ledger).
  #   - ExecStart is `up -d --no-recreate` so a restart/boot never recreates
  #     (and thus never wipes) the postgres container.
  #   - restartIfChanged = false so `nixos-rebuild switch` deploys a changed
  #     unit definition WITHOUT bouncing the live stateful stack; the new
  #     definition takes effect on the next reboot or manual restart.
  #
  # OPERATOR INTENT IS A FILE, NOT A RUNTIME STATE (2026-09-13, bd
  # workstation-f794). Enable with `aigateway-enable`, disable with
  # `aigateway-disable` (both defined below); they touch/remove
  # ${aigatewayFlag} and then start/stop the unit.
  #
  # Why a flag instead of `is-active`, which this unit used until 2026-09-13:
  #
  #   - `is-enabled` could never have been the signal: unit files here are
  #     read-only symlinks into the Nix store, so it reports "linked" forever.
  #   - `is-active` LOSES the intent the moment anything stops the unit. That
  #     is not hypothetical: on 2026-09-13 a `nixos-rebuild switch` carrying
  #     #510 (docker daemon loopback port defaults) changed docker.service.
  #     switch-to-configuration STOPPED and then STARTED docker — a stop+start
  #     pair, NOT a restart (socket-activated .service branch in
  #     switch-to-configuration-ng). `Requires=docker.service` propagated the
  #     stop to this unit, but stc only restarts units it stopped ITSELF, and
  #     this one was a propagation victim rather than a member of
  #     `units_to_stop`. With `wantedBy = [ ]` nothing else pulled it. Result:
  #     2h13m of dead :8080 — every gemini turn failing ECONNREFUSED, and cfp's
  #     Vertex leg (CFP_AIGATEWAY_URL, below) primed to take the Claude path
  #     down too at the midnight budget reset.
  #
  #     Note what does NOT fix that: `partOf = [ "docker.service" ]`. PartOf
  #     propagates stop/restart JOBS, and stc issued a stop and a start, not a
  #     restart. (On a genuine `systemctl restart docker`, plain `Requires=`
  #     already propagates the restart, so PartOf adds nothing there either.)
  #
  # With the flag + `wantedBy = [ "multi-user.target" ]`, stc's end-of-switch
  # `start multi-user.target` re-pulls this unit after ANY propagated stop, and
  # a reboot starts it without leaning on the serve units' `wants=`. When the
  # flag is absent the unit stays `inactive` with `ConditionResult=no` — a
  # condition failure is not a unit failure, so there is no restart loop and no
  # noise on a host where the gateway was never deployed.
  systemd.services.aigateway = {
    description = "AI Gateway (local Anthropic-on-Vertex proxy)";
    # NOT `sops-nix.service` — there is no such unit on this host (sops-nix
    # installs secrets from an activation script; `systemctl show
    # sops-nix.service` reports LoadState=not-found). An After= on a
    # nonexistent unit is silently ignored, so adding it would buy nothing
    # while reading like a boot-ordering guarantee. The ExecStart `cd
    # "$(cat /run/secrets/...)"` fails loudly instead, and Restart=on-failure
    # retries it — which IS the case that line covers.
    after = [ "docker.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    requires = [ "docker.service" ];
    # Opt-in, but the opt-in is the FLAG (unitConfig below), not the absence of
    # a wantedBy. See the block comment above.
    wantedBy = [ "multi-user.target" ];

    unitConfig = {
      ConditionPathExists = aigatewayFlag;
    };

    # Path to the dev checkout (org-identifying directory name) lives in
    # the aigateway_dir sops secret; the bash shim resolves it at runtime.
    # Drop AssertFileIsExecutable — it requires a literal path, which we
    # can't have. The bash `cd` in ExecStart fails loudly if the path is
    # missing or the secret is unavailable.

    # bazel lives at /home/dev/.local/bin/bazel (symlink into ~/.nix-profile),
    # docker is in system path, coreutils via system path. Same recipe as
    # opencode-serve.
    # /run/wrappers first so the setuid shims beat the plain copies in
    # system-path (see the opencode-serve@ path comment above).
    path = [ "/run/wrappers" config.system.path "/home/dev/.nix-profile" "/home/dev/.local" ];

    # Never let `nixos-rebuild switch` restart this unit on a config change:
    # a restart would (a) briefly drop gemini's global-default route and
    # (b) — with the historical ExecStop=down — destroy the ephemeral ledger.
    # The new definition applies on the next reboot or explicit
    # `systemctl restart aigateway`.
    restartIfChanged = false;

    serviceConfig = {
      Type = "oneshot";
      User = "dev";
      Group = "dev";
      # No WorkingDirectory — handled by `cd` in the shim.
      # `docker compose up -d` returns once the stack is detached, so the unit
      # needs RemainAfterExit to stay `active` and remain stoppable (ExecStop
      # is the only thing that ever runs `compose stop`).
      #
      # What `active` does NOT mean: that the stack is healthy. The oneshot
      # succeeded the moment compose detached, and the containers carry
      # `RestartPolicy=no`, so a gateway container that dies or wedges leaves
      # this unit reading `active` forever. That gap is what aigateway-canary
      # (below) exists to close; do not read liveness off this unit.
      RemainAfterExit = true;
      # `cd "$(cat ...)"` resolves the compose dir at every start; the cd
      # fails loudly if the secret/path is missing. `--no-recreate` makes
      # this idempotent and ledger-safe: it creates containers on first boot
      # but only STARTS existing (stopped) ones afterward, never recreating
      # the volume-less postgres. exec replaces bash so systemd tracks docker.
      ExecStart = "${pkgs.bash}/bin/bash -c 'cd \"$(cat /run/secrets/aigateway_dir)\" && exec ${pkgs.docker}/bin/docker compose up -d --no-recreate'";
      # `stop`, NOT `down`: down removes containers and the ephemeral ledger
      # dies with them. stop leaves the stopped containers intact for the
      # next `up -d --no-recreate` to restart in place.
      ExecStop = "${pkgs.bash}/bin/bash -c 'cd \"$(cat /run/secrets/aigateway_dir)\" && exec ${pkgs.docker}/bin/docker compose stop'";
      # Pulling base images on first boot can take a while.
      TimeoutStartSec = "10min";
      # Covers an ExecStart that fails (dockerd not up yet, secret missing).
      # It does NOT cover being stopped: a propagated stop exits `success`,
      # and on-failure ignores success. The 2026-09-13 outage sat here for
      # 2h13m with this line already in place. The flag + wantedBy above is
      # what recovers that case; this only retries a genuinely failed start.
      Restart = "on-failure";
      RestartSec = 30;
    };
  };

  # aigateway liveness canary. Modelled on claude-failover-proxy-canary below;
  # read that one's comments for the forensics/loop-detection rationale, which
  # is identical here. What differs, and why this unit is not a copy:
  #
  #   - INTENT IS THE FLAG. cfp is unconditionally supposed to be up, so its
  #     canary treats `inactive` as an outage. The gateway is opt-in, so
  #     `inactive` is only an outage when ${aigatewayFlag} exists. Without that
  #     distinction this unit would either spam a host that opted out, or stay
  #     silent through exactly the 2026-09-13 failure.
  #   - IT STARTS, NOT ONLY RESTARTS. The failure mode being fixed is "stopped
  #     and nothing ever started it again", so flag-present + not-active =>
  #     `systemctl start`. That alone would have cut a 2h13m outage to <1min.
  #   - IT PROBES HTTP, NOT TCP, and not `is-active` (see RemainAfterExit
  #     above — `active` says nothing about the containers).
  #   - IT HONOURS THE RESET LOCK, defensively rather than because a concrete
  #     race is known. reset-workspace never names this unit or docker, and
  #     the serves' `Wants=` only ever STARTS the gateway, so today the
  #     nightly reset cannot produce a spurious alert here. The check costs
  #     one flock probe and covers the case where the reset grows a step that
  #     does touch the pool's dependencies. (The cfp canary makes the
  #     opposite call and says so; both are defensible, and stating which one
  #     this is matters more than the choice.)
  systemd.services.aigateway-canary = {
    description = "aigateway liveness canary (start/restart the gateway when operator intent says it should be up)";
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "aigateway-canary";
      # A canary that can hang forever is not a canary. A timer will not start
      # a unit that is still `activating`, so ONE hung pass ends supervision
      # permanently and logs nothing while doing it. 900s (not a round
      # multiple of the 60s period, so a chronically slow pass is visibly
      # offset rather than aliasing into the schedule) is far above any
      # legitimate pass, which is seconds.
      TimeoutStartSec = 900;
      ExecStart = "${pkgs.writeShellScript "aigateway-canary" ''
        set -u
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.systemd pkgs.util-linux pkgs.curl pkgs.findutils pkgs.docker ]}

        STATE=/var/lib/aigateway-canary
        UNIT=aigateway.service
        FAILFILE="$STATE/fails"
        WINDOW="$STATE/restart-window"

        # ---- 0. Does the operator want this running at all? -----------------
        # No flag => no opinion. Exit silently; this is the opted-out host.
        if [ ! -e ${aigatewayFlag} ]; then
          rm -f "$FAILFILE"
          exit 0
        fi

        # Defensive: skip while a reset-workspace run holds its lock, so a
        # future reset step that touches the pool's dependencies cannot race
        # this canary. No such step exists today (see the unit comment).
        #
        # Probe the FLOCK, not the file. The lock file is a permanent artifact
        # — reset-workspace creates it once and never unlinks it, so `[ -e ]`
        # means "a reset has run at some point since boot", which on this host
        # was 18 days ago. An existence check here disables the canary forever,
        # silently, and that is not hypothetical: it is what the first version
        # of this script did, and the bug surfaced only because the post-deploy
        # verification stopped the gateway and watched the canary not fix it.
        #
        # fd-based form on purpose: `flock <file> <cmd>` execvp()s the command,
        # which fails on this unit's minimal PATH and misreads as "lock held".
        # Same shape as the frontdoor/plugin canaries above.
        if [ -e /tmp/reset-workspace.lock ]; then
          exec 9< /tmp/reset-workspace.lock
          if ! flock -n -s 9; then
            echo "reset-workspace in progress; skipping this run"
            exit 0
          fi
          exec 9<&-
        fi

        # Shared escalating alerter (pkgs/opencode-drift-alert): throttles a
        # repeat episode on exponential backoff rather than a flat TTL, which
        # is the lesson from the 2026-07-26 frontdoor incident. arg1 is the
        # per-condition state file, arg2 the signature that defines "same
        # episode", arg4/arg5 the initial/max repeat interval. 900/14400 =>
        # t=0, 15m, 45m, 1h45, ... capped at one page per 4h.
        # It never exits non-zero, so a pigeon outage cannot fail this unit.
        alert() {
          ${driftAlert} "$STATE/alert-$1" "$2" "$3" 900 14400
        }

        # ---- 1. Intent says up. Is it? --------------------------------------
        #
        # NEVER FIGHT A JOB THAT IS ALREADY IN FLIGHT. Both transitional states
        # mean systemd is mid-transaction on this unit, and a `systemctl start`
        # in the default `replace` mode CANCELS the installed job — which is
        # how a canary pass that lands during a `nixos-rebuild switch` could
        # cancel stc's own `stop docker.service` and leave the docker config
        # change silently unapplied, on exactly the code path this unit exists
        # to protect. Wait a minute instead; whatever is happening will have
        # settled, and if the outcome is "stopped" the next pass starts it.
        ACTIVE=$(systemctl is-active "$UNIT" 2>/dev/null || true)
        case "$ACTIVE" in
          activating|deactivating|reloading)
            echo "$UNIT is '$ACTIVE' (job in flight); leaving it alone this pass"
            exit 0
            ;;
        esac
        if [ "$ACTIVE" != "active" ]; then
          # This is the 2026-09-13 case: stopped as collateral, nothing to
          # restart it. Start rather than restart -- restart on an inactive
          # oneshot works, but `start` is what this means and keeps the
          # journal honest.
          echo "intent flag present but $UNIT is '$ACTIVE'; starting"
          # Signature is the bare condition, NOT the condition plus $ACTIVE:
          # inactive/failed/unknown are the same outage, and folding the state
          # string into the signature would restart the escalation clock (and
          # fire a fresh page) on every transition within one episode.
          alert down "down" "aigateway was '$ACTIVE' while ${aigatewayFlag} says it should be up; the canary is starting it.

While it was down, every opencode gemini turn failed ECONNREFUSED on :8080, and
cfp's Vertex leg had no backend (the Claude path only survives this while cfp is
over budget and routing to Max).

Most likely cause: something stopped it as collateral and nothing restarted it --
a docker.service stop+start from nixos-rebuild is the known case (bd workstation-f794).

Check:
  systemctl status aigateway.service --no-pager
  journalctl -u aigateway-canary.service -n 50 --no-pager"
          # --job-mode=fail: refuse rather than cancel if some other actor
          # already has a job queued on this unit (see the block comment
          # above). --no-block so a slow first-boot `compose up` cannot hang
          # this pass for the unit's whole 10-minute TimeoutStartSec.
          systemctl start --no-block --job-mode=fail "$UNIT" \
            || echo "start refused (another job is queued); retrying next pass"
          rm -f "$FAILFILE" "$WINDOW"
          exit 0
        fi

        # ---- 2. It claims active. Is it actually serving? -------------------
        # 200 + a body we recognise. A bare status check would accept the
        # 401 that every other path on :8080 returns, which is exactly the
        # "listener up, app not serving" state we care about.
        BODY=$(curl -fsS --max-time 5 ${aigatewayHealthUrl} 2>/dev/null || true)
        case "$BODY" in
          *'"status":"UP"'*)
            # Healthy: clear the episode state, INCLUDING the alert files.
            # driftAlert's backoff counter lives in those, and it only ever
            # grows — leaving them behind means the second outage this host
            # ever has opens at "alert #2, first reported 168h ago", the third
            # opens at severity `error`, and a later one can be suppressed
            # outright because the backoff interval has grown past it. The
            # heal would still happen; the page would not. Same reset the
            # plugin canary does.
            rm -f "$FAILFILE" "$STATE"/alert-*
            # Timestamp of the last observed-healthy pass. The loop detector
            # below needs it to tell "the restart did not work" from "the
            # restart worked and something ELSE broke 20 minutes later" --
            # without it, any second incident inside the 30-minute window is
            # misread as a loop and refused a restart it deserves.
            date +%s > "$STATE/last-healthy"
            exit 0
            ;;
        esac

        FAILS=$(( $(cat "$FAILFILE" 2>/dev/null || echo 0) + 1 ))
        echo "$FAILS" > "$FAILFILE"
        echo "health probe failed ($FAILS consecutive); body='$BODY'"
        # Three consecutive minutes before acting: a single miss is a restart,
        # a GC pause, or a slow first request after idle.
        if [ "$FAILS" -lt 3 ]; then
          exit 0
        fi

        # ---- 3. Restart, with bounded forensics and loop detection ----------
        TS=$(date +%Y%m%dT%H%M%S)
        DUMP="$STATE/wedge-$TS"
        mkdir -p "$DUMP"
        ls -dt "$STATE"/wedge-* 2>/dev/null | tail -n +11 | xargs -r rm -rf || true

        # Loop detection FIRST, so the page says which of the two situations
        # this is before either of them touches dockerd.
        PREV=$(cat "$WINDOW" 2>/dev/null || echo 0)
        LASTOK=$(cat "$STATE/last-healthy" 2>/dev/null || echo 0)
        NOW=$(date +%s)
        RECENT=$(( NOW - PREV ))
        # Looping means: we restarted recently AND it has not been healthy
        # even once since that restart. The second clause is what keeps a
        # genuine second incident inside the window from being refused.
        LOOPING=no
        [ "$PREV" -ne 0 ] && [ "$RECENT" -lt 1800 ] && [ "$LASTOK" -lt "$PREV" ] && LOOPING=yes

        # ALERT BEFORE FORENSICS. The single most likely cause of a wedged
        # gateway is a wedged dockerd, and every forensics command below talks
        # to dockerd. Collecting first would mean the one failure mode most
        # worth paging about is the one where the page never gets sent.
        if [ "$LOOPING" = yes ]; then
          alert loop "loop" "aigateway health is STILL failing ''${RECENT}s after the canary restarted it.

Not restarting again -- a restart that did not help is not worth repeating every
three minutes. This needs a human.

Forensics (containers, gateway logs, stats): $DUMP
  docker compose ps / docker logs dev-gateway-1"
        else
          alert wedge "wedge" "aigateway unit reads active but ${aigatewayHealthUrl} failed $FAILS consecutive probes; restarting it.

The unit is Type=oneshot + RemainAfterExit, and the containers carry
RestartPolicy=no, so a dead or wedged gateway container leaves the unit
reporting 'active' with nothing supervising it. That is what this probe exists
to catch.

Forensics: $DUMP"
        fi

        # The interesting state is the containers', not the oneshot's (it has
        # no MainPID to dump once compose has detached).
        #
        # Every one of these is wrapped in `timeout`: a wedged dockerd makes
        # them block indefinitely, and this unit has no MainPID-based watchdog
        # to notice. A hung oneshot would stop the timer from re-firing (a
        # timer will not start a unit that is still activating), so ONE hang
        # here permanently ends supervision — silently, because a hang logs
        # nothing. `TimeoutStartSec` on the unit is the backstop; these are
        # the belt.
        timeout 30 docker ps -a --filter name=dev- --format '{{.Names}}\t{{.Status}}' \
          > "$DUMP/containers" 2>&1 || true
        timeout 30 docker logs --tail 200 dev-gateway-1 > "$DUMP/gateway.log" 2>&1 || true
        timeout 30 docker stats --no-stream --format '{{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' \
          > "$DUMP/stats" 2>&1 || true

        # A restart that did not help is not worth repeating every three
        # minutes; the page above is the deliverable in that case.
        if [ "$LOOPING" = yes ]; then
          echo "health still failing ''${RECENT}s after the last canary restart; NOT restarting again, forensics in $DUMP"
          rm -f "$FAILFILE"
          exit 0
        fi

        echo "restarting $UNIT (health probe failed x$FAILS); forensics in $DUMP"
        # Same job-mode reasoning as the start above: refuse rather than
        # cancel somebody else's in-flight job.
        systemctl restart --no-block --job-mode=fail "$UNIT" \
          || echo "restart refused (another job is queued); retrying next pass"
        echo "$NOW" > "$WINDOW"
        rm -f "$FAILFILE"
      ''}";
    };
  };

  systemd.timers.aigateway-canary = {
    description = "Minutely aigateway liveness canary";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "1min";
      AccuracySec = "10s";
      Unit = "aigateway-canary.service";
    };
  };

  # claude-failover-proxy (cfp) — the budget-gated failover ROUTER that sits in
  # front of the work aigateway (under-budget -> Vertex) and TeamClaude
  # (over-budget -> personal Claude Max), session-sticky with idle migration
  # (8fe.14 / T13a). Listens on 127.0.0.1:8789. opencode's
  # google-vertex-anthropic baseURL is flipped to this in T13b.
  #
  # BIND ADDRESS (corrected 2026-07-26). This comment previously claimed cfp
  # "binds all interfaces" but ":8789 stays private via GCP's default-deny
  # ingress". Both halves were wrong in a way that mattered:
  #   - teamclaude does NOT bind all interfaces; it is 127.0.0.1:3456.
  #   - GCP default-deny blocks the public internet, but not VPC-internal peers
  #     and not the local docker bridge (172.18.0.1/16). firewall.service is
  #     inactive on this host, so nothing else was filtering either.
  # cfp has no inbound auth and injects the TeamClaude key and the real
  # Anthropic enterprise key on behalf of ANY caller, so a reachable port is a
  # license to spend money — and the enterprise leg is live on any day Vertex
  # is over budget (22 of 25 sampled days). It is now pinned to loopback below,
  # and cfp itself defaults to 127.0.0.1 as of the CFP_LISTEN_HOST change, so
  # this is belt-and-braces rather than the only guard.
  #
  # Startup is network-tolerant: index.ts binds the
  # port and logs the listening line before any upstream call (the TeamClaude
  # availability probe runs voided in a 60s interval), so the unit stays up even
  # if aigateway/teamclaude are momentarily down.
  #
  # Auto-starts on boot (wantedBy multi-user.target).
  systemd.services.claude-failover-proxy = {
    description = "claude-failover-proxy (budget-gated Vertex->Max failover router)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" "teamclaude.service" ];
    wants = [ "teamclaude.service" ];
    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = "dev";
      # Creates/owns /var/lib/claude-failover-proxy for the spend ledger.
      StateDirectory = "claude-failover-proxy";
      Environment = [
        "CFP_LISTEN_PORT=8789"
        # Loopback only. All cfp clients are local to cloudbox. Widening this
        # re-exposes the credential-injecting legs described above, so treat
        # inbound auth as a prerequisite for changing it. NOTE: requires a cfp
        # build containing CFP_LISTEN_HOST; older binaries ignore it and still
        # bind 0.0.0.0.
        "CFP_LISTEN_HOST=127.0.0.1"
        "CFP_AIGATEWAY_URL=http://127.0.0.1:8080"
        "CFP_TEAMCLAUDE_URL=http://127.0.0.1:3456"
        "CFP_BUDGET_DOLLARS=100"
        # Family-aware inversion (cfp v0.9.4+): send Opus to Max ahead of Vertex
        # and leave the paid budget for Fable. Fable costs 2.0x Opus per dollar
        # on Vertex but drains the Max 5h bucket ~4.5x faster per weighted token,
        # so each family was previously on the backend where it is dearest --
        # and Opus was taking 69% of the Vertex budget, pushing Fable onto Max.
        #
        # The reliable win is COST, not 5h-bucket pressure. Moving Opus off the
        # paid tiers adds ~Opus_paid/68M bucket-units while the displaced Fable
        # removes ~4.5*Fable_on_Max/68M, so break-even is ~7M weighted tokens of
        # Fable spilling to Max; days below that raise net Max load. Over
        # 2026-09-06..13 that was four days better, four worse.
        #
        # ONLY the literal string "true" enables it (cfp warns on anything else
        # and stays off) -- note CFP_DISABLE_BILLING_HEADER in the same codebase
        # uses "1", so the convention is not uniform.
        #
        # CURRENTLY OFF (2026-10-20). The premise was Fable on the paid legs and
        # Opus on Max. Since Opus 5.5 shipped, Fable is not used, so the inversion
        # put ALL Claude load on Max and left the $100/day Vertex budget idle:
        # Vertex fell from ~$100/day to <$1/day, four of five Max accounts sat at
        # their weekly limit, and on 2026-10-16 the pool ran fully dry and
        # overflowed to enterprise. Off restores the plain chain for Opus too:
        # Vertex up to its budget, then enterprise up to its budget, then Max.
        # Expect paid spend to return toward ~$100-200/day.
        #
        # Left UNSET rather than "false": unset is off without the startup
        # warning. Re-enable by restoring "CFP_OPUS_MAX_FIRST=true" -- likely
        # worth doing when a new Fable model makes the family split real again.
        #
        # Use-it-or-lose-it (cfp v0.11.0, bead claude-failover-proxy-fs1).
        # Anthropic removed the 5h limit on 2026-10-31, so weekly is the only
        # limit, and about a third of each Max account-week was lapsing unused
        # at reset while the paid legs ran at budget. With this flag, Opus goes
        # to Max while TeamClaude's NEXT target (status `defaultTarget`) is an
        # account in its final weekly window (finalWindowHours = 24 in
        # ~/.config/teamclaude.json; any value above 24 silently disables it),
        # healthy and below 0.98. Otherwise the plain chain above applies.
        # It only spends quota that is about to lapse. The leak is sessions
        # pinned to Max for up to CFP_IDLE_MIGRATE_SECONDS after the window
        # closes. Off = remove the line (unset is off, with no warning).
        "CFP_OPUS_MAX_FINAL_WINDOW=true"
        # Gemini Enterprise agy leg for Claude (cfp >= v0.15.0, bead
        # claude-failover-proxy-du9): CURRENTLY OFF (Anthropic models in
        # Antigravity are being turned off 2026-12-09; Gemini models in agy are
        # unaffected and stay on via CFP_GEMINI_AGY_ENABLED below). Left UNSET
        # rather than "false" (unset is off without the startup warning).
        # Gemini through cfp (cfp >= v0.16.0, bead eng-agent-platform-ul4.28.9):
        # goose-serve's GCP_VERTEX_GEMINI_HOST points at cfp, which sends
        # gemini-4-neon streamGenerateContent to the same seat, sticky per
        # session+model for an hour, up to CFP_GEMINI_AGY_BUDGET_DOLLARS/day
        # (default 200, list price, spend-agy-gemini.json), and forwards all
        # other Gemini traffic unchanged to CFP_AIGATEWAY_URL. Seat failures
        # before the first byte fall back to the gateway. Off = remove the line:
        # Gemini then passes straight through to the gateway.
        "CFP_GEMINI_AGY_ENABLED=true"
        # Adaptive 1h prompt-cache TTL on the Vertex Claude leg (cfp >= v0.17.0,
        # mirroring teamclaude#9): observes all settled Claude responses across
        # backends and upgrades bare cache_control blocks to ttl:"1h" for
        # sessions whose 24h idle-gap mix beats 5m. Off = remove the line.
        "CFP_VERTEX_CACHE_TTL_ADAPTIVE=true"
        "CFP_IDLE_MIGRATE_SECONDS=300"
        "CFP_RESET_HOUR=0"
        # Budget rolls over at local midnight; ET matches the system tz and the
        # 3 AM ET nightly-reset convention. Set explicitly so it never falls
        # back to UTC under systemd.
        "CFP_TZ=America/New_York"
        "CFP_STATE_PATH=/var/lib/claude-failover-proxy/spend.json"
        # Per-request event log (cfp >= v0.9.0). MUST be set explicitly: cfp
        # ships this DISABLED (empty path => off) and deliberately does NOT
        # default it to a sibling of CFP_STATE_PATH the way stats.json and
        # history.jsonl do, because the file records RAW session ids. Without
        # this line the instrumentation is inert and we silently collect
        # nothing — which is the failure mode it exists to eliminate.
        #
        # Why we want it: /stats and history.jsonl are daily AGGREGATES and
        # cannot answer (a) the real session idle-gap distribution, so
        # CFP_IDLE_MIGRATE_SECONDS above stays an unvalidated guess, (b) how
        # much spend accrues to sessions already pinned to a tier after it
        # crossed budget, or (c) a counterfactual cap replay. Two JSONL events
        # per request (route + usage) joined by requestId answer all three.
        #
        # Volume: ~2.5 MB/day at peak observed traffic, ~75 MB at 30-day
        # retention, in the same StateDirectory as the spend ledger.
        "CFP_EVENTS_PATH=/var/lib/claude-failover-proxy/events.jsonl"
        # 30 days, not the tempting 14: the clean 3-account baseline only
        # restarts 2026-07-26, and 14 would age it out before release lag plus
        # weeks of collection plus analysis could consume it. This is also the
        # cfp default, set explicitly so a future default change can't quietly
        # shorten the window.
        "CFP_EVENTS_RETENTION_DAYS=30"
        # Enterprise failover tier: OFF since 2026-11-11, when the employer's
        # Anthropic enterprise API key was retired. cfp disables the tier when
        # CFP_ENTERPRISE_API_KEY is unset, so the chain is now Vertex -> Max.
        # To restore it, re-add the sops secret anthropic_enterprise_api_key, its
        # export in the shim below, and CFP_ENTERPRISE_BUDGET_DOLLARS.
      ];
      # CFP_TEAMCLAUDE_API_KEY is a RAW value (not KEY=VALUE) so it can't go via
      # EnvironmentFile; export it from the sops secret in a shell shim (same pattern as aigateway). set -e makes a
      # missing/unreadable secret fail loud.
      ExecStart = "${pkgs.writeShellScript "claude-failover-proxy-start" ''
        set -euo pipefail
        export CFP_TEAMCLAUDE_API_KEY="$(${pkgs.coreutils}/bin/cat /run/secrets/teamclaude_api_key)"
        exec ${claude-failover-proxy}/bin/claude-failover-proxy
      ''}";
      # Restart=ALWAYS, not on-failure (2026-08-06 outage, 36 minutes).
      #
      # cfp is the baseURL of opencode's google-vertex-anthropic provider, so a
      # dead :8789 is not a degraded mode — it is an immediate ECONNREFUSED on
      # every Claude request, fleet-wide ("Cannot connect to API: Unable to
      # connect", AI_APICallError).
      #
      # On 2026-08-06 13:54:31 a SIGTERM storm of unknown origin hit a broad set
      # of dev-uid daemons within ~900ms. Every peer came back within ~10s;
      # cfp stayed dead for 36 minutes until a human ran `systemctl start`.
      # The sole difference was this line. `Restart=on-failure` does not restart
      # on SIGHUP/SIGINT/SIGTERM/SIGPIPE — systemd scores a clean SIGTERM death
      # as SUCCESS and schedules no restart job at all.
      #
      # (pigeon-daemon is also on-failure and DID come back — only because it
      # installs a SIGTERM handler and exits 143, a non-zero code. That is an
      # accident of the app's exit path, not of the unit config. See bead
      # workstation-cfp-restart-audit.)
      Restart = "always";
      # 5s, down from 10s: matches opencode-frontdoor, the other loopback SPOF
      # in the request path. Every second here is a second of hard failures for
      # every live session, and cfp's startup is network-tolerant (it binds and
      # logs before any upstream call), so there is nothing to wait for.
      RestartSec = 5;
    };
    # Rate limiting DISABLED deliberately (default is 5 starts / 10s, after
    # which systemd gives up and leaves the unit `failed` until a human
    # intervenes). That terminal state is the exact failure this change exists
    # to remove: a silent systemd decision not to restart a component whose
    # absence breaks every session. For a process this cheap, "retry forever at
    # 5s and page a human" strictly dominates "give up quietly" — a start that
    # fails on a transient cause (unreadable sops secret during early boot,
    # e.g.) then heals on its own, and one that fails permanently is caught by
    # claude-failover-proxy-canary's restart-loop alert below rather than by a
    # user noticing their sessions are broken.
    startLimitIntervalSec = 0;
  };

  # claude-failover-proxy liveness canary.
  #
  # WHY IT EXISTS. The 2026-08-06 outage above was discovered only because
  # sessions broke; nothing watched :8789. Restart=always closes the "process
  # died" half of that hole on its own. This canary covers what systemd
  # structurally cannot see:
  #   1. LISTENING BUT WEDGED — the port is bound and the unit is `active`, but
  #      the event loop no longer answers. Identical in shape to the serve/door
  #      wedge documented in the monitoring-serve-pool skill; Restart= never
  #      fires because nothing exits. This branch auto-restarts.
  #   2. RESTART-LOOPING — Restart=always with no start limit (see above) means
  #      a genuinely broken binary retries forever and *silently*. This branch
  #      is the alarm that replaces the start limit we deliberately removed.
  #   3. STOPPED AND STAYING STOPPED — a human `systemctl stop`, or a start that
  #      keeps failing. Alert only; auto-starting would fight an intentional
  #      stop, and repeatedly `start`ing a broken binary is just the restart
  #      loop by another name.
  #
  # PROBE: GET /stats. It is the only unauthenticated endpoint (verified
  # 2026-08-06: /health, /healthz, /readyz, /status and / all return 401), it is
  # served by cfp itself rather than proxied upstream, and it returns JSON, so a
  # parseable body proves the JS loop is actually running rather than merely
  # that the kernel accepted a connection. A bare port check would have said
  # "fine" for the entire wedge class this canary is for.
  #
  # UNKNOWN MUST NEVER ALERT (the rule the frontdoor and teamclaude canaries
  # both learned): an unparseable body or an unexpected status logs a warning
  # and exits 0. Only "no response at all" counts as a wedge.
  systemd.services.claude-failover-proxy-canary = {
    description = "claude-failover-proxy liveness canary (restart wedged cfp, alert when it is down or looping)";
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "claude-failover-proxy-canary";
      ExecStart = "${pkgs.writeShellScript "claude-failover-proxy-canary" ''
        set -u
        # System-service PATH is minimal — be explicit. Deep stack dumps
        # (eu-stack, cpu-io-split) are omitted as on the frontdoor canary:
        # time-to-recovery matters more than depth for a request-path SPOF.
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.systemd pkgs.util-linux pkgs.curl pkgs.findutils pkgs.jq ]}

        STATE=/var/lib/claude-failover-proxy-canary
        UNIT=claude-failover-proxy.service
        PORT=8789
        FAILFILE="$STATE/fails"
        DOWNFILE="$STATE/down-pending"
        WINDOW="$STATE/restart-window"
        NOW=$(date +%s)

        # No /tmp/reset-workspace.lock check: the nightly reset does not touch
        # cfp (it restarts the serve pool and respawns nvims only).

        capture_and_restart() {
          local reason="''${1:-unknown}"
          TS=$(date +%Y%m%dT%H%M%S)
          DUMP="$STATE/wedge-$TS"
          mkdir -p "$DUMP"

          # Bound persistent forensics: keep only the 10 newest wedge dumps.
          ls -dt "$STATE"/wedge-* 2>/dev/null | tail -n +11 | xargs -r rm -rf || true

          PID=$(systemctl show "$UNIT" -p MainPID --value)
          CG=$(systemctl show "$UNIT" -p ControlGroup --value)
          if [ -n "$PID" ] && [ "$PID" != "0" ]; then
            for f in status wchan syscall; do
              cat "/proc/$PID/$f" > "$DUMP/$f" 2>/dev/null || true
            done
            # Per-thread kernel wait channels. Read the SERIES, not one sample:
            # a single wchan reading cannot distinguish a wedged loop from a
            # healthy one caught mid-sleep (monitoring-serve-pool skill).
            for t in /proc/$PID/task/*/; do
              [ -d "$t" ] || continue  # skip the literal glob if the process just died
              tid=$(basename "$t")
              printf '%s %s %s\n' "$tid" "$(cat "$t/wchan" 2>/dev/null)" \
                "$(cat "$t/comm" 2>/dev/null)" >> "$DUMP/threads" 2>/dev/null || true
            done
            i=0
            while [ "$i" -lt 20 ]; do
              printf '%s\n' "$(cat "/proc/$PID/wchan" 2>/dev/null)" >> "$DUMP/wchan-series" 2>/dev/null || true
              sleep 0.1
              i=$((i + 1))
            done
          fi
          if [ -n "$CG" ]; then
            for f in memory.current memory.peak memory.max memory.stat memory.pressure cpu.pressure cgroup.procs; do
              cat "/sys/fs/cgroup$CG/$f" > "$DUMP/$f" 2>/dev/null || true
            done
          fi

          echo "RESTARTING $UNIT (reason: $reason, pid=$PID); forensics in $DUMP"
          systemctl restart "$UNIT"
          rm -f "$FAILFILE"
          # A manual restart zeroes NRestarts; drop the loop baseline with it so
          # the next pass re-seeds instead of reading a negative delta.
          rm -f "$WINDOW"
        }

        # ---- 1. Is it even supposed to be running, and is it? -----------------
        ACTIVE=$(systemctl is-active "$UNIT" 2>/dev/null || true)
        if [ "$ACTIVE" != "active" ]; then
          rm -f "$FAILFILE"
          DOWN_N=$(( $(cat "$DOWNFILE" 2>/dev/null || echo 0) + 1 ))
          echo "$DOWN_N" > "$DOWNFILE"
          echo "WARNING: $UNIT is $ACTIVE ($DOWN_N/2 consecutive)"
          # 2 consecutive (~2 min) so a legitimate restart in flight — including
          # one this canary just issued — cannot page.
          [ "$DOWN_N" -ge 2 ] || exit 0

          DOWN_TEXT=$(cat <<EOF
claude-failover-proxy is $ACTIVE. EVERY opencode Claude request is failing.

opencode's google-vertex-anthropic baseURL points at 127.0.0.1:8789, so with
nothing listening every request is an immediate ECONNREFUSED, surfaced as:
  AI_APICallError: Cannot connect to API: Unable to connect.

The unit is Restart=always with no start limit, so if it is still down it was
either stopped deliberately or it cannot start at all.

To fix (on cloudbox):
  sudo systemctl start claude-failover-proxy
  journalctl -u claude-failover-proxy -n 50 --no-pager

Precedent: 2026-08-06, dead 36 minutes, discovered only by sessions breaking.
EOF
)
          ${driftAlert} "$STATE/down-alerted" "down:$ACTIVE" "$DOWN_TEXT" 900 14400
          exit 0
        fi
        rm -f "$DOWNFILE" "$STATE/down-alerted"

        # ---- 2. Restart-loop detection ----------------------------------------
        # This replaces the StartLimitBurst we deliberately removed: the unit now
        # retries forever, so the loop must be LOUD instead of terminal.
        NR=$(systemctl show "$UNIT" -p NRestarts --value 2>/dev/null || true)
        case "$NR" in
          ""|*[!0-9]*)
            echo "WARNING: could not read NRestarts for $UNIT (unknown; not alerting)"
            ;;
          *)
            W_TS=""; W_NR=""
            # Guarded by -f, NOT by `2>/dev/null` on the redirect: bash reports a
            # failed input redirection on the SHELL's stderr before it applies
            # the command's own 2>/dev/null, so the missing-file case would spam
            # the journal on the very first pass.
            if [ -f "$WINDOW" ]; then
              { read -r W_TS; read -r W_NR; } < "$WINDOW" || true
            fi
            case "$W_TS" in ""|*[!0-9]*) W_TS="" ;; esac
            case "$W_NR" in ""|*[!0-9]*) W_NR="" ;; esac
            # Re-seed the window when it is missing, older than 15 minutes, or
            # when NRestarts went BACKWARDS (a manual restart or a reboot zeroes
            # it, and a negative delta would otherwise wedge the detector).
            if [ -z "$W_TS" ] || [ -z "$W_NR" ] || [ "$((NOW - W_TS))" -ge 900 ] || [ "$NR" -lt "$W_NR" ]; then
              printf '%s\n%s\n' "$NOW" "$NR" > "$WINDOW"
            else
              DELTA=$((NR - W_NR))
              if [ "$DELTA" -ge 5 ]; then
                echo "WARNING: $UNIT restarted $DELTA times in the last $((NOW - W_TS))s"
                LOOP_TEXT=$(cat <<EOF
claude-failover-proxy is restart-looping: $DELTA restarts in $((NOW - W_TS))s.

It is Restart=always with startLimitIntervalSec=0, so it will keep retrying
every 5s forever rather than landing in the failed state. That is deliberate,
but it
means a genuinely broken start is INVISIBLE without this alert. Sessions are
likely seeing intermittent connection failures against 127.0.0.1:8789.

Diagnose (on cloudbox):
  journalctl -u claude-failover-proxy -n 100 --no-pager
  systemctl status claude-failover-proxy

Usual suspects: unreadable /run/secrets/teamclaude_api_key (the ExecStart
shim is set -e), or a
bad cfp binary from a package bump.
EOF
)
                ${driftAlert} "$STATE/loop-alerted" "loop:$W_TS" "$LOOP_TEXT" 900 14400
              fi
            fi
            ;;
        esac

        # ---- 3. Liveness probe -------------------------------------------------
        BODY_FILE=$(mktemp)
        trap 'rm -f "$BODY_FILE"' EXIT

        HTTP_CODE=$(curl -s --max-time 5 --connect-timeout 3 -o "$BODY_FILE" -w "%{http_code}" \
          "http://127.0.0.1:$PORT/stats")
        CURL_EXIT=$?

        # 3a. No HTTP response at all: frozen loop or dead-but-active process.
        if [ "$CURL_EXIT" -ne 0 ] || [ -z "$HTTP_CODE" ] || [ "$HTTP_CODE" -eq 0 ]; then
          THRESHOLD=3
          FAILS=$(( $(cat "$FAILFILE" 2>/dev/null || echo 0) + 1 ))
          echo "$FAILS" > "$FAILFILE"
          echo "WARNING: $UNIT failed /stats ($FAILS/$THRESHOLD consecutive timeouts/failures)"
          # 3 rather than the door's 2: a cfp restart drops in-flight LLM legs
          # and loses the in-memory session->tier stickiness map, so one extra
          # minute of confirmation is cheap insurance against a flap.
          if [ "$FAILS" -ge "$THRESHOLD" ]; then
            capture_and_restart "no response on /stats"
          fi
          exit 0
        fi

        # 3b. 200 with a parseable body: healthy.
        if [ "$HTTP_CODE" -eq 200 ]; then
          UPTIME=$(jq -r 'if .uptimeSeconds == null then "" else .uptimeSeconds end' "$BODY_FILE" 2>/dev/null || echo "")
          case "$UPTIME" in
            ""|*[!0-9.]*)
              # Answered, so the loop is alive — but we could not read it.
              # Unknown never alerts.
              echo "WARNING: /stats returned 200 but uptimeSeconds was unparseable (unknown; not alerting)"
              ;;
            *)
              : # healthy
              ;;
          esac
          rm -f "$FAILFILE"

          # ---- 4. Vertex leg failures (cfp >= v0.12.0, bead claude-failover-proxy-end)
          # cfp now falls back off a failing Vertex leg to Max, so the
          # client usually no longer sees the failure. The condition for shipping
          # that was that failures stay LOUD: page on growth of
          # counters.vertexFailures. Unknown (field missing on an older cfp,
          # unparseable) never alerts.
          #
          # State ($STATE/vertex-failures, one value per line):
          #   day      cfp's .day; the counter is day-scoped and resets at resetHour
          #   paged    counter value covered by the last page that actually went out
          #   seen     counter value at the last pass
          #   seen_ts  epoch of the last pass that saw growth
          # `paged` advances only when the alert helper really sent a page (its
          # state file changed), so a pigeon outage or a backoff-suppressed repeat
          # is retried, and the next page's +N covers everything since the last one.
          # An episode ends after 30 min without growth: the helper's state is
          # cleared so the next failure pages fresh instead of as "#N unresolved".
          # The signature is the day only, NOT the reason: an incident that
          # alternates reasons must not reset the backoff every minute.
          VF_DAY=$(jq -r '.day // ""' "$BODY_FILE" 2>/dev/null || echo "")
          VF_N=$(jq -r '.counters.vertexFailures // ""' "$BODY_FILE" 2>/dev/null || echo "")
          case "$VF_N" in ""|*[!0-9]*) VF_N="" ;; esac
          if [ -n "$VF_DAY" ] && [ -n "$VF_N" ]; then
            VF_BASE="$STATE/vertex-failures"
            VF_ALERTED="$STATE/vertex-alerted"
            B_DAY=""; B_PAGED=""; B_SEEN=""; B_TS=""
            if [ -f "$VF_BASE" ]; then
              { read -r B_DAY; read -r B_PAGED; read -r B_SEEN; read -r B_TS; } < "$VF_BASE" || true
            fi
            for v in B_PAGED B_SEEN B_TS; do
              case "''${!v}" in ""|*[!0-9]*) printf -v "$v" '%s' "" ;; esac
            done
            if [ -z "$B_DAY" ] || [ -z "$B_PAGED" ] || [ -z "$B_SEEN" ]; then
              # First run (or corrupt state): seed, never page on history.
              B_DAY="$VF_DAY"; B_PAGED="$VF_N"; B_SEEN="$VF_N"; B_TS=0
            elif [ "$B_DAY" != "$VF_DAY" ]; then
              # New cfp day: the counter restarted from 0, so 0 is the baseline.
              B_DAY="$VF_DAY"; B_PAGED=0; B_SEEN=0
            elif [ "$VF_N" -lt "$B_SEEN" ]; then
              # Went backwards on the same day (corrupt stats.json): re-seed.
              B_PAGED="$VF_N"; B_SEEN="$VF_N"
            fi
            [ -n "$B_TS" ] || B_TS=0
            if [ "$VF_N" -gt "$B_SEEN" ]; then
              # New growth. If the last growth was >30 min ago, a new episode.
              [ "$((NOW - B_TS))" -lt 1800 ] || rm -f "$VF_ALERTED"
              B_SEEN="$VF_N"; B_TS="$NOW"
            elif [ "$((NOW - B_TS))" -ge 1800 ]; then
              rm -f "$VF_ALERTED"
            fi
            if [ "$VF_N" -gt "$B_PAGED" ]; then
              VF_DELTA=$((VF_N - B_PAGED))
              VF_REASON=$(jq -r '.vertex.lastFailure.reason // "unknown (cfp restarted since)"' "$BODY_FILE" 2>/dev/null || echo unknown)
              VF_STATUS=$(jq -r '.vertex.lastFailure.status // "none"' "$BODY_FILE" 2>/dev/null || echo none)
              VF_SERVED=$(jq -r '.counters.vertexFallbackServed // "?"' "$BODY_FILE" 2>/dev/null || echo "?")
              VF_MAX=$(jq -r '.maxAvailable // "?"' "$BODY_FILE" 2>/dev/null || echo "?")
              case "$VF_REASON" in
                gateway_refused) VF_HINT="aigateway could not resolve the caller's identity: a bad or under-scoped Google credential, Google tokeninfo slow or down, or aigateway's tokeninfo circuit open. Check: docker logs dev-gateway-1 --since 10m" ;;
                threw) VF_HINT="aigateway (127.0.0.1:8080) is unreachable; expect an aigateway-canary page too. Check: docker ps | grep dev-gateway" ;;
                timeout) VF_HINT="Vertex sent no response headers within cfp's header timeout. cfp skips Vertex and re-probes it once a minute until it answers." ;;
                status_403|status_404) VF_HINT="Vertex refused the model (403 / Google 404). This is what a Claude-on-Vertex shutoff looks like." ;;
                status_429) VF_HINT="Vertex rate-limited the request (429)." ;;
                *) VF_HINT="Vertex or aigateway returned status $VF_STATUS." ;;
              esac
              echo "WARNING: cfp vertex leg failures +$VF_DELTA (today $VF_N, last reason=$VF_REASON status=$VF_STATUS)"
              VF_TEXT=$(cat <<EOF
cfp's Vertex leg failed $VF_DELTA time(s) since the last page ($VF_N today). Last: reason=$VF_REASON status=$VF_STATUS.

cfp retries those requests on Max. If Max does not serve, the client gets the error. Right now: Max available=$VF_MAX. Requests served off Vertex today: $VF_SERVED. Fallback costs a cold prompt-cache write.

$VF_HINT

Details (on cloudbox):
  journalctl -u claude-failover-proxy --since -15min | grep 'vertex leg failed'
  curl -s 127.0.0.1:8789/stats | jq '{vertex, c: .counters | {vertexFailures, vertexFallbackServed, vertexSkipped, errors}}'
EOF
)
              BEFORE=$(cat "$VF_ALERTED" 2>/dev/null || true)
              ${driftAlert} "$VF_ALERTED" "vertex:$VF_DAY" "$VF_TEXT" 900 14400
              AFTER=$(cat "$VF_ALERTED" 2>/dev/null || true)
              [ "$BEFORE" = "$AFTER" ] || B_PAGED="$VF_N"
            fi
            printf '%s\n%s\n%s\n%s\n' "$B_DAY" "$B_PAGED" "$B_SEEN" "$B_TS" > "$VF_BASE"
          fi
          exit 0
        fi

        # 3c. Anything else: the loop answered, so it is not wedged.
        echo "WARNING: unexpected /stats HTTP status: $HTTP_CODE (loop alive, not restarting)"
        rm -f "$FAILFILE"
        exit 0
      ''}";
    };
  };

  systemd.timers.claude-failover-proxy-canary = {
    description = "Minutely claude-failover-proxy liveness canary";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "minutely";
      AccuracySec = "15s";
    };
  };

  # opencode-frontdoor — the opaque single-port reverse proxy and session-sticky
  # router for the OpenCode serve pool (§7 isolation kit). It is a stateless
  # single point of failure (SPOF) that binds only to localhost on port 4700
  # (FRONTDOOR_PORT=4700). It features its own MemoryMax ceiling and a dedicated
  # /healthz canary (Task 6.4). Auto-starts on boot, but is completely safe to
  # run because nothing points at it until Phase 7.
  systemd.services.opencode-frontdoor = {
    description = "opencode-frontdoor (opaque single-port reverse proxy for the serve pool)";

    # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
    wantedBy = [ ];

    # DM5/M6: Order after network, pigeon-daemon, and the serve-pool target.
    # Use wants (SOFT deps) only. Do NOT use requires: the front door must still
    # start and gracefully DEGRADE-TO-ANCHOR when pigeon is down (that graceful
    # degrade is a core design invariant; a hard requires would defeat it).
    after = [ "network.target" "pigeon-daemon.service" "opencode-serve-pool.target" ];
    wants = [ "pigeon-daemon.service" "opencode-serve-pool.target" ];

    # Never let `nixos-rebuild switch` restart this unit on a config change:
    # a restart would briefly drop long-lived SSE streams, dropping client
    # connections mid-turn. This is safe because the front door is stateless
    # and resolves targets dynamically. The new definition/package applies on the
    # next reboot or an EXPLICIT `sudo systemctl restart opencode-frontdoor.service`.
    # Later deploy procedure will rebuild, restart, then verify `/healthz`.
    restartIfChanged = false;

    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = "dev";
      Environment = [
        "FRONTDOOR_PORT=4700"
        "PIGEON_DAEMON_URL=http://127.0.0.1:4731"
        # frontdoor-exempt(C3): the door's own upstream; it cannot proxy through itself
        "OPENCODE_ANCHOR_URL=http://127.0.0.1:4096"
        # eon4: pool-invariant `global-ro` reads (the `poolSafe` entries in
        # routes.classification.ts) round-robin across the WHOLE pool instead of
        # concentrating every session-less read on the anchor. Concentration is
        # what made a burst of TUI attaches blow the door's cheap-first-byte
        # budget and return 503 (333 of them on 2026-07-30, still 22 on
        # 2026-08-01 after the caller-side retry landed).
        #
        # Derived from serve-pool.nix — the same single source of truth the serve
        # units and pigeon read — so this list cannot drift from the ports that
        # actually exist. Do NOT hand-write it.
        #
        # Unset => anchor-only, i.e. exactly the pre-eon4 behaviour. That is what
        # lets this env change and the door rebuild land in either order.
        #
        # NB no `frontdoor-exempt` marker: the opacity guard counts LITERAL
        # serve addresses, and this value is interpolated from serve-pool.nix, so
        # the guard does not see a site here. Adding a marker anyway would break
        # its 1:1 site:marker anti-laundering check. (The exemption is real in
        # spirit — these are the door's own upstreams, C3 — it simply has no site
        # to attach to.)
        "FRONTDOOR_POOL_URLS=${servePool.endpointsCsv}"
        # Builtins-only app (no framework reads NODE_ENV) — set for convention/
        # consistency with pigeon-daemon and to future-proof any added dependency.
        "NODE_ENV=production"
        # workstation-9f7a: log 1 in 50 plain 200 GETs on the two high-volume read
        # classes. Everything else — every non-200, every degradation, every
        # mutation — is still logged unconditionally, and a `request_summary` line
        # every 5 min reports the totals including what was sampled away.
        #
        # This value equals the code default; it is written out so the knob is
        # discoverable from the unit rather than only from config.ts. Set it to 1
        # and restart to log everything during an incident (no rebuild needed).
        # Do NOT set it to 0 expecting "off": 0 fails config validation and the
        # door then REFUSES TO START, taking the data plane down. 1 is the off
        # switch.
        #
        # Why: the door emitted ~400k lines/day, 57% of ALL journal volume on this
        # host, holding the shared journal at its 4G cap and evicting every other
        # unit's history down to a ~6 day window. Measured over 6h, 90.2% of those
        # lines were plain 200 GETs, against 19 degradations and 167 5xx.
        "FRONTDOOR_LOG_SAMPLE_N=50"
      ];
      ExecStart = "${opencode-frontdoor}/bin/opencode-frontdoor";
      Restart = "always";
      RestartSec = 5;

      # Memory cap: stream holder (≈1.5G). Deliberately set NO MemoryHigh because,
      # as noted in the monitoring-serve-pool skill rationale, a soft high limit
      # can cause the kernel to throttle and freeze the loop (creating a wedge).
      # Max-only ensures a clean OOM kill + rapid restart recovery (~10s).
      MemoryMax = "1500M";

      # Bounds shutdown: the app has no graceful-drain SIGTERM handler today, so
      # SIGTERM terminates promptly and in-flight SSE connections drop (clients
      # reconnect). This bound is a safety backstop against any future graceful
      # handler hanging indefinitely on never-ending SSE streams.
      TimeoutStopSec = "15s";

      # Raise file descriptor limit: the door doubles connection count (one client
      # socket + one upstream socket per proxied request). With ~900 concurrent
      # connections, we need at least ~1800+ fds, so raise ceiling well above
      # the default to avoid running out of descriptors.
      LimitNOFILE = 65536;
    };
  };

  # This is the front door's own §7-isolation-kit canary (independently restartable SPOF).
  # This timer probes the frontdoor's native /healthz on localhost (3s timeout) once a
  # minute; after 2 consecutive failures it dumps near-instant forensics
  # (/proc status/wchan/syscall + cgroup memory.*) to /var/lib/opencode-frontdoor-canary/
  # and restarts the service. Runs as root (system service).
  systemd.services.opencode-frontdoor-canary = {
    description = "opencode-frontdoor liveness canary (restart wedged front doors)";
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "opencode-frontdoor-canary";
      ExecStart = "${pkgs.writeShellScript "opencode-frontdoor-canary" ''
        set -u
        # System-service PATH is minimal — be explicit.
        # We include coreutils, systemd, util-linux, curl, gnugrep, gnused, findutils, and jq.
        # Deep stack dumps (the serve canary's `eu-stack` native-stack loop and its 2s `cpu-io-split` sample) are omitted to ensure fast recovery.
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.systemd pkgs.util-linux pkgs.curl pkgs.gnugrep pkgs.gnused pkgs.findutils pkgs.jq ]}

        # Serve HTTP Basic credentials for the F4 cross-probe below
        # (workstation-km5f). Resolved at call time so a rotated secret needs no
        # restart of this unit.
        source "${opencode-serve-auth-sh}"
        serve_auth_load

        STATE=/var/lib/opencode-frontdoor-canary
        UNIT=opencode-frontdoor.service
        PORT=4700
        FAILFILE="$STATE/fails"
        SICKFILE="$STATE/sick"

        # Only police units that are supposed to be up. Intentional stops,
        # crash-loop backoff, etc. reset the counters.
        if [ "$(systemctl is-active "$UNIT")" != "active" ]; then
          rm -f "$FAILFILE" "$SICKFILE" "$STATE/drift-pending"
          exit 0
        fi

        # We omit the `/tmp/reset-workspace.lock` check because the nightly reset
        # does not stop/restart the front door, and the no-`-f` probe already
        # tolerates backend bounces.

        # Refactored forensics capture and restart function.
        # The front door is a single point of failure (SPOF) for all opencode access.
        # We do NOT include deep stack checks to minimize time-to-recovery.
        capture_and_restart() {
          # Default the reason under `set -u` so a future arg-less call can't crash recovery.
          local reason="''${1:-unknown}"
          TS=$(date +%Y%m%dT%H%M%S)
          DUMP="$STATE/wedge-$TS"
          mkdir -p "$DUMP"

          # Bound persistent forensics: keep only the 10 newest wedge dumps.
          ls -dt "$STATE"/wedge-* 2>/dev/null | tail -n +11 | xargs -r rm -rf || true

          PID=$(systemctl show "$UNIT" -p MainPID --value)
          CG=$(systemctl show "$UNIT" -p ControlGroup --value)
          if [ -n "$PID" ] && [ "$PID" != "0" ]; then
            for f in status wchan syscall; do
              cat "/proc/$PID/$f" > "$DUMP/$f" 2>/dev/null || true
            done
            # Per-thread kernel wait channels.
            for t in /proc/$PID/task/*/; do
              [ -d "$t" ] || continue  # skip the literal glob if the process just died
              tid=$(basename "$t")
              printf '%s %s %s\n' "$tid" "$(cat "$t/wchan" 2>/dev/null)" \
                "$(cat "$t/comm" 2>/dev/null)" >> "$DUMP/threads" 2>/dev/null || true
            done
          fi
          if [ -n "$CG" ]; then
            for f in memory.current memory.peak memory.max memory.stat memory.pressure cpu.pressure cgroup.procs; do
              cat "/sys/fs/cgroup$CG/$f" > "$DUMP/$f" 2>/dev/null || true
            done
          fi

          echo "RESTARTING $UNIT (reason: $reason, pid=$PID); forensics in $DUMP"
          # Synchronous; blocks up to the door unit's TimeoutStopSec (15s) if the
          # wedged process is slow to die. Acceptable — we're already wedged.
          systemctl restart "$UNIT"
          rm -f "$FAILFILE" "$SICKFILE"
        }

        BODY_FILE=$(mktemp)
        trap 'rm -f "$BODY_FILE"' EXIT

        # Probe the native /healthz WITHOUT -f, capturing both body and HTTP status.
        #
        # Coupling note: The canary's --max-time (5s) MUST exceed the front door's
        # FRONTDOOR_ROUTE_TIMEOUT_MS (default 3000ms) so a healthy-but-degraded 503
        # (both backends slow) is still read as alive; only a true frozen loop /
        # dead process (no response within 5s) counts as a wedge. (If
        # FRONTDOOR_ROUTE_TIMEOUT_MS is ever raised on the door unit, this must be
        # raised too.)
        HTTP_CODE=$(curl -s --max-time 5 --connect-timeout 3 -o "$BODY_FILE" -w "%{http_code}" "http://127.0.0.1:$PORT/healthz")
        CURL_EXIT=$?

        # 1. No HTTP response (curl failed: connection refused or timeout — frozen-loop or dead-process)
        if [ "$CURL_EXIT" -ne 0 ] || [ -z "$HTTP_CODE" ] || [ "$HTTP_CODE" -eq 0 ]; then
          rm -f "$SICKFILE"

          THRESHOLD=2
          FAILS=$(( $(cat "$FAILFILE" 2>/dev/null || echo 0) + 1 ))
          echo "$FAILS" > "$FAILFILE"
          echo "WARNING: $UNIT failed /healthz ($FAILS/$THRESHOLD consecutive timeouts/failures)"

          if [ "$FAILS" -ge "$THRESHOLD" ]; then
            capture_and_restart "no response"
          fi
          exit 0
        fi

        # 2. HTTP 200 -> healthy
        if [ "$HTTP_CODE" -eq 200 ]; then
          rm -f "$FAILFILE" "$SICKFILE"

          # Check pigeon auth and aggregate degrade signals (dx8p Stage 1, Task 8)
          PIGEON_OK=$(jq -r 'if .pigeon == null then "missing" else .pigeon end' "$BODY_FILE" 2>/dev/null || echo "false")
          DEGRADED=$(jq -r 'if .degraded == null then "missing" else .degraded end' "$BODY_FILE" 2>/dev/null || echo "true")
          NOT_ROUTED_MUTATIONS=$(jq -r 'if .notRoutedMutationToAnchor == null then -1 else .notRoutedMutationToAnchor end' "$BODY_FILE" 2>/dev/null || echo "-1")

          if [ "$PIGEON_OK" != "true" ]; then
            echo "WARNING: /healthz reports pigeon is unreachable or unauthenticated (pigeon=$PIGEON_OK)"
          fi
          if [ "$DEGRADED" = "true" ]; then
            echo "WARNING: /healthz reports DEGRADED mode active"
          fi
          if [ "$NOT_ROUTED_MUTATIONS" -gt 0 ]; then
            echo "WARNING: /healthz reports $NOT_ROUTED_MUTATIONS mutating request(s) degraded to anchor (notRoutedMutationToAnchor)"
          fi

          # Pigeon anonymous endpoint auth probe (dx8p Stage 1, Task 8)
          # If pigeon token secret exists on cloudbox (/run/secrets/pigeon_daemon_auth_token), assert anonymous requests 401
          if [ -f "/run/secrets/pigeon_daemon_auth_token" ]; then
            P_SESSIONS=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 "http://127.0.0.1:4731/sessions" || echo "000")
            P_INBOX=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 "http://127.0.0.1:4731/swarm/inbox" || echo "000")
            P_ROUTE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 "http://127.0.0.1:4731/route" || echo "000")
            P_HEALTH=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 "http://127.0.0.1:4731/health" || echo "000")

            if [ "$P_SESSIONS" -ne 401 ]; then
              echo "WARNING: pigeon anonymous GET /sessions returned $P_SESSIONS (expected 401)"
            fi
            if [ "$P_INBOX" -ne 401 ]; then
              echo "WARNING: pigeon anonymous GET /swarm/inbox returned $P_INBOX (expected 401)"
            fi
            if [ "$P_ROUTE" -ne 401 ]; then
              echo "WARNING: pigeon anonymous GET /route returned $P_ROUTE (expected 401)"
            fi
            if [ "$P_HEALTH" -ne 200 ]; then
              echo "WARNING: pigeon anonymous GET /health returned $P_HEALTH (expected 200)"
            fi
          fi

          # Version-drift check (F7/F9/F-D6)
          # Parse version out of the body: {"status":"ok","degraded":...,"version":"/nix/store/..."}
          RUNNING_VER=$(grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$BODY_FILE" | sed -n 's/.*"[[:space:]]*:[[:space:]]*"\([^"]*\)"/\1/p')
          EXECSTART_FULL=$(systemctl show "$UNIT" -p ExecStart --value)
          EXECSTART_PATH=$(echo "$EXECSTART_FULL" | sed -n 's/.*path=\([^ ;]*\).*/\1/p')

          # Both sides must be KNOWN before comparing. RUNNING_VER was already guarded;
          # EXECSTART_PATH was NOT, and it has the same hole the serve canary had
          # (bead workstation-bcmi): if the sed stops matching — a systemd ExecStart
          # format change, or a transient `systemctl show` failure — EXECSTART_PATH is
          # empty, the case falls through to *), and the canary reports "version drift"
          # against an empty execstart. This canary alerts UNCONDITIONALLY (no
          # dangerous-only gating), so that becomes a chat alert on the 2nd pass
          # telling the operator to restart a door that is perfectly healthy. A format
          # change would make it page forever on the 24h TTL. Unknown must never alert.
          if [ -z "$RUNNING_VER" ]; then
            echo "WARNING: could not parse version from /healthz response"
          elif [ -z "$EXECSTART_PATH" ]; then
            echo "WARNING: could not parse ExecStart path for $UNIT; treating as unknown (no alert). Raw: $EXECSTART_FULL"
          else
            case "$EXECSTART_PATH" in
              "$RUNNING_VER"*)
                # Clear throttle file and dampening counter ONLY on confirmed resolution (paths match).
                # Do NOT clear on unparseable /healthz (unknown state could flap and storm).
                rm -f "$STATE/drift-alerted" "$STATE/drift-pending"
                ;;
              *)
                echo "WARNING: version drift: running=$RUNNING_VER execstart=$EXECSTART_PATH"
                DRIFT_PENDING=$(( $(cat "$STATE/drift-pending" 2>/dev/null || echo 0) + 1 ))
                echo "$DRIFT_PENDING" > "$STATE/drift-pending"

                if [ "$DRIFT_PENDING" -ge 2 ]; then
                  DRIFT_TEXT=$(cat <<EOF
opencode-frontdoor is running stale code.

To fix, run:
sudo systemctl restart opencode-frontdoor

IMPORTANT: Also check the serve pool! Restarting only the front door creates dangerous version skew if serves remain on old code.
See Deploy Runbook: .agents/skills/rebuilding/SKILL.md

Running store path: $RUNNING_VER
Installed store path: $EXECSTART_PATH

Note: Restarting opencode-frontdoor drops in-flight SSE legs so pick an appropriate moment to restart.
EOF
)
                  # Throttled chat alert via Pigeon (2026-07-24 incident recovery).
                  # Auto-restart is intentionally omitted: restarting frontdoor drops all
                  # in-flight SSE connections and routing state, turning minor drift into an
                  # outage. A human decides when to restart.
                  # Dampened to alert only after 2 consecutive minutely passes showing drift.
                  # Backoff base 15m, cap 4h. This is the exact call site that produced ONE
                  # page across 12h39m of continuous, correct detection on 2026-07-26.
                  ${driftAlert} "$STATE/drift-alerted" "$RUNNING_VER|$EXECSTART_PATH" "$DRIFT_TEXT" 900 14400
                fi
                ;;
            esac
          fi
          exit 0
        fi

        # 3. HTTP 503 -> F4 cross-probe
        if [ "$HTTP_CODE" -eq 503 ]; then
          # Probe the anchor directly (mirroring door's OPENCODE_ANCHOR_URL = http://127.0.0.1:4096)
          # frontdoor-exempt(C4): canary must tell 'door down' from 'pool down'; through the door they look alike
          ANCHOR_CODE=$(curl -s --max-time 5 --connect-timeout 3 -o /dev/null -w "%{http_code}" \
            ''${SERVE_AUTH_CURL_ARGS[@]+"''${SERVE_AUTH_CURL_ARGS[@]}"} \
            "http://127.0.0.1:4096/global/health")

          # The question this probe answers is "did the anchor ANSWER?", which is
          # what separates door-side sickness from a real backend outage. A 401
          # answers it just as well as a 200 -- the serve is up and serving HTTP.
          #
          # Treating 401 as "down" here would be quietly destructive rather than
          # loud (workstation-km5f): the else-branch below declares "both backends
          # genuinely down" and `rm -f`s BOTH counters, so an armed pool with a
          # stale canary credential would permanently disable door-side-sickness
          # recovery AND reset the door's wedge counter every single minute,
          # suppressing the detector this whole unit exists to provide.
          if [ "$ANCHOR_CODE" -eq 200 ] || [ "$ANCHOR_CODE" -eq 401 ]; then
            if [ "$ANCHOR_CODE" -eq 401 ]; then
              echo "NOTICE: anchor answered 401 (alive, but this canary's serve credential was rejected); treating as reachable for the door-vs-pool verdict"
            fi
            # Anchor is healthy directly, but door says 503 -> door-side sickness!
            # Reset wedge counter since the door's loop is alive
            rm -f "$FAILFILE"

            SICK_THRESHOLD=2 # 2 consecutive ≈ 2 min. A live-traffic SPOF shouldn't sit sick.
            SICK=$(( $(cat "$SICKFILE" 2>/dev/null || echo 0) + 1 ))
            echo "$SICK" > "$SICKFILE"
            echo "WARNING: door reports 503 but anchor healthy directly ($SICK/$SICK_THRESHOLD consecutive): door-side sickness"

            if [ "$SICK" -ge "$SICK_THRESHOLD" ]; then
              capture_and_restart "door-side sickness (anchor healthy but door reports 503)"
            fi
          else
            # Both unreachable directly -> genuine backend outage, not door's fault
            rm -f "$FAILFILE" "$SICKFILE"
            echo "both backends genuinely down (anchor unreachable directly too, status=$ANCHOR_CODE); door alive, not restarting"
          fi
          exit 0
        fi

        # 4. Any other status -> loop is alive, log unexpected status
        echo "WARNING: unexpected /healthz HTTP status: $HTTP_CODE (loop alive, not restarting)"
        rm -f "$FAILFILE" "$SICKFILE"
        exit 0
      ''}";
    };
  };

  systemd.timers.opencode-frontdoor-canary = {
    description = "Minutely OpenCode frontdoor liveness canary";
    # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
    wantedBy = [ ];
    timerConfig = {
      OnCalendar = "minutely";
      AccuracySec = "15s";
    };
  };

  # Nightly workspace reset (3 AM). Replaces the previous serve-only
  # restart with a full workspace reset (kill nvims, clear opencode
  # sessions, restart the opencode-serve-pool.target, respawn nvims). The
  # serve restart still happens — that was the original purpose (memory
  # hygiene, now across all K pooled serves) — but now it's bundled with
  # the rest of the reset.
  #
  # Runs as user `dev` so it can drive the user's tmux server.
  # Passwordless `sudo systemctl restart opencode-serve-pool.target` works
  # because `dev` is in the `wheel` group and `security.sudo.wheelNeedsPassword`
  # is false (set elsewhere in this file).
  systemd.services.nightly-restart-background = {
    description = "Nightly workspace reset (kill nvims, restart opencode-serve-pool, respawn)";
    # Never stop/restart mid-run if goose-cutover activates a new system
    # generation while this oneshot is waiting on goose-cutover@deploy-nightly-1.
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
        # which would hard-exit the whole nightly run before any reset work
        # happened (2026-07 devbox outage). See pkgs/reset-workspace.
        "RESET_WORKSPACE_NO_DETACH=1"
      ];
    };
    script = ''
      # Restart pigeon-daemon (system unit) FIRST so every session created
      # after the reset registers with a fresh daemon.
      # Symmetric with devbox (hosts/devbox/configuration.nix).
      /run/wrappers/bin/sudo systemctl restart pigeon-daemon.service
      # If a goose-cutover deploy is prepared, perform it now before
      # reset-workspace restarts goose-serve. This nightly reset already cuts
      # every running turn, so deploy-nightly-1 skips the D2 quiet window while
      # keeping D4's dry-activate allowlist, verification, rollback, and
      # OnFailure notifications. A failure here must never stop the reset.
      if /run/wrappers/bin/sudo test -f /var/lib/goose-cutover/state.json &&
         [ "$(/run/wrappers/bin/sudo ${pkgs.jq}/bin/jq -r '.phase // ""' /var/lib/goose-cutover/state.json 2>/dev/null || true)" = "prepared" ]; then
        if ! /run/wrappers/bin/sudo ${pkgs.util-linux}/bin/flock -n /var/lib/goose-cutover/run.lock true 2>/dev/null; then
          echo "nightly-restart-background: goose-cutover run.lock is busy; skipping nightly deploy"
        else
          echo "nightly-restart-background: goose-cutover deploy is prepared; running goose-cutover@deploy-nightly-1.service"
          if ! /run/wrappers/bin/sudo systemctl start goose-cutover@deploy-nightly-1.service; then
            echo "WARNING: goose-cutover@deploy-nightly-1.service failed (continuing with nightly reset)" >&2
          fi
        fi
      fi
      # mono's origin is https with the `gh auth git-credential` helper, which
      # needs GH_TOKEN; this system unit has none, so `work --prune-merged`'s
      # fetch failed every night ("could not read Username") and pruning
      # judged merged-ness against a stale origin/main. Optional: a missing
      # secret leaves the old degraded-but-working behaviour.
      if [ -r /run/secrets/github_api_token ]; then
        GH_TOKEN="$(cat /run/secrets/github_api_token)"
        export GH_TOKEN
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

  # System identity
  networking.hostName = "cloudbox";
  time.timeZone = "America/New_York";
  i18n.defaultLocale = "en_US.UTF-8";

  # Jenkins via the Mac's VPN session -- bead workstation-h559.
  #
  # cloudbox cannot reach the work Jenkins directly (source-IP allowlist that
  # only the Mac's VPN egress satisfies; every alternative was measured dead --
  # the reading-jenkins-builds skill's INTERNAL.md has the evidence and the
  # hostname, which is org-identifying and therefore a sops secret, not a
  # literal here).
  #
  # Path:  https://$JENKINS_HOST  (resolves to 127.0.0.1 here, see below)
  #        -> 127.0.0.1:443   systemd-socket-proxyd (root-bound socket, below)
  #        -> 127.0.0.1:8443  sshd RemoteForward opened by the Mac's always-on
  #                           cloudbox-dev-tunnel (scripts/update-ssh-config.sh)
  #        -> Mac dials $JENKINS_HOST:443 over its VPN
  #        -> TLS terminates at Jenkins: SNI and certificate validation intact,
  #           so every URL-driven tool (curl, ba, python) just works.
  #
  # Why the proxy hop instead of forwarding straight to :443: sshd cannot bind a
  # privileged port for a non-root login (PermitRootLogin=no), and a hosts entry
  # to 127.0.0.1 only helps if something answers on 443.
  #
  # Failure mode is loud, not slow: with the Mac asleep nothing listens on 8443,
  # so a request gets an immediate connection refused/reset, not a 10 s hang.
  # A refused connection here means "Mac tunnel is down, retry in ~2 min", NOT
  # "Jenkins is unreachable" -- see the reading-jenkins-builds skill.
  #
  # Disclosed, not hidden: this lends the Mac's VPN identity to a public VM.
  # Bound to loopback only: the NixOS firewall is disabled on this host (GCP
  # rules apply), so never widen these bind addresses.
  #
  # /etc/hosts is rendered at activation from a sops template so the hostname
  # never enters source or the store. Same shape nixpkgs uses for resolved's
  # /etc/resolv.conf -> /run/systemd/resolve/stub-resolv.conf: environment.etc
  # symlinks to a runtime path. The template is the stock hosts content
  # (networking.hostFiles: localhost, this host, the GCP metadata entry) plus
  # one line whose hostname is a sops placeholder substituted when secrets are
  # installed -- no import-from-derivation, no literal. Mode 0444 because
  # sops.templates default to 0400 and /etc/hosts must be world-readable.
  sops.templates.hosts = {
    file = pkgs.concatText "hosts-with-jenkins" (config.networking.hostFiles ++ [
      (pkgs.writeText "jenkins-host-entry" "127.0.0.1 ${config.sops.placeholder.jenkins_host}\n")
    ]);
    mode = "0444";
  };
  environment.etc.hosts.source = lib.mkForce config.sops.templates.hosts.path;

  systemd.sockets.jenkins-mac-proxy = {
    description = "Loopback :443 front for the Mac's Jenkins RemoteForward";
    wantedBy = [ "sockets.target" ];
    listenStreams = [ "127.0.0.1:443" ];
    socketConfig.NoDelay = true;
  };

  systemd.services.jenkins-mac-proxy = {
    description = "Forward loopback :443 to the Mac's Jenkins RemoteForward on :8443";
    requires = [ "jenkins-mac-proxy.socket" ];
    after = [ "jenkins-mac-proxy.socket" ];
    serviceConfig = {
      # Socket is bound by systemd (root); the proxy itself needs no privilege.
      ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=5min 127.0.0.1:8443";
      DynamicUser = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      NoNewPrivileges = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_UNIX" ];
      IPAddressAllow = [ "localhost" ];
      IPAddressDeny = [ "any" ];
    };
  };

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
    cores = 4;      # Max 4 cores per individual build derivation
    extra-substituters = [
      "https://devenv.cachix.org"
    ];
    extra-trusted-public-keys = [
      "devenv.cachix.org-1:w1cLUi8dv3hnoSPGAuibQv+f9TZLr6cv/Hm9XgU50cw="
    ];
    # In-build reactive GC backstop (bead workstation-cvau): if a Nix build
    # pushes root below 40 GiB free, nix-daemon collects dead paths up to
    # 80 GiB free. Intraday GC between builds is handled by nix-gc-floor.nix
    # (120 GiB trigger -> 160 GiB target).
    min-free = 40 * 1024 * 1024 * 1024;   # 40 GiB
    max-free = 80 * 1024 * 1024 * 1024;   # 80 GiB
  };

  # Nix daemon scheduling — treat builds as batch work so interactive
  # sessions (mosh, tmux, opencode) always get CPU/IO priority.
  nix.daemonCPUSchedPolicy = "batch";
  nix.daemonIOSchedClass = "idle";

  # NO CREDENTIAL IN THE NIX-DAEMON (bead eternal-machinery-9zwwd, 2026-12).
  # The daemon used to carry GITHUB_TOKEN (the all-repos github_api_token PAT)
  # through a sops EnvironmentFile so the private claude-failover-proxy assets
  # could be fetched by a FOD. Any FOD naming GITHUB_TOKEN in impureEnvVars
  # could read it, including one submitted through the daemon socket by an em-ci
  # runner container, in the host network namespace. The assets are now seeded
  # into the store by the dev user instead (modules/cfp-prefetch.nix,
  # pkgs/cfp-prefetch). flake.nix's ci-runners-wiring check fails if a token
  # comes back here.
  #
  # Root's nix still goes through the daemon (NIX_REMOTE=daemon for every sudo
  # command), originally so `sudo nixos-rebuild` would get the daemon's token;
  # now so that one builder, under the caps below, does every build.
  environment.etc."nix-remote-daemon.env".text = "NIX_REMOTE=daemon\n";
  security.sudo.extraConfig = ''
    Defaults env_file = /etc/nix-remote-daemon.env
  '';

  # Cap the daemon. em-ci runner containers (hosts/cloudbox/em-ci.nix) build
  # their devenv shells through it, outside their own cgroup caps, and every
  # agent's `nix flake check` lands here too. Half the CPUs and a quarter of the
  # RAM; no swap, so a runaway build is OOM-killed rather than pushed into zram.
  # A big local rebuild that hits this can lift it for the one run:
  #   sudo systemctl set-property --runtime nix-daemon MemoryMax=infinity CPUQuota=
  systemd.services.nix-daemon.serviceConfig = {
    CPUQuota = "800%";
    MemoryMax = "16G";
    MemorySwapMax = "0";
    # An OOM inside the cap kills that one build, not the daemon. This is the
    # default for a Delegate=yes unit today; pinned so it cannot flip to "stop"
    # and take every in-flight build (agents, em-ci, rebuilds) down with it.
    OOMPolicy = "continue";
  };

  # Garbage collection
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 7d";
  };

  # Cap the default system/user journal (bead workstation-cvau). Without an
  # explicit cap, systemd-journald defaulted to 4 GiB on this 787 GiB root.
  # At ~230 MB/day (measured 2026-12-07), 3G retains ~13 days so the 14-day
  # time limit binds without losing weekend/weekly incident forensics.
  # The pigeon journal namespace has its own separate config
  # (journald@pigeon.conf, 2G / 90d) and is unaffected.
  services.journald.settings.Journal = {
    SystemMaxUse = "3G";
    MaxRetentionSec = "14day";
  };

  # System packages
  environment.systemPackages = with pkgs; [
    # Gateway on/off switches — flag and unit flipped together. See their
    # let-bindings at the top of this file for why you should not just
    # `systemctl start aigateway` by hand.
    aigatewayEnable aigatewayDisable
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
    # which doesn't need the plugin set -- but note that it re-tripped this
    # very landmine once (workstation-v8t5): the bare neovim escaped the unit
    # into tmux panes oc-auto-attach created for it. That `path` now lists
    # /home/dev/.nix-profile ahead of pkgs.neovim so the wrapper wins.
    gh gnupg pinentry-curses
    nodejs  # For pigeon
    xvfb  # Provides `Xvfb`; prebuilt Cypress spawns it for headless e2e
    # teamclaude CLI on PATH so Max-account management is a plain `teamclaude
    # login` / `teamclaude accounts` (no store-path resolution). Resolves to the
    # module-level `teamclaude` let-binding above (same derivation the
    # teamclaude.service runs); there is no `pkgs.teamclaude`, so the let-binding
    # wins over `with pkgs;`. Config/tokens live in ~/.config/teamclaude.json.
    teamclaude
  ];

  # Docker (for testcontainers)
  virtualisation.docker.enable = true;

  # Make loopback the default publish address, so a bare `-p 6379:6379` in some
  # compose file cannot reach the wire. TWO settings, because one is not enough
  # -- see "the trap" below.
  #
  # Docker's published ports BYPASS the host firewall -- a published port is
  # `nat PREROUTING -m addrtype --dst-type LOCAL -j DOCKER`, which DNATs before
  # the INPUT decision, so the packet is forwarded rather than input and never
  # meets a filter INPUT chain. On this host that is doubly moot:
  # google-compute-config disables networking.firewall entirely (see the
  # firewall note further down), so GCP's VPC ingress rules are the only
  # external filter there is.
  #
  # And they are permissive. As of 2026-09-13, `default-allow-internal` permits
  # 10.128.0.0/9 on ALL ports, and the project has two ESTABLISHED Azure VPN
  # tunnels whose BGP sessions advertise prefixes inside that /9 (10.132.0.0/24,
  # 10.132.32.0/19, 10.132.64.0/18, 10.132.128.0/24) while GCP advertises
  # 10.142.0.0/20 back out. "Internal" therefore included the Azure ftidev
  # network, not just this VPC. Re-check with `gcloud compute firewall-rules
  # list` and `gcloud compute routers get-status` rather than trusting the
  # prefixes above; they are a snapshot, not an invariant.
  #
  # Found that day, during a review prompted by an unrelated SCC
  # EXTERNALLY_EXPOSED_VM_INSTANCE finding: the aigateway dev compose stack
  # (the dev/docker-compose.yml in mono's aigateway package, started by the
  # aigateway unit above) published 0.0.0.0:5432, 0.0.0.0:6379 and
  # 0.0.0.0:8080. The Redis was redis:7-alpine with an empty requirepass, i.e.
  # unauthenticated, and reachable by anything that could route here. Those
  # three ports were also on SCC External Exposure's scanned-port baseline at
  # the time, so one careless firewall edit on top of it would have produced an
  # instant EXTERNALLY_EXPOSED_DATABASE CRITICAL. Fixing that compose file
  # closes the instance; this narrows the class.
  #
  # THE TRAP: `ip` alone would have done nothing for the stack above.
  # Despite the option name and the one-line `dockerd --help` text, `ip` sets
  # the default binding address for the DEFAULT BRIDGE ONLY (docker0). Every
  # compose project creates its own user-defined bridge network, and those take
  # their default from the per-network option `host_binding_ipv4`, falling back
  # to 0.0.0.0 when unset. docker0 on this host is DOWN with zero containers,
  # so `ip` on its own would have protected exactly nothing.
  #
  # Measured on this host, 2026-09-13, with a throwaway second dockerd (own
  # socket/data-root, live daemon untouched), moby 28.5.2:
  #
  #   --ip=127.0.0.1 alone, container on a user-defined network:
  #       ss -> LISTEN 0.0.0.0:39997        <- still on the wire
  #   both settings, network created afterwards:
  #       ss -> LISTEN 127.0.0.1:39996      <- contained
  #   both settings, explicit `-p 0.0.0.0:39995:80`:
  #       ss -> LISTEN 0.0.0.0:39995        <- escape hatch works
  #
  # `default-network-opts` is applied at network CREATION. Networks that already
  # exist (`docker network inspect <n> --format '{{json .Options}}'` shows `{}`)
  # keep their old behaviour until recreated, and the aigateway unit
  # deliberately never runs `compose down`, so `dev_default` will stay uncovered
  # indefinitely. That is tolerable only because the compose file itself now
  # pins 127.0.0.1.
  #
  # What this does NOT cover, stated plainly because the option names oversell
  # it -- these are DEFAULTS, not enforcement:
  #   * an explicit host IP in the publish spec (`-p 0.0.0.0:x:y`), including
  #     one a tool passes on your behalf. The Supabase CLI does exactly that;
  #     it is why devbox needed a second layer (hosts/devbox/configuration.nix).
  #   * `network_mode: host` containers, which bind eth0 directly and are seen
  #     by neither setting nor by any filter on this host.
  #   * pre-existing networks, per the paragraph above.
  # Only a DOCKER-USER rule covers the first; nothing here covers the second.
  # Devbox installs its DOCKER-USER jump from networking.firewall.extraCommands,
  # which this host has no firewall-start to hang off -- but the DOCKER-USER
  # chain itself does exist here (`FORWARD -j DOCKER-USER` is the first FORWARD
  # rule), so an equivalent layer is a small oneshot unit ordered after
  # docker.service, not an impossibility. Deliberately out of scope here.
  #
  # Containers that genuinely need to be reachable from another host must now
  # say `0.0.0.0:` themselves. Nothing on this box does today: every published
  # port is the aigateway trio, and no compose file under ~/projects publishes
  # with an explicit host IP.
  #
  # Bindings resolve at container START, not at create -- and `live-restore` is
  # false here, so nothing survives a dockerd restart anyway. A container with a
  # bare `-p` and a restart policy therefore flips to loopback on the way back
  # up, without being recreated.
  virtualisation.docker.daemon.settings = {
    ip = "127.0.0.1"; # default bridge (docker0)
    # user-defined bridges: compose projects, testcontainers' Network
    default-network-opts.bridge."com.docker.network.bridge.host_binding_ipv4" =
      "127.0.0.1";
  };

  # Pin GCP metadata server route to eth0 so Docker bridge networks
  # can't steal the 169.254.0.0/16 link-local route and break DNS.
  # Without this, testcontainers' bridge network creates a veth that
  # captures traffic to 169.254.169.254 (GCP's DNS/metadata endpoint).
  networking.interfaces.eth0.ipv4.routes = [
    { address = "169.254.169.254"; prefixLength = 32; }
  ];

  # Keep dhcpcd off container interfaces. By default it manages every
  # interface it is not told to ignore, so each Docker veth got a DHCP client:
  # a raw packet socket bound to the veth, DHCPDISCOVERs into the container,
  # and an IPv4LL 169.254.0.0/16 route when nobody answered (the route the pin
  # above exists to outrank). A raw socket sees frames before netfilter, so a
  # container that ANSWERED could hand the host a lease (routes such as
  # 0.0.0.0/1 via itself, DNS servers via resolvconf), and no firewall rule
  # can stop it. That defeats the isolation of container networks
  # (lgtm-mono-network.nix), which run untrusted PR-head code. Docker
  # configures these interfaces itself; dhcpcd has no business on them.
  # Keep the /32 pin anyway: it is what DNS depends on. Note that the first
  # switch to this config deletes it: the old dhcpcd removes eth0's address on
  # exit, which flushes every eth0 route, and network-addresses-eth0 does not
  # re-run because it did not change. The deploy re-adds it by hand, and the
  # next boot restores it.
  #
  # `persistent`: without it, stopping dhcpcd deconfigures eth0, so every
  # dhcpcd restart (a config change like this one restarts it on switch) drops
  # the VM's address and routes until the new process rebinds. With it, a
  # restart leaves eth0 configured. The switch that FIRST adds it still
  # stops the old, non-persistent process, so it blips once: applied at a
  # quiet hour (03:15 ET, after the nightly restart; Jonathan, 2026-11-18).
  networking.dhcpcd.denyInterfaces = [ "veth*" "docker*" "br-*" "lgtm-sample*" ];  # lgtm-sample* kept: changing this restarts dhcpcd for no gain
  networking.dhcpcd.persistent = true;

  # Turn off gve's hardware receive GRO on eth0. With it on, the 26.11 kernel
  # (6.18.66, booted 2026-12-03 19:56Z) dropped every forwarded TCP data
  # segment that arrived without PSH: they passed tcpdump on eth0 and died in
  # validate_xmit_skb (kfree_skb reason NOT_SPECIFIED) on the way to the docker
  # bridge. Retransmits died the same way, so every TLS handshake from every
  # container hung ("net/http: TLS handshake timeout"), while the host's own
  # sockets, which never forward, were fine. lgtm-mono could not reach GitHub
  # for 2.5 h. The same failure showed at container MTU 1460, so this is not
  # MTU. The previous boot (6.18.64) had none of it. Software GRO still
  # coalesces, so the host loses little. Re-test before removing this: start a
  # container, run curl https://api.github.com in it, then
  # `ethtool -K eth0 rx-gro-hw on`.
  systemd.services.gve-rx-gro-hw-off = {
    description = "Disable gve hardware RX GRO on eth0 (breaks forwarded TCP to containers)";
    # The device too, so a gve unbind/rebind (a new netdev, feature back on)
    # re-runs it; bindsTo stops it when eth0 goes away.
    wantedBy = [ "multi-user.target" "sys-subsystem-net-devices-eth0.device" ];
    bindsTo = [ "sys-subsystem-net-devices-eth0.device" ];
    after = [ "sys-subsystem-net-devices-eth0.device" ];
    before = [ "docker.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = [ pkgs.ethtool pkgs.gnugrep ];
    script = ''
      ethtool -K eth0 rx-gro-hw off
      ethtool -k eth0 | grep -q '^rx-gro-hw: off' || {
        echo "rx-gro-hw is still on for eth0:" >&2
        ethtool -k eth0 | grep rx-gro-hw >&2
        exit 1
      }
      echo "eth0 rx-gro-hw off"
    '';
  };

  # Disable Google OS Login (we manage users/keys declaratively via NixOS)
  security.googleOsLogin.enable = lib.mkForce false;
  users.mutableUsers = false;

  # ---------------------------------------------------------------------------
  # Memory protection — prevent OOM lockups that require hard reset
  # ---------------------------------------------------------------------------

  # Kernel reserves: keep memory available for SSH/kernel even under pressure
  boot.kernel.sysctl = {
    "vm.min_free_kbytes" = 262144;        # 256 MiB — kernel allocation reserve
    "vm.admin_reserve_kbytes" = 262144;   # 256 MiB — root/admin recovery reserve
    "vm.user_reserve_kbytes" = 131072;    # 128 MiB — user recovery reserve
  };

  # Hard memory limit on user slice: hard kill (MemoryMax, not MemoryHigh)
  # when dev workload exceeds 56 GB. Leaves ~6 GB for system/kernel/buffers
  # on the 64 GB (62 GiB) box.
  #
  # MemoryHigh was replaced with MemoryMax for consistency with devbox following
  # the 2026-10-11 incident (docs/plans/2026-10-11-oom-containment-design.md),
  # removing the throttle band. This buys no containment here, because the serves
  # live in a root-level opencode.slice (not under user-1000.slice) and 56G plus
  # the pool exceeds the 62 GiB host, so earlyoom fires first. The real agent cap
  # on this host is oc-agent.slice (MemoryMax=20G, users/dev/home.cloudbox.nix).
  # Also cap user swap usage so system services always have swap headroom.
  systemd.slices."user-1000" = {
    description = "User slice for UID 1000 (dev)";
    sliceConfig = {
      MemoryMax = "56G";
      MemorySwapMax = "24G";
      TasksMax = 4096;      # Enough for Bazel's symlink-forest threads; still caps runaway fan-out
    };
  };

  # sshd's LISTENER is protected from the OOM killer by sshd itself, not by
  # systemd. Do NOT add OOMScoreAdjust = "-1000" here (workstation-o5s1.29).
  #
  # OpenSSH is built with LINUX_OOM_ADJUST: at startup the listener saves its
  # inherited oom_score_adj and sets itself to -1000 (platform_pre_listen ->
  # oom_adjust_setup), and every connection child writes the SAVED value back
  # before becoming sshd-session (platform_post_fork_child ->
  # oom_adjust_restore). Setting -1000 in systemd makes the saved value -1000,
  # so every login shell, the tmux server started from it, and every pane
  # under that -- attach TUIs, nvim, test runners -- ran at -1000: immune to
  # both the kernel OOM killer and earlyoom (which skips -1000 outright).
  # 2026-09-26 snapshot: 44 such processes. It is also the likely source of
  # the -1000 on the vitest workers in the 2026-08-11 investigation (20,621
  # "no killable processes" kernel lines) -- inferred, not traced; that
  # journal has rotated.
  #
  # Killable panes need the companion setting in users/dev/home.cloudbox.nix
  # (tmux-spawn-.scope.d, OOMPolicy=continue): every tmux pane is its own
  # tmux-spawn-*.scope, and systemd's default OOMPolicy=stop would otherwise
  # tear down the WHOLE pane -- shell, nvim with unsaved buffers, scrollback
  # -- after a kernel OOM kill of any one process in it.
  #
  # Verified 2026-09-29 with a throwaway sshd on 127.0.0.1:2222 (same binary),
  # control vs change, reading /proc/*/oom_score_adj:
  #   with OOMScoreAdjust=-1000: listener -1000, sshd-session -1000, shell -1000, tmux pane -1000
  #   without it:                listener -1000, sshd-session 0,     shell 0,     tmux pane 0
  # So removing this keeps the lockout guard (the listener) and returns
  # sessions to the default. If you ever see the LISTENER at 0, the binary
  # lost LINUX_OOM_ADJUST -- check `strings $(which sshd) | grep oom_adjust`.
  #
  # CPUWeight > default (100) ensures SSH remains responsive under load.
  systemd.services.sshd.serviceConfig = {
    CPUWeight = 200;
  };

  # earlyoom: last-resort killer when memory is critically low.
  # Swap threshold set to 100% (always true) so earlyoom triggers on
  # RAM alone — our failure mode exhausts RAM while swap has headroom.
  #
  # Victim selection (earlyoom 1.8.2, kill.c): the kernel's /proc/<pid>/oom_score
  # (which already folds in oom_score_adj), +300 for a --prefer match on the
  # process NAME (comm), -300 for --avoid; highest wins; oom_score_adj=-1000 is
  # never picked. So --prefer is a bias on top of the adj, not an override.
  #
  # The opencode serves (comm `.opencode-wrapp`) are deliberately NOT in
  # --prefer any more, and run at OOMScoreAdjust=0 while everything their bash
  # tool spawns runs at 500 (workstation-o5s1.5). A serve is the most stateful
  # process on the box: killing it orphans every in-flight turn on that member,
  # and under the pressure that gets earlyoom to act, its SIGTERM handler is
  # usually stuck behind a stalled event loop anyway. Its own runaway is bounded
  # by the serve unit's MemoryMax, which does not need earlyoom's help.
  # Kill order now: agent-spawned work (bazel/java/node/tests, adj 500, most
  # also +300) -> system services that are `node` (+300: opencode-frontdoor,
  # pigeon-daemon, teamclaude -- intended: stateless, back in seconds) -> user
  # services in app.slice (adj 200) -> the serves, the interactive tier and the
  # rest of the system (adj 0) -> systemd & co (--avoid) -> the sshd listener
  # (-1000, which sshd sets on itself; see the sshd block below).
  #
  # The interactive tier is everything under tmux: attach TUIs, nvim, pane
  # shells. It sat at -1000 (unkillable) until workstation-o5s1.29, and is at 0
  # only in panes of a tmux server started from an ssh session opened after
  # that change. At 0 it is killable, NOT preferred: attach TUIs (~300-440 MB)
  # still rank below the serves (~2 GB) on oom_score. The --avoid `sshd`
  # pattern does not match the `sshd-session` comm; those are a few MB and
  # effectively never chosen.
  #
  # The serves stay out of --prefer only because their comm is
  # `.opencode-wrapp` (makeWrapper's `.opencode-wrapped`, truncated to 15
  # chars). If opencode ever ships as a bare `bun`/`node` + script, the
  # serves silently re-match `node|bun` below and get the +300 back.
  services.earlyoom = {
    enable = true;
    freeMemThreshold = 10;       # SIGTERM when <10% RAM free (~3.2 GB)
    freeSwapThreshold = 100;     # Always true — trigger on RAM alone
    freeMemKillThreshold = 5;    # SIGKILL when <5% RAM free (~1.6 GB)
    freeSwapKillThreshold = 100; # Always true — trigger on RAM alone
    reportInterval = 15;
    # NixOS 26.05 made dbus-broker the default bus (live here since the
    # 2026-11-26 reboot), so the bus processes are dbus-broker and its launcher,
    # whose 15-char comm is dbus-broker-lau. dbus-daemon stays listed so the
    # rule holds on either implementation.
    extraArgs = [
      "--prefer" "(^|/)(node|bun|bazel|java|kotlin-language-server|docker)$"
      "--avoid" "(^|/)(sshd|systemd|systemd-journald|systemd-logind|dbus-daemon|dbus-broker|dbus-broker-lau|agetty|dhcpcd)$"
    ];
  };

  # SSH server
  # NOTE: google-compute-config.nix already enables openssh.
  # We add hardening overrides on top.
  services.openssh.settings = {
    PermitRootLogin = "no";
    PasswordAuthentication = false;
    KbdInteractiveAuthentication = false;
    X11Forwarding = false;
    StreamLocalBindUnlink = "yes";  # GPG agent forwarding
    # Detect dead clients so stale sessions don't hold remote-forwarded
    # ports (gclpr 2850, CDP 9222/9223, etc.) after a VPN cycle or
    # network drop.  Without this, orphaned sshd sessions linger
    # indefinitely and block new tunnel connections from binding.
    ClientAliveInterval = 30;
    ClientAliveCountMax = 3;
  };

  # Host firewall (overrides google-compute-config.nix's default-off setting).
  # Defence-in-depth alongside GCP VPC ingress rules: only SSH (TCP 22, opened
  # by services.openssh.openFirewall = true) and Mosh (UDP 60000-61000) are
  # accepted on eth0. Loopback (`lo`) is unconditionally accepted by nixos-fw,
  # so all localhost services and SSH RemoteForwards (CDP 9222, gclpr 2850,
  # chatgpt-relay 3033, Jenkins 8443/443) are unaffected.
  networking.firewall.enable = true;
  networking.firewall.allowedUDPPortRanges = [{ from = 60000; to = 61000; }];

  # Layer 2 for Docker published ports (mirrors hosts/devbox/configuration.nix):
  # Docker DNATs published ports in nat PREROUTING before INPUT/nixos-fw, so an
  # explicit `-p 0.0.0.0:x:y` bypasses networking.firewall. Dropping unsolicited
  # eth0-originated forwarded traffic in DOCKER-USER closes that gap while
  # keeping outbound container networking working (RELATED,ESTABLISHED returns)
  # and leaving lgtm-container-network.nix's bridge-scoped rules untouched.
  #
  # Every command is guarded so a failure here can never abort firewall-start
  # before `ip46tables -A INPUT -j nixos-fw` runs.
  networking.firewall.extraCommands = ''
    { iptables -w -N nixos-fw-docker-ext 2>/dev/null || true; } \
      && iptables -w -F nixos-fw-docker-ext \
      && iptables -w -A nixos-fw-docker-ext -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN \
      && iptables -w -A nixos-fw-docker-ext -j DROP \
      && { iptables -w -N DOCKER-USER 2>/dev/null || true; } \
      && { iptables -w -C DOCKER-USER -i eth0 -j nixos-fw-docker-ext 2>/dev/null \
           || iptables -w -I DOCKER-USER 1 -i eth0 -j nixos-fw-docker-ext; } \
      || {
        echo "WARNING: docker external-ingress rules failed to apply; attempting fail-closed recovery" >&2 || true
        iptables -w -N nixos-fw-docker-ext 2>/dev/null || true
        iptables -w -C nixos-fw-docker-ext -j DROP 2>/dev/null \
          || iptables -w -A nixos-fw-docker-ext -j DROP || true
        iptables -w -N DOCKER-USER 2>/dev/null || true
        iptables -w -C DOCKER-USER -i eth0 -j nixos-fw-docker-ext 2>/dev/null \
          || iptables -w -I DOCKER-USER 1 -i eth0 -j nixos-fw-docker-ext || true
        { iptables -w -C nixos-fw-docker-ext -j DROP 2>/dev/null \
            && iptables -w -C DOCKER-USER -i eth0 -j nixos-fw-docker-ext 2>/dev/null; } \
          || echo "CRITICAL: docker external-ingress recovery FAILED; published container ports may be reachable on eth0" >&2 || true
      }
  '';

  networking.firewall.extraStopCommands = ''
    iptables -w -D DOCKER-USER -i eth0 -j nixos-fw-docker-ext 2>/dev/null || true
    iptables -w -F nixos-fw-docker-ext 2>/dev/null || true
    iptables -w -X nixos-fw-docker-ext 2>/dev/null || true
  '';

  # Directories for state (no /persist — all on root disk)
  systemd.tmpfiles.rules = [
    "d /home/dev/.ssh 0700 dev dev -"
    "d /home/dev/projects 0755 dev dev -"
    # Slack file_upload staging area. This is the ONLY directory named in
    # SLACK_MCP_FILE_UPLOAD_PATHS (users/dev/opencode-config.nix), so an agent
    # uploads a local artifact by copying it here first.
    #
    # The parent is listed on purpose, and is not redundant. tmpfiles creates
    # missing parents as root:root 0755, so a leaf-only rule would silently
    # take /tmp/opencode away from dev on any boot where it did not already
    # exist -- breaking the scratch dir every agent session writes to. Naming
    # it keeps it dev-owned. It also fixes what the allowlist root resolves to:
    # the upload server runs EvalSymlinks on each root, so whoever creates
    # /tmp/opencode first in a 1777 /tmp decides what that root means.
    #
    # Caveat, untested: the inherited `q /tmp 1777 root root 10d` rule ages out
    # /tmp contents, and an explicit entry with no age may exempt this subtree
    # from it. In practice that sweep is already not reaping /tmp/opencode
    # (files weeks older than 10d survive it), and disk-cleanup.nix sweeps the
    # large stale trees, so this should be inert either way.
    "d /tmp/opencode 0755 dev dev -"
    "d /tmp/opencode/slack-uploads 0755 dev dev -"
    # Holds the aigateway operator-intent flag (${aigatewayFlag}). The
    # directory must pre-exist the unit: ConditionPathExists is evaluated
    # BEFORE StateDirectory= would create anything, so the unit cannot make
    # its own gate. dev-owned so `aigateway-enable` needs no sudo for the
    # touch (the systemctl start it does is a separate, already-sudo'd step).
    "d /var/lib/aigateway 0755 dev dev -"
    # Dedicated WorkingDirectory for goose-serve.service so serve-only
    # PreToolUse plugins live under /home/dev/.local/state/goose-serve/.agents/plugins
    # instead of user-scope ~/.agents/plugins.
    "d /home/dev/.local 0755 dev dev -"
    "d /home/dev/.local/state 0755 dev dev -"
    "d /home/dev/.local/state/goose-serve 0755 dev dev -"
    # Private PQ-hybrid sops secrets checkout (johnnymo87/workstation-secrets).
    "d /var/lib/workstation-secrets 0700 dev dev -"
  ];

  # User account with stable UID/GID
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
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIjoX7P9gYCGqSbqoIvy/seqAbtzbLAdhaGCYRRVbDR2 johnnymo87@gmail.com"
    ];
  };

  # Root SSH key for bootstrap (google-compute-config.nix handles root separately)
  users.users.root.openssh.authorizedKeys.keys = [
    (import ../ssh-keys.nix).jonathanMldsa
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIjoX7P9gYCGqSbqoIvy/seqAbtzbLAdhaGCYRRVbDR2 johnnymo87@gmail.com"
  ];

  security.sudo.wheelNeedsPassword = false;

  # NOTE: Home-manager runs standalone, not as NixOS module
  # Run: home-manager switch --flake .#cloudbox

  system.stateVersion = "25.11";
}
