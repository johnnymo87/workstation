# Tell Jonathan when a held curator draft makes a night skip the curator (devbox).
#
# The eternal-machinery curators (skill `bin/skill-curator`, persona
# `bin/persona-curator`, journal `bin/journal-curator`) refuse to run (exit 3)
# while a PR with their label is open. A fact-check hold opens that PR as a
# DRAFT that only Jonathan releases, so every later night exits 3 and nothing
# says so: the wrappers log "pr-open" and the status file shows it, no one reads
# either. Jonathan, 2026-12-14, "yes please" to: alert him when a held curator
# draft makes a night skip the curator.
#
# USAGE (called by em-skill-curator, em-persona-curator and em-journal-curator
# from their exit-3 branch):
#   em-curator-held-alert <curator-name> <label> <run-folder-or-empty>
# It lists the open PRs with <label> in the eternal-machinery root. If any is a
# draft it sends ONE swarm message to stall-watch's coordinator through pigeon
# (the way bin/skill-auditor's notify() does), naming every held draft. A
# non-draft open PR (auto-merge waiting on CI) does not alert. A gh or pigeon
# failure is logged and never fatal: the script always exits 0.
#
# Overrides: EM_CURATOR_ALERT_TO (the session told), PIGEON_URL
# (http://127.0.0.1:4731), PIGEON_TOKEN_FILE (/run/secrets/pigeon_daemon_auth_token),
# EM_CURATOR_ALERT_ROOT (the repo root to run gh in).
#
# Needs a devbox rebuild (home-manager switch) to take effect.
{ config, pkgs, lib, isDevbox, ... }:

lib.mkIf isDevbox {
  home.file.".local/bin/em-curator-held-alert" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -uo pipefail

      PATH="${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.gh pkgs.python3 ]}:$PATH"

      NAME="''${1:-curator}"
      LABEL="''${2:-}"
      RUN_FOLDER="''${3:-}"
      ROOT="''${EM_CURATOR_ALERT_ROOT:-$HOME/projects/eternal-machinery}"
      NOTIFY_TO="''${EM_CURATOR_ALERT_TO:-gse_c82dc1cc-cd47-50fd-a5a2-7860b54abc20}"
      PIGEON_URL="''${PIGEON_URL:-http://127.0.0.1:4731}"
      PIGEON_TOKEN_FILE="''${PIGEON_TOKEN_FILE:-/run/secrets/pigeon_daemon_auth_token}"

      log() { echo "[em-curator-held-alert $NAME] $(date '+%Y-%m-%d %H:%M:%S') $*"; }

      if [ -z "$LABEL" ]; then
        log "no label given; nothing to check."
        exit 0
      fi

      # systemd user units inherit a minimal env; give gh the token as the curator
      # wrappers do. Never echoed.
      if [ -z "''${GH_TOKEN:-}" ] && [ -r /run/secrets/github_api_token ]; then
        GH_TOKEN="$(cat /run/secrets/github_api_token)"
        export GH_TOKEN
      fi

      prs="$(cd "$ROOT" 2>/dev/null && timeout 60 gh pr list --label "$LABEL" --state open \
        --json number,url,title,isDraft,createdAt)" \
        || { log "gh pr list --label $LABEL failed; no alert."; exit 0; }

      # The swarm message body, empty when no open PR is a draft.
      body="$(printf '%s' "$prs" | python3 -I -c '
      import json, sys
      name, to, folder = sys.argv[1], sys.argv[2], sys.argv[3]
      drafts = [p for p in json.load(sys.stdin) if p.get("isDraft")]
      if not drafts:
          sys.exit(0)
      lines = []
      for p in drafts:
          lines.append("%s skipped tonight'"'"'s run: its draft PR #%s (%s, opened %s) is held and waits for you. %s" % (
              name, p["number"], p["title"], p["createdAt"][:10], p["url"]))
      text = "\n".join(lines)
      text += "\nMerge it (mark ready) or close it to let the next night run."
      if folder:
          text += "\nTonight'"'"'s run folder: " + folder
      print(json.dumps({"from": "em-curator-held-alert", "to": to, "kind": "result", "priority": "normal",
                        "payload": text.replace("</swarm_message>", "</swarm-message>")}))
      ' "$NAME" "$NOTIFY_TO" "$RUN_FOLDER")" \
        || { log "could not read the PR list or build the message; no alert."; exit 0; }

      if [ -z "$body" ]; then
        log "no open draft PR with label $LABEL; no alert."
        exit 0
      fi

      token=""
      [ -r "$PIGEON_TOKEN_FILE" ] && token="$(cat "$PIGEON_TOKEN_FILE")"
      printf '%s' "$body" | curl -fsS -m 20 -X POST "$PIGEON_URL/swarm/send" -H 'Content-Type: application/json' \
        ''${token:+-H "Authorization: Bearer $token"} --data-binary @- >/dev/null \
        || { log "swarm message to $NOTIFY_TO failed"; exit 0; }
      log "held-draft alert sent to $NOTIFY_TO"
      exit 0
    '';
  };
}
