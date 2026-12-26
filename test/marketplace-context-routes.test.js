'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const shopping = require('../shopping');
const services = require('../services');

function makeDb(tables, calls = []) {
  return {
    from(table) {
      const filters = [];
      let max = Infinity;
      const query = {
        select() { return query; },
        eq(column, value) { filters.push([column, value]); calls.push([table, column, value]); return query; },
        order() { return query; },
        limit(value) { max = value; return query; },
        then(resolve, reject) {
          const rows = (tables[table] || []).filter(row =>
            filters.every(([key, value]) => row[key] === value)
          ).slice(0, max);
          return Promise.resolve({ data: rows, error: null }).then(resolve, reject);
        }
      };
      return query;
    }
  };
}

function capture(register) {
  const routes = new Map();
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers.at(-1)); },
    post(path, ...handlers) { routes.set('POST ' + path, handlers.at(-1)); },
    put(path, ...handlers) { routes.set('PUT ' + path, handlers.at(-1)); },
    patch(path, ...handlers) { routes.set('PATCH ' + path, handlers.at(-1)); },
    delete(path, ...handlers) { routes.set('DELETE ' + path, handlers.at(-1)); }
  };
  register(app);
  return routes;
}

function response() {
  return {
    statusCode: 200,
    body: null,
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; }
  };
}

function request(userId, businessId = '') {
  return {
    user: { id: userId },
    body: {},
    query: {},
    get(name) { return name === 'x-business-id' ? businessId : ''; }
  };
}

const businesses = [
  { id: 'shop-a', owner_id: 'owner-1', marketplace: 'shopping', verification: 'approved', created_at: '2026-01-01' },
  { id: 'shop-b', owner_id: 'owner-1', marketplace: 'shopping', verification: 'approved', created_at: '2026-01-02' },
  { id: 'service-a', owner_id: 'owner-1', marketplace: 'services', verification: 'approved', created_at: '2026-01-03' },
  { id: 'other-shop', owner_id: 'owner-2', marketplace: 'shopping', verification: 'approved', created_at: '2026-01-04' }
];

test('seller orders are restricted to the explicitly selected owned shop', async () => {
  const calls = [];
  const db = makeDb({
    businesses,
    orders: [
      { id: 'order-a', business_id: 'shop-a', status: 'pending' },
      { id: 'order-b', business_id: 'shop-b', status: 'pending' },
      { id: 'order-other', business_id: 'other-shop', status: 'pending' }
    ]
  }, calls);
  const routes = capture(app => shopping({
    app, db, requireAuth: (_req, _res, next) => next(), requireRole: () => (_req, _res, next) => next(),
    wrap: fn => fn, validate: (schema, data) => schema.parse(data), audit() {}, SUPABASE_URL: 'https://example.supabase.co'
  }));
  const res = response();
  await routes.get('GET /api/seller/orders')(request('owner-1', 'shop-a'), res);
  assert.deepEqual(res.body.orders.map(x => x.id), ['order-a']);
  assert.ok(calls.some(([table, column, value]) => table === 'businesses' && column === 'owner_id' && value === 'owner-1'));
  assert.ok(calls.some(([table, column, value]) => table === 'orders' && column === 'business_id' && value === 'shop-a'));
});

test('seller routes reject another owner business even when its ID is supplied', async () => {
  const db = makeDb({ businesses, orders: [] });
  const routes = capture(app => shopping({
    app, db, requireAuth: (_req, _res, next) => next(), requireRole: () => (_req, _res, next) => next(),
    wrap: fn => fn, validate: (schema, data) => schema.parse(data), audit() {}, SUPABASE_URL: 'https://example.supabase.co'
  }));
  await assert.rejects(
    routes.get('GET /api/seller/orders')(request('owner-1', 'other-shop'), response()),
    error => error.status === 403
  );
});

test('provider bookings are restricted to the selected services business', async () => {
  const calls = [];
  const db = makeDb({
    businesses,
    service_bookings: [
      { id: 'booking-a', business_id: 'service-a', status: 'requested', at_customer_location: false, profiles: { full_name: 'Customer One' } },
      { id: 'booking-other', business_id: 'service-b', status: 'requested', at_customer_location: false, profiles: { full_name: 'Customer Two' } }
    ]
  }, calls);
  const routes = capture(app => services({
    app, db, requireAuth: (_req, _res, next) => next(), requireRole: () => (_req, _res, next) => next(),
    wrap: fn => fn, validate: (schema, data) => schema.parse(data), SUPABASE_URL: 'https://example.supabase.co'
  }));
  const res = response();
  await routes.get('GET /api/provider/bookings')(request('owner-1', 'service-a'), res);
  assert.deepEqual(res.body.bookings.map(x => x.id), ['booking-a']);
  assert.ok(calls.some(([table, column, value]) => table === 'businesses' && column === 'marketplace' && value === 'services'));
  assert.ok(calls.some(([table, column, value]) => table === 'service_bookings' && column === 'business_id' && value === 'service-a'));
});

test('provider routes reject a shopping business ID', async () => {
  const db = makeDb({ businesses, service_bookings: [] });
  const routes = capture(app => services({
    app, db, requireAuth: (_req, _res, next) => next(), requireRole: () => (_req, _res, next) => next(),
    wrap: fn => fn, validate: (schema, data) => schema.parse(data), SUPABASE_URL: 'https://example.supabase.co'
  }));
  await assert.rejects(
    routes.get('GET /api/provider/bookings')(request('owner-1', 'shop-a'), response()),
    error => error.status === 403
  );
});

test('seller order status transitions re-check selected business ownership in the final update', () => {
  const fs = require('node:fs');
  const path = require('node:path');
  const source = fs.readFileSync(path.join(__dirname, '..', 'shopping.js'), 'utf8');
  assert.match(source, /\.update\(\{ status: b\.status, cancel_reason: null, updated_at: new Date\(\)\.toISOString\(\) \}\)[\s\S]*?\.eq\('id', o\.id\)\.eq\('business_id', shop\.id\)\.eq\('status', o\.status\)/);
});
