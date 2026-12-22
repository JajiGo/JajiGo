'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const migration = fs.readFileSync(
  path.join(__dirname, '..', 'migrations', '20261215_restrict_trigger_function_execution.sql'),
  'utf8'
);

const triggerFunctions = [
  'business_approved_notice',
  'business_id_default',
  'profile_welcome',
  'record_service_commission',
  'release_order_earnings',
  'sync_id_on_file'
];

test('trigger-only SECURITY DEFINER functions cannot be called directly by API roles', () => {
  for (const name of triggerFunctions) {
    assert.ok(
      migration.includes(`revoke all on function public.${name}() from public, anon, authenticated, service_role;`),
      `missing execute revocation for ${name}`
    );
  }
});

test('RLS helper functions are deliberately not revoked by this migration', () => {
  assert.ok(!migration.includes('function public.is_admin()'));
  assert.ok(!migration.includes('function public.owns_business('));
});


test('current role helper is unavailable to anonymous RPC callers but remains available to signed-in users', () => {
  assert.match(migration, /revoke all on function public\\.current_role_of_user\\(\\) from public, anon;/);
  assert.match(migration, /grant execute on function public\\.current_role_of_user\\(\\) to authenticated, service_role;/);
});
