#!/bin/sh
# kuma-db-ramdisk: keep Uptime Kuma's /app/data on tmpfs and sync it back to the
# persistent database periodically and on demand (`--sync-now`).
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
# .ready: bootstrap completed for this start (healthcheck gate); disappears with tmpfs.
READY_FILE="$DATA_DIR/.ready"
# .initialized: this tmpfs volume was bootstrapped successfully before; used to detect
# the case where Kuma started before this container.
INIT_MARKER="$DATA_DIR/.initialized"
SYNC_STATE_FILE="$PERSIST_DIR/.kuma-sync-state"
# Left behind after a corrupt persistent DB is quarantined; when present, refuse to
# start (do not write .ready) until handled manually.
RESTORE_BLOCK_MARKER="$PERSIST_DIR/.restore-failed"
SYNC_REQUEST_FILE="/tmp/sync.requested"
SYNC_RESULT_FILE="/tmp/sync.result"
# Production marker paths are fixed; overrides are test-only isolation hooks.
SYNC_FAIL_MARKER="${SYNC_FAIL_MARKER:-/tmp/sync.failed}"
TMPFS_GUARD_MARKER="${TMPFS_GUARD_MARKER:-/tmp/tmpfs_guard.failed}"

SYNC_INTERVAL_MIN="${SYNC_INTERVAL_MIN:-60}"     # Periodic sync interval (minutes)
# Fixed behavior constants (not environment-configurable).
SYNC_COOLDOWN_SEC=300
# Test-only/internal overrides; not production settings.
CHECK_INTERVAL="${CHECK_INTERVAL:-15}"            # Main loop interval (seconds)
ALLOW_NON_TMPFS="${ALLOW_NON_TMPFS:-0}"

log() { echo "[$(date -Is)] $*"; }

read_request_id() {
  [ -f "$1" ] || return 0
  sed -n 's/^id=//p' "$1" 2>/dev/null | head -n1
}

cleanup_sync_request() {
  if [ -n "${SYNC_CLIENT_ID:-}" ] && [ -f "$SYNC_REQUEST_FILE" ]; then
    cur_id="$(read_request_id "$SYNC_REQUEST_FILE")"
    if [ "$cur_id" = "$SYNC_CLIENT_ID" ]; then
      rm -f "$SYNC_REQUEST_FILE" 2>/dev/null || true
    fi
  fi
  rm -f "$SYNC_REQUEST_FILE.tmp.$$" 2>/dev/null || true
}

run_sync_client() {
  id="$(date +%s)-$$"
  SYNC_CLIENT_ID="$id"
  req_tmp="$SYNC_REQUEST_FILE.tmp.$$"
  trap 'cleanup_sync_request; exit 130' INT
  trap 'cleanup_sync_request; exit 143' TERM

  if ! { printf 'id=%s\n' "$id" >"$req_tmp"; } 2>/dev/null; then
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
      res_id="$(read_request_id "$SYNC_RESULT_FILE")"
      if [ "$res_id" = "$id" ]; then
        res_status="$(sed -n 's/^status=//p' "$SYNC_RESULT_FILE" 2>/dev/null | head -n1)"
        case "$res_status" in
          ok) echo "sync: ok"; return 0 ;;
          failed|skipped|blocked) echo "sync: $res_status"; return 1 ;;
        esac
      fi
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      cleanup_sync_request
      echo "sync: timeout"
      return 1
    fi
    sleep 0.2 &
    wait $! 2>/dev/null || true
  done
}

if [ "${1:-}" = "--sync-now" ]; then
  if run_sync_client; then exit 0; else exit 1; fi
fi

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

read_flag_env() {
  name="$1"
  default="$2"
  val="$(eval "printf '%s' \"\${$name:-}\"")"
  case "$val" in
    1) ;;
    0|'') val="$default" ;;
    *)
      log "WARN: invalid $name=$val (expect 0/1); use $default"
      val="$default"
      ;;
  esac
  eval "$name=\"$val\""
}

read_int_env() {
  name="$1"
  default="$2"
  min="${3:-}"
  max="${4:-}"

  val="$(eval "printf '%s' \"\${$name:-}\"")"
  if ! is_int "$val"; then
    if [ -n "$val" ]; then
      log "WARN: invalid $name=$val; use $default"
    fi
    val="$default"
  fi

  if [ -n "$min" ] && [ "$val" -lt "$min" ]; then
    log "WARN: $name=$val < $min; clamp to $min"
    val="$min"
  fi
  if [ -n "$max" ] && [ "$val" -gt "$max" ]; then
    log "WARN: $name=$val > $max; clamp to $max"
    val="$max"
  fi

  eval "$name=\"$val\""
}

# Test-only override for fast local tests; production tick is 15s.
read_int_env CHECK_INTERVAL 15 1 3600
# Production tunable.
read_int_env SYNC_INTERVAL_MIN 60 1 525600
# Test-only: bypass the tmpfs check for local verification.
read_flag_env ALLOW_NON_TMPFS 0

SYNC_INTERVAL_SEC=$((SYNC_INTERVAL_MIN * 60))
# Fixed tmpfs guard behavior (not environment-configurable).
TMPFS_GUARD_INTERVAL_SEC=60
TMPFS_USAGE_ALERT_PCT=85

# Signals may arrive before bootstrap completes: initialize safe defaults for
# sync_db/state helpers first (especially important under set -u).
RESTORE_STATE="absent"
boot_blocked=1
last_ok=0
last_bytes=0
failures=0
db_ready=0
awaiting_first_user=0
sync_next_ts=0
retry_after_ts=0
fail_retry=60

# sync_db return codes.
SYNC_RC_OK=0       # Sync completed.
SYNC_RC_FAILED=1   # Sync failed.
SYNC_RC_SKIPPED=2  # Skipped: database missing/incomplete or awaiting first user.
SYNC_RC_BLOCKED=3  # Boot is blocked (bootstrap failed or contended).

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

user_table_count() {
  n="$(sqlite_q "$1" "SELECT count(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';" || true)"
  is_int "$n" || n=0
  printf '%s\n' "$n"
}

user_weight() {
  # Admin account count is a more reliable signal that "this instance has been used":
  # Kuma's template and fresh empty databases have 0 users, while deleting all monitors
  # still leaves users behind.
  n="$(sqlite_q "$1" "SELECT count(*) FROM user;" || true)"
  is_int "$n" || n=0
  printf '%s\n' "$n"
}

db_has_user() {
  # Only query databases already known to be valid: sqlite3 creates an empty file for
  # missing paths, and an empty file makes Kuma skip template copying (database.js only
  # checks whether the file exists), breaking first boot.
  magic_ok "$1" || return 1
  [ "$(user_weight "$1")" -gt 0 ]
}

db_sane() {
  # Full validation: regular file + magic + minimum size + quick_check + at least one user table.
  p="$1"
  magic_ok "$p" || return 1
  [ "$(stat_size "$p")" -ge 4096 ] || return 1
  [ "$(sqlite_q "$p" 'PRAGMA quick_check;' | head -n1)" = "ok" ] || return 1
  [ "$(user_table_count "$p")" -ge 1 ] || return 1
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

state_get() {
  [ -f "$SYNC_STATE_FILE" ] || return 0
  sed -n "s/^$1=//p" "$SYNC_STATE_FILE" 2>/dev/null | head -n1
}

write_state() {
  # Failure to write the state file usually means /persist is read-only or has wrong
  # permissions; skip silently because sync logs and the failure marker surface the issue.
  dir="$(dirname "$SYNC_STATE_FILE")"
  [ -d "$dir" ] && [ -w "$dir" ] || return 0
  tmp="$SYNC_STATE_FILE.tmp.$$"
  {
    printf 'last_ok=%s\n' "$1"
    printf 'last_bytes=%s\n' "$2"
    printf 'failures=%s\n' "$3"
  } >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null || true; return 0; }
  mv -f "$tmp" "$SYNC_STATE_FILE" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
}

mark_ready() {
  printf '%s\n' "$(date +%s)" >"$READY_FILE" 2>/dev/null || true
}

note_success() {
  failures=0
  rm -f "$SYNC_FAIL_MARKER" 2>/dev/null || true
}

note_failure() {
  failures=$((failures + 1))
  write_state "$last_ok" "$last_bytes" "$failures"
  printf '%s sync failed %s times\n' "$(date -Is)" "$failures" >"$SYNC_FAIL_MARKER" 2>/dev/null || true
}

write_sync_result() {
  res_id="$1"
  res_status="$2"
  tmp="$SYNC_RESULT_FILE.tmp.$$"
  {
    printf 'id=%s\n' "$res_id"
    printf 'status=%s\n' "$res_status"
  } >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null || true; return 0; }
  mv -f "$tmp" "$SYNC_RESULT_FILE" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
}

sync_cooldown_ok() {
  now_ts="$1"
  last_ts="${last_ok:-0}"
  is_int "$last_ts" || last_ts=0
  [ $((now_ts - last_ts)) -ge "$SYNC_COOLDOWN_SEC" ]
}

# ---------------------------------------------------------------------------
# tmpfs guard
# ---------------------------------------------------------------------------

tmpfs_guard_check() {
  df_line="$(df -k "$DATA_DIR" 2>/dev/null | awk 'NR==2{print $2" "$3" "$4}' || true)"
  total_k="$(echo "$df_line" | awk '{print $1+0}')"
  used_k="$(echo "$df_line" | awk '{print $2+0}')"
  avail_k="$(echo "$df_line" | awk '{print $3+0}')"
  avail_mb=$((avail_k / 1024))
  total_mb=$((total_k / 1024))
  used_mb=$((used_k / 1024))

  guard_status="up"
  guard_msg="ok"

  if [ "$total_k" -le 0 ]; then
    guard_status="down"
    guard_msg="tmpfs_stat_failed"
  else
    used_pct=$((used_k * 100 / total_k))
    if [ "$used_pct" -ge "$TMPFS_USAGE_ALERT_PCT" ]; then
      guard_status="down"
      guard_msg="tmpfs_high,used=${used_pct}%,avail=${avail_mb}MiB,used=${used_mb}MiB,total=${total_mb}MiB"
    fi
  fi

  if [ "$guard_status" = "down" ]; then
    log "tmpfs-guard: $guard_msg"
    printf "%s %s\n" "$(date -Is)" "$guard_msg" >"$TMPFS_GUARD_MARKER" 2>/dev/null || true
  else
    rm -f "$TMPFS_GUARD_MARKER" 2>/dev/null || true
  fi
}

# ---------------------------------------------------------------------------
# Bootstrap
# ---------------------------------------------------------------------------

quarantine_persist() {
  ts="$(date +%s)"
  q="$PERSIST_DIR/kuma.db.corrupt-$ts"
  if mv "$PERSIST_DB" "$q" 2>/dev/null; then
    log "restore: moved unusable persist db to $q"
  else
    log "restore: WARN could not move $PERSIST_DB aside"
  fi
}

restore_from_sync() {
  # Result is stored in RESTORE_STATE: absent|ok|skipped|failed|contended.
  RESTORE_STATE="absent"

  if [ -e "$RESTORE_BLOCK_MARKER" ]; then
    log "restore: ERROR $RESTORE_BLOCK_MARKER exists (previous restore failed); refusing to start"
    log "restore: restore a valid backup, or remove $RESTORE_BLOCK_MARKER to accept a fresh database"
    RESTORE_STATE="failed"
    return 1
  fi

  if [ -d "$PERSIST_DB" ]; then
    log "restore: ERROR $PERSIST_DB is a directory (bad bind mount)"
    RESTORE_STATE="failed"
    return 1
  fi

  if [ ! -e "$PERSIST_DB" ]; then
    log "restore: no persist db (first boot)"
    return 0
  fi

  if ! db_sane "$PERSIST_DB"; then
    size="$(stat_size "$PERSIST_DB")"
    log "restore: ERROR persist db failed validation (size=${size}B)"
    quarantine_persist
    if printf '%s restore failed: invalid kuma.db (size=%sB); restore a valid backup, or remove this file to accept a fresh database\n' \
         "$(date -Is)" "$size" >"$RESTORE_BLOCK_MARKER" 2>/dev/null; then
      log "restore: wrote $RESTORE_BLOCK_MARKER; Kuma will not start until this is resolved"
    else
      log "restore: ERROR cannot write $RESTORE_BLOCK_MARKER; restart will fail again"
    fi
    RESTORE_STATE="failed"
    return 1
  fi

  # A usable database already exists in tmpfs: normally use it as-is.
  if db_sane "$DB"; then
    if [ -e "$INIT_MARKER" ]; then
      log "restore: WARN skip (tmpfs db already exists: $DB)"
      RESTORE_STATE="skipped"
      return 0
    fi

    pw="$(user_weight "$PERSIST_DB")"
    tw="$(user_weight "$DB")"
    if [ "$pw" -gt 0 ] && [ "$tw" -lt "$pw" ]; then
      log "restore: ERROR contended: tmpfs db looks fresh (users=$tw) but persist has $pw."
      log "restore: Kuma may have started before this container could restore; sync is disabled in this state."
      log "restore: fix: docker compose -f docker-compose.init.yml down && docker volume rm <project>_kuma-data-ramdisk && docker compose -f docker-compose.init.yml up -d"
      RESTORE_STATE="contended"
      return 1
    fi
    log "restore: WARN adopting existing tmpfs db (volume predates .initialized)"
    : >"$INIT_MARKER" 2>/dev/null || true
    RESTORE_STATE="skipped"
    return 0
  fi

  if [ -e "$DB" ]; then
    log "restore: WARN tmpfs db is unusable (size=$(stat_size "$DB")B); restoring from persist"
  fi

  # Use .backup rather than cp: opening the source lets SQLite roll back a hot journal
  # and avoids copying a partially written file as if it were a complete database.
  start_ts="$(date +%s)"
  tmp_restore="$DB.tmp.$$"
  rm -f "$tmp_restore" 2>/dev/null || true
  if ! sqlite3 -cmd ".timeout 5000" "$PERSIST_DB" ".backup $tmp_restore" >/dev/null 2>&1; then
    log "restore: failed to snapshot $PERSIST_DB"
    rm -f "$tmp_restore" 2>/dev/null || true
    RESTORE_STATE="failed"
    return 1
  fi
  if ! db_sane "$tmp_restore"; then
    log "restore: ERROR snapshot failed validation (size=$(stat_size "$tmp_restore")B)"
    rm -f "$tmp_restore" 2>/dev/null || true
    RESTORE_STATE="failed"
    return 1
  fi
  if ! mv -f "$tmp_restore" "$DB" 2>/dev/null; then
    log "restore: failed to finalize $DB"
    rm -f "$tmp_restore" 2>/dev/null || true
    RESTORE_STATE="failed"
    return 1
  fi
  # After replacing the database file, old WAL/SHM/journal files belong to the previous
  # database. Stale WAL/SHM may be treated as an uncommitted transaction, and a stale
  # journal may roll back as a hot journal, writing old pages into the new database.
  # WAL/SHM are recreated by SQLite as Kuma; runtime_files_check only ensures they are not directories.
  remove_db_sidecars "$DB"

  persist_uid="$(stat -c %u "$PERSIST_DB" 2>/dev/null || id -u)"
  persist_gid="$(stat -c %g "$PERSIST_DB" 2>/dev/null || id -g)"
  chown "$persist_uid:$persist_gid" "$DB" 2>/dev/null || true
  chmod 664 "$DB" 2>/dev/null || true

  : >"$INIT_MARKER" 2>/dev/null || true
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
  # .kuma.db.sync.* are leftovers from the legacy backup engine; keep cleaning them for upgrades.
  for f in "$PERSIST_DIR"/kuma.db.tmp.* "$DATA_DIR"/.kuma.db.sync.* "$DATA_DIR"/kuma.db.tmp.*; do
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
  # retries with backoff and exposes the failure marker).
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

  # Data safety gate: a database with 0 users must never overwrite a persistent DB with
  # users. Check the live tmpfs database; a failed query (e.g. Kuma briefly holding a lock)
  # is not treated as 0 users. Run this before page-size checks and reseeding so a page-size
  # mismatch cannot bypass the guard.
  pu="$(user_weight "$PERSIST_DB")"
  if [ "$pu" -gt 0 ]; then
    su="$(sqlite_q "$DB" 'SELECT count(*) FROM user;' || true)"
    if [ "$su" = "0" ]; then
      log "sync(rsync): refuse to overwrite $PERSIST_DB (db users=0, persist users=$pu)"
      return 1
    fi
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
  #   SYNC_RC_SKIPPED 2: skipped (no database or not ready yet)
  #   SYNC_RC_BLOCKED 3: boot is blocked
  if [ "$boot_blocked" != "0" ]; then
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
  if [ "$awaiting_first_user" = "1" ]; then
    # No account exists yet, so there is nothing in the database worth preserving; wait
    # for the main loop to detect a user and sync then.
    return "$SYNC_RC_SKIPPED"
  fi
  mkdir -p "$PERSIST_DIR" 2>/dev/null || true

  sync_db_rsync || return "$SYNC_RC_FAILED"

  last_ok="$(date +%s)"
  last_bytes="$(stat_size "$PERSIST_DB")"
  note_success
  write_state "$last_ok" "$last_bytes" "$failures"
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

tick_first_user() {
  # Wait for the admin account: read-only user table check; schedule an immediate
  # sync as soon as an account appears.
  if [ "$awaiting_first_user" = "1" ]; then
    if db_has_user "$DB"; then
      awaiting_first_user=0
      db_ready=1
      log "init: admin user detected; scheduling first sync"
      sync_next_ts="$now_ts"
    fi
  fi
}

tick_first_db() {
  # First database creation: wait for Kuma to finish copying the template and for the
  # file to stabilize before scheduling a sync (after normal bootstrap db_ready is 1).
  if [ "$db_ready" = "0" ] && [ "$awaiting_first_user" = "0" ] && [ -f "$DB" ]; then
    age=$((now_ts - $(stat_mtime "$DB")))
    if [ "$age" -ge 10 ]; then
      db_ready=1
      log "init: $DB appeared; scheduling first sync"
      sync_next_ts=$now_ts
    fi
  fi
}

tick_tmpfs_guard() {
  if [ "$now_ts" -ge "$tmpfs_guard_next_ts" ]; then
    tmpfs_guard_check || true
    tmpfs_guard_next_ts=$((now_ts + TMPFS_GUARD_INTERVAL_SEC))
  fi
}

tick_sync() {
  if [ "$boot_blocked" != "0" ]; then
    if [ -f "$SYNC_REQUEST_FILE" ]; then
      req_id="$(read_request_id "$SYNC_REQUEST_FILE")"
      if [ -n "$req_id" ]; then
        log "sync: blocked (manual request id=$req_id)"
        write_sync_result "$req_id" "blocked"
      fi
      rm -f "$SYNC_REQUEST_FILE" 2>/dev/null || true
    fi
    if [ $((now_ts - blocked_log_ts)) -ge 300 ]; then
      log "ERROR: sync disabled (boot blocked, restore=$RESTORE_STATE); see earlier log lines"
      blocked_log_ts="$now_ts"
    fi
    return 0
  fi

  manual=0
  req_id=""
  if [ -f "$SYNC_REQUEST_FILE" ]; then
    manual=1
    req_id="$(read_request_id "$SYNC_REQUEST_FILE")"
  fi

  want_sync=0
  [ "$manual" = "1" ] && want_sync=1
  if [ "$now_ts" -ge "$sync_next_ts" ]; then
    want_sync=1
  fi
  [ "$want_sync" = "1" ] || return 0

  should_sync=0
  if [ "$manual" = "1" ]; then
    # Manual requests bypass cooldown and failure backoff.
    should_sync=1
  elif [ "$now_ts" -ge "$retry_after_ts" ] && sync_cooldown_ok "$now_ts"; then
    should_sync=1
  fi
  [ "$should_sync" = "1" ] || return 0

  # sync_db may return non-zero (skipped or failed); capture explicitly to avoid set -e.
  if sync_db; then rc=$SYNC_RC_OK; else rc=$?; fi
  case "$rc" in
    "$SYNC_RC_OK")
      status="ok"
      fail_retry=60
      sync_next_ts=$((now_ts + SYNC_INTERVAL_SEC))
      ;;
    "$SYNC_RC_SKIPPED")
      # Database not present yet; wait for db_ready detection to schedule again,
      # avoiding repeated log messages every minute.
      status="skipped"
      sync_next_ts=$((now_ts + 300))
      ;;
    "$SYNC_RC_BLOCKED")
      status="blocked"
      ;;
    *)
      status="failed"
      retry_after_ts=$((now_ts + fail_retry))
      sync_next_ts=$((now_ts + fail_retry))
      fail_retry=$((fail_retry * 2))
      [ "$fail_retry" -gt 300 ] && fail_retry=300
      note_failure
      ;;
  esac

  if [ "$manual" = "1" ]; then
    if [ -n "$req_id" ]; then
      write_sync_result "$req_id" "$status"
    fi
    cur_id="$(read_request_id "$SYNC_REQUEST_FILE")"
    if [ -z "$req_id" ] || [ "$cur_id" = "$req_id" ]; then
      rm -f "$SYNC_REQUEST_FILE" 2>/dev/null || true
    fi
  fi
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

boot_blocked=0
case "$RESTORE_STATE" in
  failed)    boot_blocked=1 ;;
  contended) boot_blocked=2 ;;
esac

if [ "$boot_blocked" = "0" ]; then
  mark_ready
  log "ready: $READY_FILE (restore=$RESTORE_STATE)"
else
  log "ERROR: boot blocked ($boot_blocked, restore=$RESTORE_STATE); healthcheck will stay red"
fi

last_ok="$(state_get last_ok)"
is_int "${last_ok:-}" || last_ok=0
last_bytes="$(state_get last_bytes)"
is_int "${last_bytes:-}" || last_bytes=0
failures="$(state_get failures)"
is_int "${failures:-}" || failures=0

now_ts="$(date +%s)"
if [ "$last_ok" = "0" ] && [ -f "$PERSIST_DB" ] && [ ! -L "$PERSIST_DB" ]; then
  # Upgrade or migration: fall back to the persistent DB mtime when no state file exists yet.
  last_ok="$(stat_mtime "$PERSIST_DB")"
  is_int "$last_ok" || last_ok=0
fi

sync_next_ts="$now_ts"
retry_after_ts=0
fail_retry=60
if [ "${last_ok:-0}" -gt 0 ]; then
  seeded=$((last_ok + SYNC_INTERVAL_SEC))
  [ "$seeded" -gt "$sync_next_ts" ] && sync_next_ts="$seeded"
fi

if [ "$RESTORE_STATE" = "absent" ] && [ "$boot_blocked" = "0" ]; then
  sync_next_ts="$now_ts"
fi

db_ready=0
[ "$RESTORE_STATE" != "absent" ] && db_ready=1

# On first boot neither tmpfs nor the persistent DB has an account yet; syncing would only
# write the empty template database back, which is pointless.
# If the persistent DB already has users this branch is not taken: the pre-sync data safety
# gate refuses the overwrite and logs it instead of skipping silently.
if [ "$boot_blocked" = "0" ] && ! db_has_user "$DB" && ! db_has_user "$PERSIST_DB"; then
  awaiting_first_user=1
  db_ready=0
fi

tmpfs_guard_next_ts="$now_ts"
blocked_log_ts=0

while :; do
  now_ts="$(date +%s)"

  tick_first_user
  tick_first_db
  tick_tmpfs_guard
  tick_sync

  sleep_until_next_tick "$CHECK_INTERVAL"
done
