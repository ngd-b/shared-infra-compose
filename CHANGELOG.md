# 更新日志

本项目所有重要变更都记录于此。服务器升级方法见 DEPLOY.md。

## [Unreleased]

### 安全

- 新增 `setup.sh`，首次部署自动生成随机强密码并以 `0600` 权限保存 `.env`；Compose 对空的核心密码直接拒绝启动
- `provision.sh` 生成的业务凭据目录和文件分别固定为 `0700` / `0600`，完成后不再默认向终端输出完整凭据
- 修复 macOS UTF-8 locale 下业务密码可能生成失败的问题，并确保开通中途失败时实际触发资源回滚
- 数据迁移在修改目标环境前要求输入 `MIGRATE`，自动化场景必须显式传入 `--force`；Redis 覆盖失败时尝试恢复目标容器运行

### 文档

- 修正快速开始和 MinIO 客户端示例中的 root 凭据误用，补充安全边界、第三方许可证、英文说明和开源贡献文档
- 新增公共仓库白名单导出工具与通用 CI，私有生产部署配置不进入公共快照

## [v1.0.6] - 2026-08-02

### ⚠️ 升级操作（服务器需执行）

- PostgreSQL 改为由业务账号拥有专属数据库、`public` schema 及其中的非扩展业务对象。自动部署完成后，对每个已开通业务执行一次：
  `bash provision.sh <服务名> --repair-postgres`
  该操作不修改密码、不操作 Redis / MinIO，也不会主动断开现有连接
- 曾使用旧版 `migrate.sh pg/all` 迁移 PostgreSQL 的实例，需执行：
  `set -a; source .env; set +a`
  `docker exec infra-postgres psql -U "$POSTGRES_USER" -c '\du'`
  审核旧脚本导入的全局角色；确认没有业务依赖后，再逐个删除多余角色，并确认管理员密码仍与当前 `.env` 一致

### 修复

- 修复迁移后业务账号不是对象 owner、导致 Prisma 执行 `ALTER TABLE` 报 `42501: must be owner of table` 的问题
- 新增 `bash provision.sh <服务名> --repair-postgres`，用于补齐存量业务的 PostgreSQL 所有权、授权和角色隔离
- 新业务数据库创建时直接指定业务 owner；开通失败时按数据库与角色依赖关系安全回滚
- PostgreSQL 迁移不再导入旧实例的全局角色、密码和权限，且 `pg_restore` 失败会立即中止
- `deprovision.sh` 适配业务 owner 模型，安全删除专属数据库和角色
- 修正文档中的迁移路径、库名映射、业务凭据来源和远程端口说明

### 优化

- 补充接入方断线重连建议、MIT License 和项目级 Codex 发布 skill

### 已接入业务方

- 无需修改连接串或重新领取凭据
- 使用 Prisma 的业务在基础设施侧完成权限修复后执行 `prisma migrate deploy` 验证 DDL 权限；不要执行 `prisma migrate reset`
- 完成数据库读写、Redis 和文件上传等核心功能冒烟测试；自动部署重建容器期间可能出现秒级断连

## [v1.0.5] - 2026-07-29

### ⚠️ 安全（服务器升级需操作）

- Redis 业务 ACL 用户拒绝列表补漏：新增封禁 `psync` / `sync` / `replconf`（此前业务用户可伪装副本执行 `PSYNC ? -1` 拖走全实例 RDB，完全绕过前缀隔离）、`swapdb`、`slowlog`（慢日志为全局结构，可跨租户读取命令参数）、`client|list` / `client|kill`；保留 `client|setname` 等建连常用子命令，对已接入业务无影响
  - 升级步骤：`provision.sh` 的改动只对新开通业务生效，存量用户需在服务器侧一次性补打（逐用户即时生效、无需重启、不断开现有连接）：

    ```bash
    set -a; source .env; set +a
    for u in $(docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning ACL USERS | grep -vx default); do
      docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning \
        ACL SETUSER "$u" -psync -sync -replconf -swapdb -slowlog '-client|list' '-client|kill'
    done
    docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning ACL SAVE
    ```

  - 验证：业务用户执行 `PSYNC ? -1` 应返回 `NOPERM`，常规 `SET` / `GET` / `SCAN <前缀>` 不受影响
- 三个服务及可选管理工具（pgAdmin / RedisInsight）的端口映射统一改为 `127.0.0.1` 回环绑定：此前发布在宿主机全部网卡（`0.0.0.0`），外部可达性依赖防火墙（Docker 发布端口默认绕过 ufw/firewalld）；改后外部网络在配置层面即不可达。同主机容器网络接入与 localhost 接入均不受影响
  - 升级步骤：正常部署即可（容器自动重建，秒级重启）。注意：若此前有机器经服务器 IP 直连这些端口，需先改为容器网络或 localhost 接入再升级；管理工具改经 SSH 隧道访问（`ssh -L 5050:127.0.0.1:5050 <服务器>`）

## [v1.0.4] - 2026-07-22

### ⚠️ 破坏性变更（服务器升级需操作）

- MinIO 镜像固定为 `RELEASE.2025-09-07T16-13-09Z`：镜像源对浮动 `latest` 返回 2022 年的极旧镜像（含已知高危漏洞），固定版本保证各环境镜像一致
  - 升级步骤：部署前删除旧的空卷（业务数据尚不存在）：`docker compose stop minio && docker volume rm common-infra_minio_data`，之后部署自动重建

### 修复

- 部署 `up -d` 失败时等待 3 秒自动重试一次，吸收 Docker 端口释放竞争导致的瞬时失败（实测 9001 被瞬占、0.5 秒后重试即成功）

### 优化

- MinIO 健康检查放宽：超时 5s→10s，新增 30 秒启动宽限期

## [v1.0.3] - 2026-07-22

### 修复

- 自动部署健康检查改为精确匹配 ` (healthy)`：旧逻辑 `grep 'healthy'` 会把 `unhealthy` 误判为通过（v1.0.2 部署中 MinIO unhealthy 被放行即因此），超时窗口同时放宽到 120 秒

## [v1.0.2] - 2026-07-22

### 优化

- 自动部署改为白名单打包：只下发运行与运维所需文件（compose 文件、provision/deprovision 脚本、postgres 初始化 SQL、migrate 工具包、.env.example）；`.claude/`、`*.md` 文档、`.git*` 不再部署到服务器（仍保留在仓库中，多电脑共享）
- 自动部署只拉取本地缺失的镜像：镜像源偶发「not found」不再阻断部署（代价：上游 tag 小版本更新不自动跟随，需 `docker rmi` 后重部署）

## [v1.0.1] - 2026-07-22

### 修复

- 自动部署打包步骤：tar 输出改为 `/tmp`，修复「file changed as we read it」自包含报错（v1.0.0 的首次部署因此失败，未到达服务器）

## [v1.0.0] - 2026-07-22

### 新功能

- 公共基础设施三件套：PostgreSQL 16 + Redis 7（AOF 持久化）+ MinIO 对象存储，docker compose 编排、健康检查齐全；可选叠加 `compose.admin.yaml` 启动 pgAdmin + RedisInsight
- 一键业务开通 `provision.sh <服务名>`：PostgreSQL 专属库 + 账号、Redis ACL 前缀隔离（禁危险命令）、MinIO 桶 + 专属服务账号；凭据输出到 `.credentials/<服务名>.env`；失败自动回滚，迁移后的同名库自动接管授权
- 业务拆除 `deprovision.sh <服务名>`：交互确认（`-f` 跳过），完整逆操作
- 旧数据迁移 `migrate/` 工具包：PostgreSQL 逻辑迁移（pg_dump/pg_restore）、Redis RDB 迁移、MinIO 镜像同步，支持分步执行与验证
- GitHub Actions 自动部署：推送 `v*` tag 触发，CI 打包源码经 scp 直传服务器（服务器无需 git/GitHub 访问），拉取公共镜像 + 重建容器 + 90 秒健康检查，失败自动回滚
- 版本发布技能 release-tag：汇总变更 + 更新 CHANGELOG + 打 tag 一条龙

### 优化

- Shell 脚本强制 LF 换行（.gitattributes），Windows Git Bash 与 Linux 服务器行为一致
- 一页式部署清单 DEPLOY.md（部署、迁移、开通、切换、收尾全流程）
