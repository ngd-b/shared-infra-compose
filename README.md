# common-infra

[English](README.en.md)

面向独立开发者和小团队的单机共享基础设施：PostgreSQL 16 + Redis 7 + MinIO。
通过一条命令为多个业务分别创建数据库账号、Redis ACL 和对象存储桶凭据。

```mermaid
flowchart LR
  P[provision.sh] --> C[每个业务的独立凭据]
  C --> A[业务 A]
  C --> B[业务 B]
  A --> N[infra-net]
  B --> N
  N --> PG[(PostgreSQL)]
  N --> R[(Redis)]
  N --> S[(MinIO / S3)]
```

## 快速开始

```bash
# 1. 首次部署：生成 .env（随机强密码，文件权限 600）
bash setup.sh

# 2. 启动全部服务（后台运行）
docker compose up -d

# 3. 查看状态（STATUS 应全部为 healthy）
docker compose ps

# 4. 查看日志
docker compose logs -f [postgres|redis|minio]
```

## 服务与端口

| 服务       | 容器名           | 默认端口      | 说明                          |
| ---------- | ---------------- | ------------- | ----------------------------- |
| PostgreSQL | infra-postgres   | 5432          | 关系型数据库                  |
| Redis      | infra-redis      | 6379          | 缓存 / 队列，已开启 AOF 持久化 |
| MinIO API  | infra-minio      | 9000          | S3 兼容对象存储 API           |
| MinIO 控制台 | infra-minio    | 9001          | MinIO 自带 Web 管理台         |

所有密码、端口均可在 `.env` 中修改（修改后 `docker compose up -d` 重建生效）。

## 连接方式

管理员连接信息在 `.env` 中，业务连接信息由 `provision.sh` 单独生成。

### 从宿主机连接（仅限本机管理）

```
# PostgreSQL
postgresql://postgres:<POSTGRES_PASSWORD>@<服务器IP>:5432/app

# Redis
redis://:<REDIS_PASSWORD>@<服务器IP>:6379

# MinIO（S3 API）
Endpoint: http://<服务器IP>:9000
AccessKey: <MINIO_ROOT_USER>
SecretKey: <MINIO_ROOT_PASSWORD>
```

端口只绑定服务器 `127.0.0.1`，所以上述 `<服务器IP>` 在服务器本机应写
`127.0.0.1`。远程管理请使用 SSH 隧道；业务容器不要使用 root 凭据，按下一节接入。

### 从其他 Docker 项目连接（推荐）

本项目创建了名为 `infra-net` 的外部网络，业务服务接入后通过**容器名**访问，无需暴露端口到公网：

```yaml
# 业务项目的 compose.yaml
services:
  my-app:
    image: my-app:latest
    networks:
      - infra-net

networks:
  infra-net:
    external: true   # 接入 common-infra 的网络
```

接入后运行 `bash provision.sh <服务名>`，使用生成的 `.credentials/<服务名>.env`：

```text
PostgreSQL: postgresql://<专属账号>:<密码>@infra-postgres:5432/<专属数据库>
Redis:      redis://<专属账号>:<密码>@infra-redis:6379
MinIO:      endpoint infra-minio:9000 + 专属 access key / secret key / bucket
```

### TypeScript 接入示例

```ts
// 以服务名 my-app 为例；其他服务替换变量前缀
// PostgreSQL — postgres.js（drizzle / prisma 同理，换成对应连接串即可）
import postgres from "postgres";
const sql = postgres(process.env.MY_APP_DATABASE_URL!, { max: 10 });

// Redis — ioredis
import Redis from "ioredis";
const redis = new Redis(process.env.MY_APP_REDIS_URL!);

// MinIO — minio-js
import { Client } from "minio";
const minio = new Client({
  endPoint: "infra-minio",   // 容器网络内用容器名；跨机器用 IP/域名
  port: 9000,
  useSSL: false,
  accessKey: process.env.MY_APP_MINIO_ACCESS_KEY!,
  secretKey: process.env.MY_APP_MINIO_SECRET_KEY!,
});
```

### 接入方连接加固建议

共享基础设施升级 / 重启时必然有秒级瞬断（容器重建），接入方应按「连接随时可能断、由池自动重连」设计。各客户端推荐配置：

- **Redis**（以 redis-py 为例）：`from_url(url, socket_keepalive=True, health_check_interval=30, retry=Retry(..., retries=3), retry_on_error=[ConnectionError, TimeoutError])`
  - `socket_keepalive`：TCP 层探测半开连接；`health_check_interval`：连接闲置超 30s 使用前先 PING 探活；`retry`：命令执行中断线透明重连（`retry_on_error` 需同时包含 `ConnectionError` 与 `TimeoutError`）
  - ioredis 默认自带断线重连，确认 `keepAlive: true` 即可
- **PostgreSQL**（以 SQLAlchemy 为例）：`create_engine(url, pool_pre_ping=True, pool_recycle=1800)`
  - `pool_pre_ping`：取连接前探活；`pool_recycle`：连接超 1800s 主动换新，规避中间设备清理空闲连接
  - postgres.js / drizzle / prisma 均有等价内建机制（postgres.js 默认自动重连）
- **MinIO**：HTTP 短连接，各 SDK 内建重试，无需额外配置

服务端未对 Redis / PostgreSQL 设置空闲超时（默认 0，闲置不断连），接入方无需防御「闲置掉线」，只需处理升级 / 重启瞬断。

## 业务开通（一键隔离）

每接入一个新业务，运行一条命令即可开通全套专属凭据：

```bash
bash provision.sh app-one
```

自动完成三层隔离：

- **PostgreSQL**：数据库 `app_one` + 专属 owner 账号（无法连接其他业务的库，可在自己的库执行 Prisma 等 DDL）
- **Redis**：ACL 用户 `app_one`（仅可读写 `app_one:` 前缀的 key；`FLUSHALL` / `FLUSHDB` / `CONFIG` / `SLOWLOG` / 复制协议（`PSYNC` 等，防止伪装副本拖走全实例数据）等危险命令已禁用），凭据经 aclfile 持久化、重启不丢
- **MinIO**：桶 `app-one` + 服务账号 `app_one_svc`（策略限定只能访问该桶，无法建桶、无法使用管理命令）

凭据输出到 `.credentials/app-one.env`（已 gitignore），把变量复制进业务项目的 `.env` 即可接入。

- 服务名规则：小写字母开头，仅含小写字母 / 数字 / 短横线（如 `app-one`）
- 同名重复执行会报错中止，不会覆盖已有配置
- 存量业务升级后如需补齐 PostgreSQL 对象所有权与角色隔离：`bash provision.sh <服务名> --repair-postgres`（不改密码、不碰 Redis / MinIO）
- 拆除业务：`bash deprovision.sh <服务名>`（交互确认后删除库、账号、桶及其数据；`-f` 跳过确认）
- root / 超级账号密码只保存在 `.env` 中，仅供管理使用，不要下发给业务
- 在 Windows Git Bash 中可直接运行（已处理路径转换问题）；PowerShell 请用 `& "C:\...\Git\bin\bash.exe" provision.sh <名称>`

## 可选：可视化管理工具

默认不启用（生产环境减少暴露面）。需要时叠加启动：

```bash
# 启用 pgAdmin（:5050）+ RedisInsight（:5540）
docker compose -f compose.yaml -f compose.admin.yaml up -d

# 用完移除（只带主文件启动，admin 服务成为孤儿被清理；数据卷保留）
docker compose -f compose.yaml up -d --remove-orphans
```

- pgAdmin 登录邮箱和随机密码保存在 `.env` 的 `PGADMIN_EMAIL` / `PGADMIN_PASSWORD` 中
- MinIO 控制台默认随主服务启动：`http://<IP>:9001`

## 备份与恢复

数据存储在 Docker 命名卷（`common-infra_postgres_data` / `common-infra_redis_data` / `common-infra_minio_data`）中。

```bash
# PostgreSQL 逻辑备份
docker exec infra-postgres pg_dump -U postgres app > backup_$(date +%F).sql
# 恢复：cat backup_xxx.sql | docker exec -i infra-postgres psql -U postgres -d app
# 若以 postgres 恢复到已开通的业务库，随后执行：
# bash provision.sh <服务名> --repair-postgres

# Redis 备份（先触发落盘再拷出 AOF 目录）
docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" BGSAVE
docker run --rm -v common-infra_redis_data:/data -v "$(pwd):/backup" alpine \
  tar czf /backup/redis_data.tar.gz -C /data .

# MinIO 备份（对象文件）
docker run --rm -v common-infra_minio_data:/data -v "$(pwd):/backup" alpine \
  tar czf /backup/minio_data.tar.gz -C /data .
```

## 安全建议（生产环境）

1. **妥善保管 `.env` 中的随机密码**，切勿提交到 git（已加入 `.gitignore`）；怀疑泄露时立即轮换。
2. **防火墙**：5432 / 6379 / 9000 / 9001 不要对公网开放，仅允许可信 IP 或内网访问；同机服务优先走 `infra-net` 容器网络。
3. **MinIO 版本已固定**：`compose.yaml` 锁定为 `RELEASE.2025-09-07T16-13-09Z`——镜像源对浮动 `latest` 会返回极旧缓存（实测拿到 2022 年含高危漏洞的镜像），务必不要用 `latest`；升级时改 tag 重建即可。
4. **按服务建账号**：统一通过 `provision.sh` 创建专属数据库 owner 账号，避免业务使用超级用户。
5. **HTTPS**：MinIO 对外暴露时建议放在 Nginx / Caddy 反向代理后启用 TLS。
6. 定期执行上述备份并验证可恢复性。

### 安全边界

- 本项目面向单机、小团队和彼此可信的业务，不提供高可用能力。
- PostgreSQL 数据库、Redis ACL 和 MinIO 桶属于逻辑隔离，不应作为对抗恶意租户的强安全边界；不可信业务应使用独立实例或更强的容器/网络隔离。
- 容器网络内连接默认不启用 TLS；跨主机访问必须自行配置可信内网、VPN 或 TLS 代理。
- 命名卷不是备份。生产使用前应建立异机备份，并实际验证恢复流程。

## 常用命令

```bash
docker compose up -d          # 启动 / 应用配置变更
docker compose ps             # 查看状态
docker compose logs -f        # 跟踪日志
docker compose restart redis  # 重启单个服务
docker compose down           # 停止并移除容器（数据卷保留）
docker compose down -v        # ⚠️ 连同数据卷一起删除（慎用）
```

## License

项目代码采用 MIT License，所编排的第三方服务适用各自的许可证，详见
[LICENSE](LICENSE) 和 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
