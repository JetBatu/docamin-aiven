#!/usr/bin/env node
/**
 * Deterministic Baseline Transformer:
 * Reads JetBatu/docamin/supabase/migrations/0001_baseline.sql and produces:
 *   - db/migrations/0001_baseline_aiven.sql
 *   - db/generated/transformation-report.json
 *
 * Supports --check mode to verify that the generated file matches what is on disk.
 */
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const isCheck = process.argv.includes('--check');
const defaultSource = '/home/antigravity/JetBatu/docamin/supabase/migrations/0001_baseline.sql';
const sourcePath = process.env.SOURCE_BASELINE_PATH || defaultSource;
const outSqlPath = path.resolve('db/migrations/0001_baseline_aiven.sql');
const outReportPath = path.resolve('db/generated/transformation-report.json');

if (!fs.existsSync(sourcePath)) {
  console.error(`Source baseline not found at: ${sourcePath}`);
  process.exit(1);
}

const raw = fs.readFileSync(sourcePath, 'utf8');
const lines = raw.split(/\r?\n/);
const outLines = [];
const seedLines = [];
const changes = [];
let inSeedInsert = false;
let inSeedSection = false;

const supabaseRoles = [
  'postgres',
  'supabase_admin',
  'supabase_auth_admin',
  'supabase_storage_admin',
  'dashboard_user',
  'authenticator',
  'pgbouncer'
];
const supabaseRoleRegex = new RegExp(`\\b(${supabaseRoles.join('|')})\\b`, 'i');

for (let i = 0; i < lines.length; i++) {
  const line = lines[i];
  const lineNum = i + 1;
  const trimmed = line.trim();

  // 1. Strip pg_dump session/config boilerplate that conflicts or is unnecessary
  if (
    /^SET\s+(statement_timeout|lock_timeout|idle_in_transaction_session_timeout|transaction_timeout|client_encoding|standard_conforming_strings|xmloption|client_min_messages|row_security|default_tablespace|default_table_access_method)\s*=/i.test(trimmed) ||
    /^SELECT\s+pg_catalog\.set_config\('search_path',\s*'',\s*false\);/i.test(trimmed)
  ) {
    changes.push({ line: lineNum, rule: 'strip_pg_dump_session_setting', before: trimmed, after: '(removed)' });
    continue;
  }

  // 2. Move CREATE EXTENSION to db/extensions/0001_extensions.sql
  if (/^CREATE\s+EXTENSION\s+/i.test(trimmed) || /^COMMENT\s+ON\s+EXTENSION\s+/i.test(trimmed)) {
    changes.push({ line: lineNum, rule: 'move_extension_to_layer', before: trimmed, after: '(moved to db/extensions/0001_extensions.sql)' });
    continue;
  }

  // 3. Remove OWNER TO postgres / supabase_* and ALTER DEFAULT PRIVILEGES FOR ROLE postgres / supabase_*
  if (
    /^ALTER\s+.*\s+OWNER\s+TO\s+(postgres|supabase_[a-z0-9_]+)\s*;/i.test(trimmed) ||
    /^ALTER\s+DEFAULT\s+PRIVILEGES\s+FOR\s+ROLE\s+(postgres|supabase_[a-z0-9_]+)\s+/i.test(trimmed)
  ) {
    changes.push({ line: lineNum, rule: 'remove_owner_to', before: trimmed, after: '(removed)' });
    continue;
  }

  // 4. Remove GRANT/REVOKE targeting Supabase-specific roles (preserve anon, authenticated, service_role)
  if (/^(GRANT|REVOKE)\s+/i.test(trimmed) && supabaseRoleRegex.test(trimmed)) {
    changes.push({ line: lineNum, rule: 'drop_supabase_role_grant', before: trimmed, after: '(removed)' });
    continue;
  }

  // 5. Remove PUBLICATION statements
  if (/^(CREATE|ALTER)\s+PUBLICATION\s+/i.test(trimmed)) {
    changes.push({ line: lineNum, rule: 'remove_publication', before: trimmed, after: '(removed)' });
    continue;
  }

  // 6. Strip embedded BEGIN; / COMMIT; at top-level if present
  if (/^(BEGIN|COMMIT);$/i.test(trimmed)) {
    changes.push({ line: lineNum, rule: 'strip_embedded_tx', before: trimmed, after: '(removed)' });
    continue;
  }

  if (trimmed.startsWith('-- Data for Name:')) {
    inSeedSection = true;
  }

  // 7. Extract seed INSERT statements to db/seed/0001_seed.sql (runs after 0002_aiven_service_role_rls.sql)
  if (inSeedSection && (inSeedInsert || /^INSERT\s+INTO\s+public\./i.test(trimmed))) {
    seedLines.push(line);
    if (!inSeedInsert) {
      changes.push({ line: lineNum, rule: 'extract_seed_insert', before: trimmed.slice(0, 80) + '...', after: '(moved to db/seed/0001_seed.sql)' });
    }
    inSeedInsert = !trimmed.endsWith(';');
    continue;
  }

  outLines.push(line);
}

const header = [
  '-- ============================================================================',
  '-- 0001_baseline_aiven.sql — Deterministically Transformed for Aiven PostgreSQL',
  `-- Source: JetBatu/docamin (${path.basename(sourcePath)})`,
  '-- DO NOT EDIT MANUALLY. Regenerate via: npm run transform',
  '-- ============================================================================',
  ''
].join('\n');

const finalSql = header + outLines.join('\n');
const sha256 = crypto.createHash('sha256').update(finalSql).digest('hex');

const report = {
  source_path: sourcePath,
  source_sha256: crypto.createHash('sha256').update(raw).digest('hex'),
  output_path: 'db/migrations/0001_baseline_aiven.sql',
  output_sha256: sha256,
  total_changes: changes.length,
  rule_counts: changes.reduce((acc, c) => {
    acc[c.rule] = (acc[c.rule] || 0) + 1;
    return acc;
  }, {}),
  changes
};

if (isCheck) {
  if (!fs.existsSync(outSqlPath)) {
    console.error('CHECK FAILED: db/migrations/0001_baseline_aiven.sql does not exist.');
    process.exit(1);
  }
  const existing = fs.readFileSync(outSqlPath, 'utf8');
  if (existing !== finalSql) {
    console.error('CHECK FAILED: db/migrations/0001_baseline_aiven.sql is out of sync with transform-baseline.mjs.');
    process.exit(1);
  }
  console.log(`transform-baseline --check: PASS (sha256=${sha256}, changes=${changes.length})`);
  process.exit(0);
}

fs.mkdirSync(path.dirname(outSqlPath), { recursive: true });
fs.mkdirSync(path.dirname(outReportPath), { recursive: true });
fs.writeFileSync(outSqlPath, finalSql, 'utf8');
if (seedLines.length > 0) {
  const seedSql = [
    '-- ============================================================================',
    '-- 0001_seed.sql — Deterministically Extracted Seed Data',
    '-- Runs after 0002_aiven_service_role_rls.sql with service_role.',
    '-- ============================================================================',
    'SET LOCAL ROLE service_role;',
    '',
    ...seedLines,
    '',
    'RESET ROLE;',
    ''
  ].join('\n');
  fs.mkdirSync(path.resolve('db/seed'), { recursive: true });
  fs.writeFileSync(path.resolve('db/seed/0001_seed.sql'), seedSql, 'utf8');
}
fs.writeFileSync(outReportPath, JSON.stringify(report, null, 2) + '\n', 'utf8');
console.log(`Generated ${outSqlPath} (${changes.length} transformations, sha256=${sha256})`);
