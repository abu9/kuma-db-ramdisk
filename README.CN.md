# kuma-db-ramdisk

[English](README.md)

将 Uptime Kuma 的 `/app/data` 放在 Docker 管理的 tmpfs 卷上，使 SQLite 的 `kuma.db`、`kuma.db-wal` 和 `kuma.db-shm` 全部保存在内存中，同时由 sidecar（同步容器）将一致的数据副本同步到宿主机。这样可以减少持续的数据库写入，降低对小型自托管设备 SD 卡和 eMMC 的磨损。

> **取舍：** 尚未同步的改动会在断电、Docker 守护进程重启或宿主机重启时丢失。正常周期同步成功时，数据丢失窗口约为一个同步周期：默认 60 分钟（`SYNC_INTERVAL_MIN`）。若同步持续失败或异常停机，窗口可能超过一个周期且没有硬上限。同步容器还会在收到 `SIGTERM`/`SIGINT` 时尝试最终同步，并支持手动同步。

## 核心特性

- **内存数据库：** 两个容器共享挂载到 `/app/data` 的 `kuma-data-ramdisk` tmpfs，数据库、WAL 和 SHM 文件均不写入闪存。
- **一致性同步：** 同步容器将运行中的数据库一致地复制到 `./uptime-kuma/data/kuma.db`。
- **启动放行、同步保守：** tmpfs 运行环境就绪（`/app/data/.ready`）后 Kuma 即可启动。若恢复已有持久化数据库失败，Kuma 仍会启动，但自动同步会暂停（`.sync-hold`），直到操作者显式接受当前 tmpfs 数据库。
- **不耦合 Kuma 表结构：** 校验与同步都将数据库视为通用 SQLite 文件，不使用 Uptime Kuma 表或用户账号作为守卫条件。
- **低写入：** 周期同步、信号触发的最终同步和手动 `--sync-now` 避免不必要的闪存写入。
- **开箱即用：** Docker Compose 已配置两个服务、启动包装器和 tmpfs 卷；健康检查由镜像定义；无需单独的初始化命令，也不需要访问 Docker socket。

## 快速开始

### 前提条件

- Docker Engine 与 Docker Compose v2。
- 首次构建需要网络访问。
- Uptime Kuma 2.0.0+ 且仅使用 SQLite（`2-slim`；已验证 2.5.13）。
- 默认以 root 容器运行，tmpfs 权限为 `0755`；rootless 部署需调整属主与权限。
- 持久化目录 `./uptime-kuma/data` 必须位于本地文件系统；不支持 NFS。

### 安装并运行

```bash
git clone https://github.com/abu9/kuma-db-ramdisk.git kuma-db-ramdisk
cd kuma-db-ramdisk
docker compose -f docker-compose.init.yml up -d
```

打开 `http://<host>:3001` 并创建管理员账号。首次构建会下载并编译 `sqlite3_rsync`，通常需要数分钟（慢速 ARM 设备更久），后续构建会使用缓存。无需单独执行初始化命令。

```bash
docker compose -f docker-compose.init.yml ps
docker logs -f kuma-db-ramdisk
```

同步容器的健康检查应通过，Kuma 应处于运行状态。请勿在同一主机上同时运行使用相同固定容器名和卷名的其他部署。

## 使用与配置

### 手动同步

执行 `--sync-now` 会在 15 秒内触发同步，不受常规同步间隔的影响；命令最多等待 300 秒。

```bash
docker exec kuma-db-ramdisk /entrypoint.sh --sync-now
```

| 输出 | 退出码 | 含义 |
| --- | --- | --- |
| `sync: ok` | `0` | 持久化数据库已更新 |
| `sync: failed` | `1` | 同步失败 |
| `sync: skipped` | `1` | 无可用数据库 |
| `sync: blocked` | `1` | 恢复失败后处于同步暂停（hold）状态 |
| `sync: timeout` | `1` | 300 秒内无响应 |

若启动时恢复已有持久化数据库失败，同步容器会写入 `/app/data/.sync-hold`，暂停所有对持久化数据库的自动写入。健康检查直接读取该标记并报告降级，但不会移除 `.ready`。单独执行 `--sync-now` 不会绕过该暂停。确认当前 tmpfs 数据库可以替换持久化数据库后，可显式清除暂停并立即触发一次同步：

```bash
docker exec kuma-db-ramdisk /entrypoint.sh --accept-tmpfs-db
```

该命令仅在暂停标记存在时将其清除，并触发一次同步；输出与手动同步相同的 `sync:` 结果，仅 `ok` 时退出码为 `0`。

### 参数

| 字段 | 类型 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `SYNC_INTERVAL_MIN` | integer | `60` | 周期同步间隔（分钟）；正常同步成功时，数据丢失窗口约为一个周期 |
| `UPTIME_KUMA_DB_TYPE` | string | 未设置 | 必须为 `sqlite`；使 Kuma 跳过 `/setup-database`，并自行写入 `db-config.json` 和模板数据库 |

以下行为固定且不可配置：周期同步最多每个 `SYNC_INTERVAL_MIN` 执行一次；跳过或失败后等待下一个正常周期再尝试；每次同步最多尝试 3 次（间隔 1 秒）。生产配置仅限上述两个参数。

### 持久化与恢复

| 宿主机路径 | 容器内路径 |
| --- | --- |
| `./uptime-kuma/data/kuma.db` | 仅 `kuma-db-ramdisk` 的 `/persist` |
| `./uptime-kuma/data/upload/` | `uptime-kuma` 的 `/app/data/upload/` |
| `./uptime-kuma/data/screenshots/` | `uptime-kuma` 的 `/app/data/screenshots/` |
| `./uptime-kuma/data/docker-tls/` | `uptime-kuma` 的 `/app/data/docker-tls/` |

只有同步容器挂载持久化数据库；`db-config.json` 保留在 tmpfs 中。共享 tmpfs 不设固定大小上限：内存按需分配，直至内核/Docker 默认上限（通常为宿主机内存的一半）。共享卷使用模式 `0755`。

同步容器启动时仅在 `/app/data` 不是 tmpfs，或 WAL/SHM 路径是目录时立即失败。它会在写入 `/app/data/.ready` 前尝试恢复持久化数据库，但 `.ready` 只表示 tmpfs 运行环境已就绪，不代表数据库有效或恢复成功。已存在的 tmpfs 数据库路径（包括无效文件或符号链接）会原样留给 Kuma，绝不会被自动替换；仅当该路径不存在时才尝试恢复：

- 若持久化数据库也不存在，则按正常首次启动处理。
- 若持久化数据库存在，同步容器通过 `sqlite3 .backup` 将其快照到临时文件，进行通用 SQLite 校验（常规文件、魔数、大小至少 4096 字节、`PRAGMA quick_check`；不检查 Uptime Kuma 表），再原子安装到 tmpfs 并清理旧 sidecar 文件。
- 若恢复失败，持久化数据库保持原样，Kuma 仍可启动，并在 `.ready` 之前写入 `/app/data/.sync-hold`。

暂停标记存在期间，周期同步、`SIGTERM`/`SIGINT` 最终同步和 `--sync-now` 都会被阻止；健康检查会显示降级，但不会移除 `.ready`。该标记在 tmpfs 卷保留期间跨同步容器重启仍然有效；成功恢复或显式执行 `--accept-tmpfs-db` 会将其清除。重置 tmpfs 卷可重新尝试从持久化数据库恢复：

```bash
docker compose -f docker-compose.init.yml down
docker volume rm kuma-ramdisk_kuma-data-ramdisk
docker compose -f docker-compose.init.yml up -d
```

单独停止或崩溃 Kuma 不会通知同步容器。运行时把数据库视为通用 SQLite，不依赖 Uptime Kuma 表或账号：任何有效的数据库都可以恢复或同步，新创建的数据库在文件技术稳定后即可同步。

宿主机 `./uptime-kuma/data/kuma.db` 是同步副本，不是带版本或受保护的备份；请另行保留外部备份。恢复失败后，由操作者通过 `--accept-tmpfs-db`（或有意重置 tmpfs）决定采用哪一份数据库。

镜像提供只读健康检查。Kuma 会等待同步容器就绪（`.ready`）后再启动，包装器收到 `SIGTERM`/`SIGINT` 时会立即退出。

## 项目结构

```text
.
├── README.md                    英文文档
├── README.CN.md                 中文文档
├── AGENTS.md                    贡献者与代理指南
├── docker-compose.init.yml      服务、tmpfs 卷与挂载
├── Dockerfile                   Alpine 运行时、sqlite3/sqlite3_rsync、健康检查
├── entrypoint.sh                启动引导、恢复、同步与同步暂停
├── kuma-wrapper/
│   └── kuma-entrypoint.sh       等待 .ready 后启动 Kuma
├── test/
│   ├── run-tests.sh             容器内逻辑测试套件（由 run-docker 调用）
│   ├── run-docker.sh            镜像构建与容器测试套件
│   └── run-wrapper-image.sh     包装器与全新安装检查
└── uptime-kuma/data/            运行时创建的宿主机持久化目录（已被 Git 忽略）
```

## 贡献与许可证

Fork 本仓库并创建独立分支，改动需与现有 POSIX `sh` 脚本保持一致。提交 PR 前请运行测试：

```bash
./test/run-docker.sh
./test/run-wrapper-image.sh
```

测试通过 `run-docker.sh` 在 Docker 镜像内运行，不依赖 Python；包装器检查按文档使用本地 Kuma 镜像。PR 中请说明行为变化、测试结果和取舍。

本项目采用 [MIT 许可证](LICENSE)。
