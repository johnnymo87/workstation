# home-switch -- deploy the Mac's USER-level config with no root.
#
# == Why this exists ==
# This Mac is losing local admin; afterwards root exists only inside a short
# Admin By Request window. Home-manager used to be a nix-darwin module, so every
# dotfile, skill, plugin, opencode-config and launchd-agent change rode along
# with `sudo darwin-rebuild switch`. It is now a standalone
# homeConfigurations.<darwinConfiguration name> (flake.nix), and this is its
# deploy command: no sudo anywhere.
#
# It also means a remote Claude (cloudbox, over the cutover tunnel) can repair
# the usual "broke Claude access" cases -- opencode config, plugins, skills,
# launchd agents -- with no root and no sudoers toggle.
#
# == What it does ==
#   1. cfp-prefetch-darwin, run FROM THE FLAKE BEING DEPLOYED (nix run
#      DIR#cfp-prefetch-darwin), not the installed copy: the claude-failover-
#      proxy launchd agent and ask-question are HOME packages, so the home
#      build needs the private asset and source trees seeded exactly like the
#      system build used to (see pkgs/cfp-prefetch-darwin/default.nix).
#   2. home-manager switch --flake DIR#NAME -b hm-backup, with the
#      home-manager CLI from the same flake input that builds the config.
#
# == Usage ==
#   home-switch                          # deploys ~/Code/workstation
#   home-switch --flake DIR              # deploy another checkout
#   home-switch --name NAME              # override the homeConfiguration
#   home-switch --no-keychain-check      # skip the locked-Keychain preflight
#   home-switch -- --show-trace          # extra args go to home-manager
#
# Not on PATH yet (first run / migration): nix run ~/Code/workstation#home-switch
#
# The default is the main checkout on purpose: deploying a worktree silently
# reverts everything that worktree lacks (see the rebuilding skill).
{
  lib,
  writeShellApplication,
  coreutils,
  home-manager,
}:

writeShellApplication {
  name = "home-switch";

  runtimeInputs = [ coreutils home-manager ];

  text = ''
    flake="''${HOME}/Code/workstation"
    name=""
    keychain_check=1
    extra=()

    while [ $# -gt 0 ]; do
      case "$1" in
        --flake) flake="$2"; shift 2 ;;
        --name) name="$2"; shift 2 ;;
        --no-keychain-check) keychain_check=0; shift ;;
        --) shift; extra=("$@"); break ;;
        -h|--help)
          echo "usage: home-switch [--flake DIR] [--name NAME] [--no-keychain-check] [-- HOME-MANAGER-ARGS...]"
          echo
          echo "Seeds the private claude-failover-proxy asset (cfp-prefetch-darwin),"
          echo "then runs: home-manager switch --flake DIR#NAME -b hm-backup"
          echo "NAME defaults to the flake's only darwinConfiguration name."
          echo "Needs no root. System changes are darwin-switch (needs elevation)."
          exit 0 ;;
        *) echo "home-switch: unknown argument: $1 (pass home-manager args after --)" >&2; exit 2 ;;
      esac
    done

    # Under sudo this would build root's home, read root's Keychain, and leave
    # root-owned files in the user's profile. There is never a reason to.
    if [ "$(id -u)" -eq 0 ]; then
      echo "home-switch: run as your user, not under sudo (it needs no root)" >&2
      exit 1
    fi

    for a in "''${extra[@]}"; do
      case "$a" in
        --flake|--flake=*) echo "home-switch: pass --flake before --, not after it" >&2; exit 2 ;;
      esac
    done

    if [ "$(uname -s)" != "Darwin" ]; then
      echo "home-switch: not darwin; use: nix run home-manager -- switch --flake .#<host>" >&2
      exit 1
    fi

    flake="$(cd "$flake" && pwd -P)"

    # Non-login shells (launchd, ssh with a bare command, agent shells) may lack
    # the nix-darwin profile dirs; `nix run` (the seeder) and home-manager's
    # activation (nix-env / nix profile) both take `nix` from PATH.
    PATH="$PATH:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin"

    # Same name as the darwinConfiguration (flake.nix names the Mac's
    # homeConfiguration after it), resolved the same way darwin-switch does,
    # because `hostname -s` has drifted from it on this very Mac.
    if [ -z "$name" ]; then
      names="$(nix eval --raw "$flake#darwinConfigurations" \
        --apply 'c: builtins.concatStringsSep " " (builtins.attrNames c)')"
      read -r -a name_list <<<"$names"
      if [ "''${#name_list[@]}" -ne 1 ]; then
        echo "home-switch: flake defines ''${#name_list[@]} darwinConfigurations ($names); pick one with --name" >&2
        exit 1
      fi
      name="''${name_list[0]}"
    fi

    has="$(nix eval --raw "$flake#homeConfigurations" \
      --apply "c: if c ? \"$name\" then \"yes\" else \"no\"")"
    if [ "$has" != "yes" ]; then
      echo "home-switch: $flake has no homeConfigurations.\"$name\"." >&2
      echo "  A checkout from before the standalone-home-manager change? Its home is" >&2
      echo "  still deployed by darwin-switch. See docs/plans/2026-10-30-mac-standalone-home-manager.md" >&2
      exit 1
    fi

    # Keychain preflight. Activation reads ~20 Keychain items, and on a failed
    # read it does not fail: it DELETES the MCP entries and their secret files
    # and drops the claude-failover-proxy baseURL from opencode.json
    # (opencode-config.nix). Over SSH the login Keychain is normally locked,
    # so a remote repair would "succeed" while stripping the very Claude
    # routing it was meant to fix. The cfp seed below does not catch this: it
    # exits 0 on "already seeded" without touching the Keychain. Probe one
    # item that activation depends on and refuse if it is unreadable.
    if [ "$keychain_check" = 1 ] && \
       ! /usr/bin/security find-generic-password -s google-cloud-project -w >/dev/null 2>&1; then
      echo "home-switch: cannot read Keychain item 'google-cloud-project'." >&2
      echo "  If the login Keychain is locked (normal over SSH), activation would silently" >&2
      echo "  remove MCP secrets and the Claude proxy routing. Unlock it first:" >&2
      echo "    security unlock-keychain ~/Library/Keychains/login.keychain-db" >&2
      echo "  If the item genuinely does not exist on this Mac, pass --no-keychain-check." >&2
      exit 1
    fi

    # The seeder from the flake being deployed, not the installed one: the
    # installed copy is from the last deploy and may predate a pin or an
    # attribute (the source trees) this checkout needs. Building it needs no
    # private source. It takes `nix` and its Keychain token from this user.
    if ! nix run "$flake#cfp-prefetch-darwin" -- --flake "$flake"; then
      echo "home-switch: cfp seed failed, and the home build would 404 without it." >&2
      echo "  Over SSH the login Keychain is usually locked. Either run" >&2
      echo "  'nix run $flake#cfp-prefetch-darwin -- --flake $flake' once at the Mac, or unlock it here:" >&2
      echo "  security unlock-keychain ~/Library/Keychains/login.keychain-db" >&2
      exit 1
    fi

    echo "home-switch: home-manager switch --flake $flake#$name -b hm-backup ''${extra[*]}"
    exec home-manager switch --flake "$flake#$name" -b hm-backup "''${extra[@]}"
  '';

  meta = with lib; {
    description = "Seed the private cfp asset, then standalone home-manager switch (no root)";
    platforms = platforms.darwin;
    mainProgram = "home-switch";
  };
}
