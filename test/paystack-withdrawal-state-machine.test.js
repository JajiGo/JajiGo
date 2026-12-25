'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const migration = fs.readFileSync(
  path.join(__dirname, '..', 'migrations', '20261217_paystack_withdrawal_state_machine.sql'),
  'utf8'
);

test('withdrawal transfer metadata is additive and transfer references are unique', () => {
  assert.match(migration, /add column if not exists transfer_reference text/);
  assert.match(migration, /add column if not exists funds_released_at timestamptz/);
  assert.match(migration, /create unique index if not exists withdrawal_transfer_reference_unique/);
  assert.match(migration, /where transfer_reference is not null/);
});

test('transfer preparation is locked, bank-validated, and retry-idempotent', () => {
  assert.match(migration, /from public\.withdrawal_requests[\s\S]*?for update/);
  assert.match(migration, /bank_details_incomplete/);
  assert.match(migration, /already_prepared/);
  assert.match(migration, /transfer_already_prepared/);
});

test('transfer confirmation requires exact reference, amount, NGN, recipient, account and bank', () => {
  assert.match(migration, /where transfer_reference = p_transfer_reference[\s\S]*?for update/);
  assert.match(migration, /p_amount_kobo is null or p_amount_kobo <= 0 or wr\.amount_kobo <> p_amount_kobo/);
  assert.match(migration, /upper\(coalesce\(p_currency,''\)\) <> 'NGN'/);
  assert.match(migration, /wr\.transfer_recipient_code is distinct from p_recipient_code/);
  assert.match(migration, /wr\.account_number is distinct from p_account_number/);
  assert.match(migration, /wr\.bank_code is distinct from p_bank_code/);
});

test('webhook events are idempotent and unknown/non-final statuses do not release funds', () => {
  assert.ok(migration.includes('revoke all on table public.paystack_withdrawal_events from public,anon,authenticated,service_role'));
  assert.match(migration, /event_key text primary key/);
  assert.match(migration, /on conflict\(event_key\) do nothing/);
  assert.match(migration, /return jsonb_build_object\('status','duplicate_event'\)/);
  assert.match(migration, /'pending','otp','received'/);
  assert.match(migration, /'unknown_status'/);
});

test('stale provider responses cannot regress OTP/received states or thaw unknown webhook states', () => {
  assert.match(migration, /wr\.transfer_status='otp' and p_status='pending'/);
  assert.match(migration, /wr\.transfer_status='received' and p_status in \('pending','otp'\)/);
  assert.match(migration, /wr\.transfer_status='unknown' and coalesce\(p_event_type,''\) not like 'admin\.transfer\.%'/);
  assert.match(migration, /outcome='unknown_state_frozen'/);
  assert.match(migration, /outcome='stale_non_final'/);
  assert.match(migration, /transfer_state_regression/);
});

test('verified failures and reversals release reserved funds once', () => {
  assert.ok(migration.includes("if wr.transfer_status <> 'pending' or wr.transfer_code is not null"));
  assert.ok(migration.includes('transfer_not_proven_uncreated'));
  assert.match(migration, /funds_released_at is null/);
  assert.match(migration, /set available_kobo=available_kobo\+wr\.amount_kobo/);
  assert.match(migration, /insert into public\.wallet_transactions/);
  assert.match(migration, /final_status <> 'reversed'/);
  assert.match(migration, /set status='rejected'[\s\S]*?funds_released_at=now\(\)/);
});

test('manual admin payout completion remains blocked and in-flight rejection is blocked', () => {
  assert.match(migration, /if p_action='paid' then raise exception 'payout_transfer_required'/);
  assert.ok(migration.includes("if wr.transfer_status in ('pending','otp','received','unknown') then"));
  assert.match(migration, /if wr\.status not in \('pending','approved'\) then raise exception 'already_decided'/);
  assert.match(migration, /transfer_in_progress/);
  assert.match(migration, /funds_released_at=coalesce\(funds_released_at,now\(\)\)/);
});

test('all payout state-changing RPCs are service-role only', () => {
  for (const fn of [
    'prepare_withdrawal_transfer(uuid,uuid,text,text,text)',
    'set_withdrawal_transfer_state(uuid,uuid,text,text,text)',
    'release_uncreated_withdrawal_transfer(uuid,uuid,text,text)',
    'record_paystack_withdrawal_event(text,text,text,text,bigint,text,text,text,text,text,text)',
    'decide_withdrawal(uuid,uuid,text,text)'
  ]) {
    assert.ok(migration.includes('revoke all on function public.' + fn));
    assert.ok(migration.includes('grant execute on function public.' + fn));
  }
});
test('payout administration RPCs verify the actor role inside the database', () => {
  for (const name of [
    'prepare_withdrawal_transfer',
    'set_withdrawal_transfer_state',
    'release_uncreated_withdrawal_transfer',
    'decide_withdrawal',
    'record_legacy_paid_withdrawal_verification'
  ]) {
    const start = migration.indexOf('create or replace function public.' + name + '(');
    const next = migration.indexOf('create or replace function public.', start + 30);
    const body = migration.slice(start, next < 0 ? migration.length : next);
    assert.match(body, /select role, is_active into actor_role, actor_active[\\s\\S]*?from public\\.profiles[\\s\\S]*?where id = p_admin[\\s\\S]*?for share/);\n    assert.match(body, /actor_role is distinct from 'admin'/);\n    assert.match(body, /actor_active is distinct from true/);
  }
});
