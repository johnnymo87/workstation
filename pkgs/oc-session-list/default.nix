{ lib
, stdenvNoCC
, bun
, makeWrapper
}:

stdenvNoCC.mkDerivation {
  pname = "oc-session-list";
  version = "0.2.0";

  src = ./src;

  nativeBuildInputs = [ bun makeWrapper ];

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild

    mkdir -p dist

    bun build oc-session-list.ts \
      --target=bun \
      --format=esm \
      --outdir=dist \
      --sourcemap=external

    runHook postBuild
  '';

  doCheck = true;

  # Smoke test only -- the full binary suite runs in the `oc-session-list-bin`
  # flake check (pkgs/oc-session-list/test.sh) and unit tests run in
  # `oc-session-list-unit`.
  checkPhase = ''
    runHook preCheck

    bun --no-install ./dist/oc-session-list.js --help

    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p $out/bin $out/libexec
    cp dist/oc-session-list.js $out/libexec/
    if [ -f dist/oc-session-list.js.map ]; then
      cp dist/oc-session-list.js.map $out/libexec/
    fi

    makeWrapper ${bun}/bin/bun $out/bin/oc-session-list \
      --add-flags "--no-install $out/libexec/oc-session-list.js"

    runHook postInstall
  '';

  meta = with lib; {
    description = "Standalone Goose session-list CLI for Neovim session pickers";
    homepage = "https://github.com/johnnymo87/workstation";
    license = licenses.mit;
    platforms = platforms.all;
  };
}
