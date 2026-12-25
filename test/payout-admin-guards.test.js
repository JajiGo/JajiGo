const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const migration = fs.readFileSync(
  path.join(__dirname, '..', 'migrations', '20261217_paystack_withdrawal_state_machine.sql'),
  'utf8'
);

const payoutFunctions = [
  'prepare_withdrawal_transfer',
  'set_withdrawal_transfer_state',
  'release_uncreated_withdrawal_transfer',
  'decide_withdrawal',
  'record_legacy_paid_withdrawal_verification',
];

function functionBody(name) {
  const marker = `create or replace function public.${name}(`;
  const start = migration.indexOf(marker);
  assert.notEqual(start, -1, `missing payout RPC: ${name}`);
  const next = migration.indexOf('create or replace function public.', start + marker.length);
  return migration.slice(start, next === -1 ? migration.length : next);
}

test('all payout RPCs require an active admin inside the database function', () => {
  for (const name of payoutFunctions) {
    const body = functionBody(name);
    assert.match(body, /select role, is_active into actor_role, actor_active[\\s\\S]*?from public\\.profiles[\\s\\S]*?where id = p_admin[\\s\\S]*?for share/);
    assert.match(body, /actor_role is distinct from 'admin'/);
    assert.match(body, /actor_active is distinct from true/);
    assert.match(body, /raise exception 'admin_required'/);
  }
});
