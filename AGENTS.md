# kuma-db-ramdisk - Agent Guide

Concise, executable guidance for coding agents. For rationale, configuration,
operations, and troubleshooting, see [`README.md`](README.md). The Chinese user
documentation is [`README.CN.md`](README.CN.md).

## Goal and constraints

- Keep Uptime Kuma `/app/data` on a Docker-managed tmpfs volume to minimize
  eMMC/SD writes; SQLite `kuma.db`, `kuma.db-wal`, and `kuma.db-shm` live in
  memory.
- Commit changes to host `./uptime-kuma/data/kuma.db` via periodic sync,
  runtime `SIGTERM`/`SIGINT` final sync, and on-demand
  `docker exec kuma-db-ramdisk /entrypoint.sh --sync-now`. There is no Docker
  socket event watcher; Kuma stop/crash alone does not trigger a sync.
- Unsynced changes may be lost on power loss or restart; by default, up to
  60 minutes (`SYNC_INTERVAL_MIN`) of changes can be lost.
- Prefer fewer writes: avoid short sync intervals, redundant logging, and
  frequent fsyncs.
- WAL file size is not a write-volume metric (WAL is reused); never cite WAL
  size as write volume.

## File map

- `docker-compose.init.yml`: self-contained runtime and Kuma wiring; source of truth
  for mounts and tmpfs options. Compose does not override the image healthcheck. The
  runtime env contains only `SYNC_INTERVAL_MIN`; Kuma env includes
  `UPTIME_KUMA_DB_TYPE=sqlite`; no `docker.sock` or monitor label.
- `Dockerfile`: minimal Alpine 3.24 runtime with `sqlite3`, compiled
  `sqlite3_rsync` from official SQLite source (`SQLITE_ENABLE_DBPAGE_VTAB`), and
  the image healthcheck; no runtime `curl`; build-time smoke tests cover rsync and
  `.backup`.
- `entrypoint.sh`: single-file POSIX sh runtime: bootstrap/restore, periodic
  and SIGTERM sync, manual `--sync-now` client/server protocol, tmpfs guard,
  failure markers.
- `kuma-wrapper/kuma-entrypoint.sh`: waits for `.ready`, then executes
  `/usr/bin/dumb-init -- "$@"`; logs every 30s and exits on signals while
  waiting.
- `test/run-tests.sh`: in-container logic test suite invoked by `run-docker.sh`;
  no Python dependency; uses test-only overrides and fixed
  `/tmp/sync.requested` / `/tmp/sync.result`.
- `test/run-docker.sh`: builds the image and runs `test/run-tests.sh` as
  non-root.
- `test/run-wrapper-image.sh`: uses local `2-slim` or `KUMA_IMAGE` to verify
  wrapper and fresh empty tmpfs with `UPTIME_KUMA_DB_TYPE=sqlite`.
- `uptime-kuma/data/`: runtime-created host persistence (git-ignored).
- `README.md`, `README.CN.md`: English and Chinese user documentation.

## Common commands

```bash
docker compose -f docker-compose.init.yml up -d
docker compose -f docker-compose.init.yml up -d --force-recreate kuma-db-ramdisk
docker exec kuma-db-ramdisk /entrypoint.sh --sync-now
docker logs -f kuma-db-ramdisk
docker logs uptime-kuma | grep kuma-entrypoint
./test/run-docker.sh
./test/run-wrapper-image.sh
```

## Fixed bootstrap sequence

Any failure prevents `.ready` from being written; do not reorder:

```
check_tmpfs (one-shot fail-fast; non-tmpfs exits 1 unless ALLOW_NON_TMPFS=1 test-only)
  -> rm .ready
  -> sweep stale temp files
  -> restore_from_sync (absent|ok|skipped|failed|contended; sqlite3 .backup)
  -> runtime_files_check (WAL/SHM must not be directories)
  -> mark_ready (/app/data/.ready)
```

- Restore validates with `db_sane` (magic, size >= 4096, `quick_check`, at least
  one user table), quarantines corrupt databases as `kuma.db.corrupt-<ts>`, and
  blocks with `/persist/.restore-failed`.
- `.initialized` marks a normally bootstrapped tmpfs. If tmpfs has a sane
  database but no `.initialized` marker, and persist has more users than tmpfs,
  the runtime fails closed as `contended` (no `.ready`, no sync); otherwise
  adopt the tmpfs database and create `.initialized`.
- Kuma creates its missing database from the image template after `.ready`.

## Locked invariants

- Shared volume `kuma-data-ramdisk` is tmpfs for both containers at `/app/data`
  with mode `0755` and no fixed size option (memory allocates on demand up to
  the kernel/Docker default, typically half of host RAM; the tmpfs guard still
  alerts at 85% usage). Never use `1777` (with host `fs.protected_regular=2`,
  fresh empty 1777 tmpfs + `UPTIME_KUMA_DB_TYPE=sqlite` can fail template copy
  with `SQLITE_READONLY: attempt to write a readonly database`). `0755` assumes
  containers run as root; rootless deployments need separate ownership and
  permission changes.
- `.ready` is the only Kuma startup gate. FAILED (bootstrap/restore failures,
  corrupt DB, contended) omits or drops `.ready` and blocks Kuma from starting.
  DEGRADED (sync failure, tmpfs guard) marks runtime health as unhealthy
  without stopping Kuma or removing `.ready`.
- The image `Dockerfile` `HEALTHCHECK` defines the health check and Compose does
  not override it. It is read-only and checks only `/app/data/.ready` plus
  absence of `/tmp/sync.failed` and `/tmp/tmpfs_guard.failed`. Never check
  `kuma.db` (deadlock: Kuma waits for healthy runtime, runtime waits for Kuma to
  create DB), tmpfs/WAL/SHM, or `sqlite3`. Tools are guaranteed at build time.
- Runtime never writes `db-config.json`. Compose sets
  `UPTIME_KUMA_DB_TYPE=sqlite` on Kuma (2.0.0+; verified 2-slim 2.5.13), and
  Kuma writes `db-config.json` and template `kuma.db` itself.
- WAL/SHM are never pre-created, chowned, or chmodded; bootstrap only checks
  they are not directories.
- Restore uses `sqlite3 .backup`.
- Up to 3 attempts
  (1s apart) on lock contention, then failure backoff `60 -> 120 -> 240 -> 300`
  seconds. The first failed sync writes `/tmp/sync.failed`; success clears it.
  Successful syncs have a 300s cooldown. State file
  `/persist/.kuma-sync-state` stores only `last_ok`, `last_bytes`, `failures`
  (fallback baseline: `kuma.db` mtime). No periodic `quick_check`; `db_sane` is
  used for restore, seed validation, and post-retry replica corruption checks.
- Seeding or rebuilding writes `/persist/kuma.db.tmp.$$` (never `/tmp`),
  validates it with `db_sane`, flushes it with `sync`, hard-links the old DB to
  `kuma.db.corrupt-<ts>` when it exists, atomically moves the new DB into place,
  clears stale sidecars, and sets mode `664`.
- Empty-user guard: before handling a page-size mismatch or reseeding, refuse
  to overwrite a persistent DB that has users with a 0-user tmpfs DB (check
  `user`, not `monitor`). On first boot with no users on either side, sync is
  deferred until an admin exists; a persistent DB that already has users is
  still checked by the guard.
- If a sync fails after all retries: if `db_sane` fails on the persistent DB,
  reseed; otherwise treat it as a normal failure. The source is not fully
  validated before sync (only `magic_ok` plus the empty-user guard).
- tmpfs guard is always enabled: every 60s, alert at 85% usage, write
  `/tmp/tmpfs_guard.failed` while alerting and remove it when usage recovers.
- Manual sync `--sync-now` writes `/tmp/sync.requested` with an ID and waits up
  to 300s for `/tmp/sync.result`. The runtime handles the request within
  15 seconds, one sync at a time, without waiting for the normal sync interval
  or failure backoff, and replies `ok|failed|skipped|blocked`. The client prints
  `sync: <status>` and exits 0 only for `ok`.
- The wrapper waits for `.ready` with no timeout; while waiting it logs every
  30s and exits promptly on SIGTERM/SIGINT; then it execs
  `/usr/bin/dumb-init -- "$@"`. Compose uses directory mount
  `./kuma-wrapper:/opt/kuma:ro`, entrypoint
  `/bin/sh /opt/kuma/kuma-entrypoint.sh`, and `depends_on` `service_started` +
  `restart: true`.

## Forbidden regressions

- Do not reintroduce runtime writes to `db-config.json`.
- Do not reintroduce `DB_UID`/`DB_GID` or runtime chown/chmod of WAL/SHM.
- Do not add runtime tool-existence wait loops or `curl` in the runtime.
- Do not change tmpfs mode to `1777`.
- Do not add a backup sync engine, `SYNC_ENGINE`, or whole-database fallback.
- Do not remove the `.ready` gate, override the image healthcheck in Compose, or
  make health check depend on `kuma.db`.
- Do not pre-create WAL/SHM or switch restore from `.backup` to `cp`.
- Do not drop seed temp-file placement in `/persist`, empty-user guard, or
  contended fail-closed behavior.
- Do not restore `docker.sock` mounts, monitor labels, or Docker event watches.

## Change rules

- Keep `entrypoint.sh` and the wrapper POSIX sh (Alpine `/bin/sh`).
- Keep the image minimal (Alpine + `sqlite3`/`sqlite3_rsync`; no extra daemons
  or runtime `curl`).
- Keep project code, configuration, tests, and comments in standard written
  English; keep `README.CN.md` updated with `README.md` and this file.
- Preserve low-write defaults; justify any added persistent writes in comments
  or docs.
- Keep production configuration surface to `SYNC_INTERVAL_MIN` plus Kuma's
  `UPTIME_KUMA_DB_TYPE=sqlite`; test-only overrides stay internal.
- SQLite upgrades: update Dockerfile `SQLITE_VERSION`/`SQLITE_RELEASE`/
  `SQLITE_YEAR`, then run `./test/run-docker.sh`; build has a real rsync smoke
  test.
- Uptime Kuma upgrades: re-check `/usr/bin/dumb-init`, default `CMD`,
  `UPTIME_KUMA_DB_TYPE` support, wrapper behavior, and run
  `./test/run-wrapper-image.sh`.
- Update `README.md`, `README.CN.md`, and this file when build/run commands,
  manual sync, or container wiring change.

## Verification checklist

1. `sh -n entrypoint.sh kuma-wrapper/kuma-entrypoint.sh test/*.sh`
2. `docker exec kuma-db-ramdisk sh -c 'test -f /app/data/.ready && ! test -d /app/data/kuma.db-wal && ! test -d /app/data/kuma.db-shm'`
3. `sqlite3 ./uptime-kuma/data/kuma.db 'PRAGMA quick_check;'` returns `ok`.
4. `docker compose -f docker-compose.init.yml ps` shows both services healthy.
5. `./test/run-docker.sh` passes.
6. `./test/run-wrapper-image.sh` passes with local `2-slim` (or `KUMA_IMAGE`).
7. `docker exec kuma-db-ramdisk /entrypoint.sh --sync-now` reports `sync: ok`.
