# common-infra

[中文](README.md)

A production-minded, single-node shared data stack for independent developers and small teams.
It runs PostgreSQL 16, Redis 7, and MinIO with Docker Compose, then provisions isolated
credentials for each application with one command.

```mermaid
flowchart LR
  P[provision.sh] --> C[Per-app credentials]
  C --> A[Application A]
  C --> B[Application B]
  A --> N[infra-net]
  B --> N
  N --> PG[(PostgreSQL)]
  N --> R[(Redis)]
  N --> S[(MinIO / S3)]
```

## Why this project

A plain Compose file can start databases. `common-infra` also handles the operational layer:

- a dedicated PostgreSQL database and owner role per application;
- a Redis ACL user restricted to an application key prefix and Pub/Sub channel prefix;
- a MinIO service account and bucket-scoped policy;
- transactional provisioning with rollback, explicit deprovisioning, and legacy-data migration;
- loopback-only host ports, health checks, persistent volumes, and optional admin tools.

It is intended for several trusted applications sharing one server. It is not a high-availability
platform or a strong security boundary for mutually hostile tenants.

## Quick start

Requirements: Docker Engine, Docker Compose v2, and Bash.

```bash
# Generate .env with random passwords. Existing files are never overwritten.
bash setup.sh

docker compose up -d
docker compose ps
```

All published host ports bind to `127.0.0.1`. Applications on the same Docker host should join
the external `infra-net` network and use container DNS names.

## Provision an application

```bash
bash provision.sh my-app
```

Credentials are written to `.credentials/my-app.env` with mode `0600`. The resulting endpoints
use `infra-postgres:5432`, `infra-redis:6379`, and `infra-minio:9000` inside `infra-net`.

To permanently remove the application's database, role, bucket, service account, and ACL user:

```bash
bash deprovision.sh my-app
```

The command requires interactive confirmation unless `--force` is explicitly provided.

## Optional admin tools

```bash
docker compose -f compose.yaml -f compose.admin.yaml up -d
```

This adds pgAdmin and Redis Insight, also bound to loopback only. Login values are stored in
`.env`; use an SSH tunnel for remote administration.

## Migration

The `migrate/` toolkit can import PostgreSQL databases, a Redis snapshot, and MinIO objects from
legacy containers. Migration commands can overwrite destination data and therefore require an
explicit `MIGRATE` confirmation. Read [MIGRATION.md](MIGRATION.md) before using them.

## Security model

- PostgreSQL databases, Redis ACLs, and MinIO bucket policies provide logical separation for
  trusted applications, not hostile multi-tenant isolation.
- Traffic inside the Docker network is not encrypted by default.
- Named volumes are persistent storage, not backups.
- Root credentials must remain in this repository's local `.env` and must never be given to an
  application.

See [SECURITY.md](SECURITY.md) for reporting vulnerabilities and [CONTRIBUTING.md](CONTRIBUTING.md)
for contribution guidelines.

## License

The repository's own code is licensed under the MIT License. The container images and bundled
services use their own licenses; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
