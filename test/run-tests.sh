#!/bin/sh
# In-container logic verification: run entrypoint.sh directly inside the test image
# (tmpfs check bypassed, temp dirs). Invoked by ./test/run-docker.sh; not a host-local test.
#
#   ./test/run-docker.sh
#
# Requires: sqlite3 and sqlite3_rsync (mandatory), provided by the image toolchain.
# Note: the script under test uses fixed paths such as /tmp/sync.requested and
# /tmp/sync.result, so run only one copy at a time; the failure/guard markers use
# test-only overrides in this run's temp directory to avoid interference with leftover
# external processes.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
EP_SRC="$REPO/entrypoint.sh"

SQLITE="$(command -v sqlite3 || true)"
RSYNC="$(command -v sqlite3_rsync || true)"

[ -n "$SQLITE" ] || {
  echo "Missing sqlite3: run inside the Docker image via ./test/run-docker.sh" >&2
  exit 1
}
[ -n "$RSYNC" ] || {
  echo "Missing sqlite3_rsync: run inside the Docker image via ./test/run-docker.sh" >&2
  exit 1
}

TMP="$(mktemp -d "${TMPDIR:-/tmp}/kuma-ramdisk-test.XXXXXX")"
trap 'pkill -f "$TMP/entrypoint.sh" 2>/dev/null; rm -rf "$TMP"' EXIT

# Copy entrypoint to a temp directory: keeps the repository untouched and allows exact
# process cleanup by path.
cp "$EP_SRC" "$TMP/entrypoint.sh"
EP="$TMP/entrypoint.sh"
LOG="$TMP/logs"
mkdir -p "$LOG"

PASS=0
FAIL=0
FAILED=""
SKIP=0

ok()    { PASS=$((PASS+1)); echo "  PASS: $*"; }
bad()   { FAIL=$((FAIL+1)); FAILED="$FAILED\n  - $*"; echo "  FAIL: $*"; }
skip()  { SKIP=$((SKIP+1)); echo "  SKIP: $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

wait_for() { # wait_for <tries> <condition> (polls every 0.1s)
  wait_tries="$1"
  wait_cond="$2"
  wait_i=0
  while [ "$wait_i" -lt "$wait_tries" ]; do
    if eval "$wait_cond"; then
      return 0
    fi
    sleep 0.1
    wait_i=$((wait_i + 1))
  done
  return 1
}

fixture() { # fixture <path> <monitors> [page_size]
  p="$1"; m="$2"; ps="${3:-4096}"
  rm -f "$p"
  "$SQLITE" "$p" "PRAGMA page_size=$ps;
    CREATE TABLE user (id INTEGER PRIMARY KEY, username TEXT);
    CREATE TABLE monitor (id INTEGER PRIMARY KEY, name TEXT, active INTEGER);
    CREATE TABLE heartbeat (id INTEGER PRIMARY KEY, monitor_id INTEGER, status INTEGER, time TEXT);
    CREATE TABLE setting (key TEXT PRIMARY KEY, value TEXT);
    CREATE INDEX idx_hb ON heartbeat(monitor_id);"
  i=1
  while [ "$i" -le "$m" ]; do
    "$SQLITE" "$p" "INSERT INTO monitor(name,active) VALUES('m$i',1);"
    i=$((i+1))
  done
  "$SQLITE" "$p" "INSERT INTO user(username) VALUES('admin');"
}

cleanup_procs() {
  pkill -f "$EP" 2>/dev/null || true
  rm -f /tmp/sync.requested /tmp/sync.result /tmp/sync.requested.tmp.* /tmp/sync.result.tmp.* 2>/dev/null || true
  rm -f "$TMP/sync.failed" "$TMP/tmpfs_guard.failed" 2>/dev/null || true
  sleep 0.2
}

start() { # start <tag> <data_dir> <persist_dir> [env...]
  tag="$1"; d="$2"; pd="$3"; shift 3
  cleanup_procs
  mkdir -p "$d" "$pd"
  ( cd "$d" && env DATA_DIR="$d" PERSIST_DIR="$pd" ALLOW_NON_TMPFS=1 \
      CHECK_INTERVAL=1 SYNC_INTERVAL_MIN=1 \
      SYNC_FAIL_MARKER="$TMP/sync.failed" \
      TMPFS_GUARD_MARKER="$TMP/tmpfs_guard.failed" \
      "$@" sh "$EP" >"$LOG/$tag.log" 2>&1 & echo $! >"$LOG/$tag.pid" )
  sleep 0.3
}

stop() { # stop <tag>
  tag="$1"
  [ -f "$LOG/$tag.pid" ] || return 0
  pid="$(cat "$LOG/$tag.pid")"
  kill -TERM "$pid" 2>/dev/null || true
  wait_for 50 "! kill -0 '$pid' 2>/dev/null" || true
  kill -KILL "$pid" 2>/dev/null || true
  rm -f "$LOG/$tag.pid"
  cleanup_procs
}

echo "== T1 First start: no persistent DB -> .ready -> Kuma creates DB -> initial sync =="
D="$TMP/t1/data"; P="$TMP/t1/persist"; mkdir -p "$D" "$P"
start t1 "$D" "$P"
check "writes .ready"          "[ -f '$D/.ready' ]"
check "does not write db-config.json"   "[ ! -e '$D/db-config.json' ]"
check "no persistent DB on first start"      "grep -q 'restore: no persist db' '$LOG/t1.log'"
check "failure marker not set at startup"    "[ ! -f '$TMP/sync.failed' ]"
fixture "$D/kuma.db" 2
# Wait for initial sync (scheduled immediately after account appears), up to 25s.
wait_for 250 "grep -q 'sync(rsync): seeded' '$LOG/t1.log' 2>/dev/null && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;' 2>/dev/null)\" = 2 ]" || true
check "initial sync persisted"        "[ -f '$P/kuma.db' ] && grep -q 'sync(rsync): seeded' '$LOG/t1.log'"
check "persistent DB is intact"            "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA quick_check;')\" = ok ]"
check "monitor count matches"            "[ -s '$P/kuma.db' ] && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
check "persistent DB mode 664"        "[ \"\$(stat -c %a '$P/kuma.db')\" = 664 ]"
check "no temp replica left behind"        "! ls '$P'/kuma.db.tmp.* >/dev/null 2>&1"
stop t1

echo "== T1b Non-tmpfs directory: one-shot fail-fast, does not write .ready =="
D="$TMP/t1b/data"; P="$TMP/t1b/persist"; mkdir -p "$D" "$P"
cleanup_procs
if env DATA_DIR="$D" PERSIST_DIR="$P" ALLOW_NON_TMPFS=0 \
    SYNC_FAIL_MARKER="$TMP/sync.failed" TMPFS_GUARD_MARKER="$TMP/tmpfs_guard.failed" \
    CHECK_INTERVAL=1 sh "$EP" >"$LOG/t1b.log" 2>&1; then
  rc=0
else
  rc=$?
fi
check "non-tmpfs exits immediately"  "[ '$rc' = 1 ] && ! grep -q 'waiting 10s' '$LOG/t1b.log'"
check "logs non-tmpfs error"      "grep -q 'not on tmpfs' '$LOG/t1b.log'"
check "does not write .ready"            "[ ! -f '$D/.ready' ]"

echo "== T2 Restart: restore from persistent DB and do not immediately write back full DB =="
D="$TMP/t2/data"; P="$TMP/t2/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 3
start t2 "$D" "$P"
sleep 2
check "restore succeeded"              "grep -q 'restore: ok' '$LOG/t2.log'"
check ".ready present after restore"         "[ -f '$D/.ready' ]"
check "restored tmpfs DB is intact"  "[ \"\$('$SQLITE' '$D/kuma.db' 'PRAGMA quick_check;')\" = ok ]"
check "does not trigger immediate sync"        "! grep -q 'sync(rsync):' '$LOG/t2.log'"
check "writes .initialized marker"   "[ -f '$D/.initialized' ]"
stop t2

echo "== T3 Zero-byte DB in tmpfs: must restore rather than skip =="
D="$TMP/t3/data"; P="$TMP/t3/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 2
: >"$D/kuma.db"
start t3 "$D" "$P"
sleep 2
check "detects unusable DB and restores"     "grep -q 'tmpfs db is unusable' '$LOG/t3.log' && grep -q 'restore: ok' '$LOG/t3.log'"
check "restored size is normal"         "[ \"\$(stat -c %s '$D/kuma.db')\" -gt 4096 ]"
stop t3

echo "== T6 Persistent directory unwritable: failure visible (failure marker) =="
D="$TMP/t6/data"; P="$TMP/t6/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 1
fixture "$D/kuma.db" 1
"$SQLITE" "$D/kuma.db" "INSERT INTO monitor(name,active) VALUES('new',1);"
touch -d '2 hours ago' "$P/kuma.db"
chmod 555 "$P"
start t6 "$D" "$P"
wait_for 120 "[ -f '$TMP/sync.failed' ]" || true
check "sync fails"              "grep -q 'sync(rsync): failed after 3 attempts' '$LOG/t6.log'"
check "failure marker is set"         "[ -f '$TMP/sync.failed' ]"
chmod 755 "$P"
rm -f "$TMP/sync.failed"
stop t6

echo "== T7 Default incremental sync to persistent DB =="
D="$TMP/t7/data"; P="$TMP/t7/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 2
fixture "$D/kuma.db" 2
"$SQLITE" "$D/kuma.db" "INSERT INTO monitor(name,active) VALUES('new',1);"
touch -d '2 hours ago' "$P/kuma.db"
start t7 "$D" "$P"
sleep 3
check "rsync sync succeeded"         "grep -q 'sync(rsync): ok' '$LOG/t7.log'"
check "persistent DB contains new monitor"      "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 3 ]"
check "persistent DB remains intact"           "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA quick_check;')\" = ok ]"
stop t7

echo "== T8 Page size mismatch: quarantine old DB and atomically rebuild replica =="
D="$TMP/t8/data"; P="$TMP/t8/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 1 8192
fixture "$D/kuma.db" 2 4096
touch -d '2 hours ago' "$P/kuma.db"
start t8 "$D" "$P"
sleep 3
check "detects page size mismatch"     "grep -q 'page size mismatch' '$LOG/t8.log'"
check "rebuilt replica page_size=4096"  "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA page_size;')\" = 4096 ]"
check "rebuilt replica data intact"     "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
check "old replica quarantined"           "ls '$P'/kuma.db.corrupt-* >/dev/null 2>&1"
check "no temp replica left behind"         "! ls '$P'/kuma.db.tmp.* >/dev/null 2>&1"
stop t8

echo "== T8b Page size mismatch with 0-user source DB: still refuse to overwrite persistent DB with users =="
D="$TMP/t8b/data"; P="$TMP/t8b/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 1 8192
fixture "$D/kuma.db" 0 4096
"$SQLITE" "$D/kuma.db" "DELETE FROM user;"
: >"$D/.initialized"
touch -d '2 hours ago' "$P/kuma.db"
start t8b "$D" "$P"
wait_for 100 "grep -q 'refuse to overwrite' '$LOG/t8b.log' 2>/dev/null" || true
check "refuses overwrite and logs reason"     "grep -q 'sync(rsync): refuse to overwrite' '$LOG/t8b.log'"
check "persistent DB page size unchanged"       "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA page_size;')\" = 8192 ]"
check "persistent DB data preserved"         "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 1 ]"
check "no quarantine copy created"         "! ls '$P'/kuma.db.corrupt-* >/dev/null 2>&1"
stop t8b

echo "== T9 SIGTERM: finalize immediately (not blocked by sleep) =="
D="$TMP/t9/data"; P="$TMP/t9/persist"; mkdir -p "$D" "$P"
fixture "$D/kuma.db" 1
start t9 "$D" "$P" CHECK_INTERVAL=30
sleep 1
pid="$(cat "$LOG/t9.pid")"
t0=$(date +%s)
kill -TERM "$pid" 2>/dev/null || true
wait_for 100 "! kill -0 '$pid' 2>/dev/null" || true
t1=$(date +%s)
check "exits within 2 seconds"             "[ $((t1-t0)) -le 2 ]"
check "performs final sync before exit"      "grep -q 'SIGTERM received' '$LOG/t9.log'"
check "final sync wrote persistent DB"        "[ -f '$P/kuma.db' ]"
stop t9

echo "== T10 Sync under concurrent writes: persistent DB must remain consistent =="
D="$TMP/t10/data"; P="$TMP/t10/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 5
fixture "$D/kuma.db" 5
"$SQLITE" "$D/kuma.db" "PRAGMA journal_mode=WAL;" >/dev/null
touch -d '2 hours ago' "$P/kuma.db"
# Start the writer first so concurrent writes really happen during the initial sync;
# otherwise a small DB syncs before the first INSERT and the case cannot test concurrency.
( while :; do
    "$SQLITE" -cmd '.timeout 5000' "$D/kuma.db" \
      "INSERT INTO heartbeat(monitor_id,status,time) VALUES(1,1,datetime('now'));" >/dev/null 2>&1 || exit 0
    sleep 0.02
  done ) &
WRITER_PID=$!
sleep 0.5
start t10 "$D" "$P"
sleep 4
kill "$WRITER_PID" 2>/dev/null || true
wait "$WRITER_PID" 2>/dev/null || true
check "rsync sync occurred during concurrent writes" "grep -q 'sync(rsync): ok' '$LOG/t10.log'"
check "persistent DB integrity check passed"        "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA integrity_check;' | head -n1)\" = ok ]"
check "persistent DB queryable (monitor count=5)"    "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 5 ]"
check "monitor row content correct"          "[ \"\$('$SQLITE' '$P/kuma.db' 'select name from monitor where id=1;')\" = m1 ]"
stop t10

echo "== T11 rsync failure does not fall back, persistent DB unchanged, failure marker set =="
D="$TMP/t11/data"; P="$TMP/t11/persist"; mkdir -p "$D" "$P" "$TMP/shim"
fixture "$P/kuma.db" 2
fixture "$D/kuma.db" 3
printf '#!/bin/sh\nexit 1\n' >"$TMP/shim/sqlite3_rsync"
chmod +x "$TMP/shim/sqlite3_rsync"
touch -d '2 hours ago' "$P/kuma.db"
start t11 "$D" "$P" PATH="$TMP/shim:$PATH"
wait_for 150 "[ -f '$TMP/sync.failed' ]" || true
check "logs rsync failure"             "grep -q 'sync(rsync): failed after 3 attempts' '$LOG/t11.log'"
check "no fallback to full-database write"           "! grep -q 'sync(backup)' '$LOG/t11.log'"
check "failure marker is set"               "[ -f '$TMP/sync.failed' ]"
check "persistent DB unchanged"               "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
check "persistent DB remains intact"                 "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA quick_check;')\" = ok ]"
rm -f "$TMP/sync.failed"
stop t11

echo "== T12 0-user database must not overwrite persistent DB with users =="
D="$TMP/t12/data"; P="$TMP/t12/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 2
fixture "$D/kuma.db" 0
"$SQLITE" "$D/kuma.db" "DELETE FROM user;"   # Template DB after reinstall/reset: schema present, no account.
: >"$D/.initialized"                          # Bootstrap marker present -> restore skips, enters sync directly.
touch -d '2 hours ago' "$P/kuma.db"
start t12 "$D" "$P"
wait_for 100 "grep -q 'refuse to overwrite' '$LOG/t12.log' 2>/dev/null" || true
check "refuses overwrite and logs reason"  "grep -q 'sync(rsync): refuse to overwrite' '$LOG/t12.log'"
check "persistent DB user preserved"  "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from user;')\" = 1 ]"
check "persistent DB monitor count unchanged"    "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
stop t12

echo "== T13 seed failure: old persistent DB unchanged, no temp files left =="
D="$TMP/t13/data"; P="$TMP/t13/persist"; mkdir -p "$D" "$P" "$TMP/shim2"
fixture "$P/kuma.db" 1 8192
fixture "$D/kuma.db" 2 4096
: >"$D/.initialized"
touch -d '2 hours ago' "$P/kuma.db"
printf '#!/bin/sh\ncase "$2" in\n  */kuma.db.tmp.*) echo "shim seed failure" >&2; exit 1 ;;\nesac\nexec %s "$@"\n' \
  "$RSYNC" >"$TMP/shim2/sqlite3_rsync"
chmod +x "$TMP/shim2/sqlite3_rsync"
start t13 "$D" "$P" PATH="$TMP/shim2:$PATH"
wait_for 100 "grep -q 'seed failed' '$LOG/t13.log' 2>/dev/null" || true
check "logs seed failure"       "grep -q 'sync(rsync): seed failed' '$LOG/t13.log'"
check "old persistent DB page size unchanged"    "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA page_size;')\" = 8192 ]"
check "old persistent DB data preserved"      "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 1 ]"
check "old DB not quarantined"          "! ls '$P'/kuma.db.corrupt-* >/dev/null 2>&1"
check "no temp replica left behind"        "! ls '$P'/kuma.db.tmp.* >/dev/null 2>&1"
check "failure marker is set"        "[ -f '$TMP/sync.failed' ]"
rm -f "$TMP/sync.failed"
stop t13

echo "== T14 Account not created on first start: do not write empty database; sync immediately after account creation =="
D="$TMP/t14/data"; P="$TMP/t14/persist"; mkdir -p "$D" "$P"
fixture "$D/kuma.db" 0
"$SQLITE" "$D/kuma.db" "DELETE FROM user;"   # Empty database created by Kuma from the template.
start t14 "$D" "$P"
sleep 2
check "does not write persistent DB before account creation"   "[ ! -f '$P/kuma.db' ] && ! grep -q 'sync(rsync):' '$LOG/t14.log'"
"$SQLITE" "$D/kuma.db" "INSERT INTO user(username) VALUES('admin');"   # Simulate creating an admin in the UI.
wait_for 150 "grep -q 'sync(rsync): seeded' '$LOG/t14.log' 2>/dev/null" || true
check "syncs immediately after account detected"   "grep -q 'admin user detected' '$LOG/t14.log' && grep -q 'sync(rsync): seeded' '$LOG/t14.log'"
check "persistent DB has account"         "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from user;')\" = 1 ]"
stop t14

echo "== T15 Do not pre-create WAL/SHM or create kuma.db on Kuma's behalf =="
D="$TMP/t15/data"; P="$TMP/t15/persist"; mkdir -p "$D" "$P"
start t15 "$D" "$P"
sleep 1
check "does not create kuma.db"       "[ ! -e '$D/kuma.db' ]"
check "does not create kuma.db-wal"   "[ ! -e '$D/kuma.db-wal' ]"
check "does not create kuma.db-shm"   "[ ! -e '$D/kuma.db-shm' ]"
check "still writes .ready"        "[ -f '$D/.ready' ]"
stop t15

echo "== T16 Kuma startup wrapper: waits for .ready before starting; SIGTERM while waiting exits immediately =="
W="$TMP/t16"; mkdir -p "$W/data"
WRAP="$REPO/kuma-wrapper/kuma-entrypoint.sh"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >"${FAKE_DUMB_INIT_OUT:-/tmp/fake-dumb-init.args}"\n' \
  >"$W/fake-dumb-init"
chmod +x "$W/fake-dumb-init"
KUMA_READY_FILE="$W/data/.ready" KUMA_READY_LOG_INTERVAL=1 \
  KUMA_DUMB_INIT="$W/fake-dumb-init" FAKE_DUMB_INIT_OUT="$W/args" \
  sh "$WRAP" node server/server.js >"$LOG/t16.log" 2>&1 &
wpid=$!
sleep 2.2
check "does not start main process before ready" "grep -q 'waiting for $W/data/.ready' '$LOG/t16.log' && [ ! -f '$W/args' ]"
check "logs periodically while waiting" "grep -q 'still waiting for' '$LOG/t16.log'"
: >"$W/data/.ready"
wait_for 30 "[ -f '$W/args' ]" || true
wait "$wpid" 2>/dev/null || true
check "starts original CMD after ready"   "[ \"\$(cat '$W/args' 2>/dev/null)\" = '-- node server/server.js' ]"
check "logs ready message"        "grep -q 'ready: $W/data/.ready' '$LOG/t16.log'"

rm -f "$W/data/.ready" "$W/args"
KUMA_READY_FILE="$W/data/.ready" KUMA_DUMB_INIT="$W/fake-dumb-init" \
  FAKE_DUMB_INIT_OUT="$W/args2" sh "$WRAP" node server/server.js >"$LOG/t16b.log" 2>&1 &
wpid=$!
sleep 0.5
t0=$(date +%s)
kill -TERM "$wpid" 2>/dev/null || true
wait_for 30 "! kill -0 '$wpid' 2>/dev/null" || true
t1=$(date +%s)
check "SIGTERM while waiting exits within 3 seconds" "[ $((t1-t0)) -le 3 ] && ! kill -0 $wpid 2>/dev/null"
check "exiting while waiting does not start main process"     "[ ! -f '$W/args2' ] && grep -q 'signal received' '$LOG/t16b.log'"

echo "== T17 Persistent DB corrupt: quarantine + persistent block marker, do not write .ready; recover after handling =="
D="$TMP/t17/data"; P="$TMP/t17/persist"; mkdir -p "$D" "$P"
printf 'this is not a sqlite database\n' >"$P/kuma.db"
start t17 "$D" "$P"
sleep 1
check "logs validation failure"           "grep -q 'persist db failed validation' '$LOG/t17.log'"
check "corrupt DB quarantined"           "ls '$P'/kuma.db.corrupt-* >/dev/null 2>&1"
check "writes block marker"           "[ -f '$P/.restore-failed' ]"
check "does not write .ready"            "[ ! -f '$D/.ready' ]"
check "no sync occurred"             "! grep -q 'sync(rsync):' '$LOG/t17.log'"
stop t17

D="$TMP/t17b/data"; mkdir -p "$D"
start t17b "$D" "$P"
sleep 1
check "still blocked while marker exists"     "grep -q '.restore-failed exists' '$LOG/t17b.log' && [ ! -f '$D/.ready' ]"
stop t17b

rm -f "$P/.restore-failed"
D="$TMP/t17c/data"; mkdir -p "$D"
start t17c "$D" "$P"
sleep 1
check "recovers as first boot after marker removed" "grep -q 'no persist db' '$LOG/t17c.log' && [ -f '$D/.ready' ]"
stop t17c

echo "== T19 Contended tmpfs (no .initialized): fail closed, do not write .ready; manual sync reports blocked =="
D="$TMP/t19/data"; P="$TMP/t19/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 3
fixture "$D/kuma.db" 0
"$SQLITE" "$D/kuma.db" "DELETE FROM user;"   # Fresh template DB without the admin account.
start t19 "$D" "$P"
wait_for 30 "[ -f '$D/.ready' ] || grep -q 'ERROR contended' '$LOG/t19.log' 2>/dev/null" || true
check "reports contended"                "grep -q 'restore: ERROR contended' '$LOG/t19.log'"
check "logs reset instructions"          "grep -q 'docker compose -f docker-compose.init.yml down.*docker volume rm.*docker compose -f docker-compose.init.yml up -d' '$LOG/t19.log'"
check "does not write .ready"            "[ ! -f '$D/.ready' ]"
check "no sync occurred"                 "! grep -q 'sync(rsync):' '$LOG/t19.log'"
check "persistent DB untouched"          "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 3 ]"
if sh "$EP" --sync-now >"$LOG/t19-client.log" 2>&1; then rc=0; else rc=$?; fi
check "manual sync exits nonzero (blocked)" "[ '$rc' -ne 0 ]"
check "manual sync reports blocked"      "grep -q '^sync: blocked$' '$LOG/t19-client.log'"
stop t19

echo "== T20 Manual sync --sync-now bypasses cooldown and updates persistent DB =="
D="$TMP/t20/data"; P="$TMP/t20/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 2
fixture "$D/kuma.db" 2
"$SQLITE" "$D/kuma.db" "INSERT INTO monitor(name,active) VALUES('new',1);"
: >"$D/.initialized"
start t20 "$D" "$P"
wait_for 30 "[ -f '$D/.ready' ]" || true
if sh "$EP" --sync-now >"$LOG/t20-client.log" 2>&1; then rc=0; else rc=$?; fi
check "manual sync exits 0"              "[ '$rc' = 0 ]"
check "manual sync prints sync: ok"      "grep -q '^sync: ok$' '$LOG/t20-client.log'"
check "persistent DB updated to 3 monitors" "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 3 ]"
check "persistent DB remains intact"     "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA quick_check;')\" = ok ]"
stop t20

echo "== T21 Manual sync with no database: returns skipped and nonzero =="
D="$TMP/t21/data"; P="$TMP/t21/persist"; mkdir -p "$D" "$P"
start t21 "$D" "$P"
wait_for 30 "[ -f '$D/.ready' ]" || true
if sh "$EP" --sync-now >"$LOG/t21-client.log" 2>&1; then rc=0; else rc=$?; fi
check "manual sync exits nonzero (skipped)" "[ '$rc' -ne 0 ]"
check "manual sync prints sync: skipped"  "grep -q '^sync: skipped$' '$LOG/t21-client.log'"
check "no persistent DB created"          "[ ! -f '$P/kuma.db' ]"
stop t21

echo
echo "================ Results ================"
echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[ "$FAIL" -eq 0 ] || printf "Failed:%b\n" "$FAILED"
[ "$FAIL" -eq 0 ]
