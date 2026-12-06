#!/usr/bin/env node
/**
 * Catalog Verifier & Snapshotter
 * Usage:
 *   node scripts/verify-catalog.mjs --capture db/generated/source-catalog.json
 *   node scripts/verify-catalog.mjs
 */
import fs from 'node:fs';
import path from 'node:path';
import pg from 'pg';

const { Client } = pg;
const captureIdx = process.argv.indexOf('--capture');
const capturePath = captureIdx !== -1 ? process.argv[captureIdx + 1] : null;
const dbUrl = process.env.DIRECT_DATABASE_URL || process.env.DATABASE_URL;

if (!dbUrl) {
  console.error('ERROR: DIRECT_DATABASE_URL (or DATABASE_URL) is not set.');
  process.exit(1);
}

function buildSslConfig(urlStr) {
  const caPath = process.env.AIVEN_CA_CERT_PATH || process.env.PGSSLROOTCERT;
  if (caPath && fs.existsSync(caPath)) {
    return { rejectUnauthorized: true, ca: fs.readFileSync(caPath, 'utf8') };
  }
  if (/sslmode=require|sslmode=verify-full/i.test(urlStr)) {
    return { rejectUnauthorized: false };
  }
  return false;
}

async function fetchCatalog(client) {
  const tablesRes = await client.query(`
    SELECT c.relname AS tablename, c.relrowsecurity AS rowsecurity
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relkind = 'r'
    ORDER BY c.relname
  `);

  const columnsRes = await client.query(`
    SELECT c.relname AS table_name, a.attname AS column_name,
           pg_catalog.format_type(a.atttypid, a.atttypmod) AS data_type,
           a.attnotnull AS not_null
    FROM pg_attribute a
    JOIN pg_class c ON c.oid = a.attrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relkind = 'r' AND a.attnum > 0 AND NOT a.attisdropped
    ORDER BY c.relname, a.attnum
  `);

  const policiesRes = await client.query(`
    SELECT tablename, policyname, permissive, roles::text[] AS roles, cmd
    FROM pg_policies
    WHERE schemaname = 'public'
    ORDER BY tablename, policyname
  `);

  const procsRes = await client.query(`
    SELECT p.proname, p.prosecdef, p.proconfig,
           pg_get_function_identity_arguments(p.oid) AS args
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND NOT EXISTS (
        SELECT 1 FROM pg_depend d
        WHERE d.objid = p.oid AND d.deptype = 'e'
      )
    ORDER BY p.proname, args
  `);

  const constraintsRes = await client.query(`
    SELECT c.relname AS table_name, con.conname AS constraint_name, con.contype
    FROM pg_constraint con
    JOIN pg_class c ON c.oid = con.conrelid
    JOIN pg_namespace n ON n.oid = con.connamespace
    WHERE n.nspname = 'public'
      AND con.contype <> 'n'
    ORDER BY c.relname, con.conname
  `);

  const indexesRes = await client.query(`
    SELECT tablename, indexname
    FROM pg_indexes
    WHERE schemaname = 'public'
    ORDER BY tablename, indexname
  `);

  const triggersRes = await client.query(`
    SELECT event_object_table AS table_name, trigger_name, event_manipulation
    FROM information_schema.triggers
    WHERE trigger_schema = 'public'
    ORDER BY event_object_table, trigger_name, event_manipulation
  `);

  const seedRes = await client.query(`SELECT count(*)::int AS cnt FROM public.dm_standards`);

  return {
    tables: tablesRes.rows,
    columns: columnsRes.rows,
    policies: policiesRes.rows,
    functions: procsRes.rows,
    constraints: constraintsRes.rows,
    indexes: indexesRes.rows,
    triggers: triggersRes.rows,
    dm_standards_count: seedRes.rows[0].cnt
  };
}

async function main() {
  const client = new Client({ connectionString: dbUrl, ssl: buildSslConfig(dbUrl) });
  await client.connect();
  try {
    const catalog = await fetchCatalog(client);

    if (capturePath) {
      fs.mkdirSync(path.dirname(path.resolve(capturePath)), { recursive: true });
      fs.writeFileSync(path.resolve(capturePath), JSON.stringify(catalog, null, 2) + '\n', 'utf8');
      console.log(`Captured source catalog to ${capturePath}`);
      return;
    }

    const allowlist = JSON.parse(fs.readFileSync(path.resolve('db/generated/diff-allowlist.json'), 'utf8'));
    const ignoredTables = new Set(allowlist.ignored_tables || []);
    const ignoredPolicySuffix = allowlist.ignored_policy_suffix || '_aiven_service_role_all';

    // 1. Threshold checks
    const dmAndRateTables = catalog.tables.filter(
      (t) => t.tablename.startsWith('dm_') || t.tablename === 'rate_limit_counters'
    );
    const nonRls = dmAndRateTables.filter((t) => !t.rowsecurity);
    const secDef = catalog.functions.filter((f) => f.prosecdef);
    const secDefNoSearchPath = secDef.filter(
      (f) => !f.proconfig || !f.proconfig.some((c) => c.startsWith('search_path='))
    );

    const checks = [
      ['RLS tables >= 34', dmAndRateTables.length >= 34 && nonRls.length === 0, `${dmAndRateTables.length} tables, ${nonRls.length} without RLS`],
      ['policies >= 80', catalog.policies.length >= 80, `${catalog.policies.length}`],
      ['SECURITY DEFINER >= 20', secDef.length >= 20, `${secDef.length}`],
      ['SECURITY DEFINER pinned search_path', secDefNoSearchPath.length === 0, `${secDefNoSearchPath.length} unpinned`],
      ['constraints >= 100', catalog.constraints.length >= 100, `${catalog.constraints.length}`],
      ['indexes >= 60', catalog.indexes.length >= 60, `${catalog.indexes.length}`],
      ['triggers >= 5', catalog.triggers.length >= 5, `${catalog.triggers.length}`],
      ['dm_standards seed >= 4', catalog.dm_standards_count >= 4, `${catalog.dm_standards_count}`]
    ];

    let failed = false;
    for (const [label, ok, detail] of checks) {
      console.log(`${ok ? 'PASS' : 'FAIL'}: ${label} (${detail})`);
      if (!ok) failed = true;
    }

    // 2. Canonical catalog diff against source-catalog.json
    const sourcePath = path.resolve('db/generated/source-catalog.json');
    if (!fs.existsSync(sourcePath)) {
      console.error('FAIL: db/generated/source-catalog.json not found.');
      process.exit(1);
    }
    const src = JSON.parse(fs.readFileSync(sourcePath, 'utf8'));

    const normalizeTables = (rows) => rows.filter((r) => !ignoredTables.has(r.tablename));
    const normalizePolicies = (rows) => rows.filter((r) => !r.policyname.endsWith(ignoredPolicySuffix));
    const normalizeCols = (rows) => rows.filter((r) => !ignoredTables.has(r.table_name));
    const normalizeCons = (rows) => rows.filter((r) => !ignoredTables.has(r.table_name));
    const normalizeIdx = (rows) => rows.filter((r) => !ignoredTables.has(r.tablename));

    const diffs = [];
    const cmp = (name, a, b) => {
      const sa = JSON.stringify(a);
      const sb = JSON.stringify(b);
      if (sa !== sb) {
        diffs.push(`${name}: source=${a.length}, target=${b.length}`);
      }
    };

    cmp('tables', normalizeTables(src.tables), normalizeTables(catalog.tables));
    cmp('columns', normalizeCols(src.columns), normalizeCols(catalog.columns));
    cmp('policies', normalizePolicies(src.policies), normalizePolicies(catalog.policies));
    cmp('functions', src.functions, catalog.functions);
    cmp('constraints', normalizeCons(src.constraints), normalizeCons(catalog.constraints));
    cmp('indexes', normalizeIdx(src.indexes), normalizeIdx(catalog.indexes));
    cmp('triggers', src.triggers, catalog.triggers);

    if (diffs.length > 0) {
      console.error('FAIL: Catalog diff detected outside allowlist:');
      diffs.forEach((d) => console.error('  -', d));
      failed = true;
    } else {
      console.log('PASS: Canonical catalog diff = 0 (outside allowlist).');
    }

    if (failed) process.exit(1);
  } finally {
    await client.end();
  }
}

main().catch((err) => {
  console.error('verify-catalog error:', err);
  process.exit(1);
});
