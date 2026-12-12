# Standalone MCP server catalog for honkd (Goose sessions).
#
# Generates ~/.config/honk/mcp-catalog.json on every home-manager switch so
# honkd and enabling-mcp-servers no longer depend on ~/.config/opencode/opencode.json.
#
# Schema: { "mcp": { "<name>": { ... } } } — the exact shape honkd's
# --mcp-catalog loader (crates/honkd/src/mcp/catalog.rs) expects.
#
# Every server is disabled by default (`enabled: false`) and enabled per
# session via honk chat `/mcp enable` or the `swarm__mcp_*` self-grant tools.
# Credentials stay OUT of the catalog: every entry carries only a `{file:...}`
# reference that honkd's wrapper resolves at server spawn time.
{ config, lib, pkgs, localPkgs, isCloudbox, isDevbox, ... }:

let
  isDarwin = pkgs.stdenv.isDarwin;

  # ---------------------------------------------------------------------------
  # MCP server wrapper derivations
  # ---------------------------------------------------------------------------

  # Atlassian MCP v2 wrapper: reads site URL from credentials at runtime so
  # org-identifying URLs stay out of version control.
  mkAtlassianMcp = { name, port, keychainService, sopsSecret }: pkgs.writeShellApplication {
    inherit name;
    runtimeInputs = [ pkgs.nodejs ];
    text =
      let
        siteRead = if isDarwin
          then ''SITE="$(/usr/bin/security find-generic-password -s ${keychainService} -w 2>/dev/null || true)"''
          else ''SITE="$(cat /run/secrets/${sopsSecret} 2>/dev/null || true)"'';
      in ''
        ${siteRead}
        if [ -z "''${SITE:-}" ]; then
          echo "${name}: could not read atlassian site" >&2
          exit 1
        fi
        exec npx -y mcp-remote@0.1.38 https://mcp.atlassian.com/v2/mcp ${toString port} --resource "https://''${SITE}/"
      '';
  };

  atlassian-mcp = mkAtlassianMcp {
    name = "atlassian-mcp";
    port = 3334;
    keychainService = "atlassian-site";
    sopsSecret = "atlassian_site";
  };

  pagerduty-mcp = pkgs.writeShellApplication {
    name = "pagerduty-mcp";
    runtimeInputs = [ pkgs.uv ];
    text = ''
      exec uvx --from 'pagerduty-mcp==0.17.0' pagerduty-mcp --enable-write-tools "$@"
    '';
  };

  rollbar-mcp = pkgs.writeShellApplication {
    name = "rollbar-mcp";
    runtimeInputs = [ pkgs.nodejs ];
    text = ''
      exec npx -y '@rollbar/mcp-server@0.5.0' "$@"
    '';
  };

  devcycle-mcp = "${localPkgs.dvc}/bin/dvc-mcp";

  figmaImageDir = "/tmp/opencode/figma-images";
  figmaMcpCommand = [
    "${localPkgs.figma-mcp-server}/bin/figma-mcp-server"
    "--stdio"
    "--env" "/dev/null"
    "--image-dir" figmaImageDir
  ];

  slackUploadStagingDir = "/tmp/opencode/slack-uploads";

  # ---------------------------------------------------------------------------
  # Credential indirection ({file:...} references, never plaintext values)
  # ---------------------------------------------------------------------------

  darwinSecretsDir = "$HOME/.config/honk/secrets";

  secretRef = name:
    if isDarwin
    then "{file:~/.config/honk/secrets/${name}}"
    else "{file:/run/secrets/${name}}";

  keychainMirror = { name, service, flag }: ''
    ${flag}=0
    if _kc_val="$(/usr/bin/security find-generic-password -s ${service} -w 2>/dev/null)" && [ -n "$_kc_val" ]; then
      mkdir -p ${darwinSecretsDir}
      chmod 700 ${darwinSecretsDir}
      ( umask 077; printf '%s' "$_kc_val" > ${darwinSecretsDir}/${name} )
      ${flag}=1
    else
      rm -f ${darwinSecretsDir}/${name}
    fi
    unset _kc_val
  '';

  sopsPresent = { name, flag }: ''
    ${flag}=0
    [ -r /run/secrets/${name} ] && ${flag}=1
  '';

  # Explicit list of sops secrets that can be referenced from mcp-catalog.json.
  # Cannot glob /run/secrets/* because sops-nix points /run/secrets at a
  # root:keys 0710 directory (traversable, not listable by dev).
  mcpSopsSecretNames = [
    "dd_pat"
    "slack_mcp_xoxp_token"
    "pagerduty_user_api_key"
    "rollbar_access_token"
    "figma_access_token"
    "devcycle_client_id"
    "devcycle_client_secret"
    "devcycle_project_key"
  ];

  # ---------------------------------------------------------------------------
  # Static base catalog (non-secret-gated entries)
  # ---------------------------------------------------------------------------

  staticMcp = {
    notion = {
      type = "remote";
      url = "https://mcp.notion.com/mcp";
      enabled = false;
    };
    wiz = {
      type = "remote";
      url = "https://mcp.app.wiz.io/";
      enabled = false;
    };
  } // lib.optionalAttrs (isCloudbox || isDarwin) {
    atlassian = {
      type = "local";
      command = [ "${atlassian-mcp}/bin/atlassian-mcp" ];
      enabled = false;
    };
  } // lib.optionalAttrs isDevbox {
    whatsapp = {
      type = "local";
      command = [ "${localPkgs.whatsapp-mcp}/bin/whatsapp-mcp" "mcp" ];
      enabled = false;
    };
  };

  mcpCatalogBaseFile = pkgs.writeText "mcp-catalog.base.json"
    (builtins.toJSON { mcp = staticMcp; });

  # Helper snippet to update the in-progress staging file via jq.
  # All secret-gated entries are overlaid onto `$staging` before a single
  # atomic `mv` into `$catalog`.
  overlayWorkServers =
    let
      credCheck = { name, service, flag }:
        if isDarwin
        then keychainMirror { inherit name service flag; }
        else sopsPresent { inherit name flag; };
      sourceLabel = if isDarwin then "Keychain" else "sops";
    in ''
      # --- Basecamp (macOS only) ---
      ${lib.optionalString isDarwin ''
        bc_username="$(/usr/bin/security find-generic-password -a basecamp-mcp -s basecamp-mcp-username -w 2>/dev/null || true)"
        ${keychainMirror { name = "basecamp_mcp_username"; service = "basecamp-mcp-username"; flag = "have_bc_user"; }}
        ${keychainMirror { name = "basecamp_mcp_password"; service = "basecamp-mcp-password"; flag = "have_bc_pass"; }}
        ${keychainMirror { name = "basecamp_account_id"; service = "basecamp-account-id"; flag = "have_bc_acct"; }}
        if [[ "$have_bc_user" -eq 1 && "$have_bc_pass" -eq 1 && "$have_bc_acct" -eq 1 ]]; then
          next="$(mktemp "''${catalog}.tmp.XXXXXX")"
          ${pkgs.jq}/bin/jq \
            --arg user "${secretRef "basecamp_mcp_username"}" \
            --arg pass "${secretRef "basecamp_mcp_password"}" \
            --arg home "$HOME" \
            --arg ua_user "''${bc_username}" \
            --arg account_id "${secretRef "basecamp_account_id"}" \
            '.mcp.basecamp = {
              "type": "local",
              "command": [
                ($home + "/Code/Basecamp-MCP-Server/.venv/bin/python"),
                ($home + "/Code/Basecamp-MCP-Server/basecamp_fastmcp.py")
              ],
              "enabled": false,
              "environment": {
                "BASECAMP_USERNAME": $user,
                "BASECAMP_PASSWORD": $pass,
                "BASECAMP_ACCOUNT_ID": $account_id,
                "USER_AGENT": ("Basecamp MCP Server (" + $ua_user + ")")
              }
            }' "$staging" > "$next"
          mv "$next" "$staging"
        else
          echo "mcp-catalog: basecamp not configured (optional) -- no Basecamp credentials in Keychain; omitting mcp.basecamp." >&2
        fi
        unset bc_username
      ''}

      # --- Slack + Slack-RO ---
      ${credCheck { name = "slack_mcp_xoxp_token"; service = "slack-mcp-xoxp-token"; flag = "have_xoxp"; }}
      if [[ "$have_xoxp" -eq 1 ]]; then
        mkdir -p "${slackUploadStagingDir}" || true
        next="$(mktemp "''${catalog}.tmp.XXXXXX")"
        ${pkgs.jq}/bin/jq \
          --arg xoxp "${secretRef "slack_mcp_xoxp_token"}" \
          --arg bin "${localPkgs.slack-mcp-server}/bin/slack-mcp-server" \
          --arg uploads "${slackUploadStagingDir}" \
          --arg sigcmd "${config.home.homeDirectory}/.nix-profile/bin/agent-model-signature" \
          '.mcp.slack = {
            "type": "local",
            "command": [$bin, "--transport", "stdio"],
            "enabled": false,
            "timeout": 75000,
            "environment": {
              "SLACK_MCP_XOXP_TOKEN": $xoxp,
              "SLACK_MCP_ADD_MESSAGE_TOOL": "true",
              "SLACK_MCP_ATTACHMENT_TOOL": "true",
              "SLACK_MCP_FILE_UPLOAD_TOOL": "true",
              "SLACK_MCP_FILE_UPLOAD_PATHS": $uploads,
              "SLACK_MCP_SIGNATURE_CMD": $sigcmd,
              "SLACK_MCP_LOG_LEVEL": "warn"
            }
          }
          | .mcp."slack-ro" = {
            "type": "local",
            "command": [$bin, "--transport", "stdio"],
            "enabled": false,
            "timeout": 75000,
            "environment": {
              "SLACK_MCP_XOXP_TOKEN": $xoxp,
              "SLACK_MCP_ATTACHMENT_TOOL": "true",
              "SLACK_MCP_LOG_LEVEL": "warn"
            }
          }' "$staging" > "$next"
        mv "$next" "$staging"
      else
        echo "mcp-catalog: slack not configured (optional) -- no slack_mcp_xoxp_token in ${sourceLabel}; omitting mcp.slack + mcp.slack-ro." >&2
      fi

      # --- PagerDuty ---
      ${credCheck { name = "pagerduty_user_api_key"; service = "pagerduty-user-api-key"; flag = "have_pd"; }}
      if [[ "$have_pd" -eq 1 ]]; then
        next="$(mktemp "''${catalog}.tmp.XXXXXX")"
        ${pkgs.jq}/bin/jq \
          --arg command "${pagerduty-mcp}/bin/pagerduty-mcp" \
          --arg api_key "${secretRef "pagerduty_user_api_key"}" \
          '.mcp.pagerduty = {
            "type": "local",
            "command": [$command],
            "enabled": false,
            "environment": {
              "PAGERDUTY_USER_API_KEY": $api_key
            }
          }' "$staging" > "$next"
        mv "$next" "$staging"
      else
        echo "mcp-catalog: pagerduty not configured (optional) -- no pagerduty_user_api_key in ${sourceLabel}; omitting mcp.pagerduty." >&2
      fi

      # --- Rollbar ---
      ${credCheck { name = "rollbar_access_token"; service = "rollbar-access-token"; flag = "have_rollbar"; }}
      if [[ "$have_rollbar" -eq 1 ]]; then
        next="$(mktemp "''${catalog}.tmp.XXXXXX")"
        ${pkgs.jq}/bin/jq \
          --arg command "${rollbar-mcp}/bin/rollbar-mcp" \
          --arg token "${secretRef "rollbar_access_token"}" \
          '.mcp.rollbar = {
            "type": "local",
            "command": [$command],
            "enabled": false,
            "environment": {
              "ROLLBAR_ACCESS_TOKEN": $token
            }
          }' "$staging" > "$next"
        mv "$next" "$staging"
      else
        echo "mcp-catalog: rollbar not configured (optional) -- no rollbar_access_token in ${sourceLabel}; omitting mcp.rollbar." >&2
      fi

      # --- Figma ---
      ${credCheck { name = "figma_access_token"; service = "figma-access-token"; flag = "have_figma"; }}
      if [[ "$have_figma" -eq 1 ]]; then
        next="$(mktemp "''${catalog}.tmp.XXXXXX")"
        ${pkgs.jq}/bin/jq \
          --argjson command ${lib.escapeShellArg (builtins.toJSON figmaMcpCommand)} \
          --arg token "${secretRef "figma_access_token"}" \
          '.mcp.figma = {
            "type": "local",
            "command": $command,
            "enabled": false,
            "environment": {
              "FIGMA_API_KEY": $token
            }
          }' "$staging" > "$next"
        mv "$next" "$staging"
      else
        echo "mcp-catalog: figma not configured (optional) -- no figma_access_token in ${sourceLabel}; omitting mcp.figma." >&2
      fi

      # --- DevCycle ---
      ${credCheck { name = "devcycle_client_id"; service = "devcycle-client-id"; flag = "have_dvc_id"; }}
      ${credCheck { name = "devcycle_client_secret"; service = "devcycle-client-secret"; flag = "have_dvc_secret"; }}
      ${credCheck { name = "devcycle_project_key"; service = "devcycle-project-key"; flag = "have_dvc_pk"; }}
      have_dvc_creds=0
      [[ "$have_dvc_id" -eq 1 && "$have_dvc_secret" -eq 1 ]] && have_dvc_creds=1
      have_dvc_sso=0
      [[ -f "$HOME/.config/devcycle/auth.yml" ]] && have_dvc_sso=1
      if [[ "$have_dvc_creds" -eq 1 || "$have_dvc_sso" -eq 1 ]]; then
        dvc_env="{}"
        if [[ "$have_dvc_creds" -eq 1 ]]; then
          dvc_env="$(${pkgs.jq}/bin/jq -n \
            --arg id "${secretRef "devcycle_client_id"}" \
            --arg secret "${secretRef "devcycle_client_secret"}" \
            --arg pk "${secretRef "devcycle_project_key"}" \
            --argjson have_pk "$have_dvc_pk" \
            '{DEVCYCLE_CLIENT_ID: $id, DEVCYCLE_CLIENT_SECRET: $secret}
             + (if $have_pk == 1 then {DEVCYCLE_PROJECT_KEY: $pk} else {} end)')"
        fi
        next="$(mktemp "''${catalog}.tmp.XXXXXX")"
        ${pkgs.jq}/bin/jq \
          --arg command "${devcycle-mcp}" \
          --argjson env "$dvc_env" \
          '.mcp.devcycle = ({
            "type": "local",
            "command": [$command],
            "enabled": false
          } + (if ($env | length) > 0 then {environment: $env} else {} end))' "$staging" > "$next"
        mv "$next" "$staging"
      else
        echo "mcp-catalog: devcycle not configured (optional) -- no devcycle credentials in ${sourceLabel} and no ~/.config/devcycle/auth.yml; omitting mcp.devcycle." >&2
      fi

      # --- Datadog ---
      ${credCheck { name = "dd_pat"; service = "dd-pat"; flag = "have_pat"; }}
      if [[ "$have_pat" -eq 1 ]]; then
        next="$(mktemp "''${catalog}.tmp.XXXXXX")"
        ${pkgs.jq}/bin/jq \
          --arg url "https://mcp.us3.datadoghq.com/v1/mcp?toolsets=all" \
          --arg pat "${secretRef "dd_pat"}" \
          '.mcp.datadog = {
            "type": "remote",
            "url": $url,
            "enabled": false,
            "oauth": false,
            "headers": {
              "Authorization": ("Bearer " + $pat)
            }
          }' "$staging" > "$next"
        mv "$next" "$staging"
      else
        echo "mcp-catalog: datadog not configured (optional) -- no dd_pat in ${sourceLabel}; omitting mcp.datadog." >&2
      fi
    '';

in
{
  # Generate ~/.config/honk/mcp-catalog.json cleanly from scratch on every switch.
  # Unlike opencode.json's runtime-preserving merge, no retired entries can linger.
  home.activation.generateMcpCatalog = lib.hm.dag.entryAfter [ "writeBoundary" "linkGeneration" ] ''
    set -euo pipefail

    catalog="$HOME/.config/honk/mcp-catalog.json"
    mkdir -p "$(dirname "$catalog")"

    staging="$(mktemp "''${catalog}.tmp.XXXXXX")"
    ${pkgs.jq}/bin/jq -S '.' "${mcpCatalogBaseFile}" > "$staging"

    ${lib.optionalString (isCloudbox || isDarwin) overlayWorkServers}

    final="$(mktemp "''${catalog}.tmp.XXXXXX")"
    ${pkgs.jq}/bin/jq -S '.' "$staging" > "$final"
    rm -f "$staging"
    chmod 600 "$final"
    mv "$final" "$catalog"
  '';

  # Regression guard: assert no sops plaintext ever lands in mcp-catalog.json.
  home.activation.assertMcpCatalogHasNoSecrets = lib.mkIf isCloudbox
    (lib.hm.dag.entryAfter [ "generateMcpCatalog" ] ''
      set -euo pipefail

      catalog="$HOME/.config/honk/mcp-catalog.json"

      if [[ ! -f "$catalog" ]] || [ ! -d /run/secrets ]; then
        echo "mcp-catalog secrets guard: skipped (no catalog or no /run/secrets on this host)." >&2
      else
        leaked=0
        checked=0
        for name in ${lib.concatStringsSep " " mcpSopsSecretNames}; do
          secret="/run/secrets/$name"
          [ -r "$secret" ] || continue
          value="$(tr -d '\n' < "$secret")"
          [ "''${#value}" -ge 16 ] || continue
          checked=$((checked + 1))
          if ${pkgs.gnugrep}/bin/grep -qF -- "$value" "$catalog" 2>/dev/null; then
            echo "mcp-catalog secrets guard: !! PLAINTEXT of sops secret '$name' found in $catalog" >&2
            leaked=1
          fi
        done
        unset value

        if [ "$checked" -eq 0 ]; then
          echo "mcp-catalog secrets guard: WARNING — checked 0 secrets; guard is not actually verifying anything." >&2
        fi

        if [ "$leaked" = "1" ]; then
          {
            echo "mcp-catalog secrets guard: the catalog must reference secrets, not contain them."
            echo "mcp-catalog secrets guard: use \`secretRef \"<name>\"\` in users/dev/mcp-catalog.nix"
            echo "mcp-catalog secrets guard: after fixing, ROTATE the named credential — it has been on disk in cleartext."
          } >&2
        fi
      fi
    '');
}
