{
  description = "Workstation configuration";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-darwin = {
      url = "github:nix-darwin/nix-darwin/nix-darwin-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Pinned to a release tag. Unpinned, this input followed devenv `main` and
    # once locked an unreleased 2.1.3 snapshot that printed nix log lines to
    # stdout, breaking `use devenv` under direnv. Keep it on the same release
    # as eternal-machinery's devenv.yaml `devenv` modules input and its
    # hosted-CI devenv pin (bead eternal-machinery-njrvv.2).
    devenv = {
      url = "github:cachix/devenv/v2.4.0";
    };

    # Used ONLY by gamebox, for Sunshine: 25.11 ships Sunshine 2025.924,
    # which lacks the KWin capture backend the headless-streaming design
    # depends on. Everything else stays on the stable nixpkgs above.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Used ONLY by overlays/cloudflared.nix, for the Go 1.27.3 toolchain the
    # cloudflared security release needs. Locked separately from
    # nixpkgs-unstable so bumping one never moves the other.
    nixpkgs-cloudflared.url = "github:NixOS/nixpkgs/nixos-unstable";

    honk = {
      url = "github:johnnymo87/honk";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, home-manager, nix-darwin, disko, sops-nix, devenv, honk, ... }@inputs:
  let
    # cloudflared security release; see overlays/cloudflared.nix. Applied to
    # every package set that provides cloudflared: pkgsFor (standalone
    # home-manager on every host), the devbox NixOS system (the tunnel
    # connector), and the darwin system.
    cloudflaredOverlay = import ./overlays/cloudflared.nix {
      inherit (inputs) nixpkgs-cloudflared;
    };

    # Centralized pkgs definition to prevent drift
    pkgsFor = system: import nixpkgs {
      inherit system;
      config.allowUnfree = true;
      overlays = [ cloudflaredOverlay ];
    };

    devboxSystem = "aarch64-linux";
    devboxPkgs = pkgsFor devboxSystem;

    # Darwin (macOS) pkgs
    darwinSystem = "aarch64-darwin";
    darwinPkgs = pkgsFor darwinSystem;

    # The package set the Mac's standalone home-manager evaluates against.
    # It must equal the darwin system's pkgs (same nixpkgs, same allowUnfree,
    # same overlays in the same order). Home-manager used to be a nix-darwin
    # module with useGlobalPkgs, which guaranteed that; standalone it has to
    # be kept true by hand. Drift here does not break anything loudly -- it
    # silently rebuilds, and silently changes the store path in every launchd
    # plist, which re-bootstraps (restarts) those agents.
    darwinHomePkgs = darwinPkgs;

    # Self-packaged tools (updated via nix-update in CI)
    localPkgsFor = system: let
      p = pkgsFor system;
      unstablePkgs = import inputs.nixpkgs-unstable {
        inherit system;
        config.allowUnfree = true;
      };
      goose = p.callPackage ./pkgs/goose { };
      goose-link = p.callPackage ./pkgs/goose-link { };
      ro-shell = p.callPackage ./pkgs/ro-shell { };
      cfp = p.callPackage ./pkgs/claude-failover-proxy { };
    in {
      # Claude Code from nixpkgs-unstable (>= 2.1.280 required by Vertex for
      # claude-opus-5-5; stable nixpkgs 26.05 ships 2.1.223 which 400s).
      claude-code = unstablePkgs.claude-code;
      ask-question = p.callPackage ./pkgs/ask-question { };
      # Named `bazel-scope` rather than `bazel`: the DERIVATION provides bin/bazel
      # (it has to shadow the real one on PATH), but a flake output called `bazel`
      # would be a trap for anyone running `nix build .#bazel` expecting bazel.
      bazel-scope = p.callPackage ./pkgs/bazel-scope { };
      bb = p.callPackage ./pkgs/bb { };
      pressure-sampler = p.callPackage ./pkgs/pressure-sampler { };
      beads = p.callPackage ./pkgs/beads { };
      beads-sync = p.callPackage ./pkgs/beads-sync {
        beads = p.callPackage ./pkgs/beads { };
        driftAlert = p.callPackage ./pkgs/opencode-drift-alert { };
      };
      claude-failover-proxy = cfp;
      cfp-shaper = cfp.shaper;
      # Seeds the PRIVATE cfp release asset into the store on macOS, where no
      # GITHUB_TOKEN reaches the builder. Exposed as its own output so it can be
      # run BEFORE a rebuild -- the whole point is that the rebuild it unblocks
      # cannot build it first. See pkgs/cfp-prefetch-darwin/default.nix.
      cfp-prefetch-darwin = p.callPackage ./pkgs/cfp-prefetch-darwin { };
      # The same seed on the NixOS hosts, whose nix-daemons carry no GitHub
      # credential either. See pkgs/cfp-prefetch/default.nix.
      cfp-prefetch = p.callPackage ./pkgs/cfp-prefetch { };
      # SYSTEM-only deploy on macOS: `sudo darwin-rebuild switch` (needs an
      # Admin By Request window once local admin is gone). See
      # pkgs/darwin-switch/default.nix.
      darwin-switch = p.callPackage ./pkgs/darwin-switch {
        cfp-prefetch-darwin = p.callPackage ./pkgs/cfp-prefetch-darwin { };
      };
      # USER-level deploy on macOS, no root: cfp seed, then standalone
      # `home-manager switch`. `nix run .#home-switch` works before it is on
      # PATH (the one-time migration needs exactly that). The home-manager CLI
      # comes from the SAME flake input that builds the configuration, so the
      # CLI and the activation script it drives cannot skew. See
      # pkgs/home-switch/default.nix.
      home-switch = p.callPackage ./pkgs/home-switch {
        cfp-prefetch-darwin = p.callPackage ./pkgs/cfp-prefetch-darwin { };
        home-manager = home-manager.packages.${system}.home-manager;
      };
      # Exposed so pull-workstation on cloudbox/devbox can run the exact
      # home-manager CLI pinned by the pulled flake.lock (`nix run "$repo#home-manager"`)
      # instead of fetching an unpinned branch tip from GitHub on every run.
      home-manager = home-manager.packages.${system}.home-manager;
      codex-lb-status = p.callPackage ./pkgs/codex-lb-status { };
      # Server half of EM's sandboxed history shell; deployed by hosts/devbox/em-history-shell.nix.
      em-history-shell = p.callPackage ./pkgs/em-history-shell { };
      # DevCycle CLI. Provides BOTH `dvc` (CLI, on PATH via home.base.nix) and
      # `dvc-mcp` (the local MCP server opencode-config.nix wires up), so the
      # two can never drift to different @devcycle/cli versions.
      dvc = p.callPackage ./pkgs/dvc { };
      figma-mcp-server = p.callPackage ./pkgs/figma-mcp-server { };
      mcp-remote = p.callPackage ./pkgs/mcp-remote { };
      gclpr = p.callPackage ./pkgs/gclpr { };
      git-work = p.callPackage ./pkgs/git-work { };
      worktree-guard-hook = p.callPackage ./pkgs/worktree-guard-hook { };
      inherit goose;
      goose-roles = p.callPackage ./pkgs/goose-roles {
        agentsDir = ./assets/opencode/agents;
        inherit ro-shell goose;
        astraProvider = (import ./users/dev/codex-lb-models.nix).provider;
        astraModel = (import ./users/dev/agent-twin-models.nix).astra;
        fableModel = (import ./users/dev/agent-twin-models.nix).fable;
      };
      goose-config-enforce = p.callPackage ./pkgs/goose-config-enforce { };
      goose-tool-shell = p.callPackage ./pkgs/goose-tool-shell { };
      goose-canary = p.callPackage ./pkgs/goose-canary { };
      goose-link = p.callPackage ./pkgs/goose-link { };
      goose-cutover = p.callPackage ./pkgs/goose-cutover {
        inherit goose-link;
        cfp-prefetch = p.callPackage ./pkgs/cfp-prefetch { };
        driftAlert = p.callPackage ./pkgs/opencode-drift-alert { };
      };
      goose-host-report = p.callPackage ./pkgs/goose-host-report {
        inherit goose-link;
      };
      goose-sync-watch = p.callPackage ./pkgs/goose-sync-watch { };
      gws = p.callPackage ./pkgs/gws { };
      hm-deploy-gate-sh = p.callPackage ./pkgs/hm-deploy-gate-sh { };
      hm-deploy-canary-sh = p.callPackage ./pkgs/hm-deploy-canary-sh { };
      nvims = p.callPackage ./pkgs/nvims { };
      oc-auto-attach = p.callPackage ./pkgs/oc-auto-attach { };
      oc-context = p.callPackage ./pkgs/oc-context { };
      agent-model-signature = p.callPackage ./pkgs/agent-model-signature { };
      oc-attach-reap = p.callPackage ./pkgs/oc-attach-reap { };
      oc-search = p.callPackage ./pkgs/oc-search { };
      oc-cost = p.callPackage ./pkgs/oc-cost { };
      oc-mcp-enable = p.callPackage ./pkgs/oc-mcp-enable { };
      oc-scoped-shell = p.callPackage ./pkgs/oc-scoped-shell { };
      oc-revive = p.callPackage ./pkgs/oc-revive { };
      oc-session-list = p.callPackage ./pkgs/oc-session-list { };
      oc-tags = p.callPackage ./pkgs/oc-tags { };
      llm-ledger = p.callPackage ./pkgs/llm-ledger { };
      worker-scorecard = p.callPackage ./pkgs/worker-scorecard { };
      goose-poll-guard = p.callPackage ./pkgs/goose-poll-guard { };
      # The honk rev the probe tests is the honk this flake deploys.
      goose-upgrade-probe = p.callPackage ./pkgs/goose-upgrade-probe { honkRev = honk.rev; };
      oc-throwaway-serve = p.callPackage ./pkgs/oc-throwaway-serve { };
      opencode-frontdoor = p.callPackage ./pkgs/opencode-frontdoor { };
      lgtm-mono = p.callPackage ./pkgs/lgtm-mono { };
      # NOTE: `opencode-frontdoor-route-gate` is deliberately NOT exposed here.
      # It needs the PINNED opencode, and that pin lives in
      # `users/dev/home.base.nix` (edited in place by
      # .github/workflows/update-opencode-patched.yml, so it must not be moved).
      # Exposing a flake output would require a second copy of the pin here, which
      # the updater would not bump — the gate would then silently validate a STALE
      # binary while the pool ran the new one: green and wrong, at exactly the
      # moment the gate exists for. The gate is instantiated in home.base.nix
      # against the real pin; `pkgs/opencode-frontdoor/test.sh` runs the same
      # check on demand.
      opencode-launch = p.callPackage ./pkgs/opencode-launch { };
      opencode-serve-auth-sh = p.callPackage ./pkgs/opencode-serve-auth-sh { };
      cdp-focus-proxy = p.callPackage ./pkgs/cdp-focus-proxy { };
      reset-workspace = p.callPackage ./pkgs/reset-workspace { };
      turn-cut-notice = p.callPackage ./pkgs/turn-cut-notice { };
      inherit ro-shell;
      self-compact-plugin = p.callPackage ./pkgs/self-compact-plugin { };
      session-state-plugin = p.callPackage ./pkgs/session-state-plugin { };
      slack-mcp-server = p.callPackage ./pkgs/slack-mcp-server { };
      teamclaude = p.callPackage ./pkgs/teamclaude { };
    } // nixpkgs.lib.optionalAttrs (system == devboxSystem || system == darwinSystem) {
      terraform = p.callPackage ./pkgs/terraform { };
    };

    # macOS host facts
    mac = import ./hosts/Y0FMQX93RR-2/vars.nix;

    # Filter projects by platform tag.
    # Projects without a `platforms` attr are included everywhere.
    allProjects = import ./projects.nix;
    projectsFor = platform: nixpkgs.lib.filterAttrs
      (_: p: !(p ? platforms) || builtins.elem platform p.platforms)
      allProjects;
    # All systems we target
    systems = [ devboxSystem darwinSystem ];

    pluginSrc = ./assets/opencode/plugins;

    # node_modules INCLUDING devDependencies, for the TypeScript test checks
    # below. Deliberately a SECOND deps stage rather than a reuse of the one in
    # pkgs/opencode-plugin-bundle: that one passes `--omit=dev` because a
    # shipped bundle needs no test tooling, and vitest lives in
    # devDependencies. Sharing a single stage would mean either shipping test
    # tooling into every plugin bundle or having no vitest to run here.
    #
    # Built with `importNpmLock.buildNodeModules` (not buildNpmPackage +
    # npmDepsHash) to match the convention pkgs/opencode-plugin-bundle
    # documents at length: each dep is fetched by the lockfile's own SRI
    # integrity, so there is NO output hash to maintain and a nixpkgs nodejs
    # bump can at most trigger a rebuild, never a hash mismatch.
    pluginTestNodeModules = devboxPkgs.importNpmLock.buildNodeModules {
      package = devboxPkgs.lib.importJSON (pluginSrc + "/package.json");
      packageLock = devboxPkgs.lib.importJSON (pluginSrc + "/package-lock.json");
      nodejs = devboxPkgs.nodejs;
      derivationArgs = {
        pname = "opencode-plugin-node-modules-dev";
        version = "0.1.0";
      };
    };

    frontdoorSrc = ./pkgs/opencode-frontdoor;

    # node_modules INCLUDING devDependencies, for the frontdoor vitest check.
    #
    # pkgs/opencode-frontdoor/default.nix builds the SHIPPED artifact with
    # buildNpmPackage + a pinned npmDepsHash; this is a separate deps stage for
    # the same reason the plugin one above is separate from the bundle's. It
    # also uses importNpmLock rather than a second npmDepsHash on purpose: a
    # hash is a thing to maintain and to get wrong, and the lockfile's own SRI
    # integrity already pins every dep.
    frontdoorTestNodeModules = devboxPkgs.importNpmLock.buildNodeModules {
      package = devboxPkgs.lib.importJSON (frontdoorSrc + "/package.json");
      packageLock = devboxPkgs.lib.importJSON (frontdoorSrc + "/package-lock.json");
      nodejs = devboxPkgs.nodejs_22;
      derivationArgs = {
        pname = "opencode-frontdoor-node-modules-dev";
        version = "1.0.0";
      };
    };

    lgtmMonoSrc = ./pkgs/lgtm-mono;

    lgtmMonoTestNodeModules = devboxPkgs.importNpmLock.buildNodeModules {
      package = devboxPkgs.lib.importJSON (lgtmMonoSrc + "/package.json");
      packageLock = devboxPkgs.lib.importJSON (lgtmMonoSrc + "/package-lock.json");
      nodejs = devboxPkgs.nodejs_22;
      derivationArgs = {
        pname = "lgtm-mono-node-modules-dev";
        version = "1.0.0";
      };
    };
  in {
    # Expose local packages for nix-update and nix build.
    # Filter out packages whose meta.platforms excludes the target system
    # (e.g. a package restricted to aarch64 won't appear in packages.x86_64-linux).
    packages = builtins.listToAttrs (map (system: {
      name = system;
      value = let
        all = localPkgsFor system;
        platform = (pkgsFor system).stdenv.hostPlatform;
      in nixpkgs.lib.filterAttrs
        (_: pkg: nixpkgs.lib.meta.availableOn platform pkg)
        all;
    }) systems);

    # Build-level CI gate.
    #
    # `nix flake check` on its own is NOT a build gate for this repo. It
    # *evaluates* `nixosConfigurations` (drv level only) and does not even
    # evaluate `homeConfigurations` -- it just confirms the attrset exists. So a
    # derivation that is fine at eval time but fails at BUILD time sails through
    # CI green and only explodes later, on the user's machine, at `switch` time.
    #
    # That is not hypothetical. #211 added `source "${opencode-serve-auth-sh}"`
    # to three `writeShellApplication`s; that builder runs shellcheck with
    # findings treated as fatal, and shellcheck always emits SC1091 for a source
    # target it cannot resolve -- which a /nix/store path never is at lint time.
    # All three failed to build, taking `home-manager-generation` with them,
    # while CI reported success on both legs. It went unnoticed for a day, so
    # nothing from #211/#212 reached the box, which in turn silently invalidated
    # an unrelated measurement that was about to be acted on. Fixed in #215.
    #
    # Listing the configurations here makes `nix flake check` actually realise
    # them, locally and in CI, by the same command. Both NixOS hosts are
    # aarch64-linux (devbox is ARM on Hetzner, cloudbox is ARM on GCP), so the
    # ubuntu-24.04-arm leg builds all four. This is keyed per-system so the
    # x86_64 leg never tries to realise an aarch64 attribute.
    #
    # Deliberately absent:
    #
    #   The Mac's configurations (darwinConfigurations.<host>.system and
    #     homeConfigurations.<host>) -- BUILDING them needs a macOS builder,
    #     and the home one also contains claude-failover-proxy. Even forcing
    #     their full derivation graph here is out: devenv's aarch64-darwin
    #     package is import-from-derivation of a darwin-only drv, so plain
    #     EVALUATION of the home closure needs a darwin builder too. They are
    #     built by checks.${darwinSystem} further down, which `nix flake check`
    #     realises when it runs on the Mac. (Single attributes still evaluate
    #     fine on this leg -- see bazelrc-disk-cache-tests.)
    #
    #   (nixos-cloudbox and nixos-devbox pull in `claude-failover-proxy` / `cfp-shaper`
    #     from a private repo; they are built in CI by save-before-private ordering:
    #     public checks are built and the Actions store cache is saved BEFORE any
    #     private asset enters the store. Checks with private closures are isolated
    #     via PRIVATE_CHECKS so private binaries are never saved into the public
    #     repository's Actions cache.)
    checks.${devboxSystem} = {
      home-dev = self.homeConfigurations.dev.activationPackage;
      home-cloudbox = self.homeConfigurations.cloudbox.activationPackage;
      nixos-devbox = self.nixosConfigurations.devbox.config.system.build.toplevel;
      nixos-cloudbox = self.nixosConfigurations.cloudbox.config.system.build.toplevel;

      # ---- pkgs/opencode-frontdoor vitest suite (bead workstation-5m47) ----
      #
      # WHY THIS EXISTS: 25 test files and 496 assertions covering the routing
      # layer every consumer is required to go through -- the repo's largest
      # untested surface -- ran NOWHERE. The suite was believed un-runnable as a
      # nix check because it binds loopback sockets; that belief was wrong, and
      # the counter-example was already in the tree (pkgs/opencode-frontdoor/
      # route-gate.nix boots a real opencode serve on 127.0.0.1 inside the
      # sandbox, and depends on the sandbox's private network namespace to make
      # a FIXED port safe). Only the `npm ci` half was a real obstacle, and
      # importNpmLock removes it.
      #
      # Two properties worth knowing before editing:
      #
      #   - This lives under checks.${devboxSystem}, so it is evaluated for
      #     aarch64-linux only and darwin never sees it. The loopback tests
      #     lean on the Linux sandbox's private network namespace; if a darwin
      #     checks leg is ever added, do not assume this one travels.
      #   - It copies the whole ${self} (see below), so it REBUILDS on any
      #     change anywhere in the repo, and 25 socket-driven integration
      #     files now gate every PR. That is the deliberate trade for
      #     hermeticity, but it does promote any flakiness in this suite into
      #     a repo-wide blocker. If one turns out flaky, fix or delete it --
      #     do not skip it, which the skip census below refuses anyway.
      frontdoor-vitest = devboxPkgs.runCommand "frontdoor-vitest-tests" {
        nativeBuildInputs = [ devboxPkgs.nodejs_22 devboxPkgs.diffutils ];
      } ''
        # Copies the whole ${self}, not just the frontdoor directory, for the
        # same reason plugin-vitest does: test/wire-text.test.ts:160 resolves
        # `../../..` to the repo root to assert the operator runbook it points
        # at exists. Measured: with only the package directory, that one case
        # fails ENOENT while the other 495 pass.
        cp -r --no-preserve=mode,ownership ${self} ./repo
        cd ./repo/pkgs/opencode-frontdoor

        # A symlink FARM, not a symlink to the store directory. vitest writes a
        # results cache to node_modules/.vite, and with `ln -s` that resolves
        # into the read-only store: EACCES, raised as an unhandled error that
        # fails the run AFTER every test has already passed. `cp -rs` gives real
        # (writable) directories whose leaves are symlinks into the store, so
        # the cache write lands in the build dir. Version-independent, unlike
        # pinning vitest's cacheDir flag.
        cp -rs ${frontdoorTestNodeModules}/node_modules ./node_modules
        # cp copies the SOURCE's mode, and store directories are r-x: without
        # this the farm is as unwritable as the symlink was, and the EACCES
        # comes back at the same place.
        chmod -R u+w ./node_modules
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME"

        # Typecheck FIRST, and note it is not redundant with the package build.
        # default.nix compiles tsconfig.build.json, which excludes test/ -- so
        # the type-correctness of 25 test files was checked by nothing in CI
        # either. `npm run typecheck` is tsconfig.json, which includes them.
        node_modules/.bin/tsc --noEmit

        node_modules/.bin/vitest run \
          --reporter=default \
          --reporter=json --outputFile.json="$TMPDIR/vitest.json"

        # Same two assertions as plugin-vitest below, for the same reasons: a
        # green runner is not evidence that anything ran. (1) nothing was
        # skipped -- vitest exits 0 over a `describe.skip` and leaves the file
        # in testResults, so a skip is invisible to both the exit code and the
        # file-set check. (2) the set of files vitest EXECUTED equals the
        # *.test.ts files on disk -- a set and not a count, because the failure
        # being defended against is whole-file exclusion by the include
        # pattern, which a count cannot see and which invites a reviewer to
        # "fix" it by bumping the number.
        node -e 'const fs=require("fs"),path=require("path");const j=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));if(!(j.numTotalTests>0)){console.error("GATE FAILURE: vitest reported 0 tests.");process.exit(1)}if(j.numPendingTests>0||j.numTodoTests>0){console.error("GATE FAILURE: "+j.numPendingTests+" skipped and "+j.numTodoTests+" todo test(s). A skipped test is not a passing one; un-skip it or delete it.");process.exit(1)}console.log(j.testResults.map(function(r){return path.relative(process.cwd(),r.name)}).sort().join("\n"))' \
          "$TMPDIR/vitest.json" > "$TMPDIR/ran.txt"

        find test -name '*.test.ts' -type f | sort > "$TMPDIR/ondisk.txt"

        if ! diff -u --label "on disk" --label "actually ran" "$TMPDIR/ondisk.txt" "$TMPDIR/ran.txt"; then
          echo "" >&2
          echo "GATE FAILURE: the *.test.ts files on disk are not the files vitest ran." >&2
          echo "  A '-' line is a file that EXISTS but was NOT RUN -- silently excluded" >&2
          echo "    by vitest's include pattern. That is the defect this check ends." >&2
          echo "  A '+' line is a file vitest ran that this check did not expect --" >&2
          echo "    most likely the on-disk glob above needs widening." >&2
          exit 1
        fi
        touch $out
      '';

      # ---- pkgs/lgtm-mono vitest suite ----
      lgtm-mono-vitest = devboxPkgs.runCommand "lgtm-mono-vitest-tests" {
        nativeBuildInputs = [
          devboxPkgs.nodejs_22
          devboxPkgs.diffutils
          devboxPkgs.bash
          devboxPkgs.jq
          devboxPkgs.coreutils
          devboxPkgs.git
        ];
      } ''
        cp -r --no-preserve=mode,ownership ${self} ./repo
        cd ./repo/pkgs/lgtm-mono

        cp -rs ${lgtmMonoTestNodeModules}/node_modules ./node_modules
        chmod -R u+w ./node_modules
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME"

        node_modules/.bin/tsc --noEmit

        node_modules/.bin/vitest run \
          --reporter=default \
          --reporter=json --outputFile.json="$TMPDIR/vitest.json"

        node -e 'const fs=require("fs"),path=require("path");const j=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));if(!(j.numTotalTests>0)){console.error("GATE FAILURE: vitest reported 0 tests.");process.exit(1)}if(j.numPendingTests>0||j.numTodoTests>0){console.error("GATE FAILURE: "+j.numPendingTests+" skipped and "+j.numTodoTests+" todo test(s). A skipped test is not a passing one; un-skip it or delete it.");process.exit(1)}console.log(j.testResults.map(function(r){return path.relative(process.cwd(),r.name)}).sort().join("\n"))' \
          "$TMPDIR/vitest.json" > "$TMPDIR/ran.txt"

        find test -name '*.test.ts' -type f | sort > "$TMPDIR/ondisk.txt"

        if ! diff -u --label "on disk" --label "actually ran" "$TMPDIR/ondisk.txt" "$TMPDIR/ran.txt"; then
          echo "" >&2
          echo "GATE FAILURE: the *.test.ts files on disk are not the files vitest ran." >&2
          echo "  A '-' line is a file that EXISTS but was NOT RUN -- silently excluded" >&2
          echo "    by vitest's include pattern. That is the defect this check ends." >&2
          echo "  A '+' line is a file vitest ran that this check did not expect --" >&2
          echo "    most likely the on-disk glob above needs widening." >&2
          exit 1
        fi
        touch $out
      '';

      # Phase 9.2 opacity guard. Bash-only, so it adds seconds to the ARM leg that
      # already spends ~3 min realising the three configurations above.
      #
      # WHY THIS EXISTS: the guard was written in Phase 9.2 and then enforced
      # NOWHERE -- no flake check, no CI step, no canary. It sat red on main from
      # #217 (which added a devbox door, and with it two unmarked sites) until
      # 2026-08-01 and nothing noticed. A guard nothing runs is documentation with
      # a shebang.
      frontdoor-opacity = devboxPkgs.runCommand "frontdoor-opacity-guard" {
        nativeBuildInputs = [ devboxPkgs.bash ];
      } ''
        cd ${self}
        bash users/dev/test-frontdoor-opacity.sh
        bash users/dev/test-frontdoor-opacity-guard.sh
        touch $out
      '';

      # Bans `printf|echo "$VAR" | grep -q PAT`, which `set -o pipefail` can
      # invert into reporting a match as a miss -- and, for negative-sense
      # assertions, into a silent false GREEN. #431 and #432 removed 57 of
      # these, two of them in production shell embedded in .nix (one could
      # `rm` a live nvim socket). This keeps number 58 from landing.
      #
      # The suite self-tests its own detector against planted fixtures before
      # scanning, so a rotted regex fails loudly instead of reporting a
      # reassuring "0 violations" over a repo full of them.
      pipefail-inversion = devboxPkgs.runCommand "pipefail-inversion-guard" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnugrep devboxPkgs.gnused
                              devboxPkgs.coreutils devboxPkgs.findutils devboxPkgs.gawk ];
      } ''
        cd ${self}
        bash users/dev/test-pipefail-inversion.sh 2>&1 | tee "$TMPDIR/pi.txt"
        grep -q '^ALL PASS' "$TMPDIR/pi.txt" || {
          echo "GATE FAILURE: pipefail-inversion guard did not reach ALL PASS." >&2
          exit 1
        }
        touch $out
      '';

      # ---- pkgs/astra-probe -------------------------------------------------
      #
      # astra-probe gates every -astra reviewer/oracle dispatch, so its
      # failure mode is a false GREEN: print "astra UP" at a broken codex-lb and
      # the caller dispatches into an empty review it will read as "no findings".
      # The first draft did exactly that -- `.accounts[]` iterates a JSON OBJECT
      # as happily as an array, so a reshaped response printed UP. That is the
      # regression this suite is here for, and most cases below are malformed or
      # drifted payloads rather than happy paths.
      #
      # It runs the SHIPPED executable (ASTRA_PROBE_BIN below), not a copy of the
      # jq logic -- a mirror suite could pass while the installed script kept the
      # bug. The fixtures are throwaway loopback HTTP servers, so no subscription,
      # network or live codex-lb is involved; that the probe honours CODEX_LB_URL
      # is the only reason it is testable at all.
      #
      # The count is PINNED, following checks.oc-attach-reap: most assertions
      # here describe REFUSALS (must not say UP), and a refusal test passes
      # trivially if the probe stops classifying at all, so "OK" alone is close
      # to meaningless.
      astra-probe-tests = devboxPkgs.runCommand "astra-probe-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
        ASTRA_PROBE_BIN = "${devboxPkgs.callPackage ./pkgs/astra-probe { }}/bin/astra-probe";
      } ''
        cd ${self}
        python3 pkgs/astra-probe/test_astra_probe.py 2>&1 | tee "$TMPDIR/astra.txt"
        grep -q '^OK' "$TMPDIR/astra.txt" || {
          echo "GATE FAILURE: astra-probe suite did not pass." >&2
          exit 1
        }
        grep -q '^Ran 19 tests' "$TMPDIR/astra.txt" || {
          echo "GATE FAILURE: expected 19 tests; a suite that stops asserting still prints OK." >&2
          exit 1
        }
        touch $out
      '';

      # ---- pkgs/codex-lb-status (bead workstation-dmkv) ---------------------
      #
      # Runs the SHIPPED binary against throwaway loopback fixtures (via
      # CODEX_LB_PORT); no live codex-lb or subscription involved. Count pinned
      # like astra-probe: several cases assert absence (no `null`, no crash), and
      # those pass trivially if the suite stops running them.
      codex-lb-status-tests = devboxPkgs.runCommand "codex-lb-status-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
        CODEX_LB_STATUS_BIN = "${devboxPkgs.callPackage ./pkgs/codex-lb-status { }}/bin/codex-lb-status";
      } ''
        cd ${self}
        python3 pkgs/codex-lb-status/test_codex_lb_status.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^OK' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: codex-lb-status suite did not pass." >&2
          exit 1
        }
        grep -q '^Ran 22 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 22 tests; a suite that stops asserting still prints OK." >&2
          exit 1
        }
        touch $out
      '';

      # ---- pkgs/aigateway-cache-miss-watch (bead workstation-ke9f.2) --------
      aigateway-cache-miss-watch-tests = devboxPkgs.runCommand "aigateway-cache-miss-watch-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
        ACM_WATCH_BIN = "${devboxPkgs.callPackage ./pkgs/aigateway-cache-miss-watch { }}/bin/aigateway-cache-miss-watch";
      } ''
        cd ${self}
        python3 pkgs/aigateway-cache-miss-watch/test_aigateway_cache_miss_watch.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^OK' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: aigateway-cache-miss-watch suite did not pass." >&2
          exit 1
        }
        grep -q '^Ran 11 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 11 tests; a suite that stops asserting still prints OK." >&2
          exit 1
        }
        touch $out
      '';

      # ---- pkgs/oc-attach-reap (bead workstation-o5s1.14) ------------------
      #
      # This tool SENDS SIGTERM, so its suite is about the ways it could kill
      # the wrong processes rather than about the happy path: a stale or
      # unreadable oracle, a TUI on another door, a TUI a human is typing in,
      # and a process whose age cannot be established. Each of those makes a
      # live TUI look orphaned.
      #
      # The test COUNT is pinned. Most of these assertions describe REFUSALS,
      # and a refusal test passes trivially if the tool stops doing anything at
      # all, so "OK" on its own is close to meaningless here.
      oc-attach-reap = devboxPkgs.runCommand "oc-attach-reap-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.bash devboxPkgs.gnugrep ];
      } ''
        cd ${self}
        # Full path on purpose: users/dev/test-unwired-tests.sh looks for the
        # repo-relative path here, so `cd` into the directory plus a bare
        # filename reads to it as "nothing executes this file". The suite puts
        # its own directory on sys.path, so running from the root works.
        python3 pkgs/oc-attach-reap/test_oc_attach_reap.py 2>&1 | tee "$TMPDIR/reap.txt"
        grep -q '^OK' "$TMPDIR/reap.txt" || {
          echo "GATE FAILURE: oc-attach-reap suite did not pass." >&2
          exit 1
        }
        grep -q '^Ran 18 tests' "$TMPDIR/reap.txt" || {
          echo "GATE FAILURE: expected 18 tests; a suite that stops asserting still prints OK." >&2
          exit 1
        }
        touch $out
      '';

      # ---- pkgs/opencode-launch (bead workstation-o5s1.14) -----------------
      #
      # 111 assertions that ran NOWHERE. The file carried an
      # unwired-test(workstation-3g4j) marker, but that bead is about
      # reset-workspace/test.sh, whose two SIGPIPE assertions are genuinely
      # sandbox-hostile. This suite has no such obstacle and was simply never
      # wired; removing the marker and adding the check took one attempt.
      #
      # It matters now because the --no-attach gate added for
      # workstation-o5s1.14 is asserted here. The helper assertions exercise a
      # MIRROR of the production function, so on their own they could pass
      # while the shipped launcher still attached unconditionally; the
      # source-grep guards in the same file pin the real call site. Both halves
      # are worthless unexecuted.
      opencode-launch-tests = devboxPkgs.runCommand "opencode-launch-tests" {
        # util-linux: setsid, for the oc-auto-attach spawn test (the production
        # spawn_auto_attach runs against a fake to prove the env scrub).
        nativeBuildInputs = with devboxPkgs; [ bash coreutils gnugrep gnused gawk jq util-linux ];
      } ''
        cd ${self}
        bash pkgs/opencode-launch/test.sh 2>&1 | tee "$TMPDIR/ol.txt"
        grep -q '^all opencode-launch helper tests passed' "$TMPDIR/ol.txt" || {
          echo "GATE FAILURE: opencode-launch suite did not reach its final line." >&2
          exit 1
        }
        # COUNT IS PINNED, following checks.oc-pool-attach. The banner alone is
        # a vacuous-green path here: test.sh has two SKIP fall-throughs that
        # still reach it -- jq absent, and default.nix not found beside the
        # test. The second skips EVERY source-grep guard, which is precisely
        # the set that pins the production call site.
        got=$(grep -c '^PASS' "$TMPDIR/ol.txt")
        [ "$got" = "160" ] || {
          echo "GATE FAILURE: expected 160 PASS lines, got $got." >&2
          echo "If you added assertions, bump this deliberately." >&2
          exit 1
        }
        touch $out
      '';

      # ---- pkgs/pressure-sampler (bead workstation-o5s1.11) ----------------
      #
      # The sampler had NO tests and ran in no check. It hardcoded the serve
      # cgroups at system.slice/system-opencode*.slice; the serves moved to a
      # root-level opencode.slice, the old cgroup stayed behind EMPTY, and the
      # glob went on matching it. Nothing errored. Every serve-slice row from
      # the move to 2026-09-16 recorded zeros -- 20-25 MB against four serves
      # actually holding 19.0 GB -- and no per-serve row was emitted at all.
      #
      # The failure mode is the reason for the suite's shape: a cgroup path that
      # is real, readable and WRONG yields confident, plausible, useless numbers.
      # A suite that only asserted "does not crash" would have stayed green
      # throughout, so the central test plants BOTH the ghost and the live slice
      # and pins that the live one wins.
      #
      # The count is PINNED, following checks.oc-auto-attach: "ALL PASS" alone
      # cannot distinguish a passing suite from one that silently stopped
      # asserting, which is the same class of bug as the one under test.
      pressure-sampler-tests = devboxPkgs.runCommand "pressure-sampler-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep
                              devboxPkgs.gawk devboxPkgs.findutils ];
        PRESSURE_SAMPLER_BIN = "${(localPkgsFor devboxSystem).pressure-sampler}/bin/pressure-sampler";
      } ''
        cd ${self}
        bash pkgs/pressure-sampler/test-pressure-sampler.sh 2>&1 | tee "$TMPDIR/ps.txt"
        grep -q '^ALL PASS (47 assertions)' "$TMPDIR/ps.txt" || {
          echo "GATE FAILURE: pressure-sampler suite did not reach ALL PASS (47 assertions)." >&2
          echo "If you added assertions, bump the pinned count here deliberately." >&2
          exit 1
        }
        touch $out
      '';

      # TeamClaude pool-canary classification (bead claude-failover-proxy-w1w).
      # Tests the SAME jq file the cloudbox canary and relogin reminder load
      # (hosts/cloudbox/teamclaude-healthy.jq), against synthetic states and a
      # replay of real samples from the 2026-09-07 blip and 2026-09-10 storm.
      # Count pinned, following checks.pressure-sampler-tests.
      teamclaude-healthy-tests = devboxPkgs.runCommand "teamclaude-healthy-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep
                              devboxPkgs.gawk devboxPkgs.jq ];
      } ''
        cd ${self}
        bash hosts/cloudbox/test-teamclaude-healthy.sh 2>&1 | tee "$TMPDIR/th.txt"
        grep -q '^ALL PASS (25 assertions)' "$TMPDIR/th.txt" || {
          echo "GATE FAILURE: teamclaude-healthy suite did not reach ALL PASS (25 assertions)." >&2
          echo "If you added assertions, bump the pinned count here deliberately." >&2
          exit 1
        }
        touch $out
      '';

      # cf-route-monitor (devbox route-to-api.anthropic.com probe + episode
      # alerting, bead workstation-dkts.2). Hermetic: curl/ip are stubs.
      # Pinned assertion count; see users/dev/test-cf-route-monitor.sh.
      cf-route-monitor-tests = devboxPkgs.runCommand "cf-route-monitor-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep
                              devboxPkgs.gawk devboxPkgs.jq devboxPkgs.gnused
                              devboxPkgs.findutils ];
      } ''
        cd ${self}
        bash users/dev/test-cf-route-monitor.sh 2>&1 | tee "$TMPDIR/cfr.txt"
        grep -q '^ALL PASS (93 assertions)' "$TMPDIR/cfr.txt" || {
          echo "GATE FAILURE: cf-route-monitor suite did not reach ALL PASS (93 assertions)." >&2
          echo "If you added assertions, bump the pinned count here deliberately." >&2
          exit 1
        }
        touch $out
      '';

      # Failover reconciler (devbox em-ci-failover, bead eternal-machinery-0oycj.5).
      # Pinned assertion count; see hosts/devbox/test-em-ci-failover.sh.
      em-ci-failover-tests = devboxPkgs.runCommand "em-ci-failover-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep devboxPkgs.jq devboxPkgs.findutils ];
      } ''
        cd ${self}
        bash hosts/devbox/test-em-ci-failover.sh 2>&1 | tee "$TMPDIR/f.txt"
        grep -q '^ALL PASS (138 assertions)' "$TMPDIR/f.txt" || {
          echo "GATE FAILURE: em-ci-failover suite did not reach ALL PASS (138 assertions)." >&2
          exit 1
        }
        touch $out
      '';

      # em-ci cloudbox switch (pressure + toggle, beads eternal-machinery-evos1, stue2).
      # Pinned count; see pkgs/em-ci-schedule/test.sh.
      em-ci-schedule-tests = devboxPkgs.runCommand "em-ci-schedule-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep devboxPkgs.jq devboxPkgs.tzdata ];
      } ''
        cd ${self}
        export TZDIR=${devboxPkgs.tzdata}/share/zoneinfo
        # The controller passes run the packaged binary with PATH emptied, so a
        # tool missing from its runtimeInputs (awk, once) fails here.
        export EMCI_CONTROLLER_BIN=${devboxPkgs.lib.getExe (devboxPkgs.callPackage ./pkgs/em-ci-schedule { }).controller}
        bash pkgs/em-ci-schedule/test.sh 2>&1 | tee "$TMPDIR/s.txt"
        grep -q '^em-ci-schedule tests: 62 passed, 0 failed$' "$TMPDIR/s.txt" || {
          echo "GATE FAILURE: em-ci-schedule suite did not report 62 passed, 0 failed." >&2
          exit 1
        }
        touch $out
      '';

      # em-ci monitor: GitHub API failure wording (a REST rate limit is not a
      # token problem; eternal-machinery bead bq50q). Pinned assertion count;
      # see hosts/devbox/test-em-ci-monitor.sh.
      em-ci-monitor-tests = devboxPkgs.runCommand "em-ci-monitor-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep devboxPkgs.gnused devboxPkgs.jq ];
      } ''
        cd ${self}
        bash hosts/devbox/test-em-ci-monitor.sh 2>&1 | tee "$TMPDIR/m.txt"
        grep -q '^ALL PASS (17 assertions)' "$TMPDIR/m.txt" || {
          echo "GATE FAILURE: em-ci-monitor suite did not reach ALL PASS (17 assertions)." >&2
          exit 1
        }
        touch $out
      '';

      # slack_send, shared by the em-* monitors (#em-alerts, pigeon bead pigeon-4ogz.9).
      # Pinned assertion count; see hosts/devbox/test-em-slack.sh.
      em-slack-tests = devboxPkgs.runCommand "em-slack-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep
                              devboxPkgs.gawk devboxPkgs.jq ];
      } ''
        cd ${self}
        bash hosts/devbox/test-em-slack.sh 2>&1 | tee "$TMPDIR/e.txt"
        grep -q '^ALL PASS (24 assertions)' "$TMPDIR/e.txt" || {
          echo "GATE FAILURE: em-slack suite did not reach ALL PASS (24 assertions)." >&2
          echo "If you added assertions, bump the pinned count here deliberately." >&2
          exit 1
        }
        touch $out
      '';

      # The suites above build each monitor by prepending em-slack.sh by hand. This
      # checks that the BUILT units do the same (a monitor without slack_send would
      # fail every alert, and ping /fail, only at runtime), and that none of them
      # still loads a Telegram credential.
      em-alerts-wiring = let
        svc = n: self.nixosConfigurations.devbox.config.systemd.services.${n}.serviceConfig;
        units = [ "em-ci-monitor" "em-ci-failover" "em-stack-monitor" ];
      in devboxPkgs.runCommand "em-alerts-wiring" {
        nativeBuildInputs = [ devboxPkgs.gnugrep ];
      } (devboxPkgs.lib.concatMapStrings (n: ''
        grep -q '^slack_send() {' ${(svc n).ExecStart} ||
          { echo "GATE FAILURE: ${n} has no slack_send (em-slack.sh not prepended)" >&2; exit 1; }
        ${devboxPkgs.lib.optionalString (devboxPkgs.lib.any (c: devboxPkgs.lib.hasPrefix "tg_" c) (svc n).LoadCredential)
          "echo 'GATE FAILURE: ${n} still loads a Telegram credential' >&2; exit 1"}
        ${devboxPkgs.lib.optionalString (!(devboxPkgs.lib.any (c: devboxPkgs.lib.hasPrefix "slack_webhook:" c) (svc n).LoadCredential))
          "echo 'GATE FAILURE: ${n} does not load slack_webhook' >&2; exit 1"}
      '') units + "touch $out\n");

      # EM stack monitor (devbox em-stack-monitor, bead eternal-machinery-qpmfc.103.1).
      # Pinned assertion count; see hosts/devbox/test-em-stack-monitor.sh.
      em-stack-monitor-tests = devboxPkgs.runCommand "em-stack-monitor-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep
                              devboxPkgs.gnused devboxPkgs.jq devboxPkgs.git ];
      } ''
        cd ${self}
        bash hosts/devbox/test-em-stack-monitor.sh 2>&1 | tee "$TMPDIR/s.txt"
        grep -q '^ALL PASS (203 assertions)' "$TMPDIR/s.txt" || {
          echo "GATE FAILURE: em-stack-monitor suite did not reach ALL PASS (203 assertions)." >&2
          echo "If you added assertions, bump the pinned count here deliberately." >&2
          exit 1
        }
        touch $out
      '';

      # The BUILT monitor runs a real `#!/usr/bin/env bash` stack-health with a bare
      # PATH, as a system unit does. The suite above fakes stack-health, so it cannot
      # see that the monitor's own PATH lacks a tool stack-health needs.
      em-stack-monitor-path = let
        exec = self.nixosConfigurations.devbox.config.systemd.services.em-stack-monitor.serviceConfig.ExecStart;
        cu = devboxPkgs.coreutils;
      in devboxPkgs.runCommand "em-stack-monitor-path" { } ''
        mkdir -p repo/bin state
        printf '%s\n' '#!${cu}/bin/env bash' \
          'for t in awk curl python3 pgrep ss jq; do command -v "$t" >/dev/null || echo "  missing      FAIL     $t"; done' \
          'echo "SUMMARY: OK"' > repo/bin/stack-health
        printf '%s\n' '#!${cu}/bin/env bash' 'echo manual-live' > mode
        printf '%s\n' '#!${cu}/bin/env bash' 'echo 000' > fetch
        chmod +x repo/bin/stack-health mode fetch
        out_txt=$(${cu}/bin/env -i PATH=${cu}/bin STATE_DIRECTORY=$PWD/state \
          EM_STACK_MONITOR_DRY_RUN=1 EM_STACK_REPO=$PWD/repo \
          EM_STACK_GATE_CMD=${cu}/bin/true EM_STACK_MODE_CMD=$PWD/mode \
          EM_STACK_FETCH_CMD=$PWD/fetch ${exec} 2>&1 || true)
        echo "$out_txt"
        if ! echo "$out_txt" | ${devboxPkgs.gnugrep}/bin/grep -q 'raw keys:'; then
          echo "GATE FAILURE: the built monitor did not finish a dry pass." >&2; exit 1
        fi
        if echo "$out_txt" | ${devboxPkgs.gnugrep}/bin/grep -q 'monitor:blind\|fail:missing'; then
          echo "GATE FAILURE: the built monitor cannot run stack-health with its own PATH." >&2
          exit 1
        fi
        touch $out
      '';

      # devbox pigeon-daemon Slack wiring (pigeon-4ogz.15, chat-transport phase 2).
      # Must be in place BEFORE devbox flips to Slack (pigeon-4ogz.8): without the
      # Slack owner id in the allowlist every bound coordinator refuses his replies,
      # and without the webhook the daemon's direct-fallback alarm has nowhere to go.
      # Eval half: the env and the sops declaration. Build half: the BUILT start
      # script reads the webhook from the secret file and degrades when it is absent
      # (set -euo pipefail would otherwise kill the daemon on a missing file). The
      # webhook URL is a credential and must never appear in Environment=, which
      # `systemctl show` prints to any local uid.
      devbox-pigeon-slack-wiring = let
        cfg = self.nixosConfigurations.devbox.config;
        svc = cfg.systemd.services.pigeon-daemon.serviceConfig;
        lib = devboxPkgs.lib;
        envList = svc.Environment;
        envVal = name: let
          hits = builtins.filter (e: lib.hasPrefix "${name}=" e) envList;
        in if hits == [ ] then null else lib.removePrefix "${name}=" (builtins.head hits);
        allowed = lib.splitString "," (toString (envVal "PIGEON_PULL_ALLOWED_USER_IDS"));
        secret = cfg.sops.secrets.pigeon_slack_alarm_webhook or null;
        checks = {
          "owner id env" = envVal "PIGEON_SLACK_OWNER_USER_ID" == "U0CKTGLSULR";
          "allowlist has Slack owner" = builtins.elem "U0CKTGLSULR" allowed;
          "allowlist has no Telegram id (pigeon-4ogz.13)" = !(builtins.elem "8248645256" allowed);
          "no Telegram sops secret (pigeon-4ogz.13)" = !(cfg.sops.secrets ? telegram_bot_token || cfg.sops.secrets ? telegram_chat_id);
          "webhook not in Environment" = !(builtins.any (e: lib.hasPrefix "PIGEON_SLACK_ALARM_WEBHOOK_URL=" e) envList);
          "webhook sops secret declared" = secret != null;
          "webhook secret owned by dev" = secret != null && secret.owner == "dev" && secret.mode == "0400";
        };
        failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) checks);
        script = svc.ExecStart;
        g = "${devboxPkgs.gnugrep}/bin/grep";
      in
        assert lib.assertMsg (failed == [ ]) "devbox-pigeon-slack-wiring failed: ${lib.concatStringsSep "; " failed}";
        devboxPkgs.runCommand "devbox-pigeon-slack-wiring" { } ''
          s=${script}
          ${g} -qF 'export PIGEON_SLACK_ALARM_WEBHOOK_URL="$(cat ${secret.path})"' "$s" || {
            echo "GATE FAILURE: start script does not export the webhook from ${secret.path}" >&2; exit 1; }
          ${g} -qF '[ -s ${secret.path} ]' "$s" || {
            echo "GATE FAILURE: start script does not guard a missing/empty webhook secret" >&2; exit 1; }
          if ${g} -q 'hooks\.slack\.com' "$s"; then
            echo "GATE FAILURE: a webhook URL is inlined in the start script" >&2; exit 1
          fi
          if ${g} -q 'TELEGRAM_' "$s"; then
            echo "GATE FAILURE: the start script still exports Telegram env (pigeon-4ogz.13)" >&2; exit 1
          fi
          echo "devbox-pigeon-slack-wiring: ${toString (builtins.length (builtins.attrNames checks))} eval + 4 script checks passed" > $out
        '';

      # cloudbox pigeon-daemon Slack wiring (pigeon-4ogz.10, chat-transport
      # phase 2), the cloudbox twin of devbox-pigeon-slack-wiring. Must be in
      # place BEFORE cloudbox flips to Slack: without the Slack owner id in the
      # allowlist every bound coordinator refuses his replies, and without the
      # webhook the daemon's direct-fallback alarm has nowhere to go. Eval half:
      # the env and the sops declaration. Build half: the BUILT start script
      # reads the webhook from the secret file and degrades when it is absent
      # (set -euo pipefail would otherwise kill the daemon on a missing file).
      # The webhook URL is a credential and must never appear in Environment=,
      # which `systemctl show` prints to any local uid.
      cloudbox-pigeon-slack-wiring = let
        cfg = self.nixosConfigurations.cloudbox.config;
        svc = cfg.systemd.services.pigeon-daemon.serviceConfig;
        lib = devboxPkgs.lib;
        envList = svc.Environment;
        envVal = name: let
          hits = builtins.filter (e: lib.hasPrefix "${name}=" e) envList;
        in if hits == [ ] then null else lib.removePrefix "${name}=" (builtins.head hits);
        allowed = lib.splitString "," (toString (envVal "PIGEON_PULL_ALLOWED_USER_IDS"));
        secret = cfg.sops.secrets.pigeon_slack_alarm_webhook or null;
        checks = {
          "owner id env" = envVal "PIGEON_SLACK_OWNER_USER_ID" == "U0CKLESTD45";
          "allowlist has Slack owner" = builtins.elem "U0CKLESTD45" allowed;
          "allowlist has no Telegram id (pigeon-4ogz.13)" = !(builtins.elem "8248645256" allowed);
          "no Telegram sops secret (pigeon-4ogz.13)" = !(cfg.sops.secrets ? telegram_bot_token || cfg.sops.secrets ? telegram_chat_id);
          "no pushes (NOTIFY_OWNER unset)" = !(builtins.any (e: lib.hasPrefix "PIGEON_SLACK_NOTIFY_OWNER=" e) envList);
          "webhook not in Environment" = !(builtins.any (e: lib.hasPrefix "PIGEON_SLACK_ALARM_WEBHOOK_URL=" e) envList);
          "webhook sops secret declared" = secret != null;
          "webhook secret owned by dev" = secret != null && secret.owner == "dev" && secret.mode == "0400";
        };
        failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) checks);
        script = svc.ExecStart;
        g = "${devboxPkgs.gnugrep}/bin/grep";
      in
        assert lib.assertMsg (failed == [ ]) "cloudbox-pigeon-slack-wiring failed: ${lib.concatStringsSep "; " failed}";
        devboxPkgs.runCommand "cloudbox-pigeon-slack-wiring" { } ''
          s=${script}
          ${g} -qF 'export PIGEON_SLACK_ALARM_WEBHOOK_URL="$(cat ${secret.path})"' "$s" || {
            echo "GATE FAILURE: start script does not export the webhook from ${secret.path}" >&2; exit 1; }
          ${g} -qF '[ -s ${secret.path} ]' "$s" || {
            echo "GATE FAILURE: start script does not guard a missing/empty webhook secret" >&2; exit 1; }
          if ${g} -q 'hooks\.slack\.com' "$s"; then
            echo "GATE FAILURE: a webhook URL is inlined in the start script" >&2; exit 1
          fi
          if ${g} -q 'TELEGRAM_' "$s"; then
            echo "GATE FAILURE: the start script still exports Telegram env (pigeon-4ogz.13)" >&2; exit 1
          fi
          echo "cloudbox-pigeon-slack-wiring: ${toString (builtins.length (builtins.attrNames checks))} eval + 4 script checks passed" > $out
        '';

      # The self-hosted runners of modules/private-ci-runners.nix: cloudbox's
      # for private repos (lgtm-0q1b.55, hosts/cloudbox/private-ci.nix). Pins
      # the properties whose loss would be silent: cloudbox runs exactly the
      # private repos it should and devbox runs none (my-podcasts returned to
      # GitHub-hosted runners in lgtm-0q1b.75); no public repo ever gets a
      # runner here and a repo turned public stops its runner; every container
      # is capped and sits in the capped machine-pci.slice (CI must not starve
      # the agents); the registration token is root-only; jobs cannot reach the
      # host nix-daemon (it carries GITHUB_TOKEN and builds outside the caps);
      # and no container starts without the egress fence (it keeps jobs off the
      # host's loopback services, private ranges and GCP's metadata).
      ci-runners-wiring = let
        lib = devboxPkgs.lib;
        knownPublic = [ "johnnymo87/honk" "johnnymo87/my-podcasts" "johnnymo87/pigeon" "johnnymo87/workstation" ];
        cfg = self.nixosConfigurations.cloudbox.config;
        devboxCfg = self.nixosConfigurations.devbox.config;
        gameboxCfg = self.nixosConfigurations.gamebox.config;
        pci = cfg.services.private-ci-runners or { enable = false; runners = { }; };
        names = builtins.attrNames pci.runners;
        repoOf = n: pci.runners.${n}.repo;
        unit = n: cfg.systemd.services."container@${n}";
        svc = n: (unit n).serviceConfig;
        runner = n: cfg.containers.${n}.config.services.github-runners.pci;
        secret = cfg.sops.secrets.${pci.tokenSecret or "pci_runner_token"} or null;
        slice = cfg.systemd.slices.machine-pci.sliceConfig or { };
        pre = n: cfg.containers.${n}.config.systemd.services.github-runner-pci.serviceConfig.ExecStartPre;
        # NO CREDENTIAL IN A NIX-DAEMON THAT A RUNNER CAN REACH (bead
        # eternal-machinery-9zwwd). em-ci containers bind-mount the host daemon
        # socket (devenv needs it); a fixed-output derivation they submit runs in
        # the HOST network namespace and sees any impureEnvVars the daemon
        # carries. So on every host with em-ci runners the daemon's environment
        # must hold no token, and the nix config no access-tokens / netrc. The
        # private cfp assets are seeded instead (modules/cfp-prefetch.nix).
        daemonClean = c: let
          d = c.systemd.services.nix-daemon;
          sc = d.serviceConfig;
          credName = k: builtins.match "(.*(TOKEN|NETRC|PASSWORD|SECRET|CREDENTIAL|AUTH|KEY).*)|((.*_)?PAT(_.*)?)" (lib.toUpper k) != null;
          # Environment= strings may hold several space-separated assignments.
          envNames = lib.concatMap (e: map (a: builtins.head (lib.splitString "=" a))
            (lib.filter (a: a != "") (lib.splitString " " (toString e)))) (lib.toList (sc.Environment or [ ]));
          extra = c.nix.extraOptions;
        in lib.toList (sc.EnvironmentFile or [ ]) == [ ]
          && !(sc ? LoadCredential) && !(sc ? SetCredential) && !(sc ? PassEnvironment)
          && !(builtins.any credName (builtins.attrNames (d.environment or { })))
          && !(builtins.any credName envNames)
          && !(c.nix.settings ? access-tokens) && !(c.nix.settings ? netrc-file)
          && !(c.nix.settings ? impure-env)
          && !(lib.hasInfix "access-tokens" extra) && !(lib.hasInfix "netrc-file" extra)
          && !(lib.hasInfix "impure-env" extra) && !(lib.hasInfix "include" extra)
          && !(c.environment.etc ? "nix/netrc")
          && !((c.sops.templates or { }) ? "nix-daemon-github-token")
          # Other ways a reachable daemon hands out power: no sandbox, host paths
          # mounted into builds, hooks running as root, signing keys, remote
          # builders (root's SSH key), or everyone trusted.
          && (c.nix.settings.sandbox or true) == true
          && (c.nix.settings.extra-sandbox-paths or [ ]) == [ ]
          && !(c.nix.settings ? sandbox-paths)
          && !(c.nix.settings ? post-build-hook) && !(c.nix.settings ? pre-build-hook)
          && !(c.nix.settings ? secret-key-files)
          && c.nix.buildMachines == [ ]
          && !(builtins.elem "*" c.nix.settings.trusted-users);
        daemonSvc = cfg.systemd.services.nix-daemon.serviceConfig;
        checks = {
          "cloudbox: nix-daemon carries no credential (runners reach it)" = daemonClean cfg;
          "devbox: nix-daemon carries no credential (em-ci runners reach it)" = daemonClean devboxCfg;
          "cloudbox: nix-daemon CPU- and memory-capped, no swap" =
            daemonSvc ? CPUQuota && daemonSvc ? MemoryMax && (daemonSvc.MemorySwapMax or null) == "0"
            && (daemonSvc.OOMPolicy or null) == "continue";
          "cloudbox+devbox: cfp-prefetch seeds the private assets instead" =
            cfg.systemd.timers ? cfp-prefetch && devboxCfg.systemd.timers ? cfp-prefetch;
          "cloudbox: enabled" = pci.enable;
          "cloudbox: runs exactly johnnymo87/claude-failover-proxy, johnnymo87/eng-agent-platform" =
            lib.unique (lib.sort lib.lessThan (map repoOf names)) == [
              "johnnymo87/claude-failover-proxy" "johnnymo87/eng-agent-platform" ];
          "cloudbox: no publicRepos escape hatch" = !(pci ? publicRepos);
          "cloudbox: no public repo in allowedRepos" = !(builtins.any (r: builtins.elem r knownPublic) (pci.allowedRepos or [ ]));
          "cloudbox: runner url matches repo" = builtins.all (n: (runner n).url == "https://github.com/${repoOf n}") names;
          "cloudbox: runners carry cloudbox-ci" = builtins.all (n: builtins.elem "cloudbox-ci" (runner n).extraLabels) names;
          "cloudbox: runner is ephemeral (no state between jobs)" = builtins.all (n: (runner n).ephemeral) names;
          "cloudbox: runner user is not dev or root" = builtins.all (n: !(builtins.elem (runner n).user [ "dev" "root" null ])) names;
          "cloudbox: every container in machine-pci.slice" = builtins.all (n: (svc n).Slice or null == "machine-pci.slice") names;
          "cloudbox: every container CPU-capped" = builtins.all (n: (svc n) ? CPUQuota) names;
          "cloudbox: every container memory-capped" = builtins.all (n: (svc n) ? MemoryMax) names;
          "cloudbox: every container cpuset-pinned" = builtins.all (n: (svc n) ? AllowedCPUs) names;
          "cloudbox: slice cpuset-pinned" = slice ? AllowedCPUs;
          "cloudbox: slice CPU-capped" = slice ? CPUQuota;
          "cloudbox: slice memory-capped" = slice ? MemoryMax;
          "cloudbox: runner cannot reach the host nix-daemon (GITHUB_TOKEN, uncapped builds)" = builtins.all (n:
            builtins.elem "/nix/var/nix/daemon-socket"
              cfg.containers.${n}.config.systemd.services.github-runner-pci.serviceConfig.InaccessiblePaths) names;
          "cloudbox: logs-dir wipe and privacy guard run before the runner" = builtins.all (n:
              lib.hasInfix "pci-prestart" (builtins.elemAt (pre n) 0) && lib.hasInfix "pci-visibility-guard" (builtins.elemAt (pre n) 1)) names;
          # The guard's meaning, not just its name (reads the built scripts).
          "cloudbox: privacy guard fails closed and requires private=true" = builtins.all (n: let
              g = builtins.readFile (lib.removePrefix "+" (builtins.elemAt (pre n) 1));
            in lib.hasInfix "set -euo pipefail" g && lib.hasInfix "curl -fsS" g
              && lib.hasInfix ''"$priv" != true'' g) names;
          "cloudbox: the daily check runs the same privacy guard" = builtins.all (n: lib.hasInfix "pci-visibility-guard"
              cfg.containers.${n}.config.systemd.services.pci-visibility-check.script) names;
          "cloudbox: every container requires the egress fence" = builtins.all (n: builtins.elem "pci-egress-fence.service" (unit n).requires) names;
          "cloudbox: egress fence drops private and link-local ranges" = lib.hasInfix "169.254.0.0/16" (cfg.systemd.services.pci-egress-fence.script or "")
            && lib.hasInfix "10.0.0.0/8" (cfg.systemd.services.pci-egress-fence.script or "");
          "cloudbox: token secret root-only" = secret != null && secret.owner == "root" && secret.mode == "0400";
          "devbox: private-ci-runners not enabled" = !(devboxCfg.services.private-ci-runners.enable or false);
          "devbox: no pci-* containers" = !(builtins.any (lib.hasPrefix "pci-") (builtins.attrNames devboxCfg.containers));
        } // lib.concatMapAttrs (host: c: let
          # em-ci runners (modules/em-ci-runners.nix) on both aarch64 hosts. They
          # DO reach the host nix-daemon (devenv), which is why the daemon checks
          # above exist; here: every em-ci container is capped, fenced, and its
          # PAT is root-only.
          em = c.services.em-ci-runners;
          ems = builtins.attrNames em.runners;
          esvc = n: c.systemd.services."container@${n}";
          eslice = c.systemd.slices.machine-emci.sliceConfig or { };
        in {
          "${host}: em-ci enabled with runners" = em.enable && ems != [ ];
          "${host}: every em-ci container CPU- and memory-capped" =
            builtins.all (n: (esvc n).serviceConfig ? CPUQuota && (esvc n).serviceConfig ? MemoryMax) ems;
          "${host}: every em-ci container requires the egress fence" =
            builtins.all (n: builtins.elem "em-ci-egress-fence.service" (esvc n).requires) ems;
          "${host}: egress fence drops link-local (metadata) and private ranges" =
            lib.hasInfix "169.254.0.0/16" (c.systemd.services.em-ci-egress-fence.script or "")
            && lib.hasInfix "10.0.0.0/8" (c.systemd.services.em-ci-egress-fence.script or "");
          "${host}: nixbld egress fence on (FODs from jobs cannot reach host-local services)" =
            em.fenceBuilders && (c.systemd.services ? nixbld-egress-fence)
            && builtins.all (x: lib.hasInfix x c.systemd.services.nixbld-egress-fence.script)
              [ "--gid-owner nixbld" "127.0.0.0/8" "169.254.0.0/16" "10.0.0.0/8" "--dst-type LOCAL" "::1/128" ];
          "${host}: em-ci PAT root-only" = let sec = c.sops.secrets.${em.patSecret}; in sec.owner == "root" && sec.mode == "0400";
        } // lib.optionalAttrs (host == "cloudbox") {
          "cloudbox: every em-ci container in machine-emci.slice" =
            builtins.all (n: ((esvc n).serviceConfig.Slice or null) == "machine-emci.slice") ems;
          # The slice must hold every runner at its cap, with >= 2 CPUs each.
          "cloudbox: machine-emci.slice fits all runners (6G and 2 CPUs each)" = let
              gb = x: lib.toInt (lib.removeSuffix "G" x);
              n = builtins.length ems;
            in gb (eslice.MemoryMax or "0G") >= n * gb em.memoryMax
              && em.slice.cpus >= 2 * n;
          "cloudbox: em-ci and private-ci cpusets disjoint, CPUs 0-1 run no CI" = let
              cpus = str: lib.concatMap (r: let b = map lib.toInt (lib.splitString "-" r); in
                lib.range (builtins.head b) (lib.last b)) (lib.splitString "," str);
              e = cpus (eslice.AllowedCPUs or "0");
              p = cpus (c.systemd.slices.machine-pci.sliceConfig.AllowedCPUs or "0");
            in !(builtins.any (x: builtins.elem x p) e)
              && !(builtins.any (x: x < 2) (e ++ p));
          "cloudbox: em-ci runners yield to host pressure, with a toggle (evos1, stue2)" =
            em.schedule != null && c.systemd.timers ? em-ci-schedule
            && c.systemd.services.em-ci-schedule.environment.EMCI_RUNNER_PREFIX == "cloudbox-em-ci-";
          "cloudbox: machine-emci.slice cpuset-pinned, CPU- and memory-capped, no swap" =
            eslice ? AllowedCPUs && eslice ? CPUQuota && eslice ? MemoryMax && (eslice.MemorySwapMax or null) == "0";
        }) { cloudbox = cfg; devbox = devboxCfg; gamebox = gameboxCfg; }
        // {
          # gamebox (bead eternal-machinery-0h8kg). Evaluating it on aarch64
          # needs always-allow-substitutes, which CI sets (ci.yml) and the
          # AGENTS.md flake-check section documents for local runs.
          "gamebox: nix-daemon carries no credential (em-ci runners reach it)" = daemonClean gameboxCfg;
        };
        failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) checks);
      in
        assert lib.assertMsg (failed == [ ]) "ci-runners-wiring failed: ${lib.concatStringsSep "; " failed}";
        devboxPkgs.runCommand "ci-runners-wiring" { } ''
          echo "ci-runners-wiring: ${toString (builtins.length (builtins.attrNames checks))} eval checks passed" > $out
        '';

      # pigeon-daemon survives a Node change from a system switch (pigeon-odrg).
      # cloudbox's 26.05 switch moved the daemon to a new Node ABI and it
      # crash-looped 54 times on ERR_DLOPEN_FAILED until better-sqlite3 was
      # rebuilt by hand. Every machine's start script must run pigeon's
      # scripts/ensure-native-modules.sh BEFORE it execs the daemon, under the
      # daemon's own node, with the build tools the rebuild needs, and a failed
      # rebuild must stop the systemd units restarting (exit 78) rather than
      # recompile on every restart. Eval half: unit settings and the Mac's
      # script string. Build half: line order in the built systemd scripts.
      pigeon-native-check-wiring = let
        lib = devboxPkgs.lib;
        g = "${devboxPkgs.gnugrep}/bin/grep";
        unit = host: self.nixosConfigurations.${host}.config.systemd.services.pigeon-daemon.serviceConfig;
        prevents78 = host: let v = (unit host).RestartPreventExitStatus or null; in
          v != null && builtins.elem "78" (lib.splitString " " (toString v));
        hm = self.homeConfigurations.${mac.hostname}.config;
        macAgent = hm.launchd.agents.pigeon-daemon.config;
        macScript = lib.concatStringsSep "\n" macAgent.ProgramArguments;
        macNodeDir = builtins.unsafeDiscardStringContext (builtins.head (lib.splitString ":" macAgent.EnvironmentVariables.PATH));
        macBeforeExec = builtins.head (lib.splitString "exec " macScript);
        checks = {
          "devbox: exit 78 stops restarts" = prevents78 "devbox";
          "cloudbox: exit 78 stops restarts" = prevents78 "cloudbox";
          "macbook: check runs before the daemon's exec" =
            lib.hasInfix "/Code/pigeon/scripts/ensure-native-modules.sh" macBeforeExec;
          "macbook: --node-dir is the node first on the agent's PATH" =
            lib.hasInfix "--node-dir ${macNodeDir}" macBeforeExec
            && lib.hasInfix "exec ${macNodeDir}/node" macScript;
          "macbook: latched, alarmed, fails with 78" =
            lib.hasInfix "--latch" macBeforeExec && lib.hasInfix "--alarm" macBeforeExec
            && lib.hasInfix "3) exit 78 ;;" macBeforeExec;
        };
        failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) checks);
        scriptCheck = host: ''
          s=${(unit host).ExecStart}
          e=$(${g} -n 'scripts/ensure-native-modules.sh' "$s" | head -1 | cut -d: -f1)
          x=$(${g} -n '^exec .*/bin/node ' "$s" | head -1 | cut -d: -f1)
          [ -n "$e" ] && [ -n "$x" ] && [ "$e" -lt "$x" ] || {
            echo "GATE FAILURE: ${host} start script does not run ensure-native-modules.sh before exec'ing the daemon" >&2; exit 1; }
          for want in '--node-dir ${self.nixosConfigurations.${host}.pkgs.nodejs}/bin' \
              'exec ${self.nixosConfigurations.${host}.pkgs.nodejs}/bin/node ' \
              '--build-path ' '--latch ' '--alarm' '3) exit 78 ;;'; do
            ${g} -qF -- "$want" "$s" || { echo "GATE FAILURE: ${host} start script lacks '$want'" >&2; exit 1; }
          done
          w=$(${g} -n 'PIGEON_SLACK_ALARM_WEBHOOK_URL=' "$s" | head -1 | cut -d: -f1)
          [ -n "$w" ] && [ "$w" -lt "$e" ] || {
            echo "GATE FAILURE: ${host} runs the check before the alarm webhook is exported" >&2; exit 1; }
        '';
      in
        assert lib.assertMsg (failed == [ ]) "pigeon-native-check-wiring failed: ${lib.concatStringsSep "; " failed}";
        devboxPkgs.runCommand "pigeon-native-check-wiring" { } ''
          ${scriptCheck "devbox"}
          ${scriptCheck "cloudbox"}
          echo "pigeon-native-check-wiring: ${toString (builtins.length (builtins.attrNames checks))} eval + 2 hosts x 8 script checks passed" > $out
        '';

      # cloudbox Grafana loopback exposure and security wiring (workstation-4si2.3).
      # Guard cloudbox host firewall: enabled, SSH (TCP 22) + Mosh (UDP 60000-61000)
      # only, loopback-only trustedInterfaces, no per-interface overrides, reverse-path
      # filter on, iptables backend (matches lgtm-container-network.nix), and
      # DOCKER-USER eth0 drop in extraCommands.
      cloudbox-host-firewall = let
        cfg = self.nixosConfigurations.cloudbox.config;
        fw = cfg.networking.firewall;
        lib = devboxPkgs.lib;
        checks = {
          "firewall enabled" = fw.enable == true;
          "nftables disabled (iptables backend)" = cfg.networking.nftables.enable == false;
          "trustedInterfaces is [ \"lo\" ] only" = fw.trustedInterfaces == [ "lo" ];
          "per-interface firewall overrides empty" = fw.interfaces == { };
          "reverse-path filter enabled" = fw.checkReversePath != false;
          "allowedTCPPorts is [ 22 ] only" = fw.allowedTCPPorts == [ 22 ];
          "allowedTCPPortRanges is empty" = fw.allowedTCPPortRanges == [ ];
          "allowedUDPPorts is empty" = fw.allowedUDPPorts == [ ];
          "allowedUDPPortRanges is Mosh 60000-61000" =
            fw.allowedUDPPortRanges == [ { from = 60000; to = 61000; } ];
          "DOCKER-USER eth0 drop present in extraCommands" =
            lib.hasInfix "DOCKER-USER -i eth0 -j nixos-fw-docker-ext" fw.extraCommands;
          "DOCKER-USER eth0 cleanup present in extraStopCommands" =
            lib.hasInfix "DOCKER-USER -i eth0 -j nixos-fw-docker-ext" fw.extraStopCommands;
        };
        failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) checks);
      in
        if failed != [ ] then
          throw "cloudbox-host-firewall failed: ${lib.concatStringsSep ", " failed}"
        else
          devboxPkgs.runCommand "cloudbox-host-firewall" { } ''
            touch "$out"
          '';

      # Loopback bind on 127.0.0.1:3000 is explicit and guarded because cloudbox
      # has a public IP and no NixOS firewall. Eval half: module options, secrets,
      # datasources, and env override immunity. Build half: greps the rendered
      # grafana.ini that the service daemon script actually passes to -config.
      cloudbox-grafana-exposure = let
        cfg = self.nixosConfigurations.cloudbox.config;
        lib = devboxPkgs.lib;
        grafana = cfg.services.grafana;
        settings = if builtins.isAttrs (grafana.settings or null) then grafana.settings else { };
        server = if builtins.isAttrs (settings.server or null) then settings.server else { };
        analytics = if builtins.isAttrs (settings.analytics or null) then settings.analytics else { };
        news = if builtins.isAttrs (settings.news or null) then settings.news else { };
        security = if builtins.isAttrs (settings.security or null) then settings.security else { };
        users = if builtins.isAttrs (settings.users or null) then settings.users else { };
        provisionSettings = grafana.provision.datasources.settings or null;
        datasources =
          if provisionSettings != null && provisionSettings ? datasources && builtins.isList provisionSettings.datasources
          then provisionSettings.datasources
          else [ ];
        firstDs = if datasources != [ ] then builtins.head datasources else { };
        firstDsJson = if builtins.isAttrs (firstDs.jsonData or null) then firstDs.jsonData else { };

        sopsAdmin = cfg.sops.secrets.grafana_admin_password or null;
        sopsSecretKey = cfg.sops.secrets.grafana_secret_key or null;

        userGrafana = cfg.users.users.grafana or null;

        svc = cfg.systemd.services.grafana or null;
        grafanaUnit = cfg.systemd.units."grafana.service" or null;
        grafanaUnitText =
          if grafanaUnit != null && builtins.isAttrs grafanaUnit && builtins.isString (grafanaUnit.text or null)
          then grafanaUnit.text
          else "";
        grafanaUnitLines = lib.splitString "\n" grafanaUnitText;
        globalEnv = cfg.systemd.globalEnvironment or { };
        systemdUnits = cfg.systemd.units or { };

        script =
          if svc != null && svc ? script && builtins.isString svc.script && svc.script != "" then svc.script
          else if svc != null && svc ? serviceConfig && builtins.isString (svc.serviceConfig.ExecStart or null) then svc.serviceConfig.ExecStart
          else "";
        iniMatch = builtins.match ".*grafana server [^\n]*-config ([^ \n]+).*" script;
        rawIniPath =
          if iniMatch != null then builtins.head iniMatch
          else "/nonexistent/grafana.ini";
        iniPath = builtins.appendContext rawIniPath (builtins.getContext script);

        checks = {
          "grafana enabled" = (grafana.enable or false) == true;
          "server http_addr is 127.0.0.1" = (server.http_addr or null) == "127.0.0.1";
          "server http_port is 3000" = (server.http_port or null) == 3000;
          "server protocol is http" = (server.protocol or null) == "http";
          "openFirewall is false" = (grafana.openFirewall or null) == false;

          "reporting_enabled is false" = (analytics.reporting_enabled or null) == false;
          "check_for_updates is false" = (analytics.check_for_updates or null) == false;
          "check_for_plugin_updates is false" = (analytics.check_for_plugin_updates or null) == false;
          "feedback_links_enabled is false" = (analytics.feedback_links_enabled or null) == false;
          "news_feed_enabled is false" = (news.news_feed_enabled or null) == false;

          "users allow_sign_up is false" = (users.allow_sign_up or null) == false;
          "plugin.frser-sqlite-datasource block_list contains grafana.db" =
            let blockList = settings."plugin.frser-sqlite-datasource".block_list or null;
            in builtins.isString blockList && lib.hasInfix "grafana.db" blockList;
          "auth.anonymous enabled is absent or false" =
            (settings."auth.anonymous".enabled or false) == false;
          # Grafana's default is true: one click publishes to snapshots.raintank.io.
          "snapshots external_enabled is false" =
            (settings.snapshots.external_enabled or null) == false;
          # Setting ha_peers opens the alerting gossip listener on 0.0.0.0:9094.
          "unified_alerting ha_peers unset or empty" =
            (settings.unified_alerting.ha_peers or "") == "";
          "datasource pathOptions sets busy_timeout" =
            builtins.isString (firstDsJson.pathOptions or null)
            && lib.hasInfix "_pragma=busy_timeout(" firstDsJson.pathOptions;

          "admin_password is sops file ref" =
            sopsAdmin != null && builtins.isString (security.admin_password or null) && security.admin_password == "$__file{${sopsAdmin.path}}";
          "secret_key is sops file ref" =
            sopsSecretKey != null && builtins.isString (security.secret_key or null) && security.secret_key == "$__file{${sopsSecretKey.path}}";
          "sops admin password secret owned by grafana 0400" =
            sopsAdmin != null && builtins.isAttrs sopsAdmin && (sopsAdmin.owner or null) == "grafana" && (sopsAdmin.mode or null) == "0400";
          "sops secret key secret owned by grafana 0400" =
            sopsSecretKey != null && builtins.isAttrs sopsSecretKey && (sopsSecretKey.owner or null) == "grafana" && (sopsSecretKey.mode or null) == "0400";

          "grafana in llm-ledger group" =
            userGrafana != null && builtins.isList (userGrafana.extraGroups or null) && builtins.elem "llm-ledger" userGrafana.extraGroups;
          "declarativePlugins has frser-sqlite-datasource" =
            builtins.isList (grafana.declarativePlugins or null)
            && builtins.any (p: builtins.isAttrs p && (p.pname or "") == "frser-sqlite-datasource") grafana.declarativePlugins;

          "exactly one provisioned datasource" = builtins.length datasources == 1;
          "datasource is frser-sqlite-datasource" = (firstDs.type or null) == "frser-sqlite-datasource";
          "datasource path is /var/lib/llm-ledger/ledger.db" = (firstDsJson.path or null) == "/var/lib/llm-ledger/ledger.db";
          "datasource pathPrefix is file:" = (firstDsJson.pathPrefix or null) == "file:";
          "datasource pathOptions contains mode=ro" =
            builtins.isString (firstDsJson.pathOptions or null) && lib.hasInfix "mode=ro" firstDsJson.pathOptions;
          "datasource attachLimit is 0" = (firstDsJson.attachLimit or null) == 0;
          "datasource editable is false" = (firstDs.editable or null) == false;

          "no GF_ in unit Environment" =
            grafanaUnitText != ""
            && !(builtins.any (line: lib.hasInfix "Environment=" line && lib.hasInfix "GF_" line) grafanaUnitLines);
          "no EnvironmentFile in unit" =
            grafanaUnitText != ""
            && !(lib.hasInfix "EnvironmentFile=" grafanaUnitText);
          "no GF_* in systemd globalEnvironment" =
            builtins.isAttrs globalEnv
            && !(builtins.any (k: lib.hasPrefix "GF_" k) (builtins.attrNames globalEnv));
          "no grafana.service.d drop-in units" =
            builtins.isAttrs systemdUnits
            && !(builtins.any (k: lib.hasPrefix "grafana.service.d" k) (builtins.attrNames systemdUnits));
          "grafana service has no overrideStrategy drop-in" =
            svc != null && (svc.overrideStrategy or "") != "asDropin";
        };
        failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) checks);
        awk = "${devboxPkgs.gawk}/bin/awk";
      in
        assert lib.assertMsg (failed == [ ]) "cloudbox-grafana-exposure failed: ${lib.concatStringsSep "; " failed}";
        devboxPkgs.runCommand "cloudbox-grafana-exposure" { } ''
          ini="${iniPath}"
          [ -s "$ini" ] || { echo "GATE FAILURE: rendered grafana ini $ini missing or empty" >&2; exit 1; }
          ${awk} '
            BEGIN {
              section = ""
              err = 0
            }
            /^[ \t]*[;#]/ { next }
            /^[ \t]*$/ { next }
            /^[ \t]*\[.+\][ \t]*$/ {
              section = $0
              sub(/^[ \t]*\[/, "", section)
              sub(/\].*$/, "", section)
              next
            }
            /=/ {
              key = $0
              sub(/=.*$/, "", key)
              sub(/^[ \t]+/, "", key)
              sub(/[ \t]+$/, "", key)

              val = $0
              sub(/^[^=]*=/, "", val)
              sub(/^[ \t]+/, "", val)
              sub(/[ \t]+$/, "", val)

              count[section, key]++
              vals[section, key] = val
            }
            END {
              if (count["server", "http_addr"] != 1) {
                print "GATE FAILURE: [server] http_addr must appear exactly once, found " count["server", "http_addr"] > "/dev/stderr"
                err = 1
              } else if (vals["server", "http_addr"] != "127.0.0.1") {
                print "GATE FAILURE: [server] http_addr is " vals["server", "http_addr"] ", expected 127.0.0.1" > "/dev/stderr"
                err = 1
              }
              if (vals["server", "http_port"] != "3000") {
                print "GATE FAILURE: [server] http_port is " vals["server", "http_port"] ", expected 3000" > "/dev/stderr"
                err = 1
              }
              if (vals["server", "protocol"] != "http") {
                print "GATE FAILURE: [server] protocol is " vals["server", "protocol"] ", expected http" > "/dev/stderr"
                err = 1
              }

              if (vals["analytics", "reporting_enabled"] != "false") {
                print "GATE FAILURE: [analytics] reporting_enabled is " vals["analytics", "reporting_enabled"] ", expected false" > "/dev/stderr"
                err = 1
              }
              if (vals["analytics", "check_for_updates"] != "false") {
                print "GATE FAILURE: [analytics] check_for_updates is " vals["analytics", "check_for_updates"] ", expected false" > "/dev/stderr"
                err = 1
              }
              if (vals["analytics", "check_for_plugin_updates"] != "false") {
                print "GATE FAILURE: [analytics] check_for_plugin_updates is " vals["analytics", "check_for_plugin_updates"] ", expected false" > "/dev/stderr"
                err = 1
              }

              if (index(vals["security", "admin_password"], "$__file{") != 1) {
                print "GATE FAILURE: [security] admin_password does not start with $__file{" > "/dev/stderr"
                err = 1
              }
              if (index(vals["security", "secret_key"], "$__file{") != 1) {
                print "GATE FAILURE: [security] secret_key does not start with $__file{" > "/dev/stderr"
                err = 1
              }

              if (vals["users", "allow_sign_up"] != "false") {
                print "GATE FAILURE: [users] allow_sign_up is " vals["users", "allow_sign_up"] ", expected false" > "/dev/stderr"
                err = 1
              }

              if (vals["snapshots", "external_enabled"] != "false") {
                print "GATE FAILURE: [snapshots] external_enabled is " vals["snapshots", "external_enabled"] ", expected false" > "/dev/stderr"
                err = 1
              }
              if (vals["unified_alerting", "ha_peers"] != "") {
                print "GATE FAILURE: [unified_alerting] ha_peers is set; that opens a gossip listener on 0.0.0.0:9094" > "/dev/stderr"
                err = 1
              }

              if (count["auth.anonymous", "enabled"] > 0 && vals["auth.anonymous", "enabled"] != "false") {
                print "GATE FAILURE: [auth.anonymous] enabled is " vals["auth.anonymous", "enabled"] ", must be absent or false" > "/dev/stderr"
                err = 1
              }

              if (index(vals["plugin.frser-sqlite-datasource", "block_list"], "grafana.db") == 0) {
                print "GATE FAILURE: [plugin.frser-sqlite-datasource] block_list does not contain grafana.db" > "/dev/stderr"
                err = 1
              }

              if (err) exit 1
            }
          ' "$ini" || exit 1
          echo "cloudbox-grafana-exposure: ${toString (builtins.length (builtins.attrNames checks))} eval + ini checks passed" > $out
        '';

      # cloudbox Grafana provisioned dashboards guard (workstation-4si2.4, Phase 3).
      # Asserts that the provisioned dashboard provider is configured with
      # allowUiUpdates = false and options.path pointing to the dashboards dir,
      # and runs check_grafana_dashboards.py to lint and execute all dashboard queries.
      cloudbox-grafana-dashboards = let
        cfg = self.nixosConfigurations.cloudbox.config;
        lib = devboxPkgs.lib;
        grafana = cfg.services.grafana;
        dashboardSettings = grafana.provision.dashboards.settings or null;
        providers =
          if dashboardSettings != null && dashboardSettings ? providers && builtins.isList dashboardSettings.providers
          then dashboardSettings.providers
          else [ ];
        firstProv = if providers != [ ] then builtins.head providers else { };
        provPath = firstProv.options.path or null;

        checks = {
          "grafana enabled" = (grafana.enable or false) == true;
          "exactly one dashboard provider" = builtins.length providers == 1;
          "dashboard provider type is file" = (firstProv.type or null) == "file";
          "dashboard provider folder is LLM" = (firstProv.folder or null) == "LLM";
          "dashboard provider allowUiUpdates is false" = (firstProv.allowUiUpdates or null) == false;
          "dashboard provider disableDeletion is true" = (firstProv.disableDeletion or null) == true;
          "dashboard provider options.path points to grafana-dashboards" =
            provPath != null && lib.hasSuffix "hosts/cloudbox/grafana-dashboards" (toString provPath);
        };
        failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) checks);
      in
        assert lib.assertMsg (failed == [ ]) "cloudbox-grafana-dashboards failed: ${lib.concatStringsSep "; " failed}";
        devboxPkgs.runCommand "cloudbox-grafana-dashboards" {
          nativeBuildInputs = [
            (devboxPkgs.python3.withPackages (ps: [ ps.tzdata ]))
          ];
        } ''
          cd ${self}
          export HOME="$TMPDIR"
          PYTHONPATH="pkgs/llm-ledger:pkgs/oc-tags" python3 hosts/cloudbox/check_grafana_dashboards.py hosts/cloudbox/grafana-dashboards
          echo "cloudbox-grafana-dashboards: ${toString (builtins.length (builtins.attrNames checks))} eval + lint+execute checks passed" > $out
        '';

      # Stale credo-diff checkout sweep (devbox credo-diff-sweep).
      # Pinned assertion count; see hosts/devbox/test-credo-diff-sweep.sh.
      credo-diff-sweep-tests = devboxPkgs.runCommand "credo-diff-sweep-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep ];
      } ''
        cd ${self}
        bash hosts/devbox/test-credo-diff-sweep.sh 2>&1 | tee "$TMPDIR/c.txt"
        grep -q '^ALL PASS (11 assertions)' "$TMPDIR/c.txt" || {
          echo "GATE FAILURE: credo-diff-sweep suite did not reach ALL PASS (11 assertions)." >&2
          exit 1
        }
        touch $out
      '';

      # Disk-triggered dead-path GC (devbox nix-gc-floor).
      # Pinned assertion count; see hosts/devbox/test-nix-gc-floor.sh.
      nix-gc-floor-tests = devboxPkgs.runCommand "nix-gc-floor-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep ];
      } ''
        cd ${self}
        bash hosts/devbox/test-nix-gc-floor.sh 2>&1 | tee "$TMPDIR/g.txt"
        grep -q '^ALL PASS (17 assertions)' "$TMPDIR/g.txt" || {
          echo "GATE FAILURE: nix-gc-floor suite did not reach ALL PASS (17 assertions)." >&2
          exit 1
        }
        touch $out
      '';

      # ---------------------------------------------------------------------
      # workstation-dad9: five suites that existed and ran nowhere.
      #
      # The bead estimated all of these as "add a checks entry and grep the
      # final PASS line". Running them first showed that was true of two. What
      # the other three needed is recorded on each check below, because the
      # useful artifact is not the wiring, it is the reason the estimate was
      # wrong.
      # ---------------------------------------------------------------------

      # The worktree-guard pre-commit hook: 7 cases over the only remaining
      # enforcement of the read-only-trunk rule, including the LOAD-BEARING
      # bypasses (merge must still work, or `git pull` at a deploy root breaks).
      #
      # It could not be a check while it pointed at the raw asset, whose shebang
      # is #!/bin/bash: a nix sandbox has only /bin/sh (measured). Rather than
      # patch a copy for the sandbox's benefit, the hook is now a package whose
      # interpreter is a store path, home-manager deploys THAT, and this check
      # runs the suite against the same artifact -- so a green check here is a
      # statement about the deployed hook, not about a sandbox-only variant.
      #
      # That package also closed a live hazard: /bin/bash is declared nowhere in
      # this repo and exists on cloudbox only as an undeclared hand-made symlink,
      # so a reprovisioned host would have deployed an unexecutable hook.
      # pool-route-clients: 14 source-guard assertions over PRODUCTION files --
      # users/dev/home.base.nix and hosts/cloudbox/configuration.nix. It is a
      # tripwire rather than a unit test, and that is the point: the same class
      # as checks.frontdoor-opacity.
      #
      # Why this file earns a check rather than deletion. Its own HISTORY block
      # (test-pool-route-clients.sh:42-48) records that it once asserted the
      # OPPOSITE of the current behaviour -- it required the lgtm-sessions attach
      # hint to resolve a serve URL via pigeon /route -- and because it pinned
      # the stale behaviour as correct while running NOWHERE, it protected the
      # last direct-to-serve data-plane call site from being fixed for two
      # phases. A guard that runs is what keeps that fix fixed.
      #
      # Two vacuous-green paths were fixed in the same commit as this wiring.
      # The suite printed its gate token ("ALL PASS") and exited 0 when
      # home.base.nix was not beside it, and silently skipped the four
      # control-plane exemption assertions when configuration.nix was absent.
      # Either one would have let this check pass having adjudicated nothing, so
      # both are now fatal. The count below is the second half of that fix:
      # pin it, and update it in the same commit that adds an assertion.
      pool-route-clients-guards = devboxPkgs.runCommand "pool-route-clients-guards" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnugrep devboxPkgs.coreutils ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash users/dev/test-pool-route-clients.sh 2>&1 | tee "$TMPDIR/prc.txt"
        grep -q '^ALL PASS' "$TMPDIR/prc.txt" || {
          echo "GATE FAILURE: pool-route-clients did not reach ALL PASS." >&2
          exit 1
        }
        [ "$(grep -c '^ok: ' "$TMPDIR/prc.txt")" = 14 ] || {
          echo "GATE FAILURE: expected 14 'ok: ' lines, got" \
               "$(grep -c '^ok: ' "$TMPDIR/prc.txt")." >&2
          exit 1
        }
        touch $out
      '';

      # oc-pool-attach: 87 assertions, and the name says "mirror" on purpose.
      #
      # ~70 of those assertions exercise helpers REDEFINED inside test.sh
      # (classify_oc_invocation, parse_serve_url, resolve_pigeon_auth), so they
      # cannot fail when pkgs/oc-pool-attach/default.nix drifts -- measured: a
      # logic mutation in the production classify body survives all of them. The
      # honest half is the ~17 source-greps over default.nix, which are real
      # regression tripwires (the IFS tab-split read anti-pattern, the POST
      # /place fallback, and FRONTDOOR_URL/session vs the stale anchor).
      #
      # Wired anyway, following the precedent set by the lgtm-gh mirror suite in
      # PR #370 (that mirror is gone -- its body was extracted to a real .sh
      # file the tests executed, and later moved to the private lgtm repo):
      # leaving the file unwired ran the honest greps NOWHERE AT ALL.
      # Execution and fidelity are orthogonal problems, and the *-mirror-tests
      # suffix exists so a green here cannot be misread as "production is
      # covered". Killing the mirror is tracked in workstation-dimz, which now
      # owns this file too.
      #
      # Three vacuous-green paths were closed in the same commit as the wiring:
      # a missing default.nix printed SKIP and fell through to the final banner
      # (so the only non-tautological half was optional), jq absent silently
      # dropped 9 assertions the same way, and the count below pins both shut.
      oc-pool-attach-mirror-tests = devboxPkgs.runCommand "oc-pool-attach-mirror-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.jq devboxPkgs.gnugrep devboxPkgs.coreutils
        ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash pkgs/oc-pool-attach/test.sh 2>&1 | tee "$TMPDIR/opa.txt"
        grep -q '^all oc-pool-attach tests passed' "$TMPDIR/opa.txt" || {
          echo "GATE FAILURE: oc-pool-attach suite did not reach its final banner." >&2
          exit 1
        }
        [ "$(grep -c '^PASS' "$TMPDIR/opa.txt")" = 87 ] || {
          echo "GATE FAILURE: expected 87 'PASS' lines, got" \
               "$(grep -c '^PASS' "$TMPDIR/opa.txt")." >&2
          exit 1
        }
        touch $out
      '';

      # ---- workstation-oo4q: suites that used to shell out to nix themselves --
      #
      # Each of these three extracted its subject by running `nix eval` or
      # `nix build` INSIDE the test, which a build sandbox cannot do (no daemon
      # socket, no network, recursive-nix off). Each now takes the artifact
      # through a seam instead, so the CHECK's dependency graph does the
      # building and the suite only ever reads a path. Same shape as
      # WORKTREE_GUARD_HOOK_DIR below: the check points at the artifact
      # home-manager actually deploys, not a sandbox-only rebuild.
      #
      # Two sandbox facts these preambles work around, both measured:
      #   - /usr/bin/env does not exist, so the disk-cleanup suite now writes
      #     its generated harness with an absolute bash shebang.
      #   - /tmp/opencode does not exist, and two of these mktemp into it.
      disk-cleanup-worktree-tests = devboxPkgs.runCommand "disk-cleanup-worktree-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.git devboxPkgs.python3
          devboxPkgs.coreutils devboxPkgs.gnugrep devboxPkgs.findutils
          devboxPkgs.jq
        ];
        DISK_CLEANUP_SRC = self.homeConfigurations.cloudbox.config.home.file.".local/bin/disk-cleanup".source;
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        mkdir -p /tmp/opencode
        export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
        export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
        bash users/dev/test-disk-cleanup-worktrees.sh 2>&1 | tee "$TMPDIR/dc.txt"
        grep -q '^all disk-cleanup worktree tests passed' "$TMPDIR/dc.txt" || {
          echo "GATE FAILURE: disk-cleanup suite did not reach its final banner." >&2
          exit 1
        }
        # Pinned, following checks.oc-auto-attach: a suite that stops
        # adjudicating must not be able to present as green.
        [ "$(grep -c '^PASS ' "$TMPDIR/dc.txt")" = 41 ] || {
          echo "GATE FAILURE: expected 41 'PASS ' lines, got" \
               "$(grep -c '^PASS ' "$TMPDIR/dc.txt")." >&2
          exit 1
        }
        touch $out
      '';

      # disk-cleanup's docker reclamation step (section 4c). Same SRC seam and
      # same anti-vacuity pin as its worktree sibling above.
      #
      # WHY IT IS WORTH ITS OWN CHECK. The step runs `rm -f` on containers and
      # `image prune -a` against a daemon that also hosts somebody's running
      # development stack, at 03:00, unattended. Its keep-guards were each
      # written against a container that exists on cloudbox today, and the
      # suite's keep-assertions were each confirmed to FAIL under a mutation
      # that disables the guard they cover, so a guard that rots cannot stay
      # green.
      disk-cleanup-docker-tests = devboxPkgs.runCommand "disk-cleanup-docker-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.python3
          devboxPkgs.coreutils devboxPkgs.gnugrep
        ];
        DISK_CLEANUP_SRC = self.homeConfigurations.cloudbox.config.home.file.".local/bin/disk-cleanup".source;
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash users/dev/test-disk-cleanup-docker.sh 2>&1 | tee "$TMPDIR/dcd.txt"
        grep -q '^=== 33 passed, 0 failed ===' "$TMPDIR/dcd.txt" || {
          echo "GATE FAILURE: disk-cleanup docker suite did not reach its 33/0 tally." >&2
          exit 1
        }
        # Pinned, following checks.oc-auto-attach: the tally is printed by the
        # suite, so one gutted to three assertions still prints a truthful
        # "3 passed, 0 failed". The count is what makes deletion visible.
        [ "$(grep -c '^PASS  ' "$TMPDIR/dcd.txt")" = 33 ] || {
          echo "GATE FAILURE: expected 33 'PASS' lines, got" \
               "$(grep -c '^PASS  ' "$TMPDIR/dcd.txt")." >&2
          exit 1
        }
        touch $out
      '';

      # disk-cleanup's opencode.log rotation (section 6, workstation-o5s1.6).
      # It truncates a file ~16 live serves hold open; the suite pins the
      # properties that make that safe (same inode, O_APPEND writer lands at
      # offset 0, with a control proving the hole check can fail). Mutations
      # checked 2026-09-29: mv-and-recreate fails 2 assertions, skipping the
      # tail save fails 2.
      disk-cleanup-logrotate-tests = devboxPkgs.runCommand "disk-cleanup-logrotate-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.python3
          devboxPkgs.coreutils devboxPkgs.gnugrep
        ];
        DISK_CLEANUP_SRC = self.homeConfigurations.cloudbox.config.home.file.".local/bin/disk-cleanup".source;
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash users/dev/test-disk-cleanup-logrotate.sh 2>&1 | tee "$TMPDIR/dcl.txt"
        grep -q '^=== 8 passed, 0 failed ===' "$TMPDIR/dcl.txt" || {
          echo "GATE FAILURE: logrotate suite did not reach its 8/0 tally." >&2
          exit 1
        }
        [ "$(grep -c '^PASS  ' "$TMPDIR/dcl.txt")" = 8 ] || {
          echo "GATE FAILURE: expected 8 'PASS' lines." >&2
          exit 1
        }
        touch $out
      '';

      # Same seam and same reason as disk-cleanup-worktree-tests above: the suite
      # would otherwise `nix eval` its own subject, which a build sandbox cannot
      # do. DISK_WATCH_SRC hands it the exact file home-manager deploys, so the
      # bytes under test are the bytes that ship and the CHECK's dependency graph
      # does the building.
      disk-watch-tests = devboxPkgs.runCommand "disk-watch-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep
        ];
        DISK_WATCH_SRC = self.homeConfigurations.cloudbox.config.home.file.".local/bin/disk-watch".source;
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash users/dev/test-disk-watch.sh 2>&1 | tee "$TMPDIR/dw.txt"
        grep -q '^18 passed, 0 failed' "$TMPDIR/dw.txt" || {
          echo "GATE FAILURE: disk-watch suite did not reach its 18/0 tally." >&2
          exit 1
        }
        # Pinned, following checks.oc-auto-attach: a suite that stops
        # adjudicating must not be able to present as green. The tally line
        # alone is not enough -- it is printed by the suite itself, so a suite
        # truncated to two assertions would still print a truthful "2 passed".
        [ "$(grep -c '^PASS  ' "$TMPDIR/dw.txt")" = 18 ] || {
          echo "GATE FAILURE: expected 18 'PASS' lines, got" \
               "$(grep -c '^PASS  ' "$TMPDIR/dw.txt")." >&2
          exit 1
        }
        touch $out
      '';

      # The SAME suite, run against DEVBOX's instantiation of disk-watch.
      #
      # WHY A SECOND CHECK AND NOT A WIDER FIRST ONE. disk-cleanup.nix generates
      # one script from one function and instantiates it per host, so the logic
      # is shared -- but the CONSTANTS are not, and constants are exactly what
      # this suite adjudicates. Devbox warns at 90 and clears at 86 because its
      # ordinary post-GC baseline is 84% on a 149G root (measured 2026-09-13);
      # cloudbox's 85/80 shipped to devbox would alert every day forever. A
      # single check could only pin one host's numbers, and the unpinned host is
      # the one that would silently drift back to useless.
      #
      # It also pins the remedy string per host. Cloudbox's alert names
      # `disk-cleanup.service`; devbox has no such unit, so naming it there would
      # hand the reader a command that does nothing at the moment the disk is
      # full. That is a content bug no threshold test could catch.
      disk-watch-devbox-tests = devboxPkgs.runCommand "disk-watch-devbox-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep
        ];
        DISK_WATCH_SRC = self.homeConfigurations.dev.config.home.file.".local/bin/disk-watch".source;
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        # Devbox's bracket: warn 90, clear 84. QUIET/DEADBAND/CLEARED sit just
        # under each line so the suite's own sanity checks prove the bracket is
        # the host's actual one rather than a loose range that anything passes.
        # DEADBAND=85 is inside 84..89 (state must survive); CLEARED=83 is below
        # the clear line (state must be dropped). The band is wide on devbox
        # because its daily GC swing is only ~0.25 points -- see disk-cleanup.nix.
        export DISK_WATCH_TEST_QUIET_PCT=89
        export DISK_WATCH_TEST_WARN_PCT=90
        export DISK_WATCH_TEST_DEADBAND_PCT=85
        export DISK_WATCH_TEST_CLEARED_PCT=83
        export DISK_WATCH_TEST_REMEDY_TOKEN=nix-collect-garbage
        bash users/dev/test-disk-watch.sh 2>&1 | tee "$TMPDIR/dwd.txt"
        grep -q '^18 passed, 0 failed' "$TMPDIR/dwd.txt" || {
          echo "GATE FAILURE: devbox disk-watch suite did not reach its 18/0 tally." >&2
          exit 1
        }
        # Same anti-vacuity pin as the cloudbox check above.
        [ "$(grep -c '^PASS  ' "$TMPDIR/dwd.txt")" = 18 ] || {
          echo "GATE FAILURE: expected 18 'PASS' lines, got" \
               "$(grep -c '^PASS  ' "$TMPDIR/dwd.txt")." >&2
          exit 1
        }
        touch $out
      '';

      # The per-host Bazel disk-cache policy in the generated ~/.bazelrc.
      #
      # WHAT IT PROTECTS. cloudbox runs with `common --disk_cache=` (off) and
      # macOS keeps a populated one. That asymmetry is the whole point and it is
      # fragile: both lines live in one builder, and the obvious "cleanup" is to
      # hoist them back into the shared prefix -- which is where the --disk_cache
      # line started, and is how the first draft of this change silently stripped
      # the laptop's only offline cache.
      #
      # WHY THE SEAM IS A writeText AND NOT A home.file .source. Unlike
      # disk-watch and disk-cleanup, the bazelrc is produced by a home.activation
      # entry rather than a home.file, so there is no store path to point at. The
      # check reads the activation script's own `.data` -- the exact text that
      # gets heredoc'd to ~/.bazelrc -- and materialises it as a file for the
      # suite. Same principle as the other SRC seams: the bytes under test are
      # the bytes that ship, and the check's dependency graph does the evaluating.
      #
      # BOTH HOSTS ARE CHECKED AGAINST REAL EVALUATED OUTPUT, including Darwin.
      # The note elsewhere in this file that the Mac's configurations "need a
      # macOS builder" is about BUILDING the activation package; EVALUATING one string
      # attribute out of it works fine on aarch64-linux and costs seconds. A
      # first draft of this check asserted the Darwin half against the Nix source
      # text with an awk extractor, on the false assumption that evaluation was
      # unavailable -- that extractor was keyed on `lib.optionals isDarwin [` and
      # would have started matching the wrong block the moment a second such
      # branch appeared above it. Evaluated bytes have no such failure mode.
      # bazel-reap deletes multi-gigabyte trees on a 15-minute timer, on a box
      # a dozen agent sessions share. Same SRC seam as the two checks above,
      # for the same sandbox reason.
      bazel-reaper-tests = devboxPkgs.runCommand "bazel-reaper-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep
          devboxPkgs.findutils devboxPkgs.python3
        ];
        BAZEL_REAP_SRC = self.homeConfigurations.cloudbox.config.home.file.".local/bin/bazel-reap".source;
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash users/dev/test-bazel-reaper.sh 2>&1 | tee "$TMPDIR/br.txt"
        grep -q '^=== 98 passed, 0 failed ===' "$TMPDIR/br.txt" || {
          echo "GATE FAILURE: bazel-reap suite did not reach its 98/0 tally." >&2
          exit 1
        }
        # Same anti-vacuity pin as its neighbours: the tally is printed by the
        # suite, so a suite gutted to three assertions still prints a truthful
        # "3 passed, 0 failed". The count is what makes deletion visible.
        [ "$(grep -c '^  PASS: ' "$TMPDIR/br.txt")" = 98 ] || {
          echo "GATE FAILURE: expected 98 'PASS' lines, got" \
               "$(grep -c '^  PASS: ' "$TMPDIR/br.txt")." >&2
          exit 1
        }
        touch $out
      '';

      cargo-reaper-tests = devboxPkgs.runCommand "cargo-reaper-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep
          devboxPkgs.findutils devboxPkgs.python3
        ];
        CARGO_REAP_SRC = self.homeConfigurations.cloudbox.config.home.file.".local/bin/cargo-reap".source;
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash users/dev/test-cargo-reaper.sh 2>&1 | tee "$TMPDIR/cr.txt"
        grep -q '^=== 57 passed, 0 failed ===' "$TMPDIR/cr.txt" || {
          echo "GATE FAILURE: cargo-reap suite did not reach its 57/0 tally." >&2
          exit 1
        }
        [ "$(grep -c '^  PASS: ' "$TMPDIR/cr.txt")" = 57 ] || {
          echo "GATE FAILURE: expected 57 'PASS' lines, got" \
               "$(grep -c '^  PASS: ' "$TMPDIR/cr.txt")." >&2
          exit 1
        }
        touch $out
      '';

      bazelrc-disk-cache-tests = devboxPkgs.runCommand "bazelrc-disk-cache-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep
        ];
        BAZELRC_CLOUDBOX_SRC = devboxPkgs.writeText "cloudbox-bazelrc-activation"
          self.homeConfigurations.cloudbox.config.home.activation.generateBazelrc.data;
        BAZELRC_DARWIN_SRC = devboxPkgs.writeText "darwin-bazelrc-activation"
          self.homeConfigurations.${mac.hostname}.config.home.activation.generateBazelrc.data;
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash users/dev/test-bazelrc-disk-cache.sh 2>&1 | tee "$TMPDIR/bdc.txt"
        grep -q '^25 passed, 0 failed' "$TMPDIR/bdc.txt" || {
          echo "GATE FAILURE: bazelrc disk-cache suite did not reach its 25/0 tally." >&2
          exit 1
        }
        # Same anti-vacuity pin as the disk-watch checks: the tally line is
        # printed by the suite itself, so a suite truncated to two assertions
        # would still print a truthful "2 passed, 0 failed".
        [ "$(grep -c '^PASS  ' "$TMPDIR/bdc.txt")" = 25 ] || {
          echo "GATE FAILURE: expected 25 'PASS' lines, got" \
               "$(grep -c '^PASS  ' "$TMPDIR/bdc.txt")." >&2
          exit 1
        }
        touch $out
      '';

      # Devbox's standalone /tmp scratch sweeper. Same SRC seam and same
      # anti-vacuity pin as the two checks above.
      #
      # WHY THIS ONE IS WORTH A CHECK OF ITS OWN. Every other guard in this
      # repo protects a report; this script's failure mode is `shutil.rmtree`
      # on somebody's working tree. The guards it carries were each written
      # after a real deletion -- cloudbox's worktree sweeper removed a LIVE
      # opencode session's directory on 2026-09-01 -- and the suite's four
      # keep-assertions were each confirmed to FAIL under a mutation that
      # disables the guard they cover, so a guard that rots cannot stay green.
      #
      # The suite drives the sweeper at a fixture tree through the
      # TMP_SCRATCH_ROOTS seam and never touches the real /tmp.
      tmp-scratch-sweep-tests = devboxPkgs.runCommand "tmp-scratch-sweep-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.git devboxPkgs.python3
          devboxPkgs.coreutils devboxPkgs.gnugrep devboxPkgs.findutils
        ];
        TMP_SCRATCH_SWEEP_SRC = self.homeConfigurations.dev.config.home.file.".local/bin/tmp-scratch-sweep".source;
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
        export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
        bash users/dev/test-tmp-scratch-sweep.sh 2>&1 | tee "$TMPDIR/tss.txt"
        grep -q '^all tmp-scratch-sweep tests passed' "$TMPDIR/tss.txt" || {
          echo "GATE FAILURE: tmp-scratch-sweep suite did not reach its final banner." >&2
          exit 1
        }
        [ "$(grep -c '^PASS  ' "$TMPDIR/tss.txt")" = 36 ] || {
          echo "GATE FAILURE: expected 36 'PASS' lines, got" \
               "$(grep -c '^PASS  ' "$TMPDIR/tss.txt")." >&2
          exit 1
        }
        touch $out
      '';

      # Devbox's nightly venv sweeper (idle worktrees' devenv venvs, plus
      # devenv's shell-*.sh caches). Same SRC seam and same anti-vacuity pin as
      # tmp-scratch-sweep-tests above, and the same reason for existing: the
      # failure mode is `shutil.rmtree` inside a worktree somebody works in.
      # Every keep-assertion was confirmed to FAIL under a mutation that
      # disables the guard it covers (see the commit that added the suite).
      #
      # The suite drives the sweeper at fixture trees through VENV_SWEEP_ROOTS,
      # at a fixture database through VENV_SWEEP_SESSION_DB, and never touches
      # the real ~/projects or the real opencode.db.
      # installPackages without the window in which ~/.nix-profile has no
      # home-manager packages (users/dev/hm-atomic-profile.{nix,sh}). nix and
      # nix-env are stubs inside the suite; it never touches a real profile.
      # Count pinned like the suites around it.
      hm-atomic-profile-tests = devboxPkgs.runCommand "hm-atomic-profile-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.jq devboxPkgs.coreutils devboxPkgs.gnugrep
        ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash users/dev/test-hm-atomic-profile.sh 2>&1 | tee "$TMPDIR/hap.txt"
        grep -q '^all hm-atomic-profile tests passed' "$TMPDIR/hap.txt" || {
          echo "GATE FAILURE: hm-atomic-profile suite did not reach its final banner." >&2
          exit 1
        }
        [ "$(grep -c '^PASS  ' "$TMPDIR/hap.txt")" = 21 ] || {
          echo "GATE FAILURE: expected 21 'PASS' lines, got" \
               "$(grep -c '^PASS  ' "$TMPDIR/hap.txt")." >&2
          exit 1
        }
        touch $out
      '';

      venv-sweep-tests = devboxPkgs.runCommand "venv-sweep-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.git devboxPkgs.python3
          devboxPkgs.coreutils devboxPkgs.gnugrep devboxPkgs.findutils
          devboxPkgs.procps
        ];
        VENV_SWEEP_SRC = self.homeConfigurations.dev.config.home.file.".local/bin/venv-sweep".source;
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
        export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
        bash users/dev/test-venv-sweep.sh 2>&1 | tee "$TMPDIR/vs.txt"
        grep -q '^all venv-sweep tests passed' "$TMPDIR/vs.txt" || {
          echo "GATE FAILURE: venv-sweep suite did not reach its final banner." >&2
          exit 1
        }
        [ "$(grep -c '^PASS  ' "$TMPDIR/vs.txt")" = 133 ] || {
          echo "GATE FAILURE: expected 133 'PASS' lines, got" \
               "$(grep -c '^PASS  ' "$TMPDIR/vs.txt")." >&2
          exit 1
        }
        touch $out
      '';

      em-scratch-db-gc-tests = devboxPkgs.runCommand "em-scratch-db-gc-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.python3 devboxPkgs.postgresql_16
          devboxPkgs.coreutils devboxPkgs.gnugrep devboxPkgs.findutils
          devboxPkgs.gnused
        ];
        EM_SCRATCH_DB_GC_SRC = self.homeConfigurations.dev.config.home.file.".local/bin/em-scratch-db-gc".source;
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash users/dev/test-em-scratch-db-gc.sh 2>&1 | tee "$TMPDIR/gc.txt"
        grep -q '^all em-scratch-db-gc tests passed' "$TMPDIR/gc.txt" || {
          echo "GATE FAILURE: em-scratch-db-gc suite did not reach its final banner." >&2
          exit 1
        }
        [ "$(grep -c '^PASS  ' "$TMPDIR/gc.txt")" = 171 ] || {
          echo "GATE FAILURE: expected 171 'PASS' lines, got" \
               "$(grep -c '^PASS  ' "$TMPDIR/gc.txt")." >&2
          exit 1
        }
        touch $out
      '';

      opencode-llm-audit-tests = devboxPkgs.runCommand "opencode-llm-audit-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.git devboxPkgs.python3
          devboxPkgs.coreutils devboxPkgs.gnugrep
        ];
        OPENCODE_LLM_AUDIT_SRC = self.homeConfigurations.cloudbox.config.home.file.".local/bin/opencode-llm-audit".source;
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        mkdir -p /tmp/opencode
        bash users/dev/test-opencode-llm-audit.sh 2>&1 | tee "$TMPDIR/la.txt"
        grep -q '^ALL PASS' "$TMPDIR/la.txt" || {
          echo "GATE FAILURE: llm-audit suite did not reach ALL PASS." >&2
          exit 1
        }
        [ "$(grep -c '^ok: ' "$TMPDIR/la.txt")" = 30 ] || {
          echo "GATE FAILURE: expected 30 'ok:' lines, got" \
               "$(grep -c '^ok: ' "$TMPDIR/la.txt")." >&2
          exit 1
        }
        touch $out
      '';

      # Guards the sweep in "write string assertions so pipefail cannot invert
      # them": asserts `printf|echo "$VAR" | grep ...` and `grep ... <<<"$VAR"`
      # agree for every (flags, pattern) the three UNWIRED suites use. Those
      # three carry unwired-test(workstation-oo4q) exemptions, so nothing else
      # in this gate executes their assertions -- this is the only thing that
      # would notice if the rewrite changed their meaning.
      pipefail-herestring-equivalence = devboxPkgs.runCommand "pipefail-herestring-equivalence" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnugrep devboxPkgs.coreutils ];
      } ''
        cd ${self}
        bash users/dev/test-pipefail-herestring-equivalence.sh 2>&1 | tee "$TMPDIR/eq.txt"
        grep -q '^EQUIVALENT' "$TMPDIR/eq.txt" || {
          echo "GATE FAILURE: here-string/pipeline equivalence suite did not report EQUIVALENT." >&2
          exit 1
        }
        touch $out
      '';

      reset-workspace-shada-report-tests = devboxPkgs.runCommand "reset-workspace-shada-report-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.gawk devboxPkgs.gnused
          devboxPkgs.coreutils devboxPkgs.gnugrep
        ];
        RESET_WORKSPACE_BIN = "${(localPkgsFor devboxSystem).reset-workspace}/bin/reset-workspace";
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash pkgs/reset-workspace/test-shada-report.sh 2>&1 | tee "$TMPDIR/sr.txt"
        grep -q '^ALL PASS' "$TMPDIR/sr.txt" || {
          echo "GATE FAILURE: shada-report suite did not reach ALL PASS." >&2
          exit 1
        }
        [ "$(grep -c '^ok: ' "$TMPDIR/sr.txt")" = 13 ] || {
          echo "GATE FAILURE: expected 13 'ok:' lines, got" \
               "$(grep -c '^ok: ' "$TMPDIR/sr.txt")." >&2
          exit 1
        }
        touch $out
      '';

      # workstation-dg6: reset-workspace tells sessions whose turn its serve
      # restarts cut. Two suites: the python tool (hermetic: temp sqlite, fake
      # honk, fake pigeon, no sockets) and the reset's shell wiring, driven
      # against the BUILT script with fakes (proves every failure is non-fatal
      # and pins the call-site order).
      turn-cut-notice = devboxPkgs.runCommand "turn-cut-notice-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
      } ''
        python3 ${self}/pkgs/turn-cut-notice/test_turn_cut_notice.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^OK' "$TMPDIR/out.txt" || { echo "GATE FAILURE: suite not OK." >&2; exit 1; }
        grep -qE '^Ran ([3-9][0-9]|[0-9]{3,}) tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: fewer than 30 tests ran; the suite was gutted." >&2
          exit 1
        }
        touch $out
      '';

      # eng-agent-platform-q61r: a good detached reset must exit 0 and a failed
      # one non-zero. The user-scope cases skip in the sandbox (no user manager)
      # and run when the suite is run by hand on a host.
      reset-workspace-sentinel-pid-tests = devboxPkgs.runCommand "reset-workspace-sentinel-pid-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.gawk devboxPkgs.coreutils
          devboxPkgs.gnugrep devboxPkgs.util-linux
        ];
        RESET_WORKSPACE_BIN = "${(localPkgsFor devboxSystem).reset-workspace}/bin/reset-workspace";
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash pkgs/reset-workspace/test-sentinel-pid.sh 2>&1 | tee "$TMPDIR/sp.txt"
        grep -q '^all reset-workspace sentinel-pid tests passed' "$TMPDIR/sp.txt" || {
          echo "GATE FAILURE: sentinel-pid suite did not pass." >&2
          exit 1
        }
        [ "$(grep -c '^ok: ' "$TMPDIR/sp.txt")" -ge 12 ] || {
          echo "GATE FAILURE: expected at least 12 'ok:' lines." >&2
          exit 1
        }
        touch $out
      '';

      reset-workspace-turn-cut-tests = devboxPkgs.runCommand "reset-workspace-turn-cut-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.gawk devboxPkgs.gnused
          devboxPkgs.coreutils devboxPkgs.gnugrep
        ];
        RESET_WORKSPACE_BIN = "${(localPkgsFor devboxSystem).reset-workspace}/bin/reset-workspace";
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash pkgs/reset-workspace/test-turn-cut.sh 2>&1 | tee "$TMPDIR/tc.txt"
        grep -q '^all reset-workspace turn-cut tests passed' "$TMPDIR/tc.txt" || {
          echo "GATE FAILURE: turn-cut wiring suite did not pass." >&2
          exit 1
        }
        [ "$(grep -c '^ok: ' "$TMPDIR/tc.txt")" -ge 13 ] || {
          echo "GATE FAILURE: expected at least 13 'ok:' lines." >&2
          exit 1
        }
        touch $out
      '';

      # hosts/devbox/test-phantom-busy-sweeper.sh drives the SHIPPED ExecStart
      # artifact of the devbox sweeper against scratch WAL databases. It used to
      # build its own subject with `nix eval` + `nix-store -r`, which a build
      # sandbox cannot do; SWEEPER_OVERRIDE hands it the same store path the
      # systemd user unit runs, so the check's dependency graph does the building.
      #
      # WHY THIS RUNS AT ALL OFF-DEVBOX: the sandbox has no systemctl, so the
      # suite's discovery block finds no serves and CUTOFF collapses to now. The
      # file is written for that path (see its header) and every assertion holds
      # under it. Note this bakes in a property of the DEVBOX discovery block --
      # that it fails OPEN when systemctl is missing. Its cloudbox sibling fails
      # CLOSED and would exit 1 here. If the two discovery blocks are ever
      # converged (workstation-yvxh.10), this check needs a systemctl shim or a
      # discovery seam, or it will go permanently red for a non-obvious reason.
      devbox-phantom-busy-sweeper-tests = devboxPkgs.runCommand "devbox-phantom-busy-sweeper-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.sqlite devboxPkgs.coreutils
          devboxPkgs.gnugrep devboxPkgs.gawk devboxPkgs.procps
        ];
        SWEEPER_OVERRIDE = builtins.head
          self.homeConfigurations.dev.config.systemd.user.services.opencode-phantom-busy-sweeper.Service.ExecStart;
      } ''
        cd ${self}
        export HOME="$TMPDIR"

        # The devbox and cloudbox sweepers are different derivations with the SAME
        # derivation name, so a cross-wired path is invisible in a build log.
        # `systemctl --user` is the devbox discovery block and appears nowhere in
        # the cloudbox artifact. This gate is fail-fast ergonomics rather than a
        # safety barrier -- a cross-wired cloudbox artifact would already fail ~40
        # assertions -- but it turns a confusing red into a named one.
        grep -q 'systemctl --user' "$SWEEPER_OVERRIDE" || {
          echo "GATE FAILURE: SWEEPER_OVERRIDE is not the devbox sweeper" >&2
          echo "  (no 'systemctl --user' discovery block in $SWEEPER_OVERRIDE)" >&2
          exit 1
        }

        # The suite's own safety note: SWEEPER_OVERRIDE escapes its HOME-pinning
        # guarantee, so the artifact MUST honour the OPENCODE_SWEEPER_DB seam.
        # Unlike the gate above this asserts the safety property itself, and so
        # also covers a future pre-seam artifact or wrapper.
        grep -q 'OPENCODE_SWEEPER_DB' "$SWEEPER_OVERRIDE" || {
          echo "GATE FAILURE: artifact does not honour the OPENCODE_SWEEPER_DB seam" >&2
          exit 1
        }

        bash hosts/devbox/test-phantom-busy-sweeper.sh 2>&1 | tee "$TMPDIR/sweeper.txt"

        # Both gates below pin the same number, deliberately: the banner proves the
        # suite adjudicated and reached its end, the count proves it adjudicated
        # THIS MANY things. T10 emits one assertion per command in a 7-element
        # loop, so editing that list moves the count -- which is exactly when a
        # human should re-read this.
        grep -q '^==== 47 passed, 0 failed ====$' "$TMPDIR/sweeper.txt" || {
          echo "GATE FAILURE: sweeper suite did not reach its 47-passed banner." >&2
          exit 1
        }
        [ "$(grep -c '^  PASS: ' "$TMPDIR/sweeper.txt")" = 47 ] || {
          echo "GATE FAILURE: expected 47 '  PASS: ' lines, got" \
               "$(grep -c '^  PASS: ' "$TMPDIR/sweeper.txt")." >&2
          exit 1
        }
        touch $out
      '';

      worktree-guard-hook-tests = devboxPkgs.runCommand "worktree-guard-hook-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.git devboxPkgs.coreutils devboxPkgs.gnugrep
        ];
        WORKTREE_GUARD_HOOK_DIR = "${(localPkgsFor devboxSystem).worktree-guard-hook}";
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash assets/git-hooks/test-pre-commit.sh 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^=== All tests PASSED ===' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: hook suite did not reach its final PASSED line." >&2
          exit 1
        }
        # This suite was, until PR #350, incapable of failing: it assigned fail=1
        # inside ( ... ) subshells, so every failure was discarded and it always
        # exited 0. Assert the case COUNT as well as the banner, so a suite that
        # silently stops adjudicating cannot present as green again.
        [ "$(grep -c '^ok: ' "$TMPDIR/out.txt")" = 40 ] || {
          echo "GATE FAILURE: expected 40 'ok:' lines, got" \
               "$(grep -c '^ok: ' "$TMPDIR/out.txt")." >&2
          exit 1
        }
        touch $out
      '';

      # oc-cost: 140 tests over the cost model, sqlite in-memory, hermetic.
      #
      # Read the gate below before changing the invocation. This file had NO
      # `if __name__ == "__main__"` block, so `python3 test_oc_cost.py` imported
      # it, defined all 101 tests, ran NONE, printed nothing, and exited 0
      # (measured). Wiring it the obvious way would have added a check that
      # could never fail -- the oc-session-list `--help` checkPhase again, in
      # python. Its own header said to run it via `python3 -m unittest <file>`,
      # which the reachability guard cannot match (`-m` does not end in `.py`),
      # so the file was made directly runnable instead of teaching the guard a
      # new shape.
      oc-cost-tests = devboxPkgs.runCommand "oc-cost-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        # unittest writes its summary to STDERR, so 2>&1 is load-bearing here.
        python3 pkgs/oc-cost/test_oc_cost.py 2>&1 | tee "$TMPDIR/out.txt"

        # The count is PINNED, following checks.oc-auto-attach. "OK" alone is
        # also what a suite that silently stopped collecting tests prints.
        grep -q '^Ran 144 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 144 tests'. If you added or removed" >&2
          echo "tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: oc-cost suite did not report OK." >&2
          exit 1
        }
        touch $out
      '';

      # The rewrite that keeps the cfp auto-bump from giving the darwin sources
      # entry the LINUX asset id and hash. Gated here because the failure it
      # prevents is invisible to every other check: the crossed hash MATCHES
      # (it is the linux file's), CI only ever realises the aarch64-linux
      # entry, and the first symptom is an exec-format respawn loop on a Mac.
      # The suite's real-default.nix fixture is also what catches a reformat of
      # that file breaking the block anchor, so it must run somewhere.
      # The goose pin auto-bump (.github/workflows/update-goose.yml). Gated because a
      # rewrite that hands an entry another asset's hash, or moves a held entry, verifies
      # nowhere else before a host fetches it. The real pkgs/goose/default.nix is one of
      # the fixtures, so a reformat that breaks the rewrite fails here first.
      update-goose-pin-tests = devboxPkgs.runCommand "update-goose-pin-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        python3 .github/scripts/test_update_goose_pin.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^Ran 8 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 8 tests'; update the count with the suite." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || { echo "GATE FAILURE: suite not OK." >&2; exit 1; }
        touch $out
      '';

      # Scheduled update-workflow failure alerting (.github/scripts/report-workflow-failure.py).
      report-workflow-failure-tests = devboxPkgs.runCommand "report-workflow-failure-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        python3 .github/scripts/test_report_workflow_failure.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^Ran 8 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 8 tests'; update the count with the suite." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || { echo "GATE FAILURE: suite not OK." >&2; exit 1; }
        touch $out
      '';

      update-cfp-sources-tests = devboxPkgs.runCommand "update-cfp-sources-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        # unittest writes its summary to STDERR, so 2>&1 is load-bearing here.
        python3 .github/scripts/test_update_cfp_sources.py 2>&1 | tee "$TMPDIR/out.txt"

        # The count is PINNED, following checks.oc-cost-tests. "OK" alone is
        # also what a suite that silently stopped collecting tests prints.
        grep -q '^Ran 7 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 7 tests'. If you added or removed" >&2
          echo "tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: update-cfp-sources suite did not report OK." >&2
          exit 1
        }
        touch $out
      '';

      # Weekly NixOS release-channel EOL checker (.github/scripts/check-channel-eol.py).
      check-channel-eol-tests = devboxPkgs.runCommand "check-channel-eol-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        python3 .github/scripts/test_check_channel_eol.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^Ran 9 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 9 tests'; update the count with the suite." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || { echo "GATE FAILURE: suite not OK." >&2; exit 1; }
        touch $out
      '';

      # session-owns: the ONE definition of "a live agent session owns this
      # directory" (opencode rows, goose rows, path claims) that every cleanup
      # guard shares (bd workstation-6w7i.19). Hermetic stdlib unittest over
      # temp sqlite fixtures and a temp claims dir. Count pinned, as below.
      session-owns-tests = devboxPkgs.runCommand "session-owns-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        # unittest writes its summary to STDERR, so 2>&1 is load-bearing here.
        python3 pkgs/session-owns/test_session_owns.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^Ran 35 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 35 tests'. If you added or removed" >&2
          echo "tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || exit 1
        touch $out
      '';

      # oc-revive's suite: hermetic -- stdlib unittest over a temp sqlite fixture
      # built with the real `session`/`message`/`part` column set, throwaway git
      # repos under $TMPDIR, and a fake front door on http.server in a thread.
      # It never touches the real opencode.db and makes no network calls.
      #
      # `git` is a genuine dependency, not a convenience: the path-selection and
      # branch-candidate rules are tested against real `git worktree list`
      # output and real commit graphs. HOME must be writable because git refuses
      # to run without one, and the fixtures set user.email/user.name LOCALLY
      # per throwaway repo (the one context where an inline identity is correct).
      oc-revive-tests = devboxPkgs.runCommand "oc-revive-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.git devboxPkgs.gnugrep ];
        OC_REVIVE_BIN = "${(localPkgsFor devboxSystem).oc-revive}/bin/oc-revive";
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        # unittest writes its summary to STDERR, so 2>&1 is load-bearing here.
        python3 pkgs/oc-revive/test_oc_revive.py 2>&1 | tee "$TMPDIR/out.txt"

        # The count is PINNED, following checks.oc-tags-tests. "OK" alone is
        # also what a suite that silently stopped collecting tests prints.
        grep -q '^Ran 146 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 146 tests'. If you added or removed" >&2
          echo "tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: oc-revive suite did not report OK." >&2
          exit 1
        }

        # Verify installed entrypoint runs under a deliberately minimal PATH
        # (proving makeWrapperArgs prefixes PATH with git and python).
        PATH=/dev/null "$OC_REVIVE_BIN" --help > "$TMPDIR/help.txt" 2>&1 || {
          echo "GATE FAILURE: installed oc-revive --help failed with minimal PATH" >&2
          cat "$TMPDIR/help.txt" >&2
          exit 1
        }
        grep -q "usage: oc-revive" "$TMPDIR/help.txt" || {
          echo "GATE FAILURE: oc-revive --help output missing usage line" >&2
          exit 1
        }

        # Build throwaway git repo and fixture DB so plan invokes git under minimal PATH
        git init "$TMPDIR/repo"
        git -C "$TMPDIR/repo" config user.email "test@example.com"
        git -C "$TMPDIR/repo" config user.name "Test"
        git -C "$TMPDIR/repo" commit --allow-empty -m "initial"

        python3 -c "import sqlite3, os; conn = sqlite3.connect('$TMPDIR/fixture.db'); conn.execute('CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, slug TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER, agent TEXT, model TEXT)'); conn.execute('CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT)'); conn.execute('CREATE TABLE part (id TEXT PRIMARY KEY, session_id TEXT, message_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT)'); conn.execute('INSERT INTO session (id, project_id, directory, time_created, time_updated) VALUES (?, ?, ?, ?, ?)', ('ses_throwaway', 'proj1', os.environ['TMPDIR'] + '/repo/.worktrees/x', 1000, 1000)); conn.commit()"
        PATH=/dev/null "$OC_REVIVE_BIN" plan ses_throwaway --db "$TMPDIR/fixture.db" > "$TMPDIR/plan.json" 2>&1 || {
          echo "GATE FAILURE: installed oc-revive plan failed with minimal PATH" >&2
          cat "$TMPDIR/plan.json" >&2
          exit 1
        }
        grep -q '"revivable": false' "$TMPDIR/plan.json" || {
          echo "GATE FAILURE: expected '\"revivable\": false' in plan output, got:" >&2
          cat "$TMPDIR/plan.json" >&2
          exit 1
        }
        grep -q 'no_candidates' "$TMPDIR/plan.json" || {
          echo "GATE FAILURE: expected 'no_candidates' in plan output (proving git was invoked), got:" >&2
          cat "$TMPDIR/plan.json" >&2
          exit 1
        }

        touch $out
      '';

      # goose-poll-guard (Phase 1 log-only PreToolUse hook): hermetic unit
      # tests for classifier rules, exemptions, env gate, fail-open, and modes.
      # Count PINNED like checks.worker-scorecard-tests.
      goose-poll-guard-tests = devboxPkgs.runCommand "goose-poll-guard-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        python3 pkgs/goose-poll-guard/test_poll_guard.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^Ran 37 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 37 tests'. If you added or removed" >&2
          echo "tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: goose-poll-guard suite did not report OK." >&2
          exit 1
        }
        touch $out
      '';

      # worker-scorecard (bead workstation-6w7i.4): hermetic sqlite fixtures,
      # fake session-tags/psql/GitHub. Count PINNED like checks.oc-cost-tests.
      worker-scorecard-tests = devboxPkgs.runCommand "worker-scorecard-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        # unittest writes its summary to STDERR, so 2>&1 is load-bearing here.
        python3 pkgs/worker-scorecard/test_worker_scorecard.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^Ran 54 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 54 tests'. If you added or removed" >&2
          echo "tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: worker-scorecard suite did not report OK." >&2
          exit 1
        }
        touch $out
      '';

      # goose-upgrade-probe (bead workstation-6w7i.27.1): the pure parts whose failure would
      # be a false green (skip counting, result aggregation, isolation guards). Count PINNED.
      goose-upgrade-probe-tests = devboxPkgs.runCommand "goose-upgrade-probe-tests" {
        nativeBuildInputs = [ (devboxPkgs.python3.withPackages (ps: [ ps.pyyaml ps.websockets ])) ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        python3 pkgs/goose-upgrade-probe/test_goose_upgrade_probe.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^Ran 41 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 41 tests'. If you added or removed" >&2
          echo "tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: goose-upgrade-probe suite did not report OK." >&2
          exit 1
        }
        touch $out
      '';

      oc-tags-tests = devboxPkgs.runCommand "oc-tags-tests" {
        nativeBuildInputs = [
          # zoneinfo has no tzdata inside the sandbox; ET bucketing needs it.
          (devboxPkgs.python3.withPackages (ps: [ ps.tzdata ]))
        ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        # unittest writes its summary to STDERR, so 2>&1 is load-bearing here.
        python3 pkgs/oc-tags/test_oc_tags.py 2>&1 | tee "$TMPDIR/out.txt"

        # The count is PINNED, following checks.oc-cost-tests. "OK" alone is
        # also what a suite that silently stopped collecting tests prints.
        grep -q '^Ran 240 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 240 tests'. If you added or removed" >&2
          echo "tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: oc-tags suite did not report OK." >&2
          exit 1
        }
        touch $out
      '';

      llm-ledger-tests = devboxPkgs.runCommand "llm-ledger-tests" {
        nativeBuildInputs = [
          # zoneinfo has no tzdata inside the sandbox; ET bucketing needs it.
          (devboxPkgs.python3.withPackages (ps: [ ps.tzdata ]))
        ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        # unittest writes its summary to STDERR, so 2>&1 is load-bearing here.
        python3 pkgs/llm-ledger/test_llm_ledger.py 2>&1 | tee "$TMPDIR/out.txt"

        # The count is PINNED, following checks.oc-cost-tests. "OK" alone is
        # also what a suite that silently stopped collecting tests prints.
        grep -q '^Ran 123 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 123 tests'. If you added or removed" >&2
          echo "tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: llm-ledger suite did not report OK." >&2
          exit 1
        }

        python3 pkgs/llm-ledger/test_quota_watch.py 2>&1 | tee "$TMPDIR/qw.txt"
        grep -q '^Ran 104 tests' "$TMPDIR/qw.txt" || {
          echo "GATE FAILURE: expected 'Ran 104 tests' from test_quota_watch.py. If you" >&2
          echo "added or removed tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/qw.txt" || {
          echo "GATE FAILURE: quota-watch suite did not report OK." >&2
          exit 1
        }

        # aigateway Gemini ingest + GCP-commitment feed (bead ul4.28.4).
        python3 pkgs/llm-ledger/test_gateway_gemini.py 2>&1 | tee "$TMPDIR/gw.txt"
        grep -q '^Ran 23 tests' "$TMPDIR/gw.txt" || {
          echo "GATE FAILURE: expected 'Ran 23 tests' from test_gateway_gemini.py. If you" >&2
          echo "added or removed tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/gw.txt" || {
          echo "GATE FAILURE: gateway-gemini suite did not report OK." >&2
          exit 1
        }

        # tool-call & polling-loop telemetry ingest (bead eng-agent-platform-689y.1).
        python3 pkgs/llm-ledger/test_tool_telemetry.py 2>&1 | tee "$TMPDIR/tt.txt"
        grep -q '^Ran 10 tests' "$TMPDIR/tt.txt" || {
          echo "GATE FAILURE: expected 'Ran 10 tests' from test_tool_telemetry.py. If you" >&2
          echo "added or removed tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/tt.txt" || {
          echo "GATE FAILURE: tool-telemetry suite did not report OK." >&2
          exit 1
        }
        touch $out
      '';

      quota-telemetry-export-tests = devboxPkgs.runCommand "quota-telemetry-export-tests" {
        nativeBuildInputs = [
          (devboxPkgs.python3.withPackages (ps: [ ps.tzdata ]))
          devboxPkgs.git
          devboxPkgs.gnugrep
        ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        python3 assets/scripts/test_quota_telemetry_export.py 2>&1 | tee "$TMPDIR/qte.txt"
        grep -q '^Ran 11 tests' "$TMPDIR/qte.txt" || {
          echo "GATE FAILURE: expected 'Ran 11 tests' from test_quota_telemetry_export.py. If you" >&2
          echo "added or removed tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/qte.txt" || {
          echo "GATE FAILURE: quota-telemetry-export suite did not report OK." >&2
          exit 1
        }
        touch $out
      '';

      ro-shell-tests = let ro = (localPkgsFor devboxSystem).ro-shell; in
        devboxPkgs.runCommand "ro-shell-tests" {
          nativeBuildInputs = [ (devboxPkgs.python3.withPackages (ps: [ ps.mcp ])) devboxPkgs.git devboxPkgs.gnugrep ];
          RO_SHELL_BIN = "${ro}/bin/ro-shell";
          RO_SHELL_SHIM_DIR = "${ro}/libexec/ro-shell/bin";
          RO_SHELL_REAL_GIT = "${devboxPkgs.git}/bin/git";
        } ''
          export HOME=$TMPDIR
          cd ${self}
          python3 pkgs/ro-shell/test_ro_shell.py 2>&1 | tee "$TMPDIR/ro.txt"
          grep -q '^OK' "$TMPDIR/ro.txt" || { echo "GATE FAILURE: ro-shell suite did not pass." >&2; exit 1; }
          grep -q '^Ran 36 tests' "$TMPDIR/ro.txt" || { echo "GATE FAILURE: expected 36 tests." >&2; exit 1; }
          grep -q 'skipped' "$TMPDIR/ro.txt" && { echo "GATE FAILURE: a test was skipped." >&2; exit 1; }
          touch $out
        '';

      # em-history-shell server (pkgs/em-history-shell/server.py): validation, the
      # bwrap argv, root rules, framing, SO_PEERCRED over a socketpair, and the
      # protocol with a FAKE bwrap. The real sandbox is EM's escape suite, run
      # black-box against the deployed server, not here.
      # The count is PINNED, following checks.ro-shell-tests: update it with the tests.
      em-history-shell-unit = devboxPkgs.runCommand "em-history-shell-unit" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
      } ''
        export HOME=$TMPDIR
        cd ${self}
        # PYTHONWARNINGS, not `python3 -W ...`: test-unwired-tests.sh only sees a runner
        # directly followed by the path.
        PYTHONWARNINGS=error::ResourceWarning python3 pkgs/em-history-shell/test_server.py 2>&1 | tee "$TMPDIR/hs.txt"
        grep -q '^OK$' "$TMPDIR/hs.txt" || { echo "GATE FAILURE: em-history-shell suite did not pass." >&2; exit 1; }
        grep -q '^Ran 154 tests' "$TMPDIR/hs.txt" || {
          echo "GATE FAILURE: expected 'Ran 154 tests'. If you added or removed tests" >&2
          echo "deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q 'skipped' "$TMPDIR/hs.txt" && { echo "GATE FAILURE: a test was skipped." >&2; exit 1; }
        touch $out
      '';

      goose-roles-tests = devboxPkgs.runCommand "goose-roles-tests" {
        nativeBuildInputs = [ (devboxPkgs.python3.withPackages (ps: [ ps.pyyaml ])) devboxPkgs.gnugrep ];
        GOOSE_ROLES_AGENTS_DIR = "${self}/assets/opencode/agents";
        ROLES_OUT = (localPkgsFor devboxSystem).goose-roles;   # forces the build + validate
        # The trees home-manager deploys per host (provider differs; users/dev/goose-roles.nix).
        DEPLOYED_ROLES_DEVBOX = self.homeConfigurations.dev.config.home.file.".config/goose/subagent-roles".source;
        DEPLOYED_ROLES_CLOUDBOX = self.homeConfigurations.cloudbox.config.home.file.".config/goose/subagent-roles".source;
      } ''
        cd ${self}
        python3 pkgs/goose-roles/test_gen_goose_roles.py 2>&1 | tee "$TMPDIR/gr.txt"
        grep -q '^OK' "$TMPDIR/gr.txt" || { echo "GATE FAILURE: goose-roles suite did not pass." >&2; exit 1; }
        grep -q '^Ran 19 tests' "$TMPDIR/gr.txt" || { echo "GATE FAILURE: expected 19 tests." >&2; exit 1; }
        grep -q 'skipped' "$TMPDIR/gr.txt" && { echo "GATE FAILURE: a test was skipped." >&2; exit 1; }
        touch $out
      '';

      goose-custom-provider-codex-lb-check = devboxPkgs.runCommand "goose-custom-provider-codex-lb-check" {
        nativeBuildInputs = [ (localPkgsFor devboxSystem).goose devboxPkgs.gnugrep devboxPkgs.coreutils devboxPkgs.cacert ];
        PROVIDER_JSON = self.homeConfigurations.cloudbox.config.home.file.".config/goose/custom_providers/codex_lb.json".source;
      } ''
        mkdir -p "$TMPDIR/root/config/custom_providers"
        cp "$PROVIDER_JSON" "$TMPDIR/root/config/custom_providers/codex_lb.json"
        export HOME="$TMPDIR"
        export GOOSE_PATH_ROOT="$TMPDIR/root"
        export GOOSE_DISABLE_KEYRING=true
        export SSL_CERT_FILE="${devboxPkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
        export NIX_SSL_CERT_FILE="${devboxPkgs.cacert}/etc/ssl/certs/ca-bundle.crt"

        set +e
        timeout 15 goose run --no-session --provider codex_lb --model gpt-6-astra --text hi >"$TMPDIR/out.txt" 2>&1
        rc=$?
        set -e

        cat "$TMPDIR/out.txt"

        if grep -q "Unknown provider" "$TMPDIR/out.txt"; then
          echo "GATE FAILURE: goose failed to load custom provider codex_lb (reported Unknown provider)." >&2
          exit 1
        fi
        if grep -q "Failed to parse" "$TMPDIR/out.txt" || grep -q "parse error" "$TMPDIR/out.txt"; then
          echo "GATE FAILURE: goose failed to parse codex_lb.json." >&2
          exit 1
        fi
        if ! grep -q "127.0.0.1:2455" "$TMPDIR/out.txt"; then
          echo "GATE FAILURE: expected error mentioning 127.0.0.1:2455, proving custom provider loaded and routed to codex-lb." >&2
          exit 1
        fi
        touch $out
      '';

      # opencode-serve-auth.sh: the serve pool's password/curl-args resolver.
      # `source`s the real production file (pkgs/opencode-serve-auth-sh's
      # default.nix is writeText of that same file), so this is production, not
      # a mirror. Deliberately bash-builtins-only, hence the bare input list.
      opencode-serve-auth-sh-tests = devboxPkgs.runCommand "opencode-serve-auth-sh-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnused devboxPkgs.coreutils ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash pkgs/opencode-serve-auth-sh/test.sh 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^all opencode-serve-auth-sh tests passed' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: serve-auth suite did not reach its final pass line." >&2
          exit 1
        }
        touch $out
      '';

      # agent-secret-env.sh: goose-serve's tool-credential exporter. Sources the
      # production file and asserts its table equals shell-env.ts's `simple`
      # table, so the two agents' shells cannot drift apart silently.
      agent-secret-env-sh-tests = devboxPkgs.runCommand "agent-secret-env-sh-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnused devboxPkgs.gnugrep devboxPkgs.coreutils devboxPkgs.diffutils ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash pkgs/agent-secret-env-sh/test.sh 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^all agent-secret-env-sh tests passed' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: agent-secret-env suite did not reach its final pass line." >&2
          exit 1
        }
        touch $out
      '';

      # git-work: the `work` worktree helper, sourced from its BUILT script.
      #
      # Two things had to change before this could be a check, neither of them
      # in the "grep the PASS line" shape the bead predicted. It ran `nix build
      # .#git-work` itself, which cannot happen inside a build sandbox (and
      # left a `result` symlink in the repo root); it now accepts WORK_BIN,
      # which this check supplies. And it inherited the invoking user's git
      # config: `git init --bare` + `git push origin main` passes only where
      # init.defaultBranch is already `main`, and in the sandbox it is
      # `master` (measured), so the suite now pins its own config file.
      git-work-tests = devboxPkgs.runCommand "git-work-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.git devboxPkgs.coreutils
          devboxPkgs.gnugrep devboxPkgs.gnused devboxPkgs.sqlite
        ];
        # The built script under test. Also proves the derivation still exposes
        # bin/work, which the suite would otherwise discover only at runtime.
        WORK_BIN = "${(localPkgsFor devboxSystem).git-work}/bin/work";
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash pkgs/git-work/test.sh 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^ALL PASS' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: git-work suite did not reach its ALL PASS line." >&2
          exit 1
        }
        # Sourcing a writeShellApplication also prepends ITS runtimeInputs to
        # PATH, which would mask a tool this check forgot to declare. Assert the
        # suite reported the binary we handed it rather than one it built.
        grep -q "^Testing: $WORK_BIN\$" "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: suite did not test the WORK_BIN we supplied." >&2
          exit 1
        }
        touch $out
      '';

      # Repo-wide test reachability (bead workstation-oeyv).
      #
      # Five times a test file was added here and executed by nothing, each one
      # caught by a human reading code: an unrun writer (h0mp), a guard enforced
      # nowhere that sat red on main for weeks (frontdoor-opacity), a 71-assertion
      # suite with no doCheck (pscu), three TS harnesses totalling 238 tests
      # (dmat), and oc-session-list's 700-line suite sitting beside a checkPhase
      # that only ran `--help`. This makes the sixth fail CI instead.
      #
      # The meta-test runs in the SAME derivation on purpose. A guard that cannot
      # fail is precisely the defect being guarded against, and this repo has the
      # receipts: the opacity guard shipped inert. Splitting them into two checks
      # would let the meta-test be dropped while the guard kept reporting green.
      #
      # Deliberately run from $TMPDIR rather than `cd ${self}`. The guard resolves
      # the repo root from its own BASH_SOURCE, and pscu's suite passed for months
      # partly because nobody noticed it only worked from one directory.
      test-reachability = devboxPkgs.runCommand "test-reachability-guard" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.gnugrep devboxPkgs.gnused
          devboxPkgs.findutils devboxPkgs.gawk devboxPkgs.coreutils
        ];
      } ''
        cd "$TMPDIR"
        bash ${self}/users/dev/test-unwired-tests.sh 2>&1 | tee "$TMPDIR/guard.txt"
        bash ${self}/users/dev/test-unwired-tests-guard.sh 2>&1 | tee "$TMPDIR/meta.txt"

        # Assert the assertions RAN. Both scripts could exit 0 having adjudicated
        # nothing if find(1) or the seed broke; the store-prefix lesson is that a
        # check which merely runs a script proves nothing about what it proved.
        grep -q '^ALL PASS (test reachability)' "$TMPDIR/guard.txt" || {
          echo "GATE FAILURE: the reachability guard did not reach its ALL PASS line." >&2
          exit 1
        }
        grep -q '^ALL PASS (test-unwired-tests guard meta-test' "$TMPDIR/meta.txt" || {
          echo "GATE FAILURE: the guard's meta-test did not reach its ALL PASS line." >&2
          exit 1
        }
        touch $out
      '';

      # Serve registry PID fence wrapper invariant (bead workstation-4b1q).
      #
      # The fence is only sound while each serve wrapper `exec`s the serve: exec
      # makes the serve REPLACE the wrapper shell, so its pid IS the $$ that the
      # wrapper exported as OPENCODE_SERVE_EXPECTED_PID. Lose the exec and the
      # serve is a child with a different pid, fails the fence, and crash-loops
      # the whole pool on exit 21 -- at the next deploy, unattended.
      #
      # Checked STATICALLY at build time on purpose. A runtime probe can only
      # notice after the bad wrapper is already deployed, which is the window this
      # is meant to close. Step 4 of the roadmap requires the exec property be
      # ASSERTED rather than left as a comment; this is that assertion.
      serve-pid-fence = devboxPkgs.runCommand "serve-pid-fence-guard" {
        nativeBuildInputs = [ devboxPkgs.bash ];
      } ''
        cd ${self}
        bash users/dev/test-serve-pid-fence.sh
        touch $out
      '';

      # bazel scope shim behaviour (bead workstation-mqp3, epic workstation-rdsq).
      #
      # The shim keeps bazel builds out of the opencode serve cgroup, where four
      # OOM kills of opencode-serve@4098 on 2026-08-03/04 took down every session
      # on that serve and produced 960 HTTP 502s at the door.
      #
      # BEHAVIOURAL, not a grep: it runs the real built shim against a stubbed
      # systemd-run and asserts on the argv the shim actually emits. That matters
      # because every interesting failure mode here is silent -- a shim that
      # forgets to export XDG_RUNTIME_DIR (which is UNSET under `opencode serve`)
      # still installs, still runs builds, and still charges every one of them to
      # the serve. There is no symptom until the next OOM kill.
      bazel-scope-shim = devboxPkgs.runCommand "bazel-scope-shim-guard" {
        # util-linux: the gate tests hold and probe slots with flock(1).
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.util-linux ];
        BAZEL_SCOPE_SHIM_BIN = "${(localPkgsFor devboxSystem).bazel-scope}/bin/bazel";
      } ''
        cd ${self}
        bash users/dev/test-bazel-scope-shim.sh
        touch $out
      '';

      # The shim's --slice= must name a slice unit that actually SHIPS.
      #
      # This is the one failure in the bazel work that no other check can see.
      # `systemd-run --slice=NAME` does not fail on an undeclared slice: it
      # silently creates a transient one with NO limits. So a rename on either
      # side leaves every build still scoped, still green, still passing
      # bazel-scope-shim above -- and silently unbounded in aggregate, with no
      # symptom until the host OOMs. home.cloudbox.nix binds both sides to one
      # `bazelSliceName`; this asserts that binding held all the way into the
      # built generation, which is the only place the two can be compared.
      bazel-slice-wiring = devboxPkgs.runCommand "bazel-slice-wiring-guard" {
        nativeBuildInputs = [ devboxPkgs.bash ];
        gen = self.homeConfigurations.cloudbox.activationPackage;
      } ''
        shim="$gen/home-path/bin/bazel"
        [ -e "$shim" ] || { echo "FAIL: no bazel on the generation's PATH"; exit 1; }

        slice=$(sed -n 's/^SLICE_NAME="\(.*\)"$/\1/p' "$(readlink -f "$shim")")
        [ -n "$slice" ] || { echo "FAIL: could not read SLICE_NAME from the shim"; exit 1; }

        unit="$gen/home-files/.config/systemd/user/$slice.slice"
        if [ ! -e "$unit" ]; then
          echo "FAIL: shim targets --slice=$slice but no $slice.slice unit ships."
          echo "      systemd would create it transiently with NO MemoryMax, so the"
          echo "      aggregate cap would silently not exist. See workstation-mqp3."
          exit 1
        fi

        grep -q '^MemoryMax=' "$unit" || {
          echo "FAIL: $slice.slice ships without a MemoryMax; the aggregate cap is the"
          echo "      entire reason the slice exists."
          exit 1
        }

        echo "ALL PASS (bazel slice wiring: shim --slice=$slice matches a capped $slice.slice)"
        touch $out
      '';

      # ---- bazel.slice disk isolation (bead workstation-o5s1.4) ------------
      #
      # Pins the three properties that were each established by measurement on
      # cloudbox, because each of them is individually easy to "helpfully" undo
      # and none of them fails visibly when undone.
      #
      # The IOWeight assertion is the important one and it is a NEGATIVE. That
      # knob is the obvious fix, it is what this bead originally proposed, and
      # it does nothing here: io.weight needs BFQ or blk-iocost, nvme0n1 runs
      # scheduler [none], and iocost is off. A 1:100 weight ratio moved nothing
      # in a controlled test, in either direction, with or without iocost.
      # Adding it back would look like an improvement, ship green, and change
      # no bytes -- exactly the failure mode the rest of this epic is about.
      bazel-slice-io = devboxPkgs.runCommand "bazel-slice-io-guard" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnugrep ];
        gen = self.homeConfigurations.cloudbox.activationPackage;
      } ''
        unit="$gen/home-files/.config/systemd/user/bazel.slice"
        [ -e "$unit" ] || { echo "FAIL: no bazel.slice in the cloudbox generation"; exit 1; }

        grep -q '^IOAccounting=' "$unit" || {
          echo "FAIL: bazel.slice ships without IOAccounting. This is not what makes"
          echo "      the limit work -- IOReadBandwidthMax alone enables the io"
          echo "      controller (verified: with IOAccounting=no, io.max still read"
          echo "      259:0 rbps=200000000). It is pinned because systemd's own"
          echo "      accounting and \`systemctl status\` are worth having on the one"
          echo "      cgroup we police."
          exit 1
        }

        grep -q '^IOReadBandwidthMax=' "$unit" || {
          echo "FAIL: bazel.slice ships without IOReadBandwidthMax; io.max is the only"
          echo "      disk knob measured to work on this host."
          exit 1
        }

        # NOTE: there is deliberately NO whole-disk-vs-partition assertion.
        # An earlier version of this guard had one, on the theory that naming a
        # partition yields a silently unenforced limit. That theory was wrong:
        # systemd resolves the device path to its whole disk before writing
        # io.max, and /dev/nvme0n1, /dev/nvme0n1p2 and /home/dev all produced
        # an identical `259:0 rbps=200000000` on this host. A guard defending
        # against an impossible failure is exactly the sort of confident,
        # plausible, useless artifact this epic exists to remove.

        grep -q '^X-SwitchMethod=keep-old' "$unit" || {
          echo "FAIL: bazel.slice ships without X-SwitchMethod=keep-old."
          echo "      Any change to this unit then makes sd-switch STOP the slice on"
          echo "      the next unattended pull-workstation, and stop propagates to"
          echo "      every run-*.scope in it via the implicit Requires= -- killing"
          echo "      in-flight builds and the resident server JVMs. Confirmed by"
          echo "      sd-switch --dry-run. Slices carry no process of their own, and"
          echo "      cgroup attributes are re-realized on daemon-reload, so keep-old"
          echo "      costs nothing and still applies the limit."
          exit 1
        }

        if grep -q '^IOWeight=' "$unit"; then
          echo "FAIL: bazel.slice sets IOWeight, which is INERT on this host."
          echo "      cgroup-v2 io.weight is implemented by BFQ or blk-iocost;"
          echo "      nvme0n1 runs scheduler [none] and iocost is disabled, so the"
          echo "      file exists, accepts writes, and changes nothing. Measured:"
          echo "      a 1:100 weight ratio moved 298/272 MB/s against 297/264 at"
          echo "      equal weights, and the skew did not follow the weights."
          echo "      Use IOReadBandwidthMax (blk-throttle), which is measured to work."
          exit 1
        fi

        echo "ALL PASS (bazel slice io: read cap set, keep-old switch, no inert IOWeight)"
        touch $out
      '';

      # Same guard as bazel-slice-wiring, for the oc-scoped-shell wrapper.
      #
      # Worth restating why this needs its own check rather than review: the
      # wrapper's SLICE_NAME is in the shell script and the slice unit is a Nix
      # attribute, so nothing in either language can see the other. A rename on
      # either side leaves every command still scoped, still green, still passing
      # the wrapper's own unit tests -- and silently unbounded in aggregate,
      # because systemd-run invents an uncapped transient slice rather than
      # failing. The symptom would be a host OOM, weeks later.
      agent-slice-wiring = devboxPkgs.runCommand "agent-slice-wiring-guard" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnugrep devboxPkgs.gnused ];
        gen = self.homeConfigurations.cloudbox.activationPackage;
      } ''
        managed="$gen/home-files/.config/opencode/opencode.managed.json"
        [ -e "$managed" ] || { echo "FAIL: opencode.managed.json does not ship in the cloudbox generation"; exit 1; }

        shell_bin=$(grep -oP '"shell":\s*"\K[^"]+' "$managed" || true)
        [ -n "$shell_bin" ] || { echo "FAIL: opencode.managed.json does not set shell for cloudbox"; exit 1; }

        slice=$(grep -oP 'SLICE_NAME="\K[^"]+' "$shell_bin" || grep -oP '--slice=\K[a-zA-Z0-9_-]+' "$shell_bin" | head -n1 || true)
        [ -n "$slice" ] || { echo "FAIL: could not read SLICE_NAME from $shell_bin"; exit 1; }

        unit="$gen/home-files/.config/systemd/user/$slice.slice"
        if [ ! -e "$unit" ]; then
          echo "FAIL: oc-scoped-shell targets --slice=$slice but no $slice.slice unit ships."
          echo "      systemd-run would create it transiently with NO MemoryMax, so the"
          echo "      aggregate cap would silently not exist. See workstation-yt0p."
          exit 1
        fi

        grep -q '^MemoryMax=' "$unit" || {
          echo "FAIL: $slice.slice ships without a MemoryMax; the aggregate cap is the"
          echo "      entire reason the slice exists."
          exit 1
        }

        echo "ALL PASS (agent slice wiring: wrapper --slice=$slice matches a capped $slice.slice)"
        touch $out
      '';

      # devbox serve OOM shape (2026-11-20 :4096 OOM). devbox has no per-command
      # scopes (that port is workstation-irga), so every bash-tool command lives in
      # its serve's cgroup. Two things must hold together or a tool command that
      # fills the serve's MemoryMax takes the serve, and every turn on it, down:
      #   1. OOMPolicy=continue on the serve unit. systemd's default `stop` ends
      #      the whole unit after ANY oom kill in it -- 3 of the 5 serve OOMs
      #      Nov 3-20 killed only a `nix` tool process and still stopped the serve.
      #   2. opencode's `shell` raises tool commands' oom_score_adj above the
      #      serve's own, so the kernel picks the tool, not the serve. Without it
      #      the victim is whichever process is biggest -- on Nov 20 the serve
      #      (2.06G) outranked a 1.99G `nix` by 70M.
      # Each half is a no-op without the other, and nothing else connects a
      # wrapper's floor (shell script) to a unit's OOMScoreAdjust (Nix attr).
      devbox-serve-oom-shape = devboxPkgs.runCommand "devbox-serve-oom-shape-guard" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnugrep ];
        gen = self.homeConfigurations.dev.activationPackage;
      } ''
        unit="$gen/home-files/.config/systemd/user/opencode-serve@.service"
        [ -e "$unit" ] || { echo "FAIL: opencode-serve@.service does not ship in the devbox generation"; exit 1; }

        grep -qx 'OOMPolicy=continue' "$unit" || {
          echo "FAIL: devbox opencode-serve@ lacks OOMPolicy=continue; an oom kill of any"
          echo "      tool command in the serve's cgroup would stop the whole serve."
          exit 1
        }

        serve_adj=$(grep -oP '^OOMScoreAdjust=\K-?[0-9]+' "$unit" || echo 0)

        managed="$gen/home-files/.config/opencode/opencode.managed.json"
        [ -e "$managed" ] || { echo "FAIL: opencode.managed.json does not ship in the devbox generation"; exit 1; }
        shell_bin=$(grep -oP '"shell":\s*"\K[^"]+' "$managed" || true)
        [ -n "$shell_bin" ] || { echo "FAIL: opencode.managed.json does not set shell for devbox"; exit 1; }
        [ -x "$shell_bin" ] || { echo "FAIL: devbox shell $shell_bin is not executable"; exit 1; }
        # opencode keys the bash tool's prompt text, its -l login flag and its
        # bashrc handling on the shell's BASENAME; anything but `bash` changes all
        # three (and busts the prompt cache).
        [ "$(basename "$shell_bin")" = bash ] || {
          echo "FAIL: devbox shell basename is $(basename "$shell_bin"), not bash"; exit 1;
        }

        floor=$(grep -hoP 'OOM_SCORE_ADJ_FLOOR="\K[0-9]+' "$(readlink -f "$shell_bin")" || true)
        [ -n "$floor" ] || { echo "FAIL: could not read OOM_SCORE_ADJ_FLOOR from $shell_bin"; exit 1; }
        [ "$floor" -gt "$serve_adj" ] || {
          echo "FAIL: devbox shell floor $floor is not above the serve's OOMScoreAdjust=$serve_adj;"
          echo "      the raise-only wrapper no-ops and the serve ties with its own tools."
          exit 1
        }

        echo "ALL PASS (devbox serve OOM shape: OOMPolicy=continue, tool floor $floor > serve adj $serve_adj)"
        touch $out
      '';

      # lgtm-review-slice-wiring: pins the workstation half of the contract
      # for lgtm's goose review slice on cloudbox.
      #
      # Note: the other half (the literal `--slice=lgtm-review.slice` in the
      # private lgtm repo's src/gooseReview.ts) cannot be checked from this
      # flake (private repo, not a flake input). What this asserts is that
      # the cloudbox generation actually ships lgtm-review.slice with MemoryMax
      # and X-SwitchMethod=keep-old, and without MemoryHigh (pinning MAX-only
      # to prevent a no-kill stall band).
      lgtm-review-slice-wiring = devboxPkgs.runCommand "lgtm-review-slice-wiring-guard" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnugrep ];
        gen = self.homeConfigurations.cloudbox.activationPackage;
      } ''
        unit="$gen/home-files/.config/systemd/user/lgtm-review.slice"
        if [ ! -e "$unit" ]; then
          echo "FAIL: no lgtm-review.slice in the cloudbox generation."
          echo "      systemd would create it transiently with NO MemoryMax, so the"
          echo "      aggregate cap would silently not exist."
          exit 1
        fi

        grep -q '^MemoryMax=' "$unit" || {
          echo "FAIL: lgtm-review.slice ships without MemoryMax; the aggregate cap is the"
          echo "      entire reason the slice exists."
          exit 1
        }

        grep -q '^X-SwitchMethod=keep-old' "$unit" || {
          echo "FAIL: lgtm-review.slice ships without X-SwitchMethod=keep-old."
          echo "      A future change to this unit would make sd-switch stop the slice,"
          echo "      propagating stop to in-flight review turns."
          exit 1
        }

        if grep -q '^MemoryHigh=' "$unit"; then
          echo "FAIL: lgtm-review.slice sets MemoryHigh, but review turns must be MAX-only."
          echo "      MemoryHigh creates a no-kill stall band under MemorySwapMax=0"
          echo "      that holds review slots without killing runaway commands."
          exit 1
        fi

        echo "ALL PASS (lgtm-review slice wiring: capped at MemoryMax, keep-old, no MemoryHigh stall band)"
        touch $out
      '';

      # GOOSE_SHELL for goose-serve on both hosts (workstation-pp9r.4).
      goose-tool-shell = devboxPkgs.runCommand "goose-tool-shell-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnused devboxPkgs.gnugrep ];
        SHELL_BIN = "${(localPkgsFor devboxSystem).goose-tool-shell}/bin/bash";
      } ''
        bash ${self}/pkgs/goose-tool-shell/test.sh
        touch $out
      '';

      # The SHIPPED GOOSE_SHELL of each host's goose-serve (workstation-6w7i.7):
      # the scoped build, run through the same suite, pinned to its slice.
      goose-tool-shell-scoped = let
        L = devboxPkgs.lib;
        shellOf = host: L.removePrefix "GOOSE_SHELL="
          (L.findFirst (e: L.hasPrefix "GOOSE_SHELL=" e)
            (throw "goose-serve on ${host} sets no GOOSE_SHELL")
            self.nixosConfigurations.${host}.config.systemd.services.goose-serve.serviceConfig.Environment);
        ga = import ./lib/goose-agent.nix;
      in devboxPkgs.runCommand "goose-tool-shell-scoped-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnused devboxPkgs.gnugrep ];
      } (L.concatMapStrings (host: ''
        echo "== ${host}"
        EXPECT_SLICE=${ga.sliceName} SHELL_BIN=${shellOf host} bash ${self}/pkgs/goose-tool-shell/test.sh
      '') [ "cloudbox" "devbox" ] + "touch $out\n");

      # Same guard as agent-slice-wiring, for goose (workstation-6w7i.7): the
      # slice each host's goose-serve GOOSE_SHELL targets must ship, capped, in
      # that host's home-manager generation. systemd-run invents an UNCAPPED
      # transient slice for an undeclared name, so a mismatch stays green.
      goose-agent-slice-wiring = let
        L = devboxPkgs.lib;
        shellOf = host: L.removePrefix "GOOSE_SHELL="
          (L.findFirst (e: L.hasPrefix "GOOSE_SHELL=" e) ""
            self.nixosConfigurations.${host}.config.systemd.services.goose-serve.serviceConfig.Environment);
        pairs = [
          { host = "cloudbox"; gen = self.homeConfigurations.cloudbox.activationPackage; }
          { host = "devbox"; gen = self.homeConfigurations.dev.activationPackage; }
        ];
      in devboxPkgs.runCommand "goose-agent-slice-wiring-guard" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnugrep devboxPkgs.coreutils ];
      } (L.concatMapStrings ({ host, gen }: ''
        shell_bin=$(readlink -f "${shellOf host}")
        [ -n "$shell_bin" ] || { echo "FAIL: ${host} goose-serve has no GOOSE_SHELL"; exit 1; }
        slice=$(grep -oP '^SLICE_NAME="\K[^"]*' "$shell_bin" || true)
        [ -n "$slice" ] || { echo "FAIL: ${host} GOOSE_SHELL is not scoped (SLICE_NAME empty)"; exit 1; }
        unit="${gen}/home-files/.config/systemd/user/$slice.slice"
        [ -e "$unit" ] || { echo "FAIL: ${host} GOOSE_SHELL targets --slice=$slice but no $slice.slice ships"; exit 1; }
        grep -q '^MemoryMax=' "$unit" || { echo "FAIL: ${host} $slice.slice has no MemoryMax"; exit 1; }
        grep -q '^MemoryHigh=' "$unit" && { echo "FAIL: ${host} $slice.slice sets MemoryHigh (stall band)"; exit 1; }
        grep -q 'ExecStopPost=.*goose-serve-stop-tools' \
          ${self.nixosConfigurations.${host}.config.systemd.units."goose-serve.service".unit}/goose-serve.service \
          || { echo "FAIL: ${host} goose-serve does not stop $slice.slice on stop"; exit 1; }
        echo "ok ${host}: GOOSE_SHELL --slice=$slice matches a capped $slice.slice"
      '') pairs + "touch $out\n");

      # beads-sync: periodic bd sync + drift alert (eng-agent-platform-sdl.94).
      # Count pinned, following checks.goose-link.
      beads-sync = devboxPkgs.runCommand "beads-sync-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep devboxPkgs.jq devboxPkgs.findutils ];
      } ''
        bash ${self}/pkgs/beads-sync/test.sh | tee "$TMPDIR/out.txt"
        grep -q '^beads-sync: 25 passed, 0 failed$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 25 beads-sync assertions." >&2; exit 1; }
        touch $out
      '';

      # goose-serve + honkd wedge canary (workstation-6w7i.7).
      goose-canary = devboxPkgs.runCommand "goose-canary-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.util-linux ];
      } ''
        cd ${self}
        python3 pkgs/goose-canary/test_goose_canary.py 2>&1 | tee "$TMPDIR/gc.txt"
        grep -q '^Ran 13 tests' "$TMPDIR/gc.txt" && grep -q '^OK$' "$TMPDIR/gc.txt" || {
          echo "GATE FAILURE: goose-canary suite did not run 13 tests OK." >&2; exit 1; }
        touch $out
      '';

      # The approved-binary link's flip/rollback tool (workstation-6w7i.27.2, L6).
      goose-link = devboxPkgs.runCommand "goose-link-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep devboxPkgs.findutils ];
        GOOSE_LINK_BIN = "${(localPkgsFor devboxSystem).goose-link}/bin/goose-link";
      } ''
        bash ${self}/pkgs/goose-link/test.sh | tee "$TMPDIR/out.txt"
        grep -q '^goose-link: 50 passed, 0 failed$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 50 goose-link assertions." >&2; exit 1; }
        touch $out
      '';

      # Break-glass wrappers and weekly read-only tool-call probe (workstation-i0hi.1, .19).
      goose-breakglass = devboxPkgs.runCommand "goose-breakglass-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep ];
        GOOSE_BREAKGLASS_BIN = "${devboxPkgs.callPackage ./pkgs/goose-breakglass { }}/bin/goose-breakglass";
      } ''
        bash ${self}/pkgs/goose-breakglass/test.sh | tee "$TMPDIR/out.txt"
        grep -q '^goose-breakglass: 26 passed, 0 failed$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 26 goose-breakglass assertions." >&2; exit 1; }
        touch $out
      '';

      claude-breakglass = devboxPkgs.runCommand "claude-breakglass-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep ];
        CLAUDE_BREAKGLASS_BIN = "${devboxPkgs.callPackage ./pkgs/claude-breakglass { claudeCode = (localPkgsFor devboxSystem).claude-code; }}/bin/claude-breakglass";
      } ''
        bash ${self}/pkgs/claude-breakglass/test.sh | tee "$TMPDIR/out.txt"
        grep -q '^claude-breakglass: 26 passed, 0 failed$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 26 claude-breakglass assertions." >&2; exit 1; }
        touch $out
      '';

      agy-breakglass = devboxPkgs.runCommand "agy-breakglass-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep ];
        AGY_BREAKGLASS_BIN = "${devboxPkgs.callPackage ./pkgs/agy-breakglass { antigravityCli = devboxPkgs.antigravity-cli; }}/bin/agy-breakglass";
      } ''
        bash ${self}/pkgs/agy-breakglass/test.sh | tee "$TMPDIR/out.txt"
        grep -q '^agy-breakglass: 24 passed, 0 failed$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 24 agy-breakglass assertions." >&2; exit 1; }
        touch $out
      '';

      breakglass-probe = devboxPkgs.runCommand "breakglass-probe-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
      } ''
        cd ${self}
        python3 pkgs/breakglass-probe/test_breakglass_probe.py 2>&1 | tee "$TMPDIR/bp.txt"
        grep -q '^Ran 11 tests' "$TMPDIR/bp.txt" && grep -q '^OK$' "$TMPDIR/bp.txt" || {
          echo "GATE FAILURE: breakglass-probe suite did not run 11 tests OK." >&2; exit 1; }
        touch $out
      '';

      # L3a (workstation-6w7i.27.3): goose-cutover unit tests.
      goose-cutover = devboxPkgs.runCommand "goose-cutover-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep devboxPkgs.gnused ];
        DEVBOX_NIGHTLY_UNIT = "${self.nixosConfigurations.devbox.config.systemd.units."nightly-restart-background.service".unit}/nightly-restart-background.service";
        DEVBOX_CUTOVER_UNIT = "${self.nixosConfigurations.devbox.config.systemd.units."goose-cutover@.service".unit}/goose-cutover@.service";
      } ''
        cd ${self}
        python3 pkgs/goose-cutover/test_goose_cutover.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q 'Ran 114 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected pinned 114 goose-cutover tests." >&2
          exit 1
        }
        grep -q 'OK' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: goose-cutover suite did not pass with OK." >&2
          exit 1
        }
        # Devbox nightly wiring: goose-cutover@ installed with devbox probe model
        # and nightly-restart-background invokes sync-nightly-1 without blocking reset.
        grep -q 'goose-cutover' "$DEVBOX_CUTOVER_UNIT" || {
          echo "GATE FAILURE: devbox missing goose-cutover@.service." >&2
          exit 1
        }
        exec_bin="$(sed -n 's/^ExecStart=\([^ ]*\) .*/\1/p' "$DEVBOX_CUTOVER_UNIT" | head -n1)"
        grep -q 'GOOSE_CUTOVER_PROBE_MODEL=.*claude-haiku-5-5' "$exec_bin" || {
          echo "GATE FAILURE: devbox goose-cutover missing claude-haiku-5-5 probe model." >&2
          exit 1
        }
        grep -q 'GOOSE_CUTOVER_HOST=.*devbox' "$exec_bin" || {
          echo "GATE FAILURE: devbox goose-cutover missing GOOSE_CUTOVER_HOST=devbox." >&2
          exit 1
        }
        nightly_exec="$(sed -n 's/^ExecStart=\([^ ]*\).*/\1/p' "$DEVBOX_NIGHTLY_UNIT" | head -n1)"
        grep -q 'goose-cutover@sync-nightly-1.service' "$nightly_exec" || {
          echo "GATE FAILURE: devbox nightly-restart-background does not invoke goose-cutover@sync-nightly-1.service." >&2
          exit 1
        }
        touch $out
      '';

      # workstation-6w7i.27.12: goose-host-report unit tests.
      goose-host-report = devboxPkgs.runCommand "goose-host-report-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
      } ''
        cd ${self}
        python3 pkgs/goose-host-report/test_goose_host_report.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q 'Ran 17 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected pinned 17 goose-host-report tests." >&2
          exit 1
        }
        grep -q 'OK' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: goose-host-report suite did not pass with OK." >&2
          exit 1
        }
        touch $out
      '';

      # workstation-6w7i.27.19: goose-sync-watch unit tests.
      goose-sync-watch = devboxPkgs.runCommand "goose-sync-watch-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
      } ''
        cd ${self}
        python3 pkgs/goose-sync-watch/test_goose_sync_watch.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -q 'Ran 24 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected pinned 24 goose-sync-watch tests." >&2
          exit 1
        }
        grep -q 'OK' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: goose-sync-watch suite did not pass with OK." >&2
          exit 1
        }
        touch $out
      '';

      # L6 (workstation-6w7i.27.2): on the NixOS hosts every goose -- goose-serve
      # and the user's CLI -- runs /var/lib/goose/current, and only goose-link
      # (the cutover, or a manual rollback) moves that link. So a merged pin,
      # the nightly restart, a crash restart or pull-workstation cannot change
      # which goose writes sessions.db. What this pins: the serve's start script
      # never names the pinned store path, and the CLI wrapper names it only as
      # its pre-L6 fallback (taken when the link is absent); the
      # link is created only-if-absent (`L`, never `L+`, which would re-point it
      # on every switch and undo the whole point); both link targets are GC
      # roots; /etc/goose/pinned says what the pin wants.
      goose-approved-binary = let
        lib = devboxPkgs.lib;
        pinned = builtins.unsafeDiscardStringContext
          "${(localPkgsFor devboxSystem).goose}";
        hostChecks = name: hmName: let
          cfg = self.nixosConfigurations.${name}.config;
          hm = self.homeConfigurations.${hmName}.config;
          rules = cfg.systemd.tmpfiles.rules;
          pkgPaths = map (p: builtins.unsafeDiscardStringContext p.outPath) hm.home.packages;
          gooseBins = builtins.filter (p: (p.meta.mainProgram or p.name or "") == "goose" || (p.name or "") == "goose") hm.home.packages;
        in {
          "${name}: link created only if absent, at the pin" =
            builtins.elem "L /var/lib/goose/current - - - - ${pinned}" rules;
          "${name}: no L+ on the link" =
            !(builtins.any (r: lib.hasPrefix "L+ /var/lib/goose/current" r) rules);
          "${name}: recovery link created only if absent, at the pin" =
            builtins.elem "L /var/lib/goose/recovery - - - - ${pinned}" rules;
          "${name}: no L+ on the recovery link" =
            !(builtins.any (r: lib.hasPrefix "L+ /var/lib/goose/recovery" r) rules);
          "${name}: current is a GC root" =
            builtins.elem "L+ /nix/var/nix/gcroots/goose-current - - - - /var/lib/goose/current" rules;
          "${name}: previous is a GC root" =
            builtins.elem "L+ /nix/var/nix/gcroots/goose-previous - - - - /var/lib/goose/previous" rules;
          "${name}: recovery is a GC root" =
            builtins.elem "L+ /nix/var/nix/gcroots/goose-recovery - - - - /var/lib/goose/recovery" rules;
          "${name}: /etc/goose/pinned is the pin" =
            cfg.environment.etc ? "goose/pinned"
            && builtins.unsafeDiscardStringContext "${cfg.environment.etc."goose/pinned".source}" == pinned;
          "${name}: goose-link installed" =
            builtins.any (p: (p.pname or p.name or "") == "goose-link") cfg.environment.systemPackages;
          "${name} HM: pinned goose not in home.packages" = !(builtins.elem pinned pkgPaths);
          "${name} HM: one goose wrapper in home.packages" = builtins.length gooseBins == 1;
        };
        checks = hostChecks "devbox" "dev" // hostChecks "cloudbox" "cloudbox" // (
          lib.optionalAttrs (self.nixosConfigurations.cloudbox.config.systemd.services ? lgtm-run) {
            # lgtm's goose reviews (legacy, retired 2026-12-05): realpath of the link, not of the PATH wrapper.
            "cloudbox: lgtm-run runs the linked goose" = builtins.elem
              "LGTM_GOOSE_BIN=/var/lib/goose/current/bin/goose"
              self.nixosConfigurations.cloudbox.config.systemd.services.lgtm-run.serviceConfig.Environment;
          }
        );
        failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) checks);
        script = h: self.nixosConfigurations.${h}.config.systemd.services.goose-serve.serviceConfig.ExecStart;
        wrapper = h: let
          ps = builtins.filter (p: (p.name or "") == "goose") self.homeConfigurations.${h}.config.home.packages;
        in if ps == [ ] then "/nonexistent" else "${builtins.head ps}/bin/goose";
        g = "${devboxPkgs.gnugrep}/bin/grep";
      in
        assert lib.assertMsg (failed == [ ]) "goose-approved-binary failed: ${lib.concatStringsSep "; " failed}";
        devboxPkgs.runCommand "goose-approved-binary" { } ''
          for s in ${script "devbox"} ${script "cloudbox"}; do
            if ${g} -qF '${pinned}' "$s"; then
              echo "GATE FAILURE: $s names the pinned goose ${pinned}; it must exec /var/lib/goose/current" >&2; exit 1
            fi
            ${g} -qF 'goose=/var/lib/goose/current/bin/goose' "$s" || {
              echo "GATE FAILURE: $s does not resolve goose through /var/lib/goose/current" >&2; exit 1; }
            ${g} -qF 'exec "$goose" serve --port 4080' "$s" || {
              echo "GATE FAILURE: $s does not exec the linked goose" >&2; exit 1; }
          done
          # The CLI wrapper may name the pin ONLY as the pre-L6 fallback, taken
          # when the link is absent; with the link present it runs the link.
          for s in ${wrapper "dev"} ${wrapper "cloudbox"}; do
            ${g} -qF 'goose=/var/lib/goose/current/bin/goose' "$s" || {
              echo "GATE FAILURE: $s does not resolve goose through /var/lib/goose/current" >&2; exit 1; }
            ${g} -qF 'if [ ! -e /var/lib/goose/current ]; then' "$s" || {
              echo "GATE FAILURE: $s falls back to the pin on some condition other than an absent link" >&2; exit 1; }
            [ "$(${g} -c '${pinned}' "$s")" = 1 ] || {
              echo "GATE FAILURE: $s names the pin outside its single fallback line" >&2; exit 1; }
            ${g} -qF 'exec "$goose" "$@"' "$s" || {
              echo "GATE FAILURE: $s does not exec the resolved goose with its args" >&2; exit 1; }
          done
          echo "goose-approved-binary: ${toString (builtins.length (builtins.attrNames checks))} eval + 14 script checks passed" > $out
        '';

      oc-scoped-shell = devboxPkgs.runCommand "oc-scoped-shell-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils ];
        WRAPPER_BIN = "${(localPkgsFor devboxSystem).oc-scoped-shell}/bin/oc-scoped-shell";
      } ''
        bash ${self}/pkgs/oc-scoped-shell/test.sh
        touch $out
      '';

      # Headless-Lua unit tests for assets/nvim/lua/user/session_switcher/.
      #
      # Registered here rather than bolted onto pkgs/oc-auto-attach's
      # test-project-key.sh, which was the obvious home: that file is a real
      # `nvim -l` harness and the right pattern to copy, but its derivation
      # sets no doCheck/checkPhase and CI runs only `nix flake check`, so
      # nothing executes it. Its assertions are inert. Landing S4's tests there
      # would have repeated the frontdoor-opacity mistake documented directly
      # above -- a guard nothing runs is documentation with a shebang.
      nvim-lua = devboxPkgs.runCommand "nvim-lua-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.neovim devboxPkgs.gnugrep devboxPkgs.gnused devboxPkgs.coreutils
        ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash assets/nvim/test-session-switcher.sh 2>&1 | tee "$TMPDIR/out.txt"

        grep -q '^all session_switcher lua tests passed' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: session_switcher lua suite did not reach its final pass line." >&2
          exit 1
        }
        [ "$(grep -c '^PASS  ' "$TMPDIR/out.txt")" = 11 ] || {
          echo "GATE FAILURE: expected 11 'PASS  ' lines, got" \
               "$(grep -c '^PASS  ' "$TMPDIR/out.txt")." >&2
          exit 1
        }
        grep -q '^PASS  session_switcher\.cli unit tests (41 assertions via nvim -l)' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: session_switcher.cli did not report expected 41 assertions." >&2
          exit 1
        }
        grep -q '^PASS  session_switcher\.discovery + \.rpc unit tests (69 assertions via nvim -l)' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: session_switcher.discovery + .rpc did not report expected 69 assertions." >&2
          exit 1
        }
        grep -q '^PASS  session_switcher\.model unit tests (117 assertions via nvim -l)' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: session_switcher.model did not report expected 117 assertions." >&2
          exit 1
        }
        grep -q '^PASS  session_switcher\.spec unit tests (1031 assertions via nvim -l)' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: session_switcher.spec did not report expected 1031 assertions." >&2
          exit 1
        }
        grep -q '^PASS  stallwatch_picker\.model unit tests (183 assertions via nvim -l)' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: stallwatch_picker.model did not report expected 183 assertions." >&2
          exit 1
        }
        grep -q '^PASS  stallwatch_picker\.spec unit tests (165 assertions via nvim -l)' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: stallwatch_picker.spec did not report expected 165 assertions." >&2
          exit 1
        }
        grep -q '^PASS  stallwatch_picker\.source unit tests (110 assertions via nvim -l)' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: stallwatch_picker.source did not report expected 110 assertions." >&2
          exit 1
        }
        grep -q '^PASS  stallwatch_picker\.init unit tests (147 assertions via nvim -l)' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: stallwatch_picker.init did not report expected 147 assertions." >&2
          exit 1
        }
        touch $out
      '';

      # Locks the serve-canary's staleness comparison to a store-path PREFIX
      # match. On 2026-08-01 an operator hand-wrote the full-path form
      # (`readlink -f profile` vs `readlink /proc/<pid>/exe`), which reports
      # STALE unconditionally because bin/opencode execs bin/.opencode-wrapped,
      # and restarted the whole serve pool on that false signal, killing live
      # sessions. The deployed canary was already correct -- and had no test at
      # all, so nothing would have caught it regressing into that form.
      # Bash-only; adds seconds. See pkgs/opencode-store-prefix-sh/test.sh.
      #
      # The positive path (an executable, correctly shaped reference resolves to
      # its prefix) needs a REAL /nix/store path: the shape gate is anchored at
      # the literal /nix/store, and a test may not write there. Without a fixture
      # the assertion SKIPped -- and SKIPping is what CI actually did, which made
      # the gate blind to the one regression that fails quiet: a
      # opencode_reference_prefix that returns "" unconditionally leaves every
      # pass UNKNOWN, so drift detection is dead forever and no alert ever fires.
      # Every other assertion expects "", so they all stay green through it.
      #
      # So build a throwaway package whose name matches the shape gate and hand
      # its path to the suite, then assert the assertion RAN. Grepping for the
      # PASS line is the point: a future edit that drops the env var would
      # otherwise silently restore the blind spot.
      # Plugin-load canary logic (E2, workstation-5yox step 2). The canary itself
      # is a minutely systemd oneshot, and everything hard about it -- byte-offset
      # windowing over a shared 668MB log, rotation and truncation detection, the
      # partial-line rule, the latch lifecycle that turns edge detection into
      # level alerting, and the probe status table -- is invisible in a green
      # timer. Both of the tempting one-liners for that table are silently wrong
      # in opposite directions (page on every routine restart, or go permanently
      # quiet when upstream moves a route), so the table is asserted row by row.
      #
      # Registered here because `nix flake check` is all CI runs. That is not a
      # theoretical concern in this bead: it already shipped a well-designed pin
      # guard wired into no CI path at all, and #292 landed the same day this was
      # written because three plugin test harnesses were green and unreachable.
      #
      # gawk is a real dependency, not incidental: the partial-line rule uses
      # gawk's RT to tell a terminated record from a final unterminated one, which
      # is what stops the canary from consuming a half-written failure line.
      # The mono-root fast-forwarder. Worth a check rather than trusting review:
      # the script decides between fast-forwarding and skipping in a SHARED
      # working tree that holds peer sessions' uncommitted data, so the
      # never-discard promise and the never-silently-skip-forever tripwire both
      # need pinning. Test 7 in particular pins a bug found by review, not by
      # running it: `merge --ff-only origin/main` while parked on a feature
      # branch silently relocates that branch.
      ff-mono-root = devboxPkgs.runCommand "ff-mono-root-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.git devboxPkgs.coreutils
          devboxPkgs.gnugrep devboxPkgs.util-linux
        ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash assets/scripts/test-ff-mono-root.sh
        touch $out
      '';

      # The lane dead-man watcher. Checked here because its whole job is to be the thing that
      # still speaks when the subject has gone quiet, and every one of its interesting cases is
      # a DATE case that cannot be exercised by waiting: the Monday false-positive (a Friday
      # success is 3 calendar days old but only ONE missed weekday slot), the UTC-stamp vs
      # local-slot mismatch, and the DST week. It needs no network and no credentials, which is
      # exactly what lets it be checked here with no mocks beyond a recorder for the alerter.
      lane-deadman-watch = devboxPkgs.runCommand "lane-deadman-watch-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gnugrep
        ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash assets/scripts/test-lane-deadman-watch.sh
        touch $out
      '';

      # The primary-root trunk-drift detector (bead workstation-v03j.9). It is
      # the only layer in the worktree-guard family that WATCHES rather than
      # blocks, so its failure mode is silence -- exactly the failure this epic
      # has shipped before (a guard plugin that never loaded on any process, and
      # a suite that set fail=1 in a subshell and so could never go red). The
      # suite is therefore mutation-checked: 19 mutants of the detector were run
      # against it and all 19 were killed, including the two that matter most --
      # rewriting the ahead test as `@{u}..HEAD` (blind to a commit on a branch
      # with no upstream, i.e. the incident this was built for) and dropping
      # `--no-optional-locks` (which lets a read-only walk rewrite a peer's
      # index).
      trunk-drift-detector = devboxPkgs.runCommand "trunk-drift-detector-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash devboxPkgs.git devboxPkgs.coreutils
          devboxPkgs.gnugrep devboxPkgs.findutils devboxPkgs.util-linux
        ];
      } ''
        cd ${self}
        export HOME="$TMPDIR"
        bash assets/scripts/test-trunk-drift-detector.sh > "$TMPDIR/out.txt" || {
          cat "$TMPDIR/out.txt"; exit 1;
        }
        cat "$TMPDIR/out.txt"
        # Assert the assertions RAN, not merely that bash exited 0.
        grep -q '^trunk-drift-detector: ALL PASS$' "$TMPDIR/out.txt"
        touch $out
      '';

      # Stale-deploy gate (bead workstation-h0mp). The gate aborts a
      # `home-manager switch` that would drop live commits, so its logic can
      # only be exercised by a real switch -- which on this box means either
      # deploying or refusing to deploy for every other agent. The decision
      # logic therefore lives in a sourceable library with real throwaway git
      # repos behind it, and runs here.
      hm-deploy-gate = devboxPkgs.runCommand "hm-deploy-gate-test" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.git devboxPkgs.coreutils ];
      } ''
        cd ${self}
        bash pkgs/hm-deploy-gate-sh/test.sh > "$TMPDIR/out.txt" || {
          cat "$TMPDIR/out.txt"; exit 1;
        }
        cat "$TMPDIR/out.txt"
        # Assert the assertions RAN. A suite that exits 0 having executed
        # nothing is the failure mode this whole roadmap is about.
        grep -q '^hm-deploy-gate: ALL PASS$' "$TMPDIR/out.txt"
        touch $out
      '';

      # Drift canary (bead workstation-4ze8), layer 2 for the stale-deploy gate
      # above. The gate is deployed BY the thing it guards, so it cannot close
      # its own holes; this library is the detector that runs from a NixOS
      # system unit instead. Only the pure decision logic runs here -- the unit
      # itself needs a live profile, a real clone and a network fetch, none of
      # which exist in the sandbox.
      #
      # NOT COVERAGE EVIDENCE FOR THE TIMER. This roadmap already rejected a
      # host-timer channel as a sandbox-checkable coverage claim; the check
      # below proves the predicates and nothing about whether the unit fires.
      hm-deploy-canary = devboxPkgs.runCommand "hm-deploy-canary-test" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.git devboxPkgs.coreutils ];
      } ''
        cd ${self}
        bash pkgs/hm-deploy-canary-sh/test.sh > "$TMPDIR/out.txt" || {
          cat "$TMPDIR/out.txt"; exit 1;
        }
        cat "$TMPDIR/out.txt"
        grep -q '^hm-deploy-canary: ALL PASS$' "$TMPDIR/out.txt"
        # Pin the count. ALL PASS is also what a suite that executed nothing
        # prints, and every sibling check in this file stops at the banner.
        n="$(grep -c '^  PASS: ' "$TMPDIR/out.txt")"
        if [ "$n" -ne 36 ]; then
          echo "expected 36 assertions, ran $n" >&2; exit 1
        fi
        touch $out
      '';

      # Behavioural half of the drift canary: runs the SHIPPED runner
      # (pkgs/hm-deploy-canary-sh/canary.sh) end to end through its seams,
      # against scratch state and a stub alert sink. The library check above
      # proves the predicates; it cannot see a canary whose glue never reaches
      # the alert sink. That is not hypothetical -- the sibling gate silently
      # ALLOWED every deploy when its library failed to source, and only its
      # behavioural suite caught it.
      hm-deploy-canary-behaviour = devboxPkgs.runCommand "hm-deploy-canary-behaviour" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.git devboxPkgs.coreutils ];
      } ''
        export HOME="$TMPDIR/home"; mkdir -p "$HOME"
        cd ${self}
        bash pkgs/hm-deploy-canary-sh/test-behaviour.sh > "$TMPDIR/out.txt" || {
          cat "$TMPDIR/out.txt"; exit 1;
        }
        cat "$TMPDIR/out.txt"
        grep -q '^hm-deploy-canary-behaviour: ALL PASS$' "$TMPDIR/out.txt"
        n="$(grep -c '^  PASS: ' "$TMPDIR/out.txt")"
        if [ "$n" -ne 19 ]; then
          echo "expected 19 assertions, ran $n" >&2; exit 1
        fi
        touch $out
      '';

      # Behavioural half: runs the ACTUAL activation script from the evaluated
      # cloudbox config through its three test seams. The library check above
      # only proves the decision logic; it cannot see a guard whose glue never
      # reaches `exit 1`. This check earned its place immediately -- it caught
      # the gate silently ALLOWING every deploy when its own library failed to
      # source (empty verdict, no matching case branch). Nothing in the library
      # suite could have found that.
      hm-deploy-gate-behaviour = devboxPkgs.runCommand "hm-deploy-gate-behaviour" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.git devboxPkgs.coreutils devboxPkgs.gnused ];
        GATE_SCRIPT = devboxPkgs.writeText "hm-deploy-gate-activation.sh"
          self.homeConfigurations.cloudbox.config.home.activation.assertFreshDeploy.data;
      } ''
        export HOME="$TMPDIR/home"; mkdir -p "$HOME"
        cd ${self}
        bash pkgs/hm-deploy-gate-sh/test-behaviour.sh > "$TMPDIR/out.txt" || {
          cat "$TMPDIR/out.txt"; exit 1;
        }
        cat "$TMPDIR/out.txt"
        grep -q '^hm-deploy-gate-behaviour: ALL PASS$' "$TMPDIR/out.txt"
        touch $out
      '';

      # goose-config-enforce rewrites a file goose itself writes, on every
      # switch. The suite is mostly about what it must NOT touch (other fields,
      # other keys, an unparseable file, a non-boolean policy, a file that
      # already matches). The count is PINNED: a suite that stops asserting
      # still exits 0.
      goose-config-enforce = devboxPkgs.runCommand "goose-config-enforce-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.yq-go devboxPkgs.jq devboxPkgs.gnugrep devboxPkgs.coreutils ];
      } ''
        cd ${self}
        bash pkgs/goose-config-enforce/test.sh > "$TMPDIR/out.txt" 2>&1 || {
          cat "$TMPDIR/out.txt"; exit 1;
        }
        cat "$TMPDIR/out.txt"
        grep -q '^goose-config-enforce: 100 passed$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 100 assertions." >&2
          exit 1
        }
        touch $out
      '';

      # The Mac's goose wiring (workstation-6w7i.17), checked at EVAL time on the
      # Linux CI leg (a Linux builder cannot build the darwin derivations, so this
      # reads module values only, and none that force home.packages: that
      # imports a darwin derivation from devenv, IFD the Linux leg cannot build). Pins what the Mac had wrong before: pigeon
      # talking to bare goose at :4080, no owner id for topic-bound goose
      # sessions, no honkd, no roles. The launchd
      # scripts themselves are covered by checks.aarch64-darwin.home-mac on the Mac.
      darwin-goose-wiring = let
        hm = self.homeConfigurations.${mac.hostname}.config;
        agents = hm.launchd.agents;
        pigeonEnv = agents.pigeon-daemon.config.EnvironmentVariables;
        lib = devboxPkgs.lib;
        checks = {
          "pigeon -> honkd :4280" = pigeonEnv.PIGEON_GOOSE_ACP_URL == "ws://127.0.0.1:4280/acp";
          "owner id set" = (pigeonEnv.PIGEON_PULL_ALLOWED_USER_IDS or "") != "";
          "honkd agent enabled" = agents ? honkd && agents.honkd.enable;
          "goose-serve agent enabled" = agents.goose-serve.enable;
          "roles deployed" = hm.home.file ? ".config/goose/subagent-roles";
        };
        failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) checks);
      in
        assert lib.assertMsg (failed == [ ]) "darwin-goose-wiring failed: ${lib.concatStringsSep "; " failed}";
        devboxPkgs.runCommand "darwin-goose-wiring" { } ''
          echo "darwin-goose-wiring: ${toString (builtins.length (builtins.attrNames checks))} passed" > $out
        '';

      # The Mac's pigeon-daemon Slack wiring (pigeon-4ogz.17, chat-transport
      # phase 2), the macbook twin of devbox-pigeon-slack-wiring. Must be in
      # place BEFORE macbook flips to Slack (pigeon-4ogz.11): without the Slack
      # owner id in the allowlist every topic-bound goose session refuses his
      # replies, and without the webhook the direct-fallback alarm has nowhere
      # to go. Eval-only on the Linux leg (same constraint as darwin-goose-wiring):
      # it reads the launchd agent's env and its start-script STRING. The webhook
      # is a credential: it must come from the Keychain at start, never sit in
      # EnvironmentVariables (the plist is a world-readable file).
      darwin-pigeon-slack-wiring = let
        hm = self.homeConfigurations.${mac.hostname}.config;
        agent = hm.launchd.agents.pigeon-daemon.config;
        env = agent.EnvironmentVariables;
        lib = devboxPkgs.lib;
        script = lib.concatStringsSep "\n" agent.ProgramArguments;
        allowed = lib.splitString "," (env.PIGEON_PULL_ALLOWED_USER_IDS or "");
        checks = {
          "owner id env" = (env.PIGEON_SLACK_OWNER_USER_ID or null) == "U0CKKHX34MR";
          "allowlist has Slack owner" = builtins.elem "U0CKKHX34MR" allowed;
          "allowlist has no Telegram id (pigeon-4ogz.13)" = !(builtins.elem "8248645256" allowed);
          "no pushes (NOTIFY_OWNER unset)" = !(env ? PIGEON_SLACK_NOTIFY_OWNER);
          "webhook not in EnvironmentVariables" = !(env ? PIGEON_SLACK_ALARM_WEBHOOK_URL);
          "script reads webhook from Keychain" =
            lib.hasInfix ''find-generic-password -s pigeon-slack-alarm-webhook -w 2>/dev/null || true'' script;
          "script exports only a non-empty webhook" =
            lib.hasInfix ''if [ -n "$w" ]; then'' script
            && lib.hasInfix ''export PIGEON_SLACK_ALARM_WEBHOOK_URL="$w"'' script;
          "no webhook URL inlined" = !(lib.hasInfix "hooks.slack.com" script);
          "no Telegram env (pigeon-4ogz.13)" = !(lib.hasInfix "TELEGRAM_" script);
        };
        failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) checks);
      in
        assert lib.assertMsg (failed == [ ]) "darwin-pigeon-slack-wiring failed: ${lib.concatStringsSep "; " failed}";
        devboxPkgs.runCommand "darwin-pigeon-slack-wiring" { } ''
          echo "darwin-pigeon-slack-wiring: ${toString (builtins.length (builtins.attrNames checks))} passed" > $out
        '';

      # The Mac's cloudbox-grafana-tunnel launchd agent (workstation-4si2.3).
      # Eval-only on the Linux leg (same constraint as darwin-goose-wiring: reads
      # module values only, does not force home.packages).
      darwin-grafana-tunnel = let
        hm = self.homeConfigurations.${mac.hostname}.config;
        agent = hm.launchd.agents.cloudbox-grafana-tunnel or null;
        config = if agent != null then agent.config or {} else {};
        lib = devboxPkgs.lib;
        script = lib.concatStringsSep "\n" (config.ProgramArguments or []);
        listeners = if config ? Sockets && config.Sockets ? Listeners then config.Sockets.Listeners else {};
        inetdWait = if config ? inetdCompatibility && config.inetdCompatibility ? Wait then config.inetdCompatibility.Wait else null;
        checks = {
          "agent enabled" = agent != null && (agent.enable or false);
          "listener SockNodeName is 127.0.0.1" = (listeners.SockNodeName or null) == "127.0.0.1";
          "listener SockServiceName is 3001" = (listeners.SockServiceName or null) == "3001";
          "listener SockType is stream" = (listeners.SockType or null) == "stream";
          "listener SockFamily is IPv4" = (listeners.SockFamily or null) == "IPv4";
          "inetdCompatibility Wait is false" = inetdWait == false;
          "StandardErrorPath set and ends with cloudbox-grafana-tunnel.err.log" =
            (config ? StandardErrorPath) && config.StandardErrorPath != null && lib.hasSuffix "cloudbox-grafana-tunnel.err.log" config.StandardErrorPath;
          "no RunAtLoad" = agent != null && (config.RunAtLoad or null) == null;
          "no KeepAlive" = agent != null && (config.KeepAlive or null) == null;
          "script contains host=cloudbox-chart" = lib.hasInfix "host=cloudbox-chart" script;
          "script contains -W 127.0.0.1:3000 \"$host\"" = lib.hasInfix ''-W 127.0.0.1:3000 "$host"'' script;
          # Creation of the cloudbox-chart master must be serialized or a losing
          # racer leaks a daemonized ssh + gcloud.
          "script serializes master creation" = lib.hasInfix ''mkdir "$lock"'' script;
          "cloudbox-chart-tunnel retired" = !(hm.launchd.agents ? cloudbox-chart-tunnel);
          "devbox-chart-tunnel retired" = !(hm.launchd.agents ? devbox-chart-tunnel);
        };
        failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) checks);
      in
        assert lib.assertMsg (failed == [ ]) "darwin-grafana-tunnel failed: ${lib.concatStringsSep "; " failed}";
        devboxPkgs.runCommand "darwin-grafana-tunnel" { } ''
          echo "darwin-grafana-tunnel: ${toString (builtins.length (builtins.attrNames checks))} passed" > $out
        '';

      # oc-mcp-enable grants a RUNNING session an MCP server (connect + a
      # session-scoped allow rule). The suite pins the two things a silent
      # regression would break: the `<server>_*` permission pattern (a wrong
      # pattern grants nothing, and the session just fails to use the tool with
      # no error anywhere), and the source guards -- connect-before-PATCH,
      # front-door-only, and never disconnecting a per-directory-shared client.
      # The behaviour half runs the BUILT script against a fake front door on
      # loopback (pkgs/oc-mcp-enable/fake-door.py): 200-but-failed connects must
      # not be reported as connected or granted, and a door 503 must name its
      # real cause instead of "pigeon down?" (incident 2026-10-22).
      oc-mcp-enable-tests = devboxPkgs.runCommand "oc-mcp-enable-test" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.jq devboxPkgs.gnugrep devboxPkgs.coreutils devboxPkgs.python3 ];
        OC_MCP_ENABLE_BIN = "${(localPkgsFor devboxSystem).oc-mcp-enable}/bin/oc-mcp-enable";
      } ''
        cd ${self}
        bash pkgs/oc-mcp-enable/test.sh > "$TMPDIR/out.txt" || {
          cat "$TMPDIR/out.txt"; exit 1;
        }
        cat "$TMPDIR/out.txt"
        # Assert the assertions RAN: a suite that exits 0 having executed
        # nothing (e.g. jq missing, helper renamed) is green and worthless.
        grep -q '^all oc-mcp-enable helper tests passed$' "$TMPDIR/out.txt"
        grep -q '^oc-mcp-enable behaviour tests ran$' "$TMPDIR/out.txt"
        touch $out
      '';

      # oc-throwaway-serve's suite. The wrapper's job is to make a throwaway
      # serve provably unable to touch the production database (incident
      # 2026-08-14, where the hand-rolled XDG_DATA_HOME recipe silently did the
      # opposite). Its behavioural half runs the real /proc/<pid>/fd measurement
      # against real processes holding real fds -- including a -wal-only handle,
      # which a naive check misses -- plus the negative control, so a check that
      # always fires cannot pass. The source guards pin each env var that must be
      # set or scrubbed; dropping one is silent, which is exactly how OPENCODE_DB
      # was missed in the first place.
      oc-throwaway-serve-tests = devboxPkgs.runCommand "oc-throwaway-serve-test" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnugrep devboxPkgs.coreutils ];
      } ''
        cd ${self}
        bash pkgs/oc-throwaway-serve/test.sh > "$TMPDIR/out.txt" || {
          cat "$TMPDIR/out.txt"; exit 1;
        }
        cat "$TMPDIR/out.txt"
        # Assert the assertions RAN: a suite that exits 0 having executed nothing
        # is green and worthless.
        grep -q '^all oc-throwaway-serve tests passed' "$TMPDIR/out.txt"
        touch $out
      '';

      plugin-canary = devboxPkgs.runCommand "opencode-plugin-canary-test" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gawk devboxPkgs.gnugrep devboxPkgs.gnused devboxPkgs.coreutils ];
      } ''
        cd ${self}
        bash pkgs/opencode-plugin-canary-sh/test.sh
        touch $out
      '';

      # Behavioural half of the canary suite: runs the ACTUAL ExecStart script
      # from the evaluated cloudbox config, via its four test seams, against a
      # scratch state dir and a dead door.
      #
      # The check above asserts the library's logic plus three static greps for
      # ordering markers in configuration.nix. Those greps are deletion
      # tripwires and little more -- a refactor hoisting the offset write above
      # the latch loop keeps the comment and passes all three. The property they
      # gesture at is the entire design: driftAlert is a throttle, not a
      # scheduler, so an edge-triggered caller sends one page and goes quiet
      # forever. This check executes that property instead of describing it: it
      # runs three passes with no new log content and requires three
      # re-invocations, and it requires an alert whose delivery failed at
      # detection time to still be delivered on a later pass.
      #
      # Hermetic: the door URL is pointed at a dead port, so leg A takes its SKIP
      # path and the sandbox needs no network.
      plugin-canary-behaviour = devboxPkgs.runCommand "opencode-plugin-canary-behaviour" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gawk devboxPkgs.gnugrep devboxPkgs.util-linux ];
        CANARY_SCRIPT = self.nixosConfigurations.cloudbox.config.systemd.services.opencode-plugin-canary.serviceConfig.ExecStart;
      } ''
        cd ${self}
        bash pkgs/opencode-plugin-canary-sh/test-behaviour.sh
        touch $out
      '';

      # The SAME behavioural suite against DEVBOX's real ExecStart.
      #
      # This is the load-bearing half of workstation-fg2w. Leg B was extracted
      # into the shared library so devbox runs the identical code rather than a
      # fork, but "shares a library" is not the property that matters -- the
      # property is that devbox's assembled unit actually tails a log, latches,
      # and re-alerts. Only running devbox's own evaluated script proves that,
      # and it is what catches a host-shaped omission (a missing variable, a lock
      # gate left out) that the cloudbox check passes straight over.
      #
      # LEGS=B: devbox has no front door, so the leg A assertions are skipped by
      # declaration rather than by inference. Sniffing "no probe alert appeared"
      # would report a BROKEN leg A as a passing devbox.
      plugin-canary-behaviour-devbox = devboxPkgs.runCommand "opencode-plugin-canary-behaviour-devbox" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.coreutils devboxPkgs.gawk devboxPkgs.gnugrep devboxPkgs.util-linux ];
        # home-manager normalises Service.ExecStart to a LIST, while the NixOS
        # module yields a bare string. Unwrapped explicitly: the naive
        # cross-module copy fails eval with "cannot coerce a list to a string",
        # and the tempting `toString` "fix" would silently hand the suite a
        # space-joined string that is not an executable path.
        CANARY_SCRIPT =
          let e = self.homeConfigurations.dev.config.systemd.user.services.opencode-plugin-canary.Service.ExecStart;
          in if builtins.isList e then builtins.head e else e;
        CANARY_LEGS = "B";
      } ''
        cd ${self}
        bash pkgs/opencode-plugin-canary-sh/test-behaviour.sh
        touch $out
      '';

      store-prefix = devboxPkgs.runCommand "opencode-store-prefix-test" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnugrep ];
        OPENCODE_TEST_PKG_BIN = "${devboxPkgs.runCommand "opencode-patched-0.0.0-fixture" { } ''
          mkdir -p $out/bin
          printf '#!/bin/sh\nexit 0\n' > $out/bin/opencode
          chmod +x $out/bin/opencode
        ''}/bin/opencode";
      } ''
        cd ${self}
        bash pkgs/opencode-store-prefix-sh/test.sh > "$TMPDIR/out.txt" || {
          cat "$TMPDIR/out.txt"; exit 1;
        }
        cat "$TMPDIR/out.txt"
        grep -q '^PASS  reference prefix returned for an executable opencode package path' \
          "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: the positive reference-resolution assertion did not run." >&2
          echo "A skipped assertion is not a passing one -- see OPENCODE_TEST_PKG_BIN." >&2
          exit 1
        }
        touch $out
      '';

      # Loader-replica pin guard. Same rationale as the opacity guard above.
      #
      # The assertion also exists as a vitest case, which -- as of the
      # plugin-vitest check below -- now DOES run in CI. This bash copy stays
      # anyway, deliberately, for two reasons. It is dependency-free, so it
      # still fires when the node_modules stage or vitest itself is broken,
      # which is exactly when the vitest copy goes dark. And it covers ground
      # vitest cannot reach: the LOADER_SEMANTICS_PIN marker inside
      # pkgs/opencode-plugin-bundle/default.nix, which is a third copy of loader
      # semantics living in a derivation, not in a test file.
      loader-pin = devboxPkgs.runCommand "loader-pin-guard" {
        # gnupatch/diffutils/coreutils: the guard recomposes the patched loader
        # fixture from pristine upstream + our own patch and byte-compares it,
        # and hashes the patch. All offline -- the sandbox has no network, which
        # is exactly why the cross-repo half of this lives in
        # .github/workflows/update-opencode-patched.yml instead.
        nativeBuildInputs = with devboxPkgs; [ bash gnupatch diffutils coreutils ];
      } ''
        cd ${self}
        bash users/dev/test-loader-pin.sh
        touch $out
      '';

      # reading-jsm-portal-requests helper: GET-only, token on stdin, comments
      # paged oldest-first to the end. Hermetic (fake curl on PATH).
      jsm-request = devboxPkgs.runCommand "jsm-request-guard" {
        nativeBuildInputs = with devboxPkgs; [ bash coreutils gnugrep gnused jq ];
      } ''
        cd ${self}
        bash users/dev/test-jsm-request.sh
        touch $out
      '';

      # reading-jsm-portal-requests writer: dry run unless --send, token on
      # stdin, fields shaped from the type's own list, duplicate-summary guard.
      jsm-write = devboxPkgs.runCommand "jsm-write-guard" {
        nativeBuildInputs = with devboxPkgs; [ bash coreutils gnugrep gnused jq ];
      } ''
        cd ${self}
        bash users/dev/test-jsm-write.sh
        touch $out
      '';

      # ---- assets/opencode/plugins TypeScript suites (bead workstation-dmat) ----
      #
      # WHY THESE EXIST: this directory held THREE test harnesses and CI ran
      # NONE of them -- 205 vitest tests, 34 bun tests, and a 116-line
      # integration script, all invisible to `nix flake check`. Worse than
      # absent: `npm test` exited GREEN over the bun suite it never loaded
      # (vitest's `include` matches *.test.ts, and that file is a bun *.spec.ts),
      # so the pre-push signal actively said "covered". The same sentence the
      # opacity guard above earned applies to a test nobody runs.
      #
      # Split into separate checks on purpose: CI runs `nix flake check
      # --keep-going`, so three checks report three independent verdicts in one
      # run, and the check NAME attributes the failure without reading a log.

      # Naming taxonomy + runner-claim guard. Bash-only and dependency-free, so
      # it still fails when the node_modules stage or a runner is itself broken
      # -- precisely when the two checks below go dark.
      plugin-test-coverage = devboxPkgs.runCommand "plugin-test-coverage-guard" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.gnugrep devboxPkgs.findutils ];
      } ''
        cd ${self}
        bash assets/opencode/plugins/test-runner-coverage.sh
        touch $out
      '';

      # Typecheck the plugins directory.
      #
      # Added because its absence let a defect ship in the very PR that added
      # this check: four test fixtures used `unread_state: "present"`, a value
      # that is not in the `"counted" | "absent" | "unavailable"` union. `bun
      # test` transpiles without typechecking and `bun build` does not check
      # either, so the suite was green and the literal was meaningless. tsc
      # reported exactly those four errors and nothing else -- the tree is
      # otherwise clean, so this gate costs nothing to keep green.
      #
      # The frontdoor tsc run above covers a different directory; this one is
      # the plugins' own tsconfig (strict, noEmit, isolatedModules).
      plugin-tsc = devboxPkgs.runCommand "plugin-tsc-typecheck" {
        nativeBuildInputs = [ devboxPkgs.nodejs ];
      } ''
        cp -r --no-preserve=mode,ownership ${self} ./repo
        cd ./repo/assets/opencode/plugins
        ln -s ${pluginTestNodeModules}/node_modules ./node_modules
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME"

        node_modules/.bin/tsc --noEmit 2>&1 | tee "$TMPDIR/tsc.txt"
        if [ -s "$TMPDIR/tsc.txt" ]; then
          echo "GATE FAILURE: tsc reported errors in assets/opencode/plugins." >&2
          exit 1
        fi
        touch $out
      '';

      # The vitest half (test/**/*.test.ts).
      #
      # Copies the whole ${self} rather than just the plugins directory because
      # test/plugin-loader-contract.test.ts resolves ../../../users/dev/*.nix and
      # needs the real repo layout; with only the plugins dir it fails ENOENT
      # while the other eight files pass.
      plugin-vitest = devboxPkgs.runCommand "plugin-vitest-tests" {
        nativeBuildInputs = [ devboxPkgs.nodejs ];
      } ''
        cp -r --no-preserve=mode,ownership ${self} ./repo
        cd ./repo/assets/opencode/plugins
        ln -s ${pluginTestNodeModules}/node_modules ./node_modules
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME"

        node_modules/.bin/vitest run \
          --reporter=default \
          --reporter=json --outputFile.json="$TMPDIR/vitest.json"

        # A green runner is NOT evidence that anything ran. Two assertions.
        #
        # (1) Nothing was SKIPPED. vitest exits 0 with `describe.skip`, keeps the
        # file in testResults, and leaves numTotalTests unchanged -- so a skip is
        # invisible to both the exit code and the file-set check below (measured:
        # skipping one describe moved numPendingTests 0 -> 4 and nothing else).
        # Baseline here is a clean 0 pending / 0 todo, so demanding that costs
        # nothing and closes the cheapest possible way to silence a failing test
        # at 2am. Per the store-prefix check above: a skipped assertion is not a
        # passing one.
        #
        # (2) The set of files vitest EXECUTED equals the *.test.ts files on
        # disk. Deliberately a set and not a count: the failure this bead exists
        # to fix was whole-file EXCLUSION (a suite silently outside `include`),
        # which a count cannot see and which a hardcoded count would invite
        # reviewers to "fix" by bumping the number. The set is self-maintaining --
        # a new test file appears on both sides at once.
        #
        # Paths are compared repo-relative, not by basename: `include` is
        # `test/**`, so a nested test/unit/foo.test.ts is legitimate, and
        # basenames would both collide across directories and mis-report a
        # nested file as missing.
        node -e 'const fs=require("fs"),path=require("path");const j=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));if(!(j.numTotalTests>0)){console.error("GATE FAILURE: vitest reported 0 tests.");process.exit(1)}if(j.numPendingTests>0||j.numTodoTests>0){console.error("GATE FAILURE: "+j.numPendingTests+" skipped and "+j.numTodoTests+" todo test(s). A skipped test is not a passing one; un-skip it or delete it.");process.exit(1)}console.log(j.testResults.map(function(r){return path.relative(process.cwd(),r.name)}).sort().join("\n"))' \
          "$TMPDIR/vitest.json" > "$TMPDIR/ran.txt"

        find test -name '*.test.ts' -type f | sort > "$TMPDIR/ondisk.txt"

        if ! diff -u --label "on disk" --label "actually ran" "$TMPDIR/ondisk.txt" "$TMPDIR/ran.txt"; then
          echo "" >&2
          echo "GATE FAILURE: the *.test.ts files on disk are not the files vitest ran." >&2
          echo "  A '-' line is a file that EXISTS but was NOT RUN -- silently excluded" >&2
          echo "    by the include pattern in assets/opencode/plugins/vitest.config.ts." >&2
          echo "    That is the whole defect this check was added to end." >&2
          echo "  A '+' line is a file vitest ran that this check did not expect --" >&2
          echo "    most likely the on-disk glob above needs widening, not the config." >&2
          exit 1
        fi
        touch $out
      '';

      # The bun half (test/*.spec.ts). Needs no node_modules: that suite's
      # import graph is closed over relative + node: + bun: specifiers only.
      #
      # The glob is EXPLICIT rather than a bare `bun test` because bun's default
      # matcher also picks up the *.test.ts files, which import vitest and fail
      # under it (measured: 43 failures, 4 errors). Globbing is also what makes
      # a newly added *.spec.ts run automatically -- execution is enumeration.
      plugin-bun = devboxPkgs.runCommand "plugin-bun-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.bun devboxPkgs.gnugrep devboxPkgs.gnused devboxPkgs.coreutils ];
      } ''
        cp -r --no-preserve=mode,ownership ${self} ./repo
        cd ./repo/assets/opencode/plugins

        # Seed a REAL-looking overlay dir. test/oc-session-list.spec.ts has a
        # tripwire asserting the live overlay directory is not touched by the
        # suite; with an empty HOME it compares [] to [] and passes having
        # tested nothing.
        #
        # The sentinel must be GC-ELIGIBLE or the seeding is decoration. An
        # arbitrary blob (say {"sentinel":true}) is skipped by runOrphanGc at
        # oc-session-list-state.ts:205 for want of numeric pid/heartbeat, so it
        # survives even a GC aimed straight at this directory -- i.e. it stays
        # green through the exact disaster the tripwire exists to catch
        # (measured). A dead pid plus an epoch heartbeat makes it collectable,
        # so a mispointed GC deletes it and both this check and the tripwire go
        # red.
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME/.local/share/opencode/session-state.d"
        echo '{"version":1,"serveId":"sentinel","pid":999999,"heartbeat":0,"directory":"/sentinel","sessions":{}}' \
          > "$HOME/.local/share/opencode/session-state.d/sentinel.json"

        n=0
        for f in test/*.spec.ts; do
          echo "== bun test $f =="
          bun test "$f" 2>&1 | tee "$TMPDIR/bun-out.txt"
          grep -qE '^ *[1-9][0-9]* pass' "$TMPDIR/bun-out.txt" \
            || { echo "GATE FAILURE: $f reported no passing tests." >&2; exit 1; }
          grep -qE '^ *0 fail' "$TMPDIR/bun-out.txt" \
            || { echo "GATE FAILURE: $f reported failures." >&2; exit 1; }

          # Assertion count is pinned: a suite whose assertions are deleted or
          # early-returned would still pass the pass/fail/skip gate above.
          expects=$(sed -nE 's/^ *([0-9]+) expect\(\) calls.*/\1/p' "$TMPDIR/bun-out.txt" | head -1)
          expects=''${expects:-0}
          case "$f" in
            test/oc-session-list.spec.ts)
              expected_expects=386
              expected_skips=1
              ;;
            test/oc-session-list-goose.spec.ts)
              expected_expects=77
              expected_skips=0
              ;;
            *)
              echo "GATE FAILURE: unrecognised spec file $f has no pinned expect() count in flake.nix." >&2
              echo "Register it in the case block with its measured expect() call count." >&2
              exit 1
              ;;
          esac
          if [ "$expects" -ne "$expected_expects" ]; then
            echo "GATE FAILURE: $f reported $expects expect() call(s); exactly $expected_expects is expected." >&2
            echo "If you added or removed assertions, update this pin with the measured count." >&2
            exit 1
          fi

          # Skips are counted, not ignored -- same reasoning as the vitest gate.
          # The count is pinned PER FILE in the case block above. oc-session-list.spec.ts
          # expects EXACTLY ONE, a known, reviewed degradation: the
          # "against the REAL routing DB" case, which
          # needs a live pigeon daemon DB under $HOME and can never run in a
          # sandbox. It is marked `it.skipIf` rather than early-returning so it
          # lands in this count instead of masquerading as a pass.
          #
          # Deterministic here because HOME is the sandbox's, so the real DBs are
          # always absent. A SECOND skip appearing means someone silenced a test
          # that could have run; make that a decision, not a default.
          skips=$(sed -nE 's/^ *([0-9]+) skip.*/\1/p' "$TMPDIR/bun-out.txt" | head -1)
          skips=''${skips:-0}
          if [ "$skips" -ne "$expected_skips" ]; then
            echo "GATE FAILURE: $f reported $skips skipped test(s); exactly $expected_skips is expected" >&2
            echo "(oc-session-list.spec.ts: the REAL-routing-DB case). A new skip is a coverage loss that must be" >&2
            echo "reviewed -- justify it here or un-skip the test." >&2
            exit 1
          fi
          n=$((n + 1))
        done

        if [ "$n" -eq 0 ]; then
          echo "GATE FAILURE: no test/*.spec.ts matched, so this check ran nothing." >&2
          exit 1
        fi

        # The tripwire above is only meaningful while its subject exists.
        [ -f "$HOME/.local/share/opencode/session-state.d/sentinel.json" ] \
          || { echo "GATE FAILURE: the suite deleted the sentinel overlay file." >&2; exit 1; }

        echo "bun: $n spec file(s) executed"
        touch $out
      '';

      # The BUILT ARTIFACT (pkgs/oc-session-list/test.sh stages 3-4).
      #
      # That script sat unrun despite its derivation setting doCheck = true --
      # the checkPhase only ran `--help`. It is the sole coverage of the nix-built
      # binary: recursive-CTE root resolution over a 3-level session tree,
      # archived-session exclusion, and the S3 nodata-vs-idle distinction whose
      # absence made the 2026-08-01 outage look normal for ~9 hours.
      #
      # The binary is injected via OC_SESSION_LIST_BIN (same fixture-injection
      # shape as store-prefix above) because the script otherwise runs `nix build`
      # on itself, which a build sandbox cannot do. A side effect worth naming:
      # this is the first time oc-session-list is BUILT in CI rather than merely
      # evaluated.
      # oc-context's suite: hermetic (stdlib unittest, temp sqlite fixtures, no
      # network -- the model catalog is injected via --models-json/--no-server),
      # so it runs as a plain check rather than needing a workflow step.
      #
      # A `checks.*` entry rather than leaning on pkgs/oc-context's checkPhase,
      # because test-unwired-tests.sh deliberately does not accept checkPhase as
      # evidence -- see the oc-session-list story in its header.
      # agent-model-signature's suite: hermetic stdlib unittest over temp sqlite
      # fixtures, wired here so test-unwired-tests.sh and CI verify it directly.
      agent-model-signature = devboxPkgs.runCommand "agent-model-signature-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
      } ''
        python3 ${self}/pkgs/agent-model-signature/test_agent_model_signature.py 2>&1 | tee "$TMPDIR/out.txt"
        grep -qE '^Ran [0-9]+ tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: agent-model-signature suite did not print a 'Ran N tests' summary." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: agent-model-signature suite did not finish OK." >&2
          exit 1
        }
        touch $out
      '';

      oc-context = devboxPkgs.runCommand "oc-context-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
      } ''
        python3 ${self}/pkgs/oc-context/test_oc_context.py 2>&1 | tee "$TMPDIR/out.txt"

        # Assert the assertions RAN. `unittest.main` exits 0 on a suite that
        # collected nothing, which is exactly the vacuously-green failure the
        # reachability guard exists to prevent.
        grep -qE '^Ran [0-9]+ tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: no tests were collected." >&2
          exit 1
        }
        grep -qE '^Ran ([3-9][0-9]|[0-9]{3,}) tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: fewer than 30 tests ran; the suite was gutted." >&2
          exit 1
        }
        touch $out
      '';

      # oc-search's suite: same shape and same reasoning as oc-context above --
      # hermetic stdlib unittest over temp sqlite fixtures, wired here rather
      # than relying on pkgs/oc-search's checkPhase.
      #
      # The gate is set at 30 because the load-bearing test
      # (test_index_matches_scan_for_every_substring, >1000 substrings checked
      # three ways) is a single test method: a suite that silently lost it
      # would still "Ran N tests". The floor catches wholesale gutting; the
      # equivalence assertion inside the suite catches the subtle case.
      oc-search = devboxPkgs.runCommand "oc-search-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
      } ''
        python3 ${self}/pkgs/oc-search/test_oc_search.py 2>&1 | tee "$TMPDIR/out.txt"

        grep -qE '^Ran [0-9]+ tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: no tests were collected." >&2
          exit 1
        }
        grep -qE '^Ran ([3-9][0-9]|[0-9]{3,}) tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: fewer than 30 tests ran; the suite was gutted." >&2
          exit 1
        }
        touch $out
      '';

      # monitor-rollout.py's suite: hermetic (stdlib unittest, `run_cmd`
      # replaced by a fixture cluster -- no kubectl, no gh, no network).
      #
      # Wired the moment the suite was written, rather than after the fact: the
      # script is deployed to ~/.agents/skills by home-manager and is
      # what lgtm's rollout watcher shells out to (LGTM_ROLLOUT_SCRIPT), so a
      # regression here is invisible until a merge silently ages out at the
      # watcher's 30h horizon -- which is exactly how the bug it fixes was
      # found, 30 hours late.
      #
      # The count is PINNED, following checks.oc-cost-tests: the load-bearing
      # tests are the two DIRECTIONS of the revision judgement (a stale status
      # tag must not hold a finished rollout open; a matching status tag must
      # not pass an old-revision pod), and losing either one still prints "OK".
      #
      # 18 -> 21 on 2026-09-16 with the restart-spike readiness gate, which
      # added the same two-directions pair for the wedge predicate (a healthy
      # pod that restarted earlier is NOT a wedge; an unready one with the same
      # count still is) plus the sidecar-naming case. Losing either direction
      # there prints "OK" too.
      #
      # 27 -> 34 on 2026-12-01 with the persistent full-SHA lookup cache
      # (PersistentLookupCache): the rollout sweep's repeated lookups were
      # emptying the GitHub REST quota hourly, and a lost "served from disk"
      # test would bring that back while still printing "OK".
      #
      # 34 -> 36 on 2026-12-01 (StillRollingMessage): exit 3 must not tell the
      # caller to re-invoke in a loop (lgtm-0q1b.53).
      monitor-rollout = devboxPkgs.runCommand "monitor-rollout-tests" {
        nativeBuildInputs = [ devboxPkgs.python3 devboxPkgs.gnugrep ];
      } ''
        # pipefail so an import error or a crash fails HERE, with python's
        # traceback as the reason, instead of surviving `tee` and resurfacing
        # below as a confusing "expected Ran N tests".
        set -o pipefail
        # unittest writes its summary to STDERR, so 2>&1 is load-bearing here.
        python3 ${self}/assets/opencode/skills/monitoring-deployments/test_monitor_rollout.py 2>&1 \
          | tee "$TMPDIR/out.txt"

        grep -q '^Ran 36 tests' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: expected 'Ran 36 tests'. If you added or removed" >&2
          echo "tests deliberately, update the count here in the same commit." >&2
          exit 1
        }
        grep -q '^OK$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: monitor-rollout suite did not report OK." >&2
          exit 1
        }
        touch $out
      '';

      oc-session-list-bin = devboxPkgs.runCommand "oc-session-list-bin-tests" {
        nativeBuildInputs = [ devboxPkgs.bash devboxPkgs.bun devboxPkgs.gnugrep ];
        OC_SESSION_LIST_BIN = "${(localPkgsFor devboxSystem).oc-session-list}/bin/oc-session-list";
      } ''
        cd ${self}
        bash pkgs/oc-session-list/test.sh 2>&1 | tee "$TMPDIR/out.txt"

        # Assert the assertions RAN. The env var above skips stages 1-2 by
        # design, and a future edit that widened that skip would otherwise leave
        # this check green over nothing -- the store-prefix lesson.
        grep -q '^PASS: --with-state distinguishes nodata' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: the nodata-vs-idle assertion did not run." >&2
          exit 1
        }
        grep -q '^PASS: --ids resolves child->root' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: the --ids stage did not run." >&2
          exit 1
        }
        grep -q '^PASS: --with-state merges goose sessions from honk' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: the goose stage did not run." >&2
          exit 1
        }
        grep -q '^ALL PASS (oc-session-list)' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: the suite did not reach its final ALL PASS line." >&2
          exit 1
        }
        touch $out
      '';

      # workstation-pscu. pkgs/oc-auto-attach/test-project-key.sh is a 120-assertion
      # suite covering project_key/window_name derivation, pool-aware serve
      # resolution, the tmux window/session name collision that once leaked
      # `main`'s panes into confined sessions, and an `nvim -l` unit test of the
      # pre/post-settle discriminator. Until this check existed it ran NOWHERE:
      # pkgs/oc-auto-attach/default.nix sets no doCheck/checkPhase and CI runs
      # only `nix flake check`. Every assertion in it was inert from the day it
      # was written -- the same failure flake.nix documents for the opacity guard
      # a few hundred lines above, and the reason assets/nvim/test-session-switcher.sh
      # exists as a separate file rather than an extension of that suite.
      #
      # THE TOOL LIST IS THE CHECK. jq, tmux, neovim and the oc-auto-attach
      # package are not conveniences: each gates a block that SKIPs when its tool
      # is absent. Measured on a stripped PATH, the suite dropped 20 of its 71
      # assertions -- every tmux, lua and production-artifact assertion it has --
      # and still printed a triumphant final line and exited 0. Removing an entry
      # here does not fail this check; it silently empties it. That is why the
      # script hard-fails on a missing tool when NIX_BUILD_TOP is set, and why
      # the gates below assert the COUNT rather than the exit status.
      oc-auto-attach = devboxPkgs.runCommand "oc-auto-attach-tests" {
        nativeBuildInputs = [
          devboxPkgs.bash
          devboxPkgs.jq
          devboxPkgs.tmux
          devboxPkgs.neovim
          devboxPkgs.gnugrep
          (localPkgsFor devboxSystem).oc-auto-attach
        ];
        # Positive control: this runner promises every tool above, so a missing
        # one is a mis-wired check and must be fatal rather than a SKIP. The
        # suite deliberately does NOT infer this from NIX_BUILD_TOP -- nix-shell
        # exports that too (measured), which would hard-fail developers.
        OC_AA_REQUIRE_ALL_TOOLS = "1";
      } ''
        # Deliberately NOT `cd ${self}`. The suite derives its own repo root from
        # BASH_SOURCE, and running it from a neutral cwd is what proves that: the
        # nvim harness used to `loadfile` a path relative to the caller's cwd, so
        # it passed from the repo root and failed from anywhere else. A check
        # that cd'd to the repo root first would have been green over that bug.
        cd "$TMPDIR"
        bash ${self}/pkgs/oc-auto-attach/test-project-key.sh 2>&1 | tee "$TMPDIR/out.txt"

        # Assert the assertions RAN, not merely that the script exited 0 -- the
        # store-prefix / oc-session-list-bin lesson. The count is the gate: any
        # block that goes dark changes it.
        grep -q '^ALL PASS (oc-auto-attach): 120 assertions' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: the suite did not report its full 120-assertion tally." >&2
          echo "If you deliberately changed coverage, update EXPECTED_ASSERTIONS in" >&2
          echo "pkgs/oc-auto-attach/test-project-key.sh and this gate together." >&2
          exit 1
        }

        # Belt and braces: SKIP must be unreachable in the sandbox. If this ever
        # matches, a tool vanished from nativeBuildInputs and the suite quietly
        # shrank -- the exact regression this check was created to end.
        if grep -q '^SKIP' "$TMPDIR/out.txt"; then
          echo "GATE FAILURE: a block SKIPped inside the Nix build:" >&2
          grep '^SKIP' "$TMPDIR/out.txt" >&2
          exit 1
        fi

        # Name the two assertions that are worthless if they go dark and cheap to
        # lose: the tmux collision regression (needs a real tmux server in the
        # sandbox) and the nvim -l lua harness (needs a writable HOME).
        grep -q '^PASS  list_session_panes: ignores same-named window in another session' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: the tmux window/session collision regression did not run." >&2
          exit 1
        }
        grep -q '^PASS  lua module unit test via nvim -l' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: the nvim -l lua unit test did not run." >&2
          exit 1
        }
        touch $out
      '';

      # Hermetic unit + loopback HTTP/WebSocket integration tests for
      # pkgs/cdp-focus-proxy (CDP focus-filtering proxy for Chrome-Agent).
      cdp-focus-proxy-tests = devboxPkgs.runCommand "cdp-focus-proxy-tests" {
        nativeBuildInputs = [ devboxPkgs.bun devboxPkgs.gnugrep ];
      } ''
        cd ${self}
        bun pkgs/cdp-focus-proxy/proxy.test.ts 2>&1 | tee "$TMPDIR/out.txt"
        grep -q '^29/29 PASS$' "$TMPDIR/out.txt" || {
          echo "GATE FAILURE: cdp-focus-proxy suite did not report 29/29 PASS." >&2
          exit 1
        }
        touch $out
      '';
    };

    # Build-level gate for the Mac, realised by `nix flake check` when it runs
    # ON the Mac (nix only builds checks for the current system; the CI leg
    # skips these and relies on mac-*-eval above). Run cfp-prefetch-darwin
    # first: home-mac contains the private claude-failover-proxy asset.
    checks.${darwinSystem} = {
      home-mac = self.homeConfigurations.${mac.hostname}.activationPackage;
      darwin-system = self.darwinConfigurations.${mac.hostname}.system;
    };

    # NixOS system configuration
    nixosConfigurations.devbox = nixpkgs.lib.nixosSystem {
      system = devboxSystem;
      # em-ci.nix: github-runner from unstable (the stable pin is too old for
      # GitHub's 30-day runner policy) and the same devenv dev uses.
      specialArgs = {
        inherit (inputs) nixpkgs-unstable;
        devenvPkg = devenv.packages.${devboxSystem}.devenv;
      };
      modules = [
        { nixpkgs.overlays = [ cloudflaredOverlay ]; }
        disko.nixosModules.disko
        sops-nix.nixosModules.sops
        ./hosts/devbox/configuration.nix
        ./modules/goose-current.nix
        ./modules/goose-cutover.nix
        ./modules/cfp-prefetch.nix
        ./hosts/devbox/hardware.nix
        ./hosts/devbox/disko.nix
        ./hosts/devbox/em-ci.nix
        ./hosts/devbox/em-alerts.nix
        ./hosts/devbox/em-ci-monitor.nix
        ./hosts/devbox/em-ci-failover.nix
        ./hosts/devbox/em-stack-monitor.nix
        ./hosts/devbox/nix-gc-floor.nix
        ./hosts/devbox/credo-diff-sweep.nix
        ./hosts/devbox/em-history-shell.nix
      ];
    };

    # NixOS system configuration for GCP ARM devbox
    nixosConfigurations.cloudbox = nixpkgs.lib.nixosSystem {
      system = devboxSystem;  # aarch64-linux (same as devbox)
      # em-ci.nix: as for devbox.
      specialArgs = {
        inherit (inputs) nixpkgs-unstable;
        devenvPkg = devenv.packages.${devboxSystem}.devenv;
      };
      modules = [
        disko.nixosModules.disko
        sops-nix.nixosModules.sops
        ./hosts/cloudbox/configuration.nix
        ./modules/goose-current.nix
        ./modules/cfp-prefetch.nix
        ./hosts/cloudbox/hardware.nix
        ./hosts/cloudbox/disko.nix
        ./hosts/cloudbox/lgtm-mono-network.nix
        ./hosts/cloudbox/lgtm-mono.nix
        ./hosts/cloudbox/private-ci.nix
        ./hosts/cloudbox/nix-gc-floor.nix
        ./hosts/cloudbox/em-ci.nix
      ];
    };

    # NixOS system configuration for the physical x86_64 gaming PC (headless
    # Sunshine streaming host). The flake's only x86_64-linux output: CI runs
    # on aarch64, so this is evaluated by `nix flake check` but never built
    # there (build it on the box itself). devenvPkg for x86_64 needs
    # import-from-derivation of an x86_64-only drv (cabal2nix-cachix,
    # preferLocalBuild, allowSubstitutes=false), so evaluating gamebox on
    # aarch64 requires `--option always-allow-substitutes true` with
    # devenv.cachix.org as a substituter; CI sets it — see ci.yml.
    nixosConfigurations.gamebox = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      specialArgs = {
        inherit (inputs) nixpkgs-unstable;
        devenvPkg = devenv.packages."x86_64-linux".devenv;
      };
      modules = [
        disko.nixosModules.disko
        sops-nix.nixosModules.sops
        ./hosts/gamebox/configuration.nix
        ./hosts/gamebox/hardware.nix
        ./hosts/gamebox/disko.nix
        ./hosts/gamebox/streaming.nix
        ./hosts/gamebox/em-ci.nix
        ./hosts/gamebox/tc-fallback-proxy.nix
      ];
    };

    # Home-manager configuration (standalone for fast iteration on devbox)
    homeConfigurations.dev = home-manager.lib.homeManagerConfiguration {
      pkgs = devboxPkgs;
      modules = [
        sops-nix.homeManagerModules.sops
        ./users/dev/home.nix
      ];
      extraSpecialArgs = {
        inherit self;
        localPkgs = localPkgsFor devboxSystem;
        devenvPkg = devenv.packages.${devboxSystem}.devenv;
        honkPkg = honk.packages.${devboxSystem}.honkd;
        assetsPath = ./assets;
        projects = projectsFor "devbox";
        isLinux = true;
        isDarwin = false;
        isDevbox = true;
        isCloudbox = false;
      };
    };

    # Home-manager configuration for GCP ARM devbox (standalone)
    homeConfigurations.cloudbox = home-manager.lib.homeManagerConfiguration {
      pkgs = devboxPkgs;  # aarch64-linux (same as devbox)
      modules = [
        sops-nix.homeManagerModules.sops
        ./users/dev/home.nix
      ];
      extraSpecialArgs = {
        inherit self;
        localPkgs = localPkgsFor devboxSystem;
        devenvPkg = devenv.packages.${devboxSystem}.devenv;
        honkPkg = honk.packages.${devboxSystem}.honkd;
        assetsPath = ./assets;
        projects = projectsFor "cloudbox";
        isLinux = true;
        isDarwin = false;
        isDevbox = false;
        isCloudbox = true;
      };
    };

    # Home-manager configuration for the Mac (standalone).
    #
    # Standalone, NOT a nix-darwin module, so that user-level changes deploy
    # with no root: `home-switch` (pkgs/home-switch). This Mac is losing local
    # admin; after that, root exists only inside a short Admin By Request
    # window, and a module-mode home-manager would have put every dotfile,
    # skill, plugin and launchd-agent change behind that window.
    #
    # Named after the darwinConfiguration (not the username, which contains a
    # dot and would need quoting in every flake ref).
    #
    # pkgs is darwinHomePkgs, not pkgsFor: it must stay identical to the darwin
    # system's package set (see darwinHomePkgs above). The migration off the
    # module and its rollback are in
    # docs/plans/2026-10-30-mac-standalone-home-manager.md.
    homeConfigurations.${mac.hostname} = home-manager.lib.homeManagerConfiguration {
      pkgs = darwinHomePkgs;
      modules = [
        sops-nix.homeManagerModules.sops
        ./users/dev/home.nix
        ({ lib, ... }: {
          home.username = lib.mkForce mac.username;
          home.homeDirectory = lib.mkForce mac.homeDir;
          home.stateVersion = lib.mkForce "25.11";
        })
      ];
      extraSpecialArgs = {
        localPkgs = localPkgsFor darwinSystem;
        devenvPkg = devenv.packages.${darwinSystem}.devenv;
        honkPkg = honk.packages.${darwinSystem}.honkd;
        assetsPath = ./assets;
        projects = projectsFor "darwin";
        isLinux = false;
        isDarwin = true;
        isDevbox = false;
        isCloudbox = false;
      };
    };

    # Darwin (macOS) system configuration -- SYSTEM ONLY (nix.conf, /etc,
    # shells, login shell, nix-daemon, sudoers, nix-gc). Home-manager is
    # deliberately NOT imported here any more: two owners of one home profile
    # would fight over the same files, launchd agents and generation gcroot.
    # The user side is homeConfigurations.${mac.hostname} above.
    darwinConfigurations.${mac.hostname} = nix-darwin.lib.darwinSystem {
      specialArgs = { inherit inputs mac; };
      modules = [
        { nixpkgs.overlays = [ cloudflaredOverlay ]; }
        ./hosts/Y0FMQX93RR-2/configuration.nix
      ];
    };
  };
}
