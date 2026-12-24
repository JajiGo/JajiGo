'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const shopping = require('../shopping');

function setup({ registered = [], custom = [], registeredError = null, customError = null } = {}) {
  const calls = [];
  let route;
  const results = { provider_business_types: { data: registered, error: registeredError }, businesses: { data: custom, error: customError } };
  const db = { from(table) {
    let query = { table, filters: [] };
    const q = {
      select(fields) { query.fields = fields; return q; },
      eq(key, value) { query.filters.push(['eq', key, value]); return q; },
      not(key, operator, value) { query.filters.push(['not', key, operator, value]); return q; },
      order(key, options) { query.orders = query.orders || []; query.orders.push([key, options]); return q; },
      limit(value) { query.limit = value; return q; },
      range(start, end) { query.range = [start, end]; return q; },
      then(resolve, reject) {
        calls.push(query);
        const result = results[table] || { data: [], error: null };
        const data = query.range && result.data
          ? result.data.slice(query.range[0], query.range[1] + 1)
          : result.data;
        return Promise.resolve({ ...result, data }).then(resolve, reject);
      }
    };
    return q;
  }};
  const app = { get(path, ...handlers) { if (path === '/api/shopping/shop-types') route = handlers.at(-1); }, post() {}, put() {}, patch() {}, delete() {} };
  shopping({ app, db, requireAuth: () => {}, requireRole: () => {}, wrap: fn => fn,
    validate: (schema, data) => schema.parse(data), audit: () => {}, SUPABASE_URL: '' });
  return { route, calls };
}
const res = () => ({ body: null, json(value) { this.body = value; return this; } });

test('shop type catalog combines all active registered and approved custom types', async () => {
  const { route, calls } = setup({
    registered: [{ name: 'Barber' }, { name: 'Food' }, { name: 'Barber' }, { name: '  ' }],
    custom: [{ custom_type: 'Generator repair' }, { custom_type: 'Food' }, { custom_type: ' Generator repair ' }, { custom_type: null }]
  });
  const out = res();
  await route({ query: {} }, out);
  assert.deepEqual(out.body.shop_types, ['Barber', 'Food', 'Generator repair']);
  assert.deepEqual(calls.map(x => x.table).sort(), ['businesses', 'provider_business_types']);
  assert.ok(calls.some(x => x.table === 'provider_business_types' && x.filters.some(f => f[0] === 'eq' && f[1] === 'marketplace' && f[2] === 'shopping')));
  assert.ok(calls.some(x => x.table === 'businesses' && x.filters.some(f => f[0] === 'eq' && f[1] === 'verification' && f[2] === 'approved')));
  const customQuery = calls.find(x => x.table === 'businesses');
  assert.deepEqual(customQuery.orders, [['custom_type', undefined], ['id', { ascending: true }]]);
});

test('shop type catalog fails closed when either source query fails', async () => {
  const { route } = setup({ registered: [{ name: 'Barber' }], customError: new Error('database unavailable') });
  await assert.rejects(() => route({ query: {} }, res()), /database unavailable/);
});



test('shop type catalog paginates approved custom types beyond the database row cap', async () => {
  const custom = Array.from({ length: 501 }, (_, i) => ({ custom_type: `Type ${String(i).padStart(3, '0')}` }));
  custom[500] = { custom_type: 'Zulu specialist' };
  const { route, calls } = setup({ custom });
  const out = res();
  await route({ query: {} }, out);
  assert.ok(out.body.shop_types.includes('Zulu specialist'));
  assert.deepEqual(calls.filter(x => x.table === 'businesses').map(x => x.range), [[0, 499], [500, 999]]);
});
