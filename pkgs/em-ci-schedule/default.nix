# em-ci cloudbox switch (eternal-machinery beads evos1, stue2): cloudbox takes
# eternal-machinery CI unless the rest of the box is under pressure, with a
# toggle. Three pieces share lib.sh:
#   em-ci-cloudbox   the toggle CLI (every host, home.base.nix)
#   controller       one reconcile pass (cloudbox, modules/em-ci-runners.nix)
#   tests            pkgs/em-ci-schedule/test.sh (flake check em-ci-schedule-tests)
{ lib, writeShellApplication, coreutils, gnused, gawk, jq, curl, gh, tzdata }:

let
  # TZDIR: `TZ=America/New_York date` needs zoneinfo, which a systemd unit's
  # environment (and a bare shell on some hosts) does not point at.
  lib' = "export TZDIR=\"\${TZDIR:-${tzdata}/share/zoneinfo}\"\n" + builtins.readFile ./lib.sh;
in
{
  cli = writeShellApplication {
    name = "em-ci-cloudbox";
    runtimeInputs = [ coreutils jq gh ];
    text = lib' + builtins.readFile ./em-ci-cloudbox.sh;
  };
  controller = writeShellApplication {
    name = "em-ci-schedule";
    # gawk: the measurement and the decision (lib.sh). A unit's own PATH has no
    # awk, so it must be here; the flake check runs this binary with PATH
    # emptied to prove the list is complete.
    runtimeInputs = [ coreutils gnused gawk jq curl ];
    text = lib' + builtins.readFile ./controller.sh;
  };
}
