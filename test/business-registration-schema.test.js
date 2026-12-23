'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const businessSchema = require('../business-schema');

for (const marketplace of ['shopping', 'services']) {
  test(`${marketplace} registration accepts a registered category`, () => {
    const result = businessSchema.safeParse({
      marketplace,
      name: 'JajiGo Business',
      business_type_id: 3,
    });
    assert.equal(result.success, true);
  });

  test(`${marketplace} registration accepts and trims a custom category`, () => {
    const result = businessSchema.safeParse({
      marketplace,
      name: 'JajiGo Business',
      custom_type: '  Solar and inverter services  ',
    });
    assert.equal(result.success, true);
    assert.equal(result.data.custom_type, 'Solar and inverter services');
  });

  test(`${marketplace} registration rejects a missing category`, () => {
    const result = businessSchema.safeParse({
      marketplace,
      name: 'JajiGo Business',
    });
    assert.equal(result.success, false);
  });
}

test('registration rejects whitespace-only custom categories', () => {
  const result = businessSchema.safeParse({
    marketplace: 'shopping',
    name: 'JajiGo Business',
    custom_type: '   ',
  });
  assert.equal(result.success, false);
});

test('registration rejects non-positive registered category IDs', () => {
  for (const business_type_id of [0, -1]) {
    const result = businessSchema.safeParse({
      marketplace: 'services',
      name: 'JajiGo Business',
      business_type_id,
    });
    assert.equal(result.success, false);
  }
});

test('registration rejects ambiguous registered and custom categories', () => {
  const result = businessSchema.safeParse({
    marketplace: 'shopping',
    name: 'JajiGo Business',
    business_type_id: 2,
    custom_type: 'Electronics',
  });
  assert.equal(result.success, false);
});

test('registration rejects string category IDs instead of coercing client input', () => {
  const result = businessSchema.safeParse({
    marketplace: 'shopping',
    name: 'JajiGo Business',
    business_type_id: '3',
  });
  assert.equal(result.success, false);
});

const { isActiveBusinessCategory } = require('../business-category');

function categoryDb(response) {
  const calls = [];
  const query = {
    select(...args) { calls.push(['select', ...args]); return this; },
    eq(...args) { calls.push(['eq', ...args]); return this; },
    maybeSingle() { return Promise.resolve(response); },
  };
  return {
    calls,
    db: {
      from(table) {
        calls.push(['from', table]);
        return query;
      },
    },
  };
}

test('registered category lookup is scoped to the requested active marketplace category', async () => {
  const mock = categoryDb({ data: { id: 3 }, error: null });
  assert.equal(await isActiveBusinessCategory(mock.db, 'shopping', 3), true);
  assert.deepEqual(mock.calls, [
    ['from', 'provider_business_types'],
    ['select', 'id'],
    ['eq', 'id', 3],
    ['eq', 'marketplace', 'shopping'],
    ['eq', 'is_active', true],
  ]);
});

test('registered category lookup rejects missing, inactive, or cross-marketplace categories', async () => {
  const mock = categoryDb({ data: null, error: null });
  assert.equal(await isActiveBusinessCategory(mock.db, 'services', 3), false);
});

test('registered category lookup propagates database errors instead of accepting an unchecked category', async () => {
  const failure = new Error('category lookup unavailable');
  const mock = categoryDb({ data: null, error: failure });
  await assert.rejects(
    isActiveBusinessCategory(mock.db, 'shopping', 3),
    (error) => error === failure,
  );
});

test('registered category lookup fails closed for unknown marketplace values', async () => {
  const mock = categoryDb({ data: { id: 3 }, error: null });
  assert.equal(await isActiveBusinessCategory(mock.db, 'unknown', 3), false);
  assert.deepEqual(mock.calls, []);
});
