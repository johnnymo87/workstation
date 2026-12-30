{ lib
, stdenvNoCC
, makeWrapper
, python3
, gh
, git
, coreutils
, curl
, systemd
, util-linux
, openssh
, procps
, turn-cut-notice ? null
, cfp-prefetch ? null
}:

let
  runtimePath = lib.makeBinPath (
    [
      gh
      git
      coreutils
      curl
      systemd
      util-linux
      openssh
      procps
    ]
    ++ lib.optional (turn-cut-notice != null) turn-cut-notice
    ++ lib.optional (cfp-prefetch != null) cfp-prefetch
  );
in
stdenvNoCC.mkDerivation {
  pname = "weekly-reboot";
  version = "0.1.0";

  src = ./.;

  nativeBuildInputs = [ makeWrapper ];

  dontBuild = true;

  doCheck = true;

  # NOT the CI gate (users/dev/test-unwired-tests.sh requires a flake.nix check);
  # `checks.weekly-reboot` in flake.nix is the pinned CI gate.
  checkPhase = ''
    runHook preCheck
    ${python3.interpreter} test_weekly_reboot.py
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin" "$out/libexec/weekly-reboot"
    cp weekly_reboot.py "$out/libexec/weekly-reboot/weekly_reboot.py"
    chmod +x "$out/libexec/weekly-reboot/weekly_reboot.py"

    makeWrapper "${python3.interpreter}" "$out/bin/weekly-reboot" \
      --add-flags "$out/libexec/weekly-reboot/weekly_reboot.py" \
      --prefix PATH : "${runtimePath}" \
      --suffix PATH : "/run/current-system/sw/bin:/home/dev/.nix-profile/bin"

    makeWrapper "${python3.interpreter}" "$out/bin/weekly-reboot-ctl" \
      --add-flags "$out/libexec/weekly-reboot/weekly_reboot.py" \
      --add-flags "ctl" \
      --prefix PATH : "${runtimePath}" \
      --suffix PATH : "/run/current-system/sw/bin:/home/dev/.nix-profile/bin"
    runHook postInstall
  '';

  meta = with lib; {
    description = "Unattended weekly NixOS switch and reboot orchestrator";
    license = licenses.mit;
    platforms = platforms.linux;
    mainProgram = "weekly-reboot";
  };
}
