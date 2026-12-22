'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const payments = require('../payments');

test('a successful non-NGN Paystack charge is closed and audited without a naira wallet credit', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  const previousFetch = global.fetch;
  process.env.PAYSTACK_SECRET_KEY = 'test_paystack_secret';
  const updates = [];
  const audits = [];
  const routes = new Map();

  global.fetch = async () => ({
    ok: true,
    async json() {
      return {
        status: true,
        data: {
          reference: 'JG_wrong_currency_test',
          status: 'success',
          amount: 25000,
          requested_amount: 20000,
          currency: 'USD',
          channel: 'card'
        }
      };
    }
  });

  const db = {
    from(table) {
      const filters = [];
      const query = {
        select() { return query; },
        update(values) { updates.push({ table, values, filters }); return query; },
        insert(values) { audits.push({ table, values }); return query; },
        eq(column, value) { filters.push([column, value]); return query; },
        maybeSingle() {
          return Promise.resolve({
            data: table === 'payment_records'
              ? { reference: 'JG_wrong_currency_test', status: 'initialized', order_id: 'order-1' }
              : null,
            error: null
          });
        },
        then(resolve, reject) {
          return Promise.resolve({ data: null, error: null }).then(resolve, reject);
        }
      };
      return query;
    },
    async rpc() {
      throw new Error('settle_payment must not be called for non-NGN currency');
    }
  };

  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers); },
    post(path, ...handlers) { routes.set('POST ' + path, handlers); },
    patch(path, ...handlers) { routes.set('PATCH ' + path, handlers); },
    put(path, ...handlers) { routes.set('PUT ' + path, handlers); }
  };

  try {
    payments({
      app, db,
      requireAuth: (_req, _res, next) => next(),
      requireRole: () => (_req, _res, next) => next(),
      wrap: fn => fn,
      validate: (schema, data) => schema.parse(data)
    });

    const route = routes.get('GET /api/payments/verify/:reference').at(-1);
    const res = {
      statusCode: 200,
      body: null,
      status(code) { this.statusCode = code; return this; },
      json(body) { this.body = body; return this; }
    };

    await route({
      params: { reference: 'JG_wrong_currency_test' },
      user: { id: 'customer-1' }
    }, res);

    assert.equal(res.body.status, 'currency_mismatch');
    assert.match(res.body.note, /manual review/);
    assert.equal(updates.length, 1);
    assert.equal(updates[0].table, 'payment_records');
    assert.equal(updates[0].values.status, 'failed');
    assert.ok(updates[0].values.verified_at);
    assert.equal(updates[0].values.raw_response.currency, 'USD');
    assert.ok(updates[0].filters.some(([key, value]) => key === 'status' && value === 'initialized'));
    assert.equal(audits.length, 1);
    assert.equal(audits[0].values.action, 'payment_wrong_currency');
    assert.equal(audits[0].values.details.currency, 'USD');
  } finally {
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
    global.fetch = previousFetch;
  }
});


test('partially refunded payments are reported accurately without re-settlement', async () => {
  const previousFetch = global.fetch;
  let fetchCalls = 0;
  global.fetch = async () => { fetchCalls += 1; throw new Error('must not re-verify a terminal partial refund'); };
  const routes = new Map();
  const db = {
    from(table) {
      const query = {
        select() { return query; },
        eq() { return query; },
        maybeSingle() {
          return Promise.resolve({
            data: table === 'payment_records'
              ? { reference: 'JG_partial_refund_test', status: 'partially_refunded', order_id: 'order-2' }
              : null,
            error: null
          });
        }
      };
      return query;
    }
  };
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers); },
    post(path, ...handlers) { routes.set('POST ' + path, handlers); },
    patch(path, ...handlers) { routes.set('PATCH ' + path, handlers); },
    put(path, ...handlers) { routes.set('PUT ' + path, handlers); }
  };
  try {
    payments({
      app, db,
      requireAuth: (_req, _res, next) => next(),
      requireRole: () => (_req, _res, next) => next(),
      wrap: fn => fn,
      validate: (schema, data) => schema.parse(data)
    });
    const route = routes.get('GET /api/payments/verify/:reference').at(-1);
    const res = {
      statusCode: 200, body: null,
      status(code) { this.statusCode = code; return this; },
      json(body) { this.body = body; return this; }
    };
    await route({ params: { reference: 'JG_partial_refund_test' }, user: { id: 'customer-2' } }, res);
    assert.equal(res.body.status, 'partially_refunded');
    assert.equal(res.body.order_id, 'order-2');
    assert.equal(fetchCalls, 0);
  } finally {
    global.fetch = previousFetch;
  }
});


test('fee-on-top surplus without requested_amount never becomes customer wallet credit', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  const previousFetch = global.fetch;
  process.env.PAYSTACK_SECRET_KEY = 'test_paystack_secret';
  const auditRows = [];
  const rpcCalls = [];
  const routes = new Map();
  global.fetch = async () => ({
    ok: true,
    async json() {
      return { status: true, data: {
        reference: 'JG_fee_surplus_test', status: 'success',
        amount: 102000, currency: 'NGN', channel: 'card'
      } };
    }
  });
  const db = {
    from(table) {
      const query = {
        select() { return query; },
        eq() { return query; },
        insert(values) { auditRows.push({ table, values }); return query; },
        maybeSingle() {
          return Promise.resolve({ data: {
            reference: 'JG_fee_surplus_test', status: 'initialized',
            order_id: 'order-fee', amount_kobo: 100000
          }, error: null });
        },
        then(resolve, reject) {
          return Promise.resolve({ data: null, error: null }).then(resolve, reject);
        }
      };
      return query;
    },
    async rpc(name, args) {
      rpcCalls.push({ name, args });
      return { data: { status: 'settled' }, error: null };
    }
  };
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers.at(-1)); },
    post() {}, patch() {}, put() {}
  };
  try {
    registerPayments({
      app, db,
      requireAuth: (_req, _res, next) => next(),
      requireRole: () => (_req, _res, next) => next(),
      wrap: fn => fn,
      validate: (schema, data) => schema.parse(data)
    });
    const route = routes.get('GET /api/payments/verify/:reference');
    const res = {
      body: null, statusCode: 200,
      status(code) { this.statusCode = code; return this; },
      json(body) { this.body = body; return this; }
    };
    await route({ params: { reference: 'JG_fee_surplus_test' }, user: { id: 'customer-fee' } }, res);
    assert.equal(res.body.status, 'success');
    assert.equal(rpcCalls.length, 1);
    assert.equal(rpcCalls[0].name, 'settle_payment');
    assert.equal(rpcCalls[0].args.p_amount, 100000);
    assert.ok(auditRows.some(row => row.values.action === 'payment_surplus_without_requested_amount'));
  } finally {
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
    global.fetch = previousFetch;
  }
});

test('malformed verified payment amount is audited and never reaches settlement', async () => {
  const previousSecret = process.env.PAYSTACK_SECRET_KEY;
  const previousFetch = global.fetch;
  process.env.PAYSTACK_SECRET_KEY = 'test_paystack_secret';
  const auditRows = [];
  const rpcCalls = [];
  const routes = new Map();
  global.fetch = async () => ({
    ok: true,
    async json() {
      return { status: true, data: {
        reference: 'JG_bad_amount_test', status: 'success',
        amount: 'not-an-integer', requested_amount: 100000, currency: 'NGN'
      } };
    }
  });
  const db = {
    from(table) {
      const query = {
        select() { return query; },
        eq() { return query; },
        insert(values) { auditRows.push({ table, values }); return query; },
        maybeSingle() {
          return Promise.resolve({ data: {
            reference: 'JG_bad_amount_test', status: 'initialized',
            order_id: 'order-bad', amount_kobo: 100000
          }, error: null });
        },
        then(resolve, reject) {
          return Promise.resolve({ data: null, error: null }).then(resolve, reject);
        }
      };
      return query;
    },
    async rpc(name, args) { rpcCalls.push({ name, args }); return { data: null, error: null }; }
  };
  const app = {
    get(path, ...handlers) { routes.set('GET ' + path, handlers.at(-1)); },
    post() {}, patch() {}, put() {}
  };
  try {
    registerPayments({
      app, db,
      requireAuth: (_req, _res, next) => next(),
      requireRole: () => (_req, _res, next) => next(),
      wrap: fn => fn,
      validate: (schema, data) => schema.parse(data)
    });
    const route = routes.get('GET /api/payments/verify/:reference');
    const res = {
      body: null, statusCode: 200,
      status(code) { this.statusCode = code; return this; },
      json(body) { this.body = body; return this; }
    };
    await route({ params: { reference: 'JG_bad_amount_test' }, user: { id: 'customer-bad' } }, res);
    assert.equal(res.body.status, 'amount_invalid_review');
    assert.equal(rpcCalls.length, 0);
    assert.ok(auditRows.some(row => row.values.action === 'payment_invalid_verified_amount'));
  } finally {
    if (previousSecret === undefined) delete process.env.PAYSTACK_SECRET_KEY;
    else process.env.PAYSTACK_SECRET_KEY = previousSecret;
    global.fetch = previousFetch;
  }
});
