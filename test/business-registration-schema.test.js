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
