# Weekly read-only tool-call smoke probe for goose-breakglass and
# claude-breakglass (bead workstation-i0hi.1). Alert-only; deployed by
# users/dev/breakglass.nix.
{ pkgs, python3 ? pkgs.python3 }:

pkgs.writeShellScriptBin "breakglass-probe" ''
  exec ${python3}/bin/python3 ${./breakglass_probe.py} "$@"
''
