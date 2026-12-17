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
const rawBody = Buffer.from('{ "event":"transfer.success", "data":{"amount":68000} }');

test('legacy Paystack webhook signature verifies the exact raw bytes', () => {
  const signature = crypto.createHmac('sha512', secret).update(rawBody).digest('hex');
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, secret }), true);
  assert.equal(verifyPaystackWebhookSignature({ rawBody: Buffer.from(rawBody.toString().replace(/ /g, '')), signature, secret }), false);
});

test('current Paystack-Signature verifies timestamped v1 signature', () => {
  const now = 1766000000;
  const timestamp = String(now);
  const digest = crypto.createHmac('sha512', secret).update(timestamp + '.').update(rawBody).digest('hex');
  const signature = 't=' + timestamp + ',v1=whk_test:' + digest;
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, secret, nowSeconds: now }), true);
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, secret, nowSeconds: now + 301 }), false);
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, secret, nowSeconds: now - 301 }), false);
});

test('webhook signatures reject tampering and malformed signatures', () => {
  const signature = crypto.createHmac('sha512', secret).update(rawBody).digest('hex');
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature: '0'.repeat(128), secret }), false);
  assert.equal(verifyPaystackWebhookSignature({ rawBody, signature, secret: '' }), false);
  assert.equal(verifyPaystackWebhookSignature({ rawBody: null, signature, secret }), false);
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


function webhookRouteHarness() {
  const routes = new Map();
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers); },
    post(path, ...handlers) { routes.set('POST ' + path, handlers); },
    patch(path, ...handlers) { routes.set('PATCH ' + path, handlers); },
    put(path, ...handlers) { routes.set('PUT ' + path, handlers); }
  };
  payments({
    app, db: {},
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
  process.env.PAYSTACK_SECRET_KEY = secret;
  try {
    const route = webhookRouteHarness();
    const body = Buffer.from('{"event":"test.event"}');
    const timestamp = String(Math.floor(Date.now() / 1000));
    const digest = crypto.createHmac('sha512', secret).update(timestamp + '.').update(body).digest('hex');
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
