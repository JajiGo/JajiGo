'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const extras = require('../extras');

function harness(product) {
  const calls = [];
  const db = {
    from(table) {
      const filters = [];
      const q = {
        select() { return q; },
        eq(k, v) { filters.push([k, v]); return q; },
        order() { return q; },
        limit() { return q; },
        update(patch) {
          calls.push({ table, patch, filters: [...filters] });
          const updateQuery = {
            eq(k, v) { filters.push([k, v]); return updateQuery; },
            select() { return updateQuery; },
            maybeSingle() {
              return Promise.resolve({
                data: table === 'products' && product.business_id === filters.find(x => x[0] === 'business_id')?.[1]
                  && product.id === filters.find(x => x[0] === 'id')?.[1] ? { id: product.id } : null,
                error: null
              });
            }
          };
          return updateQuery;
        },
        then(resolve, reject) {
          const rows = table === 'businesses'
            ? [{ id: '00000000-0000-4000-8000-000000000001', owner_id: 'owner-1', marketplace: 'shopping', morning_rush_approved: true }]
            : [];
          return Promise.resolve({ data: rows.filter(row => filters.every(([k, v]) => row[k] === v)), error: null }).then(resolve, reject);
        }
      };
      return q;
    }
  };
  const routes = new Map();
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers.at(-1)); },
    post(path, ...handlers) { routes.set('POST ' + path, handlers.at(-1)); },
    put(path, ...handlers) { routes.set('PUT ' + path, handlers.at(-1)); },
    patch(path, ...handlers) { routes.set('PATCH ' + path, handlers.at(-1)); },
    delete(path, ...handlers) { routes.set('DELETE ' + path, handlers.at(-1)); },
    use() {}
  };
  extras({
    app, db, requireAuth: (_req, _res, next) => next(),
    requireRole: () => (_req, _res, next) => next(),
    wrap: fn => fn, validate: (schema, data) => schema.parse(data),
    SUPABASE_URL: 'https://example.supabase.co'
  });
  return { route: routes.get('PATCH /api/seller/products/:id/morning'), calls };
}

function req(enabled) {
  return {
    user: { id: 'owner-1' }, body: { is_morning_rush: enabled }, query: {},
    params: { id: '00000000-0000-4000-8000-000000000002' }, get: () => '00000000-0000-4000-8000-000000000001'
  };
}
function res() {
  return { statusCode: 200, body: null, status(c) { this.statusCode = c; return this; }, json(b) { this.body = b; return this; } };
}

test('disabling Morning Rush never grants admin product approval', async () => {
  const { route, calls } = harness({ id: '00000000-0000-4000-8000-000000000002', business_id: '00000000-0000-4000-8000-000000000001' });
  const response = res();
  await route(req(false), response);
  assert.deepEqual(calls[0].patch, { is_morning_rush: false, morning_rush_status: null });
  assert.equal(Object.hasOwn(calls[0].patch, 'is_approved'), false);
  assert.equal(response.body.ok, true);
});

test('enabling Morning Rush still sends the product for admin approval', async () => {
  const { route, calls } = harness({ id: '00000000-0000-4000-8000-000000000002', business_id: '00000000-0000-4000-8000-000000000001' });
  await route(req(true), res());
  assert.deepEqual(calls[0].patch, {
    is_morning_rush: true, morning_rush_status: 'pending', is_approved: false
  });
});
