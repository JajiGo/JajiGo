'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const payments = require('../payments');
const {
  verifyPaystackWebhookSignature,
  normalizeTransferStatus,
  isConclusiveTransferStatus,
  assertVerifiedTransferMatchesWithdrawal
} = require('../payout-transfers');

const secret = 'test_secret_for_signature_checks';
const webhookSecret = 'test_webhook_signing_secret';
const rawBody = Buffer.from('{ "event":"transfer.success", "data":{"amount":68000} }');

test('legacy Paystack webhook signature verifies the exact raw bytes', () => {
  const signature = crypto.createHmac('sha512', secret).update(rawBody).digest('hex');
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, secret }), true);
  assert.equal(verifyPaystackWebhookSignature({ rawBody: Buffer.from(rawBody.toString().replace(/ /g, '')), signature, secret }), false);
});

test('current Paystack-Signature verifies timestamped v1 signature', () => {
  const now = 1766000000;
  const timestamp = String(now);
  const digest = crypto.createHmac('sha512', webhookSecret).update(timestamp + '.').update(rawBody).digest('hex');
  const signature = 't=' + timestamp + ',v1=whk_test:' + digest;
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, webhookSecret, nowSeconds: now }), true);
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, secret, nowSeconds: now + 301 }), false);
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, secret, nowSeconds: now - 301 }), false);
});

test('webhook signatures reject tampering and malformed signatures', () => {
  const signature = crypto.createHmac('sha512', secret).update(rawBody).digest('hex');
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature: '0'.repeat(128), secret }), false);
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, secret: '' }), false);
  assert.equal(verifyPaystackWebhookSignature({ rawBody: null, signature, secret }), false);
});

test('timestamped Paystack-Signature accepts either key during webhook-secret rotation', () => {
  const timestamp = String(1766000000);
  const oldDigest = crypto.createHmac('sha512', 'old_webhook_secret').update(timestamp + '.').update(rawBody).digest('hex');
  const activeDigest = crypto.createHmac('sha512', webhookSecret).update(timestamp + '.').update(rawBody).digest('hex');
  const signature = 't=' + timestamp + ',v1=whk_old:' + oldDigest + ',v1=whk_active:' + activeDigest;
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, webhookSecrets: ['old_webhook_secret', webhookSecret], nowSeconds: 1766000000 }), true);
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, webhookSecret, nowSeconds: 1766000000 }), true);
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, webhookSecrets: ['unrelated_secret'], nowSeconds: 1766000000 }), false);
});

test('timestamped Paystack-Signature rejects duplicate timestamps and malformed key IDs', () => {
  const timestamp = String(1766000000);
  const digest = crypto.createHmac('sha512', webhookSecret).update(timestamp + '.').update(rawBody).digest('hex');
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature: 't=' + timestamp + ',t=' + timestamp + ',v1=whk_active:' + digest, webhookSecret, nowSeconds: 1766000000 }), false);
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature: 't=' + timestamp + ',v1=bad-key:' + digest, webhookSecret, nowSeconds: 1766000000 }), false);
});

test('timestamped Paystack-Signature requires the dedicated webhook signing secret', () => {
  const timestamp = String(1766000000);
  const digest = crypto.createHmac('sha512', webhookSecret).update(timestamp + '.').update(rawBody).digest('hex');
  const signature = 't=' + timestamp + ',v1=whk_test:' + digest;
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, secret, nowSeconds: 1766000000 }), false);
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, webhookSecret, nowSeconds: 1766000000 }), true);
});

test('only known final provider states are conclusive', () => {
  assert.equal(normalizeTransferStatus('OTP'), 'otp');
  assert.equal(normalizeTransferStatus('something_new'), 'unknown');
  for (const status of ['pending', 'otp', 'received']) assert.equal(isConclusiveTransferStatus(status), false);
  for (const status of ['success', 'reversed', 'failed', 'abandoned', 'blocked', 'rejected']) {
    assert.equal(isConclusiveTransferStatus(status), true);
  }
});

test('verified successful transfer must match reference, amount, NGN and destination bank account', () => {
  const withdrawal = {
    transfer_reference: 'jajigo_wd_1234567890123456',
    amount_kobo: 68000,
    account_number: '0123456789',
    bank_code: '044',
    transfer_recipient_code: 'RCP_test123'
  };
  const transfer = {
    status: 'success',
    reference: withdrawal.transfer_reference,
    amount: 68000,
    currency: 'NGN',
    recipient: {
      recipient_code: 'RCP_test123',
      details: { account_number: '0123456789', bank_code: '044' }
    }
  };
  assert.equal(assertVerifiedTransferMatchesWithdrawal(transfer, withdrawal), true);
  assert.throws(() => assertVerifiedTransferMatchesWithdrawal({ ...transfer, amount: 67999 }, withdrawal), /transfer_amount_mismatch/);
  assert.throws(() => assertVerifiedTransferMatchesWithdrawal({ ...transfer, reference: 'other' }, withdrawal), /transfer_reference_mismatch/);
  assert.throws(() => assertVerifiedTransferMatchesWithdrawal({ ...transfer, currency: 'USD' }, withdrawal), /transfer_currency_mismatch/);
  assert.throws(() => assertVerifiedTransferMatchesWithdrawal({
    ...transfer, recipient: { ...transfer.recipient, details: { account_number: '9999999999', bank_code: '044' } }
  }, withdrawal), /transfer_recipient_mismatch/);
  assert.throws(() => assertVerifiedTransferMatchesWithdrawal({ ...transfer, status: 'pending' }, withdrawal), /transfer_not_successful/);
});


function webhookRouteHarness(db = {}) {
  const routes = new Map();
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers); },
    post(path, ...handlers) { routes.set('POST ' + path, handlers); },
    patch(path, ...handlers) { routes.set('PATCH ' + path, handlers); },
    put(path, ...handlers) { routes.set('PUT ' + path, handlers); }
  };
  payments({
    app, db,
    requireAuth: (_req, _res, next) => next(),
    requireRole: () => (_req, _res, next) => next(),
    wrap: fn => fn,
    validate: (schema, data) => schema.parse(data)
  });
  return routes.get('POST /api/payments/webhook').at(-1);
}

function webhookResponse() {
  return { code: null, sendStatus(code) { this.code = code; return this; } };
}

test('payment webhook route accepts the timestamped Paystack-Signature header', async () => {
  const previous = process.env.PAYSTACK_SECRET_KEY;
  const previousWebhookSecret = process.env.PAYSTACK_WEBHOOK_SECRET;
  process.env.PAYSTACK_SECRET_KEY = secret;
  process.env.PAYSTACK_WEBHOOK_SECRET = webhookSecret;
  try {
    const route = webhookRouteHarness();
    const body = Buffer.from('{"event":"test.event"}');
    const timestamp = String(Math.floor(Date.now() / 1000));
    const digest = crypto.createHmac('sha512', webhookSecret).update(timestamp + '.').update(body).digest('hex');
    const res = webhookResponse();
    await route({
      rawBody: body,
      headers: { 'paystack-signature': 't=' + timestamp + ',v1=whk_test:' + digest },
      body: { event: 'test.event' }
    }, res);
    assert.equal(res.code, 200);
  } finally {
    if (previous === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previous;
    if (previousWebhookSecret === undefined) delete process.env.PAYSTACK_WEBHOOK_SECRET;
    else process.env.PAYSTACK_WEBHOOK_SECRET = previousWebhookSecret;
  }
});

test('legacy API-key signature is rejected when a dedicated webhook secret is configured', async () => {
  const previous = process.env.PAYSTACK_SECRET_KEY;
  const previousWebhookSecret = process.env.PAYSTACK_WEBHOOK_SECRET;
  process.env.PAYSTACK_SECRET_KEY = secret;
  process.env.PAYSTACK_WEBHOOK_SECRET = webhookSecret;
  try {
    const route = webhookRouteHarness();
    const body = Buffer.from('{"event":"test.event"}');
    const digest = crypto.createHmac('sha512', secret).update(body).digest('hex');
    const res = webhookResponse();
    await route({ rawBody: body, headers: { 'x-paystack-signature': digest }, body: { event: 'test.event' } }, res);
    assert.equal(res.code, 401);
  } finally {
    if (previous === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previous;
    if (previousWebhookSecret === undefined) delete process.env.PAYSTACK_WEBHOOK_SECRET;
    else process.env.PAYSTACK_WEBHOOK_SECRET = previousWebhookSecret;
  }
});

test('payment webhook route retains legacy signature support and rejects invalid signatures', async () => {
  const previous = process.env.PAYSTACK_SECRET_KEY;
  process.env.PAYSTACK_SECRET_KEY = secret;
  try {
    const route = webhookRouteHarness();
    const body = Buffer.from('{"event":"test.event"}');
    const digest = crypto.createHmac('sha512', secret).update(body).digest('hex');
    const valid = webhookResponse();
    await route({ rawBody: body, headers: { 'x-paystack-signature': digest }, body: { event: 'test.event' } }, valid);
    assert.equal(valid.code, 200);

    const invalid = webhookResponse();
    await route({ rawBody: body, headers: { 'paystack-signature': 't=1,v1=bad' }, body: { event: 'test.event' } }, invalid);
    assert.equal(invalid.code, 401);
  } finally {
    if (previous === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previous;
  }
});


test('transfer webhook verifies provider status before calling the database state machine', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  const previousWebhookSecret = process.env.PAYSTACK_WEBHOOK_SECRET;
  const previousFetch = global.fetch;
  const calls = [];
  process.env.PAYSTACK_SECRET_KEY = secret;
  process.env.PAYSTACK_WEBHOOK_SECRET = webhookSecret;
  global.fetch = async (url, options) => {
    calls.push({ url, options });
    return {
      ok: true,
      async json() {
        return {
          status: true,
          data: {
            reference: 'jajigo_wd_test_transfer_1234',
            status: 'success',
            amount: 25000,
            currency: 'NGN',
            transfer_code: 'TRF_test',
            recipient: {
              recipient_code: 'RCP_test',
              details: { account_number: '0123456789', bank_code: '044' }
            }
          }
        };
      }
    };
  };
  try {
    const rpcCalls = [];
    const route = webhookRouteHarness({
      async rpc(name, args) {
        rpcCalls.push({ name, args });
        return { data: { status: 'success_verified' }, error: null };
      }
    });
    const body = Buffer.from(JSON.stringify({
      event: 'transfer.success',
      data: { reference: 'jajigo_wd_test_transfer_1234' }
    }));
    const timestamp = String(Math.floor(Date.now() / 1000));
    const digest = crypto.createHmac('sha512', webhookSecret).update(timestamp + '.').update(body).digest('hex');
    const res = webhookResponse();
    await route({
      rawBody: body,
      headers: { 'paystack-signature': 't=' + timestamp + ',v1=whk_test:' + digest },
      body: JSON.parse(body.toString())
    }, res);

    assert.equal(res.code, 200);
    assert.equal(calls.length, 1);
    assert.match(calls[0].url, /\/transfer\/verify\/jajigo_wd_test_transfer_1234$/);
    assert.equal(rpcCalls.length, 1);
    assert.equal(rpcCalls[0].name, 'record_paystack_withdrawal_event');
    assert.equal(rpcCalls[0].args.p_transfer_status, 'success');
    assert.equal(rpcCalls[0].args.p_amount_kobo, 25000);
    assert.equal(rpcCalls[0].args.p_currency, 'NGN');
    assert.equal(rpcCalls[0].args.p_recipient_code, 'RCP_test');
    assert.equal(rpcCalls[0].args.p_account_number, '0123456789');
    assert.equal(rpcCalls[0].args.p_bank_code, '044');
    assert.match(rpcCalls[0].args.p_event_key, /^[a-f0-9]{64}$/);
  } finally {
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
    if (previousWebhookSecret === undefined) delete process.env.PAYSTACK_WEBHOOK_SECRET;
    else process.env.PAYSTACK_WEBHOOK_SECRET = previousWebhookSecret;
    global.fetch = previousFetch;
  }
});


function adminPayoutHarness(db) {
  const routes = new Map();
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers); },
    post(path, ...handlers) { routes.set('POST ' + path, handlers); },
    patch(path, ...handlers) { routes.set('PATCH ' + path, handlers); },
    put(path, ...handlers) { routes.set('PUT ' + path, handlers); }
  };
  payments({
    app, db,
    requireAuth: (_req, _res, next) => next(),
    requireRole: () => (_req, _res, next) => next(),
    wrap: fn => fn,
    validate: (schema, data) => schema.parse(data)
  });
  return routes;
}

function adminResponse() {
  return {
    statusCode: 200,
    body: null,
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; }
  };
}

test('legacy paid withdrawal reconciliation normalizes Paystack account number before database evidence check', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  const previousFetch = global.fetch;
  const rpcCalls = [];
  process.env.PAYSTACK_SECRET_KEY = secret;
  global.fetch = async () => ({
    ok: true,
    async json() {
      return {
        status: true,
        data: {
          reference: 'legacy_transfer_reference_123',
          status: 'success',
          amount: 25000,
          currency: 'NGN',
          transfer_code: 'TRF_legacy',
          recipient: {
            recipient_code: 'RCP_legacy',
            details: { account_number: '012-345-6789', bank_code: '044' }
          }
        }
      };
    }
  });
  try {
    const withdrawal = {
      id: '81000000-0000-4000-8000-000000000088',
      amount_kobo: 25000,
      bank_name: 'Test Bank',
      bank_code: '044',
      account_number: '0123456789',
      account_name: 'Verified Test Owner',
      status: 'paid',
      transfer_reference: null,
      transfer_recipient_code: null,
      transfer_code: null,
      transfer_status: 'unknown',
      funds_released_at: null
    };
    const db = {
      from(table) {
        const query = {
          select() { return query; },
          eq() { return query; },
          maybeSingle() { return Promise.resolve({ data: table === 'withdrawal_requests' ? withdrawal : null, error: null }); }
        };
        return query;
      },
      async rpc(name, args) {
        rpcCalls.push({ name, args });
        return { data: { status: 'legacy_transfer_verified', withdrawal_id: withdrawal.id }, error: null };
      }
    };
    const routes = adminPayoutHarness(db);
    const reconcile = routes.get('POST /api/admin/withdrawals/:id/reconcile-transfer').at(-1);
    const res = adminResponse();
    await reconcile({
      params: { id: withdrawal.id },
      body: { reference: 'legacy_transfer_reference_123' },
      user: { id: 'admin-1' }
    }, res);

    assert.equal(res.statusCode, 200);
    assert.equal(rpcCalls.length, 1);
    assert.equal(rpcCalls[0].name, 'record_legacy_paid_withdrawal_verification');
    assert.equal(rpcCalls[0].args.p_account_number, '0123456789');
    assert.equal(rpcCalls[0].args.p_bank_code, '044');
  } finally {
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
    global.fetch = previousFetch;
  }
});

test('admin can reconcile an existing Paystack transfer while new payouts are paused', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  const previousFetch = global.fetch;
  const fetchCalls = [];
  const rpcCalls = [];
  process.env.PAYSTACK_SECRET_KEY = secret;
  global.fetch = async (url, options) => {
    fetchCalls.push({ url, options });
    return {
      ok: true,
      async json() {
        return {
          status: true,
          data: {
            reference: 'jajigo_wd_recovery_12345678',
            status: 'success',
            amount: 25000,
            currency: 'NGN',
            transfer_code: 'TRF_recovery',
            recipient: {
              recipient_code: 'RCP_recovery',
              details: { account_number: '0123456789', bank_code: '044' }
            }
          }
        };
      }
    };
  };
  try {
    const withdrawal = {
      id: '81000000-0000-4000-8000-000000000099',
      amount_kobo: 25000,
      bank_name: 'Test Bank',
      bank_code: '044',
      account_number: '0123456789',
      account_name: 'Verified Test Owner',
      status: 'pending',
      transfer_reference: 'jajigo_wd_recovery_12345678',
      transfer_recipient_code: 'RCP_recovery',
      transfer_code: 'TRF_recovery',
      transfer_status: 'unknown',
      funds_released_at: null
    };
    const db = {
      from(table) {
        const query = {
          select() { return query; },
          eq() { return query; },
          maybeSingle() { return Promise.resolve({ data: table === 'withdrawal_requests' ? withdrawal : null, error: null }); }
        };
        return query;
      },
      async rpc(name, args) {
        rpcCalls.push({ name, args });
        return { data: { status: 'success_verified', withdrawal_id: withdrawal.id }, error: null };
      }
    };
    const routes = adminPayoutHarness(db);
    const reconcile = routes.get('POST /api/admin/withdrawals/:id/reconcile-transfer').at(-1);
    const res = adminResponse();
    await reconcile({ params: { id: withdrawal.id }, user: { id: 'admin-1' } }, res);

    assert.equal(res.statusCode, 200);
    assert.equal(res.body.status, 'success_verified');
    assert.equal(fetchCalls.length, 1);
    assert.match(fetchCalls[0].url, /\/transfer\/verify\/jajigo_wd_recovery_12345678$/);
    assert.equal(rpcCalls.length, 1);
    assert.equal(rpcCalls[0].name, 'record_paystack_withdrawal_event');
    assert.equal(rpcCalls[0].args.p_event_type, 'admin.transfer.reconcile');

    const initiate = routes.get('POST /api/admin/withdrawals/:id/initiate-transfer').at(-1);
    await assert.rejects(
      initiate({ params: { id: withdrawal.id }, user: { id: 'admin-1' } }, adminResponse()),
      error => error.status === 503
    );
    assert.equal(fetchCalls.length, 1, 'paused initiation must not contact Paystack');
  } finally {
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
    global.fetch = previousFetch;
  }
});


test('same signed webhook gets a new idempotency key when verified transfer state changes', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  const previousWebhookSecret = process.env.PAYSTACK_WEBHOOK_SECRET;
  const previousFetch = global.fetch;
  process.env.PAYSTACK_SECRET_KEY = secret;
  process.env.PAYSTACK_WEBHOOK_SECRET = webhookSecret;
  const verifiedStatuses = ['pending', 'success'];
  const rpcCalls = [];
  let fetchCount = 0;
  global.fetch = async () => {
    const status = verifiedStatuses[fetchCount++];
    return {
      ok: true,
      async json() {
        return { status: true, data: {
          reference: 'jajigo_wd_retry_same_body',
          status,
          amount: 25000,
          currency: 'NGN',
          transfer_code: 'TRF_retry',
          recipient: {
            recipient_code: 'RCP_retry',
            details: { account_number: '0123456789', bank_code: '044' }
          }
        } };
      }
    };
  };
  const db = {
    async rpc(name, args) {
      rpcCalls.push({ name, args });
      return { data: { status: statusFor(rpcCalls.length) }, error: null };
    },
    from() {
      const query = {
        insert() { return query; },
        then(resolve, reject) { return Promise.resolve({ data: null, error: null }).then(resolve, reject); }
      };
      return query;
    }
  };
  const route = webhookRouteHarness(db);
  const body = Buffer.from(JSON.stringify({
    event: 'transfer.success',
    data: { reference: 'jajigo_wd_retry_same_body' }
  }));
  const timestamp = String(Math.floor(Date.now() / 1000));
  const digest = crypto.createHmac('sha512', webhookSecret).update(timestamp + '.').update(body).digest('hex');
  const request = {
    rawBody: body,
    headers: { 'paystack-signature': 't=' + timestamp + ',v1=whk_test:' + digest },
    body: JSON.parse(body.toString())
  };
  try {
    const first = webhookResponse();
    await route(request, first);
    assert.equal(first.code, 500, 'non-final verification should request a Paystack retry');
    const second = webhookResponse();
    await route(request, second);
    assert.equal(second.code, 200, 'later verified success should be acknowledged');
    assert.equal(rpcCalls.length, 2);
    assert.notEqual(rpcCalls[0].args.p_event_key, rpcCalls[1].args.p_event_key);
  } finally {
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
    if (previousWebhookSecret === undefined) delete process.env.PAYSTACK_WEBHOOK_SECRET;
    else process.env.PAYSTACK_WEBHOOK_SECRET = previousWebhookSecret;
    global.fetch = previousFetch;
  }
});


test('replayed signed webhook with unchanged verified state reuses the same idempotency key', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  const previousWebhookSecret = process.env.PAYSTACK_WEBHOOK_SECRET;
  const previousFetch = global.fetch;
  process.env.PAYSTACK_SECRET_KEY = secret;
  process.env.PAYSTACK_WEBHOOK_SECRET = webhookSecret;
  const rpcCalls = [];
  global.fetch = async () => ({
    ok: true,
    async json() {
      return { status: true, data: {
        reference: 'jajigo_wd_duplicate_same_state',
        status: 'success',
        amount: 25000,
        currency: 'NGN',
        transfer_code: 'TRF_duplicate',
        recipient: {
          recipient_code: 'RCP_duplicate',
          details: { account_number: '0123456789', bank_code: '044' }
        }
      } };
    }
  });
  const db = {
    async rpc(name, args) {
      rpcCalls.push({ name, args });
      return { data: { status: rpcCalls.length === 1 ? 'success_verified' : 'duplicate_event' }, error: null };
    }
  };
  const route = webhookRouteHarness(db);
  const body = Buffer.from(JSON.stringify({
    event: 'transfer.success',
    data: { reference: 'jajigo_wd_duplicate_same_state' }
  }));
  const timestamp = String(Math.floor(Date.now() / 1000));
  const digest = crypto.createHmac('sha512', webhookSecret).update(timestamp + '.').update(body).digest('hex');
  const request = {
    rawBody: body,
    headers: { 'paystack-signature': 't=' + timestamp + ',v1=whk_test:' + digest },
    body: JSON.parse(body.toString())
  };
  try {
    const first = webhookResponse();
    await route(request, first);
    const replay = webhookResponse();
    await route(request, replay);

    assert.equal(first.code, 200);
    assert.equal(replay.code, 200);
    assert.equal(rpcCalls.length, 2);
    assert.equal(rpcCalls[0].name, 'record_paystack_withdrawal_event');
    assert.equal(rpcCalls[1].name, 'record_paystack_withdrawal_event');
    assert.equal(rpcCalls[0].args.p_event_key, rpcCalls[1].args.p_event_key);
  } finally {
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
    if (previousWebhookSecret === undefined) delete process.env.PAYSTACK_WEBHOOK_SECRET;
    else process.env.PAYSTACK_WEBHOOK_SECRET = previousWebhookSecret;
    global.fetch = previousFetch;
  }
});


test('replayed non-final Paystack webhook stays retryable instead of being acknowledged', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  const previousWebhookSecret = process.env.PAYSTACK_WEBHOOK_SECRET;
  const previousFetch = global.fetch;
  process.env.PAYSTACK_SECRET_KEY = secret;
  process.env.PAYSTACK_WEBHOOK_SECRET = webhookSecret;
  const rpcCalls = [];
  global.fetch = async () => ({
    ok: true,
    async json() {
      return { status: true, data: {
        reference: 'jajigo_wd_repeated_pending',
        status: 'pending',
        amount: 25000,
        currency: 'NGN',
        transfer_code: 'TRF_pending',
        recipient: {
          recipient_code: 'RCP_pending',
          details: { account_number: '0123456789', bank_code: '044' }
        }
      } };
    }
  });
  const db = {
    async rpc(name, args) {
      rpcCalls.push({ name, args });
      return { data: { status: 'non_final', duplicate: rpcCalls.length > 1 }, error: null };
    }
  };
  const route = webhookRouteHarness(db);
  const body = Buffer.from(JSON.stringify({
    event: 'transfer.success',
    data: { reference: 'jajigo_wd_repeated_pending' }
  }));
  const timestamp = String(Math.floor(Date.now() / 1000));
  const digest = crypto.createHmac('sha512', webhookSecret).update(timestamp + '.').update(body).digest('hex');
  const request = {
    rawBody: body,
    headers: { 'paystack-signature': 't=' + timestamp + ',v1=whk_test:' + digest },
    body: JSON.parse(body.toString())
  };
  try {
    const first = webhookResponse();
    await route(request, first);
    const replay = webhookResponse();
    await route(request, replay);

    assert.equal(first.code, 500);
    assert.equal(replay.code, 500);
    assert.equal(rpcCalls.length, 2);
    assert.equal(rpcCalls[0].args.p_event_key, rpcCalls[1].args.p_event_key);
  } finally {
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
    if (previousWebhookSecret === undefined) delete process.env.PAYSTACK_WEBHOOK_SECRET;
    else process.env.PAYSTACK_WEBHOOK_SECRET = previousWebhookSecret;
    global.fetch = previousFetch;
  }
});

function statusFor(callNumber) {
  return callNumber === 1 ? 'non_final' : 'success_verified';
}
