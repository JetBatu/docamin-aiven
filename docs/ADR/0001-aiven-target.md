# ADR 0001: Migrating Docamin PostgreSQL Schema to Aiven for PostgreSQL 17

- **Status:** Accepted
- **Date:** 2026-12-06
- **Source:** `JetBatu/docamin` (`ebce7dc3009a54854aa7ee799bf8e974033bfb9e`)

## Context
Docamin's PostgreSQL 17.12 baseline (`supabase/migrations/0001_baseline.sql`) relies on Supabase-managed primitives (`auth.users`, `auth.uid()`, `storage.objects`, `pgcrypto`, `pg_trgm`, `uuid-ossp`, and `service_role` bypassing RLS). Aiven for PostgreSQL does not provide `superuser` or `BYPASSRLS`.

## Decisions
1. **Role Separation (`avnadmin` vs `docamin_app`):**
   - `avnadmin` owns tables and runs DDL/migrations via `DIRECT_DATABASE_URL`.
   - `docamin_app` (`LOGIN NOINHERIT`) handles application traffic via `POOLED_DATABASE_URL` (PgBouncer `transaction` mode) and assumes `anon`/`authenticated`/`service_role` per-transaction via `SET LOCAL ROLE`.
2. **No `BYPASSRLS` → Explicit `service_role` Policies:**
   - `db/compat/0002_aiven_service_role_rls.sql` idempotently adds `<table_name>_aiven_service_role_all` (`FOR ALL TO service_role USING (true) WITH CHECK (true)`) on every RLS-enabled table in `public` that lacks one.
   - Seed `INSERT`s are extracted to `db/seed/0001_seed.sql` and executed with `SET LOCAL ROLE service_role;` so `FORCE ROW LEVEL SECURITY` tables can be seeded without `BYPASSRLS`.
3. **Minimal `auth.*` & `storage.*` Compatibility Shim:**
   - `db/compat/0001_auth_shim.sql` provides `auth.users` (with `REVOKE ALL` from `PUBLIC, anon, authenticated`), crash-safe `auth.uid()`/`auth.role()`/`auth.jwt()`/`auth.email()`, and a minimal `storage` stub (`storage.buckets`, `storage.objects`, `storage.foldername()`) so existing `storage.objects` policies apply cleanly. Object storage itself is out of scope for DB migration.
4. **Extensions Schema:**
   - `extensions.digest(...)` is used in the baseline; `db/extensions/0001_extensions.sql` installs `pgcrypto`, `pg_trgm`, and `uuid-ossp` into `extensions` and grants `USAGE` to `anon, authenticated, service_role, docamin_app`.
