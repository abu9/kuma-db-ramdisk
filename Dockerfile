# Alpine's sqlite-tools sqlite3_rsync lacks SQLITE_ENABLE_DBPAGE_VTAB, so build it from
# official SQLite source. Keep the three SQLITE_* ARGs in sync when upgrading.
FROM alpine:3.24 AS sqlite3-rsync-build

RUN apk add --no-cache build-base curl unzip sqlite

WORKDIR /build

ARG SQLITE_VERSION=3550000
ARG SQLITE_RELEASE=3.55.0
ARG SQLITE_YEAR=2026

RUN set -eux; \
    curl -fsSLO "https://sqlite.org/${SQLITE_YEAR}/sqlite-amalgamation-${SQLITE_VERSION}.zip"; \
    unzip -q "sqlite-amalgamation-${SQLITE_VERSION}.zip"; \
    curl -fsSL -o sqlite3_rsync.c \
         "https://sqlite.org/src/raw/tool/sqlite3_rsync.c?ci=version-${SQLITE_RELEASE}"

RUN set -eux; \
    cd "sqlite-amalgamation-${SQLITE_VERSION}"; \
    gcc -O2 -DSQLITE_ENABLE_DBPAGE_VTAB -I. \
        -o /build/sqlite3_rsync \
        ../sqlite3_rsync.c sqlite3.c \
        -lpthread -ldl -lm; \
    /build/sqlite3_rsync --version; \
    rm -rf /tmp/smoke; \
    mkdir /tmp/smoke; \
    cd /tmp/smoke; \
    sqlite3 origin.db 'CREATE TABLE t(x); INSERT INTO t VALUES(1);'; \
    sqlite3 replica.db 'CREATE TABLE t(x);'; \
    /build/sqlite3_rsync origin.db replica.db; \
    test "$(sqlite3 replica.db 'SELECT count(*) FROM t;')" = 1; \
    test "$(sqlite3 replica.db 'PRAGMA quick_check;')" = ok; \
    mkfifo wal.pipe; \
    sqlite3 wal-origin.db < wal.pipe > wal.out 2>&1 & \
    wal_pid=$!; \
    exec 3>wal.pipe; \
    printf '%s\n' \
        'PRAGMA journal_mode=WAL;' \
        'CREATE TABLE t(x);' \
        'INSERT INTO t VALUES(1),(2),(3);' \
        "SELECT 'smoke-ready', count(*) FROM t;" >&3; \
    i=0; \
    until grep -q smoke-ready wal.out; do \
        i=$((i + 1)); \
        test "$i" -le 100; \
        sleep 0.1; \
    done; \
    test "$(sqlite3 wal-origin.db 'PRAGMA journal_mode;')" = wal; \
    test -s wal-origin.db-wal; \
    /build/sqlite3_rsync wal-origin.db wal-new.db; \
    test "$(sqlite3 wal-new.db 'SELECT count(*) FROM t;')" = 3; \
    test "$(sqlite3 wal-new.db 'PRAGMA quick_check;')" = ok; \
    sqlite3 wal-replica.db 'CREATE TABLE t(x);'; \
    /build/sqlite3_rsync wal-origin.db wal-replica.db; \
    test "$(sqlite3 wal-replica.db 'SELECT count(*) FROM t;')" = 3; \
    test "$(sqlite3 wal-replica.db 'PRAGMA quick_check;')" = ok; \
    exec 3>&-; \
    wait "$wal_pid"; \
    sqlite3 wal-origin.db '.backup restore.db'; \
    test "$(sqlite3 restore.db 'SELECT count(*) FROM t;')" = 3; \
    test "$(sqlite3 restore.db 'PRAGMA quick_check;')" = ok


FROM alpine:3.24

RUN apk add --no-cache sqlite

COPY --from=sqlite3-rsync-build \
    /build/sqlite3_rsync /usr/bin/sqlite3_rsync

RUN sqlite3 --version \
    && sqlite3_rsync --version

COPY --chmod=0755 entrypoint.sh /entrypoint.sh

# Read-only: checks .ready, the sync hold, and the sync failure marker; never
# kuma.db/tmpfs/WAL/SHM/sqlite3.
HEALTHCHECK --interval=30s --timeout=10s --start-period=120s --retries=5 \
    CMD test -f /app/data/.ready \
        && ! test -f /app/data/.sync-hold \
        && ! test -f /tmp/sync.failed

ENTRYPOINT ["/entrypoint.sh"]
