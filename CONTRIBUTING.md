# 贡献指南 / Contributing

感谢你改进 common-infra。提交改动前，请先说明使用场景，尤其是涉及数据迁移、权限模型、
镜像升级或破坏兼容性的变更。

## 本地检查

```bash
bash -n setup.sh provision.sh deprovision.sh migrate/migrate.sh

# 在临时目录测试 setup.sh，避免覆盖自己的 .env
tmp_dir=$(mktemp -d)/common-infra
bash .opensource/export-public.sh "$tmp_dir"
(cd "$tmp_dir" && bash setup.sh && docker compose config --quiet)
```

提交前还应运行：

```bash
git diff --check
```

## 变更要求

- 禁止提交 `.env`、业务凭据、迁移 dump、真实服务器地址或访问令牌。
- 改动 `provision.sh` / `deprovision.sh` 时，应同时验证成功、重复执行、部分失败回滚和不存在资源等路径。
- Redis 权限采用共享实例逻辑隔离。增加命令权限时必须分析是否能读取全局状态、绕过 key 前缀或影响其他业务。
- 迁移和删除操作必须默认要求人工确认；自动化跳过确认必须使用显式参数。
- 镜像升级需在 CHANGELOG 中写明数据兼容性、许可证变化和存量部署操作。
- 面向用户的新增功能至少补充中文文档；英文入口和关键安全说明应同步更新。

## Pull Request

PR 应保持范围单一，说明行为变化、验证方式、升级影响和回滚办法。安全漏洞请遵循
[SECURITY.md](SECURITY.md)，不要先提交公开 Issue 或 PR。
