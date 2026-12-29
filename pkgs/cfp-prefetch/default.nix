# cfp-prefetch -- seed the private claude-failover-proxy release assets
# (claude-failover-proxy and cfp-shaper) into the Nix store on the NixOS hosts,
# so that no nix-daemon ever needs a GitHub credential to build them.
#
# == Why this exists ==
# pkgs/claude-failover-proxy fetches its binaries from a PRIVATE GitHub repo.
# Until 2026-12 cloudbox and devbox made that work by putting GITHUB_TOKEN (the
# all-repos github_api_token PAT) into the nix-daemon's environment. Every
# fixed-output derivation that names GITHUB_TOKEN in its impureEnvVars could
# then read it -- including one submitted by a CI job through the daemon socket
# that em-ci runner containers bind-mount for devenv. A FOD also runs in the
# HOST network namespace, outside the containers' egress fence and cgroup caps.
# So the token left the daemon (bead eternal-machinery-9zwwd), and this helper
# is the replacement route: the dev user fetches the asset with ITS token and
# adds the bytes to the store; the daemon never sees a credential.
#
# == Why pre-seeding is sound ==
# A fixed-output derivation's output path is a function of its `name` and its
# `outputHash` ALONE. `nix store add --mode flat --name <name>` over identical
# bytes lands on the identical path, Nix sees the path as valid, and the FOD is
# never run. The hash is still enforced: we recompute it and compare the path
# the store returns with the one the flake expects. pkgs/cfp-prefetch-darwin
# does the same on the Mac (Keychain token); CI does it in ci.yml with
# CFP_READ_TOKEN. All three read the same `passthru.privateSources` list.
#
# == Token ==
# First of: $GH_TOKEN, $GITHUB_TOKEN, /run/secrets/github_api_token (readable
# by dev on cloudbox and devbox), `gh auth token`. It is passed to `gh` in its
# environment only, never written to disk or to the store.
#
# == When it runs ==
#   - cfp-prefetch.timer (modules/cfp-prefetch.nix), hourly and at boot, as
#     dev, against the root checkout ~/projects/workstation, so an auto-bump
#     that pull-workstation brings in is seeded without anyone asking;
#   - by hand before a system build of a tree whose cfp version the root
#     checkout does not have yet (a worktree carrying a bump):
#       cfp-prefetch --flake .
#     then `sudo nixos-rebuild switch --flake .#$(hostname)`.
# Without a seed the build fails with a 404 from api.github.com in the fetch of
# claude-failover-proxy-<ver>-linux-arm64 (or cfp-shaper-...): nothing is
# activated, and running this fixes it.
#
# Each seeded path is pinned with a GC root (one link per asset NAME, which
# includes the version) so a GC between the seed and the rebuild cannot collect
# it. Links this run did not touch and that are older than 14 days are removed,
# so old versions do not stay pinned forever (once a system closure references
# a version, that closure roots it).
{
  lib,
  writeShellApplication,
  gh,
  jq,
  coreutils,
  findutils,
  gnused,
}:

writeShellApplication {
  name = "cfp-prefetch";

  runtimeInputs = [ gh jq coreutils findutils gnused ];

  text = ''
    flake="''${HOME}/projects/workstation"

    while [ $# -gt 0 ]; do
      case "$1" in
        --flake) flake="$2"; shift 2 ;;
        -h|--help)
          echo "usage: cfp-prefetch [--flake DIR]"
          echo
          echo "Seeds the private claude-failover-proxy / cfp-shaper release assets"
          echo "for this system into the Nix store, so builds need no credential."
          exit 0 ;;
        *) echo "cfp-prefetch: unknown argument: $1" >&2; exit 2 ;;
      esac
    done

    # `nix` from PATH, not pinned: a pinned client talking to the local daemon
    # invites a protocol mismatch (same reasoning as cfp-prefetch-darwin).
    if ! command -v nix >/dev/null 2>&1; then
      echo "cfp-prefetch: nix not on PATH" >&2
      exit 1
    fi

    # Ask the flake what it wants, so this can never drift from default.nix.
    # Query cfp-shaper rather than claude-failover-proxy because cfp-shaper is
    # exposed on both aarch64-linux and x86_64-linux (gamebox), whereas
    # claude-failover-proxy is only on aarch64-linux/aarch64-darwin; both expose
    # the identical per-system privateSources list.
    sources="$(nix eval --json "$flake#cfp-shaper.passthru.privateSources")"

    root_dir="''${XDG_STATE_HOME:-$HOME/.local/state}/cfp-prefetch"
    mkdir -p "$root_dir"
    pin() { # <store path> <asset name>
      nix-store --add-root "$root_dir/$2" --realise "$1" >/dev/null
      touch -h "$root_dir/$2"   # mtime = last time a tree wanted it (pruning below)
    }

    token=""
    get_token() {
      [ -n "$token" ] && return 0
      if [ -n "''${GH_TOKEN:-}" ]; then token="$GH_TOKEN"
      elif [ -n "''${GITHUB_TOKEN:-}" ]; then token="$GITHUB_TOKEN"
      elif [ -r /run/secrets/github_api_token ]; then token="$(cat /run/secrets/github_api_token)"
      else token="$(gh auth token 2>/dev/null || true)"
      fi
      if [ -z "$token" ]; then
        echo "cfp-prefetch: no GitHub token (GH_TOKEN, GITHUB_TOKEN, /run/secrets/github_api_token, gh auth)." >&2
        echo "  It needs contents:read on johnnymo87/claude-failover-proxy." >&2
        exit 1
      fi
    }

    tmp="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '$tmp'" EXIT

    n=0
    while IFS= read -r src; do
      n=$((n + 1))
      name="$(jq -r .name <<<"$src")"
      url="$(jq -r .url <<<"$src")"
      want_hash="$(jq -r .outputHash <<<"$src")"
      want_path="$(jq -r .storePath <<<"$src")"

      if nix path-info "$want_path" >/dev/null 2>&1; then
        # Pin anyway: valid but unrooted means still collectable.
        pin "$want_path" "$name"
        echo "cfp-prefetch: already seeded: $want_path"
        continue
      fi

      get_token
      echo "cfp-prefetch: fetching $name"
      # The asset endpoint serves raw bytes only with this Accept header.
      if ! GH_TOKEN="$token" gh api "$url" -H "Accept: application/octet-stream" > "$tmp/$name"; then
        echo "cfp-prefetch: download of $name failed (token scope?)" >&2
        exit 1
      fi

      got_hash="$(nix hash file --type sha256 --sri "$tmp/$name")"
      if [ "$got_hash" != "$want_hash" ]; then
        echo "cfp-prefetch: hash mismatch for $name" >&2
        echo "  flake expects: $want_hash" >&2
        echo "  downloaded:    $got_hash" >&2
        exit 1
      fi

      got_path="$(nix store add --mode flat --name "$name" "$tmp/$name")"
      rm -f "$tmp/$name"
      if [ "$got_path" != "$want_path" ]; then
        echo "cfp-prefetch: seeded the wrong path for $name" >&2
        echo "  expected: $want_path" >&2
        echo "  got:      $got_path" >&2
        exit 1
      fi
      pin "$got_path" "$name"
      echo "cfp-prefetch: seeded $got_path"
    done < <(jq -c '.[]' <<<"$sources")

    # Drop roots for versions no tree has asked for in 14 days. A run touches
    # (re-pins) every root it wants, so an untouched old link is stale.
    find "$root_dir" -maxdepth 1 -type l -mtime +14 -print -delete \
      | sed 's|^|cfp-prefetch: dropped stale GC root |' || true

    if [ "$n" -eq 0 ]; then
      echo "cfp-prefetch: no private sources for this system, nothing to do"
    fi
  '';

  meta = with lib; {
    description = "Seed the private claude-failover-proxy release assets into the Nix store on the NixOS hosts";
    platforms = platforms.linux;
    mainProgram = "cfp-prefetch";
  };
}
