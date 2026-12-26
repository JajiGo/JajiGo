'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const payments = require('../payments');

const previousSecret = process.env.PAYSTACK_SECRET_KEY;

function makeHarness(payoutsEnabled = false) {
  const routes = new Map();
  const rpcCalls = [];
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers.at(-1)); },
    post(path, ...handlers) { routes.set('POST ' + path, handlers.at(-1)); },
    put(path, ...handlers) { routes.set('PUT ' + path, handlers.at(-1)); },
    patch(path, ...handlers) { routes.set('PATCH ' + path, handlers.at(-1)); }
  };
  payments({
    app,
    db: { async rpc(name, args) { rpcCalls.push({ name, args }); return { data: 'withdrawal-1', error: null }; } },
    requireAuth: (_req, _res, next) => next(),
    requireRole: () => (_req, _res, next) => next(),
    wrap: fn => fn,
    validate: (schema, data) => schema.parse(data),
    payoutsEnabled
  });
  return { routes, rpcCalls };
}

function response() {
  return {
    statusCode: 200, body: null,
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; }
  };
}

function installPaystackMock(accountName = 'Aisha Bello') {
  const previousFetch = global.fetch;
  global.fetch = async url => ({
    ok: true,
    async json() {
      if (String(url).includes('/bank/resolve?')) {
        return { status: true, data: { account_number: '0123456789', account_name: accountName } };
      }
      return {
        status: true,
        data: [
          { name: 'Test Bank', code: '044', type: 'nuban', active: true, is_deleted: false },
          { name: 'Inactive Bank', code: '099', type: 'nuban', active: false, is_deleted: false },
          { name: 'Mobile Money', code: '999', type: 'mobile_money', active: true, is_deleted: false }
        ]
      };
    }
  });
  return () => { global.fetch = previousFetch; };
}

test('bank list returns only active Nigerian NUBAN banks from Paystack', async () => {
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_bank_unit_test';
  const restore = installPaystackMock();
  try {
    const { routes } = makeHarness();
    const res = response();
    await routes.get('GET /api/payments/banks')({}, res);
    assert.deepEqual(res.body.banks, [{ code: '044', name: 'Test Bank' }]);
  } finally {
    restore();
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});

test('account resolution returns Paystack-confirmed account name and bank code', async () => {
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_bank_unit_test';
  const restore = installPaystackMock('Aisha Bello');
  try {
    const { routes } = makeHarness();
    const res = response();
    await routes.get('POST /api/payments/resolve-account')({
      body: { bank_code: '044', account_number: '0123456789' }
    }, res);
    assert.deepEqual(res.body, {
      bank_code: '044', bank_name: 'Test Bank',
      account_number: '0123456789', account_name: 'Aisha Bello'
    });
  } finally {
    restore();
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});

test('customer withdrawal requests fail closed while the full payout lifecycle is disabled', async () => {
  const previousFetch = global.fetch;
  let providerCalls = 0;
  global.fetch = async () => { providerCalls += 1; throw new Error('Paystack must not be called'); };
  try {
    const { routes, rpcCalls } = makeHarness();
    await assert.rejects(routes.get('POST /api/wallet/withdraw')({
      user: { id: 'customer-1' },
      body: {
        amount_kobo: 75000, bank_code: '044',
        account_number: '0123456789', account_name: 'Aisha Bello'
      }
    }, response()), error => error.status === 503);
    assert.equal(providerCalls, 0);
    assert.equal(rpcCalls.length, 0);
  } finally {
    global.fetch = previousFetch;
  }
});


test('enabled customer withdrawal passes Paystack-verified bank details to the customer wallet RPC', async () => {
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_bank_unit_test';
  const previousFetch = global.fetch;
  global.fetch = async url => ({
    ok: true,
    async json() {
      if (String(url).includes('/bank/resolve?')) {
        return { status: true, data: { account_number: '0123456789', account_name: 'Aisha Bello' } };
      }
      return { status: true, data: [{ name: 'Test Bank', code: '044', type: 'nuban', active: true, is_deleted: false }] };
    }
  });
  try {
    const { routes, rpcCalls } = makeHarness(true);
    const res = response();
    await routes.get('POST /api/wallet/withdraw')({
      user: { id: 'customer-1' },
      body: {
        amount_kobo: 75000, bank_code: '044',
        account_number: '0123456789', account_name: 'Aisha Bello'
      }
    }, res);
    assert.equal(res.statusCode, 201);
    assert.deepEqual(rpcCalls, [{
      name: 'request_withdrawal',
      args: {
        p_user: 'customer-1',
        p_amount: 75000,
        p_bank_name: 'Test Bank',
        p_bank_code: '044',
        p_acct: '0123456789',
        p_acct_name: 'Aisha Bello'
      }
    }]);
  } finally {
    global.fetch = previousFetch;
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});
