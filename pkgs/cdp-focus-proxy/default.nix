{
  lib,
  stdenvNoCC,
  bun,
  makeWrapper,
}:

stdenvNoCC.mkDerivation {
  pname = "cdp-focus-proxy";
  version = "1.0.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./filter.ts
      ./proxy.ts
      ./raise-agent-tab.ts
    ];
  };

  nativeBuildInputs = [ makeWrapper ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/libexec/cdp-focus-proxy" "$out/bin"
    cp filter.ts proxy.ts raise-agent-tab.ts "$out/libexec/cdp-focus-proxy/"

    makeWrapper ${lib.getExe bun} "$out/bin/cdp-focus-proxy" \
      --add-flags "$out/libexec/cdp-focus-proxy/proxy.ts"

    makeWrapper ${lib.getExe bun} "$out/bin/raise-agent-tab" \
      --add-flags "$out/libexec/cdp-focus-proxy/raise-agent-tab.ts"

    runHook postInstall
  '';

  meta = {
    description = "Focus-filtering CDP proxy and escape-hatch helper for Chrome-Agent";
    platforms = lib.platforms.unix;
  };
}
