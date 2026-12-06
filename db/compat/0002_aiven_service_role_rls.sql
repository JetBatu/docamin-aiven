-- ============================================================================
-- 0002_aiven_service_role_rls.sql — Aiven service_role RLS Bypass Policies
-- Since Aiven PostgreSQL does not allow BYPASSRLS, grant service_role an
-- explicit blanket ALL policy on every RLS-enabled table in public that does
-- not already have one.
-- ============================================================================
DO $$
DECLARE
  tbl record;
  pol_name text;
BEGIN
  FOR tbl IN
    SELECT c.relname AS table_name
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relkind = 'r'
      AND c.relrowsecurity = true
      AND NOT EXISTS (
        SELECT 1
        FROM pg_policies p
        WHERE p.schemaname = 'public'
          AND p.tablename = c.relname
          AND p.cmd = 'ALL'
          AND 'service_role' = ANY(p.roles)
          AND p.qual = 'true'
      )
    ORDER BY c.relname
  LOOP
    pol_name := tbl.table_name || '_aiven_service_role_all';
    IF NOT EXISTS (
      SELECT 1 FROM pg_policies
      WHERE schemaname = 'public'
        AND tablename = tbl.table_name
        AND policyname = pol_name
    ) THEN
      EXECUTE format(
        'CREATE POLICY %I ON public.%I FOR ALL TO service_role USING (true) WITH CHECK (true);',
        pol_name,
        tbl.table_name
      );
    END IF;
  END LOOP;
END
$$;
