'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const migration = fs.readFileSync(
  path.join(__dirname, '..', 'migrations', '20261223210000_harden_financial_audit_log_privileges.sql'),
  'utf8'
);

test('audit log table privileges are revoked from public API roles and service role is least-privilege', () => {
  assert.match(migration, /revoke all privileges on table public\\.financial_audit_log\\s+from public, anon, authenticated, service_role/i);
  assert.match(migration, /grant select, insert on table public\\.financial_audit_log to service_role/i);
});

test('audit log sequence cannot be used by public API roles', () => {
  assert.match(migration, /revoke all privileges on sequence public\\.financial_audit_log_id_seq\\s+from public, anon, authenticated, service_role/i);
  assert.match(migration, /grant usage, select on sequence public\\.financial_audit_log_id_seq to service_role/i);
});

test('privilege hardening is transactional and does not remove the immutable trigger or admin read policy', () => {
  // Allow explanatory SQL comments before the transaction opener.
  assert.match(migration, /(?:^|\\n)\\s*begin;/i);
  assert.match(migration, /commit;\\s*$/i);
  assert.doesNotMatch(migration, /drop\\s+(trigger|policy)|disable row level security/i);
});
