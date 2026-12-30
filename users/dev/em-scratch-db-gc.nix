# Hourly garbage collection of old scratch databases in eternal-machinery's
# dev Postgres (devbox, 127.0.0.1:5434).
#
# WHY THIS EXISTS (eternal-machinery bead o0wga): on 2026-12-01 about 175 old
# scratch databases (2.7 GB) sat in the live dev cluster: MIX_TEST_PARTITION
# leftovers from before tests moved to :5444 (2026-11-17, see
# em-test-postgres.nix), and dated copies of the map (cartography_gl1129,
# cartography_fix1124b) that someone cloned for an experiment and never
# dropped. Jonathan: "maybe we could have an automated process for cleaning up
# the ones older than N days." N is 14.
#
# WHAT IT TOUCHES. Only databases whose name fully matches the ALLOWLIST:
#   cartography_test[a-z0-9_]+          MIX_TEST_PARTITION leftovers
#   cartography_[a-z]+[0-9]{4}[a-z]?    dated scratch map copies
#   scratch_[a-z0-9_]+
#   flk[a-z0-9_]*
# Anything else is never touched and is only counted in the summary line. The
# DENYLIST wins over the allowlist: cartography_dev, cartography_test,
# agentos_dev, agentos_test, codex_dev, codex_test, eternal_machinery_dev,
# eternal_machinery_test, postgres, template0, template1; any name containing
# "codex"; any name with "tec" as a token (tec_x, x_tec, a-tec-b); templates;
# databases that refuse connections. A database in a non-default tablespace is
# also kept (its files are not under base/<oid>, so its age cannot be read).
#
# HOW AGE IS JUDGED, from real signals and never from the name. last_use is the
# newest of:
#   created    mtime of base/<oid>/PG_VERSION, written once by CREATE DATABASE;
#   data write newest mtime of a file in base/<oid> whose name starts with a
#              numeric filenode >= 16384: user relations, with their _fsm, _vm
#              and _init forks and .N segments;
#   seen       the newest time THIS SCRIPT saw a client use it, from a state
#              file (~/.local/state/em-scratch-db-gc/last-seen.json), keyed
#              "<oid>:<name>" so a database recreated under an old name does
#              not inherit the old record. Two things set it: a client backend
#              in pg_stat_activity right now, and a rise of the
#              pg_stat_database.sessions counter since the previous run (a
#              session that came and went between two runs). Autovacuum
#              workers do not count in `sessions` (PG16: only client backends
#              report a connection; checked on 2026-12-01 against a cluster
#              with autovacuum_naptime=1s, where the counter rose by exactly
#              the client connects while autovacuum and autoanalyze ran in the
#              database). If the counter FALLS (stats reset after a crash) the
#              run re-baselines without marking anything. A database seen for
#              the first time has no baseline and is not marked.
# Catalog files (filenode < 16384), pg_internal.init, pg_filenode.map and
# PG_VERSION are left out of the data-write term on purpose: autovacuum and
# autoanalyze rewrite pg_class and pg_statistic in every database, and every
# connection rewrites pg_internal.init. Measured on devbox 2026-12-01:
# autoanalyze touched the catalogs of every test database through 11-30, and
# pg_internal.init of every database moved at the 04:43Z postmaster start. If
# those counted, nothing would ever look idle. The file times are read as
# superuser through SQL (pg_ls_dir, pg_stat_file), so the script connects ONLY
# to the `postgres` database: connecting to a candidate would itself rewrite
# its pg_internal.init and look like use. If any term cannot be read the
# database is kept, and the dry run says why.
#
# WHY HOURLY. Writes do not show a reader: a sidestack can hold a scratch map
# for days without writing a byte. Two read-only signals show it: the
# pg_stat_activity sample (a client right now) and the sessions counter (a
# client since the last run). The timer runs hourly so a long-lived client is
# caught by the first and a short one by the second. A database connected right
# now is always kept, and the DROP is DROP DATABASE without FORCE, one
# statement per database, so a client that connects between the decision and
# the drop makes the drop fail (logged, then the run goes on).
#
# PINNING. `COMMENT ON DATABASE x IS 'em-scratch-db-gc: keep'` keeps x forever
# (any comment that contains that text); the dry run logs "pinned by database
# comment" for it. Remove the comment to release it.
#
# OTHER LIMITS. At most EM_SCRATCH_DB_MAX_DROPS (25) databases are dropped per
# run, oldest last_use first, and the log says "deferred N" for the rest. If
# any user tablespace exists the run keeps everything and says so (a database
# in a tablespace has its files elsewhere, so its age cannot be read). A state
# file that cannot be parsed is renamed to last-seen.json.corrupt-<epoch>, and
# that run drops nothing. Only "connection refused", a missing socket file, or
# "the database system is shutting down" / "starting up" counts as the server
# being down (exit 0, one line); any other failure to connect (authentication,
# missing role, too many clients) exits 1.
#
# THE SECOND INSTANCE, em-test-db-gc (eternal-machinery bead g0khi). Every
# MIX_TEST_PARTITION leaves a database on the test-only Postgres, :5444
# (em-test-postgres.nix), and nothing dropped them: 359 went by hand on
# 2026-12-27. ~/.local/bin/em-test-db-gc is this same script with fixed
# settings:
#   - it can never reach :5434. It connects through the test cluster's own
#     socket directory, and with EM_SCRATCH_DB_DATA_DIR set every psql call,
#     the DROP's included, first checks in its own session that the server's
#     port and data directory are the expected ones and fails otherwise;
#   - EM_SCRATCH_DB_TESTS_ONLY narrows the allowlist to cartography_test<x>.
#     Upper case counts too there (mix creates the partition as typed). Plain
#     cartography_test, the main checkout's, is denylisted above. CI runs its
#     own Postgres per job and never uses this one;
#   - N is 3 days. A dropped partition costs one `mix ecto.create` and
#     `mix ecto.migrate`;
#   - its own state file, so the two never prune each other's records.
#
# If the server is down (the devenv Postgres often is) the run logs one line
# and exits 0. The run exits 0 on per-database failures too; only a bug exits
# nonzero.
#
# REHEARSE: `em-scratch-db-gc` with no flags is a dry run that decides exactly
# as a real run and prints "would drop" lines (and, in dry run only, one "keep"
# line with a reason per allowlisted database). It does record the connected
# databases in the state file, as every run does. `em-scratch-db-gc --apply`
# drops. CHANGE N with `--days N`, EM_SCRATCH_DB_DAYS, or `emScratchDbGcDays`
# below. The tests (users/dev/test-em-scratch-db-gc.sh) drive a throwaway
# cluster through EM_SCRATCH_DB_HOST / _PORT / _USER / _STATE / _PSQL; nothing
# shipped sets them.
{ config, pkgs, lib, isDevbox, ... }:

let
  emScratchDbGcDays = 14;
  emTestDbGcDays = 3;

  # Python lives in its own string so the Nix escaping rules (no "${" and no
  # two single quotes) are visible in one place. It never uses either.
  emScratchDbGcPy = ''
    import argparse
    import csv
    import io
    import json
    import os
    import re
    import subprocess
    import sys
    import tempfile
    import time
    from datetime import datetime, timezone

    PSQL = os.environ.get("EM_SCRATCH_DB_PSQL") or "${pkgs.postgresql_16}/bin/psql"
    HOST = os.environ.get("EM_SCRATCH_DB_HOST") or "127.0.0.1"
    PORT = os.environ.get("EM_SCRATCH_DB_PORT") or "5434"
    USER = os.environ.get("EM_SCRATCH_DB_USER") or None
    STATE = os.environ.get("EM_SCRATCH_DB_STATE") or os.path.expanduser(
        "~/.local/state/em-scratch-db-gc/last-seen.json")
    # Set for em-test-db-gc: the only data directory this run may talk to.
    DATA_DIR = os.environ.get("EM_SCRATCH_DB_DATA_DIR") or None
    TESTS_ONLY = os.environ.get("EM_SCRATCH_DB_TESTS_ONLY") == "1"

    ALLOW = [re.compile(p) for p in (
        r"cartography_test[a-z0-9_]+",
        r"cartography_[a-z]+[0-9]{4}[a-z]?",
        r"scratch_[a-z0-9_]+",
        r"flk[a-z0-9_]*",
    )]
    if TESTS_ONLY:
        ALLOW = [re.compile(r"cartography_test[A-Za-z0-9_]+")]
    DENY_EXACT = frozenset((
        "cartography_dev", "cartography_test", "agentos_dev", "agentos_test",
        "codex_dev", "codex_test", "eternal_machinery_dev",
        "eternal_machinery_test", "postgres", "template0", "template1",
    ))
    DENY_TEC = re.compile(r"(^|[_-])tec([_-]|$)")
    USER_FILENODE_MIN = 16384
    KEEP_COMMENT = "em-scratch-db-gc: keep"
    MAX_DROPS = int(os.environ.get("EM_SCRATCH_DB_MAX_DROPS") or "25")

    # Environment that could redirect the connection away from what the
    # header line claims.
    DROP_ENV = ("PGDATABASE", "PGHOST", "PGPORT", "PGUSER", "PGSERVICE",
                "PGSERVICEFILE", "PGOPTIONS", "PGHOSTADDR")


    class PsqlError(Exception):
        def __init__(self, rc, msg, full=""):
            Exception.__init__(self, msg)
            self.rc = rc
            self.msg = msg
            self.full = full

        def server_down(self):
            # Only "nothing is listening" or server shutting down / starting up
            # counts. Authentication, a missing role or too many clients are
            # failures a person must see.
            return self.rc == 2 and ("Connection refused" in self.full
                                     or "No such file or directory" in self.full
                                     or "the database system is shutting down" in self.full
                                     or "the database system is starting up" in self.full)


    def first_line(text):
        text = (text or "").strip()
        return text.splitlines()[0] if text else "no message"


    def sql_literal(text):
        q = chr(39)
        return q + text.replace(q, q * 2) + q


    # Runs first in every session when DATA_DIR is set. A DROP DATABASE cannot
    # share a transaction with it, but shares its connection, and
    # ON_ERROR_STOP ends the session before the next statement.
    def identity_guard():
        return (
            "DO $guard$ BEGIN "
            "IF current_setting('data_directory') <> %s OR current_setting('port') <> %s "
            "THEN RAISE EXCEPTION 'wrong server: port %%, data directory %%', "
            "current_setting('port'), current_setting('data_directory'); END IF; "
            "END $guard$"
        ) % (sql_literal(DATA_DIR), sql_literal(PORT))


    def psql(sql):
        # Always the postgres database: see the header comment.
        env = {k: v for k, v in os.environ.items() if k not in DROP_ENV}
        env["PGCONNECT_TIMEOUT"] = "10"
        env["LC_ALL"] = "C"
        env["PGOPTIONS"] = "-c statement_timeout=300000 -c lock_timeout=10000"
        cmd = [PSQL, "-X", "-q", "-w", "--csv", "-t", "-v", "ON_ERROR_STOP=1",
               "-h", HOST, "-p", PORT, "-d", "postgres"]
        if USER:
            cmd += ["-U", USER]
        if DATA_DIR:
            cmd += ["-c", identity_guard()]
        cmd += ["-c", sql]
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, env=env,
                               timeout=400)
        except subprocess.TimeoutExpired:
            raise PsqlError(124, "psql timed out")
        if r.returncode != 0:
            raise PsqlError(r.returncode, first_line(r.stderr), r.stderr)
        return list(csv.reader(io.StringIO(r.stdout)))


    def quote_ident(name):
        # The allowlist cannot produce a name that needs this; it is here so
        # the drop is safe by construction rather than by the regexes.
        return chr(34) + name.replace(chr(34), chr(34) * 2) + chr(34)


    def load_state():
        """Return (state, ok). State is {"seen": {key: epoch}, "sessions":
        {key: count}}. A missing file is an empty, fine state; an unreadable
        one is renamed aside and the run drops nothing."""
        empty = {"seen": {}, "sessions": {}}
        try:
            with open(STATE) as f:
                data = json.load(f)
        except FileNotFoundError:
            return empty, True
        except (OSError, ValueError):
            return empty, False

        def numbers(d):
            return isinstance(d, dict) and all(
                isinstance(k, str) and isinstance(v, (int, float))
                and not isinstance(v, bool) for k, v in d.items())
        if not (isinstance(data, dict) and numbers(data.get("seen"))
                and numbers(data.get("sessions"))):
            return empty, False
        return {"seen": {k: float(v) for k, v in data["seen"].items()},
                "sessions": {k: int(v) for k, v in data["sessions"].items()}}, True


    def save_state(state):
        os.makedirs(os.path.dirname(STATE), exist_ok=True)
        fd, tmp = tempfile.mkstemp(prefix=".last-seen.", dir=os.path.dirname(STATE))
        try:
            with os.fdopen(fd, "w") as f:
                json.dump(state, f, sort_keys=True)
                f.write("\n")
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, STATE)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise


    def set_aside_state(now):
        dest = "%s.corrupt-%d" % (STATE, int(now))
        n = 1
        while os.path.exists(dest):
            n += 1
            dest = "%s.corrupt-%d-%d" % (STATE, int(now), n)
        try:
            os.replace(STATE, dest)
        except OSError as e:
            return "could not be renamed (%s)" % e
        return "renamed to %s" % dest


    def allowlisted(name):
        return any(p.fullmatch(name) for p in ALLOW)


    def protected_reason(name, is_template, allow_conn):
        if name in DENY_EXACT:
            return "denylisted name"
        if "codex" in name:
            return "denylisted (codex)"
        if DENY_TEC.search(name):
            return "denylisted (tec token)"
        if is_template:
            return "template database"
        if not allow_conn:
            return "does not allow connections"
        return None


    def file_times(oid):
        """(created, last data write) as epoch seconds, each None if absent."""
        base = "base/%d" % oid
        sql = (
            "SELECT extract(epoch from (pg_stat_file('%s/PG_VERSION', true)).modification), "
            "(SELECT extract(epoch from max((pg_stat_file('%s/' || f, true)).modification)) "
            "FROM pg_ls_dir('%s', true, false) AS f "
            "WHERE f ~ '^[0-9]+' AND substring(f from '^[0-9]+')::numeric >= %d)"
        ) % (base, base, base, USER_FILENODE_MIN)
        rows = psql(sql)
        if len(rows) != 1 or len(rows[0]) != 2:
            raise PsqlError(1, "unexpected file-time result")
        def num(s):
            return float(s) if s != "" else None
        return num(rows[0][0]), num(rows[0][1])


    def utc_date(ts):
        return datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%d")


    def main():
        ap = argparse.ArgumentParser(
            description="Drop old scratch databases from the eternal-machinery dev Postgres. "
                        "Dry run unless --apply.")
        ap.add_argument("--apply", action="store_true", help="drop (default: dry run)")
        ap.add_argument("--days", type=int, default=None,
                        help="age threshold in days (default EM_SCRATCH_DB_DAYS or ${toString emScratchDbGcDays})")
        args = ap.parse_args()
        days = args.days
        if days is None:
            days = int(os.environ.get("EM_SCRATCH_DB_DAYS") or "${toString emScratchDbGcDays}")
        if days < 0:
            ap.error("--days must not be negative")
        apply = args.apply
        server = "%s:%s" % (HOST, PORT)
        now = time.time()

        # Sample who is connected right now. This is also the reachability probe.
        try:
            sampled = psql(
                "SELECT datid, datname FROM pg_stat_activity "
                "WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() "
                "AND datid IS NOT NULL")
            dbs = psql(
                "SELECT d.oid, d.datname, d.datistemplate, d.datallowconn, "
                "s.sessions, shobj_description(d.oid, 'pg_database') "
                "FROM pg_database d LEFT JOIN pg_stat_database s ON s.datid = d.oid "
                "ORDER BY d.datname")
            tablespaces = psql(
                "SELECT spcname FROM pg_tablespace "
                "WHERE spcname NOT IN ('pg_default', 'pg_global') ORDER BY spcname")
        except PsqlError as e:
            if e.server_down():
                print("em-scratch-db-gc: server %s unreachable (%s); nothing to do"
                      % (server, e.msg), flush=True)
                return 0
            print("em-scratch-db-gc: ERROR reading server %s: %s" % (server, e.msg),
                  file=sys.stderr, flush=True)
            return 1

        print("em-scratch-db-gc: mode=%s days=%d server=%s"
              % ("apply" if apply else "dry-run", days, server), flush=True)

        connected = set()
        state, state_ok = load_state()
        if not state_ok:
            print("em-scratch-db-gc: WARN state file %s is unreadable, %s; nothing "
                  "will be dropped this run, a fresh one is written from this sample"
                  % (STATE, set_aside_state(now)), flush=True)
        seen, sessions = state["seen"], state["sessions"]
        for row in sampled:
            connected.add(int(row[0]))
            seen["%s:%s" % (row[0], row[1])] = now
        new_sessions = {}
        for row in dbs:
            key = "%s:%s" % (row[0], row[1])
            if row[4] == "":
                continue
            cur = int(row[4])
            prev = sessions.get(key)
            # A rise is a session that came and went since the last run. A
            # fall (stats reset) or no baseline marks nothing.
            if prev is not None and cur > prev:
                seen[key] = now
            new_sessions[key] = cur
        live_keys = set("%s:%s" % (r[0], r[1]) for r in dbs)
        seen = {k: v for k, v in seen.items() if k in live_keys}
        try:
            save_state({"seen": seen, "sessions": new_sessions})
        except OSError as e:
            # No record means a later run could miss a client, so decide
            # nothing this run rather than decide on stale evidence.
            print("em-scratch-db-gc: WARN cannot write state %s (%s); nothing will be "
                  "dropped this run" % (STATE, e), flush=True)
            state_ok = False

        if tablespaces:
            print("em-scratch-db-gc: user tablespace exists (%s); a database there keeps "
                  "its files outside base/, so ages cannot be read. Keeping everything."
                  % ", ".join(t[0] for t in tablespaces), flush=True)
            return 0

        dropped = would = kept = failed = other = 0
        freed = 0.0
        candidates = []

        for row in dbs:
            oid, name = int(row[0]), row[1]
            is_template, allow_conn = row[2] == "t", row[3] == "t"
            comment = row[5]
            if not allowlisted(name):
                other += 1
                continue

            def keep(reason, always=False):
                nonlocal kept
                kept += 1
                if always or not apply:
                    print("keep %s: %s" % (name, reason), flush=True)

            why = protected_reason(name, is_template, allow_conn)
            if why:
                keep(why)
                continue
            if KEEP_COMMENT in comment:
                keep("pinned by database comment (%s)" % KEEP_COMMENT)
                continue
            if oid in connected:
                keep("connected now", always=True)
                continue
            if not state_ok:
                keep("state file not usable this run")
                continue
            try:
                created, written = file_times(oid)
            except PsqlError as e:
                keep("cannot read file times: %s" % e.msg)
                continue
            if created is None:
                keep("cannot read file times: no PG_VERSION")
                continue
            terms = [(created, "created")]
            if written is not None:
                terms.append((written, "data write"))
            seen_at = seen.get("%d:%s" % (oid, name))
            if seen_at is not None:
                terms.append((seen_at, "seen connected"))
            last_use, signal = max(terms, key=lambda t: t[0])
            age_days = (now - last_use) / 86400.0
            if now - last_use <= days * 86400:
                keep("last_use=%s (%s), %.1f days ago, within %d days"
                     % (utc_date(last_use), signal, age_days, days))
                continue
            candidates.append((last_use, signal, oid, name))

        # Oldest first, at most MAX_DROPS per run.
        candidates.sort(key=lambda c: (c[0], c[3]))
        deferred = max(0, len(candidates) - MAX_DROPS)
        for last_use, signal, oid, name in candidates[:MAX_DROPS]:
            try:
                size_mb = int(psql("SELECT pg_database_size(%d::oid)" % oid)[0][0]) / 1048576.0
            except (PsqlError, IndexError, ValueError) as e:
                kept += 1
                print("keep %s: cannot read size: %s" % (name, getattr(e, "msg", e)), flush=True)
                continue
            line = "%s %.1f MB last_use=%s (%s)" % (name, size_mb, utc_date(last_use), signal)
            if not apply:
                print("would drop " + line, flush=True)
                would += 1
                freed += size_mb
                continue
            try:
                psql("DROP DATABASE " + quote_ident(name))
            except PsqlError as e:
                failed += 1
                print("drop FAILED %s: %s" % (name, e.msg), flush=True)
                continue
            print("drop " + line, flush=True)
            dropped += 1
            freed += size_mb
        if deferred:
            print("deferred %d (at most %d per run, oldest last_use first)"
                  % (deferred, MAX_DROPS), flush=True)

        if apply:
            print("summary: dropped %d (freed %.1f MB), kept %d, drop failures %d, "
                  "%d other databases not touched, deferred %d" % (dropped, freed, kept, failed, other, deferred),
                  flush=True)
        else:
            print("summary: would drop %d (would free %.1f MB), kept %d, "
                  "%d other databases not touched, deferred %d" % (would, freed, kept, other, deferred),
                  flush=True)
        return 0


    sys.exit(main())
  '';
in
lib.mkIf isDevbox {
  # %t of em-test-postgres.nix's -k, spelled out for a run by hand.
  home.file.".local/bin/em-test-db-gc" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail
      export EM_SCRATCH_DB_HOST="''${XDG_RUNTIME_DIR:-/run/user/$(${pkgs.coreutils}/bin/id -u)}/em-test-postgres"
      export EM_SCRATCH_DB_PORT=5444
      export EM_SCRATCH_DB_USER=postgres
      export EM_SCRATCH_DB_DATA_DIR="${config.home.homeDirectory}/.local/share/eternal-machinery/test-pg"
      export EM_SCRATCH_DB_STATE="${config.home.homeDirectory}/.local/state/em-test-db-gc/last-seen.json"
      export EM_SCRATCH_DB_TESTS_ONLY=1
      export EM_SCRATCH_DB_DAYS=${toString emTestDbGcDays}
      unset EM_SCRATCH_DB_PSQL EM_SCRATCH_DB_MAX_DROPS
      # By store path, so it always runs the script it was built with.
      exec ${config.home.file.".local/bin/em-scratch-db-gc".source} "$@"
    '';
  };

  systemd.user.services.em-test-db-gc = {
    Unit = {
      Description = "Drop idle test databases from eternal-machinery's test-only Postgres (5444)";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/em-test-db-gc --apply";
      StandardOutput = "journal";
      StandardError = "journal";
      Nice = 19;
      IOSchedulingClass = "idle";
    };
  };

  systemd.user.timers.em-test-db-gc = {
    Unit = {
      Description = "Hourly test database GC (hourly so the connection sampling sees long-lived users)";
    };
    Timer = {
      OnCalendar = "*-*-* *:30:00";
      RandomizedDelaySec = "5min";
      Persistent = true;
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  home.file.".local/bin/em-scratch-db-gc" = {
    executable = true;
    text = "#!${pkgs.python3}/bin/python3\n" + emScratchDbGcPy;
  };

  systemd.user.services.em-scratch-db-gc = {
    Unit = {
      Description = "Drop old scratch databases from the eternal-machinery dev Postgres";
    };
    Service = {
      Type = "oneshot";
      # Skip quietly (condition, not failure) when dev Postgres on 5434 is not
      # accepting connections (stopped, stopping, or starting up — e.g. during
      # weekly reboots or stack shutdowns).
      ExecCondition = "${pkgs.postgresql_16}/bin/pg_isready -q -h 127.0.0.1 -p 5434";
      ExecStart = "%h/.local/bin/em-scratch-db-gc --apply";
      StandardOutput = "journal";
      StandardError = "journal";
      Nice = 19;
      IOSchedulingClass = "idle";
    };
  };

  systemd.user.timers.em-scratch-db-gc = {
    Unit = {
      Description = "Hourly scratch database GC (hourly so the connection sampling sees long-lived users)";
    };
    Timer = {
      # HOURLY, not nightly: the "seen connected" signal is a sample of
      # pg_stat_activity, and a sidestack that holds a scratch map for days
      # without writing is only visible to a sampler that runs often.
      OnCalendar = "hourly";
      RandomizedDelaySec = "5min";
      Persistent = true;
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };
}
