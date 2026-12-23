'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const payments = require('../payments');

function makeDb(tables, calls = [], errors = {}) {
  return {
    from(table) {
      const filters = [];
      let max = Infinity;
      const query = {
        select() { return query; },
        eq(column, value) { filters.push([column, value]); calls.push([table, column, value]); return query; },
        is(column, value) { filters.push([column, value]); calls.push([table, column, value]); return query; },
        order() { return query; },
        limit(value) { max = value; return query; },
        maybeSingle() {
          return Promise.resolve({ data: (tables[table] || []).filter(row =>
            filters.every(([key, value]) => row[key] === value)
          )[0] || null, error: errors[table] || null });
        },
        then(resolve, reject) {
          const data = (tables[table] || []).filter(row =>
            filters.every(([key, value]) => row[key] === value)
          ).slice(0, max);
          return Promise.resolve({ data, error: errors[table] || null }).then(resolve, reject);
        }
      };
      return query;
    },
    rpc(name, args) { calls.push(['rpc', name, args]); return Promise.resolve({ data: 'withdrawal-1', error: null }); }
  };
}

function harness(db) {
  const routes = new Map();
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers.at(-1)); },
    post(path, ...handlers) { routes.set('POST ' + path, handlers.at(-1)); },
    put(path, ...handlers) { routes.set('PUT ' + path, handlers.at(-1)); },
    patch(path, ...handlers) { routes.set('PATCH ' + path, handlers.at(-1)); }
  };
  payments({
    app, db,
    requireAuth: (_req, _res, next) => next(),
    requireRole: () => (_req, _res, next) => next(),
    wrap: fn => fn,
    validate: (schema, data) => schema.parse(data)
  });
  return routes;
}

function request(businessId = '') {
  return { user: { id: 'owner-1' }, query: {}, body: {}, get(name) { return name === 'x-business-id' ? businessId : ''; } };
}

function response() {
  return { statusCode: 200, body: null, status(code) { this.statusCode = code; return this; }, json(body) { this.body = body; return this; } };
}

const businesses = [
  { id: '10000000-0000-4000-8000-000000000001', owner_id: 'owner-1', marketplace: 'shopping', created_at: '2026-01-01' },
  { id: '10000000-0000-4000-8000-000000000002', owner_id: 'owner-1', marketplace: 'shopping', created_at: '2026-01-02' },
  { id: '20000000-0000-4000-8000-000000000001', owner_id: 'owner-1', marketplace: 'services', created_at: '2026-01-03' },
  { id: '30000000-0000-4000-8000-000000000001', owner_id: 'owner-2', marketplace: 'shopping', created_at: '2026-01-04' }
];

test('shop wallet requires explicit selection when owner has multiple shopping businesses', async () => {
  const db = makeDb({ businesses });
  const route = harness(db).get('GET /api/wallet');
  const res = response();

  await assert.rejects(route(request(), res), error =>
    error.status === 409 && /BUSINESS_SELECTION_REQUIRED/.test(error.message)
  );
});

test('shop wallet reads only the selected business wallet', async () => {
  const calls = [];
  const db = makeDb({
    businesses,
    wallet_accounts: [
      { id: 'former-wallet', owner_id: 'owner-2', business_id: '10000000-0000-4000-8000-000000000001', pending_kobo: 9000, available_kobo: 9000 },
      { id: 'wallet-a', owner_id: 'owner-1', business_id: '10000000-0000-4000-8000-000000000001', pending_kobo: 100, available_kobo: 200 }
    ],
    wallet_transactions: [{ wallet_id: 'wallet-a', kind: 'sale', amount_kobo: 200, created_at: '2026-01-01' }],
    commission_records: [
      { business_id: '10000000-0000-4000-8000-000000000001', gross_kobo: 200, commission_kobo: 20, mode: 'jajigo_collects', settled: true, voided: false },
      { business_id: '10000000-0000-4000-8000-000000000001', gross_kobo: 9000, commission_kobo: 900, mode: 'provider_collects', settled: false, voided: true }
    ],
    platform_settings: [{ key: 'min_withdrawal_kobo', value: 50000 }]
  }, calls);
  const route = harness(db).get('GET /api/wallet');
  const res = response();

  await route(request('10000000-0000-4000-8000-000000000001'), res);

  assert.equal(res.body.available_kobo, 200);
  assert.equal(res.body.pending_kobo, 100);
  assert.equal(res.body.total_sales_kobo, 200);
  assert.equal(res.body.commission_paid_kobo, 20);
  assert.equal(res.body.commission_owed_kobo, 0);
  assert.ok(calls.some(([table, column, value]) => table === 'wallet_accounts' && column === 'business_id' && value === '10000000-0000-4000-8000-000000000001'));
  assert.ok(calls.some(([table, column, value]) => table === 'wallet_accounts' && column === 'owner_id' && value === 'owner-1'));
  assert.ok(calls.some(([table, column, value]) => table === 'commission_records' && column === 'business_id' && value === '10000000-0000-4000-8000-000000000001'));
  assert.ok(!calls.some(([table, column, value]) => table === 'wallet_accounts' && column === 'business_id' && value === '10000000-0000-4000-8000-000000000002'));
});

test('shop wallet fails closed when its wallet query errors', async () => {
  const dbError = new Error('wallet query unavailable');
  const db = makeDb({ businesses }, [], { wallet_accounts: dbError });
  const route = harness(db).get('GET /api/wallet');
  await assert.rejects(route(request('10000000-0000-4000-8000-000000000001'), response()), error => error === dbError);
});

test('shop wallet does not report zero when business activity exists without a wallet account', async () => {
  const db = makeDb({
    businesses,
    commission_records: [{ business_id: '10000000-0000-4000-8000-000000000001', gross_kobo: 50000, commission_kobo: 5000, voided: false }]
  });
  const route = harness(db).get('GET /api/wallet');
  await assert.rejects(route(request('10000000-0000-4000-8000-000000000001'), response()), error =>
    error.status === 409 && /Wallet account is missing/.test(error.message)
  );
});

test('shop wallet rejects a business owned by someone else', async () => {
  const db = makeDb({ businesses });
  const route = harness(db).get('GET /api/wallet');
  await assert.rejects(route(request('30000000-0000-4000-8000-000000000001'), response()), error => error.status === 403);
});

test('shop wallet rejects malformed business IDs with HTTP 400 before querying Supabase', async () => {
  const calls = [];
  const db = makeDb({ businesses }, calls);
  const route = harness(db).get('GET /api/wallet');
  await assert.rejects(route(request('not-a-uuid'), response()), error => error.status === 400);
  assert.equal(calls.length, 0, 'malformed IDs must be rejected before database access');
});

test('shop wallet rejects a services business ID', async () => {
  const db = makeDb({ businesses });
  const route = harness(db).get('GET /api/wallet');
  await assert.rejects(route(request('20000000-0000-4000-8000-000000000001'), response()), error => error.status === 403);
});


test('multi-business earnings release is pinned to the current business owner wallet', () => {
  const migration = fs.readFileSync(
    path.join(__dirname, '..', 'migrations', '20261215_enable_multiple_businesses_per_owner.sql'),
    'utf8'
  );
  const start = migration.indexOf('create or replace function public.release_order_earnings()');
  assert.notEqual(start, -1, 'migration must redefine the earnings release trigger');
  const definition = migration.slice(start).toLowerCase();

  assert.match(definition, /join public\.businesses b/);
  assert.match(definition, /b\.owner_id = wa\.owner_id/);
  assert.match(definition, /wa\.business_id = cr\.business_id/);
  assert.match(definition, /for update of wa/);
  assert.match(definition, /current_business_wallet_not_found/);
  assert.match(definition, /pending_kobo >= cr\.net_kobo/);
  assert.match(definition, /business_pending_balance_insufficient/);
});


test('seller withdrawal RPC accepts and persists the verified bank code', () => {
  const migration = fs.readFileSync(
    path.join(__dirname, '..', 'migrations', '20261215_enable_multiple_businesses_per_owner.sql'),
    'utf8'
  );
  const start = migration.indexOf('create or replace function public.request_seller_withdrawal_for_business(');
  const end = migration.indexOf('$function$;', start);
  assert.notEqual(start, -1, 'migration must define the business-scoped seller withdrawal RPC');
  const definition = migration.slice(start, end).toLowerCase();

  assert.match(definition, /p_bank_code text/);
  assert.match(definition, /bank_name, bank_code, account_number, account_name/);
  assert.match(definition, /p_bank_name, p_bank_code, p_acct, p_acct_name/);
  assert.ok(migration.toLowerCase().includes('request_seller_withdrawal_for_business(uuid, uuid, bigint, text, text, text, text)'), 'function grants and revokes must use the seven-argument signature');
});
