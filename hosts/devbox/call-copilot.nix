# call-copilot: personal browser + SIP + AI call co-pilot (johnnymo87/call-copilot).
# Bead call-copilot-729.23 (T13); design §8.9 in that repo.
#
# WHAT RUNS. A FastAPI/uvicorn server (one worker) on 127.0.0.1:8740 only,
# reached from the Mac through the SSH tunnel. It runs from the DEDICATED
# deploy clone /home/dev/projects/call-copilot-deploy, never the primary dev
# checkout: a branch checked out there would otherwise become production (the
# lgtm precedent). It is a clone, not a worktree, because disk-cleanup prunes
# old worktrees. Deploy procedure: docs/deploy.md in the call-copilot repo.
#
# WHO IT RUNS AS. A dedicated system user, NOT dev (security review on
# call-copilot-729.22): agents run as dev and could otherwise read the
# LiveKit/SIP keys from /proc/<pid>/environ, or the cockpit secret, and place a
# real PSTN call. Not DynamicUser either: DynamicUser forces ProtectHome, and the
# SQLite DB must stay shared with dev's `callctl` / `call-copilot-mcp` (they
# draft briefs and read results directly from the DB, design §8.2).
#
# FILESYSTEM VIEW. /home/dev is 0700, so the unit sees an empty read-only tmpfs
# on /home with exactly two read-only binds: the deploy clone, and dev's
# uv-managed CPython (the venv's python is a symlink into it). The service runs
# .venv/bin/call-copilot-server directly rather than `uv run`, so it never
# writes to the venv. nix-ld resolves the livekit FFI and onnxruntime wheels
# with its default paths; the ExecStartPre smoke proves that inside this exact
# view, with this interpreter, every start.
#
# DATA. /var/lib/call-copilot, setgid group call-copilot, 2770; dev is in the
# group. calls.db is pre-created 0660 so dev's CLI/MCP can use it; SQLite gives
# the -wal/-shm sidecars the main file's mode. cockpit.secret is created 0600 by
# the server and is NOT group-readable, which is the call gate (below).
#
# WHO CAN TRIGGER A CALL. Dialing needs a cockpit session, which needs a login
# ticket HMAC'd with cockpit.secret. dev cannot read that file, so without sudo
# dev cannot mint a ticket or dial. `sudo call-copilot-login-url` mints one for
# the human; the helper deliberately does not escalate by itself, so using it
# is an explicit sudo act. WHAT THIS DOES NOT STOP (stated plainly): dev has
# passwordless sudo on devbox, so any dev process willing to run sudo can mint
# a ticket and dial. The unit also executes code dev can write (the deploy
# clone and dev's uv CPython; the login helper runs that code as this user with
# the secret readable, so a planted change takes effect without a restart).
# And through the group, dev can write calls.db directly (brief rows
# included). So the uid split keeps the keys out of dev's ordinary reads and
# out of /proc/<pid>/environ; it is not a barrier against a deliberate dev-uid
# actor. Structural follow-ups are beads under call-copilot-729.
#
# SECRETS. EnvironmentFile = the root-only sops template from
# configuration.nix (call-copilot.env); PID 1 reads it, so it is visible only to
# this uid and root. No restartUnits on those secrets, and restartIfChanged =
# false here: a rebuild or rotation must never kill a live call. Restart by
# hand between calls (`sudo systemctl restart call-copilot`).
{ config, pkgs, lib, ... }:

let
  deployDir = "/home/dev/projects/call-copilot-deploy";
  uvPythonDir = "/home/dev/.local/share/uv/python";
  dataDir = "/var/lib/call-copilot";
  venvBin = "${deployDir}/.venv/bin";

  # Shared by the service and the login-url helper, so both see the same files.
  sandbox = {
    User = "call-copilot";
    Group = "call-copilot";
    UMask = "0007";
    WorkingDirectory = deployDir;
    TemporaryFileSystem = [ "/home:ro" ];
    BindReadOnlyPaths = [ deployDir uvPythonDir ];
    ProtectSystem = "strict";
    ReadWritePaths = [ dataDir ];
    PrivateTmp = true;
    NoNewPrivileges = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectControlGroups = true;
    RestrictSUIDSGID = true;
    Environment = [
      "HOME=${dataDir}"
      "CALL_COPILOT_DATA_DIR=${dataDir}"
      "PYTHONUNBUFFERED=1"
      "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      # The per-call Slack alert mentions Jonathan (his devbox-workspace user
      # id, not a secret) so it pushes (call-copilot-729.40; the security
      # coordinator asked for the mention). Delete to post without a push.
      "CALL_COPILOT_ALERT_SLACK_MENTION=U0CKTGLSULR"
    ];
  };

  # Imports the native pieces the way a call does: livekit's Rust FFI library
  # (FfiClient loads and initialises it) and onnxruntime running the bundled
  # Silero VAD model once. Prints nothing derived from the environment.
  smoke = pkgs.writeText "call-copilot-smoke.py" ''
    import numpy as np
    import onnxruntime
    from livekit.rtc._ffi_client import FfiClient
    from call_copilot.copilot.vad import WINDOW_SAMPLES, SileroVadModel

    FfiClient.instance
    SileroVadModel()(np.zeros(WINDOW_SAMPLES, dtype=np.float32))
    print(f"call-copilot smoke OK: livekit FFI loaded, onnxruntime {onnxruntime.__version__} ran Silero VAD")
  '';

  # The same settings as systemd-run properties, generated from `sandbox` so
  # the helper and the service cannot drift apart.
  propValue = v:
    if builtins.isBool v then (if v then "yes" else "no")
    else if builtins.isList v then lib.concatStringsSep " " v
    else toString v;
  sandboxProps = lib.concatMapStringsSep " " (p: "-p ${lib.escapeShellArg p}") (
    lib.mapAttrsToList (k: v: "${k}=${propValue v}") (removeAttrs sandbox [ "Environment" ])
    ++ map (e: "Environment=${e}") sandbox.Environment
  );

  # Mints a single-use cockpit login URL as the service user (cockpit.secret is
  # unreadable by dev). Run from the Mac as:
  #   ssh -t devbox sudo call-copilot-login-url
  # It does not sudo by itself: escalation stays an explicit, visible act.
  loginUrl = pkgs.writeShellScriptBin "call-copilot-login-url" ''
    set -euo pipefail
    if [ "$(id -u)" -ne 0 ]; then
      echo "call-copilot-login-url: run it as root: sudo call-copilot-login-url" >&2
      exit 1
    fi
    exec ${pkgs.systemd}/bin/systemd-run --quiet --pipe --wait --collect \
      ${sandboxProps} \
      -- ${venvBin}/callctl login-url
  '';
in
{
  users.groups.call-copilot = { };
  users.users.call-copilot = {
    isSystemUser = true;
    group = "call-copilot";
    home = dataDir;
  };
  users.users.dev.extraGroups = [ "call-copilot" ];

  systemd.tmpfiles.rules = [
    "d ${dataDir} 2770 call-copilot call-copilot -"
    "f ${dataDir}/calls.db 0660 call-copilot call-copilot -"
  ];

  # dev's callctl / call-copilot-mcp must open the server's DB, not a private
  # one under ~/.local/share. environment.variables reaches login shells only;
  # goose-serve's tool shells are non-login, so set it on that unit as well
  # (goose-serve has restartIfChanged = false: picked up at its next restart,
  # together with dev's new group).
  environment.variables.CALL_COPILOT_DATA_DIR = dataDir;
  systemd.services.goose-serve.environment.CALL_COPILOT_DATA_DIR = dataDir;
  environment.systemPackages = [ loginUrl ];

  systemd.services.call-copilot = {
    description = "call-copilot cockpit server (127.0.0.1:8740)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    # A rebuild must never kill a live call. Deploys and secret rotations
    # restart it by hand, between calls (docs/deploy.md).
    restartIfChanged = false;
    # A broken deploy should stop, not loop forever re-running the smoke.
    startLimitIntervalSec = 600;
    startLimitBurst = 3;

    serviceConfig = sandbox // {
      Type = "simple";
      EnvironmentFile = config.sops.templates."call-copilot.env".path;
      ExecStartPre = "${venvBin}/python ${smoke}";
      # call-copilot-server pins uvicorn workers=1 and host 127.0.0.1.
      ExecStart = "${venvBin}/call-copilot-server";
      MemoryMax = "2G";
      TimeoutStartSec = 120;
      Restart = "on-failure";
      RestartSec = 15;
    };
  };
}
