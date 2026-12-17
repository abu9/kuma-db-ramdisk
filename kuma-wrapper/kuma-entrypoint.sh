#!/bin/sh
# Uptime Kuma startup wrapper: wait for runtime to write /app/data/.ready, then hand
# PID 1 to the image's original dumb-init and CMD (default `node server/server.js`).
#
# Gates only at container startup: daemon restart, host cold start, and `docker start`
# do not go through Compose depends_on; without this gate Kuma would create an empty
# database in the empty tmpfs first. After startup it does not participate in runtime
# management; signals and child reaping remain the responsibility of dumb-init.
set -eu

READY_FILE="${KUMA_READY_FILE:-/app/data/.ready}"
LOG_INTERVAL="${KUMA_READY_LOG_INTERVAL:-30}"
DUMB_INIT="${KUMA_DUMB_INIT:-/usr/bin/dumb-init}"

log() {
  echo "[$(date -Is)] kuma-entrypoint: $*"
}

stop_wait=0
trap 'stop_wait=1' TERM INT

if [ ! -f "$READY_FILE" ]; then
  log "waiting for $READY_FILE (kuma-db-ramdisk not ready)"
  last_log="$(date +%s)"
  while [ ! -f "$READY_FILE" ]; do
    [ "$stop_wait" = "1" ] && { log "signal received before runtime was ready; exiting"; exit 0; }
    # A foreground sleep blocks traps: background sleep + wait lets signals take effect immediately.
    sleep 1 &
    wait $! 2>/dev/null || true
    [ "$stop_wait" = "1" ] && { log "signal received before runtime was ready; exiting"; exit 0; }
    now="$(date +%s)"
    if [ $((now - last_log)) -ge "$LOG_INTERVAL" ]; then
      log "still waiting for $READY_FILE"
      last_log="$now"
    fi
  done
fi

log "ready: $READY_FILE; starting: $*"
exec "$DUMB_INIT" -- "$@"
