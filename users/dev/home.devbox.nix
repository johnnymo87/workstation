# Devbox-specific home-manager configuration
# Contains systemd services, sops secrets, and other devbox-only features
{ config, pkgs, lib, localPkgs, projects, isDevbox, assetsPath, honkPkg, ... }:

let
  # mn9r M5: serve-pool descriptor (single source of truth in serve-pool.nix).
  # devbox = K=2 on ports 4096/4097, serve-0 == :4096. routingDbPath is the file
  # BOTH the serves (OPENCODE_ROUTING_DB) and pigeon (PIGEON_DAEMON_DB_PATH) open
  # for the session-lease CAS (DM5-1). It is pigeon's EXISTING unified daemon DB
  # (the devbox pigeon system service's WorkingDirectory/data/pigeon-daemon.db
  # default — verified present on devbox), which holds pigeon's swarm/outbox
  # state AND the routing tables in ONE file; pointing both env vars at a fresh
  # path would orphan that state. pigeon already created the routing schema there
  # (checksum e5c8e409..., version 1), so serves boot-assert clean.
  servePool = (import ./serve-pool.nix).forHost.devbox;
  routingDbPath = "${config.home.homeDirectory}/projects/pigeon/packages/daemon/data/pigeon-daemon.db";
  # port -> OPENCODE_SERVE_ID lookup for the templated unit's ExecStart, where
  # the systemd instance specifier %i is the port. Generated from the same list
  # as PIGEON_SERVE_ENDPOINTS (devbox pigeon config) so serve-<i> can never drift
  # from endpoint i.
  serveIdCase = lib.concatStringsSep "\n" (lib.imap0
    (i: port: "          ${toString port}) export OPENCODE_SERVE_ID=serve-${toString i} ;;")
    servePool.ports);
  # frontdoor devbox convergence: the opaque single-port reverse proxy for the
  # serve pool (docs/plans/2026-07-12-serve-reverse-proxy-plan.md §"devbox
  # convergence"). Same callPackage as the cloudbox host config, but wired as a
  # systemd.user service below (not a system service) because devbox's pool is a
  # USER target (K=2). This makes the shared home.base.nix FRONTDOOR_URL default
  # (http://127.0.0.1:4700) correct on devbox — before this, devbox was a
  # doorless host whose clients pointed at a :4700 that never existed.
  opencode-frontdoor = pkgs.callPackage ../../pkgs/opencode-frontdoor { };
  # Shared canary alert helper (pigeon /alert -> Slack #alerts), same package cloudbox
  # uses. Devbox shipped the frontdoor drift DETECTION half but never the
  # ESCALATION half, so on 2026-07-29/30 it reproduced cloudbox's 2026-07-24
  # incident beat for beat: the canary logged "version drift" 1363 times across
  # ~23h while a stale front door 404'd every session-scoped question/permission
  # request, blocking sessions on unanswerable questions. Nobody reads the
  # journal; the fix is to make the door's staleness page a human.
  driftAlert = pkgs.callPackage ../../pkgs/opencode-drift-alert { };
  # The plugin-load canary's logic + leg B body, shared verbatim with cloudbox.
  # Bead workstation-fg2w: devbox had NO plugin-load detector at all, while the
  # founding 32h-silent incident (2026-07-30) happened HERE. Sourced, not forked.
  opencode-plugin-canary-sh = pkgs.callPackage ../../pkgs/opencode-plugin-canary-sh { };
  # workstation-g3iy: JS-level stack capture for wedged serves. The pool units
  # run with BUN_INSPECT listening on 127.0.0.1:1<port> (14096/14097); this
  # client connects, enables the JSC debugger, and pause/capture/resumes N
  # times. JSC delivers Debugger.pause via VMTraps, which interrupt even a
  # JIT'd busy-loop, so a frozen main thread yields real functionName@file:line
  # frames — the one thing eu-stack cannot give us (the bun binary's symtab is
  # stripped, so native stacks are anonymous JIT addresses). Verified live
  # 2026-07-03 against a booting serve on :4098. NOTE: deliberately written
  # without JS template literals — backtick-dollar-brace would collide with
  # Nix '' escaping and is easy to get subtly wrong.
  inspectorPauseStacks = pkgs.writeText "inspector-pause-stacks.mjs" ''
    const wsUrl = process.argv[2];
    const N = parseInt(process.argv[3] || "3", 10);
    const INT = parseInt(process.argv[4] || "1000", 10);
    // Global cap 240s: during a live wedge (2026-07-03 21:02Z) Debugger.enable
    // took >60s to land — inspector dispatch waits for a VM checkpoint on the
    // burning main thread — but DID land mid-burn and the subsequent pauses
    // captured the burn (shift/processTicksAndRejections tick-queue drain).
    // The old 45s global / 10s per-command windows missed it entirely.
    setTimeout(function () { console.log("GLOBAL TIMEOUT"); process.exit(3); }, 240000);
    const scripts = new Map();
    let id = 0;
    const pending = new Map();
    const ws = new WebSocket(wsUrl);
    function send(method, params) {
      return new Promise(function (resolve, reject) {
        const msgId = ++id;
        pending.set(msgId, { resolve: resolve, reject: reject });
        ws.send(JSON.stringify({ id: msgId, method: method, params: params || {} }));
        setTimeout(function () {
          if (pending.has(msgId)) { pending.delete(msgId); reject(new Error("timeout " + method)); }
        }, 180000);
      });
    }
    let pausedResolve = null;
    ws.onmessage = function (ev) {
      const m = JSON.parse(ev.data);
      if (m.id && pending.has(m.id)) {
        const p = pending.get(m.id);
        pending.delete(m.id);
        if (m.error) p.reject(new Error(JSON.stringify(m.error)));
        else p.resolve(m.result);
        return;
      }
      if (m.method === "Debugger.scriptParsed") {
        scripts.set(m.params.scriptId, m.params.url || m.params.sourceURL || "<anon>");
      } else if (m.method === "Debugger.paused" && pausedResolve) {
        pausedResolve(m.params);
        pausedResolve = null;
      }
    };
    ws.onerror = function () { console.log("ws connect error"); process.exit(2); };
    await new Promise(function (resolve, reject) {
      ws.onopen = resolve;
      setTimeout(reject, 5000);
    }).catch(function () { console.log("ws open timeout"); process.exit(2); });
    // Full JSC remote-inspector handshake. Inspector.initialized is REQUIRED:
    // without it the backend accepts Debugger.pause but never delivers the
    // interrupt (observed live 2026-07-03: bare Debugger.enable -> pause
    // requests time out; with the handshake, pauses land).
    await send("Inspector.enable").catch(function () {});
    // The wedge-watcher keeps the Debugger domain enabled on this serve, so a
    // second enable is refused with "Debugger domain already enabled"
    // (workstation-mise: every 2026-11-03 js-stacks file was just that error).
    // The domain is shared, so sample anyway. Script URLs are only announced on
    // the first enable, so frames show script ids in that case.
    // HAZARD: when this client disconnects, Bun disables the shared Debugger
    // domain, and the watcher's later pauses time out (verified 2026-11-03).
    // The canary restarts the serve right after, so that is harmless there;
    // after a MANUAL run against a watched serve, restart
    // opencode-wedge-watcher@<port>.
    await send("Debugger.enable").catch(function (e) {
      if (String(e && e.message).indexOf("already enabled") < 0) throw e;
      console.log("Debugger already enabled by another client (wedge-watcher); sampling anyway");
    });
    await send("Debugger.setBreakpointsActive", { active: true }).catch(function () {});
    await send("Inspector.initialized").catch(function () {});
    for (let i = 0; i < N; i++) {
      try {
        const pausedP = new Promise(function (r) { pausedResolve = r; });
        await send("Debugger.pause");
        const paused = await Promise.race([
          pausedP,
          new Promise(function (_, rej) {
            setTimeout(function () { rej(new Error("pause-timeout")); }, 30000);
          }),
        ]);
        const frames = (paused.callFrames || []).map(function (f) {
          const loc = f.location || {};
          const url = scripts.get(loc.scriptId) || loc.scriptId;
          return (f.functionName || "<anon>") + " @ " + url + ":" + loc.lineNumber;
        });
        console.log("--- sample " + i + " " + new Date().toISOString());
        console.log(frames.slice(0, 30).join("\n") || "<no frames>");
        // Refused ("Must be paused") when the wedge-watcher has already resumed
        // the pause it saw broadcast; the sample above is still good.
        await send("Debugger.resume").catch(function () {});
      } catch (e) {
        console.log("--- sample " + i + " FAILED: " + e.message);
        try { await send("Debugger.resume"); } catch (e2) {}
      }
      await new Promise(function (r) { setTimeout(r, INT); });
    }
    process.exit(0);
  '';
  # workstation-g3iy wedge-watcher: the missing half of the js-stacks story.
  # Mid-wedge, inspector COMMAND DISPATCH (Inspector/Debugger.enable) needs
  # main-loop VM checkpoints and can block >12min — the canary's on-demand
  # inspectorPauseStacks client repeatedly arrived too late to name the
  # enqueuer. But Debugger.pause is delivered via VMTraps and interrupts even
  # a JIT'd busy-loop IF the Debugger domain was enabled BEFORE the burn
  # (proven live 2026-07-03 21:02Z and 22:06Z). So: one persistent client per
  # pool serve connects at serve start, completes the full handshake, and
  # idles with the debugger pre-enabled. It polls /global/health client-side;
  # on 2 consecutive fails (or a manual force-file, for end-to-end testing:
  # `touch /tmp/opencode-wedge-watcher/<port>.force`) it pause/samples/resumes
  # 10x and appends named frames to /tmp/opencode-wedge-watcher/. The serve
  # canary also drops that force file early in a failure streak and just
  # before its restart, and copies the resulting captures into its wedge dump
  # (workstation-mise). It skips its own inspector client while this watcher
  # is active.
  # Same constraints as inspectorPauseStacks: no JS template literals (Nix '' escaping), node
  # runtime (nixpkgs bun 1.3.3's WS client is broken against bun's inspector).
  wedgeWatcher = pkgs.writeText "opencode-wedge-watcher.mjs" ''
    import fs from "node:fs";
    const port = process.argv[2];
    if (!port) { console.log("usage: opencode-wedge-watcher.mjs <serve-port>"); process.exit(2); }
    const wsUrl = "ws://127.0.0.1:1" + port + "/debug";
    const healthUrl = "http://127.0.0.1:" + port + "/global/health";
    const OUT = "/tmp/opencode-wedge-watcher";
    const FORCE = OUT + "/" + port + ".force";
    const POLL_MS = 15000;
    const FAIL_THRESHOLD = 2;
    const SAMPLES = 10;
    const SAMPLE_GAP_MS = 1000;
    const COOLDOWN_MS = 60000;
    fs.mkdirSync(OUT, { recursive: true });
    function log(s) { console.log(new Date().toISOString() + " " + s); }

    const scripts = new Map();
    let id = 0;
    const pending = new Map();
    let pausedResolve = null;
    const ws = new WebSocket(wsUrl);
    ws.onmessage = function (ev) {
      const m = JSON.parse(ev.data);
      if (m.id && pending.has(m.id)) {
        const p = pending.get(m.id);
        pending.delete(m.id);
        if (m.error) p.reject(new Error(JSON.stringify(m.error)));
        else p.resolve(m.result);
        return;
      }
      if (m.method === "Debugger.scriptParsed") {
        scripts.set(m.params.scriptId, m.params.url || m.params.sourceURL || "<anon>");
      } else if (m.method === "Debugger.paused" && pausedResolve) {
        pausedResolve(m.params);
        pausedResolve = null;
      } else if (m.method === "Debugger.paused") {
        // Safety net: a pause that lands AFTER our per-sample timeout already
        // gave up would otherwise leave the serve frozen forever. Fire-and-
        // forget resume for any pause nobody is waiting on.
        try { ws.send(JSON.stringify({ id: ++id, method: "Debugger.resume", params: {} })); } catch (e) {}
      }
    };
    ws.onerror = function () { log("ws error; exiting for systemd restart"); process.exit(1); };
    ws.onclose = function () { log("ws closed (serve restarted?); exiting for systemd restart"); process.exit(1); };
    function send(method, params, timeoutMs) {
      return new Promise(function (resolve, reject) {
        const msgId = ++id;
        pending.set(msgId, { resolve: resolve, reject: reject });
        ws.send(JSON.stringify({ id: msgId, method: method, params: params || {} }));
        setTimeout(function () {
          if (pending.has(msgId)) { pending.delete(msgId); reject(new Error("timeout " + method)); }
        }, timeoutMs || 60000);
      });
    }
    await new Promise(function (resolve, reject) {
      ws.onopen = resolve;
      setTimeout(reject, 10000);
    }).catch(function () { log("ws open timeout"); process.exit(1); });
    // Full JSC handshake — Inspector.initialized is REQUIRED or pauses are
    // accepted but never delivered (observed live 2026-07-03).
    await send("Inspector.enable").catch(function () {});
    await send("Debugger.enable");
    await send("Debugger.setBreakpointsActive", { active: true }).catch(function () {});
    // Async stack traces: THE enqueuer-naming lever. During a tick-queue
    // drain every pause lands in shift/processTicksAndRejections (checkpoint
    // bias, proven on healthy serves too); the sync stack never names who
    // ENQUEUED the microtask being drained. JSC records async parent chains
    // at schedule time when this is enabled — which is why it must be armed
    // pre-burn by this persistent watcher.
    await send("Debugger.setAsyncStackTraceDepth", { depth: 32 }).catch(function (e) { log("asyncDepth unsupported: " + e.message); });
    await send("Inspector.initialized").catch(function () {});
    log("debugger pre-enabled on " + wsUrl + "; polling " + healthUrl + " every " + POLL_MS + "ms");

    function fmtFrame(f) {
      const loc = f.location || f;
      const url = scripts.get(loc.scriptId) || f.url || loc.scriptId;
      const line = loc.lineNumber !== undefined ? loc.lineNumber : "?";
      const col = loc.columnNumber !== undefined ? loc.columnNumber : "?";
      return (f.functionName || "<anon>") + " @ " + url + ":" + line + ":" + col;
    }
    function fmtPaused(paused) {
      const out = [];
      (paused.callFrames || []).slice(0, 40).forEach(function (f) { out.push(fmtFrame(f)); });
      // JSC async parent chain: paused.asyncStackTrace = { callFrames,
      // parentStackTrace } (recursively). Shape handled defensively.
      let ast = paused.asyncStackTrace;
      let hop = 0;
      while (ast && hop < 8) {
        out.push("  -- async parent " + hop + (ast.description ? " (" + ast.description + ")" : "") + " --");
        (ast.callFrames || []).slice(0, 12).forEach(function (f) { out.push("  " + fmtFrame(f)); });
        ast = ast.parentStackTrace || ast.parent;
        hop = hop + 1;
      }
      return out.join("\n") || "<no frames>";
    }

    async function healthy() {
      try {
        const res = await fetch(healthUrl, { signal: AbortSignal.timeout(3000) });
        return res.ok;
      } catch (e) { return false; }
    }

    async function capture(reason) {
      const ts = new Date().toISOString().replace(/[:.]/g, "-");
      const file = OUT + "/" + port + "-" + ts + ".stacks";
      fs.appendFileSync(file, "wedge-watcher capture reason=" + reason + " port=" + port + "\n");
      log("CAPTURE (" + reason + ") -> " + file);
      for (let i = 0; i < SAMPLES; i++) {
        try {
          const pausedP = new Promise(function (r) { pausedResolve = r; });
          await send("Debugger.pause", {}, 30000);
          const paused = await Promise.race([
            pausedP,
            new Promise(function (_, rej) {
              setTimeout(function () { rej(new Error("pause-timeout")); }, 30000);
            }),
          ]);
          fs.appendFileSync(file, "--- sample " + i + " " + new Date().toISOString() + "\n"
            + fmtPaused(paused) + "\n");
        } catch (e) {
          fs.appendFileSync(file, "--- sample " + i + " FAILED: " + e.message + "\n");
        } finally {
          pausedResolve = null;
          try { await send("Debugger.resume", {}, 30000); } catch (e2) {}
        }
        await new Promise(function (r) { setTimeout(r, SAMPLE_GAP_MS); });
      }
      log("capture complete: " + file);
    }

    let fails = 0;
    let lastCapture = 0;
    while (true) {
      let force = false;
      try { force = fs.existsSync(FORCE); } catch (e) {}
      if (force) {
        try { fs.unlinkSync(FORCE); } catch (e) {}
        await capture("force-file");
      } else if (await healthy()) {
        fails = 0;
      } else {
        fails = fails + 1;
        log("health FAIL " + fails + "/" + FAIL_THRESHOLD);
        if (fails >= FAIL_THRESHOLD && Date.now() - lastCapture > COOLDOWN_MS) {
          lastCapture = Date.now();
          await capture("health-fail-x" + fails);
        }
      }
      await new Promise(function (r) { setTimeout(r, POLL_MS); });
    }
  '';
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
    # Dedicated key; its public half is authorized in hosts/gamebox.
    IdentityFile = "~/.ssh/id_ed25519_gamebox";
    IdentitiesOnly = true;
    ServerAliveInterval = 30;
  };

  # Constrain vitest worker count — default uses all cores, which starves
  # opencode sessions and devenv services when tests run in watch mode.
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

    # (CLAUDE_CODE_OAUTH_TOKEN was exported here until 2026-09-02. Removed: the
    # comment claimed the anthropic-auth plugin consumed it, and it does not --
    # zero references in the shipped dist, and on devbox the plugin runs in
    # shape-only mode with a dummy credential while TeamClaude owns the real
    # tokens. The one real consumer was an undeclared `npm i -g` Claude Code,
    # now uninstalled.)

    # Gemini API key, exported under both conventions from the one secret:
    # GOOGLE_GENERATIVE_AI_API_KEY is what the Vercel AI SDK (and so OpenCode's
    # @ai-sdk/google provider) reads; GEMINI_API_KEY is what Google's
    # google-genai Python SDK reads by default. Mirrors the pair in
    # assets/opencode/plugins/shell-env.ts so interactive shells and OpenCode
    # bash tool calls agree.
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
    # TYPESAFE_API_KEY by default. Mirrors the row in shell-env.ts.
    if [ -r /run/secrets/typesafe_api_key ]; then
      export TYPESAFE_API_KEY="$(cat /run/secrets/typesafe_api_key)"
    fi

    # Hetzner Cloud API token; the hcloud CLI reads HCLOUD_TOKEN. Mirrors the
    # row in shell-env.ts.
    if [ -r /run/secrets/hcloud_token ]; then
      export HCLOUD_TOKEN="$(cat /run/secrets/hcloud_token)"
    fi

    # OpenAI API key (for tec-codex embeddings via text-embedding-3-small)
    if [ -r /run/secrets/openai_api_key ]; then
      export OPENAI_API_KEY="$(cat /run/secrets/openai_api_key)"
    fi

    # Enable Exa AI-backed websearch and codesearch tools in OpenCode.
    # These call mcp.exa.ai with no API key (free tier). If rate-limited (429),
    # obtain a free key at exa.ai and set OPENCODE_ENABLE_EXA=https://mcp.exa.ai/mcp?exaApiKey=<key>
    export OPENCODE_ENABLE_EXA=1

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
      if [ ! -f "$HOME/.ssh/id_ed25519_github" ]; then
        echo "ERROR: GitHub SSH key not found at ~/.ssh/id_ed25519_github"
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
        # Fast-forward only (fail if diverged)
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

  # OpenCode headless serve POOL — K=2 templated user units (instance %i = port)
  # in the USER manager (user@1000.service), NOT system services. User-manager
  # placement is deliberate: sessions opencode spawns then live in a cgroup under
  # /user.slice/.../user@1000.service/..., so ~/projects/eternal-machinery/bin/
  # devenv-up takes its "Context B" branch (plain `systemd-run --user --scope`,
  # no `--machine=dev@.host`) and can place devenv into dev-daemons.slice. A
  # SYSTEM service cannot reach the dev@ user bus via `--machine=dev@.host` (it
  # fails with "Permission denied" / "Transport endpoint is not connected"),
  # which is why this lives here and not hosts/devbox/configuration.nix. Requires
  # linger (users.users.dev.linger = true in the devbox system config) so
  # user@1000.service is up at boot.
  #
  # mn9r M5: serve-0 binds 4096, the permanent anchor — clients create new
  # sessions on it and fall back to it, while M7 routes session-targeted traffic
  # to the owning serve via pigeon /route (opencode-launch/-send, reset-workspace,
  # opencode-llm-audit, my-podcasts, the chat /launch path). The hand-typed
  # `opencode attach` TUI still resolves :4096 directly (tracked in 7zr7); lgtm
  # run-mode is disabled. Setting OPENCODE_ROUTING_DB (Environment below)
  # activates the dormant M4 serve-side per-session lease CAS against pigeon's
  # routing DB. The cloudbox analog is the system templated `opencode-serve@` in
  # hosts/cloudbox/configuration.nix.
  systemd.user.services."opencode-serve@" = {
    Unit = {
      Description = "OpenCode headless serve (pool instance, port %i)";
      After = [ "network-online.target" ];
      Wants = [ "network-online.target" ];
      # M5.8/M6 fan-out: a target's Wants= does NOT propagate restart to its
      # units, so `systemctl --user restart opencode-serve-pool.target` alone is
      # a no-op on the serves. PartOf makes the target propagate stop/restart
      # down to every instance, so ONE target restart bounces all K serves (and
      # a target stop drains the pool). Start is still via the target's Wants=.
      PartOf = [ "opencode-serve-pool.target" ];
      # DM5-2: devbox pigeon is a SYSTEM unit, so this USER unit cannot order
      # After= it. A serve fails closed until pigeon has seeded the routing
      # schema (pigeon creates it when it inits the router); Restart=always
      # (below) just retries a too-early serve until the schema is up.
      # DM5-7: do NOT bounce the pool on routine `home-manager switch` (that
      # would kill all K serves + their live sessions). NixOS `restartIfChanged
      # = false` has no home-manager analog; sd-switch's X-SwitchMethod=keep-old
      # is the equivalent (honored by the default systemd.user.startServices=
      # sd-switch) — it leaves a running instance untouched on switch. Restarts
      # happen only via the explicit opencode-serve-pool.target fan-out (M5.8
      # hooks / M6 cutover).
      X-SwitchMethod = "keep-old";
    };
    Service = {
      Type = "simple";
      WorkingDirectory = config.home.homeDirectory;
      Environment = [
        "HOME=${config.home.homeDirectory}"
        "OPENCODE_ENABLE_EXA=1"
        # Raise opencode's default output-token cap from 32k to 64k to match
        # Anthropic's recommendation for high-effort Opus runs. The
        # home.sessionVariables entry in home.base.nix only covers interactive
        # shells; a systemd service needs it set explicitly.
        "OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX=65536"
        # Claude Code version the anthropic-auth plugin reports; without it
        # claude-fable-5-2 (oracle-fable, adversarial-reviewer-fable) 400s and
        # shows as an empty turn. See the file for why, and why it is tied to
        # one plugin pin. Process env, so a serve picks it up only on restart.
        "ANTHROPIC_CLAUDE_CODE_VERSION=${(import ./claude-code-version-override.nix).version}"
        # mn9r M2: pin opencode.db to one absolute file (see home.base.nix
        # sessionVariables for full rationale). Required by the K-serve pool —
        # every serve must share one DB. A user service does not source
        # ~/.profile, so the sessionVariables copy doesn't reach it.
        "OPENCODE_DB=${config.home.homeDirectory}/.local/share/opencode/opencode.db"
        "OPENCODE_DISABLE_CHANNEL_DB=1"
        # eternal-machinery's tests use the test-only Postgres (em-test-postgres.nix),
        # not the live stack's :5434. A user service does not source ~/.profile,
        # so the sessionVariables copy doesn't reach the bash tool's shells.
        "EM_TEST_PGPORT=5444"
        # mn9r M5/M4 activation: each serve runs the per-session lease CAS against
        # pigeon's routing DB (the SAME file as pigeon's PIGEON_DAEMON_DB_PATH,
        # DM5-1). Until this var was set the M4 serve-lease code in the binary
        # stayed dormant.
        "OPENCODE_ROUTING_DB=${routingDbPath}"
        # opencode shells out to git/gh/node/rg/etc.; a user service does not
        # inherit the interactive login PATH, so set it explicitly. Order mirrors
        # the previous system service's
        #   path = [ "/run/wrappers" config.system.path "/home/dev/.nix-profile" ];
        "PATH=/run/wrappers/bin:/run/current-system/sw/bin:${config.home.homeDirectory}/.nix-profile/bin"
        # workstation-g3iy: always-on JSC inspector endpoint (localhost-only,
        # port 1<serve-port> -> 14096/14097). Idle cost is one listening socket;
        # nothing slows down until a client connects AND enables the Debugger
        # domain. This is what lets the canary (and a human) extract NAMED JS
        # stacks from a wedged serve via inspectorPauseStacks — the 2026-07-03
        # location-boot burns were opaque JIT addresses without it. %i specifier
        # expansion works in Environment= for template units.
        "BUN_INSPECT=ws://127.0.0.1:1%i/debug"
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
        # REGISTRY PORT FENCE (bead pigeon-13p) -- see the long rationale in
        # hosts/cloudbox/configuration.nix. Exported so children inherit this slot's
        # DECLARED port; a throwaway `opencode serve` spawned from a session then
        # binds a different port and the serve refuses to claim the slot (exit 20).
        # Unset = unarmed, so the binary release and this rebuild can land in either
        # order.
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
        export GOOGLE_GENERATIVE_AI_API_KEY="$(cat /run/secrets/gemini_api_key)"
        exec ${config.home.homeDirectory}/.nix-profile/bin/opencode serve --port "$PORT" --hostname 127.0.0.1
      ''} %i";
      # DM5-5 (revised 2026-07-03, workstation-94g8): PER-INSTANCE memory cap.
      # MemoryHigh is deliberately ABSENT. The old 4G-high/5G-max split put the
      # serve in a 1G-wide "throttled but never killed" band: memory.high
      # reclaim clamps usage at the soft ceiling forever, so MemoryMax/OOM/
      # Restart=always never fire, and a serve pinned there can freeze its
      # main JS event loop for minutes (memory.high direct-reclaim penalty on
      # the allocating thread) while worker-thread heartbeats keep it looking
      # healthy — the 2026-07-03 :4096 wedge (SIGTERM timeout -> SIGKILL at
      # the nightly reset). See docs/investigations/2026-07-03-serve-4096-wedge.md.
      # With Max-only, a ballooned serve OOM-kills fast and Restart=always
      # recovers it in ~10s (sessions persist in the shared DB; TUIs reconnect).
      # Budget: 8G/serve, K=2 -> 16G worst case, inside the user-1000.slice
      # MemoryMax=20G (hosts/devbox/configuration.nix) on the 30G host.
      #
      # 8G, not 6G (2026-11-20, after :4096 was OOM-killed at 6G): devbox has no
      # per-command scopes yet (workstation-irga), so this cap holds the serve
      # (~2G heap after a few hours), its long-lived MCP/LSP children (~1-2G,
      # mostly swapped) AND every bash-tool command its sessions run. That left
      # ~2-3G for tools, and each of the five serve OOMs Nov 3-20 was a tool
      # burst on top of that baseline (`nix` evals of 1.5-5G, vitest, linkers).
      # Raising the cap was chosen over a third serve: a third serve pays the
      # baseline a third time and leaves each serve the same ~2-3G of burst room,
      # so the same single `nix flake check` still fills it. The user slice is
      # the aggregate bound either way (its anon was 8.6G of 20G on 2026-11-21;
      # the rest is reclaimable page cache).
      #
      # LIVE AT SWITCH despite keep-old: the user manager's daemon-reload
      # re-realizes cgroup limits on running units. That cuts both ways: a
      # revert that LOWERS this below a serve's current usage forces reclaim and
      # can OOM it on the spot, so roll back with OOMPolicy=continue still in
      # place (and, for the shell, `jq 'del(.shell)'` the runtime opencode.json,
      # which keeps unmanaged keys).
      MemoryMax = "8G";
      # OOMPolicy=continue, NOT systemd's default `stop` (2026-11-20). With
      # `stop`, ANY oom kill in this cgroup stops the unit, so a killed tool
      # command took the serve and every turn on it down with it: 3 of the 5
      # serve OOMs Nov 3-20 killed only a `nix` process and the serve still
      # died. With `continue` that is one failed tool call. If the serve itself
      # is the victim, its main process exits and Restart=always brings it back,
      # as before. Pairs with opencode's `shell` on devbox (goose-tool-shell,
      # users/dev/opencode-config.nix), which raises tool commands to adj 500 so
      # the kernel picks them over the serve at 200. Same shape as goose-serve
      # (hosts/devbox/configuration.nix). Guarded by the
      # devbox-serve-oom-shape flake check. Trade-off: when the hog is the
      # serve's own heap or an LSP, tools are killed instead of the serve being
      # recycled, until the nightly reset; nothing alerts on that yet
      # (follow-up bead workstation-cjpe).
      OOMPolicy = "continue";
      # OOM score adjustment: an OOM at a cgroup limit sizes adj points against
      # memory.max + swap (26G here, so 1 point = 26 MB). At 500 the serves
      # carried a 7.8G handicap against an adj-200 `systemd-run --user` job.
      # At 200 they tie with other user-manager services, and size decides.
      # Going to 0 (cloudbox's shape) waits on porting oc-scoped-shell to devbox
      # (follow-up "D").
      # NOTE: this unit and opencode-serve-pool.target are
      # X-SwitchMethod=keep-old, so the new adj only applies after an
      # explicit restart of opencode-serve-pool.target.
      OOMScoreAdjust = 200;
      Restart = "always";
      RestartSec = 10;
      # A wedged serve's SIGTERM handler is a JS-level process.once — a frozen
      # main loop provably never runs it (workstation-94g8), so waiting the
      # default 90s just stalls the nightly reset. 15s is generous for the
      # healthy graceful path (observed clean stops take 1-2s).
      TimeoutStopSec = 15;
    };
    # NOTE: no Install.WantedBy — a template unit cannot be enabled directly. The
    # opencode-serve-pool.target (below) Wants each instance and is itself
    # WantedBy default.target, so it pulls the K serves in on login/boot.
  };

  # mn9r M5: the serve-pool target. WantedBy default.target so the pool boots; it
  # Wants each templated instance (opencode-serve@<port>.service) so starting the
  # target pulls them all in, and PartOf on the instances (above) makes ONE
  # `systemctl --user restart opencode-serve-pool.target` fan out to all K (the
  # M5.8 restart-hook and M6 cutover both bounce the pool through this target).
  # keep-old keeps the target itself from being restarted on routine switches.
  systemd.user.targets.opencode-serve-pool = {
    Unit = {
      Description = "OpenCode serve pool (K warm serves on one opencode.db)";
      Wants = map (p: "opencode-serve@${toString p}.service") servePool.ports
        ++ map (p: "opencode-wedge-watcher@${toString p}.service") servePool.ports;
      X-SwitchMethod = "keep-old";
    };
    Install = {
      # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
      WantedBy = [ ];
    };
  };

  # workstation-g3iy: per-serve wedge-watcher (see wedgeWatcher in the let
  # block for the full rationale). Not BindsTo the serve: when the serve
  # restarts, the WS drops, the watcher exits(1), and Restart=always
  # reconnects it to the fresh serve — the reconnect loop IS the unit
  # restart loop. StartLimitIntervalSec=0 because a serve in crash-loop
  # backoff makes the watcher fail fast repeatedly by design.
  systemd.user.services."opencode-wedge-watcher@" = {
    Unit = {
      Description = "Pre-enabled JSC debugger wedge-watcher for opencode-serve@%i";
      After = [ "opencode-serve@%i.service" ];
      PartOf = [ "opencode-serve-pool.target" ];
      StartLimitIntervalSec = 0;
    };
    Service = {
      Type = "simple";
      ExecStart = "${pkgs.nodejs}/bin/node ${wedgeWatcher} %i";
      Restart = "always";
      RestartSec = 10;
      MemoryMax = "256M";
    };
  };

  # Serve-pool liveness canary (workstation-94g8, 2026-07-03 :4096 wedge).
  # A serve can be "alive but frozen": main JS event loop stalled (so
  # /global/health and even the JS-level SIGTERM handler are dead) while the
  # serve-lease worker-thread heartbeat keeps pigeon's health_state green and
  # Restart=always never fires (no OOM — see the MemoryMax-only rationale on
  # the serve unit above). Nothing watched for that state; the 2026-07-03
  # wedge sat invisible for >=93s until the nightly reset SIGKILLed it.
  # This timer probes each pool member's /global/health (3s timeout) and, if
  # that answers, a one-row session list (10s; catches a serve whose session-DB
  # routes hang while health answers) once a minute; after THRESHOLD
  # consecutive failures it dumps cheap owner-readable
  # forensics (/proc status/wchan/syscall + cgroup memory.*) to
  # /tmp/opencode-serve-canary/ and restarts that one instance. Design notes
  # in .agents/skills/monitoring-serve-pool/SKILL.md; full post-mortem in
  # docs/investigations/2026-07-03-serve-4096-wedge.md.
  systemd.user.services.opencode-serve-canary = {
    Unit.Description = "OpenCode serve pool liveness canary (restart wedged serves)";
    Service = {
      Type = "oneshot";
      ExecStart = "${pkgs.writeShellScript "opencode-serve-canary" ''
        set -u
        # User-service PATH is minimal (no coreutils/systemctl) — be explicit.
        # gawk: awk is NOT in coreutils (first live wedge lost utime/stime silently).
        # sudo: must be the system setuid wrapper (/run/wrappers/bin), NOT pkgs.sudo
        # from the store ("must be owned by uid 0" otherwise).
        export PATH=/run/wrappers/bin:${lib.makeBinPath [ pkgs.coreutils pkgs.systemd pkgs.util-linux pkgs.curl pkgs.elfutils pkgs.gawk ]}
        STATE=/tmp/opencode-serve-canary
        mkdir -p "$STATE"
        # workstation-g3iy: 7 (was 2) — the post-boot catalog/credential burn
        # runs ~5-6 min and COMPLETES, leaving a warm stable instance. A
        # threshold-2 (~2-3 min) restart kills the instance mid-burn, the TUI
        # reconnects, re-creates the instance, and re-triggers the burn =
        # restart<->burn thrash loop. 7 (~7-8 min) outlasts one clean burn
        # while still catching permanent wedges. Revert toward 2-3 once the
        # burn itself is fixed in the fork.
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

        # Half-wedge probe (2026-11-03, pigeon-0d7). /global/health can keep
        # answering while every route that reads the session DB hangs: :4096
        # sat like that for 2.5h after a memory-pressure event (health, /config
        # and /session/status in ms; GET /session and /session/<id> never
        # returned), seven turns froze and every launch timed out at create.
        # So each serve that answers health also gets a one-row session list on
        # its default instance (~5 ms healthy; 10 s cap). Only NO response
        # counts. Two guards keep this from becoming a restart storm:
        #  - A serve younger than DB_PROBE_GRACE_S is not DB-probed: the probe
        #    may be the request that creates its default instance, and instance
        #    creation is what re-triggers the post-boot burn (g3iy).
        #  - If EVERY DB-probed serve is stuck (and there are at least two),
        #    the cause is shared (the one opencode.db), a restart cannot fix it,
        #    and restarting the whole pool every few minutes is worse than the
        #    stall. Alert instead, and count nothing.
        # Done as a pre-pass so the second guard can see the whole pool before
        # any restart decision.
        DB_PROBE_GRACE_S=600
        declare -A DB_STUCK_OF=()
        DB_OK=0
        DB_BAD=0
        UP_S=$(awk '{printf "%d", $1}' /proc/uptime 2>/dev/null || echo 0)
        for PORT in ${lib.concatMapStringsSep " " toString servePool.ports}; do
          UNIT="opencode-serve@$PORT.service"
          [ "$(systemctl --user is-active "$UNIT")" = "active" ] || continue
          MONO_US=$(systemctl --user show "$UNIT" -p ActiveEnterTimestampMonotonic --value 2>/dev/null || echo 0)
          if [ -n "$MONO_US" ] && [ "$MONO_US" -gt 0 ] 2>/dev/null && \
             [ $(( UP_S - MONO_US / 1000000 )) -lt "$DB_PROBE_GRACE_S" ]; then
            continue
          fi
          curl -sf --max-time 3 --connect-timeout 3 \
               "http://127.0.0.1:$PORT/global/health" >/dev/null 2>&1 || continue
          DB_CODE=$(curl -s --max-time 10 --connect-timeout 3 -o /dev/null -w "%{http_code}" \
                      "http://127.0.0.1:$PORT/session?limit=1" 2>/dev/null)
          case "$DB_CODE" in
            ""|000) DB_STUCK_OF[$PORT]=1; DB_BAD=$((DB_BAD + 1)) ;;
            *) DB_OK=$((DB_OK + 1)) ;;
          esac
        done
        if [ "$DB_BAD" -ge 2 ] && [ "$DB_OK" -eq 0 ]; then
          echo "WARNING: every DB-probed serve ($DB_BAD) hangs on /session?limit=1 while answering /global/health; shared cause, NOT restarting"
          ${driftAlert} "$STATE/db-poolwide-alerted" "db-poolwide" "Every opencode serve on devbox answers /global/health but hangs on a one-row session list (GET /session?limit=1). The cause is shared (the one opencode.db: a lock, a stuck writer, the disk), so the serve canary is NOT restarting them. Check: journalctl --user -u opencode-serve-canary; lsof ~/.local/share/opencode/opencode.db*; cat /proc/locks" 900 14400
          DB_STUCK_OF=()
        elif [ "$DB_OK" -gt 0 ]; then
          # A serve answered the DB probe: genuinely resolved. (Not on a pass
          # that probed nothing, which would re-arm the alert for no reason.)
          rm -f "$STATE/db-poolwide-alerted"
        fi

        for PORT in ${lib.concatMapStringsSep " " toString servePool.ports}; do
          UNIT="opencode-serve@$PORT.service"
          FAILFILE="$STATE/$PORT.fails"
          # Marks the start of the current failure streak, so the dump can
          # collect the wedge-watcher captures taken during it (workstation-mise).
          SINCE="$STATE/$PORT.since"

          # Only police units that are supposed to be up. Intentional stops,
          # crash-loop backoff, etc. reset the counter.
          if [ "$(systemctl --user is-active "$UNIT")" != "active" ]; then
            rm -f "$FAILFILE" "$SINCE"
            continue
          fi

          PROBE=/global/health
          if curl -sf --max-time 3 --connect-timeout 3 \
               "http://127.0.0.1:$PORT/global/health" >/dev/null 2>&1; then
            # Health answered. Still a failure if the pre-pass found this
            # serve's session-DB routes hung (the half-wedge, above).
            if [ -n "''${DB_STUCK_OF[$PORT]:-}" ]; then
              PROBE="/session?limit=1 (health OK)"
            else
              rm -f "$FAILFILE" "$SINCE"
              continue
            fi
          fi

          FAILS=$(( $(cat "$FAILFILE" 2>/dev/null || echo 0) + 1 ))
          echo "$FAILS" > "$FAILFILE"
          echo "WARNING: $UNIT failed $PROBE ($FAILS/$THRESHOLD consecutive)"
          # Ask the wedge-watcher for JS stacks early in the streak and again
          # just before the restart (workstation-mise). Its debugger is already
          # enabled, which is what makes a capture land on a burning serve
          # (Debugger.enable itself can take >60 s there). Its own trigger
          # (2 consecutive 15 s health fails) never fired in the 2026-11-03
          # storm: the serve answered often enough in between to reset it,
          # while this probe failed 7 minutes running. Without this, those
          # 42 wedges left no JS stacks at all. Not at fail 1: most streaks
          # end there (173 of 410 since 10-27), and each capture is 10 pauses.
          if [ "$FAILS" -eq 1 ]; then
            touch "$SINCE"
          fi
          if [ "$FAILS" -eq 2 ] || [ "$FAILS" -eq $(( THRESHOLD - 1 )) ]; then
            mkdir -p /tmp/opencode-wedge-watcher
            touch "/tmp/opencode-wedge-watcher/$PORT.force" 2>/dev/null || true
          fi
          [ "$FAILS" -lt "$THRESHOLD" ] && continue

          # Wedged. Capture cheap forensics BEFORE the kill destroys them
          # (the 2026-07-03 wedge left no stacks/PSI behind).
          TS=$(date +%Y%m%dT%H%M%S)
          DUMP="$STATE/wedge-$TS-$PORT"
          mkdir -p "$DUMP"
          echo "$PROBE" > "$DUMP/probe"
          # A half-wedge has a FREE event loop, so the busy-loop forensics
          # below will look idle. Record the DB's lock and file state too.
          if [ "$PROBE" != "/global/health" ]; then
            cat /proc/locks > "$DUMP/proc-locks" 2>/dev/null || true
            ls -l "$HOME"/.local/share/opencode/opencode.db* > "$DUMP/db-files" 2>/dev/null || true
          fi
          PID=$(systemctl --user show "$UNIT" -p MainPID --value)
          CG=$(systemctl --user show "$UNIT" -p ControlGroup --value)
          if [ -n "$PID" ] && [ "$PID" != "0" ]; then
            for f in status wchan syscall; do
              cat "/proc/$PID/$f" > "$DUMP/$f" 2>/dev/null || true
            done
            # Per-thread kernel wait channels (owner-readable, unlike /proc/pid/stack).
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
          #  - 3x native thread stacks via eu-stack (needs sudo: yama
          #    ptrace_scope=1 blocks non-ancestor same-uid ptrace). The bun
          #    binary is non-PIE ET_EXEC so raw addresses are STABLE across
          #    runs/wedges: identical frames across samples = tight-loop
          #    fingerprint even without symbols.
          # All best-effort; a truly frozen loop can't get worse from a brief
          # ptrace stop, and the restart follows immediately anyway.
          if [ -n "$PID" ] && [ "$PID" != "0" ]; then
            {
              awk '{print "utime="$14, "stime="$15}' "/proc/$PID/stat" 2>/dev/null
              cat "/proc/$PID/io" 2>/dev/null
              sleep 2
              awk '{print "utime="$14, "stime="$15}' "/proc/$PID/stat" 2>/dev/null
              cat "/proc/$PID/io" 2>/dev/null
              echo "clk_tck=100 interval=2s"
            } > "$DUMP/cpu-io-split" 2>/dev/null || true
            # Absolute store path: sudo's secure_path hides the unit PATH from
            # root, so a bare `eu-stack` is not found after privilege elevation.
            for i in 1 2 3; do
              sudo -n timeout 10 ${pkgs.elfutils}/bin/eu-stack -p "$PID" > "$DUMP/eu-stack.$i" 2>&1 || true
              sleep 1
            done
            # NAMED JS stacks via the serve's BUN_INSPECT endpoint (see the
            # serve unit Environment): pause/capture/resume 3x through the JSC
            # debugger. VMTraps interrupt even a spinning JIT loop, so this
            # names the exact functionName@file:line burning the main thread —
            # the answer eu-stack's anonymous JIT frames can't give. Best-effort:
            # older serves (pre-BUN_INSPECT restart) just fail the connect.
            # Runtime is node (native WebSocket, v22+): nixpkgs bun 1.3.3's WS
            # client deterministically gets NO responses from bun's inspector
            # (all commands time out), while node 22 and bun 1.3.14 both work —
            # verified live 2026-07-03 against serve-0.
            # Only when no wedge-watcher holds the debugger: the watcher's
            # captures (requested above, copied below) cover that case, and
            # this client's disconnect would disable the watcher's shared
            # Debugger domain. It could also hold the restart for up to 250 s.
            if systemctl --user is-active --quiet "opencode-wedge-watcher@$PORT.service"; then
              echo "skipped: opencode-wedge-watcher@$PORT holds the debugger; see its $PORT-*.stacks captures in this dump" > "$DUMP/js-stacks"
            else
              timeout 250 ${pkgs.nodejs}/bin/node ${inspectorPauseStacks} \
                "ws://127.0.0.1:1$PORT/debug" 3 500 > "$DUMP/js-stacks" 2>&1 || true
            fi
          fi
          # The wedge-watcher captures requested during this streak (above).
          for f in /tmp/opencode-wedge-watcher/"$PORT"-*.stacks; do
            [ -f "$f" ] && [ -e "$SINCE" ] && [ "$f" -nt "$SINCE" ] && cp "$f" "$DUMP/" 2>/dev/null || true
          done
          echo "RESTARTING wedged $UNIT (pid=$PID); forensics in $DUMP"
          systemctl --user restart "$UNIT"
          # A force request the watcher never got to (a capture whose pauses do
          # not land can run for minutes) must not fire on the fresh serve.
          rm -f "$FAILFILE" "$SINCE" "/tmp/opencode-wedge-watcher/$PORT.force"
        done
      ''}";
    };
  };
  systemd.user.timers.opencode-serve-canary = {
    Unit.Description = "Minutely OpenCode serve pool liveness canary";
    Timer = {
      OnCalendar = "minutely";
      AccuracySec = "15s";
    };
    # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
    Install.WantedBy = [ ];
  };

  # opencode-frontdoor (devbox convergence) — the opaque single-port reverse
  # proxy and session-sticky router for the USER serve pool. The cloudbox analog
  # is the SYSTEM service systemd.services.opencode-frontdoor in
  # hosts/cloudbox/configuration.nix; here it is a systemd.user service to match
  # devbox's user-level pool so it can order After= the user
  # opencode-serve-pool.target. Binds localhost :4700 (FRONTDOOR_PORT). Stateless
  # SPOF; degrades-to-anchor (:4096) when pigeon (:4731) is down, so pigeon is a
  # SOFT/runtime dependency only (and, being a SYSTEM unit on devbox, cannot be
  # an After= of this USER unit anyway — same constraint as the serve unit's
  # DM5-2 note). Its own liveness canary is the frontdoor-canary user timer below.
  systemd.user.services.opencode-frontdoor = {
    Unit = {
      Description = "opencode-frontdoor (opaque single-port reverse proxy for the serve pool)";
      # Order after the user serve-pool so the anchor/backends exist first. Use
      # Wants (soft) only — the door must still start and degrade-to-anchor if
      # the pool is slow. pigeon (:4731) is a runtime dep resolved dynamically,
      # not an ordering dep (and is a system unit, un-orderable from user scope).
      After = [ "opencode-serve-pool.target" ];
      Wants = [ "opencode-serve-pool.target" ];
      # DM5-7 analog: do NOT restart the door on a routine `home-manager switch`
      # — a restart briefly drops long-lived SSE streams mid-turn. The door is
      # stateless and resolves targets dynamically, so keep-old leaves a running
      # instance untouched on switch; the new package applies on the next reboot
      # or an EXPLICIT `systemctl --user restart opencode-frontdoor.service`.
      X-SwitchMethod = "keep-old";
    };
    Service = {
      Type = "simple";
      Environment = [
        "FRONTDOOR_PORT=4700"
        "PIGEON_DAEMON_URL=http://127.0.0.1:4731"
        # frontdoor-exempt(C10): the door's own upstream anchor -- it cannot route through itself.
        "OPENCODE_ANCHOR_URL=http://127.0.0.1:4096"
        # Builtins-only app (nothing reads NODE_ENV today) — set for convention/
        # consistency with pigeon-daemon and to future-proof any added dependency.
        "NODE_ENV=production"
      ];
      ExecStart = "${opencode-frontdoor}/bin/opencode-frontdoor";
      Restart = "always";
      RestartSec = 5;
      # Memory cap: stream holder (~1.5G). NO MemoryHigh (a soft high can throttle
      # the loop into a wedge — same rationale as the serve unit's MemoryMax-only
      # cap). Max-only ensures a clean OOM kill + rapid restart recovery.
      MemoryMax = "1500M";
      # No graceful-drain SIGTERM handler today; bound shutdown so a future
      # handler can't hang on never-ending SSE streams (in-flight streams drop,
      # clients reconnect).
      TimeoutStopSec = "15s";
      # The door doubles connection count (client socket + upstream socket per
      # proxied request); raise the fd ceiling well above the default.
      LimitNOFILE = 65536;
    };
    # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
    Install.WantedBy = [ ];
  };

  # opencode-frontdoor's own liveness canary (§7 isolation kit). Probes the
  # door's native /healthz once a minute (3s connect / 5s max); after 2
  # consecutive no-responses it dumps cheap owner-readable forensics to
  # /tmp/opencode-frontdoor-canary/ and restarts the door. On a 503 it
  # cross-probes the anchor (:4096) directly: anchor-healthy-but-door-503 for 2
  # runs = door-side sickness -> restart; both-down = genuine backend outage,
  # door left alone. Cloudbox runs this as a SYSTEM oneshot (root, /var/lib,
  # `systemctl`); here it is a USER oneshot mirroring opencode-serve-canary
  # (systemctl --user, /tmp state, explicit minimal PATH). The 5s canary
  # --max-time MUST stay above the door's FRONTDOOR_ROUTE_TIMEOUT_MS (3000ms)
  # so a healthy-but-degraded 503 isn't misread as a wedge.
  systemd.user.services.opencode-frontdoor-canary = {
    Unit.Description = "opencode-frontdoor liveness canary (restart wedged front doors)";
    Service = {
      Type = "oneshot";
      ExecStart = "${pkgs.writeShellScript "opencode-frontdoor-canary" ''
        set -u
        # User-service PATH is minimal — be explicit (mirrors opencode-serve-canary).
        export PATH=/run/wrappers/bin:${lib.makeBinPath [ pkgs.coreutils pkgs.systemd pkgs.util-linux pkgs.curl pkgs.gnugrep pkgs.gnused pkgs.findutils ]}
        STATE=/tmp/opencode-frontdoor-canary
        mkdir -p "$STATE"
        UNIT=opencode-frontdoor.service
        PORT=4700
        FAILFILE="$STATE/fails"
        SICKFILE="$STATE/sick"

        # Don't fight an in-flight reset-workspace (it stops/starts the pool
        # deliberately, which makes the door legitimately 503 on its cross-probe).
        # Mirrors opencode-serve-canary; the door canary was missing this guard,
        # so a reset could be misread as door-side sickness and earn a restart on
        # top of the reset. Shared, non-blocking probe of the lock; fd-based form
        # because `flock <file> <cmd>` execvp()s the command, which fails on the
        # minimal service PATH and misreads as "lock held".
        if [ -e /tmp/reset-workspace.lock ]; then
          exec 9< /tmp/reset-workspace.lock
          if ! flock -n -s 9; then
            echo "reset-workspace in progress; skipping this run"
            exit 0
          fi
          exec 9<&-
        fi

        # Only police the door when it's supposed to be up. Intentional stops /
        # crash-loop backoff reset the counters.
        if [ "$(systemctl --user is-active "$UNIT")" != "active" ]; then
          rm -f "$FAILFILE" "$SICKFILE"
          exit 0
        fi

        # Capture cheap forensics BEFORE the restart destroys them, then bounce.
        capture_and_restart() {
          local reason="''${1:-unknown}"
          TS=$(date +%Y%m%dT%H%M%S)
          DUMP="$STATE/wedge-$TS"
          mkdir -p "$DUMP"
          # Bound persistent forensics: keep only the 10 newest wedge dumps.
          ls -dt "$STATE"/wedge-* 2>/dev/null | tail -n +11 | xargs -r rm -rf || true

          PID=$(systemctl --user show "$UNIT" -p MainPID --value)
          CG=$(systemctl --user show "$UNIT" -p ControlGroup --value)
          if [ -n "$PID" ] && [ "$PID" != "0" ]; then
            for f in status wchan syscall; do
              cat "/proc/$PID/$f" > "$DUMP/$f" 2>/dev/null || true
            done
            for t in /proc/$PID/task/*/; do
              [ -d "$t" ] || continue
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
          systemctl --user restart "$UNIT"
          rm -f "$FAILFILE" "$SICKFILE"
        }

        BODY_FILE=$(mktemp)
        trap 'rm -f "$BODY_FILE"' EXIT

        # Probe /healthz WITHOUT -f, capturing body + HTTP status. --max-time 5s
        # must exceed the door's FRONTDOOR_ROUTE_TIMEOUT_MS (3000ms).
        HTTP_CODE=$(curl -s --max-time 5 --connect-timeout 3 -o "$BODY_FILE" -w "%{http_code}" "http://127.0.0.1:$PORT/healthz")
        CURL_EXIT=$?

        # 1. No HTTP response (frozen loop / dead process)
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

        # 2. HTTP 200 -> healthy (+ version-drift check)
        if [ "$HTTP_CODE" -eq 200 ]; then
          rm -f "$FAILFILE" "$SICKFILE"
          RUNNING_VER=$(grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$BODY_FILE" | sed -n 's/.*"[[:space:]]*:[[:space:]]*"\([^"]*\)"/\1/p')
          EXECSTART_FULL=$(systemctl --user show "$UNIT" -p ExecStart --value)
          EXECSTART_PATH=$(echo "$EXECSTART_FULL" | sed -n 's/.*path=\([^ ;]*\).*/\1/p')

          # Both sides must be KNOWN before comparing (cloudbox bead
          # workstation-bcmi, ported here 2026-07-30). RUNNING_VER was already
          # guarded; EXECSTART_PATH was NOT. If that sed stops matching -- a
          # systemd ExecStart format change, or a transient `systemctl show`
          # failure -- EXECSTART_PATH is empty, the case falls through to *), and
          # the canary declares drift against an empty execstart. That was
          # harmless while this branch only echoed to the journal; now that it
          # PAGES, an unguarded parse failure would page forever about a
          # perfectly healthy door. Unknown must never alert.
          if [ -z "$RUNNING_VER" ]; then
            echo "WARNING: could not parse version from /healthz response"
          elif [ -z "$EXECSTART_PATH" ]; then
            echo "WARNING: could not parse ExecStart path for $UNIT; treating as unknown (no alert). Raw: $EXECSTART_FULL"
          else
            case "$EXECSTART_PATH" in
              "$RUNNING_VER"*)
                # Clear throttle + dampener ONLY on confirmed resolution (paths
                # match). Do NOT clear on an unparseable probe: unknown state can
                # flap and would storm.
                rm -f "$STATE/drift-alerted" "$STATE/drift-pending"
                ;;
              *)
                echo "WARNING: version drift: running=$RUNNING_VER execstart=$EXECSTART_PATH"
                DRIFT_PENDING=$(( $(cat "$STATE/drift-pending" 2>/dev/null || echo 0) + 1 ))
                echo "$DRIFT_PENDING" > "$STATE/drift-pending"

                # Dampened to 2 consecutive minutely passes so a switch that is
                # mid-restart (ExecStart already swapped, process not yet
                # replaced) can't page.
                if [ "$DRIFT_PENDING" -ge 2 ]; then
                  DRIFT_TEXT=$(cat <<EOF
opencode-frontdoor is running stale code.

To fix, run:
systemctl --user restart opencode-frontdoor.service

IMPORTANT: Also check the serve pool! Restarting only the front door creates dangerous version skew if serves remain on old code. Both the door and the serves carry X-SwitchMethod=keep-old, so a home-manager switch updates NEITHER; the pool is bounced nightly by reset-workspace but the door is not, so the door is the one that goes stale alone.

Running store path: $RUNNING_VER
Installed store path: $EXECSTART_PATH

Note: Restarting opencode-frontdoor drops in-flight SSE legs so pick an appropriate moment to restart.
EOF
)
                  # Auto-restart is intentionally omitted, matching cloudbox:
                  # restarting the door drops all in-flight SSE connections and
                  # routing state, and restarting it ALONE manufactures exactly
                  # the door/serve skew warned about above. A human decides when.
                  # Backoff base 15m, cap 4h (see the package header for why a
                  # flat TTL was abandoned after the 2026-07-26 incident).
                  ${driftAlert} "$STATE/drift-alerted" "$RUNNING_VER|$EXECSTART_PATH" "$DRIFT_TEXT" 900 14400
                fi
                ;;
            esac
          fi
          exit 0
        fi

        # 3. HTTP 503 -> cross-probe the anchor (:4096) directly
        if [ "$HTTP_CODE" -eq 503 ]; then
          # frontdoor-exempt(C11): cross-probe the anchor directly, so a door 503 can be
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
      ''}";
    };
  };

  # ---------------------------------------------------------------------------
  # OpenCode plugin-load canary -- LEG B ONLY (workstation-fg2w).
  #
  # Cloudbox's canary has two legs: a behavioural probe through the front door
  # (leg A) and this log tail (leg B). Devbox gets leg B alone, deliberately:
  # after roadmap step 3a the loader logs a real ERROR line per failing plugin on
  # every host, so the log tail alone is a complete detector for the failure
  # class -- and it needs no front door and no probe credential.
  #
  # WHY A USER UNIT, not a system unit like cloudbox's. Nothing auto-applies
  # NixOS system config on devbox: there is no system.autoUpgrade anywhere in
  # this repo, and pull-workstation.timer runs `home-manager switch` only. A
  # system unit would therefore sit merged-but-inert until someone ran
  # `sudo nixos-rebuild switch` ON devbox -- indistinguishable, from off-host,
  # from a working detector. That is the exact "merged is not deployed" trap
  # this bead exists to close, so the detector ships down the channel that
  # actually moves.
  #
  # State lives under StateDirectory (=> ~/.local/state/opencode-plugin-canary),
  # NOT /tmp like the frontdoor canary: latches and the byte offset must survive
  # a reboot, or every boot silently rescans-or-forgets.
  # ---------------------------------------------------------------------------
  systemd.user.services.opencode-plugin-canary = {
    Unit = {
      Description = "OpenCode plugin-load canary, log-tail leg (detect-only; alerts via pigeon)";
      OnFailure = [ "opencode-plugin-canary-failure.service" ];
    };
    Service = {
      Type = "oneshot";
      StateDirectory = "opencode-plugin-canary";
      Nice = 19;
      IOSchedulingClass = "idle";
      ExecStart = "${pkgs.writeShellScript "opencode-plugin-canary" ''
        set -u
        # User-service PATH is minimal -- be explicit. gawk specifically: awk is
        # NOT in coreutils, and the library's partial-line rule depends on gawk's
        # RT variable.
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.gnused pkgs.curl pkgs.util-linux pkgs.jq ]}

        source "${opencode-plugin-canary-sh}"

        # Same four test seams as cloudbox, so the behaviour suite can drive this
        # host's real ExecStart against fixtures too. Defaults are production.
        STATE="''${PLUGIN_CANARY_STATE:-$HOME/.local/state/opencode-plugin-canary}"
        LOG="''${PLUGIN_CANARY_LOG:-$HOME/.local/share/opencode/log/opencode.log}"
        ALERT="''${PLUGIN_CANARY_ALERT:-${driftAlert}}"

        LATCH="$STATE/latch"
        OFF_FILE="$STATE/logtail.state"
        OVERSIZE_KEY="!logtail-oversize"
        UNMEASURABLE_KEY="!logtail-unmeasurable"
        UNMEASURABLE_THRESHOLD="''${PLUGIN_CANARY_UNMEASURABLE_THRESHOLD:-60}"

        # Devbox's pool is USER units; cloudbox's are system units. Wrong 3am
        # remediation costs more than absent remediation.
        POOL_RESTART_HINT="systemctl --user restart opencode-serve-pool.target"

        mkdir -p "$LATCH"

        # PLUGIN_CANARY_LOCK_SKIP_BEFORE_STATE
        # Don't fight an in-flight reset-workspace: it stops and starts the pool
        # deliberately. This MUST come before any state mutation -- in particular
        # before the offset advances -- or error lines written during the reset
        # get consumed unexamined. Devbox runs the same shared reset package and
        # therefore the same /tmp/reset-workspace.lock. Shared, non-blocking, and
        # fd-based: the `flock <file> <cmd>` form execvp()s the command, which
        # fails on this minimal PATH and misreads as "lock held".
        if [ -e /tmp/reset-workspace.lock ]; then
          exec 9< /tmp/reset-workspace.lock
          if ! flock -n -s 9; then
            echo "reset-workspace in progress; skipping this run"
            exit 0
          fi
          exec 9<&-
        fi

        # CHUNK must be global for the trap to be able to remove it; see the
        # library function's header.
        CHUNK=""
        trap 'rm -f ''${CHUNK:+"$CHUNK"}' EXIT

        plugin_canary_run_logtail_leg

        # No probe= field: this host has no leg A, and printing one would imply a
        # probe ran.
        echo "plugin canary pass complete (log-tail leg only; latches=$(ls -1 "$LATCH" 2>/dev/null | wc -l))"
      ''}";
    };
  };

  systemd.user.timers.opencode-plugin-canary = {
    Unit.Description = "Minutely OpenCode plugin-load canary";
    Timer = {
      OnCalendar = "minutely";
      AccuracySec = "15s";
    };
    # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
    Install.WantedBy = [ ];
  };

  # The canary crashing is itself a silent failure -- the shape this whole bead
  # is about. Mirrors cloudbox's failure unit.
  systemd.user.services.opencode-plugin-canary-failure = {
    Unit.Description = "Alert that the OpenCode plugin canary crashed";
    Service = {
      Type = "oneshot";
      ExecStart = "${pkgs.writeShellScript "opencode-plugin-canary-failure" ''
        set -u
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq ]}
        ${driftAlert} "$HOME/.local/state/opencode-plugin-canary/alert-canary-crashed" \
          "plugin-canary:canary-crashed" \
          "OpenCode plugin canary CRASHED on devbox.

opencode-plugin-canary.service exited non-zero, so the plugin-load detector is
down and its silence means nothing. This host has no second leg.

  systemctl --user status opencode-plugin-canary.service --no-pager
  journalctl --user -u opencode-plugin-canary.service -n 50 --no-pager" \
          3600 21600
      ''}";
    };
  };

  systemd.user.timers.opencode-frontdoor-canary = {
    Unit.Description = "Minutely OpenCode frontdoor liveness canary";
    Timer = {
      OnCalendar = "minutely";
      AccuracySec = "15s";
    };
    # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
    Install.WantedBy = [ ];
  };

  # Phantom-busy sweeper (workstation-utnw, 2026-07-03). When a serve dies
  # uncleanly (canary SIGKILL, OOM, hard reboot) its in-flight assistant
  # messages are never finalized: `time.completed` stays NULL in the message
  # row, so every TUI that (re)loads the session renders the "working"
  # animation forever — observed burning ~1 CPU core per TUI in a GC storm
  # for hours. This timer finalizes provably-orphaned in-flight messages:
  # role=assistant, no time.completed, no error, row untouched for >30min
  # (a streaming turn bumps time_updated on every part append; the 30min
  # gate leaves headroom for long silent tool calls), AND — since the
  # 2026-07-05 loot incident — created BEFORE every currently-running pool
  # serve booted. That last gate scopes the sweep to the dead-owner class it
  # was designed for: a row younger than all live serves may belong to a
  # fiber that is alive-but-blocked in a serve's memory (e.g. a headless
  # child stuck on the `question` tool). DB-finalizing those rows does NOT
  # free the session (the serve's in-memory runner still holds the turn, so
  # prompt_async appends but never runs) and actively lies to observers
  # until the serve's own completion write lands over ours. The
  # live-but-stuck class needs an abort with a demand signal — that's the
  # pigeon delivery watchdog's job, not ours. Caveat: rows executed by
  # STANDALONE `opencode` TUI processes (not pool serves) predate no serve
  # boot; the 30-min silence gate is the only protection there, same as the
  # original design. Writes the canonical MessageAbortedError shape so
  # clients treat it exactly like a user abort. Safe against live serves:
  # WAL mode, WAL-write-lock-free probe, short chunked transactions.
  #
  # TWO-PHASE SWEEP (workstation-yvxh.8, 2026-08-04) — ported from the cloudbox
  # sibling in hosts/cloudbox/configuration.nix, which fixed it first
  # (workstation-yvxh.1). Tests: hosts/devbox/test-phantom-busy-sweeper.sh.
  #
  # DELIBERATE DIVERGENCE FROM CLOUDBOX — DO NOT "FIX" THIS BLIND. The serve
  # DISCOVERY block below is left exactly as it has run here since 2026-07-03
  # (user units, MainPID, `ps -o etimes=`), while cloudbox has since moved to
  # systemd ActiveEnterTimestamp plus a serve-pool.nix-generated expected-unit
  # guard. That is not an oversight: devbox is not reachable from the machine
  # this port was written on, discovery is the one part that cannot be
  # exercised off-devbox (it finds USER units; cloudbox's pool is SYSTEM), and
  # rewriting untestable code blind is how a permissive sweep gets shipped.
  # Converging it is tracked as workstation-yvxh.10.
  systemd.user.services.opencode-phantom-busy-sweeper = {
    Unit.Description = "Finalize orphaned in-flight opencode messages (phantom busy)";
    Service = {
      Type = "oneshot";
      ExecStart = "${pkgs.writeShellScript "opencode-phantom-busy-sweeper" ''
        set -u
        # procps is REQUIRED and must stay: discovery below shells out to `ps`.
        # (Cloudbox's PATH drops procps because it gets boot times from systemd
        # instead — copying that line here would break discovery SILENTLY: `ps`
        # not found -> et empty -> the unit is skipped -> MAX_ETIMES stays 0 ->
        # CUTOFF collapses to now -> the live-owner gate opens wide.)
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.sqlite pkgs.systemd pkgs.procps pkgs.gawk ]}

        # OPENCODE_SWEEPER_DB is a TEST SEAM, not configuration. The unit sets no
        # Environment=, so production is byte-identical to the old hardcoded
        # path; it exists so the test harness can exercise THIS script against
        # scratch databases instead of re-implementing (and thereby not testing)
        # its logic. $HOME-based, unlike cloudbox's hardcoded path: this is a
        # systemd USER unit, so HOME is reliably set.
        DB=''${OPENCODE_SWEEPER_DB:-$HOME/.local/share/opencode/opencode.db}

        DRY=0
        [ "''${1:-}" = "--dry-run" ] && DRY=1

        # An unrecognised argument must not silently perform a WET sweep:
        # `--dryrun` or `-n` is a realistic typo and the wrong outcome of that
        # typo is destructive.
        if [ $# -gt 0 ] && [ "$1" != "--dry-run" ]; then
          echo "sweeper: unknown argument '$1' (only --dry-run is accepted) — refusing to run"
          exit 1
        fi

        # Fail closed rather than `exit 0`: a missing DB used to be silently
        # indistinguishable from a clean run forever. NOTE the consequence on a
        # fresh devbox before opencode has ever started: this oneshot will enter
        # `failed` every 5 minutes (visible in `systemctl --user --failed`)
        # instead of quietly succeeding. That is the intended trade — loud and
        # wrong-looking beats silent and blind.
        if [ ! -f "$DB" ]; then
          echo "sweeper: DB not found at $DB — refusing to run"
          exit 1
        fi

        # Oldest running pool-serve boot time (epoch seconds). Rows created
        # after this may still be executing in-memory on a live serve.
        NOW=$(date +%s)
        MAX_ETIMES=0
        for u in $(systemctl --user list-units 'opencode-serve@*.service' --no-legend --plain 2>/dev/null | awk '{print $1}'); do
          pid=$(systemctl --user show "$u" -p MainPID --value 2>/dev/null)
          [ -n "$pid" ] && [ "$pid" != 0 ] || continue
          et=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')
          [ -n "$et" ] && [ "$et" -gt "$MAX_ETIMES" ] && MAX_ETIMES=$et
        done
        # No live pool serve found -> no live-owner risk from the pool; keep
        # the original staleness-only behavior (CUTOFF = now).
        CUTOFF=$(( NOW - MAX_ETIMES ))
        [ "$MAX_ETIMES" -eq 0 ] && CUTOFF=$NOW
        echo "sweeper: db=$DB max_etimes=$MAX_ETIMES cutoff=$CUTOFF now=$NOW dry=$DRY"

        # The abort text gives the oldest live serve's boot time and says the
        # sweeper did not stop the turn. The old text ("in-flight row predates
        # all live serves, silent >30min") was read as "the sweeper killed a
        # turn for being silent 30 min" (2026-11-22, a session whose turn and
        # subagent died in the 08:00Z nightly reset and were labelled at
        # 08:30Z), and workers began backgrounding long steps to dodge a
        # timeout that never applies to a live serve's turn. Keep the
        # "Aborted (phantom-busy sweeper" prefix: stall-watch matches on it.
        # Say only what the gate proves: the row is older than every live pool
        # serve, so a pool serve that ran it is gone. It does NOT prove which
        # restart that was (with one member restarted twice, the oldest boot
        # can postdate the turn's real death), and it says nothing about a
        # standalone TUI's rows (see the caveat above).
        # LABEL lands inside a single-quoted SQL literal and a JSON string:
        # never put ', " or \ in it (an apostrophe fails every chunk, loudly).
        if [ "$MAX_ETIMES" -eq 0 ]; then
          CAUSE="no pool serve is running, so a pool serve that ran this turn is gone"
        else
          CAUSE="row created before every live pool serve booted (oldest at $(date -u -d "@$CUTOFF" +%Y-%m-%dT%H:%M:%SZ)), so the pool serve that ran it is gone"
        fi
        LABEL="Aborted (phantom-busy sweeper: $CAUSE; this labels the orphaned row 30+ min later, it did not stop the turn)"

        # PHASE 1 — find candidates on a READ-ONLY connection.
        #
        # The scan was never the problem; holding the WAL write lock while doing
        # it was. SQLite takes that lock at the START of a write statement and
        # holds it for the statement's whole duration EVEN WHEN IT MATCHES 0
        # ROWS — which is nearly every run. A read-only connection takes no
        # write lock, so this scan no longer touches the serves. (mode=ro can
        # still create/recover the -shm, which needs a writable DIRECTORY — dev
        # has one. It cannot write the DB.)
        #
        # `-cmd ".timeout N"`, not `PRAGMA busy_timeout=N;`: the pragma RETURNS A
        # ROW, so this script has been logging a bare "10000" line to the journal
        # every five minutes since 2026-07-03. Harmless while a human was the
        # only reader; fatal here, where phase 1's output is parsed as candidate
        # ids. The dot-command sets the same timeout silently.
        #
        # `-init /dev/null -list -noheader` because that output format is now
        # load-bearing: pinned explicitly rather than left to CLI defaults, a
        # stray ~/.sqliterc, or a future sqlite bump.
        if ! CANDIDATES=$(sqlite3 -init /dev/null -list -noheader -cmd ".timeout 10000" "file:$DB?mode=ro" "
          SELECT id FROM message
          WHERE json_extract(data, '\$.role') = 'assistant'
            AND json_extract(data, '\$.time.completed') IS NULL
            AND json_extract(data, '\$.error') IS NULL
            AND time_updated < (strftime('%s','now') - 1800) * 1000
            AND json_extract(data, '\$.time.created') < $CUTOFF * 1000;
        "); then
          # A failed probe must never be indistinguishable from "nothing to do".
          echo "sweeper: candidate query failed — refusing to run"
          exit 1
        fi

        # These ids get interpolated into a write statement below. They come
        # from our own database, but "our own database" is precisely the thing
        # whose contents we cannot assume when the next step is destructive, so
        # anything not shaped like an opencode message id stops the run. This
        # also guarantees the line-oriented chunking below cannot be confused by
        # an id containing a newline.
        if ! printf '%s\n' "$CANDIDATES" | awk 'NF && !/^[A-Za-z0-9_.:-]+$/ { exit 1 }'; then
          echo "sweeper: candidate id failed validation — refusing to write"
          exit 1
        fi

        N=$(printf '%s\n' "$CANDIDATES" | awk 'NF' | wc -l)

        if [ "$DRY" = 1 ]; then
          echo "sweeper: would finalize $N orphaned message(s) (cutoff=$CUTOFF)"
          exit 0
        fi

        # THE POINT OF ALL THIS: the overwhelmingly common case ends here, having
        # taken no write lock at all. Said out loud so a no-op run is
        # distinguishable from a writing one in `journalctl --user -u
        # opencode-phantom-busy-sweeper`. Keeps the "finalized N orphaned
        # message(s)" prefix the old script logged, which existing greps rely on.
        if [ "$N" -eq 0 ]; then
          echo "sweeper: finalized 0 orphaned message(s) (cutoff=$CUTOFF) — no candidates, no write lock taken"
          exit 0
        fi

        # PHASE 2 — targeted writes, chunked.
        #
        # Each chunk is its own autocommit transaction resolved through the id
        # primary-key index, so the lock is held for the time it takes to rewrite
        # at most 500 known rows — not the time to read the whole table — and
        # other writers interleave between chunks. Chunked because SQLite bounds
        # expression depth, and a drained-pool backlog sweep can legitimately
        # produce thousands of ids.
        #
        # Every predicate is RE-CHECKED inside the UPDATE: a serve (or a
        # standalone TUI) may legitimately finish one of these rows between the
        # two phases, and a row that completed on its own must not be overwritten
        # with an abort.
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
                '\$.error', json('{\"name\":\"MessageAbortedError\",\"data\":{\"message\":\"$LABEL\"}}'))
            WHERE id IN ($chunk)
              AND json_extract(data, '\$.role') = 'assistant'
              AND json_extract(data, '\$.time.completed') IS NULL
              AND json_extract(data, '\$.error') IS NULL
              AND time_updated < (strftime('%s','now') - 1800) * 1000
              AND json_extract(data, '\$.time.created') < $CUTOFF * 1000;
            SELECT changes();
          "); then
            TOTAL=$(( TOTAL + got ))
          else
            FAILED=$(( FAILED + 1 ))
          fi
        done

        echo "sweeper: finalized $TOTAL orphaned message(s) (cutoff=$CUTOFF) — $N candidate(s), $NCHUNKS chunk(s), $FAILED failed"

        # TOTAL < N is normal and benign: a serve finished the row itself between
        # the two phases and the re-check correctly declined to clobber it. A
        # chunk that could not be written is NOT benign — surface it as a unit
        # failure. The sweep is idempotent, so the next run retries.
        if [ "$FAILED" -gt 0 ]; then
          echo "sweeper: $FAILED chunk(s) failed to write — see above"
          exit 1
        fi
      ''}";
    };
  };
  systemd.user.timers.opencode-phantom-busy-sweeper = {
    Unit.Description = "Periodic phantom-busy message finalization";
    Timer = {
      OnCalendar = "*:0/5";
      AccuracySec = "30s";
    };
    # workstation-i0hi.6 (T5 soak): disabled for reversible 1-week soak; delete in T7b.
    Install.WantedBy = [ ];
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
  # budget gating, which is meaningless without Vertex spend to cap. opencode is
  # pointed at it by `injectTeamclaudeBaseUrl` in opencode-config.nix. That gates
  # on this config file having at least one ACCOUNT -- not on the unit being
  # active, which raced sd-switch and stripped the baseURL (bead
  # workstation-m55p), and not on mere file existence, which the next paragraph
  # explains is not the same thing as "will run". There is no longer an
  # auto-fallback to direct Anthropic when the unit is merely stopped.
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
  # the same check injectTeamclaudeBaseUrl uses, so a zero-account config is
  # SKIPPED (inactive, Result=success) instead of crash-looping to failed.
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
  # requires x-api-key for non-localhost clients. opencode connects via 127.0.0.1
  # (localhost-exempt), so no key is needed locally.
  #
  # PLUGIN REQUIRED (do NOT remove @ex-machina/opencode-anthropic-auth):
  # TeamClaude only swaps the OAuth bearer token — it does NOT shape the request.
  # Claude Max OAuth needs a Claude-Code-shaped request (anthropic-beta:
  # oauth-2025-04-20, ?beta=true, a "You are Claude Code" system identity, mcp_
  # tool prefixes) or Anthropic 429s opus/sonnet and TeamClaude retry-loops
  # forever (opencode hangs). That shaping comes from the opencode plugin.
  # `injectTeamclaudeBaseUrl` (opencode-config.nix) keeps the plugin shape-only by
  # seeding a non-expiring dummy oauth credential so it shapes requests without
  # refreshing tokens (a refresh would rotate the shared Claude-Code client_id
  # grant and break TeamClaude's tokens with invalid_grant). See that activation's
  # header comment for the full rationale.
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

  # `coordinator` is installed on every host by users/dev/opencode-skills.nix.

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
