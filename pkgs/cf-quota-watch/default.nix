{ lib
, python3
}:

python3.pkgs.buildPythonApplication {
  pname = "cf-quota-watch";
  version = "0.1.0";
  format = "other";

  src = ./.;

  dontBuild = true;
  doCheck = true;

  checkPhase = ''
    runHook preCheck
    ${python3.interpreter} test_cf_quota_watch.py
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin
    cp cf_quota_watch.py $out/bin/cf-quota-watch
    chmod +x $out/bin/cf-quota-watch
    patchShebangs $out/bin/cf-quota-watch
    runHook postInstall
  '';

  meta = with lib; {
    description = "Hourly Cloudflare Free Plan quota watchdog that alerts via Pigeon /alert";
    platforms = platforms.unix;
    mainProgram = "cf-quota-watch";
  };
}
