# Daily watcher for newer agent twin models on cloudbox.
# Queries local teamclaude (Anthropic /v1/models), local codex-lb (/v1/models,
# skipped cleanly if unreachable/unconfigured), and Vertex publisher models
# (optional, via gcloud ADC). Opens an auto-merge PR labelled `model-bump`
# bumping users/dev/agent-twin-models.nix when a newer version appears.
{ pkgs, lib, localPkgs, isCloudbox, ... }:

let
  wrapper = pkgs.writeShellApplication {
    name = "twin-model-watch-run";
    runtimeInputs = [ localPkgs.twin-model-watch pkgs.coreutils ];
    text = ''
      if [ -r /run/secrets/github_api_token ]; then
        GH_TOKEN="$(cat /run/secrets/github_api_token)"
        export GH_TOKEN
      fi
      if [ -r /run/secrets/google_cloud_project ]; then
        GOOGLE_CLOUD_PROJECT="$(cat /run/secrets/google_cloud_project)"
        export GOOGLE_CLOUD_PROJECT
      fi
      exec twin-model-watch "$@"
    '';
  };
in
lib.mkIf isCloudbox {
  home.packages = [ localPkgs.twin-model-watch ];

  systemd.user.services.twin-model-watch = {
    Unit = {
      Description = "Watch provider model lists and open model-bump PRs for agent twins";
      After = [ "network-online.target" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${wrapper}/bin/twin-model-watch-run";
      MemoryMax = "1G";
      TimeoutStartSec = "5m";
    };
  };

  systemd.user.timers.twin-model-watch = {
    Unit = {
      Description = "Daily agent twin model watcher";
    };
    Timer = {
      # 13:15 UTC (09:15 EDT / 08:15 EST) — well outside cloudbox's 07:30-08:30Z nightly cutover.
      OnCalendar = "*-*-* 13:15:00 UTC";
      RandomizedDelaySec = "10m";
      Persistent = true;
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };
}
