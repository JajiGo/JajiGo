'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const payments = fs.readFileSync(path.join(__dirname, '..', 'payments.js'), 'utf8');
const registerPayments = require('../payments');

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
test('new customer and seller withdrawal requests store verified bank codes', () => {
  assert.ok(payments.includes("p_bank_code: bank.code"));
  assert.ok(payments.includes("const resolvedName = await resolveBankAccount(b.account_number, bank.code)"));
  assert.ok(payments.includes("p_acct_name: resolvedName"));
});

test('withdrawal requests stay disabled until the full Paystack transfer lifecycle is ready', () => {
  assert.ok(payments.includes('payoutsEnabled = false'));
  assert.ok(payments.includes('const PAYOUTS_ENABLED = payoutsEnabled === true'));
  assert.ok((payments.match(/if \(!PAYOUTS_ENABLED\)/g) || []).length >= 2);
});
test('withdrawal buttons are hidden in the customer and seller wallet UI', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.ok(!html.includes('data-a="wdopen"'));
  assert.ok(!html.includes('data-a="swopen"'));
  assert.ok(html.includes('Bank withdrawals are temporarily paused'));
});



test('Paystack bank catalogue paginates beyond the first 100 Nigerian NUBAN banks', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  const previousFetch = global.fetch;
  process.env.PAYSTACK_SECRET_KEY = 'test_paystack_secret';
  const urls = [];
  global.fetch = async url => {
    urls.push(String(url));
    const page = Number(new URL(String(url)).searchParams.get('page'));
    const rows = page === 1
      ? Array.from({ length: 100 }, (_, i) => ({ code: String(i).padStart(3, '0'), name: 'Bank ' + i, type: 'nuban', active: true }))
      : page === 2
        ? [{ code: '999', name: 'Bank on page two', type: 'nuban', active: true }]
        : [];
    return { ok: true, async json() { return { status: true, data: rows }; } };
  };
  const routes = new Map();
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers.at(-1)); },
    post() {}, patch() {}, put() {}
  };
  try {
    registerPayments({
      app, db: {}, requireAuth: (_req, _res, next) => next(),
      requireRole: () => (_req, _res, next) => next(),
      wrap: fn => fn, validate: (schema, data) => schema.parse(data)
    });
    const route = routes.get('GET /api/payments/banks');
    const first = { body: null, json(value) { this.body = value; } };
    const second = { body: null, json(value) { this.body = value; } };
    await Promise.all([route({}, first), route({}, second)]);
    assert.equal(first.body.banks.length, 101);
    assert.equal(second.body.banks.length, 101);
    assert.ok(first.body.banks.some(bank => bank.code === '999'));
    assert.ok(urls.some(url => url.includes('page=1')));
    assert.ok(urls.some(url => url.includes('page=2')));
    assert.equal(urls.length, 2, 'concurrent callers should share one paginated refresh');
  } finally {
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
    global.fetch = previousFetch;
  }
});
