# System-wide agent skills deployment
# Deploys skills to ~/.agents/skills/, the cross-tool location: opencode scans it
# as an "external" skill root (packages/opencode/src/skill/index.ts, the
# AGENTS_EXTERNAL_DIR scan) and goose treats it as its canonical global root.
# Skills are tool-agnostic workflows usable from any project.
#
# ONE location only. opencode keys skills by frontmatter `name` and, on a
# collision, keeps whichever SKILL.md finishes parsing last (the parse runs with
# unbounded concurrency), so deploying the same skill to two roots gives an
# undefined winner rather than a precedence. Do not re-add a copy under
# ~/.config/opencode/skills/.
#
# Not ~/.config/agents/skills: goose scans it, but opencode 1.18 does not.
{ config, lib, pkgs, localPkgs, assetsPath, isDarwin, isDevbox, isCloudbox, ... }:

let
  # Relative to $HOME, for home.file keys.
  skillsDir = ".agents/skills";
  # Pre-2026-10 deploy location; only referenced by the cleanup below.
  legacySkillsDir = ".config/opencode/skills";

  # Every skill deploys verbatim on every host. (Until 2026-11-02 devbox got a
  # perl-rendered shepherding-pull-requests naming adversarial-reviewer-astra
  # as its pre-PR reviewer; the opus twin is now the default everywhere.)
  mkSkillSource = name: "${assetsPath}/opencode/skills/${name}/SKILL.md";

  mkSkill = name: {
    "${skillsDir}/${name}/SKILL.md".source = mkSkillSource name;
  };

  mkSkills = names:
    lib.foldl' (acc: name: acc // (mkSkill name)) {} names;

  # Skills deployed to all platforms
  crossPlatformSkills = [
    "adding-opencode-skills"
    "ask-question"
    "attributing-causes"
    "beads"
    "enabling-mcp-servers"
    # Cross, not work-only: stall-watch runs on devbox too since 2026-11-04
    # (personal programs such as eternal-machinery). On a host without
    # stall-watch, `coordinator` exits 2 and the skill says what that means.
    "finding-program-coordinators"
    "formatting-slack-messages"
    "migrating-beads-schema"
    "opencode-launch"
    "preparing-for-compaction"
    "reviewing-github-prs"
    "reviving-worktree-orphaned-sessions"
    "scheduling-wakes"
    # Cross, not devbox-only: the archive lives on devbox, but the question
    # ("that Zvi post where...") gets asked on every host, and the skill says
    # how to reach devbox from elsewhere.
    "searching-reading-archive"
    "searching-sessions"
    # Cross, not work-only: PR shepherding applies to personal repos and this
    # one too, and the skill already anticipates devbox/macOS (monitor-pr.py
    # treats a PR as not lgtm-bound when lgtm-mono is not installed on the
    # host). The work-only classification was stale, and it left devbox as the
    # one host where agents invented their own PR-monitoring behavior per
    # session.
    "shepherding-pull-requests"
    "swarm-messaging"
    "swarm-shaped-work"
    # Cross, not work-only: the naming policy applies to any host running
    # oc-tags (all three). Only its INTERNAL.md tag list is work-only, and the
    # Confluence fetch below is already gated to macOS + cloudbox.
    "tagging-sessions"
    "using-chatgpt-relay"
    "using-gws"
  ];

  # Work-only skills (macOS + cloudbox)
  workOnlySkills = [
    "cleaning-disk"
    "escalating-azure-aks-rbac"
    "figma-mcp-setup"
    "handing-over-a-program"
    "monitoring-deployments"
    "pagerduty-mcp-setup"
    "reading-jenkins-builds"
    "reading-jsm-portal-requests"
    "rollbar-mcp-setup"
    "slack-mcp-setup"
    "using-atlassian"
    "using-buildbuddy"
    "using-gcloud-bq-cli"
    "working-with-kubernetes"
  ];

  # `coordinator <tag>` / `coordinator --all`, the finding-program-coordinators
  # skill's lookup: prints the swarm_send id of a program's stall-watch
  # coordinator. The script is owned by the private repo that owns stall-watch's
  # state (eng-agent-platform), so the lookup cannot drift from that schema; this
  # wrapper only execs that checkout's copy, which tracks the checkout without a
  # rebuild.
  #
  # A package (~/.nix-profile/bin), not a ~/.local/bin link: ~/.local/bin is on
  # login shells' PATH but not on the opencode serves' or goose's, so agents --
  # the callers the skill is for -- got `command not found` (2026-11-05, devbox).
  # Installed on every host so the skill's exit codes hold everywhere: with no
  # checkout it exits 2 and points at `swarm_list remote: true`, which lists
  # other machines' coordinators without the checkout.
  coordinatorScript =
    "${config.home.homeDirectory}/${if isDarwin then "Code" else "projects"}/eng-agent-platform/stallwatch/coordinator.sh";
  coordinatorCmd = pkgs.writeShellScriptBin "coordinator" ''
    script="${coordinatorScript}"
    if [ ! -f "$script" ]; then
      echo "no eng-agent-platform checkout on THIS host (no $script), so this command cannot look coordinators up here. swarm_list with remote: true lists other machines' program coordinators (gse_ ids, reachable through pigeon's relay); if none is listed for the program, ask the human to forward the finding."
      exit 2
    fi
    # stallwatch needs python >= 3.11 (tomllib). Pin it rather than take the
    # caller's: the Mac's serve PATH reaches /usr/bin/python3 (3.9), whose
    # import failure would read as exit 3 ("unverified") instead of exit 2.
    # coreutils too: coordinator.sh needs GNU `readlink -f`.
    export PATH="${pkgs.python3}/bin:${pkgs.coreutils}/bin:$PATH"
    exec ${pkgs.bash}/bin/bash "$script" "$@"
  '';

  # `agent-wait`, the wait registry's CLI (eng-agent-platform agentwait/; design:
  # docs/plans/2026-11-13-wait-registry-design.md there). Same shape and same
  # reasons as `coordinator` above: a package so the serves and goose resolve
  # it, exec'ing the ROOT checkout's script (never a worktree), so the CLI
  # tracks that checkout without a rebuild.
  #
  # On every host, though the registry runs on cloudbox: elsewhere (devbox,
  # macOS) `add` (except --quota), `list`, `show` and `cancel` relay to
  # cloudbox via pigeon when the checkout exists (eng-agent-platform#561;
  # `extend`/`reopen` refuse with exit 2, and a relayed mutation that times
  # out exits 6, "sent, do not re-run"). With no checkout this wrapper exits 2
  # too, so a skill can treat 2 off cloudbox as "no checkout, or cloudbox-only
  # subcommand (skip --watch, or use swarm_schedule for other waits)".
  # Without the wrapper the same agent would get 127, which a skill cannot
  # tell apart from a typo.
  #
  # The registry's timers are NOT installed here: agent-wait*.{service,timer}
  # are imperative user units from that repo's systemd/, restored by hand with
  # the command under "Restoring the units" in the design doc above (not
  # lanes/install-units.sh, which is the maven-renovate lane's installer).
  # The tick's dead-man watcher is in home.cloudbox.nix
  # (lane-deadman-watch-agent-wait); agent-wait-coverage.timer has none.
  agentWaitScript =
    "${config.home.homeDirectory}/${if isDarwin then "Code" else "projects"}/eng-agent-platform/agentwait/agent-wait.sh";
  agentWaitCmd = pkgs.writeShellScriptBin "agent-wait" ''
    script="${agentWaitScript}"
    if [ ! -f "$script" ]; then
      ${if isCloudbox then ''
      echo "agent-wait: the wait registry's checkout is MISSING on cloudbox (no $script), so no wait can be registered or fire. Tell the human; use swarm_schedule meanwhile." >&2
      '' else ''
      echo "agent-wait: no eng-agent-platform checkout on THIS host (no $script). The wait registry runs on cloudbox, and other hosts relay to it through their own checkout, so nothing can be relayed from here: for \`add --pr --watch\`, skip it; for other waits use swarm_schedule." >&2
      ''}
      exit 2
    fi
    # Pinned for the reasons `coordinator` pins them: agentwait imports
    # stallwatch (python >= 3.11), and agent-wait.sh needs GNU `readlink -f`.
    export PATH="${pkgs.python3}/bin:${pkgs.coreutils}/bin:$PATH"
    # `python -m` puts the CWD first on sys.path, so a caller sitting in an
    # eng-agent-platform worktree (exactly the sessions developing agentwait)
    # would run ITS agentwait/stallwatch against the live store, migrations
    # included. PYTHONSAFEPATH drops the cwd entry; the unsets keep a caller's
    # venv or path out too. agent-wait.sh sets PYTHONPATH to the root itself.
    export PYTHONSAFEPATH=1
    unset PYTHONHOME VIRTUAL_ENV PYTHONPATH
    exec ${pkgs.bash}/bin/bash "$script" "$@"
  '';

  # beads has additional reference files
  beadsReferences = {
    "${skillsDir}/beads/references/BOUNDARIES.md".source =
      "${assetsPath}/opencode/skills/beads/references/BOUNDARIES.md";
    "${skillsDir}/beads/references/CLI_REFERENCE.md".source =
      "${assetsPath}/opencode/skills/beads/references/CLI_REFERENCE.md";
    "${skillsDir}/beads/references/DEPENDENCIES.md".source =
      "${assetsPath}/opencode/skills/beads/references/DEPENDENCIES.md";
    "${skillsDir}/beads/references/WORKFLOWS.md".source =
      "${assetsPath}/opencode/skills/beads/references/WORKFLOWS.md";
  };

  # using-atlassian has a reference file and an executable helper script
  atlassianExtras = {
    "${skillsDir}/using-atlassian/REFERENCE.md".source =
      "${assetsPath}/opencode/skills/using-atlassian/REFERENCE.md";
    "${skillsDir}/using-atlassian/confluence-to-md.sh" = {
      source = "${assetsPath}/opencode/skills/using-atlassian/confluence-to-md.sh";
      executable = true;
    };
  };

  # reading-jsm-portal-requests' SKILL.md runs its helper by its deployed path.
  # Deployed as a wrapper that puts curl and jq on PATH: the Mac's home profile
  # does not install jq, and the helper should not depend on /usr/bin/jq.
  jsmExtras = {
    "${skillsDir}/reading-jsm-portal-requests/jsm-request.sh".source =
      pkgs.writeShellScript "jsm-request.sh" ''
        export PATH=${lib.makeBinPath [ pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnused ]}:$PATH
        exec ${pkgs.bash}/bin/bash ${assetsPath}/opencode/skills/reading-jsm-portal-requests/jsm-request.sh "$@"
      '';
    "${skillsDir}/reading-jsm-portal-requests/jsm-write.sh".source =
      pkgs.writeShellScript "jsm-write.sh" ''
        export PATH=${lib.makeBinPath [ pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnused ]}:$PATH
        exec ${pkgs.bash}/bin/bash ${assetsPath}/opencode/skills/reading-jsm-portal-requests/jsm-write.sh "$@"
      '';
    "${skillsDir}/reading-jsm-portal-requests/WRITING.md".source =
      "${assetsPath}/opencode/skills/reading-jsm-portal-requests/WRITING.md";
  };

  # shepherding-pull-requests has an executable monitoring python script plus
  # reference files. SKILL.md links to the references, so omitting one here
  # ships a skill whose links dangle at runtime -- mkSkill deploys SKILL.md only.
  shepherdingExtras = {
    "${skillsDir}/shepherding-pull-requests/monitor-pr.py" = {
      source = "${assetsPath}/opencode/skills/shepherding-pull-requests/monitor-pr.py";
      executable = true;
    };
    "${skillsDir}/shepherding-pull-requests/reference/lgtm-review-mechanics.md".source =
      "${assetsPath}/opencode/skills/shepherding-pull-requests/reference/lgtm-review-mechanics.md";
    "${skillsDir}/shepherding-pull-requests/reference/retired-wake-scheduling.md".source =
      "${assetsPath}/opencode/skills/shepherding-pull-requests/reference/retired-wake-scheduling.md";
    "${skillsDir}/shepherding-pull-requests/reference/common-mistakes.md".source =
      "${assetsPath}/opencode/skills/shepherding-pull-requests/reference/common-mistakes.md";
    "${skillsDir}/shepherding-pull-requests/reference/pre-pr-checks.md".source =
      "${assetsPath}/opencode/skills/shepherding-pull-requests/reference/pre-pr-checks.md";
    "${skillsDir}/shepherding-pull-requests/reference/shepherd.md".source =
      "${assetsPath}/opencode/skills/shepherding-pull-requests/reference/shepherd.md";
    "${skillsDir}/shepherding-pull-requests/reference/threads.md".source =
      "${assetsPath}/opencode/skills/shepherding-pull-requests/reference/threads.md";
  };

  # formatting-slack-messages has a linked reference file (deployed on all hosts)
  formattingSlackExtras = {
    "${skillsDir}/formatting-slack-messages/REFERENCE.md".source =
      "${assetsPath}/opencode/skills/formatting-slack-messages/REFERENCE.md";
  };

  # monitoring-deployments has an executable rollout-monitoring python script
  monitoringDeploymentsExtras = {
    "${skillsDir}/monitoring-deployments/monitor-rollout.py" = {
      source = "${assetsPath}/opencode/skills/monitoring-deployments/monitor-rollout.py";
      executable = true;
    };
  };

  # Superpowers skills: symlink the entire upstream skills directory
  # Uses out-of-store symlink since the repo is cloned via projects.nix, not in the Nix store
  superpowersSkills = {
    "${skillsDir}/superpowers".source =
      config.lib.file.mkOutOfStoreSymlink (
        if isDarwin
        then "${config.home.homeDirectory}/Code/superpowers/skills"
        else "${config.home.homeDirectory}/projects/superpowers/skills"
      );
  };

  # Confluence-fetched skill files: content too sensitive for source control.
  # Pages are maintained in Confluence and fetched during home-manager activation
  # via nvim --headless + FetchConfluencePage.
  #
  # Each entry fetches a Confluence page into an existing skill directory.
  # This lets sensitive companion files live alongside generic public skills.
  #
  # To add a new Confluence-fetched file:
  #   1. Create the Confluence page with the content in markdown
  #   2. Add an entry: { pageId = "1234567890"; skillName = "my-skill"; fileName = "INTERNAL.md"; }
  #   3. The activation script writes to ~/.agents/skills/<skillName>/<fileName>
  #   4. The public SKILL.md can reference the companion file
  confluenceSkills = [
    # Add entries as pages are created:
    { pageId = "4909269028"; skillName = "working-with-kubernetes"; fileName = "INTERNAL.md"; }
    { pageId = "5386600450"; skillName = "escalating-azure-aks-rbac"; fileName = "INTERNAL.md"; }
    { pageId = "5398265910"; skillName = "monitoring-deployments"; fileName = "INTERNAL.md"; }
    { pageId = "5667029033"; skillName = "reading-jenkins-builds"; fileName = "INTERNAL.md"; }
    { pageId = "5713231984"; skillName = "tagging-sessions"; fileName = "INTERNAL.md"; }
  ];

  # Activation script: fetch Confluence pages into skill directories
  fetchConfluenceSkillsScript = let
    fetchCommands = lib.concatMapStringsSep "\n" (s: ''
      fetch_skill "${s.pageId}" "${s.skillName}" "${s.fileName}"
    '') confluenceSkills;
  in lib.optionalString (confluenceSkills != []) ''
    # Reachability/auth preflight, run at most once per activation.
    #
    # WHY: the fetch below is `nvim --headless ... >/dev/null 2>&1`, which
    # collapses every distinct failure — expired token, no Confluence licence,
    # VPN down, page deleted, nvim plugin broken — into one indistinguishable
    # "WARNING: failed to fetch". That message sent a reader looking for a
    # network or nvim problem when the actual cause was a revoked API token,
    # which no amount of staring at the activation log could reveal. Classify
    # the failure ONCE, up front, and say which of those it is.
    #
    # The env-var guard above only proves the credentials are NON-EMPTY. It
    # cannot tell a live token from a dead one; that is what this probe adds.
    _conf_probed=0
    _conf_ok=0
    _conf_diag=""

    conf_preflight() {
      [ "$_conf_probed" = "1" ] && return 0
      _conf_probed=1

      # NOTE the `|| true` rather than `|| echo "000"`. curl writes its
      # -w '%{http_code}' template (which is literally "000" when no response
      # was received) BEFORE exiting non-zero, so an `|| echo "000"` fallback
      # APPENDS to that and yields "000000" — which falls through to the `*)`
      # branch and reports "unexpected" for the single most expected failure
      # there is. `|| true` keeps curl's own output; ${code:-000} covers the
      # case where curl printed nothing at all.
      local code
      code="$(${pkgs.curl}/bin/curl -sS -o /dev/null -w '%{http_code}' \
                --max-time 20 \
                -u "$ATLASSIAN_EMAIL:$ATLASSIAN_API_TOKEN" \
                "https://$ATLASSIAN_SITE/wiki/rest/api/user/current" 2>/dev/null || true)"

      case "''${code:-000}" in
        200)
          _conf_ok=1
          ;;
        000)
          _conf_diag="cannot reach https://$ATLASSIAN_SITE (network/VPN/DNS). Confluence content left as-is."
          ;;
        401)
          _conf_diag="HTTP 401 from $ATLASSIAN_SITE — the Atlassian API token is expired or revoked. Re-mint at https://id.atlassian.com/manage-profile/security/api-tokens and update the ${if isDarwin then "'atlassian-api-token' Keychain item" else "atlassian_api_token sops secret"}."
          ;;
        403)
          _conf_diag="HTTP 403 'caller cannot access Confluence' from $ATLASSIAN_SITE — either the API token is dead (an ANONYMOUS request returns this same 403, so 403 alone does not prove the token was even read) or the account $ATLASSIAN_EMAIL has no Confluence product access. Check the token first; Jira /rest/api/3/myself returning 401 with the same credentials confirms a dead token."
          ;;
        *)
          _conf_diag="HTTP $code from $ATLASSIAN_SITE/wiki/rest/api/user/current — unexpected; Confluence content left as-is."
          ;;
      esac

      if [ "$_conf_ok" != "1" ]; then
        echo "fetchConfluenceSkills: Confluence unavailable: $_conf_diag" >&2
        echo "fetchConfluenceSkills: skipping all ${toString (builtins.length confluenceSkills)} Confluence-backed skill file(s); previously fetched copies (if any) are untouched." >&2
      fi
      return 0
    }

    fetch_skill() {
      local page_id="$1"
      local skill_name="$2"
      local file_name="$3"
      local skill_dir="${config.home.homeDirectory}/${skillsDir}/$skill_name"
      local skill_file="$skill_dir/$file_name"

      mkdir -p "$skill_dir"

      # Load Atlassian env vars (activation scripts don't have .bashrc sourced)
      if [ -z "''${ATLASSIAN_API_TOKEN:-}" ]; then
        ${if isDarwin then ''
          export ATLASSIAN_SITE=$(/usr/bin/security find-generic-password -s atlassian-site -w 2>/dev/null || echo "")
          export ATLASSIAN_EMAIL=$(/usr/bin/security find-generic-password -s atlassian-email -w 2>/dev/null || echo "")
          export ATLASSIAN_API_TOKEN=$(/usr/bin/security find-generic-password -s atlassian-api-token -w 2>/dev/null || echo "")
          export ATLASSIAN_CLOUD_ID=$(/usr/bin/security find-generic-password -s atlassian-cloud-id -w 2>/dev/null || echo "")
        '' else ''
          if [ -r /run/secrets/atlassian_api_token ]; then
            export ATLASSIAN_SITE="$(cat /run/secrets/atlassian_site 2>/dev/null || echo "")"
            export ATLASSIAN_EMAIL="$(cat /run/secrets/atlassian_email 2>/dev/null || echo "")"
            export ATLASSIAN_API_TOKEN="$(cat /run/secrets/atlassian_api_token 2>/dev/null || echo "")"
            export ATLASSIAN_CLOUD_ID="$(cat /run/secrets/atlassian_cloud_id 2>/dev/null || echo "")"
          fi
        ''}
      fi

      # Skip if all required env vars aren't set
      if [ -z "''${ATLASSIAN_SITE:-}" ] || [ -z "''${ATLASSIAN_EMAIL:-}" ] || \
         [ -z "''${ATLASSIAN_API_TOKEN:-}" ] || [ -z "''${ATLASSIAN_CLOUD_ID:-}" ]; then
        echo "fetchConfluenceSkills: skipping $skill_name/$file_name (Atlassian env vars not set)"
        return 0
      fi

      # Classify auth/reachability before blaming the fetch. On failure this
      # already printed one detailed line; stay quiet per-page rather than
      # emitting N copies of the same WARNING.
      conf_preflight
      if [ "$_conf_ok" != "1" ]; then
        return 0
      fi

      echo "fetchConfluenceSkills: fetching $skill_name/$file_name (page $page_id)..."
      # Use configured nvim from profile so plugins (atlassian.lua) are loaded
      local nvim_bin="${config.home.homeDirectory}/.nix-profile/bin/nvim"
      if [ ! -x "$nvim_bin" ]; then
        # Fallback for macOS if not in nix profile
        nvim_bin="nvim"
      fi

      # FetchConfluencePage *inserts* at the cursor rather than replacing the
      # buffer, so fetching into $skill_file directly would append another full
      # copy of the page on every activation (this silently grew the k8s file to
      # 16MB / 940 copies, making each rebuild take ~40s). Always fetch into a
      # fresh empty temp file, then swap it in only if we got content — a failed
      # fetch leaves the previous copy intact.
      local tmp_file="$skill_dir/.$file_name.tmp.$$"
      rm -f "$skill_dir/.$file_name.tmp."*

      # Keep nvim's diagnostics instead of discarding them: a fetch that fails
      # AFTER a green preflight is a per-page problem (page deleted, no space
      # permission, atlassian.lua broken) and the reason is in this output.
      local log_file="$skill_dir/.$file_name.fetchlog.$$"
      rm -f "$skill_dir/.$file_name.fetchlog."*

      if PATH="${config.home.homeDirectory}/.nix-profile/bin:${pkgs.curl}/bin:$PATH" $nvim_bin --headless "$tmp_file" \
           -c "FetchConfluencePage $page_id" -c "write" -c "quit" >"$log_file" 2>&1 && [ -s "$tmp_file" ]; then
        mv -f "$tmp_file" "$skill_file"
        rm -f "$log_file"
        echo "fetchConfluenceSkills: $skill_name/$file_name updated"
      else
        rm -f "$tmp_file"
        # Credentials are known-good here, so ask about this specific page.
        local page_code
        page_code="$(${pkgs.curl}/bin/curl -sS -o /dev/null -w '%{http_code}' \
                      --max-time 20 \
                      -u "$ATLASSIAN_EMAIL:$ATLASSIAN_API_TOKEN" \
                      "https://$ATLASSIAN_SITE/wiki/rest/api/content/$page_id" 2>/dev/null || true)"
        # `|| true`, not `|| echo "000"` — see conf_preflight above.
        case "''${page_code:-000}" in
          200)
            # Deliberately NOT "not an access problem": this probe and
            # atlassian.lua hit DIFFERENT APIs. The probe is REST; the fetch
            # goes through the GraphQL gateway with an ARI built from
            # ATLASSIAN_CLOUD_ID. A wrong cloud id, or a denial that applies
            # only to the GraphQL path, reads 200 here and still fails there.
            echo "fetchConfluenceSkills: WARNING: page $page_id is readable over REST (HTTP 200) but the nvim fetch produced nothing. The fetch uses the GraphQL gateway, not REST, so this is most likely a client-side fault (atlassian.lua / nvim) or a bad ATLASSIAN_CLOUD_ID — see the nvim output below." >&2
            ;;
          404)
            echo "fetchConfluenceSkills: WARNING: page $page_id not found (HTTP 404) — deleted, moved, or not visible to $ATLASSIAN_EMAIL. Fix or drop the entry for $skill_name in users/dev/opencode-skills.nix." >&2
            ;;
          *)
            echo "fetchConfluenceSkills: WARNING: page $page_id returned HTTP $page_code." >&2
            ;;
        esac
        if [ -s "$log_file" ]; then
          echo "fetchConfluenceSkills: last lines of nvim output ($log_file):" >&2
          tail -n 5 "$log_file" >&2
        else
          rm -f "$log_file"
        fi
        echo "fetchConfluenceSkills: WARNING: failed to fetch $skill_name/$file_name (previous copy, if any, left intact)" >&2
      fi
    }

    ${fetchCommands}
  '';
in
{
  home.packages = [ coordinatorCmd agentWaitCmd ];

  home.file =
    mkSkills crossPlatformSkills
    // beadsReferences
    // superpowersSkills
    // shepherdingExtras
    // formattingSlackExtras
    // lib.optionalAttrs (isDarwin || isCloudbox) (
      mkSkills workOnlySkills
      // atlassianExtras
      // jsmExtras
      // monitoringDeploymentsExtras
    );

  # One-time tidy of the legacy ~/.config/opencode/skills/ tree after the move
  # to ~/.agents/skills/. linkGeneration already removes the old home-manager
  # symlinks; what it cannot remove is what activation and tools wrote there
  # themselves: the Confluence INTERNAL.md companions (and their temp/log
  # files) and python __pycache__ dirs next to deployed scripts. Those carry no
  # SKILL.md, so they never duplicate a skill; this only stops them lingering
  # as stale copies of internal content. Removes only those known files, then
  # prunes directories left EMPTY — anything else is left in place.
  #
  # A SKILL.md still present there afterwards is not ours (home-manager would
  # have removed its own link) and WOULD make opencode see that skill twice with
  # an undefined winner, so it is reported rather than deleted.
  home.activation.cleanupLegacySkillsDir =
    lib.hm.dag.entryAfter ["linkGeneration"] ''
      legacy="${config.home.homeDirectory}/${legacySkillsDir}"
      if [ -d "$legacy" ]; then
        # Companions are MOVED, not deleted, when the new location has none:
        # the Confluence fetch can fail (VPN down, dead token) and leaves the
        # previous copy in place by design, so deleting here would lose it.
        ${lib.concatMapStringsSep "\n" (s: ''
          old="$legacy/${s.skillName}/${s.fileName}"
          new="${config.home.homeDirectory}/${skillsDir}/${s.skillName}/${s.fileName}"
          if [ -f "$old" ] && [ ! -L "$old" ] && [ ! -e "$new" ]; then
            run mkdir -p "$(dirname "$new")"
            run mv "$old" "$new"
          fi
          run rm -f "$old" \
                    "$legacy/${s.skillName}/.${s.fileName}.tmp."* \
                    "$legacy/${s.skillName}/.${s.fileName}.fetchlog."*
        '') confluenceSkills}
        for d in "$legacy"/*/; do
          # if/then, not `[ ] && run`: a false test would end the loop with
          # status 1 and abort activation under set -e.
          if [ -d "$d/__pycache__" ]; then run rm -rf "$d/__pycache__"; fi
        done
        run find "$legacy" -mindepth 1 -depth -type d -empty -delete
        run rmdir "$legacy" 2>/dev/null || true
        for f in "$legacy"/*/SKILL.md; do
          [ -e "$f" ] || [ -L "$f" ] || continue
          echo "cleanupLegacySkillsDir: WARNING: $f is not managed by home-manager and shadows ~/${skillsDir}/ (opencode sees the skill twice, winner undefined). Move it or delete it." >&2
        done
      fi
    '';

  # Fetch Confluence-based skills during activation (macOS + cloudbox only)
  home.activation.fetchConfluenceSkills = lib.mkIf
    ((isDarwin || isCloudbox) && confluenceSkills != [])
    # After the legacy cleanup, so a companion migrated from the old location
    # is then refreshed in place rather than racing it.
    (lib.hm.dag.entryAfter ["writeBoundary" "cleanupLegacySkillsDir"] fetchConfluenceSkillsScript);
}
