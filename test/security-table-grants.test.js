'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const migration = fs.readFileSync(
  path.join(__dirname, '..', 'migrations', '20261224200000_revoke_public_schema_api_table_grants.sql'),
  'utf8'
);

test('public schema tables and sequences are not directly accessible to API roles', () => {
  assert.match(migration, /revoke all privileges on all tables in schema public[\\s\\S]*from public, anon, authenticated/);
  assert.match(migration, /revoke all privileges on all sequences in schema public[\\s\\S]*from public, anon, authenticated/);
});

test('future tables and sequences do not regain permissive API-role defaults', () => {
  for (const owner of ['postgres', 'supabase_admin']) {
    assert.ok(
      migration.includes(`alter default privileges for role ${owner} in schema public`),
      `missing default privilege hardening for ${owner}`
    );
  }
  assert.equal((migration.match(/revoke all on tables from public, anon, authenticated/g) || []).length, 2);
  assert.equal((migration.match(/revoke all on sequences from public, anon, authenticated/g) || []).length, 2);
});

test('future public RPC functions require explicit API-role execute grants', () => {
  for (const owner of ['postgres', 'supabase_admin']) {
    assert.ok(
      migration.includes(`alter default privileges for role ${owner} in schema public`),
      `missing function default privilege hardening for ${owner}`
    );
  }
  assert.equal(
    (migration.match(/revoke execute on functions from public, anon, authenticated/g) || []).length,
    3
  );
});
