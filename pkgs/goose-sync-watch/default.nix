# goose-sync-watch: alert the goose coordinator when johnnymo87/goose
# upstream-sync.yml (L1) fails or goes quiet (bead workstation-6w7i.27.19).
{ writeShellApplication
, python3
, gh
, coreutils
}:

writeShellApplication {
  name = "goose-sync-watch";
  runtimeInputs = [
    python3
    gh
    coreutils
  ];
  text = ''
    exec ${python3}/bin/python3 ${./goose_sync_watch.py} "$@"
  '';
}
