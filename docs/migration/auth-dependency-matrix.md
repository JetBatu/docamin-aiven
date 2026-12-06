# Auth & External Schema Dependency Matrix

Generated from `JetBatu/docamin` (`ebce7dc3009a54854aa7ee799bf8e974033bfb9e`) `supabase/migrations/0001_baseline.sql`.

## 1. `auth.*` Dependencies

| Object / Function | Usage in `0001_baseline.sql` | Aiven Compatibility Strategy |
|---|---|---|
| `auth.users` | Foreign key `dm_document_acl_subject_user_id_fkey` (`REFERENCES auth.users(id) ON DELETE CASCADE`) and `SELECT email FROM auth.users WHERE id = auth.uid()` | Provided by `db/compat/0001_auth_shim.sql` as a minimal table (`id`, `email`, `role`, `raw_app_meta_data`, `raw_user_meta_data`, `created_at`, `updated_at`, `deleted_at`) with `REVOKE ALL ON TABLE auth.users FROM PUBLIC, anon, authenticated`. |
| `auth.uid()` | Used in RLS policies and `SECURITY DEFINER` functions | Implemented as `STABLE PARALLEL SAFE` with `SET search_path = pg_catalog`, reading `request.jwt.claim.sub` or `request.jwt.claims->>'sub'` with `NULLIF(..., '')` to prevent empty-string UUID cast errors. |
| `auth.role()` | Used in RLS policies | Implemented as `STABLE PARALLEL SAFE` with `SET search_path = pg_catalog`, returning `NULLIF(current_setting('request.jwt.claim.role', true), '')` or `request.jwt.claims->>'role'` or `NULLIF(current_user, 'none')`. |
| `auth.jwt()` | Used in RLS policies | Implemented as `STABLE PARALLEL SAFE` with `SET search_path = pg_catalog`, returning `COALESCE(NULLIF(current_setting('request.jwt.claims', true), '')::jsonb, '{}'::jsonb)`. |
| `auth.email()` | Standard Supabase helper | Implemented as `STABLE PARALLEL SAFE` with `SET search_path = pg_catalog`, returning `auth.jwt()->>'email'`. |

## 2. `storage.*` Dependencies

| Object / Function | Usage in `0001_baseline.sql` | Aiven Compatibility Strategy |
|---|---|---|
| `storage.objects` | RLS policies (`CREATE POLICY dm_storage_select ON storage.objects ...`) | Minimal `storage` schema stub (`storage.buckets`, `storage.objects`, `storage.foldername(text)`) created in `db/compat/0001_auth_shim.sql` so baseline DDL applies cleanly. Object storage itself is out of scope for DB migration (Phase 2 / S3-compatible). |
| `storage.buckets` | Referenced in storage policies | Minimal stub table in `storage` schema. |
| `storage.foldername(text)` | Referenced in storage policies | Minimal stub function `string_to_array(name, '/')` in `storage` schema. |

## 3. `extensions.*` Dependencies

| Object / Function | Usage in `0001_baseline.sql` | Aiven Compatibility Strategy |
|---|---|---|
| `extensions.digest(...)` | Schema-qualified call to `pgcrypto` `digest()` | `CREATE SCHEMA IF NOT EXISTS extensions;` and `CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;` in `db/extensions/0001_extensions.sql`, plus `GRANT USAGE ON SCHEMA extensions TO anon, authenticated, service_role, docamin_app;`. |

## 4. Unused Supabase Extensions (0 occurrences in `0001_baseline.sql`)
- `pg_net` (`net.*`): 0 occurrences
- `vault` (`vault.*`): 0 occurrences
- `supabase_realtime` (`realtime.*`, `PUBLICATION`): 0 occurrences
- `pg_cron` (`cron.*`): 0 occurrences
- `EVENT TRIGGER`: 0 occurrences
