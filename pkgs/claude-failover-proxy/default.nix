# claude-failover-proxy -- personal budget-gated failover proxy for opencode.
#
# Sits in front of Claude-on-Vertex and transparently fails opencode sessions
# over to a personal Claude Max backend (TeamClaude) once the daily Vertex
# spend ceiling is hit, in a cache-smart, session-sticky way. Source lives in
# the PRIVATE repo johnnymo87/claude-failover-proxy; this packages only the
# pre-built standalone bun binary attached to each GitHub release.
#
# == Private release-asset fetch (the delta vs pkgs/bb, pkgs/gws) ==
# The repo is private, so a plain fetchurl of browser_download_url 404s. We:
#   - fetch via the GitHub API asset endpoint (.../releases/assets/<id>), which
#     serves the raw bytes with `Accept: application/octet-stream`;
#   - authenticate with a token through netrc, NOT a `-H Authorization` header:
#     GitHub 302-redirects the asset to S3 and curl drops a forwarded auth
#     header on the cross-host hop, but honours netrc creds matched to
#     api.github.com only;
#   - get the token into the fetchurl sandbox via netrcImpureEnvVars, which
#     forwards $GITHUB_TOKEN from the BUILDER process's environment.
# pkgs.fetchurl does NOT honour nix.settings.netrc-file (builtin fetcher only),
# so netrcImpureEnvVars + netrcPhase is the mechanism when a builder HAS a token.
#
# NO BUILDER WE RUN HAS ONE ANY MORE (bead eternal-machinery-9zwwd, 2026-12).
# cloudbox and devbox used to put GITHUB_TOKEN in the nix-daemon's environment
# (plus NIX_REMOTE=daemon for sudo, so root's builds went through it too). em-ci
# runner containers reach that daemon, and a FOD they submit would see the
# token, so it was removed; flake.nix ci-runners-wiring keeps it out. On every
# host the asset is now PRE-SEEDED, as below: pkgs/cfp-prefetch (NixOS, hourly
# timer + by hand before building a bump), pkgs/cfp-prefetch-darwin (Mac), and
# ci.yml's "Pre-seed private release assets" step (CI). An unseeded build fails
# with a 404 from api.github.com. The same helpers also seed the unpacked trees
# of private SOURCE repos (`privateTrees`, below).
#
# == How pre-seeding came about: macOS never had a token ==
# On the Mac nothing supplies one: the nix-daemon's LaunchDaemon plist carries no
# environment, `sudo` strips the user's, and the two obvious escapes are both
# closed -- `nix build --option impure-env` needs the `configurable-impure-env`
# experimental feature (not enabled here), and pkgs.fetchurl ignores
# `nix.settings.netrc-file` (see above). Because the fetch failure fails the
# WHOLE system build, an un-fetchable asset bricks every `darwin-rebuild`, not
# just cfp -- and the daily auto-bump PR re-arms that trap on each release.
#
# So on darwin the asset is placed in the store OUT OF BAND, before the build:
#
#   cfp-prefetch-darwin            # pkgs/cfp-prefetch-darwin, run before rebuild
#
# That works because a fixed-output derivation's output path is a function of
# its `name` and `hash` ALONE -- not of the URL, the system, or how the bytes
# arrived. `nix store add --mode flat --name <name> <file>` therefore lands on
# exactly the path this fetchurl would produce, and Nix then treats the FOD as
# already realised and never runs it. Verified with
# `nix-store --print-fixed-path sha256 <hash> <name>`.
#
# == Why a wrapper instead of autoPatchelfHook ==
# bun --compile produces a single-file executable that appends the JS bundle as
# a trailer read by offset from EOF. patchelf rewrites the ELF and changes the
# file size, which CORRUPTS that trailer -> SIGSEGV at startup (verified). So we
# must NOT patchelf/strip the binary. Instead we keep it pristine in $out/libexec
# and launch it through the nix glibc dynamic linker from a tiny $out/bin wrapper.
# bun locates its bundle via argv (not /proc/self/exe), so invoking it as
# `ld.so --library-path <glibc> <binary>` works (verified).
#
# asset id is PER-RELEASE; .github/workflows/update-claude-failover-proxy.yml
# resolves tag -> asset id and bumps url + hash together.
{
  lib,
  stdenv,
  fetchurl,
  glibc,
  callPackage,
}:

let
  version = "0.21.1";

  sources = {
    "aarch64-linux" = fetchurl {
      name = "claude-failover-proxy-${version}-linux-arm64";
      url = "https://api.github.com/repos/johnnymo87/claude-failover-proxy/releases/assets/966639601";
      hash = "sha256-L32IbFbccDy6ltenQ6dIJy68nspJHulx8QbG8D/IDJ0=";
      # Stream the raw asset bytes rather than the JSON metadata.
      curlOptsList = [ "-H" "Accept: application/octet-stream" ];
      # Forward $GITHUB_TOKEN from the builder's environment into the sandbox
      # and authenticate via netrc (unused on our hosts, which pre-seed). See header comment for why not -H Authorization.
      netrcImpureEnvVars = [ "GITHUB_TOKEN" ];
      netrcPhase = ''
        echo "machine api.github.com login x-access-token password $GITHUB_TOKEN" > netrc
      '';
    };

    "aarch64-darwin" = fetchurl {
      name = "claude-failover-proxy-${version}-darwin-arm64";
      url = "https://api.github.com/repos/johnnymo87/claude-failover-proxy/releases/assets/966639603";
      hash = "sha256-x/J1WC0nCUu4/f23wMH2YfwagBKDiJ4t8s5FqpkoYGc=";
      curlOptsList = [ "-H" "Accept: application/octet-stream" ];
      netrcImpureEnvVars = [ "GITHUB_TOKEN" ];
      netrcPhase = ''
        echo "machine api.github.com login x-access-token password $GITHUB_TOKEN" > netrc
      '';
    };
  };

  shaperSources = {
    "aarch64-linux" = fetchurl {
      name = "cfp-shaper-${version}-linux-arm64";
      url = "https://api.github.com/repos/johnnymo87/claude-failover-proxy/releases/assets/966639610";
      hash = "sha256-PzPYub+NIJFRTv+Kp0PSDoZasZhEafoeY5Kab/0P7LA=";
      curlOptsList = [ "-H" "Accept: application/octet-stream" ];
      netrcImpureEnvVars = [ "GITHUB_TOKEN" ];
      netrcPhase = ''
        echo "machine api.github.com login x-access-token password $GITHUB_TOKEN" > netrc
      '';
    };

    "x86_64-linux" = fetchurl {
      name = "cfp-shaper-${version}-linux-x64";
      url = "https://api.github.com/repos/johnnymo87/claude-failover-proxy/releases/assets/966639605";
      hash = "sha256-WgjnptrCtLNYVlvSpX/IBiIDdTvB2Ukb2h0eTWbeuHI=";
      curlOptsList = [ "-H" "Accept: application/octet-stream" ];
      netrcImpureEnvVars = [ "GITHUB_TOKEN" ];
      netrcPhase = ''
        echo "machine api.github.com login x-access-token password $GITHUB_TOKEN" > netrc
      '';
    };
  };

  # Launch the pristine bun binary through the nix dynamic linker. glibc covers
  # every NEEDED lib (libc/libpthread/libdl/libm); stdenv.cc.cc.lib is added
  # defensively for any runtime dlopen of libstdc++/libgcc_s.
  #
  # LINUX ONLY. Both bindings force `glibc`'s outPath the moment they are
  # evaluated, and glibc does not evaluate on darwin -- so they must stay behind
  # `stdenv.isLinux` at every USE site, not merely be lazy here. The darwin
  # artifact needs none of this: a Mach-O binary carries its own load commands
  # and links against the system libSystem.
  libPath = lib.makeLibraryPath [ glibc stdenv.cc.cc.lib ];
  interpreter =
    if stdenv.hostPlatform.isAarch64 then "${glibc}/lib/ld-linux-aarch64.so.1"
    else if stdenv.hostPlatform.isx86_64 then "${glibc}/lib/ld-linux-x86-64.so.2"
    else throw "claude-failover-proxy: unsupported Linux architecture ${stdenv.hostPlatform.system}";
  expectedElfMachine =
    if stdenv.hostPlatform.isAarch64 then "b700"
    else if stdenv.hostPlatform.isx86_64 then "3e00"
    else throw "claude-failover-proxy: unsupported Linux architecture ${stdenv.hostPlatform.system}";

  privateSources = lib.filter (s: s != null) [
    (if sources ? ${stdenv.hostPlatform.system} then {
      name = sources.${stdenv.hostPlatform.system}.name;
      url = sources.${stdenv.hostPlatform.system}.url;
      outputHash = sources.${stdenv.hostPlatform.system}.outputHash;
      storePath = "${sources.${stdenv.hostPlatform.system}}";
    } else null)
    (if shaperSources ? ${stdenv.hostPlatform.system} then {
      name = shaperSources.${stdenv.hostPlatform.system}.name;
      url = shaperSources.${stdenv.hostPlatform.system}.url;
      outputHash = shaperSources.${stdenv.hostPlatform.system}.outputHash;
      storePath = "${shaperSources.${stdenv.hostPlatform.system}}";
    } else null)
  ];

  # Private SOURCE TREES (fetchFromGitHub of private repos), as opposed to the
  # flat release assets in `privateSources` above. Kept in a separate list on
  # purpose: the seeders already deployed (older cfp-prefetch,
  # weekly-reboot's gamebox seeding) read `privateSources`, handle flat files
  # only, and would break on a tree entry. Each package derives its own entry
  # from its `src` (passthru.privateTree: name, owner, repo, rev, outputHash,
  # storePath), so this list cannot drift from the pins. A tree is unpacked
  # from the GitHub tarball and added with
  #   nix store add --mode nar --name source <dir>
  # which lands on exactly the path fetchFromGitHub's output hash names; the
  # store name is always `source`, so `name` here is only a unique label for GC
  # roots and temp dirs.
  #
  # PER SYSTEM, and only what that system's hosts install, because every host
  # that runs cfp-prefetch tries to seed everything listed for it:
  #   aarch64-linux (devbox, cloudbox): ask-question (home.base.nix) and
  #     teamclaude (home.devbox.nix, cloudbox's teamclaude.service);
  #   x86_64-linux (gamebox): teamclaude only (users/dev/home.gamebox.nix);
  #     it does not install ask-question, and it holds no GitHub credential --
  #     weekly-reboot seeds its trees from devbox;
  #   aarch64-darwin (the Mac): both, which has a token in the Keychain.
  # Add a package to a system's list when a host of that system starts using it.
  privateTreesBySystem = {
    "aarch64-linux" = [ askQuestion teamclaude ];
    "aarch64-darwin" = [ askQuestion teamclaude ];
    "x86_64-linux" = [ teamclaude ];
  };
  askQuestion = callPackage ../ask-question { };
  teamclaude = callPackage ../teamclaude { };
  privateTrees = map (pkg: pkg.passthru.privateTree)
    (privateTreesBySystem.${stdenv.hostPlatform.system} or [ ]);

  shaper = stdenv.mkDerivation {
    pname = "cfp-shaper";
    inherit version;

    src = shaperSources.${stdenv.hostPlatform.system}
      or (throw "cfp-shaper: unsupported system ${stdenv.hostPlatform.system} (released targets: aarch64-linux, x86_64-linux)");

    dontUnpack = true;
    dontFixup = true;

    installPhase =
      if stdenv.isLinux then ''
        runHook preInstall

        magic="$(od -An -tx1 -N4 "$src" | tr -d ' \n')"
        if [ "$magic" != "7f454c46" ]; then
          echo "cfp-shaper: expected an ELF binary for ${stdenv.hostPlatform.system}, got magic $magic" >&2
          echo "  The ${stdenv.hostPlatform.system} shaperSources entry is probably pointing at another target's asset." >&2
          exit 1
        fi

        e_machine="$(od -An -tx1 -j18 -N2 "$src" | tr -d ' \n')"
        if [ "$e_machine" != "${expectedElfMachine}" ]; then
          echo "cfp-shaper: expected ELF e_machine ${expectedElfMachine} for ${stdenv.hostPlatform.system}, got $e_machine" >&2
          echo "  The ${stdenv.hostPlatform.system} shaperSources entry is probably pointing at another architecture's asset." >&2
          exit 1
        fi

        install -Dm755 "$src" "$out/libexec/cfp-shaper"
        mkdir -p "$out/bin"
        printf '#!%s\nexec %s --library-path %s "%s/libexec/cfp-shaper" "$@"\n' \
          "${stdenv.shell}" "${interpreter}" "${libPath}" "$out" \
          > "$out/bin/cfp-shaper"
        chmod +x "$out/bin/cfp-shaper"
        runHook postInstall
      '' else ''
        echo "cfp-shaper: unsupported system ${stdenv.hostPlatform.system}" >&2
        exit 1
      '';

    doCheck = false;

    meta = with lib; {
      description = "Personal request shaper / proxy frontend for Claude-on-Vertex and TeamClaude backends";
      homepage = "https://github.com/johnnymo87/claude-failover-proxy";
      license = licenses.mit;
      sourceProvenance = with sourceTypes; [ binaryNativeCode ];
      mainProgram = "cfp-shaper";
      platforms = [ "aarch64-linux" "x86_64-linux" ];
    };

    passthru = {
      inherit privateSources privateTrees;
    };
  };

in

stdenv.mkDerivation {
  pname = "claude-failover-proxy";
  inherit version;

  src = sources.${stdenv.hostPlatform.system}
    or (throw "claude-failover-proxy: unsupported system ${stdenv.hostPlatform.system} (released targets: aarch64-linux, aarch64-darwin)");

  # The "source" is a single binary; skip unpack.
  dontUnpack = true;

  # CRITICAL: never let the fixup phase run patchelf/strip on the bun binary --
  # it corrupts the appended bundle trailer (see header comment). On darwin the
  # trailer is a Mach-O __BUN segment rather than an appended ELF tail, but the
  # rule holds for a second reason: the released artifact is adhoc/linker-signed
  # (`codesign --verify --strict` passes), and strip would invalidate that
  # signature. A plain `install` copy preserves it.
  dontFixup = true;

  installPhase =
    if stdenv.isLinux then ''
      runHook preInstall

      # Refuse a binary for the WRONG OS. The release has one asset per target
      # and their hashes are bumped by an automated PR; a crossing there is
      # self-consistent (the hash matches the file it names) so Nix cannot catch
      # it, and the symptom is an exec-format error in a launchd/systemd respawn
      # loop far from the cause. Four bytes here turn that into a build failure.
      # ELF magic: 7f 45 4c 46.
      magic="$(od -An -tx1 -N4 "$src" | tr -d ' \n')"
      if [ "$magic" != "7f454c46" ]; then
        echo "claude-failover-proxy: expected an ELF binary for ${stdenv.hostPlatform.system}, got magic $magic" >&2
        echo "  The aarch64-linux sources entry is probably pointing at another target's asset." >&2
        exit 1
      fi

      install -Dm755 "$src" "$out/libexec/claude-failover-proxy"
      mkdir -p "$out/bin"
      # printf (single-quoted format) keeps "$@" literal in the emitted script;
      # nix interpolates the store paths, bash expands $out to bake the absolute
      # libexec path.
      printf '#!%s\nexec %s --library-path %s "%s/libexec/claude-failover-proxy" "$@"\n' \
        "${stdenv.shell}" "${interpreter}" "${libPath}" "$out" \
        > "$out/bin/claude-failover-proxy"
      chmod +x "$out/bin/claude-failover-proxy"
      runHook postInstall
    '' else ''
      runHook preInstall
      # Same wrong-OS guard as the linux branch above, mirrored. Mach-O 64-bit
      # little-endian magic is cf fa ed fe.
      magic="$(od -An -tx1 -N4 "$src" | tr -d ' \n')"
      if [ "$magic" != "cffaedfe" ]; then
        echo "claude-failover-proxy: expected a Mach-O binary for ${stdenv.hostPlatform.system}, got magic $magic" >&2
        echo "  The aarch64-darwin sources entry is probably pointing at another target's asset." >&2
        exit 1
      fi

      # No ld.so shim on darwin: a Mach-O executable resolves libSystem through
      # dyld on its own, and there is no interpreter to override. Install the
      # released binary directly as $out/bin/claude-failover-proxy.
      install -Dm755 "$src" "$out/bin/claude-failover-proxy"
      runHook postInstall
    '';

  doCheck = false;

  passthru = {
    inherit shaper sources shaperSources privateSources privateTrees;
  };

  meta = with lib; {
    description = "Personal budget-gated failover proxy: routes opencode Claude-on-Vertex traffic to Claude Max (TeamClaude) when the daily Vertex budget is exceeded";
    homepage = "https://github.com/johnnymo87/claude-failover-proxy";
    license = licenses.mit;
    sourceProvenance = with sourceTypes; [ binaryNativeCode ];
    mainProgram = "claude-failover-proxy";
    platforms = [ "aarch64-linux" "aarch64-darwin" ];
  };
}
