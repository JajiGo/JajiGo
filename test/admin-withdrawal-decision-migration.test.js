'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const migration = fs.readFileSync(
  path.join(__dirname, '..', 'migrations', '20261216_harden_admin_withdrawal_decisions.sql'),
  'utf8'
);

test('admin withdrawal decisions allow only paid or reject actions', () => {
  assert.match(migration, /p_action not in \('paid', 'reject'\)/);
});

test('rejection requires a non-empty reason before any wallet credit', () => {
  assert.match(migration, /rejection_reason_required/);
  assert.ok(migration.indexOf('rejection_reason_required') < migration.indexOf('update wallet_accounts'));
});

test('withdrawal row is locked and pending state checked before decision', () => {
  assert.match(migration, /from withdrawal_requests[\s\S]*?for update/);
  assert.match(migration, /wr\.status <> 'pending'/);
});

test('manual paid decisions require a verified payout transfer', () => {
  assert.match(migration, /raise exception 'payout_transfer_required'/);
  assert.doesNotMatch(migration, /set status = 'paid'/);
});

test('rejected withdrawal restores wallet and writes one ledger entry in same transaction', () => {
  assert.match(migration, /set available_kobo = available_kobo \+ wr\.amount_kobo/);
  assert.match(migration, /insert into wallet_transactions/);
  assert.match(migration, /begin;[\s\S]*?commit;/);
});

test('RPC is unavailable to public client roles', () => {
  assert.match(migration, /revoke all on function public\.decide_withdrawal[\s\S]*?from public, anon, authenticated/);
  assert.match(migration, /grant execute on function public\.decide_withdrawal[\s\S]*?to service_role/);
});
