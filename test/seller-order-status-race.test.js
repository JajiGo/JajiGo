'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const source = fs.readFileSync(path.join(__dirname, '..', 'shopping.js'), 'utf8');
const start = source.indexOf("app.patch('/api/seller/orders/:id/status'");
const end = source.indexOf('// ---------- SELLER: PRODUCTS ----------', start);
assert.notEqual(start, -1, 'seller order status route must exist');
assert.notEqual(end, -1, 'seller products section must follow the status route');
const route = source.slice(start, end);

test('seller status transition verifies its conditional update changed one row', () => {
  assert.match(route, /\.eq\('status', o\.status\)\.select\('id'\)\.maybeSingle\(\)/);
  assert.match(route, /if \(!updated\) throw fail\(409,/);
});

test('a losing concurrent status request cannot restore stock or notify', () => {
  const guard = route.indexOf("if (!updated) throw fail(409");
  const restore = route.indexOf("await restoreStock(o.id)");
  const notify = route.indexOf("await notify(o.customer_id");
  assert.ok(guard >= 0 && restore > guard && notify > guard);
});
