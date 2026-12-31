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
, probeModel ? null
, hostName ? null
, stallWatch ? true
, system ? null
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
    ${if probeModel != null then ''export GOOSE_CUTOVER_PROBE_MODEL="''${GOOSE_CUTOVER_PROBE_MODEL:-${probeModel}}"'' else ""}
    ${if hostName != null then ''export GOOSE_CUTOVER_HOST="''${GOOSE_CUTOVER_HOST:-${hostName}}"'' else ""}
    ${if !stallWatch then ''export GOOSE_CUTOVER_STALL_WATCH="0"'' else ""}
    ${if system != null then ''export GOOSE_CUTOVER_SYSTEM="${system}"'' else ""}
    exec ${python3}/bin/python3 ${./goose_cutover.py} "$@"
  '';
}
