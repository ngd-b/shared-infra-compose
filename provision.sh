#!/usr/bin/env bash
# ============================================================
# 一键为业务开通三层专属凭据（数据库 / 缓存 / 对象存储）
#
# 用法：
#   bash provision.sh <服务名>
#   bash provision.sh <服务名> --repair-postgres  # 修复存量业务的 PG 所有权/授权
#   服务名规则：3–63 位，小写字母开头、字母或数字结尾，仅含小写字母/数字/短横线
#   （与 MinIO 桶命名规则对齐，如 app-one）
#
# 效果（以服务名 app-one 为例）：
#   PostgreSQL  数据库 app_one + 账号 app_one（仅能访问自己的库）
#   Redis       ACL 用户 app_one（仅 app_one:* 前缀，禁用 flush/config 等危险命令）
#   MinIO       桶 app-one + 服务账号 app_one_svc（策略限定只能访问该桶）
#
# 接管模式：数据库已存在但账号不存在时（如 migrate.sh 迁移后的同名库），
#   自动创建账号并接管数据库及 public schema 内的业务对象，支持 Prisma 等工具执行 DDL。
# 失败回滚：本次运行内创建的资源在任一步失败时自动反向清理，可直接重跑。
#
# 凭据保存到 .credentials/<服务名>.env（已 gitignore，权限 600），终端只提示文件路径
# ============================================================
set -Eeuo pipefail
cd "$(dirname "$0")"

# 后续生成的业务凭据默认仅当前用户可读；不依赖调用者的 umask。
umask 077

# Git Bash (Windows) 下禁用 MSYS 路径转换，避免 /tmp/xxx 等参数被转成 C:/Users/.../Temp
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

usage() {
  echo "用法: bash provision.sh <服务名> [--repair-postgres]"
  echo "  服务名：3–63 位，小写字母开头、字母或数字结尾，仅含小写字母/数字/短横线，如 app-one"
  exit 1
}

NAME="${1:-}"
[[ -n "$NAME" ]] || usage
MODE="${2:-provision}"
[[ $# -le 2 ]] || usage
[[ "$MODE" == "provision" || "$MODE" == "--repair-postgres" ]] || usage
# 与 MinIO 桶命名规则对齐（3–63 位、字母数字结尾），避免库建好后桶名非法留下半成品
[[ "$NAME" =~ ^[a-z][a-z0-9-]{1,61}[a-z0-9]$ ]] || { echo "✗ 服务名不合法：3–63 位，小写字母开头、字母或数字结尾，仅含小写字母/数字/短横线"; exit 1; }

[[ -f .env ]] || { echo "✗ 未找到 .env"; exit 1; }
set -a; source .env; set +a

PG_NAME="${NAME//-/_}"            # PG 库名/账号（下划线）
BUCKET="$NAME"                    # MinIO 桶名
MINIO_USER="${PG_NAME}_svc"       # MinIO 服务账号
POLICY_NAME="${PG_NAME}_policy"   # MinIO 策略名

log()  { echo -e "\n\033[1;36m==> $*\033[0m"; }
warn() { echo -e "\033[1;33m[!] $*\033[0m" >&2; }
die()  { echo -e "\033[1;31m✗ $*\033[0m" >&2; exit 1; }

# 生成 32 位字母数字密码（URL 安全，无需转义）。固定 C locale，避免 macOS
# 在 UTF-8 locale 下读取随机字节时报 "Illegal byte sequence" 并产出空密码。
gen_pass() {
  local value
  value=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 32 || true)
  [[ ${#value} -eq 32 ]] || die "无法生成安全随机密码"
  printf '%s' "$value"
}

# 直接使用 MinIO 容器内置的 mc（镜像自带，免拉取额外镜像）
mc_in() {
  docker exec -e "MC_HOST_infra=http://${MINIO_ROOT_USER}:${MINIO_ROOT_PASSWORD}@127.0.0.1:9000" infra-minio mc "$@"
}

container_running() {
  [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == "true" ]]
}

assign_postgres_ownership() {
  docker exec -i infra-postgres psql -U "$POSTGRES_USER" -d "$PG_NAME" \
    -v ON_ERROR_STOP=1 -q -v db_name="$PG_NAME" -v app_role="$PG_NAME" \
    < postgres/assign-business-owner.sql
}

# ---------- 前置检查：容器在跑 + 三层认证可用（避免把认证错误误判成「资源已存在」）----------
container_running infra-postgres || die "容器 infra-postgres 未运行：先执行 docker compose up -d"
docker exec infra-postgres psql -U "$POSTGRES_USER" -q -c "SELECT 1" >/dev/null 2>&1 \
  || die "PostgreSQL 管理连接失败（容器健康检查异常？）"

if [[ "$MODE" == "--repair-postgres" ]]; then
  [[ "$(docker exec infra-postgres psql -U "$POSTGRES_USER" -tAc "SELECT 1 FROM pg_database WHERE datname='${PG_NAME}'")" == "1" ]] \
    || die "数据库 ${PG_NAME} 不存在，无法修复"
  [[ "$(docker exec infra-postgres psql -U "$POSTGRES_USER" -tAc "SELECT 1 FROM pg_roles WHERE rolname='${PG_NAME}'")" == "1" ]] \
    || die "账号 ${PG_NAME} 不存在，无法修复；请先执行正常开通流程"
  log "PostgreSQL: 修复 ${PG_NAME} 的数据库、schema 与业务对象所有权"
  assign_postgres_ownership
  log "PostgreSQL 所有权、授权与角色隔离修复完成（未修改密码，未操作 Redis / MinIO）"
  exit 0
fi

for c in infra-redis infra-minio; do
  container_running "$c" || die "容器 $c 未运行：先执行 docker compose up -d"
done
[[ "$(docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning PING 2>/dev/null)" == "PONG" ]] \
  || die "Redis 认证失败：请确认 .env 中 REDIS_PASSWORD 与运行实例一致（修改过密码需先重建 redis 容器）"

mc_in admin info infra >/dev/null 2>&1 \
  || die "MinIO root 认证失败：请确认 .env 中 MINIO_ROOT_USER/MINIO_ROOT_PASSWORD 与运行实例一致"

# ---------- 存在性检查 ----------
DB_EXISTS=0
if [[ "$(docker exec infra-postgres psql -U "$POSTGRES_USER" -tAc "SELECT 1 FROM pg_database WHERE datname='${PG_NAME}'")" == "1" ]]; then DB_EXISTS=1; fi
PG_ROLE_EXISTS=0
if [[ "$(docker exec infra-postgres psql -U "$POSTGRES_USER" -tAc "SELECT 1 FROM pg_roles WHERE rolname='${PG_NAME}'")" == "1" ]]; then PG_ROLE_EXISTS=1; fi
REDIS_USER_EXISTS=0
if docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning ACL USERS 2>/dev/null | grep -qxF "$PG_NAME"; then REDIS_USER_EXISTS=1; fi
MINIO_USER_EXISTS=0
if mc_in admin user info infra "$MINIO_USER" >/dev/null 2>&1; then MINIO_USER_EXISTS=1; fi

if [[ $DB_EXISTS -eq 1 && $PG_ROLE_EXISTS -eq 1 ]]; then
  die "业务 ${NAME} 已完整开通（PostgreSQL 库与账号均在）。如需重建：先按 DEPLOY.md「推倒重来」清理，再重跑。"
fi
if [[ $DB_EXISTS -eq 0 && $PG_ROLE_EXISTS -eq 1 ]]; then
  die "检测到异常状态：账号 ${PG_NAME} 存在但数据库 ${PG_NAME} 不存在。请按 DEPLOY.md「推倒重来」清理后重跑。"
fi
[[ $REDIS_USER_EXISTS -eq 1 ]] && die "Redis 用户 ${PG_NAME} 已存在（无法安全重置其密码）。如需重建：先按 DEPLOY.md「推倒重来」清理，再重跑。"
[[ $MINIO_USER_EXISTS -eq 1 ]] && die "MinIO 用户 ${MINIO_USER} 已存在。如需重建：先按 DEPLOY.md「推倒重来」清理，再重跑。"

# ---------- 失败回滚：只清理本次运行创建的资源 ----------
CREATED_DB=0 CREATED_PG_ROLE=0 CREATED_REDIS_USER=0 CREATED_BUCKET=0 CREATED_MINIO_USER=0 CREATED_POLICY=0
CRED_FILE=""
rollback() {
  warn "开通过程失败，回滚本次已创建的资源..."
  [[ -n "$CRED_FILE" ]] && rm -f -- "$CRED_FILE" >/dev/null 2>&1 || true
  [[ $CREATED_MINIO_USER -eq 1 ]] && mc_in admin user rm infra "$MINIO_USER" >/dev/null 2>&1 || true
  [[ $CREATED_POLICY -eq 1 ]]     && mc_in admin policy rm infra "$POLICY_NAME" >/dev/null 2>&1 || true
  [[ $CREATED_BUCKET -eq 1 ]]     && mc_in rb --force "infra/${BUCKET}" >/dev/null 2>&1 || true
  [[ $CREATED_REDIS_USER -eq 1 ]] && { docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning ACL DELUSER "$PG_NAME" >/dev/null 2>&1 || true
                                       docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning ACL SAVE >/dev/null 2>&1 || true; }
  if [[ $CREATED_PG_ROLE -eq 1 ]]; then
    if [[ $CREATED_DB -eq 1 ]]; then
      # 新库可整体删除；必须先删库再删其 owner 角色。
      docker exec -i infra-postgres psql -U "$POSTGRES_USER" \
        -v ON_ERROR_STOP=1 -v db_name="$PG_NAME" <<'SQL' >/dev/null 2>&1 || true
SELECT format('DROP DATABASE IF EXISTS %I WITH (FORCE)', :'db_name') \gexec
SQL
    elif [[ $DB_EXISTS -eq 1 ]]; then
      # 接管既有库失败时保留原数据，只撤销本次新角色获得的所有权与授权。
      # 该角色是本次刚创建的，反向 REASSIGN 范围明确；绝不从 postgres 批量转出。
      docker exec -i infra-postgres psql -U "$POSTGRES_USER" -d "$PG_NAME" \
        -v ON_ERROR_STOP=1 -v app_role="$PG_NAME" -v admin_role="$POSTGRES_USER" <<'SQL' >/dev/null 2>&1 || true
REASSIGN OWNED BY :"app_role" TO :"admin_role";
DROP OWNED BY :"app_role";
SQL
    fi
    docker exec -i infra-postgres psql -U "$POSTGRES_USER" \
      -v ON_ERROR_STOP=1 -v app_role="$PG_NAME" <<'SQL' >/dev/null 2>&1 || true
SELECT format('DROP ROLE IF EXISTS %I', :'app_role') \gexec
SQL
  fi
  die "开通失败并已回滚，可直接重跑。"
}
PG_PASS=$(gen_pass)
REDIS_PASS=$(gen_pass)
MINIO_PASS=$(gen_pass)
trap rollback ERR

# ---------- PostgreSQL ----------
docker exec -i infra-postgres psql -U "$POSTGRES_USER" \
  -v ON_ERROR_STOP=1 -v app_role="$PG_NAME" -v app_pass="$PG_PASS" <<'SQL' >/dev/null
SELECT format(
  'CREATE ROLE %I LOGIN PASSWORD %L CONNECTION LIMIT 50',
  :'app_role', :'app_pass'
) \gexec
SQL
CREATED_PG_ROLE=1

if [[ $DB_EXISTS -eq 1 ]]; then
  log "PostgreSQL: 检测到既有库 ${PG_NAME}（迁移场景），创建账号并接管业务对象"
else
  log "PostgreSQL: 创建库 ${PG_NAME} 与账号 ${PG_NAME}"
  docker exec -i infra-postgres psql -U "$POSTGRES_USER" \
    -v ON_ERROR_STOP=1 -v db_name="$PG_NAME" -v app_role="$PG_NAME" <<'SQL' >/dev/null
SELECT format('CREATE DATABASE %I OWNER %I', :'db_name', :'app_role') \gexec
SQL
  CREATED_DB=1
fi

# 权限与对象所有权一次到位（正常开通与存量修复共用同一份 SQL）：
# - 禁止其他普通用户连入本库（超级用户不受限）
# - 业务账号拥有专属数据库、public schema 及其中非扩展业务对象，可执行 Prisma 等 DDL
# - 扩展自带对象保持扩展所有权，仅补常规访问授权
# - ALTER DEFAULT PRIVILEGES 覆盖此后由 postgres 创建的对象
assign_postgres_ownership

# ---------- Redis：ACL 用户（前缀隔离 + 禁危险命令）----------
# 拒绝列表要点（+@all 涵盖 @admin 类，须逐类封死）：
# - slaveof/replicaof + psync/sync/replconf：封死「伪装副本执行 PSYNC ? -1 拖走全实例 RDB」
#   绕过（key 前缀只校验命令参数、不约束复制流，仅禁 slaveof/replicaof 不够）
# - slowlog：慢日志是全局结构、不受 key 前缀过滤，可读到其他租户命令的参数
# - swapdb：整实例 DB 互换，破坏全体业务数据完整性
# - client|list/client|kill：连接元数据泄露与踢连接；刻意保留 client|setname 等，不误伤客户端库建连
log "Redis: 创建 ACL 用户 ${PG_NAME}（仅 ${PG_NAME}:* 前缀）"
docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning \
  ACL SETUSER "$PG_NAME" on ">$REDIS_PASS" \
  "~${PG_NAME}:*" resetchannels "&${PG_NAME}:*" \
  +@all -flushall -flushdb -config -debug -shutdown -acl \
  -keys -monitor -slaveof -replicaof -reset \
  -psync -sync -replconf -swapdb -slowlog \
  '-client|list' '-client|kill' >/dev/null
CREATED_REDIS_USER=1
docker exec infra-redis redis-cli -a "$REDIS_PASSWORD" --no-auth-warning ACL SAVE >/dev/null

# ---------- MinIO：桶 + 服务账号 + 桶专属策略 ----------
log "MinIO: 创建桶 ${BUCKET} 与服务账号 ${MINIO_USER}"
if ! mc_in ls "infra/${BUCKET}" >/dev/null 2>&1; then
  mc_in mb "infra/${BUCKET}" >/dev/null
  CREATED_BUCKET=1
fi
mc_in admin user add infra "$MINIO_USER" "$MINIO_PASS" >/dev/null
CREATED_MINIO_USER=1
POLICY_JSON="{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":[\"s3:*\"],\"Resource\":[\"arn:aws:s3:::${BUCKET}\",\"arn:aws:s3:::${BUCKET}/*\"]}]}"
docker exec -e POLICY_JSON="$POLICY_JSON" infra-minio \
  sh -c 'printf "%s" "$POLICY_JSON" > /tmp/policy.json'
# 策略名按服务独占；若为上次失败残留则重建以保证内容最新
mc_in admin policy create infra "$POLICY_NAME" /tmp/policy.json >/dev/null 2>&1 || {
  mc_in admin policy rm infra "$POLICY_NAME" >/dev/null 2>&1 || true
  mc_in admin policy create infra "$POLICY_NAME" /tmp/policy.json >/dev/null
}
CREATED_POLICY=1
mc_in admin policy attach infra "$POLICY_NAME" --user "$MINIO_USER" >/dev/null
docker exec infra-minio rm -f /tmp/policy.json

# ---------- 保存凭据 ----------
mkdir -p .credentials
chmod 700 .credentials
ENV_PREFIX=$(echo "$PG_NAME" | tr '[:lower:]' '[:upper:]')
CRED_FILE=".credentials/${NAME}.env"
cat > "$CRED_FILE" <<EOF
# 业务 ${NAME} 的专属凭据（由 provision.sh 生成）
# 容器网络内直接使用；端口仅绑定服务器回环，不支持跨主机直连

# PostgreSQL
${ENV_PREFIX}_DATABASE_URL=postgresql://${PG_NAME}:${PG_PASS}@infra-postgres:5432/${PG_NAME}

# Redis（key 必须以 ${PG_NAME}: 开头；危险命令已被禁用）
${ENV_PREFIX}_REDIS_URL=redis://${PG_NAME}:${REDIS_PASS}@infra-redis:6379

# MinIO（仅可访问桶 ${BUCKET}）
${ENV_PREFIX}_MINIO_ENDPOINT=infra-minio
${ENV_PREFIX}_MINIO_PORT=9000
${ENV_PREFIX}_MINIO_USE_SSL=false
${ENV_PREFIX}_MINIO_BUCKET=${BUCKET}
${ENV_PREFIX}_MINIO_ACCESS_KEY=${MINIO_USER}
${ENV_PREFIX}_MINIO_SECRET_KEY=${MINIO_PASS}
EOF
chmod 600 "$CRED_FILE"
trap - ERR

log "开通完成！凭据已保存到 ${CRED_FILE}（权限 600）"
echo "提示：执行 cat ${CRED_FILE} 查看，并把对应变量安全写入业务项目的 .env。"
