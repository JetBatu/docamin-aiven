# Docamin — Aiven for PostgreSQL 17 Migration

> **TR Özet:** `JetBatu/docamin` PostgreSQL şemasının Aiven for PostgreSQL 17'ye %100 uyumlu, deterministik, doğrulanabilir göçü ve Terraform/CI altyapısı.
> **EN Summary:** 100% compatible, deterministic, and verifiable migration of the `JetBatu/docamin` PostgreSQL 17 schema to Aiven for PostgreSQL, with Terraform IaC and GitHub Actions CI/CD.

## Architecture

| Component | Role / Port | Purpose |
|---|---|---|
| `DIRECT_DATABASE_URL` | `avnadmin` (direct PG port) | Migrations (`migrate.mjs`), advisory locks, catalog verification (`verify-catalog.mjs`) |
| `POOLED_DATABASE_URL` | `docamin_app` (`NOINHERIT`, PgBouncer `transaction` port) | Application traffic & RLS runtime verification (`verify-rls-runtime.mjs`) |
| `db/extensions/` | `avnadmin` | `extensions` schema + `pgcrypto`, `pg_trgm`, `uuid-ossp` |
| `db/roles/` | `avnadmin` | `anon`, `authenticated`, `service_role` (`NOLOGIN`) + `docamin_app` grants |
| `db/compat/` | `avnadmin` | `auth.*` / `storage.*` shim (`0001`) + `service_role` RLS policies (`0002`) |
| `db/migrations/` | `avnadmin` | Deterministically transformed `0001_baseline_aiven.sql` |
| `db/seed/` | `service_role` | Deterministically extracted `0001_seed.sql` |

## Local Verification (Docker PostgreSQL 17)

```bash
npm ci
npm run check:migrations
npm run verify:catalog
npm run verify:rls
```

## Documentation
- [Operations Runbook](docs/RUNBOOK.md)
- [ADR 0001: Aiven Target](docs/ADR/0001-aiven-target.md)
- [Auth Dependency Matrix](docs/migration/auth-dependency-matrix.md)
