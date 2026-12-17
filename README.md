# kuma-db-ramdisk

[简体中文](README.CN.md)

Run Uptime Kuma with `/app/data` on a Docker-managed tmpfs volume so SQLite keeps `kuma.db`, `kuma.db-wal`, and `kuma.db-shm` in memory, while a sidecar syncs consistent copies to the host. This reduces the constant database writes that wear out SD cards and eMMC storage on small self-hosted systems.

> **Trade-off:** unsynced changes are lost on power loss, Docker daemon restart, or host reboot. By default, up to 60 minutes (`SYNC_INTERVAL_MIN`) of unsynced changes can be lost. The sidecar also attempts a final sync on `SIGTERM`/`SIGINT` and supports manual sync.

## Core Features

- **RAM-backed database:** Both containers share the `kuma-data-ramdisk` tmpfs at `/app/data`, keeping the database, WAL, and SHM files off flash storage.
- **Consistent copies:** A sidecar copies the live database consistently to `./uptime-kuma/data/kuma.db`.
- **Fail-safe startup:** Kuma starts only after `/app/data/.ready` exists; corrupt databases are quarantined, and the sidecar stops startup when the state is ambiguous.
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

The sidecar handles the request within 15 seconds, one sync at a time, without waiting for the normal sync interval or failure backoff; the command waits up to 300 seconds.

```bash
docker exec kuma-db-ramdisk /entrypoint.sh --sync-now
```

| Output | Exit code | Meaning |
| --- | --- | --- |
| `sync: ok` | `0` | Persistent database updated |
| `sync: failed` | `1` | Sync failed |
| `sync: skipped` | `1` | No usable database, or waiting for the first user |
| `sync: blocked` | `1` | Bootstrap failed or state is contended |
| `sync: timeout` | `1` | No response within 300 seconds |

### Parameters

| Field | Type | Default | Description |
| --- | --- | --- | --- |
| `SYNC_INTERVAL_MIN` | integer | `60` | Periodic sync interval in minutes; also sets the default unsynced data-loss window |
| `UPTIME_KUMA_DB_TYPE` | string | unset | Must be `sqlite`; lets Kuma skip `/setup-database` and write `db-config.json` and its template database itself |

The following behavior is fixed: after a successful sync, at least 300 seconds must pass before the next sync; sync makes up to 3 attempts, 1 second apart; after a failure, retries wait 60, 120, 240, then 300 seconds; and tmpfs usage is checked every 60 seconds (threshold 85%). Production configuration is limited to the two parameters above.

### Persistence and recovery

| Host path | Container path |
| --- | --- |
| `./uptime-kuma/data/kuma.db` | `/persist` in `kuma-db-ramdisk` only |
| `./uptime-kuma/data/upload/` | `/app/data/upload/` in `uptime-kuma` |
| `./uptime-kuma/data/screenshots/` | `/app/data/screenshots/` in `uptime-kuma` |
| `./uptime-kuma/data/docker-tls/` | `/app/data/docker-tls/` in `uptime-kuma` |

Only the sidecar mounts the persistent database; `db-config.json` stays in tmpfs. The shared tmpfs has no fixed size option: memory is allocated on demand up to the kernel/Docker default (typically half of host RAM), while the tmpfs guard still alerts at 85% usage. It uses mode `0755`.

On startup, the sidecar fails fast unless `/app/data` is tmpfs, then restores the persistent database before Kuma starts. Corrupt persistent databases are quarantined as `kuma.db.corrupt-<timestamp>`, and startup is blocked. If an existing tmpfs database has fewer users than the persistent database, the sidecar stops startup and disables sync; reset with:

```bash
docker compose -f docker-compose.init.yml down
docker volume rm kuma-ramdisk_kuma-data-ramdisk
docker compose -f docker-compose.init.yml up -d
```

Stopping or crashing Kuma alone does not notify the sidecar. The empty-user guard prevents a 0-user tmpfs database from replacing a persistent database that has users; on first boot with no users, sync is deferred until an admin exists.

The image provides a read-only health check. Kuma waits for the sidecar to become ready before starting, and the wrapper exits promptly on `SIGTERM`/`SIGINT`.

## Project Structure

```text
.
├── README.md                    English documentation
├── README.CN.md                 Chinese documentation
├── AGENTS.md                    Contributor and agent guidance
├── docker-compose.init.yml      Services, tmpfs volume, and mounts
├── Dockerfile                   Alpine runtime, sqlite3/sqlite3_rsync, health check
├── entrypoint.sh                Bootstrap, restore, sync, and tmpfs guard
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
