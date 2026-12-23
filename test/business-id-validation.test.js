'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

for (const file of ['payments.js', 'services.js', 'shopping.js', 'reviews.js']) {
  test(file + ' rejects malformed selected business IDs before querying Supabase', () => {
    const source = fs.readFileSync(path.join(__dirname, '..', file), 'utf8');
    const resolverStart = file === 'payments.js'
      ? source.indexOf("app.post('/api/wallet/seller-withdraw'")
      : file === 'services.js'
        ? source.indexOf('async function myBiz(req)')
        : file === 'shopping.js'
          ? source.indexOf('async function myShop(req)')
          : source.indexOf('async function myShopId(req)');
    assert.notEqual(resolverStart, -1, 'business resolver must exist');
    const requestedIdAt = source.indexOf('const requestedId = String(', resolverStart);
    assert.notEqual(requestedIdAt, -1, 'resolver must read selected business ID');
    const validationAt = source.indexOf('if (requestedId)', requestedIdAt);
    const queryAt = source.indexOf("db.from('businesses')", requestedIdAt);
    assert.notEqual(validationAt, -1, 'selected business ID must be validated');
    assert.ok(queryAt === -1 || validationAt < queryAt, 'UUID validation must happen before database lookup');
    assert.match(source.slice(requestedIdAt, Math.min(source.length, requestedIdAt + 400)), /uuid\(requestedId\)|z\.string\(\)\.uuid\(\)\.safeParse\(requestedId\)/);
  });
}
