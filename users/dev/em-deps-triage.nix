# Daily eternal-machinery Renovate triage (devbox).
#
# Renovate automerges its green PRs on its own (eternal-machinery
# .github/renovate.json5). It cannot fix a red one, or merge what never automerges: the
# nixpkgs pin and the PRs labelled deps-worker (majors, 0.x minors, the devenv modules), which
# a worker ports, adversarially reviews and merges (Jonathan, 12-29: "I want everything to
# merge in this repo"). Once a day this runs origin/main's `bin/deps-triage` from the
# eternal-machinery repo. The script lists the open Renovate PRs, and only when one is red,
# is the green nixpkgs pin, is a green deps-worker PR, or has been open over 3 days, it
# launches ONE headless goose deps worker (`honk launch`, tag eternal-machinery) in a fresh
# worktree. A PR at the same head sha is offered again only for a new reason or once its age
# crosses another 3-day mark, and at most 3 times in all. A quiet day is one `gh pr list` call. The full story is in
# eternal-machinery docs/runbooks/renovate.md, "Keeping them merging".
#
# Jonathan, 12-23: "get a devbox deps-worker running to keep eternal-machinery dependabot PRs
# merging".
#
# The script is read from origin/main after a fetch, never from the root checkout's working
# tree: the root runs the live stack and may sit behind main. EM_DEPS_TRIAGE_ROOT points the
# script at the root, so it adds its worktree there.
#
# 15:00 UTC: after the 09:00 UTC Renovate run (eternal-machinery .github/workflows/renovate.yml)
# has had time for its PRs' CI (~35 min each, at most 6 open).
#
# FAILURE ALERTS. A failed run (fetch, gh or honk failing, or exit 2: a PR past its cap of 3
# launched workers, held for a person) posts one pigeon /alert per failure streak, as
# gift-scout.nix does: a marker suppresses repeats and ExecStartPost clears it on success.
#
# Stop it: `systemctl --user stop em-deps-triage.timer`. Run it by hand:
# `systemctl --user start em-deps-triage`.
{ config, pkgs, lib, isDevbox, ... }:

let
  marker = "%h/.local/state/em-deps-triage/unit-failure-alerted";

  failScript = pkgs.writeShellScript "em-deps-triage-failed" ''
    set -u
    marker=$1
    [ -e "$marker" ] && exit 0
    last=$(journalctl --user -u em-deps-triage -n 5 -o cat 2>/dev/null | tail -n 3 | tr '\n' ' ')
    text="em-deps-triage (devbox): the eternal-machinery Renovate triage failed or holds a PR for a person. Repeats are suppressed until a run succeeds. Last lines: $last"
    body=$(jq -n --arg t "$text" '{text: $t, severity: "warning"}')
    token=$(cat /run/secrets/pigeon_daemon_auth_token 2>/dev/null || true)
    auth=()
    [ -n "$token" ] && auth=(-H "Authorization: Bearer $token")
    if curl -fsS -m 15 "''${auth[@]}" -H 'Content-Type: application/json' \
        -d "$body" http://127.0.0.1:4731/alert >/dev/null; then
      mkdir -p "$(dirname "$marker")" && touch "$marker"
    else
      echo "ALERT NOT DELIVERED: $text" >&2
      exit 1
    fi
  '';
in
lib.mkIf isDevbox {
  systemd.user.services.em-deps-triage-failed = {
    Unit.Description = "em-deps-triage: alert that the Renovate triage failed (once per failure streak)";
    Service = {
      Type = "oneshot";
      ExecStart = "${failScript} ${marker}";
      Environment = [ "PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq pkgs.systemd ]}" ];
    };
  };

  home.file.".local/bin/em-deps-triage" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail
      PATH="${lib.makeBinPath [
        pkgs.coreutils
        pkgs.bash
        pkgs.git
        pkgs.gh
        pkgs.jq
        pkgs.gnugrep
        pkgs.util-linux
        pkgs.hostname
        pkgs.gawk
        pkgs.psmisc
      ]}:$HOME/.nix-profile/bin:$PATH"

      # As the em curator units do: gh reads the sops token, not only ~/.config/gh.
      if [ -r /run/secrets/github_api_token ]; then
        GH_TOKEN="$(cat /run/secrets/github_api_token)"
        export GH_TOKEN
      fi

      ROOT="$HOME/projects/eternal-machinery"
      git -C "$ROOT" fetch -q origin main
      script="$(mktemp)"
      trap 'rm -f "$script"' EXIT
      git -C "$ROOT" show origin/main:bin/deps-triage > "$script"
      EM_DEPS_TRIAGE_ROOT="$ROOT" exec bash "$script"
    '';
  };

  systemd.user.services.em-deps-triage = {
    Unit = {
      Description = "Triage eternal-machinery Renovate PRs (launches one goose deps worker only when one needs a hand)";
      After = [ "network-online.target" ];
      OnFailure = [ "em-deps-triage-failed.service" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/em-deps-triage";
      # Runs only after a successful run: re-arms the failure alert.
      ExecStartPost = "${pkgs.coreutils}/bin/rm -f ${marker}";
      StandardOutput = "journal";
      StandardError = "journal";
      TimeoutStartSec = "10min";
      MemoryMax = "1G";
      MemorySwapMax = "0";
      Environment = [
        "HOME=%h"
        "PATH=${pkgs.git}/bin:/run/current-system/sw/bin"
      ];
    };
  };

  systemd.user.timers.em-deps-triage = {
    Unit = {
      Description = "eternal-machinery Renovate triage timer";
    };
    Timer = {
      OnCalendar = "*-*-* 15:00:00 UTC";
      Persistent = true;
      RandomizedDelaySec = "10min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };
}
