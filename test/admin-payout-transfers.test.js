'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const payments = require('../payments');

const baseWithdrawal = () => ({
  id: '80000000-0000-4000-8000-000000000001',
  amount_kobo: 25000,
  bank_name: 'Test Bank',
  bank_code: '044',
  account_number: '0123456789',
  account_name: 'Aisha Bello',
  status: 'pending',
  transfer_reference: null,
  transfer_recipient_code: null,
  transfer_code: null,
  transfer_status: 'not_started',
  funds_released_at: null
});

function makeHarness({ withdrawal = baseWithdrawal(), payoutsEnabled = true, rpcResult = null } = {}) {
  const routes = new Map();
  const rpcCalls = [];
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers.at(-1)); },
    post(path, ...handlers) { routes.set('POST ' + path, handlers.at(-1)); },
    put(path, ...handlers) { routes.set('PUT ' + path, handlers.at(-1)); },
    patch(path, ...handlers) { routes.set('PATCH ' + path, handlers.at(-1)); }
  };
  const db = {
    from(table) {
      assert.equal(table, 'withdrawal_requests');
      const builder = {
        select() { return this; },
        eq() { return this; },
        async maybeSingle() { return { data: withdrawal, error: null }; }
      };
      return builder;
    },
    async rpc(name, args) {
      rpcCalls.push({ name, args });
      if (rpcResult) return rpcResult(name, args);
      if (name === 'prepare_withdrawal_transfer') {
        return { data: { status: withdrawal.transfer_reference ? 'already_prepared' : 'prepared', transfer_status: withdrawal.transfer_status || 'pending' }, error: null };
      }
      if (name === 'set_withdrawal_transfer_state') {
        return { data: { status: args.p_status }, error: null };
      }
      if (name === 'release_uncreated_withdrawal_transfer') return { data: { status: 'funds_released' }, error: null };
      if (name === 'record_paystack_withdrawal_event') {
        if (Number(args.p_amount_kobo) !== Number(withdrawal.amount_kobo)) return { data: { status: 'verification_mismatch' }, error: null };
        if (['pending','otp','received','unknown'].includes(args.p_transfer_status)) return { data: { status: 'non_final' }, error: null };
        return { data: { status: 'success_verified' }, error: null };
      }
      if (name === 'record_legacy_paid_withdrawal_verification') {
        return { data: { status: 'legacy_transfer_verified', withdrawal_id: args.p_id }, error: null };
      }
      return { data: null, error: null };
    }
  };
  payments({
    app, db, payoutsEnabled,
    requireAuth: (_req, _res, next) => next(),
    requireRole: role => { assert.equal(role, 'admin'); return (_req, _res, next) => next(); },
    wrap: fn => fn,
    validate: (schema, data) => schema.parse(data)
  });
  return { routes, rpcCalls, withdrawal };
}

function response() {
  return {
    statusCode: 200, body: null,
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; },
    sendStatus(code) { this.statusCode = code; return this; }
  };
}

function installPaystackMock({ transferStatus = 'otp', verifiedStatus = 'pending', mismatch = false, initiationError = null, verifyNotFound = false, initiationServerError = false } = {}) {
  const previousFetch = global.fetch;
  const calls = [];
  global.fetch = async (url, options = {}) => {
    calls.push({ url: String(url), method: options.method || 'GET', body: options.body || null });
    const path = String(url).replace('https://api.paystack.co', '');
    let data;
    if (path.startsWith('/bank?')) {
      data = [{ name: 'Test Bank', code: '044', type: 'nuban', active: true, is_deleted: false }];
    } else if (path.startsWith('/bank/resolve?')) {
      data = { account_number: '0123456789', account_name: 'Aisha Bello' };
    } else if (path === '/transferrecipient') {
      data = {
        recipient_code: 'RCP_test_123', type: 'nuban', currency: 'NGN',
        name: 'Aisha Bello', active: true, is_deleted: false,
        details: { account_number: '0123456789', bank_code: '044' }
      };
    } else if (path === '/transferrecipient/RCP_test_123') {
      data = {
        recipient_code: 'RCP_test_123', type: 'nuban', currency: 'NGN',
        name: 'Aisha Bello', active: true, is_deleted: false,
        details: { account_number: '0123456789', bank_code: '044' }
      };
    } else if (path === '/transfer') {
      if (initiationError || initiationServerError) {
        return { ok: false, status: initiationServerError ? 500 : 400, async json() { return { status: false, message: initiationError || 'Temporary Paystack error' }; } };
      }
      const payload = JSON.parse(options.body || '{}');
      data = {
        reference: payload.reference,
        status: transferStatus,
        amount: 25000,
        currency: 'NGN',
        transfer_code: 'TRF_test_123'
      };
    } else if (path === '/transfer/finalize_transfer') {
      data = {
        reference: 'jajigo_wd_0123456789abcdef01234567',
        status: 'success',
        amount: 25000,
        currency: 'NGN',
        transfer_code: 'TRF_test_123'
      };
    } else if (path.startsWith('/transfer/verify/')) {
      if (verifyNotFound) {
        return { ok: false, status: 404, async json() { return { status: false, message: 'Transfer not found' }; } };
      }
      data = {
        reference: decodeURIComponent(path.split('/').pop()),
        status: mismatch ? 'success' : verifiedStatus,
        amount: mismatch ? 24999 : 25000,
        currency: 'NGN',
        transfer_code: 'TRF_test_123',
        recipient: {
          recipient_code: 'RCP_test_123',
          details: { account_number: '0123456789', bank_code: '044' }
        }
      };
    } else {
      throw new Error('Unexpected Paystack request: ' + path);
    }
    return { ok: true, async json() { return { status: true, data }; } };
  };
  return { calls, restore() { global.fetch = previousFetch; } };
}

const adminRequest = (id, body = {}) => ({
  user: { id: 'admin-1' }, params: { id }, body
});

test('admin transfer initiation creates one recipient, persists one reference, and records OTP state', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_admin_transfer';
  const mock = installPaystackMock({ transferStatus: 'otp' });
  try {
    const h = makeHarness();
    const route = h.routes.get('POST /api/admin/withdrawals/:id/initiate-transfer');
    const res = response();
    await route(adminRequest(h.withdrawal.id), res);

    assert.equal(res.statusCode, 200);
    assert.equal(res.body.status, 'otp');
    assert.equal(res.body.otp_required, true);
    assert.equal(mock.calls.filter(x => x.url.endsWith('/transferrecipient')).length, 1);
    assert.equal(mock.calls.filter(x => x.url.endsWith('/transfer')).length, 1);
    assert.equal(h.rpcCalls[0].name, 'prepare_withdrawal_transfer');
    assert.match(res.body.reference, /^jajigo_wd_[a-f0-9]{24}$/);
    assert.equal(h.rpcCalls[0].args.p_reference, res.body.reference);
    assert.ok(h.rpcCalls.some(x => x.name === 'set_withdrawal_transfer_state' && x.args.p_status === 'otp'));
  } finally {
    mock.restore();
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});

test('admin initiation is idempotent when the same pending reference is already on Paystack', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_admin_transfer';
  const mock = installPaystackMock({ verifiedStatus: 'pending' });
  try {
    const withdrawal = {
      ...baseWithdrawal(),
      transfer_reference: 'jajigo_wd_0123456789abcdef01234567',
      transfer_recipient_code: 'RCP_test_123',
      transfer_status: 'pending'
    };
    const h = makeHarness({ withdrawal });
    const route = h.routes.get('POST /api/admin/withdrawals/:id/initiate-transfer');
    const res = response();
    await route(adminRequest(withdrawal.id), res);

    assert.equal(res.statusCode, 200);
    assert.equal(res.body.status, 'non_final');
    assert.equal(mock.calls.some(x => x.url.endsWith('/transfer')), false);
    assert.equal(mock.calls.some(x => x.url.includes('/transfer/verify/')), true);
    assert.equal(h.rpcCalls.filter(x => x.name === 'record_paystack_withdrawal_event').length, 1);
  } finally {
    mock.restore();
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});

test('admin OTP finalization verifies the completed transfer before recording success', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_admin_transfer';
  const mock = installPaystackMock({ verifiedStatus: 'success' });
  try {
    const withdrawal = {
      ...baseWithdrawal(),
      transfer_reference: 'jajigo_wd_0123456789abcdef01234567',
      transfer_recipient_code: 'RCP_test_123',
      transfer_code: 'TRF_test_123',
      transfer_status: 'otp'
    };
    const h = makeHarness({ withdrawal });
    const route = h.routes.get('POST /api/admin/withdrawals/:id/finalize-transfer');
    const res = response();
    await route(adminRequest(withdrawal.id, { otp: '123456' }), res);

    assert.equal(res.statusCode, 200);
    assert.equal(res.body.status, 'success_verified');
    assert.equal(mock.calls.some(x => x.url.endsWith('/transfer/finalize_transfer')), true);
    assert.equal(mock.calls.some(x => x.url.includes('/transfer/verify/')), true);
    assert.equal(h.rpcCalls.filter(x => x.name === 'record_paystack_withdrawal_event').length, 1);
  } finally {
    mock.restore();
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});

test('admin reconciliation refuses a verified amount mismatch without changing payout state', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_admin_transfer';
  const mock = installPaystackMock({ mismatch: true, verifiedStatus: 'success' });
  try {
    const withdrawal = {
      ...baseWithdrawal(),
      transfer_reference: 'jajigo_wd_0123456789abcdef01234567',
      transfer_recipient_code: 'RCP_test_123',
      transfer_status: 'pending'
    };
    const h = makeHarness({ withdrawal });
    const route = h.routes.get('POST /api/admin/withdrawals/:id/reconcile-transfer');
    await assert.rejects(route(adminRequest(withdrawal.id), response()), error => error.status === 409);
    assert.equal(h.rpcCalls.filter(x => x.name === 'record_paystack_withdrawal_event').length, 1);
  } finally {
    mock.restore();
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});

test('legacy paid withdrawal can attach only verified Paystack evidence without moving wallet funds', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_admin_transfer';
  const mock = installPaystackMock({ verifiedStatus: 'success' });
  try {
    const withdrawal = {
      ...baseWithdrawal(),
      bank_code: null,
      status: 'paid',
      transfer_status: 'unknown'
    };
    const h = makeHarness({ withdrawal });
    const route = h.routes.get('POST /api/admin/withdrawals/:id/reconcile-transfer');
    const res = response();
    await route(adminRequest(withdrawal.id, {
      reference: 'legacy_ref_123456789'
    }), res);

    assert.equal(res.statusCode, 200);
    assert.equal(res.body.status, 'legacy_transfer_verified');
    assert.equal(mock.calls.filter(x => x.url.includes('/transfer/verify/')).length, 1);
    assert.equal(mock.calls.some(x => x.url.endsWith('/transfer')), false);
    const call = h.rpcCalls.find(x => x.name === 'record_legacy_paid_withdrawal_verification');
    assert.ok(call);
    assert.equal(call.args.p_reference, 'legacy_ref_123456789');
    assert.equal(call.args.p_amount_kobo, 25000);
    assert.equal(call.args.p_currency, 'NGN');
    assert.equal(call.args.p_account_number, '0123456789');
    assert.equal(call.args.p_bank_code, '044');
    assert.equal(mock.calls.some(x => x.url.startsWith('https://api.paystack.co/bank?')), true);
    assert.equal(call.args.p_transfer_status, 'success');
  } finally {
    mock.restore();
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});

test('legacy paid withdrawal refuses mismatched Paystack evidence without calling the database', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_admin_transfer';
  const mock = installPaystackMock({ mismatch: true, verifiedStatus: 'success' });
  try {
    const withdrawal = {
      ...baseWithdrawal(),
      bank_code: null,
      status: 'paid',
      transfer_status: 'unknown'
    };
    const h = makeHarness({ withdrawal });
    const route = h.routes.get('POST /api/admin/withdrawals/:id/reconcile-transfer');
    await assert.rejects(
      route(adminRequest(withdrawal.id, { reference: 'legacy_ref_123456789' }), response()),
      error => error.status === 400 || error.status === 409
    );
    assert.equal(h.rpcCalls.some(x => x.name === 'record_legacy_paid_withdrawal_verification'), false);
  } finally {
    mock.restore();
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});

test('admin transfer initiation stays disabled by default and never contacts Paystack', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_admin_transfer';
  const previousFetch = global.fetch;
  let calls = 0;
  global.fetch = async () => { calls += 1; throw new Error('must not call Paystack'); };
  try {
    const h = makeHarness({ payoutsEnabled: false });
    await assert.rejects(
      h.routes.get('POST /api/admin/withdrawals/:id/initiate-transfer')(adminRequest(h.withdrawal.id), response()),
      error => error.status === 503
    );
    assert.equal(calls, 0);
    assert.equal(h.rpcCalls.length, 0);
  } finally {
    global.fetch = previousFetch;
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});

test('definitive Paystack 4xx plus verify-not-found releases the reservation once', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_admin_transfer';
  const mock = installPaystackMock({ initiationError: 'Insufficient transfer balance', verifyNotFound: true });
  try {
    const h = makeHarness();
    const route = h.routes.get('POST /api/admin/withdrawals/:id/initiate-transfer');
    const res = response();
    await route(adminRequest(h.withdrawal.id), res);

    assert.equal(res.statusCode, 409);
    assert.equal(res.body.status, 'funds_released');
    assert.equal(h.rpcCalls.some(x => x.name === 'release_uncreated_withdrawal_transfer'), true);
    assert.equal(h.rpcCalls.some(x => x.name === 'record_paystack_withdrawal_event'), false);
  } finally {
    mock.restore();
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});

test('ambiguous Paystack 5xx does not release reserved wallet funds', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_admin_transfer';
  const mock = installPaystackMock({ initiationServerError: true });
  try {
    const h = makeHarness();
    const route = h.routes.get('POST /api/admin/withdrawals/:id/initiate-transfer');
    await assert.rejects(route(adminRequest(h.withdrawal.id), response()), error => error.providerStatus === 500);
    assert.equal(h.rpcCalls.some(x => x.name === 'release_uncreated_withdrawal_transfer'), false);
  } finally {
    mock.restore();
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});

test('duplicate reference plus verify-not-found stays frozen instead of refunding', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  process.env.PAYSTACK_SECRET_KEY = 'sk_test_admin_transfer';
  const mock = installPaystackMock({ initiationError: 'Duplicate reference', verifyNotFound: true });
  try {
    const h = makeHarness();
    await assert.rejects(
      h.routes.get('POST /api/admin/withdrawals/:id/initiate-transfer')(adminRequest(h.withdrawal.id), response()),
      error => error.status === 409
    );
    assert.equal(h.rpcCalls.some(x => x.name === 'release_uncreated_withdrawal_transfer'), false);
  } finally {
    mock.restore();
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
  }
});

