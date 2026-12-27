# bin/session-owns: the CLI face of session_owns.py, for the shell guards
# (disk-cleanup's GUARD 1b, git-work --prune-merged). The python guards in
# users/dev/disk-cleanup.nix paste the same file in as sessionOwnsPy, so there
# is exactly one definition of a live session (bd workstation-6w7i.19).
#
#   session-owns [--goose-db P] [--claims-dir D] [--active-seconds N]
#                [--mention-seconds N] PATH
#   (--opencode-db / --opencode-missing accepted as ignored compatibility flags)
#
# Prints "session <who>", "free" or "unknown <why>"; exits 0, 1 or 2.
# Callers must treat the tree as free ONLY on rc 1 AND stdout exactly "free":
# 1 is also what python exits with when it crashes before main() runs. -I
# keeps PYTHONPATH/PYTHONHOME and user site-packages from an agent's shell
# (devenv, a venv) out of the probe.
{ pkgs }:

pkgs.writeTextFile {
  name = "session-owns";
  executable = true;
  destination = "/bin/session-owns";
  text = ''
    #!${pkgs.python3}/bin/python3 -I
  '' + builtins.readFile ./session_owns.py + ''


    if __name__ == "__main__":
        import sys
        sys.exit(main(sys.argv[1:]))
  '';
}
