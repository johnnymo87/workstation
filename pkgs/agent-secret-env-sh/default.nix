{ pkgs }:

# Sourceable bash: exports sops-derived CLI/tool credentials for agent shells
# (goose-serve). See the header of agent-secret-env.sh; the test pins the
# secret table to a snapshot.
pkgs.writeText "agent-secret-env.sh" (builtins.readFile ./agent-secret-env.sh)
