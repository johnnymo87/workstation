{ lib
, python3
}:

python3.pkgs.buildPythonApplication {
  pname = "goose-poll-guard";
  version = "0.1.0";
  format = "other";

  src = ./.;

  dontBuild = true;

  installPhase = ''
    runHook preInstall

    mkdir -p $out/bin
    cp poll_guard.py $out/bin/goose-poll-guard
    chmod +x $out/bin/goose-poll-guard

    runHook postInstall
  '';

  meta = with lib; {
    description = "Fail-open, env-gated goose PreToolUse hook that logs/redirects worker sleep/polling loops to proper wait tools";
    license = licenses.mit;
    platforms = platforms.unix;
    mainProgram = "goose-poll-guard";
  };
}
