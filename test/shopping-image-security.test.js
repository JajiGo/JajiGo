'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { businessImagePath, isRealImage } = require('../shopping-image-security');

const base = 'https://example.supabase.co';
const shopA = '11111111-1111-4111-8111-111111111111';
const shopB = '22222222-2222-4222-8222-222222222222';
const file = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jpg';

test('accepts an image stored under the selected business folder', () => {
  assert.equal(businessImagePath(`${base}/storage/v1/object/public/product-images/${shopA}/${file}`, base, 'product-images', shopA), `${shopA}/${file}`);
});

test('rejects another business folder and cross-origin URLs', () => {
  assert.equal(businessImagePath(`${base}/storage/v1/object/public/product-images/${shopB}/${file}`, base, 'product-images', shopA), null);
  assert.equal(businessImagePath(`https://attacker.example/storage/v1/object/public/product-images/${shopA}/${file}`, base, 'product-images', shopA), null);
});

test('rejects URL credentials, wrong bucket, query strings, traversal, and malformed UUIDs', () => {
  assert.equal(businessImagePath(`https://user:pass@example.supabase.co/storage/v1/object/public/product-images/${shopA}/${file}`, base, 'product-images', shopA), null);
  assert.equal(businessImagePath(`${base}/storage/v1/object/public/covers/${shopA}/${file}`, base, 'product-images', shopA), null);
  assert.equal(businessImagePath(`${base}/storage/v1/object/public/product-images/${shopA}/${file}?x=1`, base, 'product-images', shopA), null);
  assert.equal(businessImagePath(`${base}/storage/v1/object/public/product-images/${shopA}/..%2F${file}`, base, 'product-images', shopA), null);
  assert.equal(businessImagePath(`${base}/storage/v1/object/public/product-images/${shopA}/fake.jpg`, base, 'product-images', shopA), null);
  assert.equal(businessImagePath(`${base}/storage/v1/object/public/product-images/not-a-uuid/${file}`, base, 'product-images', shopA), null);
  assert.equal(businessImagePath(`${base}/storage/v1/object/public/product-images/${shopA}/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.exe`, base, 'product-images', shopA), null);
});

test('checks image signatures and minimum structure rather than trusting extensions', () => {
  assert.equal(isRealImage(Buffer.from([0xff, 0xd8, 0xff, 0x00])), true);
  const png = Buffer.alloc(24);
  Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(png);
  Buffer.from('IHDR').copy(png, 12);
  assert.equal(isRealImage(png), true);
  assert.equal(isRealImage(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])), false);
  assert.equal(isRealImage(Buffer.from('not an image')), false);
  assert.equal(isRealImage(null), false);
});
