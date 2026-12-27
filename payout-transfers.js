'use strict';

const crypto = require('node:crypto');

const KNOWN_STATUSES = new Set([
  'pending', 'success', 'reversed', 'failed', 'otp',
  'abandoned', 'blocked', 'rejected', 'received'
]);
const CONCLUSIVE_STATUSES = new Set([
  'success', 'reversed', 'failed', 'abandoned', 'blocked', 'rejected'
]);

function asBuffer(rawBody) {
  if (Buffer.isBuffer(rawBody)) return rawBody;
  if (typeof rawBody === 'string') return Buffer.from(rawBody, 'utf8');
  throw new TypeError('Paystack webhook raw body is required');
}

function safeHexEqual(expected, supplied) {
  if (!/^[a-f0-9]{128}$/i.test(supplied || '')) return false;
  const a = Buffer.from(expected, 'hex');
  const b = Buffer.from(supplied, 'hex');
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}

/**
 * Supports the current Paystack-Signature format and the legacy
 * x-paystack-signature header. Always verify the original raw request bytes.
 */
function verifyPaystackWebhookSignature({ rawBody, signature, secret, webhookSecret, webhookSecrets, nowSeconds = Math.floor(Date.now() / 1000) }) {
  if (!signature || typeof signature !== 'string') return false;
  let body;
  try { body = asBuffer(rawBody); } catch (_) { return false; }

  const configuredWebhookSecrets = [...new Set([...(Array.isArray(webhookSecrets) ? webhookSecrets : []), webhookSecret]
    .filter(value => typeof value === 'string' && value.length > 0))];

  if (signature.includes('t=') || signature.includes('v1=')) {
    // Paystack may send two v1 values while a signing secret is being rotated.
    const secrets = configuredWebhookSecrets;
    if (!secrets.length) return false;
    const fields = signature.split(',').map(x => x.trim());
    const timestampFields = fields.filter(x => x.startsWith('t='));
    if (timestampFields.length !== 1 || !/^t=\d+$/.test(timestampFields[0])) return false;
    const timestamp = Number(timestampFields[0].slice(2));
    if (!Number.isSafeInteger(timestamp) || Math.abs(nowSeconds - timestamp) > 300) return false;
    const signatureFields = fields.filter(x => x.startsWith('v1='));
    if (!signatureFields.length) return false;
    const supplied = [];
    for (const field of signatureFields) {
      const match = /^v1=(whk_[A-Za-z0-9_-]+):([a-f0-9]{128})$/i.exec(field);
      if (!match) return false;
      supplied.push(match[2]);
    }
    const message = Buffer.concat([Buffer.from(String(timestamp) + '.', 'ascii'), body]);
    return secrets.some(candidate => {
      const expected = crypto.createHmac('sha512', candidate).update(message).digest('hex');
      return supplied.some(value => safeHexEqual(expected, value));
    });
  }

  // Legacy X-Paystack-Signature is accepted only during deployments that have
  // not configured a dedicated webhook signing secret. Never let it bypass
  // timestamp validation once the dedicated secret is enabled.
  if (configuredWebhookSecrets.length || !secret || typeof secret !== 'string') return false;
  const expected = crypto.createHmac('sha512', secret).update(body).digest('hex');
  return safeHexEqual(expected, signature);
}

function normalizeTransferStatus(status) {
  const value = String(status || '').toLowerCase();
  return KNOWN_STATUSES.has(value) ? value : 'unknown';
}

function isConclusiveTransferStatus(status) {
  return CONCLUSIVE_STATUSES.has(normalizeTransferStatus(status));
}

/**
 * A transfer can mark a withdrawal paid only when the provider response
 * proves the exact reference, amount, currency and destination account.
 * A webhook event alone should first be followed by a provider verification.
 */
function assertVerifiedTransferMatchesWithdrawal(transfer, withdrawal) {
  if (!transfer || !withdrawal) throw new Error('transfer_and_withdrawal_required');
  if (normalizeTransferStatus(transfer.status) !== 'success') throw new Error('transfer_not_successful');
  if (!withdrawal.transfer_reference || transfer.reference !== withdrawal.transfer_reference) {
    throw new Error('transfer_reference_mismatch');
  }
  if (!Number.isSafeInteger(Number(withdrawal.amount_kobo)) ||
      Number(transfer.amount) !== Number(withdrawal.amount_kobo)) {
    throw new Error('transfer_amount_mismatch');
  }
  if (String(transfer.currency || '').toUpperCase() !== 'NGN') {
    throw new Error('transfer_currency_mismatch');
  }

  const details = transfer.recipient && transfer.recipient.details;
  if (!details || !withdrawal.account_number || !withdrawal.bank_code) {
    throw new Error('transfer_recipient_details_missing');
  }
  const actualAccount = String(details.account_number || '').replace(/\D/g, '');
  const expectedAccount = String(withdrawal.account_number).replace(/\D/g, '');
  if (actualAccount !== expectedAccount || String(details.bank_code) !== String(withdrawal.bank_code)) {
    throw new Error('transfer_recipient_mismatch');
  }
  if (withdrawal.transfer_recipient_code &&
      transfer.recipient.recipient_code !== withdrawal.transfer_recipient_code) {
    throw new Error('transfer_recipient_code_mismatch');
  }
  return true;
}

module.exports = {
  verifyPaystackWebhookSignature,
  normalizeTransferStatus,
  isConclusiveTransferStatus,
  assertVerifiedTransferMatchesWithdrawal
};
