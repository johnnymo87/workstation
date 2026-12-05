# Cloudbox (GCP ARM) home-manager configuration
# Contains systemd services, sops secrets, and other cloudbox-only features
#
# Closely mirrors home.devbox.nix but without:
#   - /persist volume checks (GCP uses single persistent boot disk)
# And uses #cloudbox for the pull-workstation HM flake target.
{ config, pkgs, lib, localPkgs, projects, isCloudbox, assetsPath, honkPkg, ... }:

let
  # Serve-pool descriptor: the SAME single source of truth the serve units and
  # pigeon read (users/dev/serve-pool.nix). The pool-auth CLI below must never
  # hardcode ports -- a stale port list would write the credential to a serve
  # that no longer exists and silently skip one that does.
  # Single source of truth for the bazel slice name (bead workstation-mqp3).
  #
  # It is used TWICE: the shim passes it to `systemd-run --slice=`, and the slice
  # unit below is declared under it. They must agree. If they ever diverge,
  # systemd-run does not fail -- it silently creates a transient slice of that
  # name with NO limits, the 16G aggregate cap disappears, and nothing goes red
  # until the host OOMs. That is exactly the silent-failure class this whole
  # change exists to eliminate, so the name is bound once here rather than
  # written as a literal in two places.
  bazelSliceName = "bazel";

  # Slice for agent-spawned bash-tool commands. The OTHER side of this name is
  # the `sliceName` passed to `pkgs/oc-scoped-shell` (configured via opencode's `shell`
  # config key in users/dev/opencode-config.nix), which cannot import Nix. They are tied
  # together by the `agent-slice-wiring` check in flake.nix rather than by convention,
  # for exactly the reason spelled out on bazel-slice-wiring: `systemd-run --slice=NAME`
  # does NOT fail on a slice that was never declared. It creates a transient one with no
  # limits, so a rename on either side stays green and silently unbounded until the host OOMs.
  agentSliceName = "oc-agent";

  # Slice for lgtm's goose review turns. The OTHER side of this name is
  # the literal `--slice=lgtm-review.slice` in the lgtm repo's `src/gooseReview.ts`
  # (`buildReviewUnitArgv`), which this flake cannot read (private repo, not a flake
  # input), so they are tied by convention + this comment. A rename on either side
  # is silent: `systemd-run --slice=NAME` does not fail on an undeclared slice; it
  # creates a transient slice with NO limits, leaving review turns silently unbounded.
  lgtmReviewSliceName = "lgtm-review";
  bazelScope = pkgs.callPackage ../../pkgs/bazel-scope {
    sliceName = bazelSliceName;
    # Concurrency gate (workstation-o5s1.19): at most this many build/test/
    # coverage clients at once, host-wide. Sized against bazel.slice's 16G below:
    # an ACTIVE build scope averaged ~3.7G anon and an IDLE server ~2.35G
    # (pressure-sampler, 2026-09-10..26), so two active builds (~7.4G) leave
    # ~8.6G for idle servers and page cache. Three would leave ~5G, which idle
    # servers alone exceeded in a few hundred samples. Raising this trades
    # queueing for thrash; read that bead first. Events:
    #   journalctl --user -t bazel-gate
    maxConcurrentBuilds = 2;
  };

  # Memory + PSI sampler. Separate from the S2 series on purpose -- see the long
  # comment in pkgs/pressure-sampler/default.nix.
  pressureSampler = pkgs.callPackage ../../pkgs/pressure-sampler { };

  # Shared alert helper (dedup by signature, exponential backoff, warning->error
  # escalation, POST to pigeon's /alert). Same package the cloudbox canaries and
  # devbox's frontdoor canary use -- do not fork it.
  driftAlert = pkgs.callPackage ../../pkgs/opencode-drift-alert { };
  aigatewayCacheMissWatch = pkgs.callPackage ../../pkgs/aigateway-cache-miss-watch { };
  # Does this host EXPECT a scheduled autonomous lane to be alive? Consumed ONLY by
  # lane-deadman-watch (far below), which stays completely silent while this is false.
  #
  # THIS IS NOT THE LANE'S ARMING FLAG, and the distinction is the whole design. Arming grants
  # permission to RUN and to land commits, and stays imperative and attended precisely because
  # pull-workstation.timer auto-applies home-manager on this host every few hours -- a
  # declaratively-managed arming flag would arm a landing-capable agent at an arbitrary moment
  # with nobody watching. THIS flag only enables WATCHING, so deploying it automatically is safe.
  #
  # Splitting the two is also what makes the watcher useful rather than decorative:
  #   * a host rebuild restores this expectation while the imperatively-installed lane stays
  #     gone, so the dead-man file reads missing-while-expected and the watcher RINGS;
  #   * deleting the arming flag makes the lane ConditionPathExists-SKIP, which is a skip and not
  #     a failure, so no OnFailure hook fires -- but this still expects it, and RINGS.
  # One flag serving both purposes would have let a single `rm` silence subject and observer.
  #
  # Flip to true at cutover step 4, AFTER the first attended real run has written a genuine
  # success -- flipping it earlier pages about a lane that has simply not run yet.
  # FLIPPED TRUE at cutover step 5, 2026-08-18, after the lane's first attended real run wrote a
  # genuine success (~/.local/state/lane-maven-renovate.last-success, 2026-08-18T14:10:12Z) and
  # after `systemctl --user enable --now maven-renovate.timer`. Order matters and it was followed:
  # flipping this before a real success pages about a lane that has simply not run yet, and
  # flipping it before the cadence assertion was DEPLOYED (PR #381, applied here 09:54 EDT) would
  # have armed a watcher whose central check was not present -- a watchdog that looks armed and
  # asserts nothing, which is this project's signature failure rather than a hypothetical one.
  laneWatchExpected = true;
  # Does this host EXPECT stall-watch to be alive? Consumed ONLY by
  # lane-deadman-watch-stall-watch (far below), which stays completely silent while this is false.
  # This only enables WATCHING, it is not an arming flag, and like the other it is declarative on purpose.
  stallWatchExpected = true;
  # Does this host EXPECT the wait registry (eng-agent-platform agentwait/, agent-wait.timer) to be
  # alive? Consumed ONLY by lane-deadman-watch-agent-wait. Watching only, like the two above. Set
  # true 2026-11-15 (lgtm-0q1b.10) after agent-wait.timer was enabled and a real pass had written
  # ~/.local/state/agent-wait/last-success (2026-11-15T17:43:56Z) -- before that it would page
  # about a registry that had simply not run yet.
  agentWaitExpected = true;

  deadmanService = { description, env }: {
    Unit = {
      Description = description;
    };
    Service = {
      Type = "oneshot";
      # The interpreter is supplied EXPLICITLY. A user unit's PATH contains only systemd's own
      # bin directory, so the script's `#!/usr/bin/env bash` cannot resolve there and the unit
      # would die before line 1 with "env: bash: No such file or directory". That resolution
      # happens before any in-script PATH fix could run, so it has to be handled out here.
      ExecStart = "${pkgs.bash}/bin/bash %h/.local/bin/lane-deadman-watch";
      StandardOutput = "journal";
      StandardError = "journal";
      Nice = 19;
      IOSchedulingClass = "idle";
      # Type=oneshot defaults TimeoutStartSec to infinity. A hung pass would leave the unit
      # "activating" forever, and a timer never re-fires a unit that is still activating -- so
      # every later check would be skipped with no failure recorded. A watchdog failing that way
      # is worse than none, because its silence reads as good news.
      TimeoutStartSec = "2min";
      Environment = env;
    };
  };

  servePool = (import ./serve-pool.nix).forHost.cloudbox;
  anchorUrl = builtins.head servePool.endpoints;
  allEndpoints = builtins.concatStringsSep " " servePool.endpoints;

  # opencode-pool-auth: the escape hatch for provider-credential mutation,
  # which the front door denies (see pkgs/opencode-frontdoor/src/routes.dispositions.ts
  # and docs/plans/2026-07-26-mlve11-d4-mechanisms.md).
  #
  # Why a CLI and not a door feature: the door cannot make these routes correct.
  # auth.json is shared, but every serve memoizes it into a Provider cache whose
  # only invalidation path is instance disposal, so an anchor-forwarded write
  # returns 200 while the rest of the pool keeps the old credential forever. The
  # correct sequence is write-once-then-dispose-everywhere, and a CLI can block
  # for minutes where the door's 5s first-byte timeout cannot.
  #
  # Two deliberate design choices, both learned the hard way:
  #  - The credential is read from a FILE or stdin, never from argv. Anything in
  #    argv is world-readable in `ps` for the lifetime of the process.
  #  - The write goes to exactly ONE port. Writing all four is strictly worse:
  #    auth.json is a whole-document read-modify-write with no lock
  #    (auth/index.ts:73-81), so four concurrent writers quadruple the
  #    lost-update window against a background token refresh, for zero benefit.
  opencode-pool-auth = pkgs.writeShellApplication {
    name = "opencode-pool-auth";
    runtimeInputs = [ pkgs.curl pkgs.jq ];
    text = ''
      # shellcheck disable=SC1091  # sourced from a nix store path shellcheck cannot follow
      source "${localPkgs.opencode-serve-auth-sh}"
      serve_auth_load

      ANCHOR="${anchorUrl}"
      ALL_ENDPOINTS=(${allEndpoints})

      usage() {
        cat >&2 <<USAGE
      Usage:
        opencode-pool-auth set <providerID> (--file <path> | --stdin) [--yes]
        opencode-pool-auth remove <providerID> [--yes]

      Mutate a provider credential across the whole opencode serve pool.

      The front door denies these routes on purpose: a write delivered to one
      serve returns 200 while the other members keep using the previous
      credential indefinitely, because each caches auth.json in memory until its
      instance is disposed. This command does the only correct sequence --
      write once, then dispose every member so they all re-read from disk.

      DISRUPTIVE. The dispose step cancels EVERY in-flight run on each serve,
      for every directory, and SIGTERMs its stdio MCP children. Expect a
      cold-boot latency spike afterwards. Use it for deliberate credential
      rotation, not casually.

      Options:
        --file <path>  Read the credential JSON from a file.
        --stdin        Read the credential JSON from stdin.
                       (The credential is never passed via argv, which would be
                       visible in ps to every user on the box.)
        --yes          Skip the confirmation prompt.

      Examples:
        opencode-pool-auth set anthropic --file ./creds.json
        pass show anthropic | opencode-pool-auth set anthropic --stdin
        opencode-pool-auth remove anthropic --yes
      USAGE
        exit 2
      }

      [ $# -ge 2 ] || usage
      ACTION="$1"; shift
      PROVIDER="$1"; shift

      CRED_FILE=""
      USE_STDIN=0
      ASSUME_YES=0
      while [ $# -gt 0 ]; do
        case "$1" in
          --file) shift; [ $# -gt 0 ] || usage; CRED_FILE="$1" ;;
          --stdin) USE_STDIN=1 ;;
          --yes|-y) ASSUME_YES=1 ;;
          *) echo "opencode-pool-auth: unknown argument '$1'" >&2; usage ;;
        esac
        shift
      done

      case "$ACTION" in
        set|remove) ;;
        *) echo "opencode-pool-auth: unknown action '$ACTION'" >&2; usage ;;
      esac

      PAYLOAD=""
      if [ "$ACTION" = "set" ]; then
        if [ "$USE_STDIN" -eq 1 ]; then
          PAYLOAD="$(cat)"
        elif [ -n "$CRED_FILE" ]; then
          [ -r "$CRED_FILE" ] || { echo "opencode-pool-auth: cannot read $CRED_FILE" >&2; exit 1; }
          PAYLOAD="$(cat -- "$CRED_FILE")"
        else
          echo "opencode-pool-auth: 'set' needs --file <path> or --stdin" >&2
          usage
        fi
        # Fail before touching the pool rather than writing a corrupt auth.json:
        # the writer does a whole-document RMW and a torn/invalid document is
        # read back as "no credentials at all" (auth/index.ts:65).
        echo "$PAYLOAD" | jq -e . >/dev/null 2>&1 || {
          echo "opencode-pool-auth: credential payload is not valid JSON; refusing to write" >&2
          exit 1
        }
      fi

      echo "About to $ACTION provider credential '$PROVIDER' across ''${#ALL_ENDPOINTS[@]} serve(s)." >&2
      echo "  1. write once  -> $ANCHOR" >&2
      echo "  2. dispose all -> ''${ALL_ENDPOINTS[*]}" >&2
      echo "" >&2
      echo "Step 2 CANCELS EVERY IN-FLIGHT RUN on each serve and SIGTERMs its MCP children." >&2

      if [ "$ASSUME_YES" -ne 1 ]; then
        printf 'Continue? [y/N] ' >&2
        read -r reply
        case "$reply" in
          y|Y|yes|YES) ;;
          *) echo "opencode-pool-auth: aborted; nothing was changed." >&2; exit 1 ;;
        esac
      fi

      # --- Step 1: write ONCE ---------------------------------------------
      if [ "$ACTION" = "set" ]; then
        CODE=$(printf '%s' "$PAYLOAD" | curl -sS -o /dev/null -w '%{http_code}' \
          ''${SERVE_AUTH_CURL_ARGS[@]+"''${SERVE_AUTH_CURL_ARGS[@]}"} \
          -X PUT "$ANCHOR/auth/$PROVIDER" \
          -H 'Content-Type: application/json' --data-binary @-) || {
            echo "opencode-pool-auth: write to $ANCHOR failed (curl error); pool unchanged." >&2
            exit 1
          }
      else
        CODE=$(curl -sS -o /dev/null -w '%{http_code}' \
          ''${SERVE_AUTH_CURL_ARGS[@]+"''${SERVE_AUTH_CURL_ARGS[@]}"} \
          -X DELETE "$ANCHOR/auth/$PROVIDER") || {
            echo "opencode-pool-auth: delete on $ANCHOR failed (curl error); pool unchanged." >&2
            exit 1
          }
      fi

      case "$CODE" in
        2*) echo "write ok ($CODE) on $ANCHOR" >&2 ;;
        *)
          echo "opencode-pool-auth: write returned HTTP $CODE from $ANCHOR." >&2
          echo "  NOT disposing: the pool is unchanged, and disposing now would" >&2
          echo "  cancel running work for no reason." >&2
          exit 1
          ;;
      esac

      # --- Step 2: dispose EVERYWHERE --------------------------------------
      # Sequential and best-effort: a member that fails to dispose keeps a stale
      # credential, so report it loudly rather than exiting on the first error.
      FAILED=()
      for ep in "''${ALL_ENDPOINTS[@]}"; do
        DCODE=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 120 \
          ''${SERVE_AUTH_CURL_ARGS[@]+"''${SERVE_AUTH_CURL_ARGS[@]}"} \
          -X POST "$ep/global/dispose" || echo "000")
        case "$DCODE" in
          2*) echo "disposed $ep ($DCODE)" >&2 ;;
          *)  echo "DISPOSE FAILED $ep (HTTP $DCODE)" >&2; FAILED+=("$ep") ;;
        esac
      done

      if [ ''${#FAILED[@]} -gt 0 ]; then
        echo "" >&2
        echo "opencode-pool-auth: the credential WAS written, but ''${#FAILED[@]} serve(s) were not disposed:" >&2
        printf '  %s\n' "''${FAILED[@]}" >&2
        echo "Those serves will keep using the PREVIOUS credential until they restart." >&2
        echo "Re-run the dispose by hand, or restart them, before assuming the rotation took." >&2
        exit 1
      fi

      echo "" >&2
      echo "opencode-pool-auth: done. All serves re-read auth.json on next use." >&2
    '';
  };
in
lib.mkIf isCloudbox {
  # Cloudbox identity
  home.username = "dev";
  home.homeDirectory = "/home/dev";

  home.stateVersion = "25.11";

  # SSH alias for driving the macOS box from a cloudbox-side agent. Reaches the
  # Mac via the reverse tunnel (cloudbox 127.0.0.1:2222 -> Mac :22).
  #
  # SECURITY (2026-07): this reverse tunnel is NO LONGER always-on. It only
  # exists while a human on the Mac runs `ssh cloudbox-cutover` (see the
  # cloudbox-cutover host in scripts/update-ssh-config.sh). Outside that window
  # `ssh mac` from cloudbox will fail (connection refused on :2222) — expected.
  # Additionally, unattended passwordless root via darwin-rebuild is disabled on
  # the Mac (enableUnattendedRemoteRoot in hosts/Y0FMQX93RR-2/configuration.nix).
  # Auth: ~/.ssh/id_mac (trusted in the Mac's JumpCloud-managed authorized_keys).
  # For operator-initiated remote repairs: usually `home-switch` (no root on the
  # Mac), rarely darwin-rebuild (needs that toggle). See the
  # remote-workstation-cutover skill.
  programs.ssh.settings.mac = {
    HostName = "127.0.0.1";
    Port = 2222;
    User = "jonathan.mohrbacher";
    IdentityFile = "~/.ssh/id_mac";
    IdentitiesOnly = true;
    StrictHostKeyChecking = "accept-new";
    UserKnownHostsFile = "~/.ssh/known_hosts_mac";
  };

  # Constrain vitest worker count — default uses all cores, which starves
  # opencode sessions and devenv services when tests run in watch mode.
  home.sessionVariables.VITEST_MAX_WORKERS = "2";  # 4-core box, keep 50% free

  # `honk chat --new` registers the session it creates with the local pigeon
  # daemon, which gives it a Slack channel (honk PR #13, bead honk-9qf.11).
  # The token file is pigeon's daemon bearer token (sops, readable by dev).
  # Shells opened before a switch don't have these until they are reopened.
  home.sessionVariables.HONK_PIGEON_URL = "http://127.0.0.1:4731";
  home.sessionVariables.HONK_PIGEON_TOKEN_FILE = "/run/secrets/pigeon_daemon_auth_token";

  # Guard: abort activation if running on the wrong machine.
  # Devbox and cloudbox share arch, user, and home dir -- applying the wrong
  # flake target silently deploys incorrect config (wrong secrets, /persist
  # assumptions, wrong pull-workstation target) and is hard to diagnose.
  home.activation.assertPlatform =
    lib.hm.dag.entryBefore [ "writeBoundary" ] ''
      current="$(cat /etc/hostname 2>/dev/null || echo unknown)"
      if [ "$current" != "cloudbox" ]; then
        echo "FATAL: flake target #cloudbox is for cloudbox, but running on $current." >&2
        echo "Use --flake .#$current (or the correct target) instead." >&2
        exit 1
      fi
    '';

  # Developer tooling (project-specific)
  home.packages = with pkgs; [

    honkPkg

    # `bazel` on PATH is a SHIM, not bazelisk (bead workstation-mqp3). It re-execs
    # the build inside `systemd-run --user --scope --slice=bazel`, so bazel is
    # charged to bazel.slice (declared below) instead of to the cgroup of whatever
    # spawned it. Under `opencode serve` that cgroup is
    # opencode-serve@<port>.service, MemoryMax=14G, OOMPolicy=stop -- so a build
    # that OOMs there restarts the whole serve and destroys every session on it.
    # That happened four times in ~6h on 2026-08-03/04 (960 HTTP 502s at the door).
    #
    # This provides bin/bazel and MUST win over the legacy ~/.local/bin/bazel
    # symlink. It does: ~/.nix-profile/bin precedes ~/.local/bin both in the login
    # PATH and in the serve unit's own `path=`. The activation below repoints that
    # legacy symlink anyway, for callers that bypass PATH order.
    # Provides BOTH `bazel` and `bazelisk`. The real bazelisk is deliberately NOT
    # a separate entry here any more: it would sit on PATH as a fully unscoped
    # bypass for anyone -- human or agent -- who types `bazelisk build`. The shim
    # reaches the real bazelisk by absolute store path instead.
    bazelScope
    buf         # Protobuf linting, breaking change detection, codegen
    protobuf    # protoc compiler
    # Stable Python 3.15 from nixos-26.05 (matches qaworker's live runner and
    # CI pin). Scoped to cloudbox's user PATH so pkgs.python3 stays untouched
    # for home.base.nix, NixOS system units, and other hosts.
    python315
    coreutils   # dirname, mkdir, cat, etc. (explicit for restricted PATH contexts)
    gnused      # sed (explicit for restricted PATH contexts)

    # Cloud / Tunnels (kubectl, kubelogin, awscli2, azure-cli are in home.base.nix)
    cloudflared      # Cloudflare Tunnel client (Access-protected API calls)
    google-cloud-sdk # GCP VM management (gcloud, gsutil, bq)

    # Serve-pool operator tooling
    opencode-pool-auth # provider-credential rotation across the whole pool

    # Downstream gate for a goose binary before cutover (bead workstation-6w7i.27.1):
    # isolated serve + honkd on a sessions.db copy; read-only to production.
    localPkgs.goose-upgrade-probe

    # L1 upstream-sync.yml failure + dead-man watcher (bead workstation-6w7i.27.19):
    # checks johnnymo87/goose upstream-sync.yml runs and wakes the goose coordinator via pigeon.
    localPkgs.goose-sync-watch

    # lgtm-mono: host tooling and container review service CLI (lgtm-oqw2.94)
    localPkgs.lgtm-mono

    # LLM spend ledger CLI (bead workstation-4si2.1, quota-verdict).
    # Deployed to home.packages so dev (stall-watch, agent-wait, coordinators)
    # can run `llm-ledger quota-outlook`. It must NOT go in
    # environment.systemPackages, because changing system packages restarts
    # teamclaude.service and drops in-flight Max streaming requests.
    (pkgs.callPackage ../../pkgs/llm-ledger { })
  ];

  # GCP project: read from sops in initExtra below (org-identifying, not in public source)

  # Export secrets from sops-nix (system-level decryption to /run/secrets/)
  programs.bash.initExtra = lib.mkAfter ''
    # NOTE: there is deliberately NO `alias bazel=bazelisk` here any more.
    # `bazel` is now a real binary on PATH -- the scope shim in home.packages
    # above (bead workstation-mqp3). A shell alias takes precedence over PATH
    # lookup, so keeping it would have silently bypassed the shim in every
    # interactive shell while the agent's non-interactive bash used the shim: the
    # exact split where a human "verifies" a fix that is not in the path being
    # measured.

    # GitHub API token for gh CLI
    if [ -r /run/secrets/github_api_token ]; then
      export GH_TOKEN="$(cat /run/secrets/github_api_token)"
    fi

    if [ -r /run/secrets/cloudflare_api_token ]; then
      export CLOUDFLARE_API_TOKEN="$(cat /run/secrets/cloudflare_api_token)"
    fi

    # DoltHub REST API token for creating DoltHub databases (v1alpha1 API).
    # Separate from the dolthub_jwk push/pull cred deployed by deployDoltCreds.
    if [ -r /run/secrets/dolthub_api_token ]; then
      export DOLTHUB_API_TOKEN="$(cat /run/secrets/dolthub_api_token)"
    fi

    # Personal Anthropic subscription token. Consumed by the
    # @ex-machina/opencode-anthropic-auth opencode plugin (in ad-hoc CLI
    # opencode runs from this shell; opencode-serve gets its own copy in
    # hosts/cloudbox/configuration.nix). Claude Code is not installed --
    # the env var name is what the plugin requires, not what consumes it.
    if [ -r /run/secrets/claude_personal_oauth_token ]; then
      export CLAUDE_CODE_OAUTH_TOKEN="$(cat /run/secrets/claude_personal_oauth_token)"
    fi

    # Gemini API key for OpenCode's @ai-sdk/google provider (direct API)
    if [ -r /run/secrets/gemini_api_key ]; then
      export GOOGLE_GENERATIVE_AI_API_KEY="$(cat /run/secrets/gemini_api_key)"
    fi

    # TypeSafe AI API key (jev decision model); typesafe-sdk reads
    # TYPESAFE_API_KEY by default. Mirrors the row in shell-env.ts.
    if [ -r /run/secrets/typesafe_api_key ]; then
      export TYPESAFE_API_KEY="$(cat /run/secrets/typesafe_api_key)"
    fi

    # Atlassian API token for nvim Atlassian commands
    if [ -r /run/secrets/atlassian_api_token ]; then
      export ATLASSIAN_API_TOKEN="$(cat /run/secrets/atlassian_api_token)"
    fi

    # Atlassian org config (non-secret but org-identifying)
    if [ -r /run/secrets/atlassian_site ]; then
      export ATLASSIAN_SITE="$(cat /run/secrets/atlassian_site)"
    fi

    if [ -r /run/secrets/atlassian_email ]; then
      export ATLASSIAN_EMAIL="$(cat /run/secrets/atlassian_email)"
    fi

    if [ -r /run/secrets/atlassian_cloud_id ]; then
      export ATLASSIAN_CLOUD_ID="$(cat /run/secrets/atlassian_cloud_id)"
    fi

    # GCP project for Vertex AI
    if [ -r /run/secrets/google_cloud_project ]; then
      export GOOGLE_CLOUD_PROJECT="$(cat /run/secrets/google_cloud_project)"
    fi

    # Azure DevOps PAT for private artifact registry
    if [ -r /run/secrets/azure_devops_pat ]; then
      export SYSTEM_ACCESSTOKEN="$(cat /run/secrets/azure_devops_pat)"
      export ADO_NPM_PAT_B64="$(printf '%s' "$SYSTEM_ACCESSTOKEN" | base64 -w0)"
    fi

    # ba CLI config (org-identifying, used by install-ba activation script and ba login)
    if [ -r /run/secrets/ba_cli_repo ]; then
      export BA_CLI_REPO="$(cat /run/secrets/ba_cli_repo)"
    fi

    # ba uses GITHUB_API_TOKEN (same token as GH_TOKEN, different var name)
    if [ -r /run/secrets/github_api_token ]; then
      export GITHUB_API_TOKEN="$(cat /run/secrets/github_api_token)"
    fi

    # Jenkins credentials (for ba login)
    if [ -r /run/secrets/jenkins_api_token ]; then
      export JENKINS_API_TOKEN="$(cat /run/secrets/jenkins_api_token)"
    fi
    if [ -r /run/secrets/jenkins_user ]; then
      export JENKINS_USER="$(cat /run/secrets/jenkins_user)"
    fi
    # Jenkins hostname (org-identifying; see the reading-jenkins-builds skill)
    if [ -r /run/secrets/jenkins_host ]; then
      export JENKINS_HOST="$(cat /run/secrets/jenkins_host)"
    fi

    # Bundler private gem source credentials
    if [ -r /run/secrets/bundle_gem_fury_io ]; then
      export BUNDLE_GEM__FURY__IO="$(cat /run/secrets/bundle_gem_fury_io)"
    fi
    if [ -r /run/secrets/bundle_enterprise_contribsys_com ]; then
      export BUNDLE_ENTERPRISE__CONTRIBSYS__COM="$(cat /run/secrets/bundle_enterprise_contribsys_com)"
    fi
    if [ -r /run/secrets/bundle_gems_graphql_pro ]; then
      export BUNDLE_GEMS__GRAPHQL__PRO="$(cat /run/secrets/bundle_gems_graphql_pro)"
    fi
    # Bundler env var name is BUNDLE_<HOST_UPPER_WITH_DOTS_AS_DOUBLE_UNDERSCORES>.
    # Compose dynamically so the vendor-encoded host doesn't appear in source.
    if [ -r /run/secrets/bundle_source_host ] && [ -r /run/secrets/bundle_source_token ]; then
      _bundle_host="$(cat /run/secrets/bundle_source_host)"
      _bundle_var="BUNDLE_$(printf '%s' "$_bundle_host" | tr '[:lower:]' '[:upper:]' | sed 's/\./__/g')"
      export "$_bundle_var=$(cat /run/secrets/bundle_source_token)"
      unset _bundle_host _bundle_var
    fi

    # Datadog CLI credentials (dd-cli): Personal Access Token (Bearer auth).
    export DD_SITE="us3.datadoghq.com"
    if [ -r /run/secrets/dd_pat ]; then
      export DD_PAT="$(cat /run/secrets/dd_pat)"
    fi

    # BuildBuddy CLI + bb-test-log helper. BUILDBUDDY_HOST is the org-branded
    # subdomain (no scheme); BUILDBUDDY_API_KEY is the org read API key.
    if [ -r /run/secrets/buildbuddy_host ]; then
      export BUILDBUDDY_HOST="$(cat /run/secrets/buildbuddy_host)"
    fi
    if [ -r /run/secrets/buildbuddy_api_key ]; then
      export BUILDBUDDY_API_KEY="$(cat /run/secrets/buildbuddy_api_key)"
    fi

    # Google Workspace CLI: point to assembled credentials
    export GOOGLE_WORKSPACE_CLI_CONFIG_DIR="$HOME/.config/gws"

    # Enable Exa AI-backed websearch and codesearch tools in OpenCode.
    export OPENCODE_ENABLE_EXA=1
  '';

  # installBaCli is in home.base.nix (shared between cloudbox and macOS)

  # Assemble gws config files from sops secrets at activation time
  # Both client_secret.json (OAuth client config, needed for re-auth)
  # and credentials.json (authorized_user tokens) are assembled from
  # the same sops secrets to avoid committing secrets to git.

  home.activation.assembleGwsCredentials = lib.hm.dag.entryAfter [ "writeBoundary" "linkGeneration" ] ''
    set -euo pipefail

    gws_dir="$HOME/.config/gws"

    # Read secrets from sops-decrypted files
    client_id=""
    client_secret=""
    refresh_token=""
    project_id=""
    if [ -r /run/secrets/gws_client_id ]; then
      client_id="$(cat /run/secrets/gws_client_id)"
    fi
    if [ -r /run/secrets/gws_client_secret ]; then
      client_secret="$(cat /run/secrets/gws_client_secret)"
    fi
    if [ -r /run/secrets/gws_refresh_token ]; then
      refresh_token="$(cat /run/secrets/gws_refresh_token)"
    fi
    if [ -r /run/secrets/google_cloud_project ]; then
      project_id="$(cat /run/secrets/google_cloud_project)"
    fi

    # Skip if any secret is missing
    if [ -z "$client_id" ] || [ -z "$client_secret" ] || [ -z "$refresh_token" ] || [ -z "$project_id" ]; then
      echo "assembleGwsCredentials: skipping (gws secrets not available)"
      exit 0
    fi

    mkdir -p "$gws_dir"

    # Assemble client_secret.json (OAuth client config for re-auth / token refresh)
    tmp="$(mktemp "''${gws_dir}/client_secret.json.tmp.XXXXXX")"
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
    mv "$tmp" "$gws_dir/client_secret.json"
    chmod 600 "$gws_dir/client_secret.json"

    # Assemble credentials.json (authorized_user tokens for API access)
    tmp="$(mktemp "''${gws_dir}/credentials.json.tmp.XXXXXX")"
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
    mv "$tmp" "$gws_dir/credentials.json"
    chmod 600 "$gws_dir/credentials.json"

    echo "assembleGwsCredentials: client_secret.json and credentials.json assembled"
  '';

  # Deploy the shared DoltHub credential used by `bd dolt push/pull` to back up
  # the git-free beads issue DB (remote configured in .beads/config.yaml). The
  # Ed25519 JWK keypair lives in sops; we materialize it as a real 0600 file at
  # ~/.dolt/creds/<keyid>.jwk and point ~/.dolt/config_global.json at it via the
  # "user.creds" key (merged, not clobbered). The keyid is stable/known up front
  # and identical on every host. Mirrors the verified devbox implementation.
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

  # Materialize lgtm reviewer PATs from sops to the runtime location the
  # `lgtm-gh` wrapper (lgtm repo, launched by pkgs/lgtm-gh) reads. The wrapper does
  # `cat ~/.config/lgtm/tokens/<login>.pat`, so decrypt the per-login sops
  # secrets (system-decrypted to /run/secrets) into that dir as real files
  # owned by dev, chmod 600, with the parent dir chmod 700 — exactly the
  # layout the multi-reviewer design specifies. Mirrors deployDoltCreds; skips
  # gracefully (no failure) when a secret hasn't been rendered yet (e.g. a
  # home-manager switch before nixos-rebuild). See lgtm:
  # docs/plans/2026-04-30-multi-reviewer-identity-design.md.
  home.activation.deployLgtmTokens = lib.hm.dag.entryAfter [ "writeBoundary" "linkGeneration" ] ''
    set -euo pipefail

    tokens_dir="$HOME/.config/lgtm/tokens"
    mkdir -p "$tokens_dir"
    chmod 700 "$HOME/.config/lgtm" "$tokens_dir"

    deployed=0
    for login in johnnymo87 Krosantos jamesvec; do
      secret="/run/secrets/lgtm_token_$login"
      dest="$tokens_dir/$login.pat"
      if [ ! -r "$secret" ]; then
        echo "deployLgtmTokens: skipping $login (sops secret not available)"
        continue
      fi
      tmp="$(mktemp "$tokens_dir/.$login.pat.XXXXXX")"
      cat "$secret" > "$tmp"
      chmod 600 "$tmp"
      mv "$tmp" "$dest"
      deployed=$((deployed + 1))
    done
    echo "deployLgtmTokens: $deployed lgtm reviewer token(s) deployed"
  '';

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
      if [ ! -f "$HOME/.ssh/id_ed25519_github" ]; then
        echo "ERROR: GitHub SSH key not found at ~/.ssh/id_ed25519_github"
        echo "Run: sudo nixos-rebuild switch --flake .#cloudbox"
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

      ${pkgs.coreutils}/bin/mkdir -p "$base"
      ${lines}

      echo "All projects ready."
    '';
  };

  # Systemd user service to ensure projects on login
  # ---- bazel.slice: the AGGREGATE cap (bead workstation-mqp3) ----------------
  #
  # The shim gives each bazel invocation its own scope with MemoryMax=10G. That
  # bounds ONE workspace; it does not bound how many workspaces build at once.
  # This slice is the parent of every one of those scopes and bounds the total.
  # Without it, N concurrent builds would be N x 10G and we would have moved the
  # host-OOM problem rather than solved it.
  #
  # SIZING. One active build <=10G (the scope cap) + resident idle server JVMs of
  # other workspaces (~2.4G measured across two on a single serve) + headroom for
  # a second build spinning up => 16G. Budgeting 2x10G here would relocate the
  # pressure to the host, where earlyoom starts killing (the serves are no
  # longer its preferred victim since workstation-o5s1.5, but host-wide kills
  # are still indiscriminate compared with a kill scoped to this slice).
  #
  # WHAT HAPPENS AT THIS CAP -- measured 2026-09-25. It DOES kill: this slice's
  # hierarchical memory.events reads oom_kill=75, and the kernel log shows 25
  # kills whose oom_memcg is this slice itself (3 more came from the per-scope
  # 10G cap). But it thrashes FIRST, often for a long time. On 2026-09-15 it
  # sat at anon 16.64G against this cap with file cache down to ~300M,
  # re-reading its own outputs at ~270 MB/s for about 2.5 hours, killing JVMs
  # intermittently (oom_kill 55 -> 71) rather than once and cleanly. The kernel
  # OOM killer only fires when reclaim stops making progress, and refaulting a
  # sliver of file cache counts as progress for a long time. So the real trade
  # here is "slow, then failed", and the cause is too many concurrent JVMs. The
  # shim now gates concurrent builds (maxConcurrentBuilds on bazelScope above,
  # workstation-o5s1.19). It does NOT bound idle server JVMs, which hold no slot.
  #
  # INSTRUMENT TRAP, recorded because it produced a wrong conclusion that nearly
  # shipped in this very comment: memory.events.LOCAL counts oom_kill only for
  # processes directly in this cgroup, and this slice holds NONE directly --
  # every JVM lives in a child run-*.scope. So memory.events.local oom_kill is
  # structurally always 0 here, and reading it says "never killed anything".
  # Read memory.events (hierarchical), or the kernel log's oom_memcg= field.
  #
  # MemorySwapMax bounds swap churn: an unbounded build would thrash swap
  # host-wide before ever reaching memory.max. There is deliberately still NO
  # MemoryHigh, originally because throttling reclaim against a saturated swap
  # device stalls builds for minutes.
  #
  # DECIDED 2026-09-29 (Jonathan, workstation-o5s1.10): keep 16G / 2G swap /
  # no MemoryHigh. The host's swap is no longer saturated at rest, but THIS
  # slice's own 2G swap allowance was full in every thrash episode measured
  # after the o5s1.19 gate, which is exactly when MemoryHigh would throttle.
  # And the gate already did most of the work: seconds with slice
  # memory.pressure full > 10% went from 6348 (2026-09-15/16 incident) to 124
  # on 2026-09-28 (500 gated builds), with the serves at 0 memory stall
  # throughout. What remains is idle resident servers (workstation-o5s1.31)
  # and single ~9G build trees, which the 10G per-scope cap already bounds.
  # Revisit only with new pressure-sampler evidence; the numbers are on that bead.
  #
  # The serve units live in a ROOT-LEVEL /opencode.slice/opencode-serve.slice/
  # (they moved there from /system.slice/system-opencode\x2dserve.slice/, which
  # still exists and is empty), a different cgroup subtree from this one, so a
  # memcg OOM in here cannot reach them.
  #
  # NOTE the new neighbours. This slice nests under user-1000.slice, so builds
  # that used to sit in system.slice now also count against that slice's
  # MemoryMax/MemorySwapMax/TasksMax (hosts/cloudbox/configuration.nix), which
  # they share with tmux, nvim and every interactive shell. TasksMax in
  # particular is worth remembering: bazel's symlink-forest and sandbox phases
  # are thread-hungry, so a pathological build now shows up as task exhaustion
  # for the interactive session rather than as memory pressure on a serve.
  systemd.user.slices.${bazelSliceName} = {
    Unit = {
      Description = "Bazel builds, capped and held outside the opencode serve cgroup";
      Documentation = [ "https://github.com/johnnymo87/workstation/blob/main/pkgs/bazel-scope/default.nix" ];

      # DO NOT REMOVE. Without this, the first switch that changes this unit
      # KILLS EVERY RUNNING BUILD, unattended.
      #
      # This file had not changed since PR #312 (2026-08-04), so adding the IO
      # settings below is the first diff the running slice has seen. sd-switch
      # --dry-run against exactly that change reports:
      #     Stopping units: bazel.slice
      #     Starting units: bazel.slice
      # and every scope systemd places in a slice gets an implicit
      # Requires=<slice>, which propagates stop. So all run-*.scope under here
      # take SIGTERM: in-flight builds fail and the resident server JVMs die.
      # pull-workstation switches unattended roughly every 4h, and sampler rows
      # show a >1 GB bazel scope present in ~56-59% of workday samples.
      #
      # keep-old is safe here because a slice carries no process of its own,
      # and it is SUFFICIENT because cgroup attributes are re-realized on
      # daemon-reload without a restart. Verified on a throwaway slice with a
      # live child scope: changing the fragment to add IOReadBandwidthMax and
      # running only `systemctl --user daemon-reload` took io.max from absent
      # to `259:0 rbps=200000000`. That was checked rather than assumed,
      # because "the setting is there but was never applied" is the exact
      # failure mode the rest of this epic keeps running into.
      X-SwitchMethod = "keep-old";
    };
    Slice = {
      MemoryMax = "16G";
      MemorySwapMax = "2G";

      # ---- disk isolation (bead workstation-o5s1.4) ------------------------
      #
      # On 2026-09-15 this slice read 496 MB/s of a 500 MB/s host total while
      # opencode.slice got 0.8 MB/s. The serves' main threads sat in
      # rq_qos_wait and folio_wait_bit_common -- queued behind bazel at the
      # block layer, and refaulting file pages that had been reclaimed out from
      # under them. Memory isolation between these slices was real; disk
      # isolation did not exist at all.
      #
      # IOWeight IS DELIBERATELY ABSENT AND MUST STAY ABSENT. It is the obvious
      # knob and it does NOTHING on this host, which is worse than useless
      # because it looks like a fix. cgroup-v2 io.weight is implemented by BFQ
      # or blk-iocost; nvme0n1 runs scheduler [none] and iocost is disabled
      # (io.cost.qos empty). Measured with a control: two cgroups reading
      # different files with O_DIRECT concurrently, at a 1:100 weight ratio,
      # moved 298/272 MB/s -- against 297/264 at equal weights, and the ~10%
      # skew stayed with the same cgroup when the weights were REVERSED, which
      # is what identifies it as rig asymmetry rather than a weak effect.
      # Enabling iocost with ctrl=auto did not restore arbitration either. The
      # io.weight file exists, reads "default 100", and accepts writes the
      # whole time. File existence is not effect. checks.bazel-slice-io pins
      # this absence so it cannot be helpfully re-added.
      #
      # io.max (this) is the one knob shown to work here: 488 MB/s uncapped ->
      # 54.5 MB/s at a 50 MB/s cap -> 517 MB/s after revert. blk-throttle is
      # independent of both the scheduler and iocost.
      #
      # WHY 200M IS NOT A TAX ON ORDINARY DAYS. From ~/metrics/pressure-v2-*.tsv,
      # host io_rbytes deltas, 2026-09-12..15, n=21,736 samples at 16s:
      #   p50=0  p90=7  p95=31  p99=108  p99.9=482  max=502 MB/s
      #   >200 MB/s on 0.49% of samples -- and that window INCLUDES the
      #   incident (500-534 MB/s sustained 23:53Z-02:27Z), which is most of the
      #   tail.
      #
      # THREE CAVEATS ON THAT NUMBER, because it is doing a lot of work here.
      #   (a) It is HOST-WIDE, and the cap applies to bazel alone. Host >= nvme
      #       >= bazel, so 0.49% is an upper bound on how often this binds --
      #       conservative, but it is not a measurement of bazel.
      #   (b) The sampler SUMS io.stat across devices, and 252:0 is zram swap,
      #       not a disk (~24% of lifetime "host reads"). The cap governs
      #       259:0 only. Whoever re-sizes this must split by device first.
      #       Both (a) and (b) exist because bazel.slice had no io.stat to
      #       measure -- the io controller was never enabled, which is what
      #       this change fixes. Re-derive from the bazel-slice rows once they
      #       have data.
      #   (c) blk-throttle enforces on ~20 ms slices while these samples are
      #       16 s averages, so sub-sample bursts are throttled too. Pre-incident
      #       single samples hit 328-345 MB/s (09-15 18:03Z, 18:21Z, 21:51Z,
      #       22:51Z). Roughly, this adds ~3 s per GB read above 200 MB/s.
      # (That series is a POSITIONAL TSV with a header. Parsing it as
      # key=value returns a confident empty result rather than an error, which
      # is how these numbers were first misread as "no data".)
      #
      # THE DEVICE. /dev/nvme0n1 is the whole disk (259:0), which is what blkcg
      # attaches to; / and the bazel cache are on nvme0n1p2 (259:2).
      #
      # I first wrote here that naming the partition would be "silently never
      # enforced". THAT IS FALSE and the check that enforced it has been
      # removed. systemd resolves a device path to its whole disk before
      # writing io.max, so all three spellings produce the identical
      # `259:0 rbps=200000000`:
      #     /dev/nvme0n1 200M    -> 259:0 rbps=200000000
      #     /dev/nvme0n1p2 200M  -> 259:0 rbps=200000000
      #     /home/dev 200M       -> 259:0 rbps=200000000
      # Measured on this host, each applied at runtime and reverted. The whole
      # disk is still the honest spelling, because it says what actually lands
      # in io.max, but nothing breaks if someone writes it differently.
      #
      # What IS verified: a read inside the slice went 462 -> 206 MB/s under
      # this setting and back to 513 on revert, and the limit applies to
      # DESCENDANT cgroups -- that test ran in a `systemd-run --scope
      # --slice=bazel` child, which is how every real build runs.
      #
      # Either IO setting makes systemd add `io` to user@1000.service's
      # cgroup.subtree_control, which is what finally gives bazel.slice an
      # io.stat -- so pressure-sampler's bazel io columns, blank until now,
      # start carrying data as a side effect.
      #
      # IOAccounting is NOT load-bearing for the limit, and an earlier version
      # of the guard below wrongly claimed it was. Verified: setting only
      # IOReadBandwidthMax, with IOAccounting=no, still enabled `io` in the
      # subtree and wrote `259:0 rbps=200000000`. It is kept because it is what
      # makes `systemctl status` and systemd's own accounting report this
      # slice's IO, which is worth having on the one cgroup we now police.
      IOAccounting = true;
      IOReadBandwidthMax = "/dev/nvme0n1 200M";
    };
  };

  # Every OTHER agent-spawned subprocess, held outside the serve cgroup.
  #
  # bazel.slice above fixed one binary. This one fixes the class: the bash tool
  # spawns each command as a direct child of `opencode serve`, so ANY of them can
  # OOM-kill it (the unit is OOMPolicy=stop). vitest did exactly that twice on
  # 2026-08-09 -- and unlike bazel it could not be shimmed at all, because vitest
  # is not on PATH and npm prepends node_modules/.bin ahead of anything we could
  # put there. pkgs/oc-scoped-shell therefore wraps commands at spawn time
  # via opencode's `shell` config key. See beads workstation-yt0p and workstation-rdsq.4
  # and docs/plans/2026-08-10-agent-subprocess-scope.md.
  #
  # The aggregate cap is the point of the slice: the per-command MemoryMax=10G
  # bounds ONE command, and nothing else bounds N of them running concurrently
  # across four serves. 20G lets two heavy commands run without letting the whole
  # population reach the 62G host.
  systemd.user.slices.${agentSliceName} = {
    Unit = {
      Description = "opencode agent bash-tool commands, capped and held outside the serve cgroup";
      Documentation = [ "https://github.com/johnnymo87/workstation/blob/main/docs/plans/2026-08-10-agent-subprocess-scope.md" ];
    };
    Slice = {
      MemoryMax = "20G";
      MemorySwapMax = "4G";
    };
  };

  # lgtm goose review turns, capped as a group.
  #
  # Review turns run via `systemd-run --user ... --slice=lgtm-review.slice` from
  # lgtm's goose review backend (src/gooseReview.ts). This slice bounds the aggregate
  # memory footprint across all concurrent review turns on cloudbox.
  systemd.user.slices.${lgtmReviewSliceName} = {
    Unit = {
      Description = "lgtm goose review turns, capped as a group";

      # DO NOT REMOVE. A future change to this slice must not stop it, because
      # stopping a slice propagates stop to every unit in it (the in-flight review
      # turns), and pull-workstation switches unattended. keep-old is safe because
      # a slice carries no process of its own, and cgroup attributes re-realize on
      # daemon-reload without a restart (see bazel.slice verification above).
      #
      # Note: keep-old covers only LATER edits to this unit. It does NOT cover
      # adding the unit (a slice of this name may already be live as a transient
      # slice from manual smoke turns; when the unit file first appears, sd-switch
      # stops and restarts it — verified with `sd-switch --dry-run`:
      # "Stopping units: lgtm-review.slice / Starting units: lgtm-review.slice")
      # nor removing it. Both send stop to every review turn in the slice. So:
      # switch the add only while no lgtm-review-* units are running (today nothing
      # runs there), and a revert of this block must come after `lgtm-review stop-all`
      # (drain), not before.
      X-SwitchMethod = "keep-old";
    };
    Slice = {
      # MAX-ONLY, no MemoryHigh. Deliberately departs from lgtm's design doc
      # (docs/plans/2026-10-16-goose-review-sessions-design.md, "Slice lgtm-review.slice" bullet),
      # which originally proposed MemoryHigh=6G / MemoryMax=8G.
      #
      # Why MAX-only: every review unit has MemorySwapMax=0, so above a MemoryHigh mark
      # reclaim can only drop page cache, after which every allocating thread in every
      # review unit stalls in the over-high handler (mem_cgroup_handle_over_high) with
      # nothing killed until MemoryMax. That no-kill stall band would hold admission
      # slots (lgtm counts active units) for up to RuntimeMaxSec=7200.
      #
      # This follows this host's MAX-only precedent: the serve units in hosts/cloudbox/configuration.nix
      # (measured 13-minute wedge at the high mark where tasks froze while liveness passed),
      # user-1000.slice dropping MemoryHigh after the 2026-10-11 incident to remove the throttle
      # band, and the bazel.slice no-MemoryHigh decision documented above in this file.
      #
      # At MemoryMax the kernel OOM-kills inside the slice and units survive via
      # OOMPolicy=continue (the designed path: the runaway command dies, goose reports and
      # finishes).
      #
      # Sizing: arithmetic not measured — 12 units (lgtm's reviewConcurrency) × ~265 MiB goose
      # + two capped jest runs ~1 GiB each ≈ 4.7 GiB. Per-unit MemoryMax=2G and MemorySwapMax=0
      # are set by lgtm on each unit. Re-tune from lgtm's Phase 2 data (per-turn .exit memory.peak,
      # slice memory.events).
      MemoryMax = "8G";
    };
  };

  # A kernel OOM kill inside a tmux pane must kill THAT process, not the pane.
  #
  # tmux puts every pane in its own transient tmux-spawn-<uuid>.scope, and
  # systemd's default OOMPolicy=stop stops the whole unit after an oom_kill in
  # it: the shell, nvim (unsaved buffers), the scrollback, an attach TUI. That
  # was moot while every pane ran at oom_score_adj=-1000; workstation-o5s1.29
  # (hosts/cloudbox/configuration.nix, the sshd block) makes panes killable,
  # so this is its companion. earlyoom's SIGTERM/SIGKILL is not an oom_kill
  # event and never triggered the policy either way.
  #
  # A prefix drop-in does apply to TRANSIENT scopes: verified 2026-09-29 by
  # probing a scratch prefix -- `systemd-run --user --scope --unit=zzprobe-1`
  # read OOMPolicy=continue with the drop-in and OOMPolicy=stop without it.
  # It also reaches scopes that ALREADY exist, at the next user-manager
  # daemon-reload (same probe, drop-in added under a live scope).
  xdg.configFile."systemd/user/tmux-spawn-.scope.d/oom-policy.conf".text = ''
    # Managed by home-manager (workstation-o5s1.29). See users/dev/home.cloudbox.nix.
    [Scope]
    OOMPolicy=continue
  '';

  # Repoint the legacy hand-made ~/.local/bin/bazel symlink at the shim.
  #
  # It predates this repo's management of bazel (created by hand in 2026-04) and
  # points straight at bazelisk, which is precisely the unscoped path the shim
  # exists to close. PATH order already makes it unreachable in practice
  # (~/.nix-profile/bin precedes ~/.local/bin everywhere that matters), so this is
  # belt-and-braces for anything invoking the absolute path.
  #
  # Guarded: only ever replaces a SYMLINK, never a real file, and only one that
  # resolves to bazelisk or to a bazel-scope shim. Anything else is left alone and
  # reported, because silently eating a file someone put there by hand is worse
  # than an unrepointed symlink.
  home.activation.repointLegacyBazelSymlink =
    lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      legacy="$HOME/.local/bin/bazel"
      want="$HOME/.nix-profile/bin/bazel"

      if [ ! -L "$legacy" ] && [ -e "$legacy" ]; then
        echo "NOTE: $legacy is a real file, not a symlink; leaving it alone." >&2
      elif [ -L "$legacy" ]; then
        # Compare the UNRESOLVED link: once repointed it names the profile path,
        # which is the idempotent no-op case. Resolving first would instead follow
        # through to the store and re-run the match every activation.
        if [ "$(readlink "$legacy")" = "$want" ]; then
          : # already points at the shim
        else
          target=$(readlink -f "$legacy" 2>/dev/null || true)
          case "$target" in
            # Only the two things we are willing to replace: the real bazelisk,
            # or an older shim generation. Deliberately NOT a bare */bin/bazel
            # glob -- that would also match a hand-pinned real bazel (e.g. one
            # under ~/.cache/bazelisk/downloads/.../bin/bazel), contradicting the
            # promise not to touch anything the user put there on purpose.
            *"/bin/bazelisk"|/nix/store/*-bazel-scope/bin/bazel|/nix/store/*-bazel/bin/bazel)
              run ln -sfn "$want" "$legacy"
              ;;
            *)
              echo "NOTE: leaving $legacy alone; it resolves to ''${target:-a broken target}, which is neither bazelisk nor the shim." >&2
              ;;
          esac
        fi
      fi
    '';

  # ~/.testcontainers.properties: drop `ryuk.disabled=true`, ONCE.
  #
  # WHAT RYUK IS. Testcontainers starts a sidecar container (`ryuk`) that holds
  # an open socket to the test process and deletes every container carrying
  # that run's session label the moment the socket closes. It is the ONLY
  # thing that cleans up after a test run that dies abnormally -- killed,
  # OOMed, or swept by the nightly reset, all of which are routine here.
  #
  # WHAT WAS FOUND, 2026-09-21. This file on cloudbox contained:
  #
  #     #Modified by Testcontainers
  #     docker.client.strategy=org.testcontainers.dockerclient.UnixSocketClientProviderStrategy
  #     ryuk.disabled=true
  #
  # The first two lines are written by testcontainers itself. The third was a
  # hand edit, added 2026-09-17 by an agent session that had hit
  # `Can not connect to Ryuk at localhost:<port> ... Connection reset` in a
  # bazel test log, confirmed that TESTCONTAINERS_RYUK_DISABLED=true made the
  # test pass, and made the workaround permanent.
  #
  # IT WAS A REASONABLE WORKAROUND FOR A REAL BUG, and the bug was not in
  # testcontainers. An orphaned DOWN bridge interface held a route for
  # docker0's own subnet ahead of docker0, black-holing every packet from the
  # host to a default-bridge container -- which is where ryuk runs. The full
  # diagnosis, the evidence, and what to check if it recurs are in
  # disk-cleanup.nix section 4c-1, beside the sweeper that backstops it.
  #
  # ORDER MATTERS, AND THIS BLOCK IS THE SECOND HALF. The bridge was deleted
  # and ryuk verified reachable (a client connects, registers its label
  # filter, disconnects) BEFORE this was written. Shipping it while the
  # routing bug was live would have re-broken mono's Java testcontainers
  # suites and started a tug-of-war: agent re-adds the line, next
  # home-manager switch strips it.
  #
  # SCOPE, WHICH IS NARROWER THAN IT LOOKS. This property is read by the JAVA
  # client only, so it governs mono's Kotlin/Java suites. The NODE client
  # (testcontainers 11.11.0, used by salmon-of-knowledge) reads this file for
  # docker.host/tls settings ONLY and honours nothing but the
  # TESTCONTAINERS_RYUK_DISABLED environment variable, which is set nowhere on
  # this host. So this line never explained the twelve node containers that
  # leaked on 2026-09-14; the routing bug explained both.
  #
  # ONE-SHOT, VIA A STAMP. The removal fixes an edit that is now obsolete.
  # A REAPPEARANCE is somebody's live decision -- most likely an agent hitting
  # a ryuk problem this block cannot see -- and silently reverting that every
  # rebuild is how a tug-of-war starts. So it runs once, then warns.
  #
  # WHY AN ACTIVATION EDIT AND NOT home.file. Testcontainers WRITES this file
  # (that is what the "#Modified by Testcontainers" header is), so making it a
  # read-only store symlink would break the client's own config caching. This
  # removes one line and touches nothing else.
  home.activation.enableTestcontainersRyuk =
    lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      props="$HOME/.testcontainers.properties"
      stamp="$HOME/.local/state/workstation/ryuk-disabled-removed"
      ryuk_line='^[[:space:]]*ryuk\.disabled[[:space:]]*=[[:space:]]*true[[:space:]]*$'
      if [ -f "$props" ] && ${pkgs.gnugrep}/bin/grep -qE "$ryuk_line" "$props"; then
        if [ -e "$stamp" ]; then
          echo "NOTE: $props re-adds ryuk.disabled=true; leaving it alone (already removed once, see $stamp). If ryuk is broken again, check \`ip route get 172.17.0.2\` before working around it." >&2
        else
          run ${pkgs.gnused}/bin/sed -i -E "/$ryuk_line/d" "$props"
          run ${pkgs.coreutils}/bin/mkdir -p "$(dirname "$stamp")"
          run ${pkgs.coreutils}/bin/touch "$stamp"
          echo "NOTE: removed ryuk.disabled=true from $props; testcontainers' reaper is enabled again." >&2
        fi
      fi
    '';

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

  # honkd: durable ACP relay proxy for goose (honk M1b, bead honk-znj.4).
  # Proxies ACP traffic between pigeon-daemon and production goose (:4080).
  # Inert until cutover B4b repoints PIGEON_GOOSE_ACP_URL to ws://127.0.0.1:4280/acp.
  #
  # Unit policy:
  # - StartLimitIntervalSec=0: honkd exits if goose is not up yet at boot; retry forever
  #   with RestartSec=5 until goose is reachable (see honk-oi2 retry bead).
  # - RestartSteps=10, RestartMaxDelaySec=300: back off exponential restart delay up to 5 min
  #   on permanent failure (e.g. unpatched goose rollback) to avoid looping every 5s against
  #   production goose forever (each start opens a control connection and DELETEs leftovers).
  # - X-SwitchMethod=keep-old: home-manager switch must not bounce honkd mid-turn
  #   (drops active streams; copy of devbox pool/door idiom). sd-switch still daemon-reloads,
  #   so a honk bump takes effect at the next restart of any kind (crash, OOM, reboot), and
  #   the honk CLI on PATH updates immediately — honk bumps should be treated as deploys.
  #   An explicit `systemctl --user restart honkd` in a quiet window applies a binary upgrade immediately.
  # - MemoryMax=2G, MemorySwapMax=0: a runaway guard, not a budget; no swap churn. honkd
  #   was OOM-killed at 1G twice on 2026-11-23/24 (workstation-6w7i.26.24): Value-tree
  #   logs (~7x), glibc per-thread arenas that never gave memory back, and every held
  #   session rebuilding its export at once after a goose restart. honk#52 (honk-9qf.37)
  #   bounds all three: logs ~1x their on-disk size, one malloc arena trimmed every 60s,
  #   at most 2 export rebuilds (~15x one transcript each) at a time. Worst case now:
  #   every session log on disk held (~120M on 2026-11-24) + 2 x 15 x the largest log
  #   (~10M) = ~0.5G. 2G is 4x that and matches devbox; a honkd far past 0.5G is a bug.
  # - Excluded from nightly reset-workspace restarts (honkd is a relay daemon, not an
  #   opencode serve pool instance). reset-workspace DOES bounce goose-serve, and honkd
  #   rides that out by re-initializing its upstream connection with backoff.
  # - --turn-hook-url: report every turn's start and end to pigeon's /goose/turn-event so a
  #   registered goose session's Slack channel shows turns from every client (honk chat,
  #   coordinator wakes), not only pigeon's own. Loopback only; the token is pigeon's daemon
  #   token (honkd -> pigeon). Requires a pigeon daemon that has the route (pigeon#181).
  # - --mcp-catalog, --mcp-self-grant: honk chat's `/mcp` turns MCP servers on per
  #   goose session. honkd reads the standalone ~/.config/honk/mcp-catalog.json (generated by
  #   users/dev/mcp-catalog.nix) fresh on every request (secrets stay {file:} refs, read by the
  #   server's wrapper at spawn).
  #   Every server needs a confirming `/mcp enable <name>!` except the --mcp-no-confirm list
  #   (slack-ro cannot post; figma is read-only). `--mcp-allow-tools` (honk-mcp-allow-tools.nix)
  #   holds slack-ro to its read tools in goose, hiding the channel join/leave/mark and
  #   user-group edit tools that slack-mcp-server registers ungated (workstation-5q5l).
  #   `--mcp-self-grant` lets goose agents turn
  #   servers on/off for themselves through swarm's `mcp_list`/`mcp_enable`/`mcp_disable` tools
  #   (honk#24; reason required for `!` servers; removing the flag + restart hides the tools
  #   from newly spawned swarm servers). Needs honk with honk#24: an older honkd refuses
  #   the unknown flags and fails to start.
  # - --mcp-remote-bin: catalog remote servers that send headers (datadog's Bearer {file:} PAT)
  #   or need OAuth (notion) reach goose as stdio servers through pkgs/mcp-remote; the
  #   header secret is read at spawn into an env var, OAuth logins live in ~/.mcp-auth/
  #   (honk#55, honk-9qf.15.17). Notion needs a one-time `mcp-remote
  #   https://mcp.notion.com/mcp` login in a terminal. An older honkd refuses the flag.
  # - --session-tags-bin: /quote's model trim (honk `_honk/oneshot`) runs on a throwaway goose
  #   session; honkd copies the quoted session's session-tags tag onto it so trim spend lands
  #   under the same program (honk#45). An older honkd refuses the flag and fails to start.
  # - --project-mcp: a new session also gets the MCP servers its cwd's repo declares in
  #   opencode.json[c] (walked up to the git root), enabled automatically only when remote,
  #   loopback, header- and OAuth-free (e.g. eternal-machinery's `tec` on :4006). Other
  #   project servers are listed in `/mcp` and need a person's `name!`; user-catalog names win.
  #   Needs honk with honk#30.
  # - --swarm-*, --swarm-default: `/mcp` gains a built-in `swarm` entry (`honk swarm-mcp`),
  #   giving goose sessions swarm_send/swarm_read/swarm_list through pigeon (honk#23, pigeon#187).
  #   `--swarm-default` turns swarm on for every new session (pigeon /launch, coordinators),
  #   opt-out `_meta.honk.swarm:false`. The binary path must stay stable: goose stores the
  #   extension's command per session and re-spawns it after restarts, so a /nix/store path
  #   would break once garbage-collected. Existing sessions get the tools once their swarm server
  #   respawns (`/mcp disable swarm` then `/mcp enable swarm`).
  # - --on-load-model-cmd: on unheld session activation, ask the model-switch policy whether the
  #   session is cold and due for a model switch before its first prompt, failing open on any
  #   error or timeout (honk#54). Needs honk with honk#54: an older honkd refuses the flag.
  systemd.user.services.honkd = {
    Unit = {
      Description = "honkd - durable ACP proxy for goose";
      After = [ "network.target" ];
      X-SwitchMethod = "keep-old";
      StartLimitIntervalSec = 0;
    };
    Service = {
      Type = "simple";
      ExecStart = "${honkPkg}/bin/honkd --listen 127.0.0.1:4280 --models-file ${import ./honk-models.nix { inherit pkgs; }} --upstream http://127.0.0.1:4080/acp --allow-production-upstream --upstream-secret-file /run/secrets/pigeon_goose_acp_token --turn-hook-url http://127.0.0.1:4731/goose/turn-event --turn-hook-token-file /run/secrets/pigeon_daemon_auth_token --mcp-catalog ${config.home.homeDirectory}/.config/honk/mcp-catalog.json --mcp-no-confirm slack-ro,figma ${import ./honk-mcp-allow-tools.nix { inherit lib; }} --mcp-remote-bin ${config.home.homeDirectory}/.nix-profile/bin/mcp-remote --mcp-self-grant --swarm-default --project-mcp --session-tags-bin ${config.home.homeDirectory}/.nix-profile/bin/session-tags --swarm-mcp-bin ${config.home.homeDirectory}/.nix-profile/bin/honk --swarm-pigeon-url http://127.0.0.1:4731 --swarm-pigeon-token-file /run/secrets/pigeon_daemon_auth_token --on-load-model-cmd ${config.home.homeDirectory}/projects/eng-agent-platform/stallwatch/model-switch-on-load.sh";
      Restart = "always";
      RestartSec = 5;
      RestartSteps = 10;
      RestartMaxDelaySec = 300;
      MemoryMax = "2G";
      MemorySwapMax = "0";
    };
    Install = {
      WantedBy = [ "default.target" ];
    };
  };

  # Default model hook for `honk launch` when `--model` is omitted (honk#59).
  # Exec wrapper rather than a symlink so the target script's $0 stays inside
  # its own checkout; fails open to the server default on any error or missing
  # script.
  xdg.configFile."honk/default-model-cmd" = {
    executable = true;
    text = ''
      #!/bin/sh
      exec "${config.home.homeDirectory}/projects/eng-agent-platform/stallwatch/model-switch-on-launch.sh" "$@"
    '';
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

  # Auto-expire old home-manager generations
  # store.options also expires the user nix profile's generations, which
  # nothing else does -- see the matching block in home.devbox.nix.
  services.home-manager.autoExpire = {
    enable = true;
    frequency = "daily";
    timestamp = "-7 days";
    store.cleanup = true;
    store.options = "--delete-older-than 7d";
  };

  # Git SSH wrapper for systemd services (avoids Environment= quoting issues)
  home.file.".local/bin/git-ssh-github" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      exec ${pkgs.openssh}/bin/ssh \
        -i "$HOME/.ssh/id_ed25519_github" \
        -o IdentitiesOnly=yes \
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

      # Fail if working tree is dirty
      if [[ -n "$(${pkgs.git}/bin/git status --porcelain)" ]]; then
        echo "Working tree not clean; skipping auto-pull"
        exit 0
      fi

      # Fetch and pull if there are updates
      ${pkgs.git}/bin/git fetch origin

      local_rev=$(${pkgs.git}/bin/git rev-parse HEAD)
      remote_rev=$(${pkgs.git}/bin/git rev-parse origin/main)

      if [[ "$local_rev" != "$remote_rev" ]]; then
        echo "Pulling updates..."
        ${pkgs.git}/bin/git pull --ff-only origin main
      else
        echo "Git already up to date"
      fi

      # Always attempt switch (handles retry after failed switch).
      # Runs the home-manager CLI pinned by the pulled repo's own flake.lock
      # rather than fetching an unpinned branch tip from GitHub; falls back
      # only if a rollback lands on a commit before `#home-manager` was exposed.
      echo "Applying home-manager..."
      if ${pkgs.nix}/bin/nix eval "$repo#packages.aarch64-linux.home-manager.name" >/dev/null 2>&1; then
        ${pkgs.nix}/bin/nix run "$repo#home-manager" -- switch --flake "$repo#cloudbox"
      else
        ${pkgs.nix}/bin/nix run github:nix-community/home-manager/release-26.11 -- switch --flake "$repo#cloudbox"
      fi

      echo "Update complete"
    '';
  };

  # Systemd service to pull and apply workstation updates
  systemd.user.services.pull-workstation = {
    Unit = {
      Description = "Pull workstation updates and apply home-manager";
      # DO NOT REMOVE. A switch that changes this unit's own file makes sd-switch
      # stop it mid-activation, which leaves changed units stopped and the
      # generation never current. See the same unit in home.devbox.nix.
      X-SwitchMethod = "keep-old";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/pull-workstation";
      StandardOutput = "journal";
      StandardError = "journal";
      Nice = 15;                          # Low scheduling priority
      CPUQuota = "200%";                  # Hard cap at 2 cores (of 4)
      IOSchedulingClass = "idle";         # Yield IO to interactive work
      Environment = [
        "HOME=%h"
        "PATH=${pkgs.nix}/bin:${pkgs.git}/bin:/run/current-system/sw/bin:/run/wrappers/bin"
      ];
    };
  };

  # ---------------------------------------------------------------------------
  # ff-mono-root: keep the mono PRIMARY checkout current.
  #
  # The mono root rots: 84 commits behind origin/main on 2026-07-08, 175 on
  # 07-27, 272 on 08-03, and 27 again within a day of a manual refresh.
  # mono/.agents/skills lives in that tree, so a stale root serves stale agent
  # skills -- on 08-03 that produced a production finding 100x off. Nothing else
  # refreshes it (reset-workspace only prunes merged worktrees).
  #
  # Cloudbox only, and deliberately so: cloudbox is the work machine, devbox is
  # personal, and mono is work. No devbox counterpart is wanted. This file is
  # cloudbox-only by construction, so no isCloudbox guard is needed here -- the
  # same reason its neighbour pull-workstation has none.
  #
  # The script's contract (fast-forward or skip; never reset/stash/clean) is
  # documented at assets/scripts/ff-mono-root and pinned by
  # assets/scripts/test-ff-mono-root.sh, wired into `nix flake check`.
  # ---------------------------------------------------------------------------
  home.file.".local/bin/ff-mono-root" = {
    source = "${assetsPath}/scripts/ff-mono-root";
    executable = true;
  };

  systemd.user.services.ff-mono-root = {
    Unit = {
      Description = "Fast-forward the mono primary checkout (skips if anything is in the way)";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/ff-mono-root";
      StandardOutput = "journal";
      StandardError = "journal";
      Nice = 15;                          # Low scheduling priority
      IOSchedulingClass = "idle";         # Yield IO to interactive work
      # Type=oneshot defaults to TimeoutStartSec=infinity, and `git fetch` has
      # no timeout of its own. A network black hole would leave the unit
      # "activating" forever; the timer does not re-fire a unit that is still
      # activating, so every subsequent night would be skipped with no failure
      # recorded and no log line -- the one genuinely silent-forever path in
      # this design. Bounding it turns that into a visible failed unit.
      TimeoutStartSec = "10min";
      Environment = [
        "HOME=%h"
        "PATH=${pkgs.git}/bin:${pkgs.util-linux}/bin:${pkgs.coreutils}/bin:/run/current-system/sw/bin:/run/wrappers/bin"
      ];
    };
  };

  # Fires at 02:45, fifteen minutes BEFORE the 03:00 nightly-restart-background
  # timer (hosts/cloudbox/configuration.nix) tears down and respawns sessions.
  # The ordering is the whole point: OpenCode snapshots skill content at SESSION
  # START, so refreshing the tree mid-session does nothing for sessions already
  # running. Landing the fast-forward before the 03:00 turnover is what makes
  # every session created afterwards read fresh skills.
  #
  # Daily rather than every-N-hours for the same reason: a mid-day run would
  # mutate a shared working tree that live sessions are reading, and would only
  # benefit sessions spawned later that same day.
  #
  # Honest about the residual risk: 02:45 is BEFORE the 03:00 teardown, so
  # sessions may still be alive and reading the tree while the fast-forward
  # lands. Working-tree file replacement during a merge is not atomic across
  # files, so a session reading at that instant can see a torn mix of old and
  # new. Accepted deliberately: those sessions are idle at 02:45, the window is
  # seconds long, and the alternative (running after teardown but before
  # respawn) means synchronising a user timer against a system unit's internals
  # for a much smaller gain.
  #
  # Persistent is deliberately NOT set. A catch-up run would fire at an
  # arbitrary moment after boot -- likely mid-day, with live sessions actively
  # reading the tree -- which is exactly the mid-day mutation this schedule
  # exists to avoid. The host is always-on, so a missed night is rare and costs
  # one day of drift; a sustained run of misses shows up as the staleness
  # tripwire failing the unit.
  systemd.user.timers.ff-mono-root = {
    Unit = {
      Description = "Nightly fast-forward of the mono primary checkout";
    };
    Timer = {
      OnCalendar = "*-*-* 02:45:00";
      RandomizedDelaySec = "2min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # ---------------------------------------------------------------------------
  # trunk-drift-detector: notice when a PRIMARY root is holding work nobody else
  # can see. Bead workstation-v03j.9.
  #
  # On 2026-08-11 four primary clones under ~/projects were sitting on commits
  # that existed nowhere but this disk -- workstation (that same day), meridian
  # (17d), opencode-cached (17d) and k8s-gitops (140 DAYS) -- and nobody knew
  # about any of them. The pigeon one was found only because a third session
  # needed to pull for a deploy. This is the layer that looks.
  #
  # It complements rather than duplicates its neighbours: ff-mono-root asks "is
  # mono BEHIND", em-drift-detector asks the same of eternal-machinery on devbox,
  # and this asks "is anything AHEAD or dirty" across every primary root here.
  # It never fetches and never writes to a repo (contract at the top of the
  # script), so it is safe to run against ~40 trees that peer sessions are using.
  #
  # Cloudbox-only for now: this is where the swarm runs and where the incidents
  # happened. A devbox rollout would double-report eternal-machinery against
  # em-drift-detector and needs that overlap resolved first.
  #
  # Delivery is the chat (pigeon /alert), deliberately. The bead asked for the daily morning
  # recommendation agent, which was deleted on 2026-08-10 (678ae2f); routing to
  # journald alone would inherit workstation-yb4b ("nothing watches failed user
  # units"), and a detector nobody reads is worth about as much as no detector.
  #
  # Pinned by assets/scripts/test-trunk-drift-detector.sh, wired into
  # `nix flake check`, and mutation-checked (19 mutants, all killed).
  # ---------------------------------------------------------------------------
  home.file.".local/bin/trunk-drift-detector" = {
    source = "${assetsPath}/scripts/trunk-drift-detector";
    executable = true;
  };

  systemd.user.services.trunk-drift-detector = {
    Unit = {
      Description = "Report primary git roots under ~/projects holding stranded commits or uncommitted work (read-only)";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/trunk-drift-detector";
      StandardOutput = "journal";
      StandardError = "journal";
      Nice = 19;
      IOSchedulingClass = "idle";
      # Bounded for the same reason ff-mono-root is: a oneshot stuck in
      # "activating" is never re-fired by its timer, and that failure records
      # nothing at all. Each git call is individually bounded too
      # (TDD_GIT_TIMEOUT), so this ceiling should be unreachable.
      TimeoutStartSec = "10min";
      Environment = [
        "HOME=%h"
        "TDD_ALERT_CMD=${driftAlert}"
        "PATH=${pkgs.git}/bin:${pkgs.util-linux}/bin:${pkgs.coreutils}/bin:${pkgs.gnugrep}/bin:/run/current-system/sw/bin:/run/wrappers/bin"
      ];
    };
  };

  # Every 30 minutes, like em-drift-detector. Frequency is cheap (no network,
  # ~40 local git calls) and it is what makes the alert arrive while the session
  # that stranded the commit is still around to fix it. Persistent so a reboot
  # does not skip a window -- unlike ff-mono-root, a catch-up run here mutates
  # nothing, so there is no mid-day hazard to avoid.
  systemd.user.timers.trunk-drift-detector = {
    Unit = {
      Description = "Timer for the primary-root trunk-drift detector";
    };
    Timer = {
      OnCalendar = "*:0/30";
      Persistent = true;
      RandomizedDelaySec = "3min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # ---- aigateway-cache-miss-watch: Gemini stuck-miss alert + prefix verdict --
  #
  # Complements the opencode `cache-miss-breaker` plugin (workstation-ke9f.1):
  # alerts when any Gemini session in aigateway's ledger hits >=10 consecutive
  # HTTP-200 steps at >=50K context with cache_read_tokens = 0, covering
  # top-level opencode sessions and non-opencode clients (goose), and reporting
  # whether `request_prefix_hash` stayed constant (Vertex-side) or changed
  # between steps (client-side prefix churn). Exits 0 cleanly until the
  # fingerprint columns from mono#5865 (workstation-ke9f.2) are migrated.
  systemd.user.services.aigateway-cache-miss-watch = {
    Unit = {
      Description = "Alert on Gemini sessions stuck at zero prompt-cache reads in aigateway's ledger";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${aigatewayCacheMissWatch}/bin/aigateway-cache-miss-watch";
      StandardOutput = "journal";
      StandardError = "journal";
      TimeoutStartSec = "2min";
      Environment = [
        "HOME=%h"
        "ACM_ALERT_CMD=${driftAlert}"
        "ACM_DOCKER_BIN=${pkgs.docker}/bin/docker"
        "PATH=${pkgs.coreutils}/bin:/run/current-system/sw/bin:/run/wrappers/bin"
      ];
    };
  };

  systemd.user.timers.aigateway-cache-miss-watch = {
    Unit = {
      Description = "Timer for aigateway Gemini cache-miss watch";
    };
    Timer = {
      OnCalendar = "*:0/10";
      Persistent = true;
      RandomizedDelaySec = "1min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # ---- lgtm-mono egress and feed watches (lgtm-oqw2.87, lgtm-oqw2.75) --------
  # Hand-installed regular files in ~/.config/systemd/user/ are cleaned up before checkLinkTargets
  # so that HM can create its managed symlinks without colliding.
  home.activation.cleanupHandInstalledLgtmMonoWatches = lib.hm.dag.entryBefore [ "checkLinkTargets" ] ''
    user_systemd="$HOME/.config/systemd/user"
    wants_dir="$user_systemd/timers.target.wants"

    clean_watch_pair() {
      local name="$1" ts_file="$2" timer_desc="$3"
      local svc="$user_systemd/$name.service"
      local tmr="$user_systemd/$name.timer"
      local want="$wants_dir/$name.timer"
      local svc_was_legacy=0

      # 1. Service: delete only if regular file (not symlink) and contains expected ts file
      if [ ! -L "$svc" ] && [ -f "$svc" ]; then
        if ${pkgs.gnugrep}/bin/grep -q "$ts_file" "$svc" 2>/dev/null; then
          rm -f "$svc"
          echo "cleanupHandInstalledLgtmMonoWatches: removed legacy $svc"
          svc_was_legacy=1
        fi
      fi

      # 2. Timer: delete only if regular file (not symlink) and either matching .service was legacy,
      # or matching .service is absent and timer has the legacy Description line
      if [ ! -L "$tmr" ] && [ -f "$tmr" ]; then
        if [ "$svc_was_legacy" -eq 1 ]; then
          rm -f "$tmr"
          echo "cleanupHandInstalledLgtmMonoWatches: removed legacy $tmr"
        elif [ ! -e "$svc" ] && ${pkgs.gnugrep}/bin/grep -q "$timer_desc" "$tmr" 2>/dev/null; then
          rm -f "$tmr"
          echo "cleanupHandInstalledLgtmMonoWatches: removed legacy $tmr"
        fi
      fi

      # 3. Enabled symlink in timers.target.wants:
      # remove dangling/legacy symlink if it points into ~/.config/systemd/user/ rather than the HM store
      if [ -L "$want" ]; then
        local target
        target="$(readlink "$want" 2>/dev/null || true)"
        case "$target" in
          /nix/store/*) ;;
          "$user_systemd"/*|*"/.config/systemd/user/"*|../*)
            rm -f "$want"
            echo "cleanupHandInstalledLgtmMonoWatches: removed legacy wants symlink $want -> $target"
            ;;
        esac
      fi
    }

    clean_watch_pair "lgtm-mono-egress-watch" "src/monoEgressWatch.ts" "Probe lgtm-mono's GitHub egress every 5 minutes"
    clean_watch_pair "lgtm-mono-feed-watch" "src/monoFeedWatch.ts" "Check package-feed PATs every 6 hours"
  '';

  systemd.user.services.lgtm-mono-egress-watch = {
    Unit = {
      Description = "Page when the lgtm-mono container cannot reach GitHub (lgtm-oqw2.87)";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${localPkgs.lgtm-mono}/bin/lgtm-mono-egress-watch";
      TimeoutStartSec = "3min";
      Environment = [
        "PATH=/run/current-system/sw/bin:/etc/profiles/per-user/dev/bin:%h/.nix-profile/bin"
      ];
    };
  };

  systemd.user.timers.lgtm-mono-egress-watch = {
    Unit = {
      Description = "Probe lgtm-mono's GitHub egress every 5 minutes";
    };
    Timer = {
      OnCalendar = "*:0/5";
      RandomizedDelaySec = "30s";
      Persistent = false;
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  systemd.user.services.lgtm-mono-feed-watch = {
    Unit = {
      Description = "Watch lgtm-mono and lgtm-substrate package-feed PATs for auth failure or upcoming expiry (lgtm-oqw2.75)";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${localPkgs.lgtm-mono}/bin/lgtm-mono-feed-watch";
      TimeoutStartSec = "3min";
      Environment = [
        "PATH=/run/current-system/sw/bin:/etc/profiles/per-user/dev/bin:%h/.nix-profile/bin"
      ];
    };
  };

  systemd.user.timers.lgtm-mono-feed-watch = {
    Unit = {
      Description = "Check package-feed PATs every 6 hours (auth + expiry reminders)";
    };
    Timer = {
      OnCalendar = "*-*-* 02,08,14,20:15:00";
      RandomizedDelaySec = "300s";
      Persistent = true;
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # ---- lane-deadman-watch: notice when a scheduled lane goes QUIET ----------
  #
  # Watches a lane that lives OUTSIDE this repo and is installed imperatively. The failure it
  # exists for is silence, not noise: a lane whose upstream renames a label polls successfully,
  # matches nothing, reports "nothing to do" daily and is indistinguishable from a healthy idle
  # lane -- to systemd, to the journal, and to every OnFailure hook. Its own escalation path
  # cannot report this, because from its point of view nothing went wrong.
  #
  # Deployed here, declaratively, ON PURPOSE. A watchdog co-located with its subject shares its
  # fate and cannot report its subject's absence; this one survives a rebuild that removes the
  # lane entirely, which is exactly when the lane can no longer speak for itself.
  home.file.".local/bin/lane-deadman-watch" = {
    source = "${assetsPath}/scripts/lane-deadman-watch";
    executable = true;
  };

  # `coordinator` is installed on every host by users/dev/opencode-skills.nix.

  home.file.".config/lanes/expect-maven-renovate" = lib.mkIf laneWatchExpected {
    text = ''
      A scheduled lane is expected to be alive on this host.
      Managed by home-manager (users/dev/home.cloudbox.nix, laneWatchExpected).
      Consumed by lane-deadman-watch. This is NOT the lane's arming flag.
    '';
  };

  home.file.".config/lanes/expect-stall-watch" = lib.mkIf stallWatchExpected {
    text = ''
      stall-watch is expected to be alive on this host.
      Managed by home-manager (users/dev/home.cloudbox.nix, stallWatchExpected).
      Consumed by lane-deadman-watch. This is NOT the lane's arming flag.
    '';
  };

  home.file.".config/lanes/expect-agent-wait" = lib.mkIf agentWaitExpected {
    text = ''
      The wait registry (agent-wait) is expected to be alive on this host.
      Managed by home-manager (users/dev/home.cloudbox.nix, agentWaitExpected).
      Consumed by lane-deadman-watch. This is NOT the lane's arming flag.
    '';
  };

  systemd.user.services.lane-deadman-watch = deadmanService {
    description = "Alarm if a scheduled autonomous lane has quietly stopped running";
    env = [
      "HOME=%h"
      "LANE_DEADMAN_FILE=%h/.local/state/lane-maven-renovate.last-success"
      "LANE_EXPECT_FILE=%h/.config/lanes/expect-maven-renovate"
      "LANE_ALERT_STATE=%h/.local/state/lane-deadman-watch.alert"
      "LANE_ALERT_CMD=${driftAlert}"
      "LANE_LABEL=maven-renovate"
      "LANE_SLOT_HOUR=16"
      # CADENCE ASSERTION. Without this the watcher can only ask "did the lane succeed
      # recently", and once the lane can schedule its own follow-up checks that question stops
      # implying "the lane will still run tomorrow": a follow-up chain refreshes the success
      # file exactly like the timer does, so losing the timer leaves this watcher QUIET while
      # the guaranteed floor is gone. Asserting the scheduler directly is the only way to see
      # it, because the evidence the lane produces is precisely what masks it.
      "LANE_CADENCE_UNIT=maven-renovate.timer"
      "LANE_STALE_SLOTS=3"
      "\"LANE_HINT=Check: systemctl --user status maven-renovate.timer && journalctl --user -u maven-renovate.service -n 100\""
      "PATH=${pkgs.coreutils}/bin:/run/current-system/sw/bin:/run/wrappers/bin"
    ];
  };

  systemd.user.services.lane-deadman-watch-stall-watch = deadmanService {
    description = "Alarm if stall-watch has quietly stopped running";
    env = [
      "HOME=%h"
      "LANE_DEADMAN_FILE=%h/.local/state/stall-watch/last-success"
      "LANE_EXPECT_FILE=%h/.config/lanes/expect-stall-watch"
      "LANE_ALERT_STATE=%h/.local/state/lane-deadman-watch-stall-watch.alert"
      "LANE_ALERT_CMD=${driftAlert}"
      "LANE_LABEL=stall-watch"
      # 15-minute ticks with up to a 20-minute run timeout, so two hours tolerates
      # a couple of slow or failed ticks without paging, and with an hourly check
      # detection happens within about 3h.
      "LANE_STALE_SECONDS=7200"
      "LANE_CADENCE_UNIT=stall-watch.timer"
      "\"LANE_HINT=Check: systemctl --user status stall-watch.timer && journalctl --user -u stall-watch.service -n 100\""
      "PATH=${pkgs.coreutils}/bin:/run/current-system/sw/bin:/run/wrappers/bin"
    ];
  };

  # The wait registry's tick (agent-wait.timer, every 5 min, all week; units in eng-agent-platform
  # systemd/). A dead registry is silent by construction: every wait it holds just never fires, and
  # the agents that registered them have stopped watching. 30 min is six missed ticks (a pass is
  # capped at 6 min), per the registry's design doc.
  systemd.user.services.lane-deadman-watch-agent-wait = deadmanService {
    description = "Alarm if the agent-wait registry has quietly stopped running";
    env = [
      "HOME=%h"
      "LANE_DEADMAN_FILE=%h/.local/state/agent-wait/last-success"
      "LANE_EXPECT_FILE=%h/.config/lanes/expect-agent-wait"
      "LANE_ALERT_STATE=%h/.local/state/lane-deadman-watch-agent-wait.alert"
      "LANE_ALERT_CMD=${driftAlert}"
      "LANE_LABEL=agent-wait"
      "LANE_STALE_SECONDS=1800"
      "LANE_CADENCE_UNIT=agent-wait.timer"
      # The restore recipe lives in ONE place, the registry's design doc: it installs and enables
      # both timers (the tick and agent-wait-coverage.timer, which nothing watches), and an inline
      # copy here already drifted once to restoring the tick alone (lgtm-0q1b.25). The hint pulls the
      # root checkout first, on purpose: nothing auto-pulls it, so it can predate the section, and
      # the recipe installs unit files from that same working tree, so reading the doc anywhere
      # else (origin/main) could pair a new recipe with old files. `;` not `&&` after status: it
      # exits non-zero for exactly the dead or missing timer this alarm is about.
      "\"LANE_HINT=Check: systemctl --user status agent-wait.timer agent-wait-coverage.timer agent-wait-relay.service; journalctl --user -u agent-wait.service -n 100. If the units are gone, update the checkout and run the command this prints (it restores both timers and agent-wait-relay.service, which answers devbox and macOS): git -C ~/projects/eng-agent-platform pull --ff-only && sed -n '/^### Restoring the units/,/^## /p' ~/projects/eng-agent-platform/docs/plans/2026-11-13-wait-registry-design.md\""
      "PATH=${pkgs.coreutils}/bin:/run/current-system/sw/bin:/run/wrappers/bin"
    ];
  };

  # 09:00 on weekdays, deliberately OUTSIDE the watched lane's 16:00 window and the timeout that
  # follows it. A check running while a run is still in flight would count that day's slot as
  # missed and fire a full slot early, every time a run took a while.
  systemd.user.timers.lane-deadman-watch = {
    Unit = {
      Description = "Timer for the lane dead-man staleness check";
    };
    Timer = {
      OnCalendar = "Mon..Fri 09:00";
      Persistent = true;
      RandomizedDelaySec = "5min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  systemd.user.timers.lane-deadman-watch-stall-watch = {
    Unit = {
      Description = "Timer for the stall-watch dead-man staleness check";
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

  # Every 15 min: the registry ticks every 5, so an hourly check would let a dead registry sit
  # silent for up to 90 min while waits that should have fired do not.
  systemd.user.timers.lane-deadman-watch-agent-wait = {
    Unit = {
      Description = "Timer for the agent-wait dead-man staleness check";
    };
    Timer = {
      OnCalendar = "*:0/15";
      Persistent = true;
      RandomizedDelaySec = "1min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # ---- pressure-sampler: the instrument for "does this box run well" --------
  #
  # DURABLE ON PURPOSE, unlike the S2 samplers. Those are transient units on
  # tmpfs (workstation-rdsq.3) and that was the right call for a six-day
  # throwaway measurement. This one answers a standing question -- is the box
  # right-sized, and is anything stalling -- so it has to survive a reboot or a
  # user-manager restart without anyone remembering to recreate it.
  #
  # 15s cadence: PSI totals are monotonic counters, so resolution only bounds how
  # short a stall can be localised, and a bazel scope's whole life can be under a
  # minute. Cost is ~10 cgroups x 4 small sysfs reads per tick.
  systemd.user.services.pressure-sampler = {
    Unit = {
      Description = "Sample memory + PSI stall pressure (serves, bazel scopes, host)";
      Documentation = [ "https://github.com/johnnymo87/workstation/blob/main/pkgs/pressure-sampler/default.nix" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${pressureSampler}/bin/pressure-sampler";
      # Never let the instrument become the incident: it must not be able to
      # starve or stall the thing it is measuring.
      Nice = 10;
      IOSchedulingClass = "idle";
      MemoryMax = "128M";
    };
  };

  systemd.user.timers.pressure-sampler = {
    Unit.Description = "Sample memory + PSI stall pressure every 15s";
    Timer = {
      OnBootSec = "1min";
      OnUnitActiveSec = "15s";
      AccuracySec = "1s";
      Unit = "pressure-sampler.service";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # Timer: run at startup + every 4 hours
  systemd.user.timers.pull-workstation = {
    Unit = {
      Description = "Pull workstation updates periodically";
    };
    Timer = {
      OnStartupSec = "10min";
      OnUnitInactiveSec = "4h";
      RandomizedDelaySec = "15min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # Fetch goose host readiness reports from devbox and mac (workstation-6w7i.27.12)
  systemd.user.services.goose-host-reports-fetch = {
    Unit = {
      Description = "Fetch goose host readiness reports from GitHub Actions variables";
      After = [ "network-online.target" ];
      Wants = [ "network-online.target" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${pkgs.writeShellScript "goose-host-reports-fetch-start" ''
        set -u
        if [ -r /run/secrets/github_api_token ]; then
          export GH_TOKEN="$(< /run/secrets/github_api_token)"
        fi
        exec ${localPkgs.goose-host-report}/bin/goose-host-report fetch
      ''}";
    };
  };

  systemd.user.timers.goose-host-reports-fetch = {
    Unit = {
      Description = "Periodically fetch goose host readiness reports";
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

  # Watch johnnymo87/goose upstream-sync.yml (L1) for failed runs or 3-day silence
  # and wake the goose coordinator via pigeon (bead workstation-6w7i.27.19).
  systemd.user.services.goose-sync-watch = {
    Unit = {
      Description = "Alert goose coordinator when upstream-sync.yml (L1) fails or goes quiet";
      After = [ "network-online.target" ];
      Wants = [ "network-online.target" ];
    };
    Service = {
      Type = "oneshot";
      StandardOutput = "journal";
      StandardError = "journal";
      Nice = 19;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "2min";
      ExecStart = "${pkgs.writeShellScript "goose-sync-watch-start" ''
        set -u
        if [ -r /run/secrets/github_api_token ]; then
          export GH_TOKEN="$(< /run/secrets/github_api_token)"
        fi
        exec ${localPkgs.goose-sync-watch}/bin/goose-sync-watch \
          --coordinator-cmd "${config.home.profileDirectory}/bin/coordinator"
      ''}";
    };
  };

  systemd.user.timers.goose-sync-watch = {
    Unit = {
      Description = "Hourly check for johnnymo87/goose upstream-sync.yml failures and staleness";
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

  # NOT HERE, DELIBERATELY: the phantom-busy sweeper. Devbox defines it as a
  # systemd USER unit (users/dev/home.devbox.nix:1312-1358), so diffing the two
  # host files makes cloudbox look like it is missing one. It is not — cloudbox
  # ships it as a SYSTEM service + timer with User=dev in
  # hosts/cloudbox/configuration.nix, because its serve units are system-scoped
  # and the sweeper must query them on the same bus. See step 1 of
  # docs/plans/2026-08-01-cloudbox-serve-reliability-roadmap.md (workstation-s5gl).
}
