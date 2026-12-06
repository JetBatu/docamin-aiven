#!/usr/bin/env node
/**
 * SQL Linter: scans all SQL files under db/ for forbidden Aiven/security patterns.
 */
import fs from 'node:fs';
import path from 'node:path';

const forbidden = [
  { name: 'BYPASSRLS', regex: /\bBYPASSRLS\b/i, allowInComments: true },
  { name: 'supabase_admin', regex: /\bsupabase_admin\b/i, allowInComments: false },
  { name: 'OWNER TO postgres', regex: /\bOWNER\s+TO\s+postgres\b/i, allowInComments: false },
  { name: 'pg_net', regex: /\bpg_net\b/i, allowInComments: false },
  { name: 'vault.', regex: /\bvault\./i, allowInComments: false },
  { name: 'hardcoded_password', regex: /\bPASSWORD\s+'[^']+'/i, allowInComments: false }
];

function walk(dir) {
  let results = [];
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      results = results.concat(walk(full));
    } else if (entry.name.endsWith('.sql')) {
      results.push(full);
    }
  }
  return results;
}

const files = walk(path.resolve('db'));
let violations = 0;

for (const file of files) {
  const lines = fs.readFileSync(file, 'utf8').split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const isComment = line.trim().startsWith('--');
    for (const rule of forbidden) {
      if (rule.allowInComments && isComment) continue;
      if (rule.regex.test(line)) {
        console.error(`VIOLATION [${rule.name}] ${path.relative(process.cwd(), file)}:${i + 1}: ${line.trim()}`);
        violations++;
      }
    }
  }
}

if (violations > 0) {
  console.error(`lint-sql: FAILED with ${violations} violation(s).`);
  process.exit(1);
}
console.log(`lint-sql: PASS (${files.length} SQL files scanned, 0 violations).`);
