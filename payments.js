// JajiGo Paystack payments, settlement hooks, wallets and payment settings
// IMPORTANT: load this in server.js BEFORE shopping.js (its guards run first).
const crypto = require('crypto');
const { z } = require('zod');
const rateLimit = require('express-rate-limit');
const { verifyPaystackWebhookSignature, normalizeTransferStatus, assertVerifiedTransferMatchesWithdrawal } = require('./payout-transfers');

module.exports = function payments({ app, db, requireAuth, requireRole, wrap, validate, payoutsEnabled = false }) {
  const KEY = process.env.PAYSTACK_SECRET_KEY;                    // Paystack API secret (sk_), server-only
  const WEBHOOK_SECRET = process.env.PAYSTACK_WEBHOOK_SECRET;       // Paystack webhook signing secret (whsec_), server-only
  const WEBHOOK_SECRET_PREVIOUS = process.env.PAYSTACK_WEBHOOK_SECRET_PREVIOUS; // Optional overlap key during rotation
  const APP_URL = (process.env.APP_URL || 'https://jajigo.onrender.com').replace(/\/$/, '');
  const fail = (status, msg) => Object.assign(new Error(msg), { status });
  const uuid = (v) => { if (!z.string().uuid().safeParse(v).success) throw fail(400, 'Invalid id'); return v; };
  const limiter = rateLimit({ windowMs: 15 * 60 * 1000, max: 30, standardHeaders: true });
  const bankResolveLimiter = rateLimit({ windowMs: 15 * 60 * 1000, max: 10, standardHeaders: true });
  const log = (actor_id, action, entity, entity_id, details) => db.from('financial_audit_log').insert({ actor_id, action, entity, entity_id: String(entity_id), details });

  async function paystack(path, opt = {}) {
    if (!KEY) throw fail(503, 'Online payment is not set up yet');
    let r;
    try {
      r = await fetch('https://api.paystack.co' + path, {
        ...opt,
        headers: { Authorization: 'Bearer ' + KEY, 'Content-Type': 'application/json' }
      });
    } catch (error) {
      const networkError = fail(502, 'Paystack could not be reached. The transfer state must be reconciled before retrying.');
      networkError.networkError = true;
      throw networkError;
    }
    const j = await r.json().catch(() => ({}));
    if (!r.ok || !j.status) {
      const providerError = fail(502, j.message || 'Paystack could not be reached');
      providerError.providerStatus = r.status;
      throw providerError;
    }
    return j.data;
  }
  let transferBanksCache = null;
  let transferBanksCachedAt = 0;
  let transferBanksPromise = null;
  async function listTransferBanks() {
    if (transferBanksCache && Date.now() - transferBanksCachedAt < 15 * 60 * 1000) {
      return transferBanksCache;
    }
    if (transferBanksPromise) return transferBanksPromise;
    transferBanksPromise = (async () => {
    const perPage = 100;
    const allBanks = [];
    // Paystack's bank catalogue is paginated. Read until a short page so
    // banks beyond the first 100 are available to account verification.
    for (let page = 1; page <= 20; page++) {
      const rows = await paystack('/bank?country=nigeria&currency=NGN&type=nuban&perPage=' + perPage + '&page=' + page);
      const batch = Array.isArray(rows) ? rows : [];
      allBanks.push(...batch);
      if (batch.length < perPage) break;
      if (page === 20) throw fail(502, 'Paystack bank catalogue exceeded the supported pagination limit.');
    }
    transferBanksCache = Array.from(new Map(allBanks
      .filter(bank => bank && bank.code && bank.name && bank.type === 'nuban' && bank.active !== false && bank.is_deleted !== true)
      .map(bank => [String(bank.code), { code: String(bank.code), name: String(bank.name) }])).values())
      .sort((a, b) => a.name.localeCompare(b.name));
    transferBanksCachedAt = Date.now();
    return transferBanksCache;
    })();
    try {
      return await transferBanksPromise;
    } finally {
      transferBanksPromise = null;
    }
  }
  async function getTransferBank(code) {
    const bank = (await listTransferBanks()).find(item => item.code === String(code));
    if (!bank) throw fail(400, 'Choose a supported Nigerian bank from the list.');
    return bank;
  }
  async function resolveBankAccount(accountNumber, bankCode) {
    const data = await paystack('/bank/resolve?account_number=' + encodeURIComponent(accountNumber) +
      '&bank_code=' + encodeURIComponent(bankCode));
    const resolvedNumber = String(data.account_number || '').replace(/\D/g, '');
    const accountName = String(data.account_name || '').trim();
    if (resolvedNumber !== accountNumber || !accountName) {
      throw fail(400, 'Paystack could not verify that bank account. Check the bank and account number.');
    }
    return accountName;
  }
  const normalizeAccountName = value => String(value || '').trim().replace(/\s+/g, ' ').toLocaleUpperCase('en-NG');
  async function verifyTransfer(reference) {
    return paystack('/transfer/verify/' + encodeURIComponent(reference));
  }
  async function saveNonFinalTransferState(withdrawal, adminId, status, transferCode) {
    const { data, error } = await db.rpc('set_withdrawal_transfer_state', {
      p_id: withdrawal.id,
      p_admin: adminId,
      p_reference: withdrawal.transfer_reference,
      p_status: status,
      p_transfer_code: transferCode || null
    });
    if (error) throw error;
    return data;
  }
  async function loadAdminWithdrawal(id) {
    const { data, error } = await db.from('withdrawal_requests')
      .select('id,amount_kobo,bank_name,bank_code,account_number,account_name,status,transfer_reference,transfer_recipient_code,transfer_code,transfer_status,funds_released_at')
      .eq('id', id).maybeSingle();
    if (error) throw error;
    if (!data) throw fail(404, 'Withdrawal not found');
    return data;
  }
  function isTransferNotFound(error) {
    return /transfer.*not found|not found.*transfer/i.test(String(error && error.message || ''));
  }
  function assertTransferRecipient(recipient, expectedCode, withdrawal, bank, resolvedName) {
    const details = recipient && recipient.details || {};
    if (!recipient || !expectedCode || recipient.recipient_code !== expectedCode ||
        recipient.type !== 'nuban' || String(recipient.currency || '').toUpperCase() !== 'NGN' ||
        recipient.active !== true || recipient.is_deleted === true || recipient.isDeleted === true ||
        String(details.account_number || '').replace(/\D/g, '') !== String(withdrawal.account_number) ||
        String(details.bank_code || '') !== String(bank.code) ||
        normalizeAccountName(recipient.name) !== normalizeAccountName(resolvedName)) {
      throw fail(409, 'Saved Paystack recipient does not match the verified withdrawal bank account.');
    }
    return recipient;
  }
  function assertPayableWithdrawal(withdrawal) {
    if (!['pending','approved'].includes(withdrawal.status) || withdrawal.funds_released_at) {
      throw fail(409, 'This withdrawal is no longer payable.');
    }
    if (!Number.isSafeInteger(Number(withdrawal.amount_kobo)) || Number(withdrawal.amount_kobo) <= 0) {
      throw fail(409, 'Withdrawal amount is invalid.');
    }
    if (!withdrawal.bank_code || !/^\d{10}$/.test(String(withdrawal.account_number || '')) || !withdrawal.account_name) {
      throw fail(409, 'Verified bank details are required before a transfer.');
    }
  }
  async function recordVerifiedTransfer(transfer, withdrawal, adminId, eventType = 'admin.transfer.verify') {
    if (!transfer || !transfer.reference || transfer.reference !== withdrawal.transfer_reference) {
      throw fail(502, 'Paystack returned a mismatched transfer reference');
    }
    const status = normalizeTransferStatus(transfer.status);
    const recipient = transfer.recipient || {};
    const details = recipient.details || {};
    const eventKey = crypto.createHash('sha256').update(JSON.stringify(transfer)).digest('hex');
    const { data, error } = await db.rpc('record_paystack_withdrawal_event', {
      p_event_key: eventKey,
      p_event_type: eventType,
      p_transfer_reference: transfer.reference,
      p_transfer_status: status,
      p_amount_kobo: Number(transfer.amount),
      p_currency: transfer.currency || null,
      p_recipient_code: recipient.recipient_code || null,
      p_account_number: details.account_number || null,
      p_bank_code: details.bank_code || null,
      p_transfer_code: transfer.transfer_code || null,
      p_failure_reason: transfer.reason || transfer.message || (Array.isArray(transfer.failures) ? transfer.failures.join('; ') : null)
    });
    if (error) throw error;
    if (data && ['verification_mismatch','orphan_event','conflict_funds_already_released'].includes(data.status)) {
      throw fail(409, 'Paystack transfer verification did not match this withdrawal. Funds remain reserved for reconciliation.');
    }
    return data;
  }
  // Keep payouts disabled by default. Only an explicit server-side injection may
  // enable the routes after test-mode validation, business eligibility, and reconciliation review.
  const PAYOUTS_ENABLED = payoutsEnabled === true;

  async function paymentMode() {
    const { data } = await db.from('platform_settings').select('value').eq('key', 'payment_mode_shopping').maybeSingle();
    return data && data.value === 'provider_collects' ? 'provider_collects' : 'jajigo_collects';
  }
  // Confirm with Paystack, then let the database settle it (safe to repeat)
  async function confirmAndSettle(reference) {
    const d = await paystack('/transaction/verify/' + encodeURIComponent(reference));
    if (d.reference !== reference) throw fail(400, 'Reference mismatch');
    if (d.status === 'success') {
      if (String(d.currency || '').toUpperCase() !== 'NGN') {
        // Do not credit a non-NGN amount into a naira wallet. Close the
        // initialized record so customer self-checks stop retrying it, and
        // preserve the provider response for manual finance reconciliation.
        const { error: currencyError } = await db.from('payment_records')
          .update({
            status: 'failed',
            verified_at: new Date().toISOString(),
            channel: d.channel || null,
            raw_response: d
          })
          .eq('reference', reference)
          .eq('status', 'initialized');
        if (currencyError) throw currencyError;
        await log(null, 'payment_wrong_currency', 'payment_records', reference, {
          currency: d.currency || null,
          amount: d.amount ?? null,
          requested_amount: d.requested_amount ?? null
        });
        return { status: 'currency_mismatch' };
      }
      // The authoritative requested amount is the amount saved when JajiGo
      // initialized this payment. Paystack's requested_amount is a cross-check,
      // never a replacement for the database amount.
      const { data: payment, error: paymentError } = await db.from('payment_records')
        .select('amount_kobo,status').eq('reference', reference).maybeSingle();
      if (paymentError) throw paymentError;
      if (!payment || !Number.isSafeInteger(Number(payment.amount_kobo)) || Number(payment.amount_kobo) <= 0) {
        throw fail(409, 'The saved payment amount is missing or invalid. This payment needs finance review.');
      }
      if (payment.status !== 'initialized') return { status: payment.status || 'not_settleable' };
      const charged = Number(d.amount);
      const requested = d.requested_amount == null ? null : Number(d.requested_amount);
      const expected = Number(payment.amount_kobo);
      if (!Number.isSafeInteger(charged) || charged <= 0 ||
          (requested !== null && (!Number.isSafeInteger(requested) || requested <= 0))) {
        const { error: auditError } = await log(null, 'payment_invalid_verified_amount', 'payment_records', reference, {
          amount: d.amount ?? null, requested_amount: d.requested_amount ?? null
        });
        if (auditError) throw auditError;
        return { status: 'amount_invalid_review' };
      }
      if (requested !== null && requested !== expected) {
        const { error: auditError } = await log(null, 'payment_requested_amount_mismatch', 'payment_records', reference, {
          expected_amount_kobo: expected, requested_amount_kobo: requested, charged_amount_kobo: charged
        });
        if (auditError) throw auditError;
        return { status: 'amount_mismatch_review' };
      }
      if (requested === null && charged > expected) {
        // Do not treat an unexplained surplus as customer wallet credit. Settle
        // only the amount JajiGo originally requested and retain an audit trail.
        const { error: auditError } = await log(null, 'payment_surplus_without_requested_amount', 'payment_records', reference, {
          expected_amount_kobo: expected, charged_amount_kobo: charged,
          surplus_kobo: charged - expected
        });
        if (auditError) throw auditError;
      }
      const effective = Math.min(charged, expected);
      const { data, error } = await db.rpc('settle_payment', { p_reference: reference, p_amount: effective, p_channel: d.channel || null, p_raw: d });
      if (error) throw error;
      return data;
    }
    if (d.status === 'failed') await db.from('payment_records').update({ status: 'failed' }).eq('reference', reference).eq('status', 'initialized');
    return { status: d.status };
  }

  app.get('/api/payments/mode', wrap(async (req, res) => res.json({ shopping: await paymentMode() })));

  // Bank names and codes always come from Paystack, never from a hard-coded UI list.
  app.get('/api/payments/banks', limiter, wrap(async (req, res) => {
    res.json({ banks: await listTransferBanks() });
  }));
  app.post('/api/payments/resolve-account', requireAuth, bankResolveLimiter, wrap(async (req, res) => {
    const b = validate(z.object({
      bank_code: z.string().trim().min(1).max(20),
      account_number: z.string().regex(/^\d{10}$/, 'Account number must be 10 digits')
    }), req.body);
    const bank = await getTransferBank(b.bank_code);
    const account_name = await resolveBankAccount(b.account_number, bank.code);
    res.json({ bank_code: bank.code, bank_name: bank.name, account_number: b.account_number, account_name });
  }));

  // ---------- Start a payment: the amount always comes from the order in the database ----------
  app.post('/api/payments/initialize', requireAuth, limiter, wrap(async (req, res) => {
    const b = validate(z.object({ order_id: z.string().uuid() }), req.body);
    if ((await paymentMode()) !== 'jajigo_collects') throw fail(400, 'This marketplace collects payment directly. Pay the shop on delivery.');
    const { data: o } = await db.from('orders').select('id, status, payment_status, total_kobo, credit_applied_kobo, businesses(marketplace)').eq('id', b.order_id).eq('customer_id', req.user.id).maybeSingle();
    if (!o) throw fail(404, 'Order not found');
    if (!o.businesses || o.businesses.marketplace !== 'shopping') throw fail(400, 'Online JajiGo payments are only available for Shopping orders.');
    if (o.payment_status === 'paid') throw fail(400, 'This order is already paid');
    if (['cancelled', 'rejected', 'completed'].includes(o.status)) throw fail(400, 'This order can no longer be paid');
    const cash = o.total_kobo - (o.credit_applied_kobo || 0);   // wallet credit already covers the rest
    if (cash <= 0) throw fail(400, 'Your wallet credit already covers this order.');
    const reference = 'JG' + Date.now().toString(36) + crypto.randomBytes(4).toString('hex');
    const { error } = await db.from('payment_records').insert({ reference, marketplace: 'shopping', order_id: o.id, customer_id: req.user.id, amount_kobo: cash, mode: 'jajigo_collects' });
    if (error) throw error;
    const d = await paystack('/transaction/initialize', { method: 'POST', body: JSON.stringify({
      email: req.user.email, amount: cash, currency: 'NGN', reference, callback_url: APP_URL + '/', metadata: { order_id: o.id } }) });
    res.json({ authorization_url: d.authorization_url, reference });
  }));

  // ---------- The customer comes back from Paystack: never trust the return, verify it ----------
  app.get('/api/payments/verify/:reference', requireAuth, limiter, wrap(async (req, res) => {
    const ref = String(req.params.reference).slice(0, 80);
    const { data: p } = await db.from('payment_records').select('reference, status, order_id').eq('reference', ref).eq('customer_id', req.user.id).maybeSingle();
    if (!p) throw fail(404, 'Payment not found');
    if (p.status === 'success') return res.json({ status: 'success', order_id: p.order_id });
    if (p.status === 'refunded') return res.json({ status: 'refunded', order_id: p.order_id, note: 'This payment was returned to your JajiGo Wallet.' });
    if (p.status === 'partially_refunded') return res.json({
      status: 'partially_refunded',
      order_id: p.order_id,
      note: 'A partial refund has been recorded for this payment.'
    });
    const r = await confirmAndSettle(ref);
    console.log('payment verify', ref, r.status);
    if (r.status === 'refunded_to_wallet') return res.json({ status: 'refunded', order_id: p.order_id, note: 'We could not apply this payment to your order, so it was added to your JajiGo Wallet.' });
    if (r.status === 'currency_mismatch') return res.json({
      status: 'currency_mismatch',
      order_id: p.order_id,
      note: 'Paystack confirmed a payment in a non-NGN currency. It has been flagged for manual review and has not been credited to your JajiGo Wallet.'
    });
    const ok = ['settled', 'already_settled'].includes(r.status);
    res.json({ status: ok ? 'success' : r.status, order_id: p.order_id });
  }));

  // ---------- JajiGo Wallet credit on an order (partial or full) ----------
  async function applyCredit(orderId, userId, use) {
    const { data, error } = await db.rpc('apply_shopping_checkout_credit', {
      p_customer_id: userId,
      p_order_ids: [orderId],
      p_use: use,
    });
    if (error) throw fail(400, /cannot take credit|CHECKOUT_CREDIT_INVALID/.test(error.message) ? 'Credit can only be changed on an unpaid, open Shopping order.' : 'Could not apply your wallet credit');
    const result = Array.isArray(data) ? data[0] : null;
    if (!result) throw fail(400, 'Could not read the wallet credit result');
    return { credit_kobo: result.credit_kobo, cash_due_kobo: result.cash_due_kobo, paid: result.paid === true };
  }
  app.post('/api/orders/:id/credit', requireAuth, limiter, wrap(async (req, res) => {
    const b = validate(z.object({ use: z.boolean() }), req.body);
    if ((await paymentMode()) !== 'jajigo_collects') throw fail(400, 'Wallet credit is only used for online payments.');
    res.json(await applyCredit(uuid(req.params.id), req.user.id, b.use));
  }));
  // at checkout: if the customer ticked "use my wallet", apply it to the orders that were just created
  app.post('/api/shopping/orders', requireAuth, (req, res, next) => {
    if (!(req.body && req.body.use_credit === true)) return next();
    const send = res.json.bind(res);
    res.json = (body) => {
      (async () => {
        try {
          if (body && Array.isArray(body.orders) && body.orders.length && (await paymentMode()) === 'jajigo_collects') {
            const { data, error } = await db.rpc('apply_shopping_checkout_credit', {
              p_customer_id: req.user.id,
              p_order_ids: body.orders.map((o) => o.id),
              p_use: true,
            });
            if (error) {
              console.error('atomic checkout credit failed', error.message);
              body.credit_error = 'Wallet credit was not applied. Your orders were created; open them to review payment.';
            } else {
              body.credit = Array.isArray(data) ? data : [];
            }
          }
        } catch (e) { console.error('apply credit failed', e.message); }
        send(body);
      })();
      return res;
    };
    next();
  });

  // ---------- Customer JajiGo Wallet ----------
  app.get('/api/wallet/me', requireAuth, wrap(async (req, res) => {
    const { data: w } = await db.from('wallet_accounts').select('id, available_kobo').eq('owner_id', req.user.id).is('business_id', null).maybeSingle();
    const { data: s } = await db.from('platform_settings').select('value').eq('key', 'min_withdrawal_kobo').maybeSingle();
    let tx = [], wd = [];
    if (w) {
      tx = (await db.from('wallet_transactions').select('kind, amount_kobo, note, created_at').eq('wallet_id', w.id).order('created_at', { ascending: false }).limit(30)).data || [];
      wd = (await db.from('withdrawal_requests').select('id, amount_kobo, bank_name, account_number, status, admin_note, created_at').eq('wallet_id', w.id).order('created_at', { ascending: false }).limit(10)).data || [];
    }
    res.json({ available_kobo: w ? w.available_kobo : 0, transactions: tx, min_withdrawal_kobo: Number(s && s.value) || 50000,
      withdrawals: wd.map((x) => ({ ...x, account_number: '••••' + String(x.account_number).slice(-4) })) });
  }));
  app.post('/api/wallet/withdraw', requireAuth, limiter, wrap(async (req, res) => {
    if (!PAYOUTS_ENABLED) throw fail(503, 'Withdrawals are temporarily paused until verified Paystack transfers are fully enabled.');
    const b = validate(z.object({
      amount_kobo: z.number().int().positive(),
      bank_code: z.string().trim().min(1).max(20),
      account_number: z.string().regex(/^\d{10}$/, 'Account number must be 10 digits'),
      account_name: z.string().trim().min(3).max(100)
    }), req.body);
    const bank = await getTransferBank(b.bank_code);
    const resolvedName = await resolveBankAccount(b.account_number, bank.code);
    if (normalizeAccountName(resolvedName) !== normalizeAccountName(b.account_name)) {
      throw fail(409, 'The verified account name changed. Verify your bank details again before requesting withdrawal.');
    }
    const { data, error } = await db.rpc('request_withdrawal', {
      p_user: req.user.id, p_amount: b.amount_kobo, p_bank_name: bank.name,
      p_bank_code: bank.code, p_acct: b.account_number, p_acct_name: resolvedName
    });
    if (error) {
      const m = error.message || '';
      throw fail(400, m.includes('min_withdrawal') ? 'That is below the minimum withdrawal.' : m.includes('insufficient_balance') ? 'You do not have that much in your wallet.'
        : m.includes('too_many_pending') ? 'You already have 3 withdrawals waiting. Please wait until they are paid.' : 'Could not request the withdrawal');
    }
    res.status(201).json({ id: data });
  }));

  // ---------- Shop owner withdraws earnings that have been released (delivered orders only) ----------
  app.post('/api/wallet/seller-withdraw', requireAuth, limiter, wrap(async (req, res) => {
    const b = validate(z.object({
      amount_kobo: z.number().int().positive(),
      bank_code: z.string().trim().min(1).max(20),
      account_number: z.string().regex(/^\d{10}$/, 'Account number must be 10 digits'),
      account_name: z.string().trim().min(3).max(100)
    }), req.body);
    const requestedId = String(req.get('x-business-id') || req.body?.business_id || req.query.business_id || '').trim();
    if (requestedId) uuid(requestedId);
    let shopQuery = db.from('businesses').select('id').eq('owner_id', req.user.id).eq('marketplace', 'shopping');
    if (requestedId) shopQuery = shopQuery.eq('id', requestedId);
    const { data: shops, error: shopError } = await shopQuery.order('created_at', { ascending: true }).limit(2);
    if (shopError) throw shopError;
    if (!shops || !shops.length) throw fail(403, 'Register an approved Shopping business first.');
    if (!requestedId && shops.length > 1) throw fail(409, 'BUSINESS_SELECTION_REQUIRED: Select the shop whose earnings you want to withdraw.');
    const shopId = shops[0].id;
    if (!PAYOUTS_ENABLED) throw fail(503, 'Withdrawals are temporarily paused until verified Paystack transfers are fully enabled.');
    const bank = await getTransferBank(b.bank_code);
    const resolvedName = await resolveBankAccount(b.account_number, bank.code);
    if (normalizeAccountName(resolvedName) !== normalizeAccountName(b.account_name)) {
      throw fail(409, 'The verified account name changed. Verify your bank details again before requesting withdrawal.');
    }
    const { data, error } = await db.rpc('request_seller_withdrawal_for_business', {
      p_user: req.user.id, p_business_id: shopId, p_amount: b.amount_kobo,
      p_bank_name: bank.name, p_bank_code: bank.code,
      p_acct: b.account_number, p_acct_name: resolvedName
    });
    if (error) {
      const m = error.message || '';
      throw fail(400, m.includes('no_approved_shop') ? 'Only approved shops can withdraw.' : m.includes('min_withdrawal') ? 'That is below the minimum withdrawal.'
        : m.includes('insufficient_balance') ? 'You can only withdraw earnings from delivered orders. That amount is not available yet.'
        : m.includes('too_many_pending') ? 'You already have 3 withdrawals waiting. Please wait until they are paid.' : 'Could not request the withdrawal');
    }
    res.status(201).json({ id: data });
  }));

  // ---------- Admin: withdrawals ----------
  app.get('/api/admin/withdrawals', requireAuth, requireRole('admin'), wrap(async (req, res) => {
    const { data } = await db.from('withdrawal_requests').select('id, amount_kobo, bank_name, bank_code, account_number, account_name, status, admin_note, created_at, paid_at, transfer_status, transfer_reference, transfer_code, wallet_accounts(business_id, businesses(name), profiles(full_name, phone))')
      .order('created_at', { ascending: false }).limit(100);
    res.json({ payouts_enabled: PAYOUTS_ENABLED, withdrawals: data || [] });
  }));
  app.post('/api/admin/withdrawals/:id/initiate-transfer', requireAuth, requireRole('admin'), limiter, wrap(async (req, res) => {
    if (!PAYOUTS_ENABLED) throw fail(503, 'Paystack transfers are not enabled on this server.');
    const id = uuid(req.params.id);
    const withdrawal = await loadAdminWithdrawal(id);
    assertPayableWithdrawal(withdrawal);
    if (['unknown','success','failed','reversed','abandoned','blocked','rejected'].includes(withdrawal.transfer_status)) {
      throw fail(409, 'This transfer requires reconciliation or is already final.');
    }

    const bank = await getTransferBank(withdrawal.bank_code);
    const resolvedName = await resolveBankAccount(withdrawal.account_number, bank.code);
    if (normalizeAccountName(resolvedName) !== normalizeAccountName(withdrawal.account_name)) {
      throw fail(409, 'The beneficiary account name no longer matches Paystack verification.');
    }

    let recipientCode = withdrawal.transfer_recipient_code;
    let reference = withdrawal.transfer_reference;
    if (!recipientCode) {
      if (reference) throw fail(409, 'A transfer reference exists without a saved recipient. Reconcile before proceeding.');
      const recipient = await paystack('/transferrecipient', {
        method: 'POST',
        body: JSON.stringify({
          type: 'nuban',
          name: resolvedName,
          account_number: withdrawal.account_number,
          bank_code: bank.code,
          currency: 'NGN'
        })
      });
      recipientCode = recipient.recipient_code;
      assertTransferRecipient(recipient, recipientCode, withdrawal, bank, resolvedName);
    } else {
      const recipient = await paystack('/transferrecipient/' + encodeURIComponent(recipientCode));
      assertTransferRecipient(recipient, recipientCode, withdrawal, bank, resolvedName);
    }

    if (!reference) reference = 'jajigo_wd_' + crypto.randomBytes(12).toString('hex');
    const { data: prepared, error: prepareError } = await db.rpc('prepare_withdrawal_transfer', {
      p_id: id,
      p_admin: req.user.id,
      p_reference: reference,
      p_recipient_code: recipientCode,
      p_transfer_code: withdrawal.transfer_code || null
    });
    if (prepareError) throw prepareError;
    withdrawal.transfer_reference = reference;
    withdrawal.transfer_recipient_code = recipientCode;
    withdrawal.transfer_status = prepared && prepared.transfer_status || 'pending';

    // If an earlier request may have reached Paystack, verify the SAME reference
    // before retrying. Never mint a second reference for an ambiguous attempt.
    if (prepared && prepared.status === 'already_prepared') {
      if (['otp','received'].includes(withdrawal.transfer_status)) {
        try {
          const existing = await verifyTransfer(reference);
          const result = await recordVerifiedTransfer(existing, withdrawal, req.user.id, 'admin.transfer.reconcile');
          return res.json({ ok: true, reference, ...result });
        } catch (error) {
          if (!isTransferNotFound(error)) throw error;
          return res.json({ ok: true, reference, status: withdrawal.transfer_status, transfer_code: withdrawal.transfer_code || null });
        }
      }
      try {
        const existing = await verifyTransfer(reference);
        const result = await recordVerifiedTransfer(existing, withdrawal, req.user.id, 'admin.transfer.reconcile');
        return res.json({ ok: true, reference, ...result });
      } catch (error) {
        if (!isTransferNotFound(error)) throw error;
        if (withdrawal.transfer_code) {
          throw fail(409, 'A transfer code exists but Paystack verification returned not found. Do not retry; reconcile manually.');
        }
      }
    }

    let transfer;
    try {
      transfer = await paystack('/transfer', {
        method: 'POST',
        body: JSON.stringify({
          source: 'balance',
          amount: Number(withdrawal.amount_kobo),
          currency: 'NGN',
          reference,
          recipient: recipientCode,
          reason: 'JajiGo withdrawal'
        })
      });
    } catch (error) {
      const duplicateReference = /duplicate reference|reference.*(already exists|already used|duplicate)|unique reference/i.test(String(error.message || ''));
      if (Number(error.providerStatus) >= 400 && Number(error.providerStatus) < 500) {
        try {
          const existing = await verifyTransfer(reference);
          const result = await recordVerifiedTransfer(existing, withdrawal, req.user.id, 'admin.transfer.reconcile');
          return res.json({ ok: true, reference, ...result });
        } catch (verifyError) {
          if (!isTransferNotFound(verifyError)) throw verifyError;
          if (duplicateReference || withdrawal.transfer_code) {
            throw fail(409, 'Paystack reported an existing transfer reference but verification found no transfer. Funds remain reserved for manual reconciliation.');
          }
          const { data: released, error: releaseError } = await db.rpc('release_uncreated_withdrawal_transfer', {
            p_id: id,
            p_admin: req.user.id,
            p_reference: reference,
            p_reason: String(error.message || 'Paystack rejected transfer initiation')
          });
          if (releaseError) throw releaseError;
          return res.status(409).json({
            ok: false,
            status: released && released.status || 'funds_released',
            message: 'Paystack rejected the transfer before creating it. The reserved amount has been returned to the wallet.'
          });
        }
      }
      // Network errors and provider 5xx responses are ambiguous. Keep funds reserved;
      // a retry must verify or reuse this exact reference, never mint a new one.
      throw error;
    }

    if (transfer.reference !== reference ||
        Number(transfer.amount) !== Number(withdrawal.amount_kobo) ||
        String(transfer.currency || '').toUpperCase() !== 'NGN') {
      await saveNonFinalTransferState(withdrawal, req.user.id, 'unknown', transfer.transfer_code);
      throw fail(409, 'Paystack transfer response did not match the withdrawal. It has been frozen for reconciliation.');
    }

    const status = normalizeTransferStatus(transfer.status);
    if (['pending','otp','received','unknown'].includes(status)) {
      const result = await saveNonFinalTransferState(withdrawal, req.user.id, status, transfer.transfer_code);
      return res.json({ ok: true, reference, ...result, transfer_code: transfer.transfer_code || null, otp_required: status === 'otp' });
    }

    const verified = await verifyTransfer(reference);
    const result = await recordVerifiedTransfer(verified, withdrawal, req.user.id, 'admin.transfer.initiated');
    res.json({ ok: true, reference, ...result });
  }));

  app.post('/api/admin/withdrawals/:id/finalize-transfer', requireAuth, requireRole('admin'), limiter, wrap(async (req, res) => {
    if (!PAYOUTS_ENABLED) throw fail(503, 'Paystack transfers are not enabled on this server.');
    const b = validate(z.object({ otp: z.string().regex(/^\d{4,8}$/) }), req.body);
    const withdrawal = await loadAdminWithdrawal(uuid(req.params.id));
    assertPayableWithdrawal(withdrawal);
    if (withdrawal.transfer_status !== 'otp' || !withdrawal.transfer_code || !withdrawal.transfer_reference) {
      throw fail(409, 'This withdrawal is not waiting for transfer OTP approval.');
    }

    const finalized = await paystack('/transfer/finalize_transfer', {
      method: 'POST',
      body: JSON.stringify({ transfer_code: withdrawal.transfer_code, otp: b.otp })
    });
    if (finalized.reference !== withdrawal.transfer_reference ||
        Number(finalized.amount) !== Number(withdrawal.amount_kobo) ||
        String(finalized.currency || '').toUpperCase() !== 'NGN' ||
        (finalized.transfer_code && finalized.transfer_code !== withdrawal.transfer_code)) {
      await saveNonFinalTransferState(withdrawal, req.user.id, 'unknown', finalized.transfer_code || withdrawal.transfer_code);
      throw fail(409, 'Paystack finalization response did not match the withdrawal. It has been frozen for reconciliation.');
    }
    const status = normalizeTransferStatus(finalized.status);
    if (['pending','otp','received','unknown'].includes(status)) {
      const result = await saveNonFinalTransferState(withdrawal, req.user.id, status, finalized.transfer_code || withdrawal.transfer_code);
      return res.json({ ok: true, reference: withdrawal.transfer_reference, ...result, otp_required: status === 'otp' });
    }
    const verified = await verifyTransfer(withdrawal.transfer_reference);
    const result = await recordVerifiedTransfer(verified, withdrawal, req.user.id, 'admin.transfer.finalized');
    res.json({ ok: true, reference: withdrawal.transfer_reference, ...result });
  }));

  app.post('/api/admin/withdrawals/:id/reconcile-transfer', requireAuth, requireRole('admin'), limiter, wrap(async (req, res) => {
    // Reconciliation is read/verify-only against Paystack. Keep it available
    // while new transfer initiation is paused so in-flight and legacy payouts
    // can be safely resolved without initiating a transfer or moving funds.
    if (!KEY) throw fail(503, 'Paystack verification is not configured on this server.');
    const body = validate(z.object({
      reference: z.string().trim().min(8).max(100).regex(/^[A-Za-z0-9_-]+$/).optional()
    }), req.body || {});
    const withdrawal = await loadAdminWithdrawal(uuid(req.params.id));

    // Historical rows were sometimes marked paid without storing a provider
    // reference. An admin may supply a candidate reference from Paystack; the
    // server verifies the provider object and exact beneficiary before
    // attaching evidence. The wallet and paid status are never changed here.
    if (!withdrawal.transfer_reference) {
      if (withdrawal.status !== 'paid' || withdrawal.transfer_status !== 'unknown' || !body.reference) {
        throw fail(409, 'A legacy paid withdrawal requires its Paystack reference for evidence reconciliation.');
      }
      const transfer = await verifyTransfer(body.reference);
      let verifiedBankCode = withdrawal.bank_code;
      if (!verifiedBankCode) {
        const storedBankName = normalizeAccountName(withdrawal.bank_name);
        const matches = (await listTransferBanks()).filter(bank => {
          const paystackBankName = normalizeAccountName(bank.name);
          return paystackBankName === storedBankName ||
            paystackBankName.startsWith(storedBankName + ' ') ||
            storedBankName.startsWith(paystackBankName + ' ');
        });
        if (matches.length !== 1) {
          throw fail(409, 'The stored bank name cannot be uniquely matched to a Paystack bank. Leave this withdrawal frozen for manual review.');
        }
        verifiedBankCode = matches[0].code;
      }
      try {
        assertVerifiedTransferMatchesWithdrawal(transfer, {
          ...withdrawal,
          bank_code: verifiedBankCode,
          transfer_reference: body.reference
        });
      } catch (error) {
        throw fail(409, error.message || 'Paystack transfer does not match the historical withdrawal.');
      }
      const recipient = transfer.recipient || {};
      const details = recipient.details || {};
      if (!recipient.recipient_code) throw fail(409, 'Verified Paystack recipient code is missing.');
      const { data, error } = await db.rpc('record_legacy_paid_withdrawal_verification', {
        p_id: withdrawal.id,
        p_admin: req.user.id,
        p_reference: body.reference,
        p_recipient_code: recipient.recipient_code,
        p_transfer_code: transfer.transfer_code || null,
        p_amount_kobo: Number(transfer.amount),
        p_currency: String(transfer.currency || '').toUpperCase(),
        p_account_number: String(details.account_number || '').replace(/\D/g, ''),
        p_bank_code: verifiedBankCode,
        p_transfer_status: String(transfer.status || '')
      });
      if (error) throw error;
      return res.json({ ok: true, reference: body.reference, ...(data || {}) });
    }

    if (!withdrawal.transfer_recipient_code) {
      throw fail(409, 'Prepared transfer is missing its saved Paystack recipient. Manual reconciliation is required.');
    }
    const transfer = await verifyTransfer(withdrawal.transfer_reference);
    const result = await recordVerifiedTransfer(transfer, withdrawal, req.user.id, 'admin.transfer.reconcile');
    res.json({ ok: true, reference: withdrawal.transfer_reference, ...result });
  }));

  app.patch('/api/admin/withdrawals/:id', requireAuth, requireRole('admin'), wrap(async (req, res) => {
    const b = validate(z.object({ action: z.enum(['paid', 'reject']), note: z.string().trim().max(300).optional() }), req.body);
    if (b.action === 'reject' && !b.note) throw fail(400, 'A reason is required');
    // Fail closed at the API layer too: the live database may not yet have the
    // hardening migration, so never let an admin click mark a payout as paid.
    if (b.action === 'paid') throw fail(409, 'Payouts are paused until a verified Paystack transfer flow is configured. No withdrawal was marked paid.');
    const { error } = await db.rpc('decide_withdrawal', { p_id: uuid(req.params.id), p_admin: req.user.id, p_action: b.action, p_note: b.note || null });
    if (error) {
      if (/already_decided/.test(error.message)) throw fail(409, 'This withdrawal was already decided.');
      if (/payout_transfer_required/.test(error.message)) throw fail(409, 'A verified Paystack transfer is required before a withdrawal can be marked paid.');
      if (/transfer_in_progress/.test(error.message)) throw fail(409, 'This withdrawal cannot be rejected while its Paystack transfer is in progress.');
      throw fail(400, 'Could not update the withdrawal');
    }
    res.json({ ok: true });
  }));

  // ---------- Self-check: if the customer paid but the return/webhook was missed, settle it when the order is opened ----------
  app.post('/api/payments/check-order/:orderId', requireAuth, limiter, wrap(async (req, res) => {
    const id = uuid(req.params.orderId);
    const { data: o } = await db.from('orders').select('id, payment_status').eq('id', id).eq('customer_id', req.user.id).maybeSingle();
    if (!o) throw fail(404, 'Order not found');
    if (o.payment_status === 'paid') return res.json({ status: 'paid' });
    const since = new Date(Date.now() - 48 * 3600000).toISOString();
    const { data: list } = await db.from('payment_records').select('reference').eq('order_id', id).eq('status', 'initialized').gte('created_at', since).order('created_at', { ascending: false }).limit(3);
    let last = 'none';
    for (const p of list || []) {
      try {
        const r = await confirmAndSettle(p.reference);
        last = r.status;
        if (['settled', 'already_settled'].includes(r.status)) return res.json({ status: 'paid' });
        if (r.status === 'refunded_to_wallet') return res.json({ status: 'refunded' });
      } catch (e) { console.error('check-order failed', p.reference, e.message); last = 'error'; }
    }
    res.json({ status: last });
  }));

  // ---------- Paystack calls us (signature checked on the raw request body) ----------
  app.post('/api/payments/webhook', wrap(async (req, res) => {
    if (!KEY || !req.rawBody) return res.sendStatus(503);
    const sig = String(req.headers['paystack-signature'] || req.headers['x-paystack-signature'] || '');
    if (!verifyPaystackWebhookSignature({ rawBody: req.rawBody, signature: sig, secret: KEY, webhookSecret: WEBHOOK_SECRET, webhookSecrets: [WEBHOOK_SECRET, WEBHOOK_SECRET_PREVIOUS] })) {
      return res.sendStatus(401);
    }
    const ev = req.body || {};
    if (ev.event === 'charge.success' && ev.data && ev.data.reference) {
      try { await confirmAndSettle(String(ev.data.reference)); } catch (e) { console.error('webhook settle failed', e.message); return res.sendStatus(500); } // Paystack will retry
    }
    if (['transfer.success', 'transfer.failed', 'transfer.reversed'].includes(ev.event) && ev.data && ev.data.reference) {
      try {
        const reference = String(ev.data.reference);
        // Webhook payloads are hints only. Verify the transfer directly with Paystack
        // before asking the database to change any withdrawal or wallet balance.
        const transfer = await paystack('/transfer/verify/' + encodeURIComponent(reference));
        if (transfer.reference !== reference) throw fail(502, 'Paystack transfer reference mismatch');
        const recipient = transfer.recipient || {};
        const details = recipient.details || {};
        const verifiedStatus = normalizeTransferStatus(transfer.status);
        // The same signed webhook body can be retried after Paystack's verify
        // endpoint moves from pending/mismatch to a final state. Fingerprint
        // the verified state as well as the raw event so each distinct verified
        // outcome can be processed once without suppressing a later success.
        const eventFingerprint = [
          crypto.createHash('sha256').update(req.rawBody).digest('hex'),
          reference,
          verifiedStatus,
          String(transfer.amount ?? ''),
          String(transfer.currency || '').toUpperCase(),
          String(recipient.recipient_code || ''),
          String(details.account_number || '').replace(/\D/g, ''),
          String(details.bank_code || ''),
          String(transfer.transfer_code || '')
        ].join('\n');
        const eventKey = crypto.createHash('sha256').update(eventFingerprint).digest('hex');
        const { data: eventResult, error } = await db.rpc('record_paystack_withdrawal_event', {
          p_event_key: eventKey,
          p_event_type: ev.event,
          p_transfer_reference: reference,
          p_transfer_status: verifiedStatus,
          p_amount_kobo: Number(transfer.amount),
          p_currency: transfer.currency || null,
          p_recipient_code: recipient.recipient_code || null,
          p_account_number: details.account_number || null,
          p_bank_code: details.bank_code || null,
          p_transfer_code: transfer.transfer_code || null,
          p_failure_reason: transfer.reason || transfer.message || null
        });
        if (error) throw error;
        const outcome = eventResult && eventResult.status || 'unknown_result';
        const acknowledged = [
          'success_verified','funds_released','already_released',
          'late_failure_ignored','duplicate_event'
        ].includes(outcome);
        if (!acknowledged) {
          const { error: auditError } = await log(null, 'paystack_withdrawal_webhook_review',
            'withdrawal_requests', reference, {
              webhook_event: ev.event,
              outcome,
              verified_transfer_status: normalizeTransferStatus(transfer.status),
              event_key: eventKey
            });
          if (auditError) throw auditError;
          console.error('withdrawal webhook requires reconciliation', reference, outcome);
          return res.sendStatus(500); // Retryable outcomes are reprocessed by the migration above.
        }
      } catch (e) {
        console.error('withdrawal transfer webhook failed', e.message);
        return res.sendStatus(500); // Paystack retries; event processing is idempotent
      }
    }
    res.sendStatus(200);
  }));

  // ---------- Sellers cannot accept an unpaid order when JajiGo collects the money ----------
  app.patch('/api/seller/orders/:id/status', requireAuth, wrap(async (req, res, next) => {
    if (!req.body || req.body.status !== 'accepted' || !z.string().uuid().safeParse(req.params.id).success) return next();
    const { data: o } = await db.from('orders').select('payment_status, businesses(owner_id)').eq('id', req.params.id).maybeSingle();
    if (o && o.businesses && o.businesses.owner_id === req.user.id && o.payment_status !== 'paid' && (await paymentMode()) === 'jajigo_collects')
      throw fail(400, 'The customer has not paid yet. Wait for payment before accepting.');
    next();
  }));
  // add paid/unpaid to the seller's order list without touching shopping.js
  app.get('/api/seller/orders', requireAuth, (req, res, next) => {
    const send = res.json.bind(res);
    res.json = (body) => {
      (async () => {
        try {
          if (body && Array.isArray(body.orders) && body.orders.length) {
            const { data } = await db.from('orders').select('id, payment_status').in('id', body.orders.map((o) => o.id));
            const m = Object.fromEntries((data || []).map((x) => [x.id, x.payment_status]));
            body.orders.forEach((o) => { o.payment_status = m[o.id] || 'unpaid'; });
          }
        } catch (e) { /* show the list anyway */ }
        send(body);
      })();
      return res;
    };
    next();
  });

  // ---------- Wallets (read only; money only moves inside the database functions) ----------
  app.get('/api/wallet', requireAuth, wrap(async (req, res) => {
    const requestedId = String(req.get('x-business-id') || req.query.business_id || req.body?.business_id || '').trim();
    if (requestedId) uuid(requestedId);
    let shopQuery = db.from('businesses').select('id').eq('owner_id', req.user.id).eq('marketplace', 'shopping');
    if (requestedId) shopQuery = shopQuery.eq('id', requestedId);
    const { data: shops, error: shopError } = await shopQuery.order('created_at', { ascending: true }).limit(2);
    if (shopError) throw shopError;
    if (!shops || !shops.length) throw fail(403, 'Register a Shopping seller business first');
    if (!requestedId && shops.length > 1) throw fail(409, 'BUSINESS_SELECTION_REQUIRED: Select the shop whose wallet you want to view.');
    const shop = shops[0];
    const { data: w, error: walletError } = await db.from('wallet_accounts').select('id, pending_kobo, available_kobo').eq('owner_id', req.user.id).eq('business_id', shop.id).maybeSingle();
    if (walletError) throw walletError;
    let tx = [];
    let wd = [];
    if (w) {
      const { data, error } = await db.from('wallet_transactions').select('kind, amount_kobo, note, created_at').eq('wallet_id', w.id).order('created_at', { ascending: false }).limit(30);
      if (error) throw error;
      tx = data || [];
      const { data: withdrawals, error: withdrawalError } = await db.from('withdrawal_requests').select('id, amount_kobo, bank_name, account_number, status, admin_note, created_at').eq('wallet_id', w.id).order('created_at', { ascending: false }).limit(10);
      if (withdrawalError) throw withdrawalError;
      wd = withdrawals || [];
    }
    const { data: cr, error: commissionError } = await db.from('commission_records').select('gross_kobo, commission_kobo, mode, settled, voided').eq('business_id', shop.id).eq('voided', false);
    if (commissionError) throw commissionError;
    if (!w && (cr || []).length) throw fail(409, 'Wallet account is missing despite recorded business activity. Support reconciliation is required.');
    const sum = (l, f) => (l || []).reduce((s, x) => s + f(x), 0);
    const { data: ms, error: settingsError } = await db.from('platform_settings').select('value').eq('key', 'min_withdrawal_kobo').maybeSingle();
    if (settingsError) throw settingsError;
    res.json({
      withdrawals: (wd || []).map((x) => ({ ...x, account_number: '••••' + String(x.account_number).slice(-4) })), min_withdrawal_kobo: Number(ms && ms.value) || 50000,
      pending_kobo: w ? w.pending_kobo : 0, available_kobo: w ? w.available_kobo : 0, transactions: tx || [],
      total_sales_kobo: sum(cr, (x) => x.gross_kobo), commission_paid_kobo: sum(cr, (x) => x.commission_kobo),
      commission_owed_kobo: sum((cr || []).filter((x) => x.mode === 'provider_collects' && !x.settled), (x) => x.commission_kobo),
    });
  }));
  app.get('/api/wallet/customer', requireAuth, wrap(async (req, res) => {
    const { data } = await db.from('payment_records').select('amount_kobo, channel, verified_at, order_id, status').eq('customer_id', req.user.id).eq('status', 'success').order('verified_at', { ascending: false }).limit(100);
    const d = new Date(Date.now() + 3600000);                       // Nigeria time
    const day = Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate()) - 3600000;
    const month = Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), 1) - 3600000, year = Date.UTC(d.getUTCFullYear(), 0, 1) - 3600000;
    const tot = (from) => (data || []).filter((p) => new Date(p.verified_at).getTime() >= from).reduce((s, p) => s + p.amount_kobo, 0);
    res.json({ today_kobo: tot(day), month_kobo: tot(month), year_kobo: tot(year), payments: (data || []).slice(0, 20) });
  }));

  // ---------- Admin: read-only pending wallet reconciliation ----------
  app.get('/api/admin/wallet-reconciliation', requireAuth, requireRole('admin'), limiter, wrap(async (req, res) => {
    const { data, error } = await db.rpc('get_pending_wallet_reconciliation', {
      p_admin: req.user.id
    });
    if (error) throw error;
    res.json({ mismatches: data || [], checked_at: new Date().toISOString() });
  }));

  // Available-balance report classifies ledger movements and flags ambiguous rows.
  app.get('/api/admin/wallet-available-reconciliation', requireAuth, requireRole('admin'), limiter, wrap(async (req, res) => {
    const { data, error } = await db.rpc('get_available_wallet_reconciliation', {
      p_admin: req.user.id
    });
    if (error) throw error;
    res.json({ mismatches: data || [], checked_at: new Date().toISOString(), read_only: true });
  }));

  // ---------- Admin: payment settings ----------
  app.get('/api/admin/payment-settings', requireAuth, requireRole('admin'), wrap(async (req, res) => {
    const { data } = await db.from('platform_settings').select('key, value').in('key', ['payment_mode_shopping', 'commission_percent_shopping']);
    const m = Object.fromEntries((data || []).map((x) => [x.key, x.value]));
    res.json({ mode: m.payment_mode_shopping || 'jajigo_collects', commission_percent: Number(m.commission_percent_shopping ?? 10), paystack_configured: !!KEY });
  }));
  app.put('/api/admin/payment-settings', requireAuth, requireRole('admin'), wrap(async (req, res) => {
    const b = validate(z.object({ mode: z.enum(['jajigo_collects', 'provider_collects']), commission_percent: z.number().min(0).max(50) }), req.body);
    const now = new Date().toISOString();
    await db.from('platform_settings').upsert([{ key: 'payment_mode_shopping', value: b.mode, updated_at: now }, { key: 'commission_percent_shopping', value: b.commission_percent, updated_at: now }], { onConflict: 'key' });
    await log(req.user.id, 'payment_settings_changed', 'platform_settings', 'shopping', b);
    res.json({ ok: true });
  }));
};
