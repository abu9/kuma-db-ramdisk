# kuma-db-ramdisk

[简体中文](README.CN.md)

Run Uptime Kuma with `/app/data` on a Docker-managed tmpfs volume so SQLite keeps `kuma.db`, `kuma.db-wal`, and `kuma.db-shm` in memory, while a sidecar syncs consistent copies to the host. This reduces the constant database writes that wear out SD cards and eMMC storage on small self-hosted systems.

> **Trade-off:** unsynced changes are lost on power loss, Docker daemon restart, or host reboot. With successful periodic syncs, the normal data-loss window is about one interval: 60 minutes by default (`SYNC_INTERVAL_MIN`). It can exceed one interval and has no hard upper bound when syncs keep failing or shutdown is abnormal. The sidecar also attempts a final sync on `SIGTERM`/`SIGINT` and supports manual sync.

## Core Features

- **RAM-backed database:** Both containers share the `kuma-data-ramdisk` tmpfs at `/app/data`, keeping the database, WAL, and SHM files off flash storage.
- **Consistent copies:** A sidecar copies the live database consistently to `./uptime-kuma/data/kuma.db`.
- **Fail-open startup, fail-closed sync:** Kuma starts once the tmpfs runtime environment is ready (`/app/data/.ready`). If restoring an existing persistent database fails, Kuma still starts while automatic synchronization is paused (`.sync-hold`) until the operator explicitly accepts the current tmpfs database.
- **No Kuma schema coupling:** Checks and sync treat the database as a generic SQLite file; there are no Uptime Kuma table or user-account guards.
- **Low-write design:** Periodic sync, signal-driven final sync, and manual `--sync-now` avoid unnecessary flash writes.
- **Self-contained stack:** Docker Compose wires both services, the wrapper, and the tmpfs volume; the image defines the health check, and no separate init command or Docker socket access is needed.

## Quick Start

### Prerequisites

- Docker Engine and Docker Compose v2.
- Network access for the first build.
- Uptime Kuma 2.0.0+ with SQLite (`2-slim`; verified with 2.5.13).
- Containers run as root by default, which mode `0755` assumes; rootless deployments need ownership and permission changes.
- The persistent `./uptime-kuma/data` directory must be on a local filesystem; NFS is not supported.

### Install and run

```bash
git clone https://github.com/abu9/kuma-db-ramdisk.git kuma-db-ramdisk
cd kuma-db-ramdisk
docker compose -f docker-compose.init.yml up -d
```

Open `http://<host>:3001` and create the admin account. The first build downloads and compiles `sqlite3_rsync`, which takes several minutes (longer on slow ARM) and is cached for later builds. No separate initialization command is required.

```bash
docker compose -f docker-compose.init.yml ps
docker logs -f kuma-db-ramdisk
```

The sidecar health check should pass and Kuma should be running. Do not run this stack alongside another deployment using the same fixed container and volume names on one host.

## Usage & Configuration

### Manual sync

The sidecar handles the request within 15 seconds without waiting for the normal sync interval; the command waits up to 300 seconds.

```bash
docker exec kuma-db-ramdisk /entrypoint.sh --sync-now
```

| Output | Exit code | Meaning |
| --- | --- | --- |
| `sync: ok` | `0` | Persistent database updated |
| `sync: failed` | `1` | Sync failed |
| `sync: skipped` | `1` | No usable database |
| `sync: blocked` | `1` | Sync hold is active after a failed restore |
| `sync: timeout` | `1` | No response within 300 seconds |

If restoring an existing persistent database failed at startup, the sidecar writes `/app/data/.sync-hold` and pauses all automatic writes to the persistent database. The health check reads that hold marker directly and reports degraded without removing `.ready`. `--sync-now` alone does not bypass the hold. After inspecting the situation and confirming that the current tmpfs database may replace the persistent one, clear the hold and request an immediate sync explicitly:

```bash
docker exec kuma-db-ramdisk /entrypoint.sh --accept-tmpfs-db
```

This clears the hold only if present, triggers one sync, prints the same `sync:` result, and exits `0` only for `ok`.

### Parameters

| Field | Type | Default | Description |
| --- | --- | --- | --- |
| `SYNC_INTERVAL_MIN` | integer | `60` | Periodic sync interval in minutes; with successful syncs, the normal data-loss window is about one interval |
| `UPTIME_KUMA_DB_TYPE` | string | unset | Must be `sqlite`; lets Kuma skip `/setup-database` and write `db-config.json` and its template database itself |

The following behavior is fixed: periodic sync runs at most once per `SYNC_INTERVAL_MIN`; after a skipped or failed sync, the next attempt waits for the next normal interval; and each sync makes up to 3 attempts, 1 second apart. Production configuration is limited to the two parameters above.

### Persistence and recovery

| Host path | Container path |
| --- | --- |
| `./uptime-kuma/data/kuma.db` | `/persist` in `kuma-db-ramdisk` only |
| `./uptime-kuma/data/upload/` | `/app/data/upload/` in `uptime-kuma` |
| `./uptime-kuma/data/screenshots/` | `/app/data/screenshots/` in `uptime-kuma` |
| `./uptime-kuma/data/docker-tls/` | `/app/data/docker-tls/` in `uptime-kuma` |

Only the sidecar mounts the persistent database; `db-config.json` stays in tmpfs. The shared tmpfs has no fixed size option: memory is allocated on demand up to the kernel/Docker default (typically half of host RAM). It uses mode `0755`.

On startup, the sidecar fails fast only when `/app/data` is not tmpfs or when a WAL/SHM path is a directory. It attempts to restore the persistent database before writing `/app/data/.ready`, but `.ready` means only that the tmpfs runtime environment is ready; it does not assert database validity or restore success. An existing tmpfs database path (including an invalid file or a symlink) is left untouched for Kuma and is never replaced automatically. Restore is attempted only when the tmpfs database path is absent:

- If no persistent database exists either, startup is a normal first boot.
- If a persistent database exists, the sidecar snapshots it with `sqlite3 .backup` to a temporary file, validates generic SQLite sanity (regular file, magic, size at least 4096 bytes, `PRAGMA quick_check`; no Uptime Kuma table checks), atomically installs it into tmpfs, and removes stale sidecars.
- If that restore fails, the persistent database is left untouched, Kuma still starts, and `/app/data/.sync-hold` is written before `.ready`.

While the hold exists, periodic sync, `SIGTERM`/`SIGINT` final sync, and `--sync-now` are blocked, and the health check is degraded without removing `.ready`. The hold survives a sidecar restart while the tmpfs volume persists; it is cleared by a successful restore or by explicit `--accept-tmpfs-db`. Reset the tmpfs volume to retry restore from the persistent database:

```bash
docker compose -f docker-compose.init.yml down
docker volume rm kuma-ramdisk_kuma-data-ramdisk
docker compose -f docker-compose.init.yml up -d
```

Stopping or crashing Kuma alone does not notify the sidecar. The runtime treats the database as generic SQLite and does not depend on Uptime Kuma tables or accounts: any valid database can be restored or synced, and a newly created database is synced once the file is technically stable.

The persistent `./uptime-kuma/data/kuma.db` is a synchronized replica, not a versioned or protected backup. Keep external backups; operator confirmation via `--accept-tmpfs-db` (or a deliberate tmpfs reset) decides which database wins after a restore failure.

The image provides a read-only health check. Kuma waits for the sidecar to become ready (`.ready`) before starting, and the wrapper exits promptly on `SIGTERM`/`SIGINT`.

## Project Structure

```text
.
├── README.md                    English documentation
├── README.CN.md                 Chinese documentation
├── AGENTS.md                    Contributor and agent guidance
├── docker-compose.init.yml      Services, tmpfs volume, and mounts
├── Dockerfile                   Alpine runtime, sqlite3/sqlite3_rsync, health check
├── entrypoint.sh                Bootstrap, restore, sync, and sync hold
├── kuma-wrapper/
│   └── kuma-entrypoint.sh       Waits for .ready, then starts Kuma
├── test/
│   ├── run-tests.sh             In-container logic test suite (run via run-docker)
│   ├── run-docker.sh            Image build and container test suite
│   └── run-wrapper-image.sh     Wrapper and fresh-install checks
└── uptime-kuma/data/            Runtime-created host persistence (git-ignored)
```

## Contributing & License

Fork the repository, create a feature branch, and keep changes consistent with the existing POSIX `sh` scripts. Run the tests before opening a pull request:

```bash
./test/run-docker.sh
./test/run-wrapper-image.sh
```

Tests run inside the Docker image via `run-docker.sh`, with no Python dependency; the wrapper check uses the local Kuma image as documented. Describe the behavior change, test results, and any trade-offs in the PR.

Released under the [MIT License](LICENSE).
