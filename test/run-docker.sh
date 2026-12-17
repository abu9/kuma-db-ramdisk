#!/bin/sh
# Run the logic test suite inside the final Docker image as non-root, using the image's
# Alpine sqlite3 / sqlite3_rsync toolchain.
#
#   ./test/run-docker.sh
#
# Builds the image and runs test/run-tests.sh in a container. Requires docker; the first run
# builds the image (sqlite3_rsync is compiled from source and may take a few minutes).
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
BASE_IMAGE="${KUMA_BASE_IMAGE:-kuma-db-ramdisk:latest}"
TEST_IMAGE="${KUMA_TEST_IMAGE:-kuma-db-ramdisk:test}"
UID_GID="${KUMA_TEST_UID_GID:-1000:1000}"

command -v docker >/dev/null 2>&1 || { echo "Missing docker" >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "Cannot connect to the docker daemon (permission issue?)" >&2; exit 1; }

docker build -t "$BASE_IMAGE" "$REPO"

# Alpine busybox lacks GNU touch -d relative-time parsing and similar behavior, so tests
# need coreutils.
TMP="$(mktemp -d "${TMPDIR:-/tmp}/kuma-docker-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT INT TERM
cat >"$TMP/Dockerfile" <<EOF
FROM $BASE_IMAGE
RUN apk add --no-cache coreutils
EOF
docker build -t "$TEST_IMAGE" "$TMP"

# Run as non-root: T6 relies on chmod actually preventing directory writes (root bypasses mode bits).
docker run --rm \
  --user "$UID_GID" \
  --entrypoint sh \
  --tmpfs /tmp:rw,exec,mode=1777,size=512m \
  -v "$REPO":/repo:ro \
  -w /repo \
  "$TEST_IMAGE" -c './test/run-tests.sh'
