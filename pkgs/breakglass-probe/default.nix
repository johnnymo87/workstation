# Weekly read-only tool-call smoke probe for break-glass wrappers
# (goose-breakglass + agy-breakglass on work machines; goose-breakglass +
# claude-breakglass on devbox; beads workstation-i0hi.1, workstation-i0hi.19).
# Alert-only; deployed by users/dev/breakglass.nix.
{ pkgs, python3 ? pkgs.python3 }:

pkgs.writeShellScriptBin "breakglass-probe" ''
  exec ${python3}/bin/python3 ${./breakglass_probe.py} "$@"
''
