# 数据迁移指南

将服务器上**旧的 Docker 容器**（PostgreSQL / Redis / MinIO）中的数据迁移到 common-infra。
采用逻辑迁移方案：不依赖新旧版本是否一致，可分段执行、可重跑补齐。

## 完整流程

### 1. 部署新环境（不停业务）

```bash
# 把项目传到服务器
scp -r common-infra user@server:~/
ssh user@server

cd ~/common-infra
bash setup.sh               # 一次生成随机强密码；已有 .env 时拒绝覆盖
docker compose up -d
docker compose ps           # 确认三个服务均 healthy
```

### 2. 配置迁移参数

```bash
cd migrate
cp migrate.env.example migrate.env
vi migrate.env              # 填写旧容器名、旧密码、要迁移的库名
```

查找旧容器名：`docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}'`

⚠️ **业务经 `provision.sh` 接入时，先让旧库名与服务名对应的 PostgreSQL 名一致**：
服务名中的连字符会转成下划线（例如 `app-one` → `app_one`）。名字不一致会导致业务连到空库，见文末常见问题。

```bash
# 停写后在旧容器执行；示例服务名 app-one，对应 PostgreSQL 名 app_one
docker exec -e PGPASSWORD=<旧密码> <旧容器> \
  psql -U postgres -c "ALTER DATABASE <旧库名> RENAME TO app_one"
```

之后 `OLD_PG_DATABASES` 填 PostgreSQL 名。迁移不会复制旧角色、密码和权限；
迁移完成后 `bash provision.sh <服务名>` 会创建全新凭据，并接管数据库及 `public`
中的业务对象，使 Prisma 等工具可以继续执行 DDL。

### 3. 停业务 → 迁移 → 验证

选择低峰期，停止各业务服务（确保旧库无新写入），然后：

```bash
cd ~/common-infra
bash migrate/migrate.sh all # 依次迁移 pg、redis、minio 并验证
# 也可以分步执行：bash migrate/migrate.sh pg / redis / minio / verify
```

除 `verify` 外，脚本会列出目标并要求输入 `MIGRATE`，避免误覆盖已有环境。
确认由外部流程完成的自动化场景可显式追加 `--force`。

### 4. 切换业务连接

把各业务项目的连接地址改为新服务：

| 服务 | 旧地址（示例） | 新地址（容器网络内） |
|---|---|---|
| PostgreSQL | 各项目自己的容器 | `infra-postgres:5432` |
| Redis | 各项目自己的容器 | `infra-redis:6379` |
| MinIO | 旧地址 | `infra-minio:9000` |

业务项目需接入外部网络（compose 中添加 `networks: { infra-net: { external: true } }`），
密码使用 `provision.sh` 生成的 `.credentials/<服务名>.env`，不要把 common-infra
`.env` 中的管理员密码下发给业务。

### 5. 观察与下线

- 新环境稳定运行 **3–7 天**后再停止、删除旧容器；
- 旧数据卷先保留：`docker volume ls` 确认后再 `docker volume rm`；
- `.migration/` 目录中的 dump 文件确认无误后可删除。

## 方案说明

| 服务 | 方式 | 说明 |
|---|---|---|
| PostgreSQL | `pg_dump -Fc` + `pg_restore -j` | 逻辑迁移，跨大版本安全；不复制旧角色/密码/权限，迁移后由 provision 接管 |
| Redis | `BGSAVE` → 拷贝 `dump.rdb` 覆盖新卷 | 脚本会自动清空新实例的 AOF 目录（否则空 AOF 会覆盖 rdb） |
| MinIO | `mc mirror --preserve` | 走网络同步，可中断重跑；只迁对象，账号/策略需重建 |

## 常见问题

**Q: 磁盘空间不足？**
pg_dump 会在项目目录 `.migration/` 下生成与库等大的 dump 文件（该目录已以只读方式挂载进新 PG 容器的 `/migration`，pg_restore 直读，**不会**再复制一份进容器），确保宿主机剩余空间 ≥ 旧库大小。
可以逐库迁移（`OLD_PG_DATABASES` 只写一个库，跑完删掉 dump 再迁下一个）。

**Q: 脚本从 Windows 传到服务器后报 `\r` 错误？**
Windows 换行符问题，执行一次：`sed -i 's/\r$//' migrate/migrate.sh`

**Q: Redis 只是缓存，不想迁移？**
直接跳过：业务切换后缓存自然重建。

**Q: 新旧 PostgreSQL 大版本相同（如都是 16），能更快吗？**
可以走卷迁移（停机时间最短）：
```bash
docker compose stop postgres
docker run --rm -v 旧卷名:/from -v common-infra_postgres_data:/to alpine \
  sh -c "rm -rf /to/* && cp -a /from/. /to/"
docker compose start postgres
```
⚠️ 仅适用于**主版本号完全一致**的情况，版本不同会直接启动失败。

**Q: MinIO 的子账号、桶策略怎么迁？**
`mc mirror` 不包含这些配置。在新实例上重建：
```bash
mc alias set new http://<IP>:9000 <AK> <SK>
mc admin user add new <accesskey> <secretkey>
mc admin policy attach new readwrite --user <accesskey>
```

**Q: 以后还想要零停机迁移？**
PostgreSQL 用逻辑复制（`CREATE PUBLICATION` / `CREATE SUBSCRIPTION`），
Redis 用 [redis-shake](https://github.com/tair-opensource/RedisShake) 全量+增量同步，
切换瞬间只需停写几秒。

**Q: 迁移后业务连上的是空库（Prisma 建了空表、全是「用户不存在」），数据丢了？**
数据没丢，是库名错位：migrate.sh 按旧库名迁入（如 `smart_cutout`），provision.sh 按服务名开了空库（如 `bgremove`），业务连的是后者。补救（先停业务）：

```bash
# 1. 删掉 provision 开的空库（里面只有 Prisma 建的空表；PG 名为服务名连字符转下划线）
docker exec infra-postgres psql -U postgres -c "DROP DATABASE <PG名>"
# 2. 把已迁移的库改为 PG 名
docker exec infra-postgres psql -U postgres -c "ALTER DATABASE <旧库名> RENAME TO <PG名>"
# 3. 账号已由之前的 provision 创建时，安全补齐数据库和业务对象所有权
bash provision.sh <服务名> --repair-postgres
```

如果账号还不存在，步骤 3 改为正常执行 `bash provision.sh <服务名>`。

不要执行 `REASSIGN OWNED BY postgres TO <业务账号>`：它会处理当前数据库内该管理员拥有的
全部对象，范围过大。`--repair-postgres` 只接管 `public` 中的非扩展业务对象。

根本上避免此问题：见「2. 配置迁移参数」下的说明——先规范库名、同名迁移、provision 接管。
