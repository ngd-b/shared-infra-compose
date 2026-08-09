\set ON_ERROR_STOP on

-- 必需变量（由 provision.sh 传入）：
--   db_name  专属数据库名
--   app_role 专属业务角色

BEGIN;

-- 业务角色不得携带旧实例迁入的高权限属性或角色成员关系；密码保持不变。
SELECT format(
  'ALTER ROLE %I NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 50',
  :'app_role'
)
\gexec

SELECT format('REVOKE %I FROM %I', granted.rolname, member.rolname)
FROM pg_auth_members m
JOIN pg_roles granted ON granted.oid = m.roleid
JOIN pg_roles member ON member.oid = m.member
WHERE granted.rolname = :'app_role' OR member.rolname = :'app_role'
\gexec

ALTER DATABASE :"db_name" OWNER TO :"app_role";
ALTER SCHEMA public OWNER TO :"app_role";

-- 表、分区表、视图、物化视图和外部表；索引及表的行类型会随表自动变更。
SELECT format(
  'ALTER %s %I.%I OWNER TO %I',
  CASE c.relkind
    WHEN 'v' THEN 'VIEW'
    WHEN 'm' THEN 'MATERIALIZED VIEW'
    WHEN 'f' THEN 'FOREIGN TABLE'
    ELSE 'TABLE'
  END,
  n.nspname, c.relname, :'app_role'
)
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
  AND NOT EXISTS (
    SELECT 1 FROM pg_depend d
    WHERE d.classid = 'pg_class'::regclass
      AND d.objid = c.oid
      AND d.deptype = 'e'
  )
\gexec

SELECT format(
  'ALTER SEQUENCE %I.%I OWNER TO %I',
  n.nspname, c.relname, :'app_role'
)
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relkind = 'S'
  AND NOT EXISTS (
    SELECT 1 FROM pg_depend d
    WHERE d.classid = 'pg_class'::regclass
      AND d.objid = c.oid
      AND d.deptype = 'e'
  )
\gexec

-- 独立枚举、域和复合类型；排除表自动生成的行类型及扩展成员。
SELECT format(
  'ALTER TYPE %I.%I OWNER TO %I',
  n.nspname, t.typname, :'app_role'
)
FROM pg_type t
JOIN pg_namespace n ON n.oid = t.typnamespace
LEFT JOIN pg_class c ON c.oid = t.typrelid
WHERE n.nspname = 'public'
  AND (t.typtype IN ('e', 'd') OR (t.typtype = 'c' AND c.relkind = 'c'))
  AND NOT EXISTS (
    SELECT 1 FROM pg_depend d
    WHERE d.classid = 'pg_type'::regclass
      AND d.objid = t.oid
      AND d.deptype = 'e'
  )
\gexec

-- 业务自建函数、窗口函数、存储过程和聚合；扩展成员仍由扩展管理。
SELECT format(
  'ALTER %s %I.%I(%s) OWNER TO %I',
  CASE p.prokind
    WHEN 'p' THEN 'PROCEDURE'
    WHEN 'a' THEN 'AGGREGATE'
    ELSE 'FUNCTION'
  END,
  n.nspname, p.proname, pg_get_function_identity_arguments(p.oid), :'app_role'
)
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.prokind IN ('f', 'p', 'a', 'w')
  AND NOT EXISTS (
    SELECT 1 FROM pg_depend d
    WHERE d.classid = 'pg_proc'::regclass
      AND d.objid = p.oid
      AND d.deptype = 'e'
  )
\gexec

-- GRANT 兼顾仍由扩展拥有的 public 对象；默认权限覆盖管理员以后创建的对象。
GRANT CONNECT ON DATABASE :"db_name" TO :"app_role";
REVOKE CONNECT ON DATABASE :"db_name" FROM PUBLIC;
GRANT ALL ON SCHEMA public TO :"app_role";
GRANT ALL ON ALL TABLES IN SCHEMA public TO :"app_role";
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO :"app_role";
GRANT ALL ON ALL FUNCTIONS IN SCHEMA public TO :"app_role";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO :"app_role";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO :"app_role";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO :"app_role";

COMMIT;
