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
        upsert(rows, options) { calls.push([table, 'upsert', rows, options]); return query; },
        insert(rows) { calls.push([table, 'insert', rows]); return query; },
        eq(column, value) { filters.push([column, value]); calls.push([table, column, value]); return query; },
        is(column, value) { filters.push([column, value]); calls.push([table, column, value]); return query; },
        in(column, values) { filters.push([column, values]); calls.push([table, column, values]); return query; },
        gte(column, value) { calls.push([table, column, value]); return query; },
        order() { return query; },
        limit(value) { max = value; return query; },
        maybeSingle() {
          return Promise.resolve({ data: (tables[table] || []).filter(row =>
            filters.every(([key, value]) => Array.isArray(value) ? value.includes(row[key]) : row[key] === value)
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
    rpc(name, args) {
      calls.push(['rpc', name, args]);
      const result = errors[name];
      if (result && (Object.prototype.hasOwnProperty.call(result, 'data') || Object.prototype.hasOwnProperty.call(result, 'error'))) return Promise.resolve(result);
      return Promise.resolve({ data: 'withdrawal-1', error: result || null });
    }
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

function request(businessId = '', body = {}) {
  return { user: { id: 'owner-1' }, query: {}, body, get(name) { return name === 'x-business-id' ? businessId : ''; } };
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
    wallet_accounts: [
      { id: 'former-wallet', owner_id: 'owner-2', business_id: 'shop-a', pending_kobo: 9000, available_kobo: 9000 },
      { id: 'wallet-a', owner_id: 'owner-1', business_id: 'shop-a', pending_kobo: 100, available_kobo: 200 }
    ],
    wallet_transactions: [{ wallet_id: 'wallet-a', kind: 'sale', amount_kobo: 200, created_at: '2026-01-01' }],
    commission_records: [{ business_id: 'shop-a', gross_kobo: 200, commission_kobo: 20, mode: 'jajigo_collects', settled: true }],
    platform_settings: [{ key: 'min_withdrawal_kobo', value: 50000 }]
  }, calls, {
    get_business_wallet_commission_summary: {
      data: [{ total_sales_kobo: 200, commission_paid_kobo: 20, commission_owed_kobo: 0 }],
      error: null
    }
  });
  const route = harness(db).get('GET /api/wallet');
  const res = response();

  await route(request('shop-a'), res);

  assert.equal(res.body.available_kobo, 200);
  assert.equal(res.body.pending_kobo, 100);
  assert.equal(res.body.total_sales_kobo, 200);
  assert.equal(res.body.commission_paid_kobo, 20);
  assert.equal(res.body.commission_owed_kobo, 0);
  assert.ok(calls.some(call => call[0] === 'rpc' && call[1] === 'get_business_wallet_commission_summary' && call[2].p_business === 'shop-a'));
  assert.ok(calls.some(([table, column, value]) => table === 'wallet_accounts' && column === 'business_id' && value === 'shop-a'));
  assert.ok(calls.some(([table, column, value]) => table === 'wallet_accounts' && column === 'owner_id' && value === 'owner-1'));
  assert.ok(!calls.some(call => call[0] === 'commission_records'));
  assert.ok(!calls.some(([table, column, value]) => table === 'wallet_accounts' && column === 'business_id' && value === 'shop-b'));
});

test('shop wallet commission totals come from a complete owner-scoped database aggregate', async () => {
  const calls = [];
  const db = makeDb({
    businesses,
    wallet_accounts: [{ id: 'wallet-a', owner_id: 'owner-1', business_id: 'shop-a', pending_kobo: 100, available_kobo: 200 }],
    platform_settings: [{ key: 'min_withdrawal_kobo', value: 50000 }]
  }, calls, {
    get_business_wallet_commission_summary: {
      data: [{ total_sales_kobo: 2500000, commission_paid_kobo: 250000, commission_owed_kobo: 12000 }],
      error: null
    }
  });
  const route = harness(db).get('GET /api/wallet');
  const res = response();

  await route(request('shop-a'), res);

  assert.equal(res.body.total_sales_kobo, 2500000);
  assert.equal(res.body.commission_paid_kobo, 250000);
  assert.equal(res.body.commission_owed_kobo, 12000);
  assert.ok(calls.some(call => call[0] === 'rpc' && call[1] === 'get_business_wallet_commission_summary' &&
    call[2].p_owner === 'owner-1' && call[2].p_business === 'shop-a'));
  assert.ok(!calls.some(call => call[0] === 'commission_records'));
});

test('shop wallet fails closed when complete commission totals cannot be read', async () => {
  const db = makeDb({
    businesses,
    wallet_accounts: [{ id: 'wallet-a', owner_id: 'owner-1', business_id: 'shop-a', pending_kobo: 100, available_kobo: 200 }],
    platform_settings: [{ key: 'min_withdrawal_kobo', value: 50000 }]
  }, [], {
    get_business_wallet_commission_summary: { message: 'commission summary unavailable' }
  });
  const route = harness(db).get('GET /api/wallet');
  await assert.rejects(route(request('shop-a'), response()), error => error.message === 'commission summary unavailable');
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

test('shop wallet fails closed when the selected wallet balance cannot be read', async () => {
  const db = makeDb({ businesses: [businesses[0]] }, [], {
    wallet_accounts: { message: 'wallet read failed' }
  });
  const route = harness(db).get('GET /api/wallet');
  await assert.rejects(route(request('shop-a'), response()), error => error.message === 'wallet read failed');
});

test('customer wallet reads only the owner personal wallet, never a business wallet', async () => {
  const calls = [];
  const db = makeDb({
    wallet_accounts: [
      { id: 'customer-wallet', owner_id: 'owner-1', business_id: null, available_kobo: 4000 },
      { id: 'shop-wallet', owner_id: 'owner-1', business_id: 'shop-a', available_kobo: 90000 },
      { id: 'other-customer-wallet', owner_id: 'owner-2', business_id: null, available_kobo: 70000 }
    ],
    wallet_transactions: [
      { wallet_id: 'customer-wallet', kind: 'refund', amount_kobo: 4000, note: 'Customer refund', created_at: '2026-12-24' },
      { wallet_id: 'shop-wallet', kind: 'sale', amount_kobo: 90000, note: 'Shop sale', created_at: '2026-12-24' }
    ],
    platform_settings: [{ key: 'min_withdrawal_kobo', value: 50000 }]
  }, calls);
  const route = harness(db).get('GET /api/wallet/me');
  const res = response();

  await route(request(), res);

  assert.equal(res.body.available_kobo, 4000);
  assert.equal(res.body.transactions.length, 1);
  assert.equal(res.body.transactions[0].note, 'Customer refund');
  assert.ok(calls.some(([table, column, value]) => table === 'wallet_accounts' && column === 'owner_id' && value === 'owner-1'));
  assert.ok(calls.some(([table, column, value]) => table === 'wallet_accounts' && column === 'business_id' && value === null));
  assert.ok(calls.some(([table, column, value]) => table === 'wallet_transactions' && column === 'wallet_id' && value === 'customer-wallet'));
  assert.ok(!calls.some(([table, column, value]) => table === 'wallet_accounts' && column === 'business_id' && value === 'shop-a'));
});

test('customer payment history fails closed when full-history summary cannot be read', async () => {
  const db = makeDb({}, [], {
    get_customer_payment_summary: { message: 'payment history read failed' }
  });
  const route = harness(db).get('GET /api/wallet/customer');
  await assert.rejects(route(request(), response()), error => error.message === 'payment history read failed');
});

test('admin withdrawals fail closed when the payout queue cannot be read', async () => {
  const db = makeDb({}, [], {
    withdrawal_requests: { message: 'payout queue read failed' }
  });
  const route = harness(db).get('GET /api/admin/withdrawals');
  await assert.rejects(route(request(), response()), error => error.message === 'payout queue read failed');
});

test('admin payment settings fail closed when settings cannot be read', async () => {
  const db = makeDb({}, [], {
    platform_settings: { message: 'payment settings read failed' }
  });
  const route = harness(db).get('GET /api/admin/payment-settings');
  await assert.rejects(route(request(), response()), error => error.message === 'payment settings read failed');
});

test('admin payment settings are written through one atomic audited RPC', async () => {
  const calls = [];
  const db = makeDb({}, calls);
  const route = harness(db).get('PUT /api/admin/payment-settings');
  const res = response();

  await route(request('', { mode: 'provider_collects', commission_percent: 12 }), res);

  assert.deepEqual(res.body, { ok: true });
  const rpc = calls.find(call => call[0] === 'rpc' && call[1] === 'update_shopping_payment_settings');
  assert.ok(rpc, 'settings update must use the atomic database function');
  assert.deepEqual(rpc[2], {
    p_admin: 'owner-1',
    p_mode: 'provider_collects',
    p_commission_percent: 12
  });
  assert.equal(calls.some(call => call[0] === 'platform_settings' && call[1] === 'upsert'), false);
  assert.equal(calls.some(call => call[0] === 'financial_audit_log' && call[1] === 'insert'), false);
});

test('admin payment settings reject an atomic settings-and-audit RPC failure', async () => {
  const db = makeDb({}, [], {
    update_shopping_payment_settings: { message: 'atomic payment settings transaction failed' }
  });
  const route = harness(db).get('PUT /api/admin/payment-settings');
  await assert.rejects(
    route(request('', { mode: 'provider_collects', commission_percent: 12 }), response()),
    error => error.message === 'atomic payment settings transaction failed'
  );
});

test('atomic payment settings migration validates admin and restricts RPC execution', () => {
  const migration = fs.readFileSync(
    path.join(__dirname, '..', 'migrations', '20261224143500_atomic_shopping_payment_settings.sql'),
    'utf8'
  ).toLowerCase();
  assert.match(migration, /create or replace function public\.update_shopping_payment_settings/);
  assert.match(migration, /from public\.profiles/);
  assert.match(migration, /actor_role is distinct from 'admin'/);
  assert.match(migration, /insert into public\.platform_settings/);
  assert.match(migration, /insert into public\.financial_audit_log/);
  assert.match(migration, /revoke all on function public\.update_shopping_payment_settings/);
  assert.match(migration, /grant execute on function public\.update_shopping_payment_settings/);
});

test('payment mode fails closed when its setting cannot be read', async () => {
  const db = makeDb({}, [], {
    platform_settings: { message: 'payment mode read failed' }
  });
  const route = harness(db).get('GET /api/payments/mode');
  await assert.rejects(route(request(), response()), error => error.message === 'payment mode read failed');
});

test('seller acceptance guard fails closed when order payment status cannot be read', async () => {
  const db = makeDb({}, [], { orders: { message: 'seller order payment status read failed' } });
  const route = harness(db).get('PATCH /api/seller/orders/:id/status');
  const req = request('', { status: 'accepted' });
  req.params = { id: '11111111-1111-4111-8111-111111111111' };
  await assert.rejects(
    route(req, response(), () => {}),
    error => error.message === 'seller order payment status read failed'
  );
});

test('customer payment dashboard uses full-history database totals and bounded display rows', async () => {
  const calls = [];
  const summary = {
    today_kobo: 5000,
    month_kobo: 25000,
    year_kobo: 90000,
    payments: [{ amount_kobo: 5000, channel: 'paystack', verified_at: '2026-12-24T09:00:00Z', order_id: 'order-1', status: 'success' }]
  };
  const db = makeDb({}, calls, {
    get_customer_payment_summary: { data: summary, error: null }
  });
  const route = harness(db).get('GET /api/wallet/customer');
  const res = response();
  await route(request(), res);
  assert.deepEqual(res.body, summary);
  assert.ok(calls.some(call => call[0] === 'rpc' && call[1] === 'get_customer_payment_summary' && call[2].p_customer === 'owner-1'));
  assert.ok(!calls.some(call => call[0] === 'payment_records'));
});

test('customer payment dashboard fails closed when full-history totals cannot be read', async () => {
  const db = makeDb({}, [], {
    get_customer_payment_summary: { data: null, error: { message: 'payment summary unavailable' } }
  });
  const route = harness(db).get('GET /api/wallet/customer');
  await assert.rejects(route(request(), response()), error => error.message === 'payment summary unavailable');
});

test('customer payment summary migration uses Nigeria calendar boundaries and all successful rows', () => {
  const migration = fs.readFileSync(
    path.join(__dirname, '..', 'migrations', '20261224170000_customer_payment_summary.sql'),
    'utf8'
  );
  assert.match(migration, /create or replace function public\.get_customer_payment_summary/);
  assert.match(migration, /Africa\/Lagos/);
  assert.match(migration, /sum\(pr\.amount_kobo\) filter/);
  assert.match(migration, /where pr\.customer_id = p_customer[\s\S]*pr\.status = 'success'/);
  assert.match(migration, /order by verified_at desc[\s\S]*limit 20/);
  assert.match(migration, /grant execute on function public\.get_customer_payment_summary[\s\S]*to service_role/);
});
test('shop commission summary distinguishes collected commissions from provider amounts still owed', () => {
  const migration = fs.readFileSync(
    path.join(__dirname, '..', 'migrations', '20261224150000_business_wallet_commission_summary.sql'),
    'utf8'
  ).toLowerCase();
  assert.match(migration, /mode::text = 'jajigo_collects'[\s\S]*?or \(cr\.mode::text = 'provider_collects' and coalesce\(cr\.settled, false\)\)/);
  assert.match(migration, /where cr\.mode::text = 'provider_collects'\s+and not coalesce\(cr\.settled, false\)/);
});
