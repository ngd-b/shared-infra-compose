#!/usr/bin/env bash
# ============================================================
# common-infra 数据迁移脚本（旧 Docker 容器 -> 新 common-infra）
#
# 用法（在服务器上、项目根目录执行）：
#   cp migrate/migrate.env.example migrate/migrate.env && vi migrate/migrate.env
#   bash migrate/migrate.sh pg       # 只迁移 PostgreSQL
#   bash migrate/migrate.sh redis    # 只迁移 Redis
#   bash migrate/migrate.sh minio    # 只迁移 MinIO
#   bash migrate/migrate.sh verify   # 只验证（对比新旧数据）
#   bash migrate/migrate.sh all      # 全量迁移并验证（执行前需交互确认）
#   bash migrate/migrate.sh all --force  # 自动化场景跳过确认
#
# 前提：
#   1. common-infra 已 docker compose up -d 且全部 healthy
#      （compose 将 ./.migration 以只读方式挂载到 PG 容器的 /migration，dump 直读、不进容器可写层）
#   2. 业务服务已停止（或旧库已停止写入）
#   3. 服务器磁盘剩余空间 >= 旧 PostgreSQL 数据量
# ============================================================
set -euo pipefail
cd "$(dirname "$0")/.."   # 切到项目根目录

# Git Bash (Windows) 下禁用 MSYS 路径转换，避免 /tmp/xxx 等参数被转成 C:/Users/.../Temp
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

ACTION="${1:-}"
FORCE=0
[[ "${2:-}" == "--force" ]] && FORCE=1
if [[ $# -gt 2 || ( $# -eq 2 && $FORCE -ne 1 ) ]]; then
  echo "用法: bash migrate/migrate.sh {pg|redis|minio|verify|all} [--force]"
  exit 1
fi
case "$ACTION" in
  pg|redis|minio|verify|all) ;;
  *)
    echo "用法: bash migrate/migrate.sh {pg|redis|minio|verify|all} [--force]"
    exit 1
    ;;
esac

if [[ ! -f migrate/migrate.env ]]; then
  echo "✗ 未找到 migrate/migrate.env"
  echo "  请先: cd migrate && cp migrate.env.example migrate.env && vi migrate.env"
  exit 1
fi
set -a; source .env; source migrate/migrate.env; set +a

mkdir -p .migration

log()  { echo -e "\n\033[1;36m==> $*\033[0m"; }
warn() { echo -e "\033[1;33m[!] $*\033[0m" >&2; }

confirm_destructive_migration() {
  [[ "$ACTION" == "verify" ]] && return
  [[ $FORCE -eq 1 ]] && return

  echo
  case "$ACTION" in
    pg)
      warn "PostgreSQL 迁移可能清理目标库中的同名对象。"
      echo "  PostgreSQL 目标：${NEW_PG_CONTAINER:-未配置}"
      ;;
    redis)
      warn "Redis 迁移会覆盖目标数据卷。"
      echo "  Redis 目标：${NEW_REDIS_CONTAINER:-未配置}"
      ;;
    minio)
      warn "MinIO 迁移会覆盖目标中的同名对象。"
      echo "  MinIO 目标：infra-minio"
      ;;
    all)
      warn "迁移会修改目标环境：PostgreSQL 可能清理同名对象，Redis 会覆盖目标数据卷，MinIO 会覆盖同名对象。"
      echo "  PostgreSQL 目标：${NEW_PG_CONTAINER:-未配置}"
      echo "  Redis 目标：${NEW_REDIS_CONTAINER:-未配置}"
      echo "  MinIO 目标：infra-minio"
      ;;
  esac
  printf "确认业务已停写且目标数据可被覆盖。输入 MIGRATE 继续："
  local confirm
  read -r confirm || true
  [[ "$confirm" == "MIGRATE" ]] || { echo "✗ 已取消，未执行迁移" >&2; exit 1; }
}

OLD_AUTH=()
[[ -n "${OLD_REDIS_PASSWORD:-}" ]] && OLD_AUTH=(-a "$OLD_REDIS_PASSWORD" --no-auth-warning)

container_running() {
  [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == "true" ]]
}

# 旧 PG 容器内执行命令，透传密码（docker exec 的环境变量名必须是 PGPASSWORD 才能被 psql 识别）
old_pg() {
  docker exec -e PGPASSWORD="${OLD_PG_PASSWORD:-}" "$OLD_PG_CONTAINER" "$@"
}

# ------------------------------------------------------------
# PostgreSQL：pg_dump -Fc 逻辑迁移（跨版本安全，支持并行恢复）
# ------------------------------------------------------------
migrate_pg() {
  log "PostgreSQL: ${OLD_PG_CONTAINER} -> ${NEW_PG_CONTAINER}"
  container_running "$OLD_PG_CONTAINER" || { warn "旧容器 ${OLD_PG_CONTAINER} 未在运行"; exit 1; }
  container_running "$NEW_PG_CONTAINER" || { warn "新容器 ${NEW_PG_CONTAINER} 未在运行"; exit 1; }

  # 不迁移旧实例的全局角色、密码和权限：
  # - pg_restore 使用 --no-owner --no-privileges，由新实例管理员安全恢复数据
  # - 迁移后统一由 provision.sh 创建新凭据并接管业务对象
  # - 避免把旧超级用户带入共享实例，或与 provision 的同名账号发生冲突

  # 逐库导出导入
  for db in $OLD_PG_DATABASES; do
    [[ "$db" =~ ^[a-z][a-z0-9_]{2,62}$ ]] || {
      warn "PostgreSQL 库名不合法：${db}（须为 3–63 位小写字母/数字/下划线，且以字母开头）"
      exit 1
    }
    log "[$db] 导出中（Fc 格式）..."
    old_pg pg_dump -U "$OLD_PG_USER" -Fc "$db" > ".migration/${db}.dump"
    echo "    dump 大小: $(du -h ".migration/${db}.dump" | cut -f1)"

    log "[$db] 新实例建库（如不存在）..."
    docker exec "$NEW_PG_CONTAINER" psql -U "$NEW_PG_USER" -tAc \
      "SELECT 1 FROM pg_database WHERE datname='${db}'" | grep -q 1 || \
      docker exec "$NEW_PG_CONTAINER" psql -U "$NEW_PG_USER" -c "CREATE DATABASE \"${db}\""

    log "[$db] 并行导入（-j $(nproc)，直读 /migration 挂载）..."
    # --clean --if-exists 允许重跑；--no-owner --no-privileges 明确丢弃旧实例身份信息
    # 恢复失败必须立即中止，避免把部分恢复误报成迁移成功
    docker exec "$NEW_PG_CONTAINER" pg_restore -U "$NEW_PG_USER" -d "$db" \
      -j "$(nproc)" --clean --if-exists --no-owner --no-privileges \
      "/migration/${db}.dump"
  done

  log "PostgreSQL 迁移完成"
}

# ------------------------------------------------------------
# Redis：旧实例 BGSAVE -> 拷贝 dump.rdb -> 覆盖新实例数据卷
# ------------------------------------------------------------
migrate_redis() {
  log "Redis: ${OLD_REDIS_CONTAINER} -> ${NEW_REDIS_CONTAINER}"
  container_running "$OLD_REDIS_CONTAINER" || { warn "旧容器 ${OLD_REDIS_CONTAINER} 未在运行"; exit 1; }

  local redis_stopped=0
  trap 'if [[ $redis_stopped -eq 1 ]]; then warn "迁移失败，尝试重新启动目标 Redis"; docker compose start redis >/dev/null 2>&1 || true; fi' ERR

  # 先验证旧实例认证可用（避免 WRONGPASS 被后续轮询吞掉导致死等）
  [[ "$(docker exec "$OLD_REDIS_CONTAINER" redis-cli ${OLD_AUTH[@]+"${OLD_AUTH[@]}"} PING 2>/dev/null)" == "PONG" ]] \
    || { warn "旧 Redis 认证失败：请检查 OLD_REDIS_PASSWORD（旧实例无密码则留空）"; exit 1; }

  local dir before after waited
  dir=$(docker exec "$OLD_REDIS_CONTAINER" redis-cli ${OLD_AUTH[@]+"${OLD_AUTH[@]}"} CONFIG GET dir | tail -1)

  log "旧实例触发 BGSAVE（数据目录: $dir）..."
  before=$(docker exec "$OLD_REDIS_CONTAINER" redis-cli ${OLD_AUTH[@]+"${OLD_AUTH[@]}"} LASTSAVE)
  docker exec "$OLD_REDIS_CONTAINER" redis-cli ${OLD_AUTH[@]+"${OLD_AUTH[@]}"} BGSAVE >/dev/null
  waited=0
  until docker exec "$OLD_REDIS_CONTAINER" redis-cli ${OLD_AUTH[@]+"${OLD_AUTH[@]}"} INFO persistence \
      | grep -q "rdb_bgsave_in_progress:0"; do
    sleep 1
    waited=$((waited + 1))
    if [[ $waited -ge 120 ]]; then
      warn "BGSAVE 超过 120s 未完成：请检查旧实例磁盘空间与日志后重试"
      exit 1
    fi
  done
  # 确认快照确实刷新：BGSAVE 失败时 in_progress 本就为 0，仅凭标志位会拷入陈旧 rdb
  after=$(docker exec "$OLD_REDIS_CONTAINER" redis-cli ${OLD_AUTH[@]+"${OLD_AUTH[@]}"} LASTSAVE)
  [[ "$after" -gt "$before" ]] || {
    warn "BGSAVE 未产生新快照：常见于磁盘写满或 fork 内存不足，请查旧实例日志（rdb_last_bgsave_status）"
    exit 1
  }

  log "拷贝 dump.rdb..."
  docker cp "$OLD_REDIS_CONTAINER:$dir/dump.rdb" .migration/dump.rdb
  echo "    rdb 大小: $(du -h .migration/dump.rdb | cut -f1)"

  log "停止新 redis，清空 AOF 目录，放入 rdb..."
  docker compose stop redis
  redis_stopped=1
  # 从容器实际挂载点取卷名（精确匹配，避免 grep 卷名误选其他项目的同名卷）
  local vol
  vol=$(docker inspect "$NEW_REDIS_CONTAINER" --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Name}}{{end}}{{end}}')
  [[ -n "$vol" ]] || { warn "无法从容器 ${NEW_REDIS_CONTAINER} 获取 /data 数据卷名"; exit 1; }
  # 注意：新实例开启了 AOF，必须先删 appendonlydir，否则空 AOF 会覆盖导入的 rdb
  docker run --rm -v "$vol":/data -v "$PWD/.migration":/backup alpine \
    sh -c "rm -rf /data/appendonlydir && cp /backup/dump.rdb /data/dump.rdb && chown 999:999 /data/dump.rdb"

  log "启动新 redis..."
  docker compose start redis
  redis_stopped=0
  trap - ERR
  sleep 2
  local n
  n=$(docker exec "$NEW_REDIS_CONTAINER" redis-cli -a "$REDIS_PASSWORD" --no-auth-warning DBSIZE)
  log "新实例 key 数量: $n"
}

# ------------------------------------------------------------
# MinIO：mc mirror 在线同步（可重跑、增量补齐）
# 使用新 MinIO 容器内置的 mc，免拉取额外镜像
# ------------------------------------------------------------
migrate_minio() {
  log "MinIO: ${OLD_MINIO_ENDPOINT} -> infra-minio:9000"
  # OLD_MINIO_ENDPOINT 必须是容器内可访问的地址：
  #   <服务器内网IP>:<旧映射端口> 或旧容器 IP（不能是 127.0.0.1）
  docker exec \
    -e "MC_HOST_old=http://${OLD_MINIO_ACCESS_KEY}:${OLD_MINIO_SECRET_KEY}@${OLD_MINIO_ENDPOINT#http://}" \
    -e "MC_HOST_new=http://${MINIO_ROOT_USER}:${MINIO_ROOT_PASSWORD}@127.0.0.1:9000" \
    infra-minio sh -s <<'EOF'
set -e
echo "旧实例 bucket 列表:"
mc ls old/
for b in $(mc ls old/ | awk '{print $NF}' | tr -d '/'); do
  mc mb --ignore-existing "new/$b"
done
echo "开始同步（数据量大时需要较长时间，可中断后重跑补齐）..."
mc mirror --overwrite --preserve old/ new/
echo "MinIO 同步完成"
EOF
  warn "注意：mc mirror 只迁移对象数据。子账号、策略、生命周期规则请用 mc admin 在新实例上手动重建。"
}

# ------------------------------------------------------------
# 验证：对比新旧两侧数据规模
# ------------------------------------------------------------
verify() {
  log "验证 PostgreSQL"
  for db in $OLD_PG_DATABASES; do
    docker exec "$NEW_PG_CONTAINER" psql -U "$NEW_PG_USER" -d "$db" -q -c "ANALYZE" 2>/dev/null || true
    ot=$(old_pg psql -U "$OLD_PG_USER" -d "$db" -tAc "SELECT count(*) FROM pg_stat_user_tables")
    nt=$(docker exec "$NEW_PG_CONTAINER" psql -U "$NEW_PG_USER" -d "$db" -tAc "SELECT count(*) FROM pg_stat_user_tables")
    or=$(old_pg psql -U "$OLD_PG_USER" -d "$db" -tAc "SELECT COALESCE(sum(n_live_tup),0) FROM pg_stat_user_tables")
    nr=$(docker exec "$NEW_PG_CONTAINER" psql -U "$NEW_PG_USER" -d "$db" -tAc "SELECT COALESCE(sum(n_live_tup),0) FROM pg_stat_user_tables")
    echo "  [$db] 表数量 旧/新: $ot / $nt    近似行数 旧/新: $or / $nr"
  done

  log "验证 Redis"
  local od nd
  od=$(docker exec "$OLD_REDIS_CONTAINER" redis-cli ${OLD_AUTH[@]+"${OLD_AUTH[@]}"} DBSIZE | grep -o '[0-9]*')
  nd=$(docker exec "$NEW_REDIS_CONTAINER" redis-cli -a "$REDIS_PASSWORD" --no-auth-warning DBSIZE | grep -o '[0-9]*')
  echo "  key 数量 旧/新: $od / $nd"

  log "验证 MinIO（逐 bucket diff，无输出即一致）"
  docker exec \
    -e "MC_HOST_old=http://${OLD_MINIO_ACCESS_KEY}:${OLD_MINIO_SECRET_KEY}@${OLD_MINIO_ENDPOINT#http://}" \
    -e "MC_HOST_new=http://${MINIO_ROOT_USER}:${MINIO_ROOT_PASSWORD}@127.0.0.1:9000" \
    infra-minio sh -s <<'EOF' || warn "diff 发现差异，请检查上方输出（可重跑 migrate.sh minio 补齐）"
fail=0
for b in $(mc ls old/ | awk '{print $NF}' | tr -d '/'); do
  mc diff --quiet "old/$b" "new/$b" || fail=1
done
exit $fail
EOF

  log "验证完成。请再对关键业务表做抽样核对后再切换业务连接。"
}

# ------------------------------------------------------------
[[ "$ACTION" == "verify" ]] || confirm_destructive_migration

case "$ACTION" in
  pg)     migrate_pg ;;
  redis)  migrate_redis ;;
  minio)  migrate_minio ;;
  verify) verify ;;
  all)    migrate_pg; migrate_redis; migrate_minio; verify ;;
esac
