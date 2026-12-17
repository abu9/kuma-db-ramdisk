# kuma-db-ramdisk - Agent Guide

Concise, executable guidance for coding agents. For rationale, configuration,
operations, and troubleshooting, see [`README.md`](README.md). The Chinese user
documentation is [`README.CN.md`](README.CN.md).

## Goal and constraints

- Keep Uptime Kuma `/app/data` on a Docker-managed tmpfs volume to minimize
  eMMC/SD writes; SQLite `kuma.db`, `kuma.db-wal`, and `kuma.db-shm` live in
  memory.
- Commit changes to host `./uptime-kuma/data/kuma.db` via periodic sync,
  `SIGTERM`/`SIGINT` final sync, and the `--accept-tmpfs-db` trigger, which also
  clears `.sync-hold` if present and triggers an immediate asynchronous sync.
  There is no Docker socket event watcher; Kuma stop/crash alone does not
  trigger a sync.
- Unsynced changes may be lost on power loss or restart. With successful syncs,
  the normal data-loss window is about `SYNC_INTERVAL_MIN` (60 minutes by
  default); failures or abnormal shutdown have no hard upper bound.
- Fail open for Kuma startup, fail closed for destructive synchronization:
  `.ready` means only that the tmpfs runtime is ready. A failed restore of an
  existing PERSIST still lets Kuma start but sets `/app/data/.sync-hold`, so
  automatic sync cannot overwrite PERSIST until explicit acceptance.
- Sidecar validation and sync handle generic SQLite only, independent of
  Uptime Kuma schema or accounts. PERSIST is a replica, not a versioned or
  protected backup; recommend external backups.
- Prefer fewer writes: avoid short sync intervals, redundant logging, and
  frequent fsyncs. WAL size is not a write-volume metric.

## File map

- `docker-compose.init.yml`: self-contained runtime and Kuma wiring; source of
  truth for mounts and tmpfs options. Compose does not override the image
  healthcheck. The runtime env contains only `SYNC_INTERVAL_MIN`; Kuma env
  includes `UPTIME_KUMA_DB_TYPE=sqlite`; no `docker.sock` or monitor label.
- `Dockerfile`: minimal Alpine 3.24 runtime with `sqlite3`, compiled
  `sqlite3_rsync` from official SQLite source (`SQLITE_ENABLE_DBPAGE_VTAB`), and
  the image healthcheck; no runtime `curl`; build smoke tests cover rsync and
  `.backup`.
- `entrypoint.sh`: single-file POSIX sh runtime: bootstrap/restore, sync hold,
  periodic/signal/triggered sync, `--accept-tmpfs-db` asynchronous trigger,
  failure marker. Production paths are fixed at `/app/data` and `/persist`.
- `kuma-wrapper/kuma-entrypoint.sh`: waits for `.ready` with no timeout, logs
  every 30s, exits on signals while waiting, then executes
  `/usr/bin/dumb-init -- "$@"`.
- `test/run-tests.sh`: in-container logic tests; no Python dependency; patches a
  temporary copy of `entrypoint.sh` for isolated paths and a fast loop interval.
- `test/run-docker.sh`: builds the image and runs `run-tests.sh` as non-root.
- `test/run-wrapper-image.sh`: uses local `2-slim` or `KUMA_IMAGE` to verify the
  wrapper and a fresh empty tmpfs with `UPTIME_KUMA_DB_TYPE=sqlite`.
- `uptime-kuma/data/`: runtime-created host persistence (git-ignored).
- `README.md`, `README.CN.md`: English and Chinese user documentation.

## Common commands

```bash
docker compose -f docker-compose.init.yml up -d
docker compose -f docker-compose.init.yml up -d --force-recreate kuma-db-ramdisk
docker exec kuma-db-ramdisk /entrypoint.sh --accept-tmpfs-db
docker logs -f kuma-db-ramdisk
docker logs uptime-kuma | grep kuma-entrypoint
./test/run-docker.sh
./test/run-wrapper-image.sh
```

## Startup and restore

Do not reorder this sequence; only fatal environment failures omit `.ready`:

```
check_tmpfs -> rm .ready -> sweep stale temp files
  -> restore_from_sync -> runtime_files_check -> mark_ready
```

- Only a non-tmpfs `/app/data` or a WAL/SHM directory is fatal. PERSIST errors,
  restore failure, DB validity/content, sync hold, and sync failure never
  withhold `.ready`.
- Restore is attempted only when the tmpfs DB path is absent (`-e` or `-L`). An
  existing tmpfs path, including an invalid file or symlink, is left untouched
  for Kuma and never replaced or blocks startup.
- If tmpfs and PERSIST are both absent, first boot is normal. If PERSIST exists,
  snapshot it with `sqlite3 .backup` to a tmpfs temp file, validate with generic
  `db_sane`, atomically install it, remove stale DB sidecars, and clear any
  stale hold.
- If restore fails while PERSIST exists, leave PERSIST untouched, set
  `/app/data/.sync-hold` before `.ready`, and let Kuma start.
- After `.ready`, Kuma creates a missing DB from its image template. Sync waits
  for technical file stability (first DB mtime age >= 10s).

## Locked invariants

- Shared volume `kuma-data-ramdisk` is tmpfs for both containers at `/app/data`
  with mode `0755` and no fixed size option (memory is allocated on demand up to
  the kernel/Docker default). Never use `1777`: with host
  `fs.protected_regular=2`, an empty `1777` tmpfs plus
  `UPTIME_KUMA_DB_TYPE=sqlite` can fail template copy with `SQLITE_READONLY`.
  `0755` assumes root containers; rootless deployments need ownership changes.
- `.ready` is the only Kuma startup gate and means only that the tmpfs runtime
  is ready. Only `check_tmpfs` and `runtime_files_check` failures omit it.
- The image `Dockerfile` `HEALTHCHECK` defines the health check and Compose does
  not override it. It is read-only and checks `/app/data/.ready` plus absence of
  `/app/data/.sync-hold` and `/tmp/sync.failed`. Never check `kuma.db` (deadlock:
  Kuma waits for healthy runtime, runtime waits for Kuma to create the DB),
  tmpfs/WAL/SHM, or `sqlite3`.
- Runtime never writes `db-config.json`. Kuma writes `db-config.json` and its
  template DB itself. WAL/SHM are never pre-created, chowned, or chmodded;
  bootstrap only ensures they are not directories.
- Restore uses `sqlite3 .backup` only when the tmpfs DB path is absent. Never
  replace or move an existing tmpfs path. `db_sane` performs generic SQLite
  validation (regular file, magic, size >= 4096, `PRAGMA quick_check`) for
  restore temp snapshots, seed/rebuild temp output, and post-retry PERSIST
  diagnosis. Do not add a full `quick_check` before every successful incremental
  `sqlite3_rsync`.
- Sync uses only `sqlite3_rsync`. Each sync makes up to 3 attempts, 1 second
  apart. Scheduling uses one in-memory last-attempt
  timestamp and `SYNC_INTERVAL_MIN`: periodic sync runs at most once per
  interval; skipped or failed attempts wait for the next normal interval.
  A consumed trigger marker forces an immediate sync bypassing the interval and
  updates the timestamp. A restored DB waits one interval before periodic
  write-back; a first Kuma-created DB becomes due after the 10s stability check.
  Restart derives the schedule from PERSIST mtime when present. Only an actual
  sync failure writes `/tmp/sync.failed`; success clears it; skipped or blocked
  attempts do not set it.
- Seeding or rebuilding writes `/persist/kuma.db.tmp.$$` (never `/tmp`), rejects
  a directory at PERSIST, validates the temp file with `db_sane`, flushes it
  with `sync`, hard-links an existing DB to `kuma.db.corrupt-<ts>`, atomically
  moves the new DB into place, clears stale sidecars, and sets mode `664`.
  Page-size mismatch triggers a reseed. If a failed sync leaves PERSIST failing
  `db_sane`, reseed; otherwise treat it as a normal failure. The source is not
  fully validated before incremental sync (only `magic_ok`).
- `/app/data/.sync-hold` in tmpfs means a restore of existing PERSIST failed;
  automatic sync must not overwrite PERSIST. It blocks periodic, triggered, and
  `SIGTERM`/`SIGINT` sync. It survives sidecar container restart while tmpfs
  persists and is cleared by successful restore or explicit
  `--accept-tmpfs-db`.
- `--accept-tmpfs-db` clears the hold if present (printing `hold: cleared`,
  failing nonzero if removal fails), atomically creates `/tmp/sync.requested`,
  and exits 0 immediately without waiting for or reporting sync status. The
  server loop clears stale request markers while a hold exists; otherwise it
  consumes the marker and forces an immediate sync within 15s.
- Compose uses directory mount `./kuma-wrapper:/opt/kuma:ro`, entrypoint
  `/bin/sh /opt/kuma/kuma-entrypoint.sh`, and `depends_on` `service_started` +
  `restart: true`.

## Forbidden regressions

- Do not reintroduce runtime writes to `db-config.json`, `DB_UID`/`DB_GID`,
  runtime chown/chmod of WAL/SHM, tool-existence wait loops, or runtime `curl`.
- Do not change tmpfs mode to `1777` or add a fixed tmpfs size cap.
- Do not add another sync engine or whole-database fallback.
- Do not remove the `.ready` gate, override the image healthcheck in Compose, or
  make health check depend on `kuma.db`. Do not make `.ready` depend on database
  content, validity, restore success, or PERSIST state.
- Do not pre-create WAL/SHM or switch restore from `.backup` to `cp`.
- Do not replace or move an existing tmpfs DB path, or validate and quarantine
  PERSIST during restore.
- Do not query Uptime Kuma schema or accounts, or block Kuma startup based on
  database content.
- Do not let periodic, triggered, or signal sync bypass `.sync-hold`; only
  `--accept-tmpfs-db` clears the hold. Do not reintroduce `--sync-now` or a
  synchronous sync status/result protocol.
- Do not add a full `quick_check` before every successful incremental
  `sqlite3_rsync`.
- Do not move seed temp files out of `/persist` or restore `docker.sock` mounts,
  monitor labels, or Docker event watches.

## Change rules and verification

- Keep `entrypoint.sh` and the wrapper POSIX sh (Alpine `/bin/sh`).
- Keep the image minimal (Alpine + `sqlite3`/`sqlite3_rsync`; no extra daemons or
  runtime `curl`).
- Keep code, configuration, tests, and comments in standard written English;
  keep `README.CN.md` updated with `README.md` and this file.
- Preserve low-write defaults; justify any added persistent writes.
- Keep production config to `SYNC_INTERVAL_MIN` plus Kuma's
  `UPTIME_KUMA_DB_TYPE=sqlite`.
- SQLite upgrades: update `SQLITE_VERSION`, `SQLITE_RELEASE`, and `SQLITE_YEAR`,
  then run `./test/run-docker.sh`.
- Uptime Kuma upgrades: recheck `/usr/bin/dumb-init`, default `CMD`,
  `UPTIME_KUMA_DB_TYPE` support, and wrapper behavior; run
  `./test/run-wrapper-image.sh`.
- Update `README.md`, `README.CN.md`, and this file when build/run commands,
  sync trigger behavior, or container wiring change.

```sh
sh -n entrypoint.sh kuma-wrapper/kuma-entrypoint.sh test/*.sh
./test/run-docker.sh
./test/run-wrapper-image.sh
```

Runtime checks:

```sh
docker exec kuma-db-ramdisk sh -c 'test -f /app/data/.ready && ! test -d /app/data/kuma.db-wal && ! test -d /app/data/kuma.db-shm'
sqlite3 ./uptime-kuma/data/kuma.db 'PRAGMA quick_check;'
docker compose -f docker-compose.init.yml ps
docker exec kuma-db-ramdisk sh -c 'test ! -e /app/data/.sync-hold && test ! -e /tmp/sync.failed'
```
