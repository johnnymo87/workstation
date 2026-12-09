{ writeShellApplication
, python3
, gh
, git
, nix
, curl
, jq
, util-linux
, systemd
, sqlite
, openssh
, goose-link
, cfp-prefetch
, driftAlert ? null
, turn-cut-notice ? null
}:

writeShellApplication {
  name = "goose-cutover";
  runtimeInputs = [
    python3
    gh
    git
    nix
    curl
    jq
    util-linux
    systemd
    sqlite
    openssh
    goose-link
    cfp-prefetch
  ];
  text = ''
    ${if driftAlert != null then ''export GOOSE_CUTOVER_ALERT="${driftAlert}"'' else ""}
    ${if turn-cut-notice != null then ''export GOOSE_CUTOVER_TURN_CUT_NOTICE="${turn-cut-notice}/bin/turn-cut-notice"'' else ""}
    exec ${python3}/bin/python3 ${./goose_cutover.py} "$@"
  '';
}
