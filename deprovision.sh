#!/usr/bin/env bash
# ============================================================
# provision.sh 的逆操作：一键拆除某业务的全部专属资源
#
# 用法：bash deprovision.sh <服务名> [-f|--force]
#   -f/--force  跳过交互式确认（脚本/CI 场景）
#
# 删除内容（不可逆）：
#   - MinIO 服务账号 <服务名下划线>_svc、策略 <服务名下划线>_policy、桶 <服务名>（含全部对象）
#   - Redis ACL 用户 <服务名下划线>（前缀 key 默认保留，结束后给出清理命令）
#   - PostgreSQL 库 <服务名下划线>（含全部数据）与账号
#   - 凭据文件 .credentials/<服务名>.env
#
# 某一层资源不存在时自动跳过；三层全无且无凭据文件则直接报错。
# ============================================================
set -euo pipefail
cd "$(dirname "$0")"

# Git Bash (Windows) 下禁用 MSYS 路径转换
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

usage() { echo "用法: bash deprovision.sh <服务名> [-f|--force]"; exit 1; }

NAME=""
FORCE=0
for arg in "$@"; do
  case "$arg" in
    -f|--force) FORCE=1 ;;
    -*) usage ;;
    *) if [[ -z "$NAME" ]]; then NAME="$arg"; else usage; fi ;;
  esac
done
[[ -n "$NAME" ]] || usage
[[ "$NAME" =~ ^[a-z][a-z0-9-]{1,61}[a-z0-9]$ ]] || { echo "✗ 服务名不合法：3–63 位，小写字母开头、字母或数字结尾，仅含小写字母/数字/短横线"; exit 1; }

[[ -f .env ]] || { echo "✗ 未找到 .env"; exit 1; }
set -a; source .env; set +a

PG_NAME="${NAME//-/_}"
BUCKET="$NAME"
MINIO_USER="${PG_NAME}_svc"
POLICY_NAME="${PG_NAME}_policy"
CRED_FILE=".credentials/${NAME}.env"

log()  { echo -e "\n\033[1;36m==> $*\033[0m"; }
die()  { echo -e "\033[1;31m✗ $*\033[0m" >&2; exit 1; }

mc_in() {
  docker exec -e "MC_HOST_infra=http://${MINIO_ROOT_USER}:${MINIO_ROOT_PASSWORD}@127.0.0.1:9000" infra-minio mc "$@"
}
container_running() {
  [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == "true" ]]
}

# ---------- 前置检查：容器在跑 + 认证可用 ----------
for c in infra-postgres infra-redis infra-minio; do
  container_running "$c" || die "容器 $c 未运行：先执行 docker compose up -d"
done
docker exec infra-postgres psql -U "$POSTGRES_USER" -q -c "SELECT 1" >/dev/null 2>&1 \
  || die "PostgreSQL 管理连接失败（容器健康检查异常？）"
[[ "$(docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning PING 2>/dev/null)" == "PONG" ]] \
  || die "Redis 认证失败：请确认 .env 中 REDIS_PASSWORD 与运行实例一致"
mc_in admin info infra >/dev/null 2>&1 \
  || die "MinIO root 认证失败：请确认 .env 中 MINIO_ROOT_USER/MINIO_ROOT_PASSWORD 与运行实例一致"

# ---------- 资源探测 ----------
DB_EXISTS=0
if [[ "$(docker exec infra-postgres psql -U "$POSTGRES_USER" -tAc "SELECT 1 FROM pg_database WHERE datname='${PG_NAME}'")" == "1" ]]; then DB_EXISTS=1; fi
PG_ROLE_EXISTS=0
if [[ "$(docker exec infra-postgres psql -U "$POSTGRES_USER" -tAc "SELECT 1 FROM pg_roles WHERE rolname='${PG_NAME}'")" == "1" ]]; then PG_ROLE_EXISTS=1; fi
REDIS_USER_EXISTS=0
if docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning ACL USERS 2>/dev/null | grep -qxF "$PG_NAME"; then REDIS_USER_EXISTS=1; fi
MINIO_USER_EXISTS=0
if mc_in admin user info infra "$MINIO_USER" >/dev/null 2>&1; then MINIO_USER_EXISTS=1; fi
POLICY_EXISTS=0
if mc_in admin policy info infra "$POLICY_NAME" >/dev/null 2>&1; then POLICY_EXISTS=1; fi
BUCKET_EXISTS=0
if mc_in ls "infra/${BUCKET}" >/dev/null 2>&1; then BUCKET_EXISTS=1; fi
CRED_EXISTS=0
if [[ -f "$CRED_FILE" ]]; then CRED_EXISTS=1; fi

if [[ $DB_EXISTS -eq 0 && $PG_ROLE_EXISTS -eq 0 && $REDIS_USER_EXISTS -eq 0 \
      && $MINIO_USER_EXISTS -eq 0 && $POLICY_EXISTS -eq 0 && $BUCKET_EXISTS -eq 0 && $CRED_EXISTS -eq 0 ]]; then
  die "未发现业务 ${NAME} 的任何开通记录，无需删除"
fi

# ---------- 交互式确认（-f 跳过）----------
if [[ $FORCE -ne 1 ]]; then
  echo
  echo "即将删除业务 ${NAME} 的以下资源（不存在项自动跳过）："
  [[ $BUCKET_EXISTS -eq 1 ]]     && echo "  - MinIO 桶 ${BUCKET}（含其中全部对象！）"
  [[ $MINIO_USER_EXISTS -eq 1 ]] && echo "  - MinIO 服务账号 ${MINIO_USER}"
  [[ $POLICY_EXISTS -eq 1 ]]     && echo "  - MinIO 策略 ${POLICY_NAME}"
  [[ $REDIS_USER_EXISTS -eq 1 ]] && echo "  - Redis ACL 用户 ${PG_NAME}（前缀 key 默认保留）"
  [[ $DB_EXISTS -eq 1 ]]         && echo "  - PostgreSQL 库 ${PG_NAME}（含其中全部数据！）"
  [[ $PG_ROLE_EXISTS -eq 1 ]]    && echo "  - PostgreSQL 账号 ${PG_NAME}"
  [[ $CRED_EXISTS -eq 1 ]]       && echo "  - 凭据文件 ${CRED_FILE}"
  echo
  printf "此操作不可逆。输入服务名 %s 确认删除（其他任意输入取消）：" "$NAME"
  read -r confirm
  confirm="${confirm#$'\xef\xbb\xbf'}"   # 容忍 Windows PowerShell 管道附加的 UTF-8 BOM
  confirm="${confirm%$'\r'}"             # 容忍 CRLF 行尾
  [[ "$confirm" == "$NAME" ]] || die "输入与服务名不一致，已取消"
fi

# ---------- MinIO ----------
log "MinIO: 拆除 ${MINIO_USER} / ${POLICY_NAME} / 桶 ${BUCKET}"
if [[ $MINIO_USER_EXISTS -eq 1 ]]; then
  mc_in admin user rm infra "$MINIO_USER" >/dev/null
  echo "  已删除服务账号 ${MINIO_USER}（策略自动解绑）"
fi
if [[ $POLICY_EXISTS -eq 1 ]]; then
  mc_in admin policy rm infra "$POLICY_NAME" >/dev/null
  echo "  已删除策略 ${POLICY_NAME}"
fi
if [[ $BUCKET_EXISTS -eq 1 ]]; then
  mc_in rb --force "infra/${BUCKET}" >/dev/null
  echo "  已删除桶 ${BUCKET} 及其全部对象"
fi

# ---------- Redis ----------
log "Redis: 拆除 ACL 用户 ${PG_NAME}"
if [[ $REDIS_USER_EXISTS -eq 1 ]]; then
  docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning ACL DELUSER "$PG_NAME" >/dev/null
  docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning ACL SAVE >/dev/null
  echo "  已删除 ACL 用户 ${PG_NAME}"
fi

# ---------- PostgreSQL ----------
log "PostgreSQL: 拆除库 ${PG_NAME} 与账号 ${PG_NAME}"
if [[ $DB_EXISTS -eq 1 ]]; then
  # 专属账号拥有库内业务对象；直接整体删库即可，无需逐对象 DROP OWNED。
  # WITH (FORCE) 断开活动连接后删库（PG13+）。
  docker exec -i infra-postgres psql -U "$POSTGRES_USER" \
    -v ON_ERROR_STOP=1 -v db_name="$PG_NAME" <<'SQL' >/dev/null
SELECT format('DROP DATABASE %I WITH (FORCE)', :'db_name') \gexec
SQL
  echo "  已删除库 ${PG_NAME}"
fi
if [[ $PG_ROLE_EXISTS -eq 1 ]]; then
  docker exec -i infra-postgres psql -U "$POSTGRES_USER" \
    -v ON_ERROR_STOP=1 -v app_role="$PG_NAME" <<'SQL' >/dev/null
SELECT format('DROP ROLE %I', :'app_role') \gexec
SQL
  echo "  已删除账号 ${PG_NAME}"
fi

# ---------- 凭据文件 ----------
if [[ $CRED_EXISTS -eq 1 ]]; then
  rm -f "$CRED_FILE"
  echo "  已删除凭据文件 ${CRED_FILE}"
fi

log "业务 ${NAME} 已全部拆除"
echo
echo "提示：Redis 中 ${PG_NAME}:* 前缀的 key 默认保留。如需清理，用管理账号执行："
echo "  docker exec -it infra-redis redis-cli -a '<.env 中的 REDIS_PASSWORD>'"
echo "  然后循环：SCAN 0 MATCH ${PG_NAME}:* COUNT 1000 → UNLINK <返回的 key>"
