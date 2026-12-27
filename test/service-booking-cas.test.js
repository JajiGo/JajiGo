'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

test('customer acceptance of a proposed time uses status compare-and-set even when a quote is still required', () => {
  const source = fs.readFileSync(path.join(__dirname, '..', 'services.js'), 'utf8');
  assert.match(source, /if \(needsQuote\) await move\(x\.id, 'requested', \{ scheduled_at: x\.proposed_at, proposed_at: null \}\);/);
  assert.doesNotMatch(source, /if \(needsQuote\) await db\.from\('service_bookings'\)\.update/);
});

test('provider proposed-time updates use compare-and-set and notify only after the update succeeds', () => {
  const source = fs.readFileSync(path.join(__dirname, '..', 'services.js'), 'utf8');
  const start = source.indexOf("case 'propose_time':");
  const end = source.indexOf("case 'cancel':", start);
  assert.ok(start >= 0 && end > start, 'propose_time case must exist');
  const block = source.slice(start, end);
  assert.match(block, /await move\(x\.id, 'requested', \{ proposed_at: b\.scheduled_at, provider_note: b\.note \|\| null \}\);/);
  assert.ok(block.indexOf('await move(') < block.indexOf("await tell('The provider suggested another time'"));
  assert.doesNotMatch(block, /db\.from\('service_bookings'\)\.update/);
});

test('booking compare-and-set rejects database errors and concurrent status changes', () => {
  const source = fs.readFileSync(path.join(__dirname, '..', 'services.js'), 'utf8');
  assert.match(source, /const move = async \(id, from, patch\) => \{[\s\S]*?\.eq\('status', from\)\.select\('id'\)\.maybeSingle\(\);[\s\S]*?if \(error\) throw fail\(400,[\s\S]*?if \(!data\) throw fail\(409,/);
});
