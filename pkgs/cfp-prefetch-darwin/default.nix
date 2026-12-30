# cfp-prefetch-darwin -- place the private claude-failover-proxy release asset,
# and the unpacked source trees of the private repos that pkgs/ask-question and
# pkgs/teamclaude fetch, into the Nix store BEFORE a darwin-rebuild tries to
# fetch them.
#
# == Why this exists ==
# pkgs/claude-failover-proxy fetches a binary from a PRIVATE GitHub repo. The
# fetchurl can forward a builder's GITHUB_TOKEN through `netrcImpureEnvVars`,
# but no builder of ours carries one (the NixOS hosts dropped theirs in 2026-12
# and seed with pkgs/cfp-prefetch instead). On this Mac --
#
#   - the nix-daemon LaunchDaemon plist has no environment, and putting a PAT
#     there would make it world-readable;
#   - `sudo` strips the user's environment, so `sudo darwin-rebuild` cannot
#     carry one in either;
#   - `nix build --option impure-env GITHUB_TOKEN=...` needs the
#     `configurable-impure-env` experimental feature, which is not enabled here;
#   - `pkgs.fetchurl` ignores `nix.settings.netrc-file` (that setting only
#     reaches Nix's own builtin fetchers).
#
# -- and an un-fetchable source fails the WHOLE system build, not just cfp. So
# without this helper, every `darwin-rebuild switch` on this Mac dies the moment
# the daily auto-bump PR lands a new cfp version.
#
# == Why pre-seeding is sound rather than a hack ==
# A fixed-output derivation's output path is a function of its `name` and its
# `outputHash` ALONE. Not the URL, not the system, not how the bytes arrived.
# So placing identical bytes under the identical name yields the identical store
# path, Nix sees the path as already valid, and the FOD is never run. The hash
# is still enforced -- `nix store add` recomputes it, and we compare the
# resulting path against the one the flake expects before declaring success.
#
# == Source trees ==
# After the asset, the helper seeds every entry of
# `claude-failover-proxy.passthru.privateTrees` the same way: it downloads the
# GitHub tarball of the pinned rev with the Keychain token, unpacks it with the
# top directory stripped, and `nix store add --mode nar --name source <dir>`
# lands on the exact path fetchFromGitHub's recursive output hash names. Already
# valid paths are re-pinned and skipped; a path mismatch fails loudly. A flake
# that predates the attribute is tolerated (tested explicitly); any other eval
# error is not. The asset being seeded already does NOT end the run.
#
# == Usage ==
#   cfp-prefetch-darwin            # idempotent; no-op when already seeded
#   cfp-prefetch-darwin --flake ~/Code/workstation
#
# Run it before `darwin-rebuild switch`. It is a no-op on a host whose daemon
# can fetch the asset itself, and on any non-darwin system it exits 0 without
# doing anything.
{
  lib,
  writeShellApplication,
  gh,
  coreutils,
  jq,
  gnutar,
  gzip,
}:

writeShellApplication {
  name = "cfp-prefetch-darwin";

  runtimeInputs = [ gh coreutils jq gnutar gzip ];

  text = ''
    flake="''${HOME}/Code/workstation"

    while [ $# -gt 0 ]; do
      case "$1" in
        --flake) flake="$2"; shift 2 ;;
        -h|--help)
          echo "usage: cfp-prefetch-darwin [--flake DIR]"
          echo
          echo "Seeds the private claude-failover-proxy release asset and the"
          echo "private source trees (ask-question, teamclaude) into the Nix"
          echo "store so that darwin-rebuild does not have to fetch them."
          exit 0 ;;
        *) echo "cfp-prefetch-darwin: unknown argument: $1" >&2; exit 2 ;;
      esac
    done

    if [ "$(uname -s)" != "Darwin" ]; then
      echo "cfp-prefetch-darwin: not darwin, nothing to do"
      exit 0
    fi

    # `nix` is deliberately taken from PATH rather than pinned: pinning a nix
    # from nixpkgs into a helper that talks to the LOCAL daemon invites a
    # client/daemon protocol mismatch.
    if ! command -v nix >/dev/null 2>&1; then
      echo "cfp-prefetch-darwin: nix not on PATH" >&2
      exit 1
    fi

    # Ask the FLAKE what it wants, so this helper can never drift from the
    # package definition the way a hardcoded asset id would.
    eval_attr() {
      nix eval --raw "$flake#claude-failover-proxy.src.$1"
    }

    root_base="''${XDG_STATE_HOME:-$HOME/.local/state}/cfp-prefetch-darwin"

    token=""
    get_token() {
      [ -n "$token" ] && return 0
      token="$(/usr/bin/security find-generic-password -s github-api-token -w 2>/dev/null || true)"
      if [ -z "$token" ]; then
        echo "cfp-prefetch-darwin: no 'github-api-token' in the login Keychain." >&2
        echo "  Add one with contents:read on johnnymo87/claude-failover-proxy," >&2
        echo "  johnnymo87/chatgpt-relay and johnnymo87/teamclaude-private:" >&2
        echo "    security add-generic-password -s github-api-token -a \"\$USER\" -w" >&2
        exit 1
      fi
    }

    tmp="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '$tmp'" EXIT

    # Pin a seeded path with a GC root. Without one, the seeded path is garbage
    # the moment it lands: nothing references it until darwin-rebuild finishes,
    # so any GC in between -- e.g. the nightly home-manager autoExpire store
    # cleanup at 00:00 firing while `sudo` waits for a password -- deletes it,
    # and the rebuild falls back to the un-authenticated fetch and 404s.
    # One fixed link per name, overwritten each run, so only the current
    # version is pinned; once a rebuild succeeds, the system closure roots it.
    pin() { # <store path> <link name>
      mkdir -p "$root_base"
      nix-store --add-root "$root_base/$2" --realise "$1" >/dev/null
    }

    seed_asset() {
      want_path="$(eval_attr outPath)"
      want_name="$(eval_attr name)"
      want_hash="$(eval_attr outputHash)"
      url="$(eval_attr url)"

      if nix path-info "$want_path" >/dev/null 2>&1; then
        # Also pin here: the path may be valid but unrooted (seeded by an older
        # version of this helper), and so still collectable.
        pin "$want_path" seed
        echo "cfp-prefetch-darwin: already seeded: $want_path"
        return 0
      fi

      get_token

      echo "cfp-prefetch-darwin: fetching $want_name"
      # The GitHub API asset endpoint serves the raw bytes with this Accept
      # header; without it you get JSON metadata that hashes to the wrong thing.
      if ! GH_TOKEN="$token" gh api "$url" \
          -H "Accept: application/octet-stream" \
          > "$tmp/$want_name"; then
        echo "cfp-prefetch-darwin: download failed (is the token's scope right?)" >&2
        exit 1
      fi

      got_hash="$(nix hash file --type sha256 --sri "$tmp/$want_name")"
      if [ "$got_hash" != "$want_hash" ]; then
        echo "cfp-prefetch-darwin: hash mismatch for $want_name" >&2
        echo "  flake expects: $want_hash" >&2
        echo "  downloaded:    $got_hash" >&2
        echo "This means the release asset was replaced, or default.nix is stale." >&2
        exit 1
      fi

      got_path="$(nix store add --mode flat --name "$want_name" "$tmp/$want_name")"
      if [ "$got_path" != "$want_path" ]; then
        # Should be unreachable: identical name + identical content must produce
        # the identical path. Fail loudly rather than leave a rebuild to discover
        # that the seed did not land where the build will look.
        echo "cfp-prefetch-darwin: seeded the wrong path" >&2
        echo "  expected: $want_path" >&2
        echo "  got:      $got_path" >&2
        exit 1
      fi

      pin "$got_path" seed
      echo "cfp-prefetch-darwin: seeded $got_path (GC root: $root_base/seed)"
    }

    # Source trees of private repos (ask-question, teamclaude). The flake may
    # predate the attribute: test for it explicitly instead of swallowing eval
    # errors, so a genuine failure (bad flake, eval error) still stops here.
    seed_trees() {
      has_trees="$(nix eval --json "$flake#claude-failover-proxy.passthru" --apply 'p: p ? privateTrees')"
      if [ "$has_trees" != "true" ]; then
        echo "cfp-prefetch-darwin: $flake has no privateTrees (older tree), skipping source trees"
        return 0
      fi
      trees="$(nix eval --json "$flake#claude-failover-proxy.passthru.privateTrees")"
      while IFS= read -r tree; do
        name="$(jq -r .name <<<"$tree")"
        owner="$(jq -r .owner <<<"$tree")"
        repo="$(jq -r .repo <<<"$tree")"
        rev="$(jq -r .rev <<<"$tree")"
        want_path="$(jq -r .storePath <<<"$tree")"

        if nix path-info "$want_path" >/dev/null 2>&1; then
          pin "$want_path" "$name"
          echo "cfp-prefetch-darwin: already seeded: $want_path"
          continue
        fi

        get_token
        echo "cfp-prefetch-darwin: fetching source tree $name"
        mkdir -p "$tmp/$name"
        if ! GH_TOKEN="$token" gh api "repos/$owner/$repo/tarball/$rev" > "$tmp/$name.tar.gz"; then
          echo "cfp-prefetch-darwin: download of $name failed (token scope? it needs contents:read on $owner/$repo)" >&2
          exit 1
        fi
        tar xzf "$tmp/$name.tar.gz" -C "$tmp/$name" --strip-components=1 --no-same-owner
        rm -f "$tmp/$name.tar.gz"

        got_path="$(nix store add --mode nar --name source "$tmp/$name")"
        rm -rf "''${tmp:?}/$name"
        if [ "$got_path" != "$want_path" ]; then
          echo "cfp-prefetch-darwin: seeded the wrong path for $name" >&2
          echo "  expected: $want_path" >&2
          echo "  got:      $got_path" >&2
          echo "  (the tree at $owner/$repo@$rev does not hash to the flake's pin)" >&2
          exit 1
        fi
        pin "$got_path" "$name"
        echo "cfp-prefetch-darwin: seeded $got_path (GC root: $root_base/$name)"
      done < <(jq -c '.[]' <<<"$trees")
    }

    seed_asset
    seed_trees
  '';

  meta = with lib; {
    description = "Seed the private claude-failover-proxy release asset and private source trees into the Nix store on macOS";
    platforms = platforms.darwin;
    mainProgram = "cfp-prefetch-darwin";
  };
}
