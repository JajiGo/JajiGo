'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const shopping = require('../shopping');

function setup(rows) {
  const calls = [];
  let route;
  const rangeCalls = [];
  const db = { from(table) {
    assert.equal(table, 'businesses');
    let start = 0, end = 49, filters = [];
    const q = {
      select(fields, options) { calls.push(['select', fields, options]); return q; },
      eq(key, value) { calls.push(['eq', key, value]); return q; },
      order(key, options) { calls.push(['order', key, options]); return q; },
      or(expression) { calls.push(['or', expression]); return q; },
      range(a, b) { start = a; end = b; calls.push(['range', a, b]); rangeCalls.push([a, b]); return q; },
      then(resolve, reject) { return Promise.resolve({ data: rows.slice(start, end + 1), count: rows.length, error: null }).then(resolve, reject); }
    };
    return q;
  }};
  const app = { get(path, ...handlers) { if (path === '/api/shopping/shops') route = handlers.at(-1); }, post() {}, put() {}, patch() {}, delete() {} };
  shopping({ app, db, requireAuth: () => {}, requireRole: () => {}, wrap: fn => fn,
    validate: (schema, data) => schema.parse(data), audit: () => {}, SUPABASE_URL: '' });
  return { route, calls, rangeCalls };
}
const res = () => ({ body: null, json(value) { this.body = value; return this; } });

test('shop discovery applies bounded pagination and reports the next page', async () => {
  const rows = Array.from({ length: 70 }, (_, i) => ({ id: String(i) }));
  const { route, calls } = setup(rows), out = res();
  await route({ query: { limit: '20', offset: '20' } }, out);
  assert.equal(out.body.shops.length, 20);
  assert.deepEqual(out.body.pagination, { limit: 20, offset: 20, total: 70, has_more: true, next_offset: 40 });
  assert.ok(calls.some(x => x[0] === 'range' && x[1] === 20 && x[2] === 39));
  assert.ok(calls.some(x => x[0] === 'order' && x[1] === 'id' && x[2]?.ascending === true));
});

test('shop discovery searches shop name, address, and custom category', async () => {
  const { route, calls } = setup([{ id: 'shop-1' }]), out = res();
  await route({ query: { q: 'phone repair' } }, out);
  const search = calls.find(x => x[0] === 'or');
  assert.ok(search);
  assert.match(search[1], /name\.ilike/);
  assert.match(search[1], /address\.ilike/);
  assert.match(search[1], /custom_type\.ilike/);
});

test('shop discovery clamps oversized page sizes and unsafe offsets', async () => {
  const { route, calls } = setup([]), out = res();
  await route({ query: { limit: '999', offset: '-9' } }, out);
  assert.equal(out.body.pagination.limit, 50);
  assert.equal(out.body.pagination.offset, 0);
  assert.ok(calls.some(x => x[0] === 'range' && x[1] === 0 && x[2] === 49));
});


test('shop search preserves Unicode letters and removes query filter syntax', async () => {
  const { route, calls } = setup([{ id: 'shop-1' }]), out = res();
  await route({ query: { q: 'café phone, repair%' } }, out);
  const search = calls.find(x => x[0] === 'or');
  assert.ok(search);
  assert.match(search[1], /name\.ilike\.%café phone  repair%/);
  assert.doesNotMatch(search[1], /%café phone, repair%%/);
});


test('shop discovery does not broaden punctuation-only searches to every shop', async () => {
  const { route } = setup([{ id: 'shop-1' }, { id: 'shop-2' }]), out = res();
  await route({ query: { q: '%%% !!!' } }, out);
  assert.deepEqual(out.body.shops, []);
  assert.deepEqual(out.body.pagination, { limit: 50, offset: 0, total: 0, has_more: false, next_offset: null });
});

test('shop discovery returns no next offset when the final page is exactly full', async () => {
  const rows = Array.from({ length: 50 }, (_, i) => ({ id: String(i) }));
  const { route, rangeCalls } = setup(rows), out = res();
  await route({ query: { limit: '50', offset: '0' } }, out);
  assert.equal(out.body.shops.length, 50);
  assert.equal(out.body.pagination.has_more, false);
  assert.equal(out.body.pagination.next_offset, null);
  assert.deepEqual(rangeCalls, [[0, 49]]);
});
