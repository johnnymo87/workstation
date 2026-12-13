{ lib, pkgs, python3, gh, git, nix, google-cloud-sdk }:

pkgs.writeShellApplication {
  name = "twin-model-watch";
  runtimeInputs = [ python3 gh git nix google-cloud-sdk ];
  text = ''
    exec python3 ${./twin_model_watch.py} "$@"
  '';
  meta = {
    description = "Daily watcher for newer frontier models in users/dev/agent-twin-models.nix";
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
}
