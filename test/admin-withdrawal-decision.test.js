'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const payments = require('../payments');
const fs = require('node:fs');
const path = require('node:path');

function harness(rpcResult = { error: null }) {
  const routes = new Map();
  const rpcCalls = [];
  const roleChecks = [];
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers); },
    post(path, ...handlers) { routes.set('POST ' + path, handlers); },
    patch(path, ...handlers) { routes.set('PATCH ' + path, handlers); },
    put(path, ...handlers) { routes.set('PUT ' + path, handlers); }
  };
  payments({
    app,
    db: { async rpc(name, args) { rpcCalls.push({ name, args }); return rpcResult; } },
    requireAuth: (_req, _res, next) => next(),
    requireRole: role => { roleChecks.push(role); return (_req, _res, next) => next(); },
    wrap: fn => fn,
    validate: (schema, data) => schema.parse(data)
  });
  return { routes, rpcCalls, roleChecks };
}

function response() {
  return { statusCode: 200, body: null,
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; } };
}

function request(action, note) {
  return { user: { id: 'admin-1' }, params: { id: '00000000-0000-4000-8000-000000000001' },
    body: { action, ...(note === undefined ? {} : { note }) } };
}

test('admin withdrawal decision route is protected by the admin role', () => {
  const h = harness();
  assert.ok(h.roleChecks.length >= 2);
  assert.ok(h.roleChecks.every(role => role === 'admin'));
});

test('rejecting a withdrawal requires an explanatory note and never calls the RPC', async () => {
  const h = harness();
  const route = h.routes.get('PATCH /api/admin/withdrawals/:id').at(-1);
  await assert.rejects(route(request('reject'), response()), /A reason is required/);
  assert.equal(h.rpcCalls.length, 0);
});

test('admin decision delegates the exact withdrawal ID and action to the atomic database function', async () => {
  const h = harness();
  const route = h.routes.get('PATCH /api/admin/withdrawals/:id').at(-1);
  const res = response();
  await route(request('reject', 'Incorrect bank details'), res);
  assert.deepEqual(h.rpcCalls, [{
    name: 'decide_withdrawal',
    args: {
      p_id: '00000000-0000-4000-8000-000000000001',
      p_admin: 'admin-1',
      p_action: 'reject',
      p_note: 'Incorrect bank details'
    }
  }]);
  assert.deepEqual(res.body, { ok: true });
});

test('manual paid decision is blocked in the API before reaching an un-migrated database', async () => {
  const h = harness();
  const route = h.routes.get('PATCH /api/admin/withdrawals/:id').at(-1);
  await assert.rejects(route(request('paid'), response()), error =>
    error.status === 409 && /verified Paystack transfer flow/.test(error.message)
  );
  assert.equal(h.rpcCalls.length, 0);
});

test('already-decided withdrawals are not treated as a second successful decision', async () => {
  const h = harness({ error: { message: 'already_decided' } });
  const route = h.routes.get('PATCH /api/admin/withdrawals/:id').at(-1);
  await assert.rejects(route(request('reject', 'Duplicate decision'), response()), /already decided/);
  assert.equal(h.rpcCalls.length, 1);
});

test('migration keeps withdrawal decision atomic and prevents duplicate wallet refunds', () => {
  const migration = fs.readFileSync(path.join(__dirname, '..', 'migrations', '20261216_harden_admin_withdrawal_decisions.sql'), 'utf8');
  assert.ok(migration.includes('create or replace function public.decide_withdrawal'));
  assert.ok(migration.includes('for update;'));
  assert.ok(migration.includes("raise exception 'already_decided'"));
  assert.ok(migration.includes('set available_kobo = available_kobo + wr.amount_kobo'));
  assert.ok(migration.includes('revoke all on function public.decide_withdrawal'));
  assert.ok(migration.includes('from public, anon, authenticated'));
  assert.ok(migration.includes('grant execute on function public.decide_withdrawal'));
  assert.ok(migration.includes('to service_role'));
});


test('admin UI does not offer manual payout completion while transfer integration is unavailable', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.ok(html.includes('New payouts are paused. No transfer has been started.'));
  assert.ok(html.includes('data-a="wdreconcile"'), 'existing transfers remain reconcilable while new payouts are paused');
  assert.ok(!html.includes('data-a="wdpay"'));
  assert.ok(!html.includes('wdpay:async'));
});
