'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const migration = fs.readFileSync(
  path.join(__dirname, '..', 'migrations', '20261215_fix_payment_settlement_lock_order.sql'),
  'utf8'
);

test('payment settlement locks the order before the payment record', () => {
  const orderLock = migration.indexOf('from orders\n  where id = v_order_id\n  for update');
  const paymentLock = migration.indexOf('from payment_records\n  where reference = p_reference\n  for update');
  assert.notEqual(orderLock, -1, 'order row must be locked');
  assert.notEqual(paymentLock, -1, 'payment row must be locked');
  assert.ok(orderLock < paymentLock, 'order lock must be acquired before payment lock');
});

test('payment settlement preserves duplicate and invalid-order refund guards', () => {
  assert.match(migration, /pr\.status in \\(\'success\', \'refunded\'\\)/);
  assert.match(migration, /status = \'success\'[\s\S]*?id <> pr\.id/);
  assert.match(migration, /o\.status in \\(\'cancelled\', \'rejected\'\\)/);
  assert.match(migration, /perform refund_to_wallet\\(/);
  assert.match(migration, /perform apply_settlement\\(pr\.id\\)/);
});
