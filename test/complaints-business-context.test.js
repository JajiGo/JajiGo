'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const complaintsModule = require('../complaints');

function makeDb(rows, calls = []) {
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
          const data = (rows[table] || []).filter(row =>
            filters.every(([key, value]) => row[key] === value)
          ).slice(0, max);
          return Promise.resolve({ data, error: null }).then(resolve, reject);
        }
      };
      return query;
    }
  };
}

function harness(db) {
  const routes = new Map();
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers.at(-1)); },
    post(path, ...handlers) { routes.set('POST ' + path, handlers.at(-1)); },
    patch(path, ...handlers) { routes.set('PATCH ' + path, handlers.at(-1)); }
  };
  complaintsModule({
    app, db,
    requireAuth: (_req, _res, next) => next(),
    requireRole: () => (_req, _res, next) => next(),
    wrap: fn => (req, res, next) => Promise.resolve(fn(req, res, next)).catch(error => {
      if (error && error.status) return res.status(error.status).json({ error: error.message });
      return next(error);
    }),
    validate: (schema, data) => schema.parse(data)
  });
  return routes;
}

function request(businessId = '') {
  return {
    user: { id: 'owner-1', role: 'customer' },
    query: { scope: 'business' },
    body: {},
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

const businesses = [
  { id: 'shop-a', owner_id: 'owner-1' },
  { id: 'service-a', owner_id: 'owner-1' },
  { id: 'other-shop', owner_id: 'owner-2' }
];

const complaintRows = [
  { id: 'c-shop', business_id: 'shop-a', ref: 'JG001', category: 'wrong_product', status: 'submitted', created_at: '2026-01-01', profiles: { full_name: 'Customer A' } },
  { id: 'c-service', business_id: 'service-a', ref: 'JG002', category: 'poor_service', status: 'submitted', created_at: '2026-01-02', profiles: { full_name: 'Customer B' } }
];

test('business complaint list is scoped to the selected business, independent of profile role', async () => {
  const calls = [];
  const db = makeDb({ businesses, complaints: complaintRows }, calls);
  const route = harness(db).get('GET /api/complaints');
  const res = response();

  await route(request('service-a'), res);

  assert.deepEqual(res.body.complaints.map(x => x.id), ['c-service']);
  assert.ok(calls.some(([table, column, value]) => table === 'businesses' && column === 'owner_id' && value === 'owner-1'));
  assert.ok(calls.some(([table, column, value]) => table === 'complaints' && column === 'business_id' && value === 'service-a'));
});

test('business complaint list requires selection when owner has multiple businesses', async () => {
  const db = makeDb({ businesses, complaints: complaintRows });
  const route = harness(db).get('GET /api/complaints');
  const res = response();

  await route(request(), res);

  assert.equal(res.statusCode, 409);
  assert.match(res.body.error, /BUSINESS_SELECTION_REQUIRED/);
});

test('business complaint list cannot expose another owner business', async () => {
  const db = makeDb({ businesses, complaints: complaintRows });
  const route = harness(db).get('GET /api/complaints');
  const res = response();

  await route(request('other-shop'), res);

  assert.deepEqual(res.body.complaints, []);
});
