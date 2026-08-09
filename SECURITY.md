# 安全策略 / Security Policy

## 支持范围

安全修复只针对最新发布版本。部署者应固定并定期审核实际使用的容器镜像版本，维护异机备份，
并在升级前验证恢复流程。

本项目的目标环境是单机、小团队和彼此可信的业务。PostgreSQL 数据库、Redis ACL 与 MinIO
桶策略属于逻辑隔离，不构成面对恶意租户的强安全边界，也不提供高可用或跨主机传输加密。

## 报告漏洞

请不要为尚未修复的漏洞创建公开 Issue。公共仓库建立后，请优先使用 GitHub 仓库 Security
页面的 **Report a vulnerability** 私密报告功能，并包含：

- 受影响版本与组件；
- 可复现步骤和最小验证命令；
- 可能影响的数据或权限边界；
- 已知的缓解措施（如有）。

维护者确认并准备修复后，再协调披露时间。请勿在未经授权的生产实例上进行测试。

## Security scope

Only the latest release receives security fixes. Do not open a public issue for an unpatched
vulnerability. Once the public repository is available, use GitHub's private vulnerability
reporting flow and include the affected version, reproduction steps, impact, and mitigations.
