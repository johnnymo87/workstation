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
#   seen       the newest time THIS SCRIPT saw a client backend connected to
#              it, from a state file (~/.local/state/em-scratch-db-gc/
#              last-seen.json), keyed "<oid>:<name>" so a database recreated
#              under an old name does not inherit the old record.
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
# WHY HOURLY. Writes do not show a long-lived reader: a sidestack can hold a
# scratch map for days without writing a byte. The only way to see it is to
# sample pg_stat_activity, so the timer runs hourly and each run records every
# database that has a client right now. A database connected right now is
# always kept, and the DROP is DROP DATABASE without FORCE, one statement per
# database, so a client that connects between the decision and the drop makes
# the drop fail (logged, then the run goes on).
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
{ pkgs, lib, isDevbox, ... }:

let
  emScratchDbGcDays = 14;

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

    ALLOW = [re.compile(p) for p in (
        r"cartography_test[a-z0-9_]+",
        r"cartography_[a-z]+[0-9]{4}[a-z]?",
        r"scratch_[a-z0-9_]+",
        r"flk[a-z0-9_]*",
    )]
    DENY_EXACT = frozenset((
        "cartography_dev", "cartography_test", "agentos_dev", "agentos_test",
        "codex_dev", "codex_test", "eternal_machinery_dev",
        "eternal_machinery_test", "postgres", "template0", "template1",
    ))
    DENY_TEC = re.compile(r"(^|[_-])tec([_-]|$)")
    DEFAULT_TABLESPACE = 1663
    USER_FILENODE_MIN = 16384

    # Environment that could redirect the connection away from what the
    # header line claims.
    DROP_ENV = ("PGDATABASE", "PGHOST", "PGPORT", "PGUSER", "PGSERVICE",
                "PGSERVICEFILE", "PGOPTIONS", "PGHOSTADDR")


    class PsqlError(Exception):
        def __init__(self, rc, msg):
            Exception.__init__(self, msg)
            self.rc = rc
            self.msg = msg


    def first_line(text):
        text = (text or "").strip()
        return text.splitlines()[0] if text else "no message"


    def psql(sql):
        # Always the postgres database: see the header comment.
        env = {k: v for k, v in os.environ.items() if k not in DROP_ENV}
        env["PGCONNECT_TIMEOUT"] = "10"
        env["PGOPTIONS"] = "-c statement_timeout=300000 -c lock_timeout=10000"
        cmd = [PSQL, "-X", "-q", "-w", "--csv", "-t", "-v", "ON_ERROR_STOP=1",
               "-h", HOST, "-p", PORT, "-d", "postgres"]
        if USER:
            cmd += ["-U", USER]
        cmd += ["-c", sql]
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, env=env,
                               timeout=400)
        except subprocess.TimeoutExpired:
            raise PsqlError(124, "psql timed out")
        if r.returncode != 0:
            raise PsqlError(r.returncode, first_line(r.stderr))
        return list(csv.reader(io.StringIO(r.stdout)))


    def quote_ident(name):
        # The allowlist cannot produce a name that needs this; it is here so
        # the drop is safe by construction rather than by the regexes.
        return chr(34) + name.replace(chr(34), chr(34) * 2) + chr(34)


    def load_state():
        """Return (state, ok). A missing file is an empty, fine state; an
        unreadable one is not fine, and the run drops nothing."""
        try:
            with open(STATE) as f:
                data = json.load(f)
        except FileNotFoundError:
            return {}, True
        except (OSError, ValueError):
            return {}, False
        if not isinstance(data, dict) or not all(
                isinstance(k, str) and isinstance(v, (int, float))
                and not isinstance(v, bool) for k, v in data.items()):
            return {}, False
        return {k: float(v) for k, v in data.items()}, True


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
                "SELECT oid, datname, datistemplate, datallowconn, dattablespace "
                "FROM pg_database ORDER BY datname")
        except PsqlError as e:
            if e.rc == 2:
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
            print("em-scratch-db-gc: WARN state file %s is unreadable; nothing will be "
                  "dropped this run, it is rewritten from this sample" % STATE, flush=True)
        for row in sampled:
            connected.add(int(row[0]))
        old_state = dict(state)
        for row in sampled:
            state["%s:%s" % (row[0], row[1])] = now
        live_keys = set("%s:%s" % (r[0], r[1]) for r in dbs)
        state = {k: v for k, v in state.items() if k in live_keys}
        try:
            save_state(state)
        except OSError as e:
            # No record means a later run could miss a long-lived reader, so
            # decide nothing this run rather than decide on stale evidence.
            print("em-scratch-db-gc: WARN cannot write state %s (%s); nothing will be "
                  "dropped this run" % (STATE, e), flush=True)
            state_ok = False

        dropped = would = kept = failed = other = 0
        freed = 0.0

        for row in dbs:
            oid, name = int(row[0]), row[1]
            is_template, allow_conn = row[2] == "t", row[3] == "t"
            tablespace = int(row[4])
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
            if tablespace != DEFAULT_TABLESPACE:
                keep("non-default tablespace; file times not readable")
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
            seen = old_state.get("%d:%s" % (oid, name))
            if seen is not None:
                terms.append((seen, "seen connected"))
            last_use, signal = max(terms, key=lambda t: t[0])
            age_days = (now - last_use) / 86400.0
            if now - last_use <= days * 86400:
                keep("last_use=%s (%s), %.1f days ago, within %d days"
                     % (utc_date(last_use), signal, age_days, days))
                continue
            try:
                size_mb = int(psql("SELECT pg_database_size(%d::oid)" % oid)[0][0]) / 1048576.0
            except (PsqlError, IndexError, ValueError) as e:
                keep("cannot read size: %s" % getattr(e, "msg", e))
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

        if apply:
            print("summary: dropped %d (freed %.1f MB), kept %d, drop failures %d, "
                  "%d other databases not touched" % (dropped, freed, kept, failed, other),
                  flush=True)
        else:
            print("summary: would drop %d (would free %.1f MB), kept %d, "
                  "%d other databases not touched" % (would, freed, kept, other),
                  flush=True)
        return 0


    sys.exit(main())
  '';
in
lib.mkIf isDevbox {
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
