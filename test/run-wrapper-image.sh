#!/bin/sh
# Verify the startup wrapper with the real local Uptime Kuma image (do not pull the image).
#
#   ./test/run-wrapper-image.sh
#
# Requires an existing louislam/uptime-kuma:2-slim (or another 2.x image via KUMA_IMAGE).
# Verifies: while waiting for .ready the main process is not started and stop is prompt; after
# ready the original CMD starts and listens on 3001; an empty data directory with
# UPTIME_KUMA_DB_TYPE=sqlite skips the database-type setup page and creates db-config.json/kuma.db.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
IMAGE="${KUMA_IMAGE:-louislam/uptime-kuma:2-slim}"
CNAME="kuma-wrapper-test-$$"
VOL="kuma-wrapper-test-$$"
FAIL=0

command -v docker >/dev/null 2>&1 || { echo "Missing docker" >&2; exit 1; }
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "Local image $IMAGE is missing; pull it in a networked environment with docker pull $IMAGE or set KUMA_IMAGE" >&2
  exit 1
}

cleanup() {
  docker rm -f "$CNAME" >/dev/null 2>&1 || true
  docker volume rm "$VOL" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

ok()   { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*"; FAIL=$((FAIL + 1)); }
check() { if eval "$2"; then ok "$1"; else fail "$1"; fi; }

run_kuma() {
  docker run -d --name "$CNAME" \
    --entrypoint /bin/sh \
    -e UPTIME_KUMA_DB_TYPE=sqlite \
    -v "$VOL:/app/data" \
    -v "$REPO/kuma-wrapper:/opt/kuma:ro" \
    "$IMAGE" /opt/kuma/kuma-entrypoint.sh node server/server.js >/dev/null
  sleep 1
}

# Use mode=0755 like docker-compose.init.yml (avoids SQLITE_READONLY with fs.protected_regular=2).
docker volume create --driver local \
  --opt type=tmpfs --opt device=tmpfs --opt o=size=64m,mode=0755 "$VOL" >/dev/null

# 1) Stop while waiting: must exit promptly and not start the main process.
run_kuma
check "logs waiting message before ready"     "docker logs '$CNAME' 2>&1 | grep -q 'waiting for /app/data/.ready'"
check "no node process before ready"   "! docker exec '$CNAME' sh -c 'for p in /proc/[0-9]*; do cat \"\$p/comm\" 2>/dev/null; done' | grep -Eq '^(node|uptime-kuma)\$'"
t0=$(date +%s)
docker stop "$CNAME" >/dev/null
t1=$(date +%s)
check "stop while waiting completes within 5 seconds"     "[ $((t1 - t0)) -le 5 ]"
docker rm -f "$CNAME" >/dev/null
docker volume rm "$VOL" >/dev/null

# 2) Empty data directory starts after ready: skips database-type setup page, PID 1 is
# dumb-init, and the service listens on 3001.
docker volume create --driver local \
  --opt type=tmpfs --opt device=tmpfs --opt o=size=64m,mode=0755 "$VOL" >/dev/null
run_kuma
docker exec "$CNAME" sh -c ': > /app/data/.ready'
i=0
while [ "$i" -lt 40 ]; do
  if docker exec "$CNAME" curl -fsS --max-time 2 \
      http://127.0.0.1:3001/setup-database-info 2>/dev/null \
      | grep -q '"needSetup":false'; then
    break
  fi
  sleep 1; i=$((i + 1))
done
check "listens on 3001 after ready"          "docker exec '$CNAME' curl -fsS -o /dev/null --max-time 2 http://127.0.0.1:3001/"
check "skips database-type setup page"      "docker exec '$CNAME' curl -fsS --max-time 2 http://127.0.0.1:3001/setup-database-info 2>/dev/null | grep -q '\"needSetup\":false'"
check "root path redirects to dashboard"  "docker exec '$CNAME' curl -sS -D - -o /dev/null --max-time 2 http://127.0.0.1:3001/ 2>/dev/null | grep -qi '^Location: /dashboard'"
check "creates db-config.json"       "docker exec '$CNAME' test -s /app/data/db-config.json && docker exec '$CNAME' grep -q sqlite /app/data/db-config.json"
check "creates kuma.db"              "docker exec '$CNAME' test -s /app/data/kuma.db"
check "no SQLITE_READONLY"        "! docker logs '$CNAME' 2>&1 | grep -q SQLITE_READONLY"
check "PID 1 is dumb-init"       "[ \"\$(docker exec '$CNAME' cat /proc/1/comm)\" = dumb-init ]"
check "main process is uptime-kuma"     "docker exec '$CNAME' sh -c 'for p in /proc/[0-9]*; do cat \"\$p/comm\" 2>/dev/null; done' | grep -q '^uptime-kuma\$'"
t0=$(date +%s)
docker stop "$CNAME" >/dev/null
t1=$(date +%s)
check "stop after running completes within 5 seconds"     "[ $((t1 - t0)) -le 5 ]"

echo
if [ "$FAIL" -eq 0 ]; then
  echo "Wrapper image verification passed ($IMAGE)"
else
  echo "Wrapper image verification failed: $FAIL item(s)"
  exit 1
fi
