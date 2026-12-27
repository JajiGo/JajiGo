'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const payments = require('../payments');

function makeDb(shops, rpcResult = { data: 'withdrawal-1', error: null }) {
  const calls = [];
  return {
    calls,
    from(table) {
      const filters = [];
      let max = Infinity;
      const query = {
        select() { return query; },
        eq(column, value) { filters.push([column, value]); return query; },
        order() { return query; },
        limit(value) { max = value; return query; },
        then(resolve, reject) {
          const rows = (table === 'businesses' ? shops : []).filter(row =>
            filters.every(([key, value]) => row[key] === value)
          ).slice(0, max);
          return Promise.resolve({ data: rows, error: null }).then(resolve, reject);
        }
      };
      return query;
    },
    async rpc(name, args) {
      calls.push({ name, args });
      return rpcResult;
    }
  };
}

function makeHarness(db) {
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
  return {
    user: { id: 'owner-1' },
    body: { amount_kobo: 75000, bank_code: '044', account_number: '0123456789', account_name: 'Owner One' },
    query: {},
    get(name) { return name === 'x-business-id' ? businessId : ''; }
  };
}

function response() {
  return {
    statusCode: 200, body: null,
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; }
  };
}

const shops = [
  { id: '10000000-0000-4000-8000-000000000001', owner_id: 'owner-1', marketplace: 'shopping', created_at: '2026-01-01' },
  { id: '10000000-0000-4000-8000-000000000002', owner_id: 'owner-1', marketplace: 'shopping', created_at: '2026-01-02' },
  { id: '30000000-0000-4000-8000-000000000001', owner_id: 'owner-2', marketplace: 'shopping', created_at: '2026-01-03' }
];

test('seller withdrawal requires an explicit business when owner has multiple shops', async () => {
  const db = makeDb(shops);
  const route = makeHarness(db).get('POST /api/wallet/seller-withdraw');
  await assert.rejects(route(request(), response()), error =>
    error.status === 409 && /BUSINESS_SELECTION_REQUIRED/.test(error.message)
  );
  assert.equal(db.calls.length, 0);
});

test('seller withdrawal validates the selected shop but stays paused until transfers are ready', async () => {
  const db = makeDb(shops);
  const route = makeHarness(db).get('POST /api/wallet/seller-withdraw');
  await assert.rejects(route(request('10000000-0000-4000-8000-000000000002'), response()), error => error.status === 503);
  assert.equal(db.calls.length, 0);
});

test('seller withdrawal rejects a business belonging to another owner', async () => {
  const db = makeDb(shops);
  const route = makeHarness(db).get('POST /api/wallet/seller-withdraw');
  await assert.rejects(route(request('30000000-0000-4000-8000-000000000001'), response()), error => error.status === 403);
  assert.equal(db.calls.length, 0);
});
