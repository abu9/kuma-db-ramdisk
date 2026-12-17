# kuma-db-ramdisk

[English](README.md)

将 Uptime Kuma 的 `/app/data` 放在 Docker 管理的 tmpfs 卷上，使 SQLite 的 `kuma.db`、`kuma.db-wal` 和 `kuma.db-shm` 全部保存在内存中，同时由 sidecar（同步容器）将一致的数据副本同步到宿主机。这样可以减少持续的数据库写入，降低对小型自托管设备 SD 卡和 eMMC 的磨损。

> **取舍：** 尚未同步的改动会在断电、Docker 守护进程重启或宿主机重启时丢失。`SYNC_INTERVAL_MIN` 默认 60 分钟，因此最多可能丢失约 60 分钟的未同步改动。同步容器还会在收到 `SIGTERM`/`SIGINT` 时尝试最终同步，并支持手动同步。

## 核心特性

- **内存数据库：** 两个容器共享挂载到 `/app/data` 的 `kuma-data-ramdisk` tmpfs，数据库、WAL 和 SHM 文件均不写入闪存。
- **一致性同步：** 同步容器将运行中的数据库一致地复制到 `./uptime-kuma/data/kuma.db`。
- **启动保护：** Kuma 仅在 `/app/data/.ready` 存在后启动；损坏的数据库会被隔离，状态不明确时同步容器会停止启动流程。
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

执行 `--sync-now` 会在 15 秒内触发同步，不受常规同步间隔和失败重试等待的影响；同步不会并发执行。命令最多等待 300 秒。

```bash
docker exec kuma-db-ramdisk /entrypoint.sh --sync-now
```

| 输出 | 退出码 | 含义 |
| --- | --- | --- |
| `sync: ok` | `0` | 持久化数据库已更新 |
| `sync: failed` | `1` | 同步失败 |
| `sync: skipped` | `1` | 无可用数据库，或正在等待首个用户 |
| `sync: blocked` | `1` | 启动引导失败或状态存在争用 |
| `sync: timeout` | `1` | 300 秒内无响应 |

### 参数

| 字段 | 类型 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `SYNC_INTERVAL_MIN` | integer | `60` | 周期同步间隔（分钟），也决定默认的数据丢失范围 |
| `UPTIME_KUMA_DB_TYPE` | string | 未设置 | 必须为 `sqlite`；使 Kuma 跳过 `/setup-database`，并自行写入 `db-config.json` 和模板数据库 |

以下行为固定且不可配置：成功同步后至少间隔 300 秒；最多尝试 3 次（间隔 1 秒）；失败后依次等待 60、120、240、300 秒再重试；每 60 秒检查 tmpfs 使用率（阈值 85%）。生产配置仅限上述两个参数。

### 持久化与恢复

| 宿主机路径 | 容器内路径 |
| --- | --- |
| `./uptime-kuma/data/kuma.db` | 仅 `kuma-db-ramdisk` 的 `/persist` |
| `./uptime-kuma/data/upload/` | `uptime-kuma` 的 `/app/data/upload/` |
| `./uptime-kuma/data/screenshots/` | `uptime-kuma` 的 `/app/data/screenshots/` |
| `./uptime-kuma/data/docker-tls/` | `uptime-kuma` 的 `/app/data/docker-tls/` |

只有同步容器挂载持久化数据库；`db-config.json` 保留在 tmpfs 中。共享 tmpfs 不设固定大小上限：内存按需分配，直至内核/Docker 默认上限（通常为宿主机内存的一半），tmpfs 保护仍在使用率达到 85% 时告警。共享卷使用模式 `0755`。

同步容器启动时会先确认 `/app/data` 是 tmpfs，否则立即失败，随后在 Kuma 启动前恢复持久化数据库。损坏的持久化数据库会被隔离为 `kuma.db.corrupt-<timestamp>`，并阻断启动。若现有 tmpfs 数据库的用户数少于持久化数据库，同步容器会停止启动流程并禁用同步；重置方式：

```bash
docker compose -f docker-compose.init.yml down
docker volume rm kuma-ramdisk_kuma-data-ramdisk
docker compose -f docker-compose.init.yml up -d
```

单独停止或崩溃 Kuma 不会通知同步容器。空用户保护会阻止 0 用户 tmpfs 数据库替换已有用户的持久化数据库；首次启动且双方均无用户时，同步会推迟到管理员创建之后。

镜像提供只读健康检查。Kuma 会等待同步容器就绪后再启动，包装器收到 `SIGTERM`/`SIGINT` 时会立即退出。

## 项目结构

```text
.
├── README.md                    英文文档
├── README.CN.md                 中文文档
├── AGENTS.md                    贡献者与代理指南
├── docker-compose.init.yml      服务、tmpfs 卷与挂载
├── Dockerfile                   Alpine 运行时、sqlite3/sqlite3_rsync、健康检查
├── entrypoint.sh                启动引导、恢复、同步与 tmpfs 保护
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
