#!/usr/bin/env node
/**
 * Production-Grade Migration Runner for Aiven for PostgreSQL
 * Usage:
 *   node scripts/migrate.mjs [--check] [--allow-pooled]
 */
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import pg from 'pg';

const { Client } = pg;
const isCheck = process.argv.includes('--check');
const allowPooled = process.argv.includes('--allow-pooled');
const dbUrl = process.env.DIRECT_DATABASE_URL || process.env.DATABASE_URL;

if (!dbUrl) {
  console.error('ERROR: DIRECT_DATABASE_URL (or DATABASE_URL) is not set.');
  process.exit(1);
}

if (!allowPooled && (/pool/i.test(dbUrl) || /:25061\b/.test(dbUrl))) {
  console.error('ERROR: Pooled connection URL detected. Use DIRECT_DATABASE_URL for migrations, or pass --allow-pooled.');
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

function listSql(dir, filterFn = () => true) {
  const fullDir = path.resolve(dir);
  if (!fs.existsSync(fullDir)) return [];
  return fs
    .readdirSync(fullDir)
    .filter((f) => f.endsWith('.sql') && filterFn(f))
    .sort()
    .map((f) => ({
      id: `${dir}/${f}`,
      absPath: path.join(fullDir, f)
    }));
}

const manifest = [
  ...listSql('db/extensions'),
  ...listSql('db/roles'),
  ...listSql('db/compat', (f) => f.startsWith('0001_')),
  ...listSql('db/migrations'),
  ...listSql('db/compat', (f) => f.startsWith('0002_')),
  ...listSql('db/seed')
];

const ssl = buildSslConfig(dbUrl);
const client = new Client({ connectionString: dbUrl, ssl });

async function main() {
  await client.connect();
  let locked = false;
  try {
    await client.query("SELECT pg_advisory_lock(hashtext('docamin_aiven_migrations'))");
    locked = true;

    const tableExistsRes = await client.query(`
      SELECT EXISTS (
        SELECT 1 FROM information_schema.tables
        WHERE table_schema = 'public' AND table_name = 'schema_migrations'
      ) AS exists
    `);
    const tableExists = tableExistsRes.rows[0].exists;

    if (!tableExists) {
      if (isCheck) {
        console.log(`migrate --check: PENDING (${manifest.length} migrations, schema_migrations table not yet created).`);
        process.exit(1);
      }
      await client.query(`
        CREATE TABLE public.schema_migrations (
          filename text PRIMARY KEY,
          sha256 text NOT NULL,
          applied_at timestamptz NOT NULL DEFAULT now()
        );
      `);
    }

    const appliedRes = await client.query('SELECT filename, sha256 FROM public.schema_migrations');
    const appliedMap = new Map(appliedRes.rows.map((r) => [r.filename, r.sha256]));

    let pendingCount = 0;
    for (const item of manifest) {
      const content = fs.readFileSync(item.absPath, 'utf8');
      const sha256 = crypto.createHash('sha256').update(content).digest('hex');

      if (appliedMap.has(item.id)) {
        const recorded = appliedMap.get(item.id);
        if (recorded !== sha256) {
          console.error(`DRIFT DETECTED: ${item.id} checksum mismatch (recorded=${recorded}, current=${sha256})`);
          process.exit(1);
        }
        continue;
      }

      pendingCount++;
      if (isCheck) {
        console.log(`PENDING: ${item.id}`);
        continue;
      }

      console.log(`Applying ${item.id}...`);
      await client.query('BEGIN');
      try {
        await client.query("SET LOCAL lock_timeout = '10s'");
        await client.query(content);
        await client.query(
          'INSERT INTO public.schema_migrations (filename, sha256) VALUES ($1, $2)',
          [item.id, sha256]
        );
        await client.query('COMMIT');
      } catch (err) {
        await client.query('ROLLBACK');
        console.error(`FAILED applying ${item.id}:`, err.message);
        process.exit(1);
      }
    }

    if (isCheck) {
      if (pendingCount > 0) {
        console.error(`migrate --check: ${pendingCount} pending migration(s).`);
        process.exit(1);
      }
      console.log(`migrate --check: PASS (${manifest.length} migrations up-to-date, 0 drift).`);
    } else {
      console.log(`migrate: PASS (${pendingCount} applied, ${manifest.length - pendingCount} already up-to-date).`);
    }
  } finally {
    if (locked) {
      await client.query("SELECT pg_advisory_unlock(hashtext('docamin_aiven_migrations'))").catch(() => {});
    }
    await client.end();
  }
}

main().catch((err) => {
  console.error('Migration runner error:', err);
  process.exit(1);
});
