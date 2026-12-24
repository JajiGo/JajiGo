'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const payments = require('../payments');

function harness(rpcResult = { data: [], error: null }) {
  const routes = new Map();
  const rpcCalls = [];
  const roleChecks = [];
  const app = {
    get(route, ...handlers) { routes.set('GET ' + route, handlers); },
    post(route, ...handlers) { routes.set('POST ' + route, handlers); },
    patch(route, ...handlers) { routes.set('PATCH ' + route, handlers); },
    put(route, ...handlers) { routes.set('PUT ' + route, handlers); }
  };
  payments({
    app,
    db: {
      async rpc(name, args) {
        rpcCalls.push({ name, args });
        return rpcResult;
      }
    },
    requireAuth: (_req, _res, next) => next(),
    requireRole: role => {
      roleChecks.push(role);
      return (_req, _res, next) => next();
    },
    wrap: fn => fn,
    validate: (schema, data) => schema.parse(data)
  });
  return { routes, rpcCalls, roleChecks };
}

function response() {
  return {
    statusCode: 200,
    body: null,
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; }
  };
}

test('pending wallet reconciliation is admin-protected and read-only', async () => {
  const rows = [{
    business_id: '20000000-0000-4000-8000-000000000001',
    business_name: 'Drift Shop',
    owner_id: '10000000-0000-4000-8000-000000000001',
    wallet_id: '50000000-0000-4000-8000-000000000001',
    actual_pending_kobo: 7000,
    expected_pending_kobo: 5000,
    variance_kobo: 2000,
    issue: 'pending_balance_mismatch'
  }];
  const h = harness({ data: rows, error: null });
  assert.ok(h.roleChecks.includes('admin'));
  assert.equal(h.routes.get('GET /api/admin/wallet-reconciliation').length, 4, 'admin reconciliation must be rate-limited');
  const route = h.routes.get('GET /api/admin/wallet-reconciliation').at(-1);
  const res = response();
  await route({ user: { id: '10000000-0000-4000-8000-000000000099' } }, res);

  assert.equal(res.statusCode, 200);
  assert.deepEqual(res.body.mismatches, rows);
  assert.ok(res.body.checked_at);
  assert.deepEqual(h.rpcCalls, [{
    name: 'get_pending_wallet_reconciliation',
    args: { p_admin: '10000000-0000-4000-8000-000000000099' }
  }]);
});

test('available reconciliation endpoint is admin-protected, read-only and calls its dedicated database report', async () => {
  const rows = [{ wallet_id: '50000000-0000-4000-8000-000000000002', actual_available_kobo: 12000, ledger_available_kobo: 10000, variance_kobo: 2000, unclassified_ledger_rows: 0, issue: 'available_balance_mismatch' }];
  const h = harness({ data: rows, error: null });
  assert.ok(h.roleChecks.includes('admin'));
  const route = h.routes.get('GET /api/admin/wallet-available-reconciliation').at(-1);
  const res = response();
  await route({ user: { id: '10000000-0000-4000-8000-000000000099' } }, res);
  assert.equal(res.statusCode, 200);
  assert.deepEqual(res.body.mismatches, rows);
  assert.equal(res.body.read_only, true);
  assert.equal(h.rpcCalls[0].name, 'get_available_wallet_reconciliation');
});

test('available reconciliation SQL classifies adjustments conservatively and never mutates money', () => {
  const migration = fs.readFileSync(path.join(__dirname, '..', 'migrations', '20261220_available_wallet_reconciliation_report.sql'), 'utf8');
  assert.ok(migration.includes('get_available_wallet_reconciliation'));
  assert.ok(migration.includes("'earning_released', 'withdrawal', 'credit_spent', 'credit_restored'"));
  assert.ok(migration.includes("'payment_amount_mismatch'"));
  assert.ok(migration.includes("'%order cancelled%'"));
  assert.ok(migration.includes("'%Paystack withdrawal failed%'"));
  assert.ok(migration.includes("'%Paystack withdrawal reversed%'"));
  assert.ok(migration.includes("coalesce(wt.note, '') ilike"));
  assert.ok(migration.includes("wt.kind = 'adjustment'"));
  assert.ok(migration.includes('unclassified_ledger_rows'));
  assert.ok(migration.includes('wallet_owner_mismatch'));
  assert.ok(migration.includes('revoke all on function public.get_available_wallet_reconciliation'));
  assert.ok(migration.includes('grant execute on function public.get_available_wallet_reconciliation'));
  assert.ok(!/update\s+wallet_accounts/i.test(migration));
  assert.ok(!/insert\s+into\s+wallet_transactions/i.test(migration));
});

test('wallet reconciliation database function compares pending balance with unsettled non-voided earnings and never mutates wallets', () => {
  const migration = fs.readFileSync(
    path.join(__dirname, '..', 'migrations', '20261218_pending_wallet_reconciliation_report.sql'),
    'utf8'
  );
  assert.ok(migration.includes('create or replace function public.get_pending_wallet_reconciliation'));
  assert.ok(migration.includes("cr.mode::text = 'jajigo_collects'"));
  assert.ok(migration.includes('not coalesce(cr.settled, false)'));
  assert.ok(migration.includes('not coalesce(cr.voided, false)'));
  assert.ok(migration.includes('pending_balance_mismatch'));
  assert.ok(migration.includes('missing_business_wallet'));
  assert.ok(migration.includes('wallet_owner_mismatch'));
  assert.ok(migration.includes('revoke all on function public.get_pending_wallet_reconciliation'));
  assert.ok(migration.includes('grant execute on function public.get_pending_wallet_reconciliation'));
  assert.ok(migration.includes('to service_role'));
  assert.ok(!/update\s+wallet_accounts/i.test(migration));
  assert.ok(!/insert\s+into\s+wallet_transactions/i.test(migration));
});

test('admin UI exposes the read-only reconciliation report from commission review', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.ok(html.includes('href=\"#/adminrecon\"'));
  assert.ok(html.includes("api('/admin/wallet-reconciliation')"));
  assert.ok(html.includes('Neither report moves money.'));
  assert.ok(html.includes("api('/admin/wallet-available-reconciliation')"));
  assert.ok(html.includes('Unclassified entries:'));
});

test('business wallet summary aggregates all non-voided commission records and enforces owner scope', () => {
  const migration = fs.readFileSync(
    path.join(__dirname, '..', 'migrations', '20261224150000_business_wallet_commission_summary.sql'),
    'utf8'
  );
  assert.match(migration, /create or replace function public\.get_business_wallet_commission_summary/);
  assert.match(migration, /b\.id = p_business[\s\S]*b\.owner_id = p_owner[\s\S]*b\.marketplace::text = 'shopping'/);
  assert.match(migration, /sum\(cr\.gross_kobo\)/);
  assert.match(migration, /sum\(cr\.commission_kobo\)/);
  assert.match(migration, /cr\.mode::text = 'provider_collects'[\s\S]*not coalesce\(cr\.settled, false\)/);
  assert.match(migration, /and not coalesce\(cr\.voided, false\)/);
  assert.match(migration, /revoke all on function public\.get_business_wallet_commission_summary/);
  assert.match(migration, /grant execute on function public\.get_business_wallet_commission_summary/);
});
