# Goose PreToolUse poll-guard plugin (cloudbox workers, log-only Phase 1).
#
# Deploys the user-scope plugin at ~/.agents/plugins/poll-guard/hooks/hooks.json
# as a real file (not a store symlink) pointing at the stable profile binary
# ~/.nix-profile/bin/goose-poll-guard.
#
# WHY A STABLE PROFILE PATH IN hooks.json:
#   goose-serve initializes HookManager::load() ONCE at startup (AcpServer::services
#   OnceCell) and carries restartIfChanged=false. Pointing hooks.json at
#   ~/.nix-profile/bin/goose-poll-guard means:
#     - once goose-serve has loaded hooks.json (after the next restart), subsequent
#       classifier updates deploy immediately via home-manager switch with no
#       goose-serve restart;
#     - instant rollback is `touch ~/.local/state/poll-guard/disabled` (or writing
#       `off` / `log-only` to `~/.local/state/poll-guard/mode`).
#
# WHY NO skills/ SUBDIR:
#   ~/.agents/plugins/ is user-scope and also discovered by unattended `goose run`
#   lanes. Keeping this plugin hooks-only (no skills/) guarantees zero change to
#   rendered system prompts or skills indices; WORKER_GUARD=1 (set only on
#   goose-serve.service in hosts/cloudbox/configuration.nix) makes lanes and CLI
#   goose exit 0 immediately.
{ config, lib, pkgs, localPkgs, isCloudbox, ... }:

let
  rel = ".agents/plugins/poll-guard/hooks/hooks.json";
  hooksJson = pkgs.writeText "poll-guard-hooks.json" (builtins.toJSON {
    hooks = {
      PreToolUse = [
        {
          matcher = "^(developer__)?shell$";
          hooks = [
            {
              type = "command";
              command = "${config.home.profileDirectory}/bin/goose-poll-guard";
              timeout = 5;
              on_failure = "allow";
            }
          ];
        }
      ];
    };
  });
in
lib.mkIf isCloudbox {
  assertions = [{
    assertion = !(config.home.file ? ${rel});
    message = "~/${rel} must be a real file deployed by home.activation.deployGoosePollGuardPlugin, not home.file.";
  }];

  home.packages = [ localPkgs.goose-poll-guard ];

  home.activation.deployGoosePollGuardPlugin = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
    dst="${config.home.homeDirectory}/${rel}"
    if [ -L "$dst" ] || ! ${pkgs.diffutils}/bin/cmp -s ${hooksJson} "$dst"; then
      run mkdir -p "$(dirname "$dst")"
      run rm -f "$dst.hm-tmp"
      run ${pkgs.coreutils}/bin/install -m 0444 ${hooksJson} "$dst.hm-tmp"
      run mv -f "$dst.hm-tmp" "$dst"
    fi
    run mkdir -p "${config.home.homeDirectory}/.local/state/poll-guard"
    run chmod 0700 "${config.home.homeDirectory}/.local/state/poll-guard"
  '';
}
