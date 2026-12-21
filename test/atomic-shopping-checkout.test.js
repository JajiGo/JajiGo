'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const migration = fs.readFileSync(path.join(__dirname, '..', 'migrations', '20261216_atomic_shopping_checkout.sql'), 'utf8');
const shopping = fs.readFileSync(path.join(__dirname, '..', 'shopping.js'), 'utf8');
const frontend = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');

test('atomic checkout RPC performs all shop orders inside one database function', () => {
  assert.match(migration, /create or replace function public\.create_shopping_checkout/);
  assert.match(migration, /security definer[\s\S]*set search_path = public/i);
  assert.match(migration, /for update of c, p, b/i);
  assert.match(migration, /update public\.products[\s\S]*stock = stock - v_item\.quantity/i);
  assert.match(migration, /insert into public\.orders/i);
  assert.match(migration, /insert into public\.order_items/i);
  assert.match(migration, /delete from public\.shopping_cart_items/i);
});

test('checkout is all-or-nothing and idempotent for a customer request key', () => {
  assert.match(migration, /unique \(customer_id, request_key\)/i);
  assert.match(migration, /on conflict \(customer_id, request_key\) do nothing/i);
  assert.match(migration, /'replayed', true/i);
  assert.match(migration, /jsonb_array_elements/);
  assert.match(migration, /set response = v_response/i);
  assert.match(migration, /created_at_idx/);
  assert.match(migration, /interval '90 days'/);
  assert.match(migration, /CHECKOUT_STOCK/i);
  assert.match(migration, /CHECKOUT_UNAVAILABLE/i);
});

test('checkout RPC is not directly executable by public or authenticated roles', () => {
  assert.match(migration, /revoke all on function public\.create_shopping_checkout[\s\S]*from public, anon, authenticated/i);
  assert.match(migration, /grant execute on function public\.create_shopping_checkout[\s\S]*to service_role/i);
});

test('HTTP checkout delegates order, stock and cart mutations to the RPC', () => {
  const start = shopping.indexOf("app.post('/api/shopping/orders'");
  const end = shopping.indexOf('// ---------- CUSTOMER ORDERS ----------', start);
  assert.ok(start >= 0 && end > start);
  const route = shopping.slice(start, end);
  assert.match(route, /db\.rpc\('create_shopping_checkout'/);
  assert.doesNotMatch(route, /from\('orders'\)\.insert/);
  assert.doesNotMatch(route, /rpc\('adjust_stock'/);
  assert.match(route, /p_request_key: requestKey/);
});

test('browser reuses checkout key after uncertain network result and clears it when cart changes', () => {
  assert.match(frontend, /sessionStorage\.getItem\('jg_checkout_request_key'\)/);
  assert.match(frontend, /checkout_key:key/);
  assert.match(frontend, /clearCheckoutRequestKey\(\)/);
});

test('cancellation and rejection restore stock atomically through a backward-compatible RPC', () => {
  const cancelMigration = fs.readFileSync(
    path.join(__dirname, '..', 'migrations', '20261216_cancel_shopping_order_atomic.sql'),
    'utf8'
  );
  assert.match(cancelMigration, /create or replace function public\.cancel_shopping_order_atomic/);
  assert.match(cancelMigration, /where id = p_order_id[\s\S]*and customer_id = p_customer_id/);
  assert.match(cancelMigration, /and business_id = p_business_id/);
  assert.match(cancelMigration, /and status = p_expected_status/);
  assert.match(cancelMigration, /update public\.products[\s\S]*set stock = p\.stock \+ x\.quantity/i);
  assert.match(cancelMigration, /grant execute[\s\S]*to service_role/i);
  assert.match(cancelMigration, /p_target_status is null/);
  assert.match(cancelMigration, /marketplace::text = 'shopping'/);
  assert.match(shopping, /rpc\('cancel_shopping_order_atomic'/);
  assert.doesNotMatch(shopping, /restoreStock\(/);
});

test('checkout delivery codes use cryptographic randomness', () => {
  assert.match(migration, /gen_random_bytes\(4\)/);
  assert.doesNotMatch(migration, /floor\(random\(\) \* 900000\)/);
});

test('idempotent checkout replay refreshes paid and wallet-credit state', () => {
  const payments = fs.readFileSync(path.join(__dirname, '..', 'payments.js'), 'utf8');
  assert.match(migration, /'payment_status', o\.payment_status/);
  assert.match(migration, /'credit_applied_kobo', o\.credit_applied_kobo/);
  assert.match(payments, /apply_shopping_checkout_credit/);
  assert.match(payments, /body\.credit = Array\.isArray\(data\)/);
});

test('paid-order cancellation rolls back if seller pending earnings cannot be reversed', () => {
  const refundMigration = fs.readFileSync(
    path.join(__dirname, '..', 'migrations', '20261216_guard_paid_order_refund_reversal.sql'),
    'utf8'
  );
  assert.match(refundMigration, /create or replace function public\.orders_cancel_money/);
  assert.match(refundMigration, /pending_kobo >= cr\.net_kobo/);
  assert.match(refundMigration, /join public\.businesses b[\s\S]*b\.owner_id = wa\.owner_id/);
  assert.match(refundMigration, /get diagnostics reversed = row_count/i);
  assert.match(refundMigration, /if reversed <> 1 then[\s\S]*raise exception/i);
  assert.ok(refundMigration.indexOf('raise exception') < refundMigration.indexOf('perform refund_to_wallet'));
  assert.match(refundMigration, /REFUND_REVERSAL_FAILED/);
});

test('wallet credit for all checkout orders is one atomic database transaction', () => {
  const creditMigration = fs.readFileSync(
    path.join(__dirname, '..', 'migrations', '20261216_atomic_shopping_checkout_credit.sql'),
    'utf8'
  );
  const payments = fs.readFileSync(path.join(__dirname, '..', 'payments.js'), 'utf8');
  const frontend = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.match(creditMigration, /create or replace function public\.apply_shopping_checkout_credit/);
  assert.match(creditMigration, /p_use boolean default true/);
  assert.match(creditMigration, /else 0[\s\S]*end;/);
  assert.match(creditMigration, /order by o\.id[\s\S]*for update of o/i);
  assert.match(creditMigration, /from public\.wallet_accounts[\s\S]*for update/i);
  assert.ok(creditMigration.indexOf('perform wa.id') < creditMigration.indexOf('v_wallet_id := public.customer_wallet_id'));
  assert.match(creditMigration, /join public\.businesses b[\s\S]*b\.owner_id = wa\.owner_id/);
  assert.match(creditMigration, /v_settlement := public\.settle_credit_order/);
  assert.match(creditMigration, /grant execute[\s\S]*to service_role/i);
  assert.match(payments, /db\.rpc\('apply_shopping_checkout_credit'/);
  assert.match(payments, /p_use: use/);
  assert.doesNotMatch(payments, /for \(const o of body\.orders\)/);
  assert.match(frontend, /credits\.every\(x=>x\.paid\)/);
});
