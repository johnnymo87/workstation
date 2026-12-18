# Goose PreToolUse & Stop poll-guard plugin (cloudbox workers).
#
# Deploys the project-scope plugin inside goose-serve's dedicated working
# directory (~/.local/state/goose-serve/.agents/plugins/poll-guard/hooks/hooks.json)
# as a real file pointing at the stable profile binary
# ~/.nix-profile/bin/goose-poll-guard.
#
# WHY IN goose-serve's WORKING DIRECTORY (NOT ~/.agents/plugins):
#   goose loads hooks from `<process cwd>/.agents/plugins` AND `~/.agents/plugins`
#   (crates/goose/src/plugins/discovery.rs). Putting this plugin in
#   `~/.agents/plugins` would expose it to EVERY goose invocation on cloudbox --
#   including unattended `goose run` lanes (whose rendered-surface preflight
#   forbids `~/.agents/plugins` in HOST_PERTURBING_PATHS) and interactive CLI
#   `goose`. Placing it under `goose-serve.service`'s dedicated
#   `WorkingDirectory = /home/dev/.local/state/goose-serve` guarantees that ONLY
#   `goose-serve` ever discovers or spawns it, while `~/.agents/plugins` stays
#   absent. `WORKER_GUARD=1` remains as belt-and-suspenders.
#
# WHY A STABLE PROFILE PATH IN hooks.json:
#   goose-serve initializes HookManager::load() ONCE at startup (AcpServer::services
#   OnceCell) and carries restartIfChanged=false. Pointing hooks.json at
#   ~/.nix-profile/bin/goose-poll-guard means:
#     - once goose-serve has loaded hooks.json (after its next restart), subsequent
#       classifier updates deploy immediately via home-manager switch with no
#       goose-serve restart;
#     - instant rollback is `touch ~/.local/state/poll-guard/disabled` (or writing
#       `off` / `log-only` to `~/.local/state/poll-guard/mode`).
{ config, lib, pkgs, localPkgs, isCloudbox, ... }:

let
  rel = ".local/state/goose-serve/.agents/plugins/poll-guard/hooks/hooks.json";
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
      Stop = [
        {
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
