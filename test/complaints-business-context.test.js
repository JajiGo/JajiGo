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
        maybeSingle() { const data = (rows[table] || []).filter(row => filters.every(([key, value]) => row[key] === value)).slice(0, 1); return Promise.resolve({ data: data[0] || null, error: null }); },
        then(resolve, reject) {
          const data = (rows[table] || []).filter(row =>
            filters.every(([key, value]) => row[key] === value)
          ).slice(0, max);
          return Promise.resolve({ data, error: null }).then(resolve, reject);
        }
      };
      return query;
    },
    storage: { from() { return { createSignedUrl: async () => ({ data: null, error: null }) }; } }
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

function request(businessId = '', role = 'customer') {
  return {
    user: { id: 'owner-1', role },
    params: { id: '00000000-0000-4000-8000-000000000001' },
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
  { id: '00000000-0000-4000-8000-000000000001', business_id: 'service-a', ref: 'JG002', category: 'poor_service', status: 'submitted', created_at: '2026-01-02', profiles: { full_name: 'Customer B' } }
];

test('business complaint list is scoped to the selected business, independent of profile role', async () => {
  const calls = [];
  const db = makeDb({ businesses, complaints: complaintRows }, calls);
  const route = harness(db).get('GET /api/complaints');
  const res = response();

  await route(request('service-a'), res);

  assert.deepEqual(res.body.complaints.map(x => x.id), ['00000000-0000-4000-8000-000000000001']);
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

const complaintDetailRows = [{
  id: '00000000-0000-4000-8000-000000000001',
  business_id: 'service-a',
  customer_id: 'customer-1',
  category: 'poor_service',
  description: 'The service was not completed.',
  status: 'submitted',
  created_at: '2026-01-02',
  businesses: { id: 'service-a', name: 'Barber', public_id: 'JS000001', owner_id: 'owner-1' },
  profiles: { full_name: 'Customer B', public_id: 'JC000001', phone: '08000000000' }
}];

test('complaint detail requires explicit business selection for multi-business owners', async () => {
  const db = makeDb({ complaints: complaintDetailRows, businesses });
  const route = harness(db).get('GET /api/complaints/:id');
  const res = response();

  await route(request('', 'provider'), res, () => {});

  assert.equal(res.statusCode, 409);
  assert.match(res.body.error, /BUSINESS_SELECTION_REQUIRED/);
});

test('complaint detail rejects a different business selected by the same owner', async () => {
  const db = makeDb({ complaints: complaintDetailRows, businesses });
  const route = harness(db).get('GET /api/complaints/:id');
  const res = response();

  await route(request('shop-a', 'provider'), res, () => {});

  assert.equal(res.statusCode, 404);
  assert.equal(res.body.error, 'Complaint not found');
});

test('complaint detail allows the exact selected business', async () => {
  const db = makeDb({ complaints: complaintDetailRows, businesses });
  const route = harness(db).get('GET /api/complaints/:id');
  const res = response();

  await route(request('service-a', 'provider'), res, () => {});

  assert.equal(res.statusCode, 200);
  assert.equal(res.body.complaint.id, '00000000-0000-4000-8000-000000000001');
  assert.equal(res.body.role, 'business');
});

test('complaint messages cannot be posted from another selected business context', async () => {
  const db = makeDb({ complaints: complaintDetailRows, businesses });
  const route = harness(db).get('POST /api/complaints/:id/messages');
  const req = request('shop-a', 'provider');
  req.body = { body: 'Please investigate this case.' };
  const res = response();

  await route(req, res, () => {});

  assert.equal(res.statusCode, 404);
  assert.equal(res.body.error, 'Complaint not found');
});
