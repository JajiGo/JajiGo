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
  { id: 'shop-a', owner_id: 'owner-1', marketplace: 'shopping', created_at: '2026-01-01' },
  { id: 'shop-b', owner_id: 'owner-1', marketplace: 'shopping', created_at: '2026-01-02' },
  { id: 'other-shop', owner_id: 'owner-2', marketplace: 'shopping', created_at: '2026-01-03' }
];

test('seller withdrawal requires an explicit business when owner has multiple shops', async () => {
  const db = makeDb(shops);
  const route = makeHarness(db).get('POST /api/wallet/seller-withdraw');
  await assert.rejects(route(request(), response()), error =>
    error.status === 409 && /BUSINESS_SELECTION_REQUIRED/.test(error.message)
  );
  assert.equal(db.calls.length, 0);
});

test('seller withdrawal sends the selected owned shop and verified bank code to the business RPC', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  const previousFetch = global.fetch;
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_withdrawal_unit_test';
  global.fetch = async url => ({
    ok: true,
    async json() {
      if (String(url).includes('/bank/resolve?')) {
        return { status: true, data: { account_number: '0123456789', account_name: 'Owner One' } };
      }
      return { status: true, data: [{ name: 'Test Bank', code: '044', type: 'nuban', active: true, is_deleted: false }] };
    }
  });
  try {
    const db = makeDb(shops);
    const route = makeHarness(db).get('POST /api/wallet/seller-withdraw');
    const res = response();
    await route(request('shop-b'), res);
    assert.equal(res.statusCode, 201);
    assert.deepEqual(db.calls, [{
      name: 'request_seller_withdrawal_for_business',
      args: {
        p_user: 'owner-1', p_business_id: 'shop-b', p_amount: 75000,
        p_bank_name: 'Test Bank', p_bank_code: '044',
        p_acct: '0123456789', p_acct_name: 'Owner One'
      }
    }]);
  } finally {
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
    global.fetch = previousFetch;
  }
});

test('seller withdrawal rejects a business belonging to another owner', async () => {
  const db = makeDb(shops);
  const route = makeHarness(db).get('POST /api/wallet/seller-withdraw');
  await assert.rejects(route(request('other-shop'), response()), error => error.status === 403);
  assert.equal(db.calls.length, 0);
});
