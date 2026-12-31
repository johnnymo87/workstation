# Nightly fast-forward-only updater for ~/projects/eng-agent-platform, used by
# the nightly-restart-background units on devbox and gamebox. Tested by
# checks.ff-eap-root (assets/scripts/test-ff-eap-root.sh).
{ lib, writeShellApplication, git, coreutils, util-linux, openssh, gh }:

writeShellApplication {
  name = "ff-eap-root";
  runtimeInputs = [ git coreutils util-linux openssh gh ];
  text = lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile ../../assets/scripts/ff-eap-root);
}
