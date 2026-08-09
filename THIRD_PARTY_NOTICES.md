# 第三方软件说明 / Third-Party Notices

common-infra 自身的脚本、Compose 配置和文档采用 MIT License。Compose 引用的容器镜像和
其中的软件不是本项目的一部分，适用各自的许可证。部署、再分发或修改镜像前，应以实际拉取
版本中的许可证文件为准。

| 组件 | 当前 Compose 引用 | 许可证说明 |
|---|---|---|
| PostgreSQL | `postgres:16-alpine` | PostgreSQL License，见 <https://www.postgresql.org/about/licence/> |
| Redis | `redis:7-alpine` | 许可证随小版本变化：7.2.x 及以前为 BSD-3-Clause；7.4.x–7.8.x 为 RSALv2/SSPLv1。见 <https://redis.io/legal/licenses/> |
| MinIO Server | `minio/minio:RELEASE.2025-09-07T16-13-09Z` | GNU AGPLv3，见对应版本的 <https://github.com/minio/minio/blob/RELEASE.2025-09-07T16-13-09Z/LICENSE> |
| pgAdmin | `dpage/pgadmin4:latest` | 见 <https://www.pgadmin.org/licence/> |
| Redis Insight | `redis/redisinsight:latest` | 社区使用条款见 <https://redis.io/legal/licenses/> |

`*-alpine` 镜像还包含 Alpine Linux 及其软件包，各软件包保留自己的许可证。本文件用于提示
依赖边界，不替代完整的软件物料清单或法律意见。

发布公共版本前应将所有浮动镜像标签固定到经测试的小版本或 digest，并在升级时重新审核许可。
