-- ============================================================
-- PostgreSQL 初始化脚本
-- 仅在数据卷【首次创建】时执行（已有数据则跳过）
-- 文件名按字典序执行：01-xxx.sql, 02-xxx.sql ...
-- ============================================================

-- 默认库仅供管理：禁止普通用户连入（业务请用 provision.sh 开独立库）
-- 注：库名在 pg_database 中对所有人可见属正常现象，但无权连接、更无权读写
-- quote_ident 保证库名含连字符等特殊字符时依然合法
SELECT 'REVOKE CONNECT ON DATABASE ' || quote_ident(current_database()) || ' FROM PUBLIC' AS revoke_sql \gexec

-- 业务库和账号统一使用 provision.sh 创建。业务账号会成为专属数据库与业务对象 owner，
-- 从而既能读写数据，也能安全执行 Prisma 等 schema migration；不要让业务使用 postgres。

SELECT 'common-infra postgres initialized' AS status;
