# gamebox as an agent dev host: goose-serve and the pigeon daemon, as on devbox
# (epic workstation-qay9). honkd, the canary and goose-agent.slice are user
# units: users/dev/{home.gamebox,goose-agent}.nix.
#
# WHAT ELSE LIVES HERE. gamebox is also eternal-machinery's primary CI pool
# (em-ci.nix) and a game streaming host. So:
#   - every secret below is 0400 dev. Not group-readable: `gamer` shares dev's
#     primary group (users);
#   - em-ci containers see neither /run/secrets nor /home/dev, and both egress
#     fences (container and nixbld) keep jobs off the loopback ports used here
#     (4080, 4280, 4731);
#   - nothing here may give nix-daemon a credential (flake check
#     ci-runners-wiring).
#
# A secret declared here but absent from gamebox.yaml fails sops activation for
# ALL secrets, the CI runners' PAT included. Put the value in gamebox.yaml and
# push the file to gamebox BEFORE merging a new declaration (weekly-reboot
# switches this host to origin/main unattended).
{ config, lib, pkgs, ... }:

let
  devGroup = config.users.users.dev.group;
  devSecret = {
    owner = "dev";
    group = devGroup;
    mode = "0400";
  };

  pigeonNativeCheck = import ../../users/dev/pigeon-native-check.nix {
    inherit pkgs;
    repo = "/home/dev/projects/pigeon";
  };

  agent-secret-env-sh = pkgs.callPackage ../../pkgs/agent-secret-env-sh { };
  gooseAgent = import ../../lib/goose-agent.nix;
  goose-tool-shell = pkgs.callPackage ../../pkgs/goose-tool-shell {
    inherit (gooseAgent) sliceName;
    inherit (gooseAgent.hosts.gamebox) scopeMemoryMax scopeMemorySwapMax;
    dropEnv = [ "GOOSE_SERVER__SECRET_KEY" ];
  };
  gooseSecretMaskList = pkgs.writeText "goose-secret-mask-list" (import ../../lib/goose-secret-mask-list.nix {
    inherit lib;
    inherit (config.sops) secrets;
    user = "dev";
    canary = "/etc/goose/mask-canary";
    identifiers = [ "ccr_worker_url" ];
  });
in
{
  # A wrong flake target here would replace the CI pool's system config.
  system.activationScripts.assertHostname = ''
    expected="gamebox"
    current="$(cat /etc/hostname 2>/dev/null || echo "")"
    if [ -n "$current" ] && [ "$current" != "$expected" ]; then
      echo "FATAL: flake target #$expected is being applied on host '$current'." >&2
      exit 1
    fi
  '';

  sops.secrets = {
    ccr_worker_url = devSecret;
    # gamebox's own worker key (pigeon docs/runbooks/per-machine-credentials.md),
    # revocable on its own. There is no shared-key fallback on this host.
    pigeon_worker_key = devSecret;
    # Bearer token for the pigeon daemon's HTTP API. Generated for gamebox.
    pigeon_daemon_auth_token = devSecret;
    # goose-serve's GOOSE_SERVER__SECRET_KEY = pigeon's PIGEON_GOOSE_ACP_TOKEN =
    # honkd's upstream and downstream secret. Generated for gamebox. Rotating it
    # means restarting goose-serve, honkd (user unit) and pigeon-daemon by hand;
    # no restartUnits, so that a switch never does half of that.
    pigeon_goose_acp_token = devSecret;
    # Incoming webhook for #alerts in gamebox's own Slack workspace.
    pigeon_slack_alarm_webhook = devSecret;
    # gamebox's own fine-grained GitHub token: johnnymo87's repos, write to
    # contents, issues, pull requests, actions and workflows, no administration.
    # Expires 2027-12-30. git itself uses ~/.ssh/id_rsa_github, generated on
    # this host (as is the signing key) and in no sops file.
    github_api_token = devSecret;
    # gamebox's own gclpr clipboard key (base64); public half assets/gclpr/gamebox.pub.
    gclpr_private_key = devSecret;
    # Shared DoltHub push/pull credential for beads (deployDoltCreds,
    # users/dev/home.gamebox.nix). Same value on every host.
    dolthub_jwk = devSecret;
  };

  # The tools agents and their skills expect, and node for pigeon's `npm ci` (the
  # same package the daemon runs, so better-sqlite3 matches). nix-ld lets
  # prebuilt npm and Python binaries run.
  environment.systemPackages = with pkgs; [
    fd fzf gcc gnumake jq nodejs python314 ripgrep unzip uv wget
  ];
  programs.nix-ld.enable = true;

  # Not a secret: a made-up value on goose's mask list, so that `cat` of this
  # file in a goose session shows whether masking works.
  environment.etc."goose/mask-canary".text = builtins.hashString "sha256" "goose mask canary";

  systemd.services.goose-serve = {
    description = "Goose ACP server (backend for pigeon /launch --backend goose)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" "cfp-shaper.service" ];
    after = [ "network-online.target" "cfp-shaper.service" ];

    # Bouncing kills in-flight turns, so do NOT restart on unrelated rebuilds.
    # A changed environment, or a new or rotated secret, reaches goose and its
    # tool shells at the nightly reset (nightly-reset.nix: only when the host is
    # idle), the weekly reboot or `sudo systemctl restart goose-serve`.
    restartIfChanged = false;

    # Full path so goose's tool shells find the system and profile packages.
    path = [ "/run/wrappers" config.system.path "/home/dev/.nix-profile" "/home/dev/.local" ];

    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = devGroup;
      WorkingDirectory = "/home/dev";
      Environment = [
        "HOME=/home/dev"
        "GOOSE_MODE=auto"
        "GOOSE_DISABLE_KEYRING=true"
        # Default provider/model for NEW sessions. Note: GOOSE_PROVIDER/GOOSE_MODEL
        # are only defaults; goose 1.54 switches provider/model per session via
        # ACP set_config_option.
        "GOOSE_PROVIDER=anthropic"
        "GOOSE_MODEL=${import ../../users/dev/default-opus-model.nix}"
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

        # Each tool command in its own capped scope under goose-agent.slice.
        "GOOSE_SHELL=${goose-tool-shell}/bin/bash"

        # Hide known credential values in tool output. A goose without the
        # secret_mask patch ignores this. To turn it off without a build:
        # docs/runbooks/goose-secret-mask.md.
        "GOOSE_SECRET_MASK_LIST=${gooseSecretMaskList}"
      ];
      # Tool commands no longer live in this cgroup, so stopping the unit no
      # longer kills them; without this they would outlive goose and the turn
      # that started them. Stopping every goose-agent scope keeps the
      # pre-6w7i.7 semantics on every stop or restart.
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
        # this serve until the nightly goose-cutover sync moves the link (or
        # `sudo goose-cutover sync` does), so a reboot or crash restart reruns the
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

      # MEMORY CAP. The 15 GiB host is shared with three em-ci runners (5 GiB
      # caps; heaviest jobs measured at 3-4 GiB anon) and, at times, a game. goose
      # itself holds 1-2 GiB; tool commands are not in this cgroup but in
      # goose-agent.slice (5G, lib/goose-agent.nix). Three heavy CI jobs plus a
      # heavy agent build do exceed RAM: the host then swaps (24 GiB, zram first),
      # so everything slows down, CI included. Only with swap nearly full does the
      # kernel kill, CI first (OOMScoreAdjust 800), then a goose tool command
      # (500), goose (0) last. If CI gets slow or flaky under agent load, shrink
      # the slice. The stream pause (em-ci-pause.nix) stops CI, not agents.
      # Max-only, no MemoryHigh, and OOMPolicy=continue, as on devbox (see the
      # comments there).
      MemoryMax = "4G";
      MemorySwapMax = "1G";
      OOMPolicy = "continue";
      # systemd's 1024 soft default is too low for test suites (workstation-6w7i.30).
      LimitNOFILE = 524288;
    };
  };

  # The checkout and its node_modules are set up by hand once: clone
  # ~/projects/pigeon, `npm ci` there, `sudo systemctl start pigeon-daemon` (an
  # unmet ConditionPathExists is not retried). Logs: journalctl --namespace=pigeon -u pigeon-daemon
  # (devbox's unit explains the namespace).
  systemd.services.pigeon-daemon = {
    description = "Pigeon daemon service";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" "goose-serve.service" ];
    after = [ "network-online.target" "goose-serve.service" ];
    path = [ pkgs.nodejs pkgs.bash pkgs.coreutils pkgs.neovim ];
    # Until the checkout exists, skip quietly instead of failing every switch.
    unitConfig.ConditionPathExists = "/home/dev/projects/pigeon/node_modules/tsx/dist/cli.mjs";

    serviceConfig = {
      Type = "simple";
      User = "dev";
      Group = devGroup;
      OOMScoreAdjust = "500";
      # devbox's runs in well under 500M; this only stops a runaway from
      # squeezing the CI runners.
      MemoryMax = "2G";
      WorkingDirectory = "/home/dev/projects/pigeon/packages/daemon";
      Environment = [
        "HOME=/home/dev"
        "NODE_ENV=production"
        "CCR_MACHINE_ID=gamebox"
        "PIGEON_DAEMON_DB_PATH=/home/dev/projects/pigeon/packages/daemon/data/pigeon-daemon.db"
        # honkd's proxy, not goose-serve itself.
        "PIGEON_GOOSE_ACP_URL=ws://127.0.0.1:4280/acp"
        "PIGEON_LAUNCH_DEFAULT_BACKEND=goose"
        # Swarm relay and remote launch; hosts/devbox/configuration.nix says
        # what each line grants. A machine listed in LAUNCH_FROM may start a
        # session here, which can run anything as dev, and dev has passwordless sudo.
        "PIGEON_SWARM_RELAY_ACCEPT_FROM=cloudbox,devbox,macbook"
        "PIGEON_SWARM_RELAY_SEND=1"
        "PIGEON_REMOTE_LAUNCH_FROM=cloudbox,devbox,macbook"
        "PIGEON_REMOTE_LAUNCH_SEND=1"
        # Jonathan's user id in the pigeon gamebox workspace (not a secret): the
        # only sender goose sessions here take prompts from.
        "PIGEON_PULL_ALLOWED_USER_IDS=U0D18RC751P"
        "PIGEON_SLACK_OWNER_USER_ID=U0D18RC751P"
      ];
      ExecStart = "${pkgs.writeShellScript "pigeon-daemon-start" ''
        set -euo pipefail
        # An empty value would start a daemon with no poller, or with its HTTP
        # API unauthenticated: refuse instead.
        need() {
          local val
          val="$(cat "/run/secrets/$1")"
          if [ -z "$val" ]; then
            echo "pigeon-daemon: /run/secrets/$1 is empty" >&2
            exit 1
          fi
          printf '%s' "$val"
        }
        CCR_WORKER_URL="$(need ccr_worker_url)"
        CCR_API_KEY="$(need pigeon_worker_key)"
        PIGEON_GOOSE_ACP_TOKEN="$(need pigeon_goose_acp_token)"
        PIGEON_DAEMON_AUTH_TOKEN="$(need pigeon_daemon_auth_token)"
        # Also what lets this daemon accept launches from other machines.
        PIGEON_SLACK_ALARM_WEBHOOK_URL="$(need pigeon_slack_alarm_webhook)"
        export CCR_WORKER_URL CCR_API_KEY PIGEON_GOOSE_ACP_TOKEN PIGEON_DAEMON_AUTH_TOKEN PIGEON_SLACK_ALARM_WEBHOOK_URL
        ${pigeonNativeCheck}
        exec ${pkgs.nodejs}/bin/node /home/dev/projects/pigeon/node_modules/tsx/dist/cli.mjs /home/dev/projects/pigeon/packages/daemon/src/index.ts
      ''}";
      Restart = "on-failure";
      RestartSec = 5;
      # 78 = pigeonNativeCheck: a restart cannot fix it.
      RestartPreventExitStatus = 78;
      LogNamespace = "pigeon";
      SyslogIdentifier = "pigeon-daemon";
    };
  };

  # Same retention as devbox's pigeon journal namespace.
  environment.etc."systemd/journald@pigeon.conf".text = ''
    [Journal]
    Storage=persistent
    SystemMaxUse=2G
    MaxRetentionSec=90day
    SystemMaxFileSize=32M
  '';
}
