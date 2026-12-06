# Docamin Aiven PostgreSQL Migration & Operations Runbook

> **TR Özet:** Bu doküman, Docamin PostgreSQL şemasının Aiven for PostgreSQL 17 üzerinde çalıştırılması, PgBouncer `transaction` modu kuralları, Faz 2 veri göçü ve geri alma (PITR) prosedürlerini kapsar.
> **EN Summary:** Operational runbook for running Docamin on Aiven for PostgreSQL 17, covering dual connections, PgBouncer transaction pooling, Phase 2 data migration, and PITR rollback.

## 1. Connection Strings & TLS
- `DIRECT_DATABASE_URL` (non-pooled port, `avnadmin`): Used **only** by `scripts/migrate.mjs` and `scripts/verify-catalog.mjs` (advisory locks & DDL).
- `POOLED_DATABASE_URL` (PgBouncer `transaction` pool port, `docamin_app`): Used by the application and `scripts/verify-rls-runtime.mjs`.
- **TLS:** Production/CI must use `sslmode=verify-full` with the Aiven Project CA certificate (`AIVEN_CA_CERT_PATH=./ca.pem`). Minimum allowed is `sslmode=require`.

## 2. PgBouncer `pool_mode=transaction` Rules
Every application request **must** wrap its queries in `BEGIN ... COMMIT` and use `SET LOCAL` (never plain `SET`):

```sql
BEGIN;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"sub":"<uuid>","role":"authenticated","email":"user@example.com"}';
-- application queries here
COMMIT;
```

- **Prepared Statements:** Disable named prepared statements in PgBouncer transaction mode (or use protocol-level unnamed statements).

## 3. Phase 2: Production Data Migration
### Option A: Short-Downtime (`pg_dump` + `fk-order.mjs`)
1. Put application in maintenance mode.
2. Export data from Supabase:
   ```bash
   pg_dump "$SUPABASE_DB_URL" --data-only --no-owner --no-privileges --schema=public -f data.sql
   ```
3. Restore to Aiven via `DIRECT_DATABASE_URL` (in FK order using `fk-order.mjs` if restoring per-table), then run `setval()` on all sequences.
4. Verify row counts and checksums against source.

### Option B: Near-Zero-Downtime (`aiven_extras` Logical Replication)
1. Enable `aiven_extras` logical replication subscription on Aiven pointing to Supabase publisher.
2. Wait for initial snapshot + WAL sync lag = 0.
3. Cut over application `POOLED_DATABASE_URL` to Aiven and drop subscription.

## 4. Rollback & Observability
- **PITR:** Aiven Business/Premium plans support Point-in-Time Recovery; Startup plans support daily backups.
- **Observability:** Query `pg_stat_statements` for slow queries (`log_min_duration_statement = 1000` is enabled) and `SHOW POOLS;` on PgBouncer admin console.
