# Devbox-specific home-manager configuration
# Contains systemd services, sops secrets, and other devbox-only features
{ config, pkgs, lib, localPkgs, projects, isDevbox, assetsPath, honkPkg, ... }:

let
  # Shared alert helper (pigeon /alert -> Slack #alerts), same package cloudbox uses.
  driftAlert = pkgs.callPackage ../../pkgs/opencode-drift-alert { };
in
lib.mkIf isDevbox {
  # Linux devbox identity
  home.username = "dev";
  home.homeDirectory = "/home/dev";

  # home.stateVersion for this platform
  home.stateVersion = "25.11";

  # gamebox over Tailscale. Addressed by its tailnet IP because devbox joins
  # the tailnet with --accept-dns=false (no MagicDNS); a node keeps its
  # 100.x address for as long as it stays in the tailnet.
  programs.ssh.settings.gamebox = {
    HostName = "100.123.122.47";
    User = "dev";
    # Dedicated hybrid PQ key; its public half is authorized in hosts/gamebox.
    IdentityFile = "~/.ssh/id_mldsa44_ed25519_gamebox";
    IdentitiesOnly = true;
    HostKeyAlgorithms = "ssh-mldsa44-ed25519";
    ServerAliveInterval = 30;
  };

  # Constrain vitest worker count — default uses all cores, which starves
  # interactive sessions and devenv services when tests run in watch mode.
  home.sessionVariables.VITEST_MAX_WORKERS = "4";  # 16-core box, keep 75% free

  home.sessionVariables.HONK_PIGEON_URL = "http://127.0.0.1:4731";
  home.sessionVariables.HONK_PIGEON_TOKEN_FILE = "/run/secrets/pigeon_daemon_auth_token";

  # Guard: abort activation if running on the wrong machine.
  # Devbox and cloudbox share arch, user, and home dir -- applying the wrong
  # flake target silently deploys incorrect config (wrong secrets, /persist
  # assumptions, wrong pull-workstation target) and is hard to diagnose.
  home.activation.assertPlatform =
    lib.hm.dag.entryBefore [ "writeBoundary" ] ''
      current="$(cat /etc/hostname 2>/dev/null || echo unknown)"
      if [ "$current" != "devbox" ]; then
        echo "FATAL: flake target #dev is for devbox, but running on $current." >&2
        echo "Use --flake .#$current (or the correct target) instead." >&2
        exit 1
      fi
    '';

  # Cloudflare API token for wrangler (from sops-nix secret)
  programs.bash.initExtra = lib.mkAfter ''
    # GitHub API token for gh CLI
    if [ -r /run/secrets/github_api_token ]; then
      export GH_TOKEN="$(cat /run/secrets/github_api_token)"
    fi

    if [ -r /run/secrets/cloudflare_api_token ]; then
      export CLOUDFLARE_API_TOKEN="$(cat /run/secrets/cloudflare_api_token)"
    fi

    # DoltHub REST API token for creating DoltHub databases (v1alpha1 API)
    if [ -r /run/secrets/dolthub_api_token ]; then
      export DOLTHUB_API_TOKEN="$(cat /run/secrets/dolthub_api_token)"
    fi

    # Gemini API key, exported under both conventions from the one secret:
    # GOOGLE_GENERATIVE_AI_API_KEY is what the Vercel AI SDK reads;
    # GEMINI_API_KEY is what Google's google-genai Python SDK reads by default.
    if [ -r /run/secrets/gemini_api_key ]; then
      export GOOGLE_GENERATIVE_AI_API_KEY="$(cat /run/secrets/gemini_api_key)"
      export GEMINI_API_KEY="$GOOGLE_GENERATIVE_AI_API_KEY"
    fi

    # Lichess personal access token, for the Lichess Study API
    # (~/projects/yt-to-lichess).
    if [ -r /run/secrets/lichess_pat ]; then
      export LICHESS_PAT="$(cat /run/secrets/lichess_pat)"
    fi

    # TypeSafe AI API key (jev decision model); typesafe-sdk reads
    # TYPESAFE_API_KEY by default.
    if [ -r /run/secrets/typesafe_api_key ]; then
      export TYPESAFE_API_KEY="$(cat /run/secrets/typesafe_api_key)"
    fi

    # Hetzner Cloud API token; the hcloud CLI reads HCLOUD_TOKEN.
    if [ -r /run/secrets/hcloud_token ]; then
      export HCLOUD_TOKEN="$(cat /run/secrets/hcloud_token)"
    fi

    # OpenAI API key (for tec-codex embeddings via text-embedding-3-small)
    if [ -r /run/secrets/openai_api_key ]; then
      export OPENAI_API_KEY="$(cat /run/secrets/openai_api_key)"
    fi

    # Google Workspace CLI: default to jonathan.mohrbacher@gmail.com
    export GOOGLE_WORKSPACE_CLI_CONFIG_DIR="$HOME/.config/gws"

    switch-gws() {
      case "''${1:-}" in
        default)
          export GOOGLE_WORKSPACE_CLI_CONFIG_DIR="$HOME/.config/gws"
          echo "Switched to default gws account (jonathan.mohrbacher@gmail.com)"
          ;;
        alt)
          export GOOGLE_WORKSPACE_CLI_CONFIG_DIR="$HOME/.config/gws-alt"
          echo "Switched to alt gws account (johnnymo87@gmail.com)"
          ;;
        *)
          echo "Usage: switch-gws default|alt"
          echo "Current: $GOOGLE_WORKSPACE_CLI_CONFIG_DIR"
          return 1
          ;;
      esac
    }
  '';

  # Assemble gws config files from sops secrets at activation time.
  # Creates two config directories for multi-account support:
  #   ~/.config/gws/         (jonathan.mohrbacher@gmail.com)
  #   ~/.config/gws-alt/     (johnnymo87@gmail.com)
  # Use switch-gws default|alt to swap between accounts.
  home.activation.assembleGwsCredentials = lib.hm.dag.entryAfter [ "writeBoundary" "linkGeneration" ] ''
    set -euo pipefail

    assemble_gws_account() {
      local dir="$1"
      local client_id="$2"
      local client_secret="$3"
      local refresh_token="$4"
      local project_id="''${5:-}"

      mkdir -p "$dir"

      # Assemble client_secret.json (OAuth client config for re-auth / token refresh)
      local tmp
      tmp="$(mktemp "''${dir}/client_secret.json.tmp.XXXXXX")"
      if [ -n "$project_id" ]; then
        ${pkgs.jq}/bin/jq -n \
          --arg cid "$client_id" \
          --arg cs "$client_secret" \
          --arg pid "$project_id" \
          '{
            installed: {
              client_id: $cid,
              project_id: $pid,
              auth_uri: "https://accounts.google.com/o/oauth2/auth",
              token_uri: "https://oauth2.googleapis.com/token",
              auth_provider_x509_cert_url: "https://www.googleapis.com/oauth2/v1/certs",
              client_secret: $cs,
              redirect_uris: ["http://localhost"]
            }
          }' > "$tmp"
      else
        ${pkgs.jq}/bin/jq -n \
          --arg cid "$client_id" \
          --arg cs "$client_secret" \
          '{
            installed: {
              client_id: $cid,
              auth_uri: "https://accounts.google.com/o/oauth2/auth",
              token_uri: "https://oauth2.googleapis.com/token",
              auth_provider_x509_cert_url: "https://www.googleapis.com/oauth2/v1/certs",
              client_secret: $cs,
              redirect_uris: ["http://localhost"]
            }
          }' > "$tmp"
      fi
      mv "$tmp" "$dir/client_secret.json"
      chmod 600 "$dir/client_secret.json"

      # Assemble credentials.json (authorized_user tokens for API access)
      tmp="$(mktemp "''${dir}/credentials.json.tmp.XXXXXX")"
      ${pkgs.jq}/bin/jq -n \
        --arg cid "$client_id" \
        --arg cs "$client_secret" \
        --arg rt "$refresh_token" \
        '{
          type: "authorized_user",
          client_id: $cid,
          client_secret: $cs,
          refresh_token: $rt
        }' > "$tmp"
      mv "$tmp" "$dir/credentials.json"
      chmod 600 "$dir/credentials.json"
    }

    # Read default account secrets
    def_cid="" def_cs="" def_rt="" def_pid=""
    [ -r /run/secrets/gws_default_client_id ] && def_cid="$(cat /run/secrets/gws_default_client_id)"
    [ -r /run/secrets/gws_default_client_secret ] && def_cs="$(cat /run/secrets/gws_default_client_secret)"
    [ -r /run/secrets/gws_default_refresh_token ] && def_rt="$(cat /run/secrets/gws_default_refresh_token)"
    [ -r /run/secrets/gws_default_project_id ] && def_pid="$(cat /run/secrets/gws_default_project_id)"

    if [ -n "$def_cid" ] && [ -n "$def_cs" ] && [ -n "$def_rt" ]; then
      assemble_gws_account "$HOME/.config/gws" "$def_cid" "$def_cs" "$def_rt" "$def_pid"
      echo "assembleGwsCredentials: gws assembled"
    else
      echo "assembleGwsCredentials: skipping gws (secrets not available)"
    fi

    # Read alt account secrets
    alt_cid="" alt_cs="" alt_rt="" alt_pid=""
    [ -r /run/secrets/gws_alt_client_id ] && alt_cid="$(cat /run/secrets/gws_alt_client_id)"
    [ -r /run/secrets/gws_alt_client_secret ] && alt_cs="$(cat /run/secrets/gws_alt_client_secret)"
    [ -r /run/secrets/gws_alt_refresh_token ] && alt_rt="$(cat /run/secrets/gws_alt_refresh_token)"
    [ -r /run/secrets/gws_alt_project_id ] && alt_pid="$(cat /run/secrets/gws_alt_project_id)"

    if [ -n "$alt_cid" ] && [ -n "$alt_cs" ] && [ -n "$alt_rt" ]; then
      assemble_gws_account "$HOME/.config/gws-alt" "$alt_cid" "$alt_cs" "$alt_rt" "$alt_pid"
      echo "assembleGwsCredentials: gws-alt assembled"
    else
      echo "assembleGwsCredentials: skipping gws-alt (secrets not available)"
    fi
  '';

  # Deploy the shared DoltHub credential used by `bd dolt push/pull` to back up
  # the git-free beads issue DB (remote configured in .beads/config.yaml). The
  # Ed25519 JWK keypair lives in sops; we materialize it as a real 0600 file at
  # ~/.dolt/creds/<keyid>.jwk and point ~/.dolt/config_global.json at it via the
  # "user.creds" key (merged, not clobbered). The keyid is derived from the
  # public key and is therefore stable/known up front, identical on every host.
  home.activation.deployDoltCreds = lib.hm.dag.entryAfter [ "writeBoundary" "linkGeneration" ] ''
    set -euo pipefail

    keyid="6fnahnt9ls5iud8ac4eulmqf535p13co1jcjrluch86ve"
    secret="/run/secrets/dolthub_jwk"

    if [ ! -r "$secret" ]; then
      echo "deployDoltCreds: skipping (sops secret not available)"
    else
      creds_dir="$HOME/.dolt/creds"
      mkdir -p "$creds_dir"

      tmp="$(mktemp "$creds_dir/$keyid.jwk.tmp.XXXXXX")"
      cat "$secret" > "$tmp"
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

  # Backup /persist to a local tarball (cloud volume not included in Hetzner snapshots)
  home.file.".local/bin/backup-persist" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail

      timestamp=$(${pkgs.coreutils}/bin/date +%Y%m%d-%H%M%S)
      dest="$HOME/persist-backup-$timestamp.tar.gz"

      echo "Backing up /persist to $dest ..."
      sudo ${pkgs.gnutar}/bin/tar czf "$dest" \
        --exclude='persist/lost+found' \
        -C / persist
      sudo chown dev:dev "$dest"
      echo "Backup complete: $dest ($(${pkgs.coreutils}/bin/du -h "$dest" | cut -f1))"
    '';
  };

  # Generate ensure-projects script from declarative manifest
  home.file.".local/bin/ensure-projects" = {
    executable = true;
    text = let
      mkLine = name: p: ''
        ensure_repo ${lib.escapeShellArg name} ${lib.escapeShellArg p.url}
      '';
      lines = lib.concatStringsSep "\n" (lib.mapAttrsToList mkLine projects);
    in ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail

      # Verify SSH key exists
      if [ ! -f "$HOME/.ssh/id_rsa_github" ]; then
        echo "ERROR: GitHub SSH key not found at ~/.ssh/id_rsa_github"
        echo "Run: sudo nixos-rebuild switch --flake .#devbox"
        exit 1
      fi

      base="$HOME/projects"

      ensure_repo() {
        local name="$1"
        local url="$2"
        local dir="$base/$name"

        if [ -d "$dir/.git" ]; then
          echo "OK: $name exists"
          return 0
        fi

        echo "Cloning $name ..."
        ${pkgs.git}/bin/git clone --recursive "$url" "$dir"
      }

      ${lines}

      echo "All projects ready."
    '';
  };

  # A kernel OOM kill inside a tmux pane must kill THAT process, not the pane.
  #
  # tmux puts every pane in its own transient tmux-spawn-<uuid>.scope, and
  # systemd's default OOMPolicy=stop stops the whole unit after an oom_kill in
  # it: the shell, nvim (unsaved buffers), the scrollback, an attach TUI.
  # On devbox panes are ALREADY killable (the tmux server is tmux-main.service,
  # oom_score_adj 200), so this closes a live hazard rather than following
  # from the sshd fix in workstation-aj1m. Mirrors users/dev/home.cloudbox.nix
  # (workstation-o5s1.29). A prefix drop-in applies
  # to transient scopes, including already-running ones at the next user-
  # manager daemon-reload (verified on cloudbox 2026-09-29).
  xdg.configFile."systemd/user/tmux-spawn-.scope.d/oom-policy.conf".text = ''
    # Managed by home-manager (workstation-aj1m). See users/dev/home.devbox.nix.
    [Scope]
    OOMPolicy=continue
  '';

  # Systemd user service to ensure projects on login
  systemd.user.services.ensure-projects = {
    Unit = {
      Description = "Ensure declared dev projects are present in ~/projects";
      After = [ "network-online.target" ];
      Wants = [ "network-online.target" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/ensure-projects";
      StandardOutput = "journal";
      StandardError = "journal";
      Environment = [
        "GIT_SSH_COMMAND=${pkgs.openssh}/bin/ssh"
        "HOME=%h"
      ];
    };
    Install = {
      WantedBy = [ "default.target" ];
    };
  };

  # Auto-expire old home-manager generations
  # System nix.gc runs weekly; this cleans up HM generations daily
  #
  # store.options IS LOAD-BEARING. Without it the cleanup is a bare
  # `nix-collect-garbage`, which deletes no generations at all -- and the
  # system nix.gc runs as root, so it never touches this user's
  # ~/.local/state/nix/profiles/profile either. Every home-manager activation
  # used to add TWO generations to that profile (HM's installPackages did
  # `nix profile remove home-manager-path` then `nix profile install`, even
  # when nothing changed; since hm-atomic-profile.nix it adds one, or none when
  # nothing changed), pull-workstation activates every 4h, and nothing
  # ever expired them: 845 generations had accumulated by 2026-10-01, pinning
  # every past home-manager-path. Expiring them freed 7.6G. Steady-state cost
  # of retention is ~130 MB/day, so 7d (~0.9G) keeps a useful rollback window
  # for the unattended pull-workstation switches without meaningful space.
  services.home-manager.autoExpire = {
    enable = true;
    frequency = "daily";
    timestamp = "-7 days";
    store.cleanup = true;  # Also run nix-collect-garbage for user store
    store.options = "--delete-older-than 7d";  # expire the user nix profile too (see above)
  };

  # Git SSH wrapper for systemd services (avoids Environment= quoting issues)
  home.file.".local/bin/git-ssh-github" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      exec ${pkgs.openssh}/bin/ssh \
        -i "$HOME/.ssh/id_rsa_github" \
        -o IdentitiesOnly=yes \
        -o HostKeyAlgorithms=rsa-sha2-512 \
        -o BatchMode=yes \
        -o StrictHostKeyChecking=yes \
        "$@"
    '';
  };

  # Script to pull workstation updates and apply home-manager
  home.file.".local/bin/pull-workstation" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail

      export GIT_SSH_COMMAND="$HOME/.local/bin/git-ssh-github"

      repo="$HOME/projects/workstation"
      lock_dir="''${XDG_RUNTIME_DIR:-/tmp}"
      lock="$lock_dir/pull-workstation.lock"

      # Prevent concurrent runs
      exec 9>"$lock"
      ${pkgs.util-linux}/bin/flock -n 9 || { echo "Already running"; exit 0; }

      cd "$repo"

      # Skip if tracked files have uncommitted or staged changes.
      # Untracked files alone are ignored: Nix flake evaluation only reads
      # git-tracked files (leaving self.rev clean), and `git pull --ff-only`
      # still refuses to overwrite any non-ignored untracked file that
      # collides with an incoming tracked path.
      if [[ -n "$(${pkgs.git}/bin/git status --porcelain --untracked-files=no)" ]]; then
        echo "Working tree not clean; skipping auto-pull"
        exit 0
      fi
      if [[ -n "$(${pkgs.git}/bin/git status --porcelain)" ]]; then
        echo "Note: ignoring untracked files in working tree"
      fi

      # Fetch and pull if there are updates
      ${pkgs.git}/bin/git fetch origin

      local_rev=$(${pkgs.git}/bin/git rev-parse HEAD)
      remote_rev=$(${pkgs.git}/bin/git rev-parse origin/main)

      if [[ "$local_rev" != "$remote_rev" ]]; then
        echo "Pulling updates..."
        # Fast-forward only (fail if diverged)
        ${pkgs.git}/bin/git pull --ff-only origin main
      else
        echo "Git already up to date"
      fi

      # Seed the private release assets and source trees this checkout needs
      # (ask-question, teamclaude, cfp), BEFORE the switch builds them: the
      # nix-daemon holds no GitHub credential, so an unseeded private path 404s.
      # Run the seeder FROM THIS CHECKOUT, not the installed cfp-prefetch: the
      # installed copy is from the previous switch and may predate a pin or an
      # attribute this checkout brings. It runs as this user, so it finds the
      # token (/run/secrets/github_api_token) and keeps its GC roots in
      # ~/.local/state/cfp-prefetch, as the cfp-prefetch timer does. Building
      # the seeder itself needs no private source. A failure is loud in the log
      # but does not stop the switch: when every private path is already valid
      # (or none is needed) the switch has no use for the seed, and when one is
      # missing the build fails by itself, naming it. Bounded, because this holds
      # the lock the weekly reboot also takes: a hung download must not keep it.
      echo "Seeding private sources..."
      if ! ${pkgs.coreutils}/bin/timeout 10m ${pkgs.nix}/bin/nix run "$repo#cfp-prefetch" -- --flake "$repo"; then
        echo "WARNING: cfp-prefetch failed (see above); switching anyway. If a private path is missing the build below fails with a 404." >&2
      fi

      # Always attempt switch (handles retry after failed switch).
      # Runs the home-manager CLI pinned by the pulled repo's own flake.lock
      # rather than fetching an unpinned branch tip from GitHub; falls back
      # only if a rollback lands on a commit before `#home-manager` was exposed.
      echo "Applying home-manager..."
      if ${pkgs.nix}/bin/nix eval "$repo#packages.aarch64-linux.home-manager.name" >/dev/null 2>&1; then
        ${pkgs.nix}/bin/nix run "$repo#home-manager" -- switch --flake "$repo#dev"
      else
        ${pkgs.nix}/bin/nix run github:nix-community/home-manager/release-26.11 -- switch --flake "$repo#dev"
      fi

      echo "Update complete"
    '';
  };

  # Systemd service to pull and apply workstation updates
  systemd.user.services.pull-workstation = {
    Unit = {
      Description = "Pull workstation updates and apply home-manager";
      # DO NOT REMOVE. This unit runs the switch, so a switch that changes this
      # unit's file (any bump of pkgs.nix/pkgs.git in PATH below) makes sd-switch
      # stop it -- killing the activation from inside, after it has stopped the
      # other changed units and before it starts them again. The generation never
      # becomes current, so every later run repeats the same stop and dies the
      # same way. Happened on devbox 2026-11-25 with the 26.05 bump (#975):
      # teamclaude stayed down and every Anthropic request through cfp-shaper
      # (:3457) failed with 502. keep-old leaves the running oneshot alone; the
      # next run picks up the new unit file after the daemon-reload.
      X-SwitchMethod = "keep-old";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/pull-workstation";
      StandardOutput = "journal";
      StandardError = "journal";
      Nice = 15;                          # Low scheduling priority
      CPUQuota = "200%";                  # Hard cap at 2 cores (of 16)
      IOSchedulingClass = "idle";         # Yield IO to interactive work
      Environment = [
        "HOME=%h"
        "PATH=${pkgs.nix}/bin:${pkgs.git}/bin:/run/current-system/sw/bin:/run/wrappers/bin"
      ];
    };
  };

  # Timer: run at startup + every 4 hours
  systemd.user.timers.pull-workstation = {
    Unit = {
      Description = "Pull workstation updates periodically";
    };
    Timer = {
      OnStartupSec = "10min";        # Run 10min after boot/login
      OnUnitInactiveSec = "4h";       # Then every 4h after last run
      RandomizedDelaySec = "15min";   # Jitter to avoid thundering herd
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # TeamClaude CLI on PATH so the interactive seed flow works:
  #   teamclaude login        # PKCE OAuth, one per Max account (needs TTY+browser)
  #   teamclaude accounts     # verify
  #   teamclaude probe 90     # enable the proactive usage probe (reads
  #                           # /api/oauth/usage every 90s; no quota spend). This
   #                           # is what populates scoped weekly limits (Opus/Sonnet/Fable)
  #                           # so the model-aware failover routes proactively.
  # NOTE: `probe` persists quotaProbeSeconds into the writable runtime config
  # (~/.config/teamclaude.json), so it survives restarts but is LOST on a full
  # reseed — re-run it as part of any from-scratch seed (alongside `login`).
  # Nix-packaged (pkgs/teamclaude) — pulled + installed by home-manager, no checkout.
  # hcloud: Hetzner CLI, authenticated by HCLOUD_TOKEN (sops hcloud_token).
  home.packages = [ localPkgs.teamclaude localPkgs.whatsapp-mcp pkgs.hcloud honkPkg ];

  # TeamClaude: multi-account Claude Max rotator. A local Anthropic-API proxy on
  # 127.0.0.1:3456 that rotates across personal Max accounts and injects the
  # active account's OAuth token. devbox is the "play" box (no Vertex/aigateway),
  # so this is the personal-Claude analog of cloudbox's cfp router — minus the
  # budget gating, which is meaningless without Vertex spend to cap.
  #
  # CONFIG IS RUNTIME STATE (NOT nix-managed): teamclaude reads + REWRITES
  # ~/.config/teamclaude.json (OAuth tokens auto-refresh + persist), so it must
  # stay writable + persistent. Accounts are added out-of-band via the
  # interactive `teamclaude login` (PKCE OAuth, needs a TTY + browser); this unit
  # only RUNS an already-seeded config.
  #
  # SEED-FIRST: with zero accounts the server exits 1 ("No accounts configured")
  # and Restart=always would crash-loop. ConditionPathExists gates the unit on
  # the config file; the StartLimit caps the residual loop.
  #
  # BUT THAT GATE IS WEAKER THAN IT LOOKS, and this comment used to overstate it.
  # "Stays inactive (not failed) until you have logged in" is FALSE: teamclaude's
  # `loadOrCreateConfig()` writes a default config with `accounts: []` on almost
  # any CLI invocation, and notably at the TOP of `teamclaude login` BEFORE the
  # OAuth flow -- so an aborted login creates the file, satisfies
  # ConditionPathExists, and the unit crash-loops to `failed` rather than staying
  # inactive. `teamclaude remove` of the last account gets you there too.
  # `teamclaude accounts` is the check.
  #
  # The unit now agrees: the `ExecCondition=` below runs `teamclaude-seeded`,
  # so a zero-account config is SKIPPED (inactive, Result=success) instead of
  # crash-looping to failed.
  #
  # ConditionPathExists and the StartLimit both STAY. The former is a cheaper
  # first gate; the latter still matters because `resolveAccounts()` can reduce a
  # non-empty accounts list to nothing at runtime (every entry disabled or
  # unusable), and the server exits 1 on that too -- which no static read of the
  # config file can predict.
  #
  # After `teamclaude login`, run `systemctl --user enable --now teamclaude`.
  #
  # BIND + AUTH: index.js listens on all interfaces (can't pass a host without
  # patching the checkout), but two backstops keep :3456 private — (1) devbox's
  # NixOS firewall does NOT open TCP 3456, and (2) the proxy's own auth gate
  # requires x-api-key for non-localhost clients. Local clients connect via
  # 127.0.0.1 (localhost-exempt), so no key is needed locally.
  systemd.user.services.teamclaude = {
    Unit = {
      Description = "TeamClaude (multi-account Claude Max rotator)";
      After = [ "network-online.target" ];
      Wants = [ "network-online.target" ];
      ConditionPathExists = "%h/.config/teamclaude.json";
      StartLimitIntervalSec = 300;
      StartLimitBurst = 5;
      # Every live agent turn on devbox goes through this proxy, so a restart
      # cuts them all. Do not let a routine (or the unattended 4-hourly
      # pull-workstation) home-manager switch bounce it: sd-switch leaves a
      # running instance alone, and a new build takes effect only on an
      # explicit, scheduled restart (detached `systemd-run --user`, at a quiet
      # time). Bead workstation-dkts.5.
      X-SwitchMethod = "keep-old";
    };
    Service = {
      Type = "simple";
      WorkingDirectory = config.home.homeDirectory;
      Environment = [
        "HOME=${config.home.homeDirectory}"
        # Node's happy-eyeballs gives each address family 250 ms by default.
        # devbox's IPv4 RTT to Cloudflare reached ~540 ms during the 2026-12-02
        # episodes, so a slow-but-working route was declared dead at ~265 ms
        # ("connect ETIMEDOUT 160.79.104.10; connect ENETUNREACH 2607:...").
        # 3 s per attempt. Bead workstation-dkts.5.
        "NODE_OPTIONS=--network-family-autoselection-attempt-timeout=3000"
        # Pin the config path so it never depends on XDG_CONFIG_HOME.
        "TEAMCLAUDE_CONFIG=${config.home.homeDirectory}/.config/teamclaude.json"
        # Quota experiment (bead workstation-ynoq.1, johnnymo87/teamclaude#6).
        # Sessions listed in this file (and their direct subagents) get a 1h
        # prompt-cache TTL instead of 5m; hot-reloaded, missing file = off.
        # Not a credentials file: safe to read and edit by hand.
        "TEAMCLAUDE_CACHE_TTL_FILE=${config.home.homeDirectory}/.config/teamclaude-cache-ttl.json"
        # One JSONL line per settled response (tokens by class incl. 5m/1h cache
        # writes, this response's 7d/5h utilization) for the quota fit (ynoq.2).
        "TEAMCLAUDE_USAGE_LOG=${config.home.homeDirectory}/.local/state/teamclaude/usage.jsonl"
        # A user service does not inherit the interactive login PATH; node is
        # already baked into the wrapper, but keep the standard set for parity.
        "PATH=/run/wrappers/bin:/run/current-system/sw/bin:${config.home.homeDirectory}/.nix-profile/bin"
      ];
      # ExecCondition, not ExecStartPre: a non-zero ExecCondition in 1-254 makes
      # systemd SKIP the unit cleanly (ActiveState=inactive, Result=success,
      # NRestarts=0, journal "Skipped due to 'exec-condition'"), and Restart=
      # always explicitly does not retry a condition-skip. ExecStartPre would
      # FAIL the unit and re-arm the restart loop this is here to remove.
      # Verified on this systemd (258.7) with a throwaway transient unit.
      #
      # This is the gate ConditionPathExists above cannot be: existence of the
      # config is not evidence of a usable config (see the SEED-FIRST comment).
      # `teamclaude-seeded` is the single shared implementation of that check --
      # the darwin wrapper and injectTeamclaudeBaseUrl call the same binary.
      #
      # TRADEOFF, worth knowing before you debug it: a skip is QUIET. After an
      # aborted `teamclaude login`, `systemctl --user start teamclaude` now exits
      # 0 and prints nothing, leaving the unit inactive(dead); only the journal
      # says why. The previous behaviour -- crash-loop to `failed` -- was loud
      # but wrong. `teamclaude accounts` is the check.
      ExecCondition = "${localPkgs.teamclaude}/bin/teamclaude-seeded";
      ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p ${config.home.homeDirectory}/.local/state/teamclaude";
      ExecStart = "${localPkgs.teamclaude}/bin/teamclaude server --headless";
      Restart = "always";
      RestartSec = 10;
    };
    Install = {
      WantedBy = [ "default.target" ];
    };
  };

  systemd.user.services.honkd = {
    Unit = {
      Description = "honkd - durable ACP proxy for goose";
      After = [ "network.target" ];
      X-SwitchMethod = "keep-old";
      StartLimitIntervalSec = 0;
    };
    Service = {
      Type = "simple";
      ExecStart = "${honkPkg}/bin/honkd --listen 127.0.0.1:4280 --models-file ${import ./honk-models.nix { inherit pkgs; }} --upstream http://127.0.0.1:4080/acp --allow-production-upstream --upstream-secret-file /run/secrets/pigeon_goose_acp_token --turn-hook-url http://127.0.0.1:4731/goose/turn-event --turn-hook-token-file /run/secrets/pigeon_daemon_auth_token --mcp-catalog ${config.home.homeDirectory}/.config/honk/mcp-catalog.json ${import ./honk-mcp-allow-tools.nix { inherit lib; datadog = false; whatsapp = true; }} --mcp-remote-bin ${config.home.homeDirectory}/.nix-profile/bin/mcp-remote --mcp-self-grant --swarm-default --project-mcp --session-tags-bin ${config.home.homeDirectory}/.nix-profile/bin/session-tags --swarm-mcp-bin ${config.home.homeDirectory}/.nix-profile/bin/honk --swarm-pigeon-url http://127.0.0.1:4731 --swarm-pigeon-token-file /run/secrets/pigeon_daemon_auth_token";
      Restart = "always";
      RestartSec = 5;
      RestartSteps = 10;
      RestartMaxDelaySec = 300;
      # 2G since 2026-11-23 (workstation-6w7i.30): at 1G it sat at 846M current,
      # 889M peak (87%) carrying two coordinators and a handful of sessions, and
      # it is about to proxy every devbox program worker too. honk#52
      # (honk-9qf.37) removed the growth (Value-tree logs, glibc arenas, parallel
      # export rebuilds); 2G now stays as a runaway guard, same as cloudbox (see
      # the honkd unit comment in home.cloudbox.nix for the sizing).
      MemoryMax = "2G";
      MemorySwapMax = "0";
    };
    Install = {
      WantedBy = [ "default.target" ];
    };
  };

  # Stable token pre-seed: ensure ~/.local/state/honk exists (0700) and
  # ~/.local/state/honk/secret is a symlink to /run/secrets/pigeon_goose_acp_token.
  # L+ atomically replaces any regular file or broken symlink natively at
  # configuration time. This must exist before honkd's first start, because
  # otherwise honkd mints a random downstream secret and pigeon's token stops matching.
  systemd.user.tmpfiles.rules = [
    "d %h/.local/state/honk 0700 - - -"
    "L+ %h/.local/state/honk/secret - - - - /run/secrets/pigeon_goose_acp_token"
  ];

  # `coordinator` is installed on every host by users/dev/agent-skills.nix.

  # Single-contact scoped WhatsApp daemon backing the `whatsapp` MCP server
  # (users/dev/mcp-catalog.nix). Owns the single whatsmeow linked-device
  # connection so concurrent goose sessions never hit 440 StreamReplaced.
  # Stays in standby when unpaired or unconfigured; pair via `whatsapp-mcp pair`
  # and configure the single allowlisted contact via `whatsapp-mcp set-contact`.
  systemd.user.services.whatsapp-mcp = {
    Unit = {
      Description = "whatsapp-mcp daemon (single-contact scoped WhatsApp MCP backend)";
      After = [ "network-online.target" ];
    };
    Service = {
      Type = "simple";
      ExecStart = "${localPkgs.whatsapp-mcp}/bin/whatsapp-mcp daemon";
      Restart = "on-failure";
      RestartSec = 10;
      MemoryMax = "512M";
      UMask = "0077";
    };
    Install = {
      WantedBy = [ "default.target" ];
    };
  };

  # ---- stall-watch dead-man watcher (same as cloudbox's) ---------------------
  # devbox runs its own stall-watch for its own programs since 2026-11-04 (the
  # stall-watch units themselves are installed imperatively from the private
  # repo, as on cloudbox). This watcher is declarative ON PURPOSE: a watchdog
  # co-located with its subject cannot report the subject's absence. Rationale
  # and tuning: the lane-deadman-watch-stall-watch block in home.cloudbox.nix.
  # The expect file is the "this host expects stall-watch" switch; delete the
  # block to stop watching, not the file.
  home.file.".local/bin/lane-deadman-watch" = {
    source = "${assetsPath}/scripts/lane-deadman-watch";
    executable = true;
  };

  home.file.".config/lanes/expect-stall-watch".text = ''
    stall-watch is expected to be alive on this host.
    Managed by home-manager (users/dev/home.devbox.nix).
    Consumed by lane-deadman-watch. This is NOT the lane's arming flag.
  '';

  systemd.user.services.lane-deadman-watch-stall-watch = {
    Unit.Description = "Alarm if stall-watch has quietly stopped running";
    Service = {
      Type = "oneshot";
      # Interpreter explicit: a user unit's PATH cannot resolve `env bash`.
      ExecStart = "${pkgs.bash}/bin/bash %h/.local/bin/lane-deadman-watch";
      Nice = 19;
      IOSchedulingClass = "idle";
      # A hung oneshot would block every later check silently.
      TimeoutStartSec = "2min";
      Environment = [
        "HOME=%h"
        "LANE_DEADMAN_FILE=%h/.local/state/stall-watch/last-success"
        "LANE_EXPECT_FILE=%h/.config/lanes/expect-stall-watch"
        "LANE_ALERT_STATE=%h/.local/state/lane-deadman-watch-stall-watch.alert"
        "LANE_ALERT_CMD=${driftAlert}"
        "LANE_LABEL=stall-watch"
        "LANE_STALE_SECONDS=7200"
        "LANE_CADENCE_UNIT=stall-watch.timer"
        "\"LANE_HINT=Check: systemctl --user status stall-watch.timer && journalctl --user -u stall-watch.service -n 100\""
        "PATH=${pkgs.coreutils}/bin:/run/current-system/sw/bin:/run/wrappers/bin"
      ];
    };
  };

  systemd.user.timers.lane-deadman-watch-stall-watch = {
    Unit.Description = "Timer for the stall-watch dead-man staleness check";
    Timer = {
      OnCalendar = "hourly";
      Persistent = true;
      RandomizedDelaySec = "5min";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # Publish goose host readiness report to GitHub variable for cloudbox goose-cutover (workstation-6w7i.27.12)
  systemd.user.services.goose-host-report = {
    Unit = {
      Description = "Publish goose host readiness report to GitHub Actions variable";
      After = [ "network-online.target" ];
      Wants = [ "network-online.target" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${pkgs.writeShellScript "goose-host-report-start" ''
        set -u
        if [ -r /run/secrets/github_api_token ]; then
          export GH_TOKEN="$(< /run/secrets/github_api_token)"
        fi
        exec ${localPkgs.goose-host-report}/bin/goose-host-report publish --host devbox --honk-bin "${config.home.profileDirectory}/bin/honk"
      ''}";
    };
  };

  systemd.user.timers.goose-host-report = {
    Unit = {
      Description = "Periodically publish goose host readiness report";
    };
    Timer = {
      OnCalendar = "hourly";
      Persistent = true;
      RandomizedDelaySec = "5min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # BoldCo (boldco.mohrbacher.dev) was retired on 2026-10-26: its user unit
  # and the tunnel's port-3000 allowlist were removed, and its devbox clones
  # (~/srv/boldco, ~/projects/boldco*) and Supabase stack were deleted. The
  # code lives on in github.com/johnnymo87/boldco.

  # Sibling slices under user@1000.service for explicit placement of
  # agent workloads and devenv stacks. Processes do NOT land here
  # automatically — they're reached via systemd-run --user --scope
  # --slice=agents.slice ... (see bin/agent-run, bin/devenv-up in the
  # eternal-machinery repo).
  #
  # PIDs-only for phase 1 per the design doc. No memory or CPU caps;
  # the parent user-1000.slice already has MemoryMax=20G and
  # MemorySwapMax=6G, which is sufficient.
  #
  # See docs/plans/2026-04-18-agents-slice-hierarchy-design.md (Phase 0)
  # in the eternal-machinery repo.
  systemd.user.slices = {
    agents = {
      Unit.Description = "AI agent workloads (fan-out fence)";
      Slice = {
        TasksMax = 512;
      };
    };

    dev-daemons = {
      Unit.Description = "Interactive dev daemons (devenv stacks)";
      Slice = {
        TasksMax = 1536;
      };
    };
  };
}
