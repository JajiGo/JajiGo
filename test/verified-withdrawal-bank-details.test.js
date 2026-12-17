'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const migration = fs.readFileSync(
  path.join(__dirname, '..', 'migrations', '20261217_verified_withdrawal_bank_details.sql'),
  'utf8'
);

test('legacy seller withdrawal RPC is removed so new requests cannot omit bank code', () => {
  assert.match(migration, /drop function if exists public\.request_seller_withdrawal_for_business/);
  assert.match(migration, /uuid,uuid,bigint,text,text,text\s*\)/);
});

test('seller withdrawal RPC requires and stores the bank code', () => {
  assert.match(migration, /p_bank_code text/);
  assert.ok(migration.includes("nullif(btrim(p_bank_code),'') is null"));
  assert.match(migration, /bank_name,bank_code,account_number,account_name/);
  assert.match(migration, /btrim\(p_bank_code\)/);
});

test('seller withdrawal still verifies ownership and approved business before reserving funds', () => {
  assert.match(migration, /where id=p_business_id and owner_id=p_user and marketplace='shopping'[\s\S]*?for share/);
  assert.match(migration, /b\.verification <> 'approved'/);
  assert.match(migration, /set available_kobo=available_kobo-p_amount/);
  assert.match(migration, /insert into public\.wallet_transactions/);
});

test('seller withdrawal RPC is service-role only', () => {
  assert.match(migration, /revoke all on function public\.request_seller_withdrawal_for_business/);
  assert.match(migration, /grant execute on function public\.request_seller_withdrawal_for_business/);
  assert.match(migration, /to service_role/);
});
