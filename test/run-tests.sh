#!/bin/sh
# In-container logic verification. Invoked by ./test/run-docker.sh; not a host-local test.
#
#   ./test/run-docker.sh
#
# Requires: sqlite3 and sqlite3_rsync (mandatory), provided by the image toolchain.
# Tests run a temporary copy of entrypoint.sh with path, loop-interval, and tmpfs-check
# hooks injected; the production script keeps fixed paths and timing.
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

# Build an isolated test copy with temp paths and a fast loop interval. The tmpfs
# bypass is used only for normal tests; T1b sets ALLOW_NON_TMPFS=0 to exercise it.
sed \
  -e 's|^DATA_DIR="/app/data"|DATA_DIR="${DATA_DIR:-/app/data}"|' \
  -e 's|^PERSIST_DIR="/persist"|PERSIST_DIR="${PERSIST_DIR:-/persist}"|' \
  -e 's|^CHECK_INTERVAL=15|CHECK_INTERVAL="${CHECK_INTERVAL:-15}"|' \
  "$EP_SRC" |
  awk '
    /^check_tmpfs\(\) \{/ {
      print
      print "  if [ \"${ALLOW_NON_TMPFS:-0}\" = 1 ]; then return 0; fi"
      next
    }
    { print }
  ' >"$TMP/entrypoint.sh"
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

generic_fixture() { # valid SQLite DB with no Uptime Kuma tables
  p="$1"; v="${2:-alpha}"
  rm -f "$p"
  "$SQLITE" "$p" "PRAGMA page_size=4096;
    CREATE TABLE note (id INTEGER PRIMARY KEY, body TEXT);
    INSERT INTO note(body) VALUES('$v');"
}

bad_sqlite_file() { # valid magic and size, but fails generic PRAGMA quick_check
  p="$1"
  rm -f "$p"
  printf 'SQLite format 3\000' >"$p"
  dd if=/dev/zero bs=4096 count=1 >>"$p" 2>/dev/null
}

cleanup_procs() {
  pkill -f "$EP" 2>/dev/null || true
  rm -f /tmp/sync.requested /tmp/sync.requested.tmp.* 2>/dev/null || true
  rm -f "/tmp/sync.failed" 2>/dev/null || true
  sleep 0.2
}

start() { # start <tag> <data_dir> <persist_dir> [env...]
  tag="$1"; d="$2"; pd="$3"; shift 3
  cleanup_procs
  mkdir -p "$d" "$pd"
  ( cd "$d" && env DATA_DIR="$d" PERSIST_DIR="$pd" ALLOW_NON_TMPFS=1 \
      CHECK_INTERVAL=1 SYNC_INTERVAL_MIN=1 \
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
check "failure marker not set at startup"    "[ ! -f '/tmp/sync.failed' ]"
check "no sync hold on first boot"           "[ ! -e '$D/.sync-hold' ]"
fixture "$D/kuma.db" 2
# Wait for initial sync after the DB stabilizes, up to 25s.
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
check "does not write .initialized marker"   "[ ! -e '$D/.initialized' ]"
check "no sync hold after restore"           "[ ! -e '$D/.sync-hold' ]"
stop t2

echo "== T3 Existing invalid DB in tmpfs: .ready, left untouched, no replacement =="
D="$TMP/t3/data"; P="$TMP/t3/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 2
: >"$D/kuma.db"
start t3 "$D" "$P"
sleep 1.5
check "skips restore for existing tmpfs DB" "grep -q 'restore: skip (tmpfs db path already exists' '$LOG/t3.log' && ! grep -q 'restore: ok' '$LOG/t3.log'"
check "writes .ready for Kuma"                "[ -f '$D/.ready' ]"
check "no sync hold (restore was not attempted)" "[ ! -e '$D/.sync-hold' ]"
check "existing tmpfs DB is left untouched"  "[ -f '$D/kuma.db' ] && [ ! -L '$D/kuma.db' ] && [ \"\$(stat -c %s '$D/kuma.db')\" = 0 ]"
check "persistent DB untouched"              "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
check "recent PERSIST mtime delays periodic sync" "! grep -q 'sync: skip' '$LOG/t3.log'"
stop t3

echo "== T3b Existing tmpfs DB symlink: .ready, never replaced =="
D="$TMP/t3b/data"; P="$TMP/t3b/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 2
fixture "$D/other.db" 1
ln -s other.db "$D/kuma.db"
start t3b "$D" "$P"
sleep 1.5
check "keeps tmpfs symlink untouched"         "[ -L '$D/kuma.db' ] && [ \"\$(readlink '$D/kuma.db')\" = other.db ]"
check "writes .ready"                         "[ -f '$D/.ready' ]"
check "does not restore over symlink"         "! grep -q 'restore: ok' '$LOG/t3b.log'"
check "persistent DB untouched"               "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
stop t3b

echo "== T6 Persistent directory unwritable: degraded (failure marker) but .ready exists =="
D="$TMP/t6/data"; P="$TMP/t6/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 1
fixture "$D/kuma.db" 1
"$SQLITE" "$D/kuma.db" "INSERT INTO monitor(name,active) VALUES('new',1);"
touch -d '2 hours ago' "$P/kuma.db"
chmod 555 "$P"
start t6 "$D" "$P"
wait_for 120 "[ -f '/tmp/sync.failed' ]" || true
check "sync fails"              "grep -q 'sync(rsync): failed after 3 attempts' '$LOG/t6.log'"
check "failure marker is set"         "[ -f '/tmp/sync.failed' ]"
check "Kuma still gets .ready"        "[ -f '$D/.ready' ]"
chmod 755 "$P"
rm -f "/tmp/sync.failed"
stop t6

echo "== T6b Persistent DB path is a directory: degrade sidecar, Kuma still starts =="
D="$TMP/t6b/data"; P="$TMP/t6b/persist"; mkdir -p "$D" "$P/kuma.db"
start t6b "$D" "$P"
sleep 1.5
check "logs persist directory error"       "grep -q 'is a directory; leaving it untouched' '$LOG/t6b.log'"
check "writes .ready"                      "[ -f '$D/.ready' ]"
check "sets sync hold"                     "[ -f '$D/.sync-hold' ]"
check "hold does not use sync.failed"      "[ ! -f '/tmp/sync.failed' ]"
check "directory left untouched"           "[ -d '$P/kuma.db' ]"
: >/tmp/sync.requested
wait_for 30 "[ ! -e /tmp/sync.requested ]" || true
check "hold clears stale trigger marker"    "[ ! -e /tmp/sync.requested ] && [ -f '$D/.sync-hold' ]"
check "no sync attempted under hold"        "! grep -q 'sync(rsync):' '$LOG/t6b.log'"
check "still a directory after trigger"     "[ -d '$P/kuma.db' ]"
stop t6b

echo "== T6c Persistent DB is a directory with existing tmpfs DB: sync fails, no seed, .ready =="
D="$TMP/t6c/data"; P="$TMP/t6c/persist"; mkdir -p "$D" "$P/kuma.db"
fixture "$D/kuma.db" 1
touch -d '2 hours ago' "$P/kuma.db" 2>/dev/null || true
start t6c "$D" "$P"
wait_for 100 "grep -q 'is a directory; refusing to sync' '$LOG/t6c.log' 2>/dev/null" || true
check "logs directory sync refusal"      "grep -q 'is a directory; refusing to sync' '$LOG/t6c.log'"
check "failure marker is set"            "[ -f '/tmp/sync.failed' ]"
check "Kuma still gets .ready"           "[ -f '$D/.ready' ]"
check "directory left untouched"         "[ -d '$P/kuma.db' ] && ! ls '$P/kuma.db'/kuma.db* >/dev/null 2>&1"
stop t6c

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

echo "== T8 Page size mismatch: keep old DB and atomically rebuild replica =="
D="$TMP/t8/data"; P="$TMP/t8/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 1 8192
fixture "$D/kuma.db" 2 4096
touch -d '2 hours ago' "$P/kuma.db"
start t8 "$D" "$P"
sleep 3
check "detects page size mismatch"     "grep -q 'page size mismatch' '$LOG/t8.log'"
check "rebuilt replica page_size=4096"  "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA page_size;')\" = 4096 ]"
check "rebuilt replica data intact"     "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
check "old replica kept as corrupt copy"  "ls '$P'/kuma.db.corrupt-* >/dev/null 2>&1"
check "no temp replica left behind"         "! ls '$P'/kuma.db.tmp.* >/dev/null 2>&1"
stop t8

echo "== T8b Page size mismatch with 0-user source DB: reseeds =="
D="$TMP/t8b/data"; P="$TMP/t8b/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 1 8192
fixture "$D/kuma.db" 0 4096
"$SQLITE" "$D/kuma.db" "DELETE FROM user;"
touch -d '2 hours ago' "$P/kuma.db"
start t8b "$D" "$P"
wait_for 100 "grep -q 'page size mismatch' '$LOG/t8b.log' 2>/dev/null && [ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA page_size;' 2>/dev/null)\" = 4096 ]" || true
check "detects and reseeds on page mismatch"   "grep -q 'page size mismatch' '$LOG/t8b.log'"
check "persistent DB page size updated"        "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA page_size;')\" = 4096 ]"
check "persistent DB has 0-user source data"   "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 0 ] && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from user;')\" = 0 ]"
check "old replica kept as corrupt copy"       "ls '$P'/kuma.db.corrupt-* >/dev/null 2>&1"
check "no temp replica left behind"            "! ls '$P'/kuma.db.tmp.* >/dev/null 2>&1"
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
wait_for 150 "[ -f '/tmp/sync.failed' ]" || true
check "logs rsync failure"             "grep -q 'sync(rsync): failed after 3 attempts' '$LOG/t11.log'"
check "no fallback to full-database write"           "! grep -q 'sync(backup)' '$LOG/t11.log'"
check "failure marker is set"               "[ -f '/tmp/sync.failed' ]"
check "persistent DB unchanged"               "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
check "persistent DB remains intact"                 "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA quick_check;')\" = ok ]"
sleep 2
check "failure waits for next period (no immediate retry)" "[ \"\$(grep -c 'sync(rsync): attempt 1 failed' '$LOG/t11.log')\" = 1 ] && [ \"\$(grep -c 'failed after 3 attempts' '$LOG/t11.log')\" = 1 ]"
rm -f "/tmp/sync.failed"
stop t11

echo "== T12 0-user database may overwrite persistent DB with users =="
D="$TMP/t12/data"; P="$TMP/t12/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 2
fixture "$D/kuma.db" 0
"$SQLITE" "$D/kuma.db" "DELETE FROM user;"   # Template DB after reinstall/reset: no account.
touch -d '2 hours ago' "$P/kuma.db"
start t12 "$D" "$P"
wait_for 100 "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;' 2>/dev/null)\" = 0 ]" || true
check "sync succeeds and overwrites persist" "grep -q 'sync(rsync): ok' '$LOG/t12.log' && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 0 ]"
check "persistent DB user count becomes 0"     "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from user;')\" = 0 ]"
check "persistent DB monitor count becomes 0"  "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 0 ]"
check "no hold marker"                         "[ ! -e '$D/.sync-hold' ]"
stop t12

echo "== T12b Fewer-user database may overwrite persistent DB =="
D="$TMP/t12b/data"; P="$TMP/t12b/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 2
"$SQLITE" "$P/kuma.db" "INSERT INTO user(username) VALUES('admin2');"
fixture "$D/kuma.db" 1
touch -d '2 hours ago' "$P/kuma.db"
start t12b "$D" "$P"
wait_for 100 "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from user;' 2>/dev/null)\" = 1 ]" || true
check "fewer-user tmpfs DB synced over persist" "grep -q 'sync(rsync): ok' '$LOG/t12b.log'"
check "persistent user count reduced to 1"      "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from user;')\" = 1 ]"
check "persistent monitor count matches tmpfs"  "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 1 ]"
stop t12b

echo "== T13 seed failure: old persistent DB unchanged, no temp files left =="
D="$TMP/t13/data"; P="$TMP/t13/persist"; mkdir -p "$D" "$P" "$TMP/shim2"
fixture "$P/kuma.db" 1 8192
fixture "$D/kuma.db" 2 4096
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
check "failure marker is set"        "[ -f '/tmp/sync.failed' ]"
rm -f "/tmp/sync.failed"
stop t13

echo "== T13b Seed validation failure (generic quick_check): not published, old persist unchanged =="
D="$TMP/t13b/data"; P="$TMP/t13b/persist"; mkdir -p "$D" "$P" "$TMP/shim_badseed"
fixture "$P/kuma.db" 1 8192
fixture "$D/kuma.db" 2 4096
touch -d '2 hours ago' "$P/kuma.db"
BAD="$TMP/badseed.db"
bad_sqlite_file "$BAD"
cat >"$TMP/shim_badseed/sqlite3_rsync" <<EOF
#!/bin/sh
case "\$2" in
  */kuma.db.tmp.*)
    cp "$BAD" "\$2"
    exit 0
    ;;
esac
exec "$RSYNC" "\$@"
EOF
chmod +x "$TMP/shim_badseed/sqlite3_rsync"
start t13b "$D" "$P" PATH="$TMP/shim_badseed:$PATH"
wait_for 100 "grep -q 'seed failed validation' '$LOG/t13b.log' 2>/dev/null" || true
check "rejects seed failing SQLite validation" "grep -q 'sync(rsync): seed failed validation' '$LOG/t13b.log'"
check "bad seed not published"                "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA page_size;')\" = 8192 ] && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 1 ]"
check "no old DB copy created"                "! ls '$P'/kuma.db.corrupt-* >/dev/null 2>&1"
check "no temp replica left behind"           "! ls '$P'/kuma.db.tmp.* >/dev/null 2>&1"
check "failure marker is set"                 "[ -f '/tmp/sync.failed' ]"
rm -f "/tmp/sync.failed"
stop t13b

echo "== T14 0-user template DB on first start syncs after stability (no admin wait) =="
D="$TMP/t14/data"; P="$TMP/t14/persist"; mkdir -p "$D" "$P"
start t14 "$D" "$P"
sleep 0.5
fixture "$D/kuma.db" 0
"$SQLITE" "$D/kuma.db" "DELETE FROM user;"   # Empty database created by Kuma from the template.
wait_for 250 "grep -q 'sync(rsync): seeded' '$LOG/t14.log' 2>/dev/null && [ -f '$P/kuma.db' ]" || true
check "syncs 0-user stable DB without admin"   "grep -q 'sync(rsync): seeded' '$LOG/t14.log'"
check "no admin-user wait logic"               "! grep -q 'admin user detected' '$LOG/t14.log'"
check "persistent DB has 0 users"              "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from user;')\" = 0 ]"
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

echo "== T17 Corrupt PERSIST: no quarantine/marker, .ready, hold blocks sync/manual/SIGTERM =="
D="$TMP/t17/data"; P="$TMP/t17/persist"; mkdir -p "$D" "$P"
printf 'this is not a sqlite database\n' >"$P/kuma.db"
cp "$P/kuma.db" "$TMP/t17-orig.db"
start t17 "$D" "$P"
sleep 1
check "logs restore failure"             "grep -q 'restore: .*failed' '$LOG/t17.log'"
check "does not quarantine corrupt PERSIST" "! ls '$P'/kuma.db.corrupt-* >/dev/null 2>&1"
check "does not write .restore-failed marker" "[ ! -f '$P/.restore-failed' ]"
check "writes .ready (Kuma would start)"    "[ -f '$D/.ready' ]"
check "sets sync hold marker"               "[ -f '$D/.sync-hold' ]"
check "hold does not use sync.failed"       "[ ! -f '/tmp/sync.failed' ]"
check "persistent DB unchanged"             "cmp -s '$TMP/t17-orig.db' '$P/kuma.db'"
# Simulate Kuma creating a fresh valid database while the hold is active.
fixture "$D/kuma.db" 2
sleep 2
check "automatic sync suppressed under hold" "! grep -q 'sync(rsync):' '$LOG/t17.log'"
check "persistent DB still unchanged"        "cmp -s '$TMP/t17-orig.db' '$P/kuma.db'"
: >/tmp/sync.requested
wait_for 30 "[ ! -e /tmp/sync.requested ]" || true
check "trigger cleared while hold active"    "[ ! -e /tmp/sync.requested ] && [ -f '$D/.sync-hold' ]"
check "trigger does not clear hold or sync"  "cmp -s '$TMP/t17-orig.db' '$P/kuma.db' && ! grep -q 'sync(rsync):' '$LOG/t17.log'"
stop t17
check "SIGTERM final sync blocked"           "grep -q 'SIGTERM received' '$LOG/t17.log' && grep -q 'sync: blocked by HOLD' '$LOG/t17.log'"
check "persistent DB unchanged after SIGTERM" "cmp -s '$TMP/t17-orig.db' '$P/kuma.db'"
check "hold remains in tmpfs after stop"     "[ -f '$D/.sync-hold' ] && [ -f '$D/kuma.db' ]"

echo "== T17b Sync hold survives sidecar restart while tmpfs persists =="
start t17b "$D" "$P"
sleep 1.5
check "restart skips restore (tmpfs persists)" "grep -q 'restore: skip (tmpfs db path already exists' '$LOG/t17b.log'"
check "hold still present after restart"        "[ -f '$D/.sync-hold' ]"
check "restart keeps hold health signal"       "[ -f '$D/.sync-hold' ] && [ ! -f '/tmp/sync.failed' ]"
check ".ready still present"                    "[ -f '$D/.ready' ]"
: >/tmp/sync.requested
wait_for 30 "[ ! -e /tmp/sync.requested ]" || true
check "restart still clears triggers under hold" "[ ! -e /tmp/sync.requested ] && [ -f '$D/.sync-hold' ]"
check "persistent DB still unchanged"           "cmp -s '$TMP/t17-orig.db' '$P/kuma.db' && ! grep -q 'sync(rsync):' '$LOG/t17b.log'"
stop t17b

echo "== T17c Tmpfs reset + next restore success does not leave a stale hold =="
rm -rf "$D"; mkdir -p "$D"
fixture "$P/kuma.db" 3
start t17c "$D" "$P"
sleep 1.5
check "restore succeeds after tmpfs reset" "grep -q 'restore: ok' '$LOG/t17c.log'"
check ".ready present"                     "[ -f '$D/.ready' ]"
check "no stale .sync-hold"                "[ ! -e '$D/.sync-hold' ]"
check "no failure marker"                  "[ ! -f '/tmp/sync.failed' ]"
check "restored tmpfs DB intact"           "[ \"\$('$SQLITE' '$D/kuma.db' 'select count(*) from monitor;')\" = 3 ]"
stop t17c

echo "== T17d Restore success clears a stale pre-existing hold marker =="
D="$TMP/t17d/data"; P="$TMP/t17d/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 1
: >"$D/.sync-hold"
start t17d "$D" "$P"
sleep 1.5
check "restore succeeds and clears stale hold" "grep -q 'restore: ok' '$LOG/t17d.log' && [ ! -e '$D/.sync-hold' ]"
check "logs hold cleared"                      "grep -q 'sync: hold cleared' '$LOG/t17d.log'"
check ".ready present"                         "[ -f '$D/.ready' ]"
check "no failure marker"                      "[ ! -f '/tmp/sync.failed' ]"
stop t17d

echo "== T17e Existing /persist/.restore-failed is ignored =="
D="$TMP/t17e/data"; P="$TMP/t17e/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 2
printf 'block marker\n' >"$P/.restore-failed"
start t17e "$D" "$P"
sleep 1.5
check "restore succeeds despite marker"     "grep -q 'restore: ok' '$LOG/t17e.log'"
check ".ready present"                         "[ -f '$D/.ready' ]"
check "no sync hold"                           "[ ! -e '$D/.sync-hold' ]"
check "no failure marker"                      "[ ! -f '/tmp/sync.failed' ]"
check "restored DB intact"                     "[ \"\$('$SQLITE' '$D/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
stop t17e

echo "== T18 --accept-tmpfs-db clears hold and triggers async sync =="
D="$TMP/t18/data"; P="$TMP/t18/persist"; mkdir -p "$D" "$P"
printf 'this is not a sqlite database\n' >"$P/kuma.db"
start t18 "$D" "$P"
sleep 1
check "hold set after restore failure" "[ -f '$D/.sync-hold' ]"
fixture "$D/kuma.db" 2
if DATA_DIR="$D" sh "$EP" --accept-tmpfs-db >"$LOG/t18-client.log" 2>&1; then rc=0; else rc=$?; fi
check "--accept-tmpfs-db exits 0"          "[ '$rc' = 0 ]"
check "reports hold cleared"               "grep -q '^hold: cleared$' '$LOG/t18-client.log'"
check "does not print sync status"         "! grep -q '^sync:' '$LOG/t18-client.log'"
check "no result file created"             "[ ! -e /tmp/sync.result ]"
check "hold marker removed"                "[ ! -e '$D/.sync-hold' ]"
wait_for 100 "grep -q 'sync(rsync): ok' '$LOG/t18.log' 2>/dev/null && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;' 2>/dev/null)\" = 2 ]" || true
check "sidecar logs trigger and sync"      "grep -q 'sync: trigger accepted' '$LOG/t18.log' && grep -q 'sync(rsync): ok' '$LOG/t18.log'"
check "trigger marker consumed"            "[ ! -e /tmp/sync.requested ]"
check "health failure marker cleared"      "[ ! -f '/tmp/sync.failed' ]"
check "persistent DB replaced and intact"  "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA quick_check;')\" = ok ] && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
check "no temp replica left behind"        "! ls '$P'/kuma.db.tmp.* >/dev/null 2>&1"
stop t18

echo "== T19 Fresh tmpfs DB with PERSIST users: triggered sync allowed =="
D="$TMP/t19/data"; P="$TMP/t19/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 3
fixture "$D/kuma.db" 0
"$SQLITE" "$D/kuma.db" "DELETE FROM user;"
start t19 "$D" "$P"
wait_for 30 "[ -f '$D/.ready' ]" || true
check ".ready present"                     "[ -f '$D/.ready' ]"
check "no hold marker"                     "[ ! -e '$D/.sync-hold' ]"
check "recent PERSIST waits for interval before auto sync" "! grep -q 'sync(rsync):' '$LOG/t19.log'"
if DATA_DIR="$D" sh "$EP" --accept-tmpfs-db >"$LOG/t19-client.log" 2>&1; then rc=0; else rc=$?; fi
check "trigger command exits 0 without status" "[ '$rc' = 0 ] && ! grep -q '^sync:' '$LOG/t19-client.log' && [ ! -e /tmp/sync.result ]"
wait_for 100 "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;' 2>/dev/null)\" = 0 ] && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from user;' 2>/dev/null)\" = 0 ]" || true
check "persistent DB overwritten with tmpfs data" "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 0 ] && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from user;')\" = 0 ]"
stop t19

echo "== T20 Triggered sync via --accept-tmpfs-db bypasses periodic schedule =="
D="$TMP/t20/data"; P="$TMP/t20/persist"; mkdir -p "$D" "$P"
fixture "$P/kuma.db" 2
fixture "$D/kuma.db" 2
"$SQLITE" "$D/kuma.db" "INSERT INTO monitor(name,active) VALUES('new',1);"
start t20 "$D" "$P"
wait_for 30 "[ -f '$D/.ready' ]" || true
check "no automatic sync before trigger" "! grep -q 'sync(rsync):' '$LOG/t20.log'"
if DATA_DIR="$D" sh "$EP" --accept-tmpfs-db >"$LOG/t20-client.log" 2>&1; then rc=0; else rc=$?; fi
check "trigger command exits 0"             "[ '$rc' = 0 ]"
check "trigger command prints no status"    "! grep -q '^sync:' '$LOG/t20-client.log' && [ ! -e /tmp/sync.result ]"
wait_for 100 "grep -q 'sync(rsync): ok' '$LOG/t20.log' 2>/dev/null && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;' 2>/dev/null)\" = 3 ]" || true
check "persistent DB updated to 3 monitors" "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 3 ]"
check "persistent DB remains intact"     "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA quick_check;')\" = ok ]"
check "request marker removed after processing" "[ ! -e /tmp/sync.requested ]"
stop t20

echo "== T21 Triggered sync with no database: skipped, no failure marker =="
D="$TMP/t21/data"; P="$TMP/t21/persist"; mkdir -p "$D" "$P"
start t21 "$D" "$P"
wait_for 30 "[ -f '$D/.ready' ]" || true
if DATA_DIR="$D" sh "$EP" --accept-tmpfs-db >"$LOG/t21-client.log" 2>&1; then rc=0; else rc=$?; fi
check "trigger command still exits 0"     "[ '$rc' = 0 ]"
wait_for 50 "grep -q 'sync: trigger accepted' '$LOG/t21.log' 2>/dev/null" || true
check "logs skipped sync"                 "grep -q 'sync: skip (db missing)' '$LOG/t21.log'"
check "server consumed trigger"           "grep -q 'sync: trigger accepted' '$LOG/t21.log'"
check "skip does not set failure marker"  "[ ! -f '/tmp/sync.failed' ]"
check "request marker consumed"           "[ ! -e /tmp/sync.requested ]"
check "no persistent DB created"          "[ ! -f '$P/kuma.db' ]"
stop t21

echo "== T22 Existing .initialized marker is ignored; sync proceeds =="
D="$TMP/t22/data"; P="$TMP/t22/persist"; mkdir -p "$D" "$P"
fixture "$D/kuma.db" 2
fixture "$P/kuma.db" 1
: >"$D/.initialized"
touch -d '2 hours ago' "$P/kuma.db"
start t22 "$D" "$P"
wait_for 100 "grep -q 'sync(rsync): ok' '$LOG/t22.log' 2>/dev/null" || true
check ".ready present"                    "[ -f '$D/.ready' ]"
check "restore skipped existing tmpfs DB" "grep -q 'restore: skip (tmpfs db path already exists' '$LOG/t22.log'"
check "sync proceeds normally"            "grep -q 'sync(rsync): ok' '$LOG/t22.log' && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
stop t22

echo "== T23 Valid generic SQLite DB (no Kuma user table) restores and syncs =="
D="$TMP/t23/data"; P="$TMP/t23/persist"; mkdir -p "$D" "$P"
generic_fixture "$P/kuma.db" alpha
start t23 "$D" "$P"
sleep 1.5
check "generic DB restored"                "grep -q 'restore: ok' '$LOG/t23.log'"
check ".ready present"                     "[ -f '$D/.ready' ]"
check "no hold marker"                     "[ ! -e '$D/.sync-hold' ]"
check "generic table present in tmpfs"     "[ \"\$('$SQLITE' '$D/kuma.db' 'select body from note;')\" = alpha ]"
"$SQLITE" "$D/kuma.db" "INSERT INTO note(body) VALUES('beta');"
if DATA_DIR="$D" sh "$EP" --accept-tmpfs-db >"$LOG/t23-client.log" 2>&1; then rc=0; else rc=$?; fi
check "generic DB trigger command exits 0" "[ '$rc' = 0 ] && ! grep -q '^sync:' '$LOG/t23-client.log' && [ ! -e /tmp/sync.result ]"
wait_for 100 "grep -q 'sync(rsync): ok' '$LOG/t23.log' 2>/dev/null && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from note;' 2>/dev/null)\" = 2 ]" || true
check "persistent generic DB updated"      "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from note;')\" = 2 ]"
check "persistent DB intact"               "[ \"\$('$SQLITE' '$P/kuma.db' 'PRAGMA quick_check;')\" = ok ]"
stop t23

echo "== T24 Restore snapshot failing generic quick_check is not published =="
D="$TMP/t24/data"; P="$TMP/t24/persist"; mkdir -p "$D" "$P" "$TMP/shim_badrestore"
fixture "$P/kuma.db" 2
BAD="$TMP/badrestore.db"
bad_sqlite_file "$BAD"
cat >"$TMP/shim_badrestore/sqlite3" <<EOF
#!/bin/sh
dest=""
for arg in "\$@"; do
  case "\$arg" in
    ".backup "*) dest="\${arg#.backup }" ;;
  esac
done
if [ -n "\$dest" ]; then
  cp "$BAD" "\$dest"
  exit 0
fi
exec "$SQLITE" "\$@"
EOF
chmod +x "$TMP/shim_badrestore/sqlite3"
start t24 "$D" "$P" PATH="$TMP/shim_badrestore:$PATH"
sleep 1.5
check "rejects restore snapshot failing validation" "grep -q 'snapshot failed SQLite validation' '$LOG/t24.log'"
check "invalid snapshot not published as kuma.db"   "[ ! -e '$D/kuma.db' ]"
check "no restore temp left behind"                 "! ls '$D'/kuma.db.tmp.* >/dev/null 2>&1"
check "writes .ready"                               "[ -f '$D/.ready' ]"
check "sets sync hold"                              "[ -f '$D/.sync-hold' ]"
check "persistent DB untouched"                     "[ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
check "no sync occurred"                            "! grep -q 'sync(rsync):' '$LOG/t24.log'"
stop t24

echo "== T25 --accept-tmpfs-db returns immediately without waiting for async sync =="
D="$TMP/t25/data"; P="$TMP/t25/persist"; mkdir -p "$D" "$P" "$TMP/shim_slow"
fixture "$P/kuma.db" 1
fixture "$D/kuma.db" 2
cat >"$TMP/shim_slow/sqlite3_rsync" <<EOF
#!/bin/sh
sleep 2
exec "$RSYNC" "\$@"
EOF
chmod +x "$TMP/shim_slow/sqlite3_rsync"
start t25 "$D" "$P" PATH="$TMP/shim_slow:$PATH"
wait_for 30 "[ -f '$D/.ready' ]" || true
check "no automatic sync before trigger" "! grep -q 'sync(rsync):' '$LOG/t25.log'"
t0=$(date +%s)
if DATA_DIR="$D" sh "$EP" --accept-tmpfs-db >"$LOG/t25-client.log" 2>&1; then rc=0; else rc=$?; fi
t1=$(date +%s)
check "trigger command exits 0 immediately" "[ '$rc' = 0 ] && [ $((t1-t0)) -le 1 ]"
check "no status output or result file"     "! grep -q '^sync:' '$LOG/t25-client.log' && [ ! -e /tmp/sync.result ]"
wait_for 150 "grep -q 'sync(rsync): ok' '$LOG/t25.log' 2>/dev/null && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;' 2>/dev/null)\" = 2 ]" || true
check "async sync completes afterward"      "grep -q 'sync(rsync): ok' '$LOG/t25.log' && [ \"\$('$SQLITE' '$P/kuma.db' 'select count(*) from monitor;')\" = 2 ]"
check "trigger marker consumed, no result"  "[ ! -e /tmp/sync.requested ] && [ ! -e /tmp/sync.result ]"
stop t25

echo
echo "================ Results ================"
echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[ "$FAIL" -eq 0 ] || printf "Failed:%b\n" "$FAILED"
[ "$FAIL" -eq 0 ]
