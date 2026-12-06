#!/usr/bin/env node
/**
 * Behavioral RLS & Pool Security Runtime Verifier
 * Connects via POOLED_DATABASE_URL (or DIRECT_DATABASE_URL) as docamin_app.
 */
import fs from 'node:fs';
import pg from 'pg';

const { Client } = pg;
const dbUrl = process.env.POOLED_DATABASE_URL || process.env.DIRECT_DATABASE_URL || process.env.DATABASE_URL;

if (!dbUrl) {
  console.error('ERROR: POOLED_DATABASE_URL (or DIRECT_DATABASE_URL) is not set.');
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

function assert(cond, msg) {
  if (!cond) {
    throw new Error(`ASSERTION FAILED: ${msg}`);
  }
}

async function main() {
  const client = new Client({ connectionString: dbUrl, ssl: buildSslConfig(dbUrl) });
  await client.connect();
  try {
    // Test 1: anon isolation
    await client.query('BEGIN');
    await client.query('SET LOCAL ROLE anon');
    let anonDenied = false;
    try {
      await client.query('SELECT * FROM public.dm_documents LIMIT 1');
    } catch (err) {
      if (err.code === '42501') anonDenied = true;
    }
    await client.query('ROLLBACK');
    assert(anonDenied, 'Test 1: anon should be denied SELECT on public.dm_documents');
    console.log('PASS: Test 1 (anon isolation)');

    // Test 2: authenticated JWT shim
    await client.query('BEGIN');
    await client.query('SET LOCAL ROLE authenticated');
    await client.query(
      `SET LOCAL request.jwt.claims = '{"sub":"11111111-1111-4111-8111-111111111111","role":"authenticated","email":"test@example.com"}'`
    );
    const jwtRes = await client.query(
      'SELECT auth.uid()::text AS uid, auth.role() AS role, auth.email() AS email, auth.jwt() AS jwt'
    );
    await client.query('ROLLBACK');
    const row = jwtRes.rows[0];
    assert(row.uid === '11111111-1111-4111-8111-111111111111', `Test 2: uid mismatch (${row.uid})`);
    assert(row.role === 'authenticated', `Test 2: role mismatch (${row.role})`);
    assert(row.email === 'test@example.com', `Test 2: email mismatch (${row.email})`);
    assert(row.jwt && row.jwt.sub === '11111111-1111-4111-8111-111111111111', 'Test 2: jwt() mismatch');
    console.log('PASS: Test 2 (authenticated JWT shim)');

    // Test 3: PgBouncer GUC leak test
    await client.query('BEGIN');
    const leakRes = await client.query('SELECT auth.uid() AS uid');
    await client.query('ROLLBACK');
    assert(leakRes.rows[0].uid === null, `Test 3: GUC leaked across transactions (${leakRes.rows[0].uid})`);
    console.log('PASS: Test 3 (PgBouncer GUC leak cleanliness)');

    // Test 4: empty-string resilience
    await client.query('BEGIN');
    await client.query("SET LOCAL request.jwt.claim.sub = ''");
    await client.query("SET LOCAL request.jwt.claims = ''");
    const emptyRes = await client.query('SELECT auth.uid() AS uid, auth.jwt() AS jwt');
    await client.query('ROLLBACK');
    assert(emptyRes.rows[0].uid === null, 'Test 4: empty sub should return NULL');
    assert(JSON.stringify(emptyRes.rows[0].jwt) === '{}', 'Test 4: empty claims should return {}');
    console.log('PASS: Test 4 (empty-string resilience)');

    // Test 5: service_role access
    await client.query('BEGIN');
    await client.query('SET LOCAL ROLE service_role');
    const srRes = await client.query('SELECT count(*)::int AS cnt FROM public.dm_standards');
    await client.query('ROLLBACK');
    assert(srRes.rows[0].cnt >= 4, `Test 5: service_role should read dm_standards (${srRes.rows[0].cnt})`);
    console.log('PASS: Test 5 (service_role access)');

    // Test 6: PII protection on auth.users
    for (const r of ['anon', 'authenticated']) {
      await client.query('BEGIN');
      await client.query(`SET LOCAL ROLE ${r}`);
      let piiDenied = false;
      try {
        await client.query('SELECT * FROM auth.users LIMIT 1');
      } catch (err) {
        if (err.code === '42501') piiDenied = true;
      }
      await client.query('ROLLBACK');
      assert(piiDenied, `Test 6: ${r} must be denied SELECT on auth.users`);
    }
    console.log('PASS: Test 6 (auth.users PII protection)');
  } finally {
    await client.end();
  }
}

main().catch((err) => {
  console.error('verify-rls-runtime FAILED:', err.message);
  process.exit(1);
});
