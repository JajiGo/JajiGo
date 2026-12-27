'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

test('seller review access is restricted to an explicitly selected approved owned shop', () => {
  const source = fs.readFileSync(path.join(__dirname, '..', 'reviews.js'), 'utf8');
  const start = source.indexOf('async function myShopId(req)');
  const end = source.indexOf('\n  app.get(\'/api/seller/reviews\'', start);
  assert.notEqual(start, -1, 'seller business resolver must exist');
  assert.notEqual(end, -1, 'seller review route must follow the resolver');
  const resolver = source.slice(start, end);

  assert.match(resolver, /\.eq\('owner_id', req\.user\.id\)/);
  assert.match(resolver, /\.eq\('marketplace', 'shopping'\)/);
  assert.match(resolver, /if \(requestedId\) q = q\.eq\('id', requestedId\)/);
  assert.match(resolver, /BUSINESS_SELECTION_REQUIRED/);
  assert.match(resolver, /business\.verification !== 'approved'/);
  assert.match(resolver, /return business\.id/);

  const sellerRoutes = source.slice(end);
  assert.match(sellerRoutes, /app\.get\('\/api\/seller\/reviews'[\s\S]*?myShopId\(req\)/);
  assert.match(sellerRoutes, /app\.put\('\/api\/seller\/reviews\/:id\/reply'[\s\S]*?myShopId\(req\)/);
});
