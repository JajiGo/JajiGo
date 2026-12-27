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
  const orderSelect = migration.indexOf('select * into o');
  const orderLock = migration.indexOf('for update', orderSelect);
  const paymentSelect = migration.indexOf('select * into pr');
  const paymentLock = migration.indexOf('for update', paymentSelect);
  assert.notEqual(orderSelect, -1, 'order row must be selected');
  assert.notEqual(paymentSelect, -1, 'payment row must be selected');
  assert.notEqual(orderLock, -1, 'order row must be locked');
  assert.notEqual(paymentLock, -1, 'payment row must be locked');
  assert.ok(orderLock < paymentSelect, 'order lock must be acquired before payment selection');
  assert.ok(paymentLock > orderLock, 'payment lock must follow order lock');
});

test('payment settlement preserves duplicate and invalid-order refund guards', () => {
  assert.ok(migration.includes("pr.marketplace::text <> 'shopping'"));
  assert.ok(migration.includes("pr.mode::text <> 'jajigo_collects'"));
  assert.ok(migration.includes("b.marketplace::text = 'shopping'"));
  assert.ok(migration.includes("'unsupported_payment_scope'"));
  assert.ok(migration.includes("'payment_unsupported_scope_refunded'"));
  assert.ok(migration.includes("return jsonb_build_object('status', 'refunded_to_wallet'"));
  assert.ok(migration.includes("if pr.status in ('success', 'refunded')"));
  const refundRetryGuard = migration.indexOf("if pr.status in ('success', 'refunded') then");
  const unsupportedScopeGuard = migration.indexOf("if pr.marketplace::text <> 'shopping'");
  assert.ok(refundRetryGuard >= 0 && unsupportedScopeGuard >= 0);
  assert.ok(refundRetryGuard < unsupportedScopeGuard,
    'already-refunded payments must return before any wallet-credit refund branch');
  assert.ok(migration.includes("and status = 'success'"));
  assert.ok(migration.includes("id <> pr.id"));
  assert.ok(migration.includes("if o.status in ('cancelled', 'rejected')"));
  assert.ok(migration.includes('perform refund_to_wallet('));
  assert.ok(migration.includes('perform apply_settlement(pr.id)'));
  assert.ok(migration.includes('revoke all on function public.settle_payment(text, bigint, text, jsonb)'));
  assert.ok(migration.includes('to service_role;'));
});


test('Paystack initialization refuses non-Shopping orders before creating a payment', () => {
  const paymentsSource = fs.readFileSync(path.join(__dirname, '..', 'payments.js'), 'utf8');
  assert.ok(paymentsSource.includes("businesses(marketplace)"));
  assert.ok(paymentsSource.includes("o.businesses.marketplace !== 'shopping'"));
});
