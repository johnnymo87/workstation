# beads-sync: periodic `bd sync` of every remote-backed beads database on the
# host, alerting (pigeon /alert) when one cannot sync. Bead
# eng-agent-platform-sdl.94; see the header of beads-sync.sh. Deployed by
# users/dev/beads-sync.nix (cloudbox, devbox, macOS).
{ pkgs, lib ? pkgs.lib, beads, driftAlert }:

pkgs.writeShellScriptBin "beads-sync" ''
  export PATH=${lib.makeBinPath [ beads pkgs.coreutils pkgs.gnugrep pkgs.findutils pkgs.git pkgs.jq ]}:$PATH
  export BEADS_SYNC_BD="''${BEADS_SYNC_BD:-${beads}/bin/bd}"
  export BEADS_SYNC_ALERT="''${BEADS_SYNC_ALERT:-${driftAlert}}"
  exec ${pkgs.bash}/bin/bash ${./beads-sync.sh} "$@"
''
