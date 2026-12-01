#!/usr/bin/env bash
# Regression tests for devbox's hourly em-scratch-db-gc.
# Run: bash users/dev/test-em-scratch-db-gc.sh
#
# WHY THIS SUITE EXISTS. em-scratch-db-gc runs DROP DATABASE, unattended and
# hourly, against the Postgres that holds the live eternal-machinery map
# (cartography_dev) and agent state. Every guard is one more place a drop can
# wrongly happen, so every keep-assertion below was confirmed to FAIL under a
# mutation that disables the guard it covers (the mutations are recorded in the
# commit message that introduced this file). A guard that rots must not stay
# green.
#
# THE SUITE NEVER TOUCHES THE REAL :5434 SERVER. It starts a throwaway cluster
# (initdb into a temp dir, unix socket only) and points the script at it with
# EM_SCRATCH_DB_HOST / _PORT / _USER / _STATE.
#
# Databases are "aged" by backdating their files on disk with touch -d, after a
# CHECKPOINT so a later flush does not give them a fresh mtime. The script
# reads exactly those mtimes through pg_stat_file, so this is the same signal
# it sees in production.

set -o errexit -o nounset -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmpdir="$(mktemp -d)"
pids=()
cleanup() {
  for p in "${pids[@]:-}"; do
    [ -n "$p" ] || continue
    kill -INT "$p" 2>/dev/null || true
  done
  # Wait for the postmaster to go before removing its data directory.
  for p in "${pids[@]:-}"; do
    [ -n "$p" ] || continue
    for _ in $(seq 1 100); do kill -0 "$p" 2>/dev/null || break; sleep 0.1; done
  done
  rm -rf "$tmpdir"
}
trap cleanup EXIT

passes=0
failures=0

pass() { printf 'PASS  %s\n' "$1"; passes=$((passes + 1)); }
fail() {
  printf 'FAIL  %s\n' "$1"
  shift || true
  for line in "$@"; do printf '      %s\n' "$line"; done
  failures=$((failures + 1))
}

# --- the script under test ---------------------------------------------------

script_src="$tmpdir/em-scratch-db-gc"
if [ -n "${EM_SCRATCH_DB_GC_SRC:-}" ]; then
  cp "$EM_SCRATCH_DB_GC_SRC" "$script_src"
else
  nix --extra-experimental-features 'nix-command flakes dynamic-derivations' \
    eval --raw "git+file:$repo_root#homeConfigurations.dev.config.home.file.\".local/bin/em-scratch-db-gc\".text" \
    > "$script_src"
fi
[ -s "$script_src" ] || { echo "FAIL: empty em-scratch-db-gc source"; exit 1; }
chmod +x "$script_src"

# --- a throwaway cluster -----------------------------------------------------

if ! command -v initdb >/dev/null 2>&1; then
  pgout="$(nix --extra-experimental-features 'nix-command flakes' eval --raw \
    "git+file:$repo_root#homeConfigurations.dev.pkgs.postgresql_16.outPath")"
  PATH="$pgout/bin:$PATH"
fi

data="$tmpdir/pgdata"
sock="$tmpdir/sock"
port=54329
su=testsu
mkdir -p "$sock"
initdb -D "$data" -U "$su" --auth=trust --no-sync --encoding=UTF8 --locale=C >"$tmpdir/initdb.log" 2>&1 \
  || { cat "$tmpdir/initdb.log"; echo "FAIL: initdb"; exit 1; }
postgres -D "$data" -k "$sock" -c listen_addresses='' -p "$port" \
  -c fsync=off -c autovacuum=off -c log_connections=on \
  -c log_line_prefix='%a ' >"$tmpdir/pg.log" 2>&1 &
pids+=("$!")
for _ in $(seq 1 100); do
  pg_isready -q -h "$sock" -p "$port" && break
  sleep 0.1
done
pg_isready -q -h "$sock" -p "$port" || { cat "$tmpdir/pg.log"; echo "FAIL: cluster did not start"; exit 1; }

q() { # q <db> <sql>
  psql -X -At -q -v ON_ERROR_STOP=1 -h "$sock" -p "$port" -U "$su" -d "$1" -c "$2"
}
oid_of() { q postgres "select oid from pg_database where datname = '$1'"; }
db_exists() { [ -n "$(q postgres "select 1 from pg_database where datname = '$1'")" ]; }

# mkdb <name> [days-old]: create, put one table in it, and (with days-old)
# backdate every file in the database directory. Call `settle` once after all
# are created, before backdating matters.
mkdb() {
  q postgres "create database \"$1\"" >/dev/null
  q "$1" "create table t as select generate_series(1,1000) as n" >/dev/null
}
backdate() { # backdate <name> <days>
  # Flush first: a dirty page written later would give the file a fresh mtime.
  q postgres checkpoint >/dev/null
  local oid; oid="$(oid_of "$1")"
  # A database in a non-default tablespace has no base/<oid> directory.
  [ -d "$data/base/$oid" ] || return 0
  find "$data/base/$oid" -type f -exec touch -d "$2 days ago" {} +
}
touch_in() { # touch_in <name> <file> <when>
  local oid; oid="$(oid_of "$1")"
  touch -d "$3" "$data/base/$oid/$2"
}
table_file() { q "$1" "select pg_relation_filepath('t')"; }

assert_kept() { # assert_kept <db> <msg>
  if db_exists "$1"; then pass "$2"; else fail "$2" "expected $1 to exist, it was dropped"; fi
}
assert_dropped() {
  if db_exists "$1"; then fail "$2" "expected $1 dropped, it still exists"; else pass "$2"; fi
}
assert_log() { # assert_log <file> <fixed string> <msg>
  if grep -qF -- "$2" "$1"; then pass "$3"; else fail "$3" "missing in $1: $2" "$(sed 's/^/      | /' "$1")"; fi
}
assert_no_log() {
  if grep -qF -- "$2" "$1"; then fail "$3" "unexpected in $1: $2"; else pass "$3"; fi
}

state="$tmpdir/state/last-seen.json"
run_rc=0
run_gc() { # run_gc <outfile> [args...]: sets run_rc
  local out="$1"; shift
  run_rc=0
  env EM_SCRATCH_DB_HOST="$sock" EM_SCRATCH_DB_PORT="$port" EM_SCRATCH_DB_USER="$su" \
      EM_SCRATCH_DB_STATE="$state" PGAPPNAME=gc-run \
      "$script_src" "$@" >"$out" 2>&1 || run_rc=$?
}
state_set() { # state_set <key> <epoch-offset-seconds>  (offset from now, may be negative)
  python3 - "$state" "$1" "$2" <<'PY'
import json, sys, time
p, k, off = sys.argv[1], sys.argv[2], float(sys.argv[3])
d = json.load(open(p))
d[k] = time.time() + off
json.dump(d, open(p, "w"))
PY
}
state_has() { python3 -c "import json,sys; sys.exit(0 if sys.argv[2] in json.load(open(sys.argv[1])) else 1)" "$state" "$1"; }

# --- fixtures ----------------------------------------------------------------

old=30
# Allowlisted, old, idle: these are dropped.
for n in cartography_testold1 cartography_gl1129 cartography_fix1124b scratch_old_a1 flk flk_old_2 flk_ok; do mkdb "$n"; done
# Allowlisted but each protected by one guard.
mkdb scratch_new3d        # created 3 days ago
mkdb scratch_userwrite    # old, but its table file was written 2 days ago
mkdb scratch_fsm          # old, but a user-relation _fsm fork is 2 days old
mkdb scratch_seg          # old, but a user-relation .1 segment is 2 days old
mkdb scratch_catfresh     # old, only catalog files and pg_internal.init are fresh
mkdb scratch_conn         # old, a client is connected
mkdb scratch_seen         # old, the state file saw a client 1 hour ago
mkdb scratch_recreated    # a recreated name; the state holds the OLD oid
q postgres 'create database scratch_new_empty' >/dev/null   # old files, but created 3 days ago
mkdir -p "$tmpdir/ts"
q postgres "create tablespace scratch_ts location '$tmpdir/ts'" >/dev/null
q postgres 'create database scratch_in_ts tablespace scratch_ts' >/dev/null
mkdb scratch_noconn
mkdb scratch_tmpl
# Denylisted names: old and idle, never dropped.
for n in cartography_dev cartography_test codex_dev codex_test agentos_dev agentos_test \
         eternal_machinery_dev eternal_machinery_test tec_codex_x scratch_tec flk_codex \
         scratch_my_codex_thing scratch_a_tec_b; do mkdb "$n"; done
# Not on the allowlist: old and idle, never dropped.
for n in myapp_old cartography_gl112 cartography_gl11299 scratch; do mkdb "$n"; done
q postgres 'create database "Scratch_Upper"' >/dev/null
q postgres 'create database "scratch-dash"' >/dev/null

old_oid_recreated="$(oid_of scratch_recreated)"
q postgres 'drop database scratch_recreated' >/dev/null
mkdb scratch_recreated
q postgres 'alter database scratch_noconn with allow_connections false' >/dev/null
q postgres 'alter database scratch_tmpl with is_template true' >/dev/null

q postgres checkpoint >/dev/null

all_dbs="$(q postgres "select datname from pg_database where datname not in ('postgres','template0','template1') order by 1")"
for n in $all_dbs; do backdate "$n" "$old"; done

backdate scratch_new3d 3
touch_in scratch_new_empty PG_VERSION '3 days ago'
touch -d '2 days ago' "$data/$(table_file scratch_userwrite)"
tf_fsm="$data/$(table_file scratch_fsm)"; touch -d '2 days ago' "${tf_fsm}_fsm"
tf_seg="$data/$(table_file scratch_seg)"; touch -d '2 days ago' "${tf_seg}.1"
touch_in scratch_catfresh pg_internal.init 'now'
touch_in scratch_catfresh pg_filenode.map 'now'
touch_in scratch_catfresh 1259 'now'
touch_in scratch_catfresh 2619 'now'

# A client connected to scratch_conn, kept alive for the first runs.
psql -X -q -h "$sock" -p "$port" -U "$su" -d scratch_conn -c 'select pg_sleep(300)' >/dev/null 2>&1 &
pids+=("$!")
for _ in $(seq 1 100); do
  [ "$(q postgres "select count(*) from pg_stat_activity where datname = 'scratch_conn' and backend_type = 'client backend'")" = 1 ] && break
  sleep 0.1
done

# --- 1. dry run: decides like a real run, drops nothing -----------------------

run_gc "$tmpdir/dry.log"
[ "$run_rc" = 0 ] && pass "dry run exits 0" || fail "dry run exits 0" "rc=$run_rc"
assert_log "$tmpdir/dry.log" "mode=dry-run days=14" "dry run header names mode and N"
for n in cartography_testold1 cartography_gl1129 cartography_fix1124b scratch_old_a1 flk flk_old_2 flk_ok scratch_recreated; do
  assert_log "$tmpdir/dry.log" "would drop $n " "dry run logs would drop $n"
  assert_kept "$n" "dry run does not drop $n"
done
assert_log "$tmpdir/dry.log" "(created)" "dry run names the signal that decided"
assert_log "$tmpdir/dry.log" "summary: would drop 10" "dry run summary counts the would-drops"
assert_no_log "$tmpdir/dry.log" "drop FAILED" "dry run attempts no drop"
state_has "$(oid_of scratch_conn):scratch_conn" && pass "dry run records the connected database in the state file" \
  || fail "dry run records the connected database in the state file"

# --- 2. the keep guards, in a dry run (reasons are only logged there) ---------

assert_log "$tmpdir/dry.log" "keep scratch_new3d: last_use=" "created 3 days ago: kept"
assert_log "$tmpdir/dry.log" "keep scratch_new_empty: last_use=" "PG_VERSION alone is 3 days old (no user data): kept"
assert_log "$tmpdir/dry.log" "(created)" "the created term is the one named"
assert_log "$tmpdir/dry.log" "keep scratch_in_ts: non-default tablespace" "a database in a non-default tablespace: kept"
assert_log "$tmpdir/dry.log" "keep scratch_userwrite: last_use=" "old PG_VERSION, user-relation write 2 days ago: kept"
assert_log "$tmpdir/dry.log" "(data write)" "the data-write term is the one named"
assert_log "$tmpdir/dry.log" "keep scratch_fsm: last_use=" "fresh _fsm fork of a user relation: kept"
assert_log "$tmpdir/dry.log" "keep scratch_seg: last_use=" "fresh .1 segment of a user relation: kept"
assert_log "$tmpdir/dry.log" "would drop scratch_catfresh " "only catalog files and pg_internal.init fresh: would drop"
assert_log "$tmpdir/dry.log" "keep scratch_conn: connected now" "client connected: logged as connected now"
assert_log "$tmpdir/dry.log" "keep scratch_noconn: does not allow connections" "datallowconn off: kept"
assert_log "$tmpdir/dry.log" "keep scratch_tmpl: template database" "datistemplate: kept"
assert_log "$tmpdir/dry.log" "keep scratch_tec: denylisted (tec token)" "scratch_tec: denied on the tec token"
assert_log "$tmpdir/dry.log" "keep scratch_a_tec_b: denylisted (tec token)" "a_tec_b: denied on the tec token"
assert_log "$tmpdir/dry.log" "keep flk_codex: denylisted (codex)" "flk_codex: denied on codex"
assert_log "$tmpdir/dry.log" "keep scratch_my_codex_thing: denylisted (codex)" "name containing codex: denied"
assert_no_log "$tmpdir/dry.log" "cartography_dev" "a non-allowlisted name is not even logged"
assert_no_log "$tmpdir/dry.log" "myapp_old" "myapp_old is not logged"
assert_no_log "$tmpdir/dry.log" "Scratch_Upper" "case-different name is not logged"
assert_no_log "$tmpdir/dry.log" "scratch-dash" "dash name is not logged"
assert_no_log "$tmpdir/dry.log" "cartography_gl112 " "cartography_gl112 (3 digits) is not logged"
assert_no_log "$tmpdir/dry.log" "cartography_gl112:" "cartography_gl112 (3 digits) has no keep line"
assert_no_log "$tmpdir/dry.log" "cartography_gl11299" "cartography_gl11299 (5 digits) is not logged"

# --- 3. state-file guards, set up between runs --------------------------------

oid_seen="$(oid_of scratch_seen)"
state_set "$oid_seen:scratch_seen" -3600
state_set "$old_oid_recreated:scratch_recreated" -60
state_set "999999:ghost_db" -60
run_gc "$tmpdir/dry2.log"
assert_log "$tmpdir/dry2.log" "keep scratch_seen: last_use=" "seen connected 1 hour ago (state file): kept"
assert_log "$tmpdir/dry2.log" "(seen connected)" "the seen-connected term is the one named"
assert_log "$tmpdir/dry2.log" "would drop scratch_recreated " "a record for an OLD oid with the same name does not protect a recreated database"
state_has "999999:ghost_db" && fail "state keys of databases that no longer exist are pruned" \
  || pass "state keys of databases that no longer exist are pruned"
state_has "$oid_seen:scratch_seen" && pass "state keys of live databases are kept" \
  || fail "state keys of live databases are kept"

# --- 4. --apply ---------------------------------------------------------------

run_gc "$tmpdir/apply.log" --apply
[ "$run_rc" = 0 ] && pass "apply exits 0" || fail "apply exits 0" "rc=$run_rc"
assert_log "$tmpdir/apply.log" "mode=apply days=14" "apply header names mode"
assert_log "$tmpdir/apply.log" "summary: dropped " "apply prints a dropped summary"
for n in cartography_testold1 cartography_gl1129 cartography_fix1124b scratch_old_a1 flk flk_old_2 flk_ok \
         scratch_recreated scratch_catfresh; do
  assert_dropped "$n" "apply drops idle old allowlisted $n"
  assert_log "$tmpdir/apply.log" "drop $n " "apply logs the drop of $n"
done
for n in scratch_new3d scratch_new_empty scratch_in_ts scratch_userwrite scratch_fsm scratch_seg scratch_conn scratch_seen \
         scratch_noconn scratch_tmpl; do
  assert_kept "$n" "apply keeps $n"
done
for n in cartography_dev cartography_test codex_dev codex_test agentos_dev agentos_test \
         eternal_machinery_dev eternal_machinery_test tec_codex_x scratch_tec flk_codex \
         scratch_my_codex_thing scratch_a_tec_b; do
  assert_kept "$n" "apply never drops denylisted $n, old and idle"
done
for n in myapp_old cartography_gl112 cartography_gl11299 scratch Scratch_Upper scratch-dash; do
  assert_kept "$n" "apply never drops non-allowlisted $n, old and idle"
done
assert_log "$tmpdir/apply.log" "keep scratch_conn: connected now" "apply still logs a connected database"
assert_no_log "$tmpdir/apply.log" "keep scratch_new3d" "apply keeps the journal short: no reason line for an ordinary keep"

# --- 5. after the client leaves, the state file keeps it ----------------------

q postgres "select pg_terminate_backend(pid) from pg_stat_activity where datname = 'scratch_conn'" >/dev/null
for _ in $(seq 1 100); do
  [ "$(q postgres "select count(*) from pg_stat_activity where datname = 'scratch_conn'")" = 0 ] && break
  sleep 0.1
done
run_gc "$tmpdir/after.log" --apply
assert_kept scratch_conn "after the client disconnects, the last-seen record still keeps the database"
run_gc "$tmpdir/after-dry.log"
assert_log "$tmpdir/after-dry.log" "keep scratch_conn: last_use=" "…and the dry run says it is the last-seen record"
assert_log "$tmpdir/after-dry.log" "(seen connected)" "…named as seen connected"
# Positive control: age that record past N and the same database goes.
state_set "$(oid_of scratch_conn):scratch_conn" -$((20 * 86400))
state_set "$oid_seen:scratch_seen" -$((20 * 86400))
run_gc "$tmpdir/aged.log" --apply
assert_dropped scratch_conn "a last-seen record older than N no longer protects"
assert_dropped scratch_seen "the same for the 1-hour record once aged"
assert_kept scratch_userwrite "the other guards are unaffected by aging the state"

# --- 6. N: flag, env, default -------------------------------------------------

mkdb scratch_days; backdate scratch_days 30
run_gc "$tmpdir/d1.log" --days 40
assert_log "$tmpdir/d1.log" "days=40" "--days sets N"
assert_log "$tmpdir/d1.log" "keep scratch_days: last_use=" "--days 40 keeps a 30-day-idle database"
EM_SCRATCH_DB_DAYS=40 run_gc "$tmpdir/d2.log"
assert_log "$tmpdir/d2.log" "days=40" "EM_SCRATCH_DB_DAYS sets N"
run_gc "$tmpdir/d3.log" --days 7
assert_log "$tmpdir/d3.log" "would drop scratch_days " "--days 7 would drop it"
run_gc "$tmpdir/d4.log" --apply --days 40
assert_kept scratch_days "--apply --days 40 keeps a 30-day-idle database"
run_gc "$tmpdir/d5.log" --apply
assert_dropped scratch_days "the default N is 14"

# --- 7. a damaged state file drops nothing -------------------------------------

mkdb scratch_corrupt; backdate scratch_corrupt 30
printf 'not json{' > "$state"
run_gc "$tmpdir/bad.log" --apply
[ "$run_rc" = 0 ] && pass "unreadable state file: exits 0" || fail "unreadable state file: exits 0" "rc=$run_rc"
assert_kept scratch_corrupt "unreadable state file: nothing is dropped"
assert_log "$tmpdir/bad.log" "unreadable" "unreadable state file: says so"
python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$state" && pass "unreadable state file: rewritten valid" \
  || fail "unreadable state file: rewritten valid"
run_gc "$tmpdir/bad2.log" --apply
assert_dropped scratch_corrupt "after the rewrite the next run drops it"

# --- 8. only ever the postgres database ---------------------------------------

conn_lines="$(grep -F 'application_name=gc-run' "$tmpdir/pg.log" | grep -F 'connection authorized' || true)"
[ -n "$conn_lines" ] && pass "the log shows the script's connections" || fail "the log shows the script's connections"
if printf '%s\n' "$conn_lines" | grep -F 'database=' | grep -vF 'database=postgres' | grep -q .; then
  fail "the script connects only to the postgres database" "$(printf '%s\n' "$conn_lines" | grep -vF 'database=postgres')"
else
  pass "the script connects only to the postgres database"
fi

# --- 9. the drop is quoted, never forced --------------------------------------

grep -qF 'psql("DROP DATABASE " + quote_ident(name))' "$script_src" \
  && pass "the drop statement quotes the identifier" || fail "the drop statement quotes the identifier"
grep -qiF 'FORCE' "$script_src" && fail "the drop is not DROP DATABASE ... WITH (FORCE)" \
  || pass "the drop is not DROP DATABASE ... WITH (FORCE)"

# --- 10. a failed drop is logged and the run goes on ---------------------------

# Hold scratch_late open from a second client AFTER the decision: simulated by a
# client that connects inside the script's window, here by making the drop
# itself fail. A database with a client cannot be dropped without FORCE, so
# connect to one the script has not yet seen: sample happens first, so the
# client must arrive between sample and drop. Approximate it with a psql wrapper
# that connects to scratch_late in the background on the first call that
# carries DROP, then lets the real psql run.
mkdb scratch_late; backdate scratch_late 30
mkdb scratch_zz_after; backdate scratch_zz_after 30
wrapper="$tmpdir/psql-wrapper"
real_psql="$(command -v psql)"
cat >"$wrapper" <<EOF
#!$(command -v bash)
case "\$*" in
  *"DROP DATABASE \"scratch_late\""*)
    "$real_psql" -X -q -h "$sock" -p "$port" -U "$su" -d scratch_late -c 'select pg_sleep(60)' >/dev/null 2>&1 &
    for _ in \$(seq 1 100); do
      [ "\$("$real_psql" -X -At -q -h "$sock" -p "$port" -U "$su" -d postgres -c "select count(*) from pg_stat_activity where datname = 'scratch_late' and backend_type = 'client backend'")" = 1 ] && break
      sleep 0.1
    done
    ;;
esac
exec "$real_psql" "\$@"
EOF
chmod +x "$wrapper"
EM_SCRATCH_DB_PSQL="$wrapper" run_gc "$tmpdir/late.log" --apply
[ "$run_rc" = 0 ] && pass "a drop that fails (client arrived in between): exits 0" || fail "a drop that fails: exits 0" "rc=$run_rc"
assert_kept scratch_late "a client that connects between decision and drop keeps the database (no FORCE)"
assert_log "$tmpdir/late.log" "drop FAILED scratch_late" "the failed drop is logged"
assert_dropped scratch_zz_after "the run goes on after a failed drop"
q postgres "select pg_terminate_backend(pid) from pg_stat_activity where datname = 'scratch_late'" >/dev/null

# --- 11. server down ----------------------------------------------------------

rm -f "$state"
run_rc=0
env EM_SCRATCH_DB_HOST="$sock" EM_SCRATCH_DB_PORT=1 EM_SCRATCH_DB_USER="$su" EM_SCRATCH_DB_STATE="$state" \
  "$script_src" --apply >"$tmpdir/down.log" 2>&1 || run_rc=$?
[ "$run_rc" = 0 ] && pass "server down: exits 0" || fail "server down: exits 0" "rc=$run_rc"
[ "$(wc -l <"$tmpdir/down.log")" = 1 ] && pass "server down: exactly one line" \
  || fail "server down: exactly one line" "$(cat "$tmpdir/down.log")"
assert_log "$tmpdir/down.log" "unreachable" "server down: the line says unreachable"
[ -e "$state" ] && fail "server down: the state file is not written" || pass "server down: the state file is not written"

# --- tally -------------------------------------------------------------------

printf '\n%d passed, %d failed\n' "$passes" "$failures"
[ "$failures" -eq 0 ] || exit 1
echo "all em-scratch-db-gc tests passed"
