# Declarative list of projects to maintain across machines.
# Each entry is cloned to ~/projects/<name> (Linux) or ~/Code/<name> (macOS).
#
# platforms: which machines get this project.
#   "all" = every machine (default if omitted)
#   "devbox" = Hetzner devbox only
# Add more tags as needed (e.g. "cloudbox", "darwin").
{
  workstation = {
    url = "git@github.com:johnnymo87/workstation.git";
  };
  pigeon = {
    url = "git@github.com:johnnymo87/pigeon.git";
  };
  superpowers = {
    url = "git@github.com:obra/superpowers.git";
  };

  # Platform-specific projects
  chatgpt-relay = {
    url = "git@github.com:johnnymo87/chatgpt-relay.git";
    platforms = [ "darwin" ];
  };
  eternal-machinery = {
    url = "git@github.com:johnnymo87/eternal-machinery.git";
    platforms = [ "devbox" ];
  };
  eng-agent-platform = {
    url = "git@github.com:johnnymo87/eng-agent-platform.git";
    # cloudbox too: lgtm-shepherd, stall-watch and agent-wait run from its root
    # checkout there.
    platforms = [ "devbox" "cloudbox" ];
  };
  my-podcasts = {
    url = "git@github.com:johnnymo87/my-podcasts.git";
    platforms = [ "devbox" ];
  };
  reading-archive = {
    url = "git@github.com:johnnymo87/reading-archive.git";
    platforms = [ "devbox" ];
  };
  call-copilot = {
    url = "git@github.com:johnnymo87/call-copilot.git";
    platforms = [ "devbox" ];
  };
  citadels = {
    url = "https://github.com/livia0804/citadels.git";
    platforms = [ "devbox" ];
  };
  lgtm = {
    url = "git@github.com:johnnymo87/lgtm.git";
    platforms = [ "cloudbox" ];
  };

  # Patch-carrier repos (opencode forks)
  opencode-cached = {
    url = "git@github.com:johnnymo87/opencode-cached.git";
  };
  opencode-patched = {
    url = "git@github.com:johnnymo87/opencode-patched.git";
  };

  # Shared libraries (consumed by other projects as git dependencies)
  sticky-router = {
    url = "git@github.com:johnnymo87/sticky-router.git";
  };

  # Add more projects as needed:
  # my-project = { url = "git@github.com:org/repo.git"; };
}
