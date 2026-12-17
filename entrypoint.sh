#!/bin/sh
# kuma-db-ramdisk: keep Uptime Kuma's /app/data on tmpfs and sync it back to the
# persistent database periodically and on demand (`--sync-now` / `--accept-tmpfs-db`).
# Stay POSIX sh (Alpine /bin/sh); do not introduce extra daemons.
set -eu

# ---- Paths ----
# DATA_DIR/PERSIST_DIR can be overridden for local verification; do not change in production.
DATA_DIR="${DATA_DIR:-/app/data}"
PERSIST_DIR="${PERSIST_DIR:-/persist}"
DB="$DATA_DIR/kuma.db"
WAL="$DATA_DIR/kuma.db-wal"
SHM="$DATA_DIR/kuma.db-shm"
PERSIST_DB="$PERSIST_DIR/kuma.db"

# ---- State files ----
# .ready: the tmpfs runtime environment is ready for Kuma; disappears with tmpfs.
# It is not a database-validity or restore-success signal.
READY_FILE="$DATA_DIR/.ready"
# .sync-hold: restoring an existing persistent DB failed; automatic sync must not
# overwrite that persistent DB from the current tmpfs DB until explicit acceptance
# with `--accept-tmpfs-db`. Legacy .initialized and /persist/.restore-failed are ignored.
SYNC_HOLD_FILE="$DATA_DIR/.sync-hold"
SYNC_REQUEST_FILE="/tmp/sync.requested"
SYNC_RESULT_FILE="/tmp/sync.result"
# Production marker paths are fixed; overrides are test-only isolation hooks.
SYNC_FAIL_MARKER="${SYNC_FAIL_MARKER:-/tmp/sync.failed}"

SYNC_INTERVAL_MIN="${SYNC_INTERVAL_MIN:-60}"     # Periodic sync interval (minutes)
# Test-only/internal overrides; not production settings.
CHECK_INTERVAL="${CHECK_INTERVAL:-15}"            # Main loop interval (seconds)
ALLOW_NON_TMPFS="${ALLOW_NON_TMPFS:-0}"

log() { echo "[$(date -Is)] $*"; }

run_sync_client() {
  # Simple fixed-marker protocol: concurrent clients are unsupported and may
  # share a result. Clear any stale result, atomically publish the fixed
  # request marker, then wait for the server's plain-status result file.
  req_tmp="$SYNC_REQUEST_FILE.tmp.$$"
  rm -f "$SYNC_RESULT_FILE" 2>/dev/null || true

  if ! { : >"$req_tmp"; } 2>/dev/null; then
    echo "sync: failed"
    rm -f "$req_tmp" 2>/dev/null || true
    return 1
  fi
  if ! mv -f "$req_tmp" "$SYNC_REQUEST_FILE" 2>/dev/null; then
    echo "sync: failed"
    rm -f "$req_tmp" 2>/dev/null || true
    return 1
  fi

  deadline=$(( $(date +%s) + 300 ))
  while :; do
    if [ -f "$SYNC_RESULT_FILE" ]; then
      res_status="$(head -n1 "$SYNC_RESULT_FILE" 2>/dev/null || true)"
      case "$res_status" in
        ok) echo "sync: ok"; return 0 ;;
        failed|skipped|blocked) echo "sync: $res_status"; return 1 ;;
      esac
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      rm -f "$SYNC_REQUEST_FILE" "$SYNC_RESULT_FILE" 2>/dev/null || true
      echo "sync: timeout"
      return 1
    fi
    sleep 0.2 &
    wait $! 2>/dev/null || true
  done
}

case "${1:-}" in
  --sync-now)
    if run_sync_client; then exit 0; else exit 1; fi
    ;;
  --accept-tmpfs-db)
    # Explicit operator acceptance: current tmpfs DB may replace the persistent DB.
    if [ -e "$SYNC_HOLD_FILE" ]; then
      if rm -f "$SYNC_HOLD_FILE" 2>/dev/null; then
        echo "hold: cleared"
      else
        echo "hold: failed to clear $SYNC_HOLD_FILE"
        exit 1
      fi
    fi
    if run_sync_client; then exit 0; else exit 1; fi
    ;;
esac

stat_size() {
  stat -c %s "$1" 2>/dev/null || echo 0
}

stat_mtime() {
  stat -c %Y "$1" 2>/dev/null || echo 0
}

is_int() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  return 0
}

warn() { printf '[%s] WARN: %s\n' "$(date -Is)" "$*" >&2; }

normalize_uint() {
  # normalize_uint <name> <value> <default> <min> <max>
  name="$1"; value="$2"; default="$3"; min="$4"; max="$5"
  if ! is_int "$value"; then
    [ -z "$value" ] || warn "invalid $name=$value; use $default"
    value="$default"
  fi
  if [ "$value" -lt "$min" ]; then
    warn "$name=$value < $min; clamp to $min"
    value="$min"
  fi
  if [ "$value" -gt "$max" ]; then
    warn "$name=$value > $max; clamp to $max"
    value="$max"
  fi
  printf '%s\n' "$value"
}

# Test-only override for fast local tests; production tick is 15s.
CHECK_INTERVAL="$(normalize_uint CHECK_INTERVAL "${CHECK_INTERVAL:-}" 15 1 3600)"
# Production tunable.
SYNC_INTERVAL_MIN="$(normalize_uint SYNC_INTERVAL_MIN "${SYNC_INTERVAL_MIN:-}" 60 1 525600)"
# Test-only: bypass the tmpfs check for local verification.
case "${ALLOW_NON_TMPFS:-0}" in
  1) ALLOW_NON_TMPFS=1 ;;
  0|'') ALLOW_NON_TMPFS=0 ;;
  *) warn "invalid ALLOW_NON_TMPFS=$ALLOW_NON_TMPFS (expect 0/1); use 0"; ALLOW_NON_TMPFS=0 ;;
esac

SYNC_INTERVAL_SEC=$((SYNC_INTERVAL_MIN * 60))

# Signals may arrive before bootstrap completes: initialize safe defaults for
# sync_db/state helpers first (especially important under set -u).
RESTORE_STATE="absent"
last_attempt_ts=0
db_ready=0

# sync_db return codes.
SYNC_RC_OK=0       # Sync completed.
SYNC_RC_FAILED=1   # Sync failed.
SYNC_RC_SKIPPED=2  # Skipped: database missing/incomplete.
SYNC_RC_BLOCKED=3  # Blocked by sync hold (restore failure; explicit acceptance required).

# ---------------------------------------------------------------------------
# SQLite helpers
# ---------------------------------------------------------------------------

sqlite_q() {
  # sqlite_q <db> <sql>; for simple queries and validation only.
  sqlite3 -cmd ".timeout 5000" "$1" "$2" 2>/dev/null
}

magic_ok() {
  p="$1"
  [ -f "$p" ] && [ ! -L "$p" ] && [ -s "$p" ] || return 1
  [ "$(head -c 15 "$p" 2>/dev/null || true)" = "SQLite format 3" ]
}

db_sane() {
  # Generic SQLite technical validation: regular file + magic + minimum size +
  # PRAGMA quick_check. Never inspect Kuma tables/schema here.
  p="$1"
  magic_ok "$p" || return 1
  [ "$(stat_size "$p")" -ge 4096 ] || return 1
  [ "$(sqlite_q "$p" 'PRAGMA quick_check;' | head -n1)" = "ok" ] || return 1
  return 0
}

remove_db_sidecars() {
  # Remove -journal/-wal/-shm files belonging to a database base path.
  base="$1"
  for suffix in -journal -wal -shm; do
    rm -f "$base$suffix" 2>/dev/null || true
  done
}

clear_persist_sidecars() {
  # The persistent DB is written only by this container: sidecars left behind after an
  # atomic mv still belong to the previous file. If not removed, SQLite may roll back a
  # hot journal and corrupt the new database.
  remove_db_sidecars "$PERSIST_DB"
}

# ---------------------------------------------------------------------------
# State and markers
# ---------------------------------------------------------------------------

mark_ready() {
  printf '%s\n' "$(date +%s)" >"$READY_FILE" 2>/dev/null || true
}

set_sync_hold() {
  reason="$1"
  if ! printf '%s %s\n' "$(date -Is)" "$reason" >"$SYNC_HOLD_FILE" 2>/dev/null; then
    log "sync: ERROR could not write $SYNC_HOLD_FILE"
  fi
  log "sync: HOLD set ($SYNC_HOLD_FILE): $reason"
  log "sync: automatic sync to $PERSIST_DB is paused; run /entrypoint.sh --accept-tmpfs-db to allow the current tmpfs db to replace it"
}

clear_sync_hold() {
  if [ -e "$SYNC_HOLD_FILE" ]; then
    rm -f "$SYNC_HOLD_FILE" 2>/dev/null || true
    log "sync: hold cleared ($SYNC_HOLD_FILE)"
  fi
}

note_success() {
  rm -f "$SYNC_FAIL_MARKER" 2>/dev/null || true
}

note_failure() {
  printf '%s sync failed\n' "$(date -Is)" >"$SYNC_FAIL_MARKER" 2>/dev/null || true
}

write_sync_result() {
  tmp="$SYNC_RESULT_FILE.tmp.$$"
  printf '%s\n' "$1" >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null || true; return 0; }
  mv -f "$tmp" "$SYNC_RESULT_FILE" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Bootstrap
# ---------------------------------------------------------------------------

restore_fail() {
  reason="$1"
  log "restore: ERROR $reason"
  if [ -n "${tmp_restore:-}" ]; then
    rm -f "$tmp_restore" 2>/dev/null || true
    remove_db_sidecars "$tmp_restore"
  fi
  set_sync_hold "$reason"
  RESTORE_STATE="failed"
}

restore_from_sync() {
  # Result is stored in RESTORE_STATE: absent|ok|skipped|failed.
  # The tmpfs DB path is never replaced or blocked here; Kuma may always start once
  # the runtime environment is ready. A failed restore from an existing PERSIST sets
  # .sync-hold so automatic sync cannot overwrite the existing persistent DB.
  RESTORE_STATE="absent"
  tmp_restore=""

  if [ -e "$DB" ] || [ -L "$DB" ]; then
    # Existing tmpfs path (valid, invalid, or symlink): leave it untouched for Kuma.
    log "restore: skip (tmpfs db path already exists: $DB)"
    if [ -e "$SYNC_HOLD_FILE" ]; then
      log "restore: sync HOLD remains active ($SYNC_HOLD_FILE); PERSIST will not be overwritten automatically"
    fi
    RESTORE_STATE="skipped"
    return 0
  fi

  if [ ! -e "$PERSIST_DB" ] && [ ! -L "$PERSIST_DB" ]; then
    log "restore: no persist db (first boot)"
    return 0
  fi

  if [ -d "$PERSIST_DB" ]; then
    restore_fail "persistent db path is a directory; leaving it untouched"
    return 1
  fi

  # Use .backup rather than cp: opening the source lets SQLite roll back a hot journal
  # and avoids copying a partially written file as if it were a complete database.
  start_ts="$(date +%s)"
  tmp_restore="$DB.tmp.$$"
  rm -f "$tmp_restore" 2>/dev/null || true
  remove_db_sidecars "$tmp_restore"
  if ! sqlite3 -cmd ".timeout 5000" "$PERSIST_DB" ".backup $tmp_restore" >/dev/null 2>&1; then
    restore_fail "failed to snapshot $PERSIST_DB"
    return 1
  fi
  if ! db_sane "$tmp_restore"; then
    restore_fail "snapshot failed SQLite validation (size=$(stat_size "$tmp_restore")B)"
    return 1
  fi
  if ! mv -f "$tmp_restore" "$DB" 2>/dev/null; then
    restore_fail "failed to finalize $DB"
    return 1
  fi
  tmp_restore=""
  # After replacing the database file, old WAL/SHM/journal files belong to the previous
  # database. Stale WAL/SHM may be treated as an uncommitted transaction, and a stale
  # journal may roll back as a hot journal, writing old pages into the new database.
  # WAL/SHM are recreated by SQLite as Kuma; runtime_files_check only ensures they are not directories.
  remove_db_sidecars "$DB"

  persist_uid="$(stat -c %u "$PERSIST_DB" 2>/dev/null || id -u)"
  persist_gid="$(stat -c %g "$PERSIST_DB" 2>/dev/null || id -g)"
  chown "$persist_uid:$persist_gid" "$DB" 2>/dev/null || true
  chmod 664 "$DB" 2>/dev/null || true

  clear_sync_hold
  RESTORE_STATE="ok"
  log "restore: ok ($PERSIST_DB -> $DB, $(stat_size "$DB")B in $(( $(date +%s) - start_ts ))s)"
  return 0
}

check_tmpfs() {
  mkdir -p "$DATA_DIR"
  if [ "$ALLOW_NON_TMPFS" = "1" ]; then
    log "WARN: ALLOW_NON_TMPFS=1 (tmpfs check bypassed; local testing only)"
    return 0
  fi
  fs_type="$(awk -v p="$DATA_DIR" '$2==p{print $3}' /proc/mounts | head -n1)"
  if [ "$fs_type" != "tmpfs" ] && [ "$fs_type" != "ramfs" ]; then
    log "ERROR: $DATA_DIR not on tmpfs (fs=$fs_type); refusing to start"
    exit 1
  fi
}

runtime_files_check() {
  mkdir -p "$DATA_DIR"
  # WAL/SHM are created by SQLite as Kuma itself; only ensure they are not directories.
  # Pre-creating empty files would make WAL/SHM owned by root and unwritable for rootless
  # Kuma; ownership/permissions stay entirely with SQLite/Kuma, and runtime no longer chown/chmods.
  [ -d "$WAL" ] && { log "ERROR: $WAL is a directory"; exit 1; }
  [ -d "$SHM" ] && { log "ERROR: $SHM is a directory"; exit 1; }
  return 0
}

sweep_stale_files() {
  # SIGKILL can leave database-sized temporary files behind; clean them all at startup.
  for f in "$PERSIST_DIR"/kuma.db.tmp.* "$DATA_DIR"/kuma.db.tmp.*; do
    [ -e "$f" ] || continue
    log "cleanup: removing stale $f"
    rm -f "$f" 2>/dev/null || true
  done
}

# ---------------------------------------------------------------------------
# Sync
# ---------------------------------------------------------------------------

cleanup_seed_files() {
  # A forced kill may leave -journal/-wal/-shm behind; retries reuse the same temp name,
  # so clean them together with the temp database.
  rm -f "$tmp_rep" 2>/dev/null || true
  remove_db_sidecars "$tmp_rep"
}

seed_persist_db() {
  # When the persistent DB is missing or unusable, build a complete copy from the source
  # and replace it atomically.
  # Temp files live in /persist (same directory as the persistent DB so mv is atomic), not
  # in /tmp (overlay would actually write to disk).
  tmp_rep="$PERSIST_DIR/kuma.db.tmp.$$"
  cleanup_seed_files

  if ! rsync_err="$(sqlite3_rsync "$DB" "$tmp_rep" 2>&1)"; then
    log "sync(rsync): seed failed ($rsync_err)"
    cleanup_seed_files
    return 1
  fi

  if ! db_sane "$tmp_rep"; then
    log "sync(rsync): seed failed validation (size=$(stat_size "$tmp_rep")B)"
    cleanup_seed_files
    return 1
  fi

  size_bytes="$(stat_size "$tmp_rep")"
  # Same as the legacy full-database write: mv only makes the directory entry replacement
  # atomic, so flush to disk before power loss.
  if ! sync 2>/dev/null; then
    log "sync(rsync): seed flush failed before finalize (dst=$tmp_rep)"
    cleanup_seed_files
    return 1
  fi

  # Preserve the old DB with a hardlink, then replace it atomically with a single mv,
  # avoiding the persistent DB briefly disappearing between two renames.
  quarantined=""
  if [ -e "$PERSIST_DB" ]; then
    ts="$(date +%s)"
    q="$PERSIST_DIR/kuma.db.corrupt-$ts"
    if ln -f "$PERSIST_DB" "$q" 2>/dev/null; then
      quarantined="$q"
      log "sync(rsync): kept previous persist db at $q"
    else
      log "sync(rsync): WARN could not preserve previous $PERSIST_DB"
    fi
  fi

  if ! mv -f "$tmp_rep" "$PERSIST_DB" 2>/dev/null; then
    log "sync(rsync): seed finalize failed (dst=$PERSIST_DB)"
    cleanup_seed_files
    if [ -n "$quarantined" ]; then
      rm -f "$quarantined" 2>/dev/null || true
    fi
    return 1
  fi
  clear_persist_sidecars

  sync_uid="$(stat -c %u "$PERSIST_DIR" 2>/dev/null || id -u)"
  sync_gid="$(stat -c %g "$PERSIST_DIR" 2>/dev/null || id -g)"
  chown "$sync_uid:$sync_gid" "$PERSIST_DB" 2>/dev/null || true
  chmod 664 "$PERSIST_DB" 2>/dev/null || true

  log "sync(rsync): seeded ${size_bytes}B to $PERSIST_DB"
  return 0
}

sync_db_rsync() {
  # Use sqlite3_rsync only; failures never fall back to full-database backup (the main loop
  # retries at the next scheduled interval and exposes the failure marker).
  if [ -d "$PERSIST_DB" ]; then
    log "sync(rsync): ERROR $PERSIST_DB is a directory; refusing to sync"
    return 1
  fi

  if [ ! -e "$PERSIST_DB" ] || [ ! -s "$PERSIST_DB" ]; then
    log "sync(rsync): persist db missing; seeding"
    seed_persist_db
    return $?
  fi

  if ! magic_ok "$PERSIST_DB"; then
    log "sync(rsync): persist db is not a valid sqlite file; reseeding"
    seed_persist_db
    return $?
  fi

  origin_page="$(sqlite_q "$DB" 'PRAGMA page_size;' || true)"
  replica_page="$(sqlite_q "$PERSIST_DB" 'PRAGMA page_size;' || true)"
  if [ -n "$origin_page" ] && [ -n "$replica_page" ] && [ "$origin_page" != "$replica_page" ]; then
    log "sync(rsync): page size mismatch (origin=$origin_page replica=$replica_page); reseeding"
    seed_persist_db
    return $?
  fi

  start_ts="$(date +%s)"
  attempt=1
  while :; do
    if rsync_err="$(sqlite3_rsync "$DB" "$PERSIST_DB" 2>&1)"; then
      break
    fi
    if [ "$attempt" -ge 3 ]; then
      # Distinguish replica corruption from lock/IO errors: quarantine and rebuild if
      # corrupt; treat other errors as ordinary failures for retry.
      if ! db_sane "$PERSIST_DB"; then
        log "sync(rsync): replica failed validation after retries ($rsync_err); reseeding"
        seed_persist_db
        return $?
      fi
      log "sync(rsync): failed after $attempt attempts ($rsync_err)"
      return 1
    fi
    # Kuma may briefly hold a lock while writing: retry a few times before failing.
    log "sync(rsync): attempt $attempt failed ($rsync_err); retrying"
    attempt=$((attempt + 1))
    sleep 1
  done

  size_bytes="$(stat_size "$PERSIST_DB")"
  log "sync(rsync): ok in $(( $(date +%s) - start_ts ))s size=${size_bytes}B"
  return 0
}

sync_db() {
  # Returns one of SYNC_RC_*:
  #   SYNC_RC_OK      0: sync written
  #   SYNC_RC_FAILED  1: sync failed
  #   SYNC_RC_SKIPPED 2: skipped (database missing/incomplete)
  #   SYNC_RC_BLOCKED 3: sync hold active (restore failure needs explicit acceptance)
  if [ -e "$SYNC_HOLD_FILE" ]; then
    log "sync: blocked by HOLD ($SYNC_HOLD_FILE); refusing to overwrite $PERSIST_DB"
    return "$SYNC_RC_BLOCKED"
  fi
  if ! magic_ok "$DB"; then
    if [ -e "$DB" ]; then
      log "sync: skip (db incomplete: size=$(stat_size "$DB")B)"
    else
      log "sync: skip (db missing)"
    fi
    return "$SYNC_RC_SKIPPED"
  fi
  mkdir -p "$PERSIST_DIR" 2>/dev/null || true

  sync_db_rsync || return "$SYNC_RC_FAILED"

  note_success
  return "$SYNC_RC_OK"
}

# ---------------------------------------------------------------------------
# Lifecycle
# ---------------------------------------------------------------------------

sleep_until_next_tick() {
  # Let traps run immediately: a foreground sleep blocks signal handling.
  sleep "$1" &
  wait $! 2>/dev/null || true
}

tick_first_db() {
  # First database creation: wait for Kuma to finish copying the template and for the
  # file to stabilize before scheduling a sync (after normal bootstrap db_ready is 1).
  if [ "$db_ready" = "0" ] && [ -f "$DB" ]; then
    age=$((now_ts - $(stat_mtime "$DB")))
    if [ "$age" -ge 10 ]; then
      db_ready=1
      log "init: $DB appeared and stabilized; scheduling first sync"
      # Make the first periodic attempt due immediately.
      last_attempt_ts=0
    fi
  fi
}

finish_manual_request() {
  m_manual="$1"
  m_status="$2"
  [ "$m_manual" = "1" ] || return 0
  write_sync_result "$m_status"
  rm -f "$SYNC_REQUEST_FILE" 2>/dev/null || true
}

tick_sync() {
  manual=0
  if [ -f "$SYNC_REQUEST_FILE" ]; then
    manual=1
  fi

  if [ -e "$SYNC_HOLD_FILE" ]; then
    # Hold suppresses periodic, manual, and SIGTERM sync without blocking Kuma or .ready.
    if [ "$manual" = "1" ]; then
      log "sync: blocked by HOLD (manual request)"
      finish_manual_request "$manual" "blocked"
    fi
    return 0
  fi

  # Simple scheduling: one in-memory last-attempt timestamp. Periodic sync is due
  # once SYNC_INTERVAL_SEC has passed since the last attempt (success, skip, or
  # failure); failures do not schedule any extra/backoff retry. Manual requests
  # bypass the schedule.
  if [ "$manual" != "1" ] && [ $((now_ts - last_attempt_ts)) -lt "$SYNC_INTERVAL_SEC" ]; then
    return 0
  fi

  # sync_db may return non-zero (skipped, blocked, or failed); capture explicitly to avoid set -e.
  if sync_db; then rc=$SYNC_RC_OK; else rc=$?; fi
  last_attempt_ts="$now_ts"
  case "$rc" in
    "$SYNC_RC_OK")
      status="ok"
      ;;
    "$SYNC_RC_SKIPPED")
      status="skipped"
      ;;
    "$SYNC_RC_BLOCKED")
      status="blocked"
      ;;
    *)
      status="failed"
      note_failure
      ;;
  esac

  finish_manual_request "$manual" "$status"
}

shutdown_handler() {
  log "SIGTERM received: final sync..."
  sync_db || true
  exit 0
}

trap shutdown_handler TERM INT

log "kuma-db-ramdisk start: DB=$DB PERSIST=$PERSIST_DB CHECK_INTERVAL=$CHECK_INTERVAL SYNC_INTERVAL_MIN=$SYNC_INTERVAL_MIN"

check_tmpfs
rm -f "$READY_FILE" 2>/dev/null || true
sweep_stale_files

restore_from_sync || true
runtime_files_check

# .ready only signals that the tmpfs runtime environment is ready; restore failures
# degrade sync via .sync-hold without blocking Kuma.
mark_ready
log "ready: $READY_FILE (restore=$RESTORE_STATE)"

now_ts="$(date +%s)"
# Initialize the in-memory periodic schedule:
# - restored DB: wait one full interval before the next periodic write-back.
# - otherwise, if PERSIST exists, measure the interval from its mtime so a recent
#   restart does not sync early; an old mtime is due immediately.
# - no PERSIST: due immediately, but skip attempts still advance last_attempt_ts,
#   and the first Kuma-created DB is made due by tick_first_db after 10s stability.
last_attempt_ts=$((now_ts - SYNC_INTERVAL_SEC))
if [ "$RESTORE_STATE" = "ok" ]; then
  last_attempt_ts="$now_ts"
elif [ -f "$PERSIST_DB" ] && [ ! -L "$PERSIST_DB" ]; then
  persist_mtime="$(stat_mtime "$PERSIST_DB")"
  is_int "$persist_mtime" || persist_mtime=0
  [ "$persist_mtime" -gt 0 ] && last_attempt_ts="$persist_mtime"
fi

db_ready=0
if [ -e "$DB" ] || [ -L "$DB" ]; then
  db_ready=1
fi

while :; do
  now_ts="$(date +%s)"

  tick_first_db
  tick_sync

  sleep_until_next_tick "$CHECK_INTERVAL"
done
