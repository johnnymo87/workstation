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
  env EM_SCRATCH_DB_HOST="${GC_HOST:-$sock}" EM_SCRATCH_DB_PORT="${GC_PORT:-$port}" \
      EM_SCRATCH_DB_USER="${GC_USER:-$su}" EM_SCRATCH_DB_STATE="$state" PGAPPNAME=gc-run \
      "$script_src" "$@" >"$out" 2>&1 || run_rc=$?
}
state_set() { # state_set <key> <epoch-offset-seconds>  (offset from now, may be negative): the seen map
  python3 - "$state" "$1" "$2" <<'PY'
import json, sys, time
p, k, off = sys.argv[1], sys.argv[2], float(sys.argv[3])
d = json.load(open(p))
d["seen"][k] = time.time() + off
json.dump(d, open(p, "w"))
PY
}
state_sessions_set() { # state_sessions_set <key> <count>
  python3 - "$state" "$1" "$2" <<'PY'
import json, sys
p, k, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
d = json.load(open(p))
d["sessions"][k] = n
json.dump(d, open(p, "w"))
PY
}
state_get() { # state_get <map> <key>: prints the value or nothing
  python3 -c "import json,sys; v=json.load(open(sys.argv[1]))[sys.argv[2]].get(sys.argv[3]); print('' if v is None else v)" "$state" "$1" "$2"
}
state_has() { [ -n "$(state_get seen "$1")" ]; }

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
mkdb scratch_pin
mkdb scratch_pin_other
q postgres "comment on database scratch_pin is 'sidestack map. em-scratch-db-gc: keep (jonathan)'" >/dev/null
q postgres "comment on database scratch_pin_other is 'please em-scratch-db-gc keep this'" >/dev/null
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
assert_log "$tmpdir/dry.log" "summary: would drop 11" "dry run summary counts the would-drops"
assert_no_log "$tmpdir/dry.log" "drop FAILED" "dry run attempts no drop"
state_has "$(oid_of scratch_conn):scratch_conn" && pass "dry run records the connected database in the state file" \
  || fail "dry run records the connected database in the state file"

# --- 2. the keep guards, in a dry run (reasons are only logged there) ---------

assert_log "$tmpdir/dry.log" "keep scratch_new3d: last_use=" "created 3 days ago: kept"
assert_log "$tmpdir/dry.log" "keep scratch_new_empty: last_use=" "PG_VERSION alone is 3 days old (no user data): kept"
assert_log "$tmpdir/dry.log" "(created)" "the created term is the one named"
assert_log "$tmpdir/dry.log" "keep scratch_pin: pinned by database comment (em-scratch-db-gc: keep)" "a database whose comment says em-scratch-db-gc: keep is kept, with the reason"
assert_log "$tmpdir/dry.log" "would drop scratch_pin_other " "a comment that is not the pin text does not pin"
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
state_sessions_set "999999:ghost_db" 5
run_gc "$tmpdir/dry2.log"
assert_log "$tmpdir/dry2.log" "keep scratch_seen: last_use=" "seen connected 1 hour ago (state file): kept"
assert_log "$tmpdir/dry2.log" "(seen connected)" "the seen-connected term is the one named"
assert_log "$tmpdir/dry2.log" "would drop scratch_recreated " "a record for an OLD oid with the same name does not protect a recreated database"
[ -z "$(state_get sessions "999999:ghost_db")" ] && [ -z "$(state_get seen "999999:ghost_db")" ] \
  && pass "state keys of databases that no longer exist are pruned, from both maps" \
  || fail "state keys of databases that no longer exist are pruned, from both maps"
state_has "$oid_seen:scratch_seen" && pass "state keys of live databases are kept" \
  || fail "state keys of live databases are kept"

# --- 4. --apply ---------------------------------------------------------------

run_gc "$tmpdir/apply.log" --apply
[ "$run_rc" = 0 ] && pass "apply exits 0" || fail "apply exits 0" "rc=$run_rc"
assert_log "$tmpdir/apply.log" "mode=apply days=14" "apply header names mode"
assert_log "$tmpdir/apply.log" "summary: dropped " "apply prints a dropped summary"
for n in cartography_testold1 cartography_gl1129 cartography_fix1124b scratch_old_a1 flk flk_old_2 flk_ok \
         scratch_recreated scratch_catfresh scratch_pin_other; do
  assert_dropped "$n" "apply drops idle old allowlisted $n"
  assert_log "$tmpdir/apply.log" "drop $n " "apply logs the drop of $n"
done
for n in scratch_new3d scratch_new_empty scratch_pin scratch_userwrite scratch_fsm scratch_seg scratch_conn scratch_seen \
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
ls "$state".corrupt-* >/dev/null 2>&1 && [ "$(cat "$state".corrupt-* | head -c 9)" = 'not json{' ] \
  && pass "unreadable state file: renamed aside as .corrupt-<epoch>, content intact" \
  || fail "unreadable state file: renamed aside as .corrupt-<epoch>, content intact"
run_gc "$tmpdir/bad2.log" --apply
assert_dropped scratch_corrupt "after the rewrite the next run drops it"
# The first-draft flat format ({key: epoch}) is not the current schema: same treatment.
mkdb scratch_flat; backdate scratch_flat 30
printf '{"1:x": 1.0}' > "$state"
run_gc "$tmpdir/flat.log" --apply
assert_kept scratch_flat "a state file of the wrong shape drops nothing"
[ "$(ls "$state".corrupt-* | wc -l)" = 2 ] && pass "a state file of the wrong shape is renamed aside too" \
  || fail "a state file of the wrong shape is renamed aside too"
run_gc "$tmpdir/flat2.log" --apply
assert_dropped scratch_flat "after the rewrite the next run drops it (flat)"

# --- 7b. the sessions counter: a client that came and went between two runs ----

wait_quiet() { # no client on any database but postgres (and scratch_conn if still there)
  for _ in $(seq 1 100); do
    [ "$(q postgres "select count(*) from pg_stat_activity where backend_type = 'client backend' and datname not in ('postgres', 'scratch_conn') and pid <> pg_backend_pid()")" = 0 ] && break
    sleep 0.1
  done
}
sessions_of() { q postgres "select sessions from pg_stat_database where datname = '$1'"; }

mkdb scratch_blip; backdate scratch_blip 30
wait_quiet
run_gc "$tmpdir/blip0.log"
assert_log "$tmpdir/blip0.log" "would drop scratch_blip " "first sight of a database sets a baseline and marks nothing"
before="$(sessions_of scratch_blip)"
q scratch_blip 'select 1' >/dev/null
for _ in $(seq 1 100); do [ "$(sessions_of scratch_blip)" -gt "$before" ] && break; sleep 0.1; done
[ "$(sessions_of scratch_blip)" -gt "$before" ] && pass "the sessions counter rose for a client that came and went" \
  || fail "the sessions counter rose for a client that came and went"
run_gc "$tmpdir/blip1.log"
assert_log "$tmpdir/blip1.log" "keep scratch_blip: last_use=" "a session between two runs: kept"
assert_log "$tmpdir/blip1.log" "(seen connected)" "a session between two runs: named as seen connected"
run_gc "$tmpdir/blip2.log" --apply
assert_kept scratch_blip "a session between two runs: apply keeps it"
state_set "$(oid_of scratch_blip):scratch_blip" -$((20 * 86400))
run_gc "$tmpdir/blip3.log" --apply
assert_dropped scratch_blip "once the sighting is older than N and no new session came, it goes"

# A counter that FALLS (stats reset after a crash) re-baselines and marks nothing.
mkdb scratch_fall; backdate scratch_fall 30
wait_quiet
run_gc "$tmpdir/fall0.log"
fall_key="$(oid_of scratch_fall):scratch_fall"
state_sessions_set "$fall_key" 1000000
run_gc "$tmpdir/fall1.log"
assert_log "$tmpdir/fall1.log" "would drop scratch_fall " "a fallen sessions counter marks nothing"
[ "$(state_get sessions "$fall_key")" = "$(sessions_of scratch_fall)" ] && pass "a fallen sessions counter is re-baselined" \
  || fail "a fallen sessions counter is re-baselined" "state: $(state_get sessions "$fall_key") real: $(sessions_of scratch_fall)"
run_gc "$tmpdir/fall2.log" --apply
assert_dropped scratch_fall "after re-baselining, an idle database goes"

# --- 7c. at most N drops per run, oldest first ---------------------------------

for pair in a:32 b:34 c:36 d:38 e:40; do mkdb "scratch_cap_${pair%%:*}"; backdate "scratch_cap_${pair%%:*}" "${pair##*:}"; done
wait_quiet
EM_SCRATCH_DB_MAX_DROPS=2 run_gc "$tmpdir/capdry.log"
assert_log "$tmpdir/capdry.log" "would drop scratch_cap_e " "cap: the oldest would be dropped"
assert_log "$tmpdir/capdry.log" "would drop scratch_cap_d " "cap: the second oldest would be dropped"
assert_no_log "$tmpdir/capdry.log" "would drop scratch_cap_c " "cap: the third oldest is deferred in the dry run too"
assert_log "$tmpdir/capdry.log" "deferred 3 (at most 2 per run" "cap: the dry run says deferred 3"
EM_SCRATCH_DB_MAX_DROPS=2 run_gc "$tmpdir/capapply.log" --apply
assert_dropped scratch_cap_e "cap: apply drops the oldest"
assert_dropped scratch_cap_d "cap: apply drops the second oldest"
for n in a b c; do assert_kept "scratch_cap_$n" "cap: apply defers scratch_cap_$n"; done
assert_log "$tmpdir/capapply.log" "deferred 3 (at most 2 per run" "cap: apply logs deferred 3"
run_gc "$tmpdir/capall.log" --apply
for n in a b c; do assert_dropped "scratch_cap_$n" "cap: the next run (default cap) takes scratch_cap_$n"; done
assert_no_log "$tmpdir/capall.log" "(at most" "cap: nothing deferred under the default cap"
grep -qF 'or "25"' "$script_src" && pass "the default cap is 25" || fail "the default cap is 25"

# --- 7d. a user tablespace: keep everything ------------------------------------

mkdb scratch_ts_old; backdate scratch_ts_old 30
mkdir -p "$tmpdir/ts"
q postgres "create tablespace scratch_ts location '$tmpdir/ts'" >/dev/null
run_gc "$tmpdir/ts1.log" --apply
[ "$run_rc" = 0 ] && pass "user tablespace: exits 0" || fail "user tablespace: exits 0" "rc=$run_rc"
assert_kept scratch_ts_old "user tablespace: an old idle database is kept"
assert_log "$tmpdir/ts1.log" "user tablespace exists (scratch_ts)" "user tablespace: says why"
q postgres 'drop tablespace scratch_ts' >/dev/null
run_gc "$tmpdir/ts2.log" --apply
assert_dropped scratch_ts_old "without the tablespace the same database goes"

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

run_rc=0; GC_HOST=127.0.0.1 GC_PORT=1 run_gc "$tmpdir/refused.log" --apply
[ "$run_rc" = 0 ] && pass "TCP connection refused: exits 0" || fail "TCP connection refused: exits 0" "rc=$run_rc" "$(cat "$tmpdir/refused.log")"
assert_log "$tmpdir/refused.log" "unreachable" "TCP connection refused: counts as server down"

# Server shutting down mid-run (e.g. during stack stop / host reboot) also counts as server down.
cat >"$tmpdir/psql-shutting-down" <<'EOF'
#!/bin/sh
echo 'psql: error: connection to server at "127.0.0.1", port 5434 failed: FATAL:  the database system is shutting down' >&2
exit 2
EOF
chmod +x "$tmpdir/psql-shutting-down"
run_rc=0
env EM_SCRATCH_DB_PSQL="$tmpdir/psql-shutting-down" EM_SCRATCH_DB_STATE="$state" \
  "$script_src" --apply >"$tmpdir/shutdown.log" 2>&1 || run_rc=$?
[ "$run_rc" = 0 ] && pass "server shutting down: exits 0" || fail "server shutting down: exits 0" "rc=$run_rc" "$(cat "$tmpdir/shutdown.log")"
assert_log "$tmpdir/shutdown.log" "unreachable" "server shutting down: counts as server down"

# Any other connection failure is NOT "server down": exit 1, loud.
GC_USER=no_such_role run_gc "$tmpdir/auth.log" --apply
[ "$run_rc" = 1 ] && pass "a missing role: exits 1" || fail "a missing role: exits 1" "rc=$run_rc" "$(cat "$tmpdir/auth.log")"
assert_log "$tmpdir/auth.log" "ERROR" "a missing role: says ERROR"
assert_no_log "$tmpdir/auth.log" "unreachable" "a missing role: is not called unreachable"

# --- 12. the second instance (em-test-db-gc): one server, test databases only ---

for n in cartography_testp1 cartography_testUpper scratch_t1 cartography_gl2229 cartography_testpinned; do
  mkdb "$n"; backdate "$n" 30
done
q postgres "comment on database cartography_testpinned is 'em-scratch-db-gc: keep (someone)'" >/dev/null
wait_quiet

EM_SCRATCH_DB_DATA_DIR=/somewhere/else run_gc "$tmpdir/wrongdir.log" --apply
[ "$run_rc" = 1 ] && pass "wrong data directory: exits 1" || fail "wrong data directory: exits 1" "rc=$run_rc" "$(cat "$tmpdir/wrongdir.log")"
assert_log "$tmpdir/wrongdir.log" "wrong server: port $port, data directory $data" "wrong data directory: says which server answered"
assert_kept cartography_testp1 "wrong data directory: nothing is dropped"

# The same socket reached under another port number: what a stale or hijacked
# socket file would look like.
mkdir -p "$tmpdir/sock2"
ln -s "$sock/.s.PGSQL.$port" "$tmpdir/sock2/.s.PGSQL.5444"
EM_SCRATCH_DB_DATA_DIR="$data" GC_HOST="$tmpdir/sock2" GC_PORT=5444 run_gc "$tmpdir/wrongport.log" --apply
[ "$run_rc" = 1 ] && pass "right data directory, wrong port: exits 1" || fail "right data directory, wrong port: exits 1" "rc=$run_rc" "$(cat "$tmpdir/wrongport.log")"
assert_kept cartography_testp1 "right data directory, wrong port: nothing is dropped"

# The server changes between the decision and the drop: every session checks
# for itself, so the DROP's own check must stop it.
swap="$tmpdir/psql-swap"
cat >"$swap" <<EOF
#!$(command -v bash)
args=("\$@")
case "\$*" in *"DROP DATABASE"*) args=("\${args[@]//"$data"//gone}") ;; esac
exec "$real_psql" "\${args[@]}"
EOF
chmod +x "$swap"
EM_SCRATCH_DB_DATA_DIR="$data" EM_SCRATCH_DB_TESTS_ONLY=1 EM_SCRATCH_DB_PSQL="$swap" run_gc "$tmpdir/swap.log" --apply
assert_log "$tmpdir/swap.log" "drop FAILED cartography_testp1: ERROR:  wrong server" "the DROP's own session checks the server"
assert_kept cartography_testp1 "a DROP on the wrong server drops nothing"

EM_SCRATCH_DB_DATA_DIR="$data" EM_SCRATCH_DB_TESTS_ONLY=1 run_gc "$tmpdir/tests.log" --apply --days 3
[ "$run_rc" = 0 ] && pass "right server: exits 0" || fail "right server: exits 0" "rc=$run_rc" "$(cat "$tmpdir/tests.log")"
assert_dropped cartography_testp1 "tests only: an idle test partition goes"
assert_dropped cartography_testUpper "tests only: so does one typed in upper case"
assert_kept scratch_t1 "tests only: a scratch_ database stays"
assert_kept cartography_gl2229 "tests only: a dated name stays"
assert_kept cartography_test "tests only: plain cartography_test stays"
assert_kept cartography_dev "tests only: cartography_dev stays"
assert_kept cartography_testpinned "tests only: a pinned test partition stays"

# The shipped wrapper itself, pointed at a server that is not the test cluster.
wrapper_src="$tmpdir/em-test-db-gc"
if [ -n "${EM_TEST_DB_GC_SRC:-}" ]; then
  cp "$EM_TEST_DB_GC_SRC" "$wrapper_src"
else
  nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths \
    "git+file:$repo_root#homeConfigurations.dev.config.home.file.\".local/bin/em-test-db-gc\".source" \
    | xargs cat >"$wrapper_src"
fi
chmod +x "$wrapper_src"
mkdb cartography_testwrap; backdate cartography_testwrap 30
mkdir -p "$tmpdir/xdg"
ln -s "$tmpdir/sock2" "$tmpdir/xdg/em-test-postgres"
q postgres "create role postgres superuser login" >/dev/null
run_rc=0
env XDG_RUNTIME_DIR="$tmpdir/xdg" EM_SCRATCH_DB_PORT=5434 EM_SCRATCH_DB_DATA_DIR= \
  "$wrapper_src" --apply >"$tmpdir/wrap.log" 2>&1 || run_rc=$?
[ "$run_rc" = 1 ] && pass "em-test-db-gc on another server: exits 1" || fail "em-test-db-gc on another server: exits 1" "rc=$run_rc" "$(cat "$tmpdir/wrap.log")"
assert_log "$tmpdir/wrap.log" "wrong server: port $port, data directory $data" "em-test-db-gc's fixed settings win over the caller's environment"
assert_kept cartography_testwrap "em-test-db-gc on another server: nothing is dropped"
for line in EM_SCRATCH_DB_PORT=5444 EM_SCRATCH_DB_TESTS_ONLY=1 EM_SCRATCH_DB_DAYS=3; do
  if grep -qx "export $line" "$wrapper_src"; then pass "em-test-db-gc sets $line"; else fail "em-test-db-gc sets $line"; fi
done

# --- tally -------------------------------------------------------------------

printf '\n%d passed, %d failed\n' "$passes" "$failures"
[ "$failures" -eq 0 ] || exit 1
echo "all em-scratch-db-gc tests passed"
