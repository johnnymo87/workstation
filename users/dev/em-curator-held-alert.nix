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
# USAGE (called by em-skill-curator, em-persona-curator and em-journal-curator):
#   em-curator-held-alert <curator-name> <label> <run-folder-or-empty> [skipped|opened] [all]
# `skipped` (the default) from the exit-3 branch: an open PR stopped tonight's run.
# `opened` right after a run that may have opened a held draft (skill curator exit 4,
# persona curator exit 0), so Jonathan hears the same day, not the next night.
# `all` counts every open PR with <label>, ready ones too, as waiting for Jonathan. The persona
# curator passes it: its PRs never auto-merge, each waits for his review (Jonathan, 2026-12-22,
# "let's ask it not to auto-merge"), so a ready one stops the next weekly run just as a draft does.
# The journal curator never opens a draft (its held PRs are ready, titled HOLD); it
# calls this from its exit-3 branch for the conflicting case below.
# It lists the open PRs with <label> in the eternal-machinery root. If any is a
# draft, or GitHub says it conflicts with main, it sends ONE swarm message to
# stall-watch's coordinator through pigeon (the way bin/skill-auditor's notify()
# does), naming each. A conflicting PR gets no CI and never merges, so the curator
# skips every night after it: the curators make their commit on the commit they read
# (eternal-machinery y09nd), and a conflict means main changed a file they write. Any
# other open PR (auto-merge waiting on CI) does not alert, unless `all` is given. A gh or pigeon failure is
# logged and never fatal: the script always exits 0.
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
      EVENT="''${4:-skipped}"
      SCOPE="''${5:-held}"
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
        --json number,url,title,isDraft,createdAt,mergeable)" \
        || { log "gh pr list --label $LABEL failed; no alert."; exit 0; }

      # The swarm message body, empty when no open PR is a draft or conflicts with main.
      body="$(printf '%s' "$prs" | python3 -I -c '
      import json, sys
      name, to, folder, event, scope = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
      prs = json.load(sys.stdin)
      drafts = [p for p in prs if p.get("isDraft")]
      conflicted = [p for p in prs if not p.get("isDraft") and p.get("mergeable") == "CONFLICTING"]
      waiting = [p for p in prs if not p.get("isDraft") and p not in conflicted] if scope == "all" else []
      if not drafts and not conflicted and not waiting:
          sys.exit(0)
      def line(p):
          return "- #%s %s (opened %s) %s" % (p["number"], p["title"], p["createdAt"][:10], p["url"])
      parts = []
      if drafts:
          if event == "opened":
              head = "For Jonathan, please tell him in plain words: the %s run tonight opened a pull request that its fact check held as a draft." % name
          else:
              head = "For Jonathan, please tell him in plain words: the %s run tonight was skipped because a held draft pull request is still open." % name
          parts.append(head + "\n" + "\n".join(line(p) for p in drafts)
                       + "\nOnly Jonathan releases a held draft: he marks it ready, or closes it. Do not mark it ready, merge it "
                       "or close it yourself; only pass this on. Until he does, the %s skips every night." % name)
      if waiting:
          if event == "opened":
              head = "For Jonathan, please tell him in plain words: the %s run opened a pull request for his review. It never merges by itself." % name
          else:
              head = "For Jonathan, please tell him in plain words: the %s run was skipped because its pull request still waits for his review." % name
          parts.append(head + "\n" + "\n".join(line(p) for p in waiting)
                       + "\nOnly Jonathan merges or closes it. Do not merge it or close it yourself; only pass this on. "
                       "Until he does, each %s run benches and opens nothing new." % name)
      if conflicted:
          parts.append("For Jonathan, please tell him in plain words: the %s is stopped because its open pull request "
                       "conflicts with main (main changed a file it writes after the run read it). GitHub runs no CI on it "
                       "and it never merges by itself, so the %s skips every night until a person resolves or closes it.\n" % (name, name)
                       + "\n".join(line(p) for p in conflicted))
      text = "\n\n".join(parts)
      if folder:
          text += "\nTonight'"'"'s run folder: " + folder
      print(json.dumps({"from": "em-curator-held-alert", "to": to, "kind": "result", "priority": "normal",
                        "payload": text.replace("</swarm_message>", "</swarm-message>")}))
      ' "$NAME" "$NOTIFY_TO" "$RUN_FOLDER" "$EVENT" "$SCOPE")" \
        || { log "could not read the PR list or build the message; no alert."; exit 0; }

      if [ -z "$body" ]; then
        log "no open PR with label $LABEL that waits for a person ($SCOPE); no alert."
        exit 0
      fi

      token=""
      [ -r "$PIGEON_TOKEN_FILE" ] && token="$(cat "$PIGEON_TOKEN_FILE")"
      # The token goes in through a file descriptor (printf is a builtin), never in argv.
      send() {
        if [ -n "$token" ]; then
          printf '%s' "$body" | curl -fsS -m 20 -X POST "$PIGEON_URL/swarm/send" -H 'Content-Type: application/json' \
            -H @<(printf 'Authorization: Bearer %s\n' "$token") --data-binary @- >/dev/null
        else
          printf '%s' "$body" | curl -fsS -m 20 -X POST "$PIGEON_URL/swarm/send" -H 'Content-Type: application/json' \
            --data-binary @- >/dev/null
        fi
      }
      send \
        || { log "swarm message to $NOTIFY_TO failed"; exit 0; }
      log "held-draft or conflict alert sent to $NOTIFY_TO"
      exit 0
    '';
  };
}
