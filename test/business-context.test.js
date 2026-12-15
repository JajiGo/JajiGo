'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { createBusinessContext } = require('../business-context');

function makeHarness(rows, lookupError = null) {
  const calls = [];
  const supabase = {
    from(table) {
      assert.equal(table, 'businesses');
      const query = {
        select(columns) { calls.push(['select', columns]); return query; },
        eq(column, value) { calls.push(['eq', column, value]); return query; },
        order(column, options) { calls.push(['order', column, options]); return query; },
        limit(value) { calls.push(['limit', value]); return query; },
        then(resolve, reject) {
          return Promise.resolve({ data: rows, error: lookupError }).then(resolve, reject);
        }
      };
      return query;
    }
  };
  return { supabase, calls };
}

function response() {
  return {
    statusCode: 200,
    body: null,
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; }
  };
}

function request({ user, businessId, marketplace = 'shopping' } = {}) {
  return {
    user,
    body: {},
    query: {},
    get(name) { return name === 'x-business-id' ? businessId || '' : ''; }
  };
}

test('rejects unauthenticated requests', async () => {
  const { supabase } = makeHarness([]);
  const res = response();
  let calledNext = false;
  await createBusinessContext({ supabase })({ marketplace: 'shopping' })(
    request(), res, () => { calledNext = true; }
  );
  assert.equal(res.statusCode, 401);
  assert.equal(calledNext, false);
});

test('selects the only owned business for legacy single-business accounts', async () => {
  const business = {
    id: 'biz-1', owner_id: 'user-1', marketplace: 'shopping',
    name: 'Corner Shop', verification: 'approved'
  };
  const { supabase } = makeHarness([business]);
  const req = request({ user: { id: 'user-1' } });
  const res = response();
  let calledNext = false;

  await createBusinessContext({ supabase })({ marketplace: 'shopping' })(
    req, res, () => { calledNext = true; }
  );

  assert.equal(calledNext, true);
  assert.equal(req.businessId, 'biz-1');
  assert.equal(req.business, business);
});

test('requires explicit selection when multiple owned businesses match', async () => {
  const rows = [
    { id: 'biz-1', owner_id: 'user-1', marketplace: 'shopping', name: 'Shop 1', verification: 'approved' },
    { id: 'biz-2', owner_id: 'user-1', marketplace: 'shopping', name: 'Shop 2', verification: 'pending' }
  ];
  const { supabase } = makeHarness(rows);
  const res = response();
  let calledNext = false;

  await createBusinessContext({ supabase })({ marketplace: 'shopping' })(
    request({ user: { id: 'user-1' } }), res, () => { calledNext = true; }
  );

  assert.equal(res.statusCode, 409);
  assert.equal(res.body.error, 'BUSINESS_SELECTION_REQUIRED');
  assert.equal(res.body.businesses.length, 2);
  assert.equal(calledNext, false);
});

test('does not resolve a business owned by another account', async () => {
  const { supabase } = makeHarness([]);
  const res = response();
  let calledNext = false;

  await createBusinessContext({ supabase })({ marketplace: 'shopping' })(
    request({ user: { id: 'user-1' }, businessId: 'someone-elses-business' }),
    res,
    () => { calledNext = true; }
  );

  assert.equal(res.statusCode, 404);
  assert.equal(calledNext, false);
});

test('rejects database lookup failures without continuing', async () => {
  const { supabase } = makeHarness(null, new Error('database unavailable'));
  const res = response();
  let calledNext = false;

  await createBusinessContext({ supabase, logger: { error() {} } })({ marketplace: 'shopping' })(
    request({ user: { id: 'user-1' } }), res, () => { calledNext = true; }
  );

  assert.equal(res.statusCode, 500);
  assert.equal(calledNext, false);
});
