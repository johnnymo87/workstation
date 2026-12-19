# codex-lb-reauth -- re-authenticate local codex-lb via Mac Chrome CDP (9222).
#
# Starts a browser OAuth flow on local codex-lb (:2455), opens and focuses the
# OpenAI sign-in tab via cdp-focus-proxy (:9222), captures the
# localhost:1455/auth/callback redirect from CDP, and submits it to codex-lb's
# /api/oauth/manual-callback endpoint. Works from cloudbox and devbox over the
# existing 9222 reverse forward without SSH LocalForward for 2455 or 1455.
{ lib, stdenvNoCC, python3 }:

stdenvNoCC.mkDerivation {
  pname = "codex-lb-reauth";
  version = "1.0.0";
  src = ./codex_lb_reauth.py;
  dontUnpack = true;
  dontBuild = true;

  installPhase = ''
    mkdir -p "$out/bin"
    cp "$src" "$out/bin/codex-lb-reauth"
    chmod +x "$out/bin/codex-lb-reauth"
    patchShebangs "$out/bin/codex-lb-reauth"
  '';

  buildInputs = [ python3 ];

  meta = {
    description = "Re-authenticate local codex-lb ChatGPT account through Chrome CDP (port 9222)";
    mainProgram = "codex-lb-reauth";
    platforms = lib.platforms.unix;
  };
}
