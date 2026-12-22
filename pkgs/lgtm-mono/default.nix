{
  lib,
  buildNpmPackage,
  nodejs_22,
  makeWrapper,
  bash,
  coreutils,
  jq,
  curl,
  docker,
  systemd,
  util-linux,
  gnugrep,
}:

buildNpmPackage rec {
  pname = "lgtm-mono";
  version = "1.0.0";

  nodejs = nodejs_22;

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./src
      ./scripts
      ./package.json
      ./package-lock.json
      ./tsconfig.json
      ./tsconfig.build.json
    ];
  };

  npmDepsHash = "sha256-5amVKzDR/T0DuiiZ4EcNAnWytRYU4ykUms9YiIIZH+8=";

  nativeBuildInputs = [ makeWrapper ];

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/libexec/lgtm-mono" "$out/bin" "$out/share/lgtm-mono"

    # Dist files
    cp -r dist "$out/libexec/lgtm-mono/dist"

    # Share scripts
    cp scripts/run.sh "$out/share/lgtm-mono/run.sh"
    cp scripts/mint-vertex-token.sh "$out/share/lgtm-mono/mint-vertex-token.sh"
    cp scripts/mint-github-app-token.sh "$out/share/lgtm-mono/mint-github-app-token.sh"
    cp scripts/port-test.Dockerfile "$out/share/lgtm-mono/port-test.Dockerfile"
    cp scripts/kill-switch.sh "$out/share/lgtm-mono/kill-switch.sh"
    chmod +x "$out/share/lgtm-mono/run.sh" "$out/share/lgtm-mono/mint-vertex-token.sh" "$out/share/lgtm-mono/mint-github-app-token.sh" "$out/share/lgtm-mono/kill-switch.sh"

    # Bin wrappers
    makeWrapper ${lib.getExe nodejs_22} "$out/bin/lgtm-mono" \
      --add-flags "$out/libexec/lgtm-mono/dist/main.js" \
      --set LGTM_MONO_TOOLING "$out"

    makeWrapper ${lib.getExe nodejs_22} "$out/bin/lgtm-mono-egress-watch" \
      --add-flags "$out/libexec/lgtm-mono/dist/egressWatch.js"

    makeWrapper ${lib.getExe nodejs_22} "$out/bin/lgtm-mono-feed-watch" \
      --add-flags "$out/libexec/lgtm-mono/dist/feedWatch.js"

    makeWrapper "$out/share/lgtm-mono/kill-switch.sh" "$out/bin/lgtm-mono-kill-switch" \
      --prefix PATH : ${lib.makeBinPath [ bash coreutils jq curl docker systemd util-linux gnugrep ]}

    runHook postInstall
  '';

  doCheck = false;

  meta = {
    description = "Host tooling and daemon scripts for the lgtm-mono container service";
    mainProgram = "lgtm-mono";
    platforms = lib.platforms.unix;
    license = lib.licenses.mit;
  };
}
