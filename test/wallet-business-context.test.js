'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const payments = require('../payments');

function makeDb(tables, calls = []) {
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
          )[0] || null, error: null });
        },
        then(resolve, reject) {
          const data = (tables[table] || []).filter(row =>
            filters.every(([key, value]) => row[key] === value)
          ).slice(0, max);
          return Promise.resolve({ data, error: null }).then(resolve, reject);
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
  { id: 'shop-a', owner_id: 'owner-1', marketplace: 'shopping', created_at: '2026-01-01' },
  { id: 'shop-b', owner_id: 'owner-1', marketplace: 'shopping', created_at: '2026-01-02' },
  { id: 'service-a', owner_id: 'owner-1', marketplace: 'services', created_at: '2026-01-03' },
  { id: 'other-shop', owner_id: 'owner-2', marketplace: 'shopping', created_at: '2026-01-04' }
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
    wallet_accounts: [{ id: 'wallet-a', business_id: 'shop-a', pending_kobo: 100, available_kobo: 200 }],
    wallet_transactions: [{ wallet_id: 'wallet-a', kind: 'sale', amount_kobo: 200, created_at: '2026-01-01' }],
    commission_records: [{ business_id: 'shop-a', gross_kobo: 200, commission_kobo: 20, mode: 'jajigo_collects', settled: true }],
    platform_settings: [{ key: 'min_withdrawal_kobo', value: 50000 }]
  }, calls);
  const route = harness(db).get('GET /api/wallet');
  const res = response();

  await route(request('shop-a'), res);

  assert.equal(res.body.available_kobo, 200);
  assert.equal(res.body.pending_kobo, 100);
  assert.equal(res.body.total_sales_kobo, 200);
  assert.ok(calls.some(([table, column, value]) => table === 'wallet_accounts' && column === 'business_id' && value === 'shop-a'));
  assert.ok(calls.some(([table, column, value]) => table === 'commission_records' && column === 'business_id' && value === 'shop-a'));
  assert.ok(!calls.some(([table, column, value]) => table === 'wallet_accounts' && column === 'business_id' && value === 'shop-b'));
});

test('shop wallet rejects a business owned by someone else', async () => {
  const db = makeDb({ businesses });
  const route = harness(db).get('GET /api/wallet');
  await assert.rejects(route(request('other-shop'), response()), error => error.status === 403);
});

test('shop wallet rejects a services business ID', async () => {
  const db = makeDb({ businesses });
  const route = harness(db).get('GET /api/wallet');
  await assert.rejects(route(request('service-a'), response()), error => error.status === 403);
});
