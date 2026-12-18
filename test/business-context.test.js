'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { createBusinessContext } = require('../business-context');

function makeHarness(rows, lookupError = null) {
  const calls = [];
  const supabase = {
    from(table) {
      assert.equal(table, 'businesses');
      const filters = [];
      const query = {
        select(columns) { calls.push(['select', columns]); return query; },
        eq(column, value) { calls.push(['eq', column, value]); filters.push([column, value]); return query; },
        order(column, options) { calls.push(['order', column, options]); return query; },
        limit(value) {
          calls.push(['limit', value]);
          query.then = (resolve, reject) => {
            const data = (rows || []).filter(row => filters.every(([key, val]) => row[key] === val)).slice(0, value);
            return Promise.resolve({ data, error: lookupError }).then(resolve, reject);
          };
          return query;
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

function request({ user, businessId, body = {}, query = {} } = {}) {
  return {
    user, body, query,
    get(name) { return name === 'x-business-id' ? businessId || '' : ''; }
  };
}

const shops = [
  { id: 'shop-1', owner_id: 'user-1', marketplace: 'shopping', name: 'Corner Shop', verification: 'approved' },
  { id: 'shop-2', owner_id: 'user-1', marketplace: 'shopping', name: 'Mini Mart', verification: 'pending' },
  { id: 'shop-3', owner_id: 'user-1', marketplace: 'shopping', name: 'Third Shop', verification: 'approved' },
  { id: 'service-1', owner_id: 'user-1', marketplace: 'services', name: 'Barber', verification: 'approved' },
  { id: 'other-owner', owner_id: 'user-2', marketplace: 'shopping', name: 'Other Shop', verification: 'approved' }
];

async function run(rows, req, options = {}, lookupError = null) {
  const { supabase, calls } = makeHarness(rows, lookupError);
  const res = response();
  let calledNext = false;
  let nextError = null;
  await createBusinessContext({ supabase, logger: { error() {} } })(options)(req, res, error => {
    calledNext = true;
    nextError = error || null;
  });
  return { res, req, calls, calledNext, nextError };
}

test('rejects unauthenticated requests', async () => {
  const out = await run([], request(), { marketplace: 'shopping' });
  assert.equal(out.res.statusCode, 401);
  assert.equal(out.calledNext, false);
});

test('selects the only owned business for legacy single-business accounts', async () => {
  const business = shops[0];
  const out = await run([business], request({ user: { id: 'user-1' } }), { marketplace: 'shopping' });
  assert.equal(out.calledNext, true);
  assert.equal(out.req.businessId, business.id);
  assert.equal(out.req.business, business);
});

test('requires explicit selection when multiple owned businesses match', async () => {
  const out = await run(shops, request({ user: { id: 'user-1' } }), { marketplace: 'shopping' });
  assert.equal(out.res.statusCode, 409);
  assert.equal(out.res.body.error, 'BUSINESS_SELECTION_REQUIRED');
  assert.deepEqual(out.res.body.businesses.map(x => x.id), ['shop-1', 'shop-2', 'shop-3']);
  assert.equal(out.calledNext, false);
});

test('explicitly selects the requested owned shop, even when owner has multiple businesses', async () => {
  const out = await run(shops, request({ user: { id: 'user-1' }, businessId: 'shop-2' }), { marketplace: 'shopping' });
  assert.equal(out.calledNext, true);
  assert.equal(out.req.businessId, 'shop-2');
  assert.equal(out.req.business.name, 'Mini Mart');
});

test('rejects a business owned by another account', async () => {
  const out = await run(shops, request({ user: { id: 'user-1' }, businessId: 'other-owner' }), { marketplace: 'shopping' });
  assert.equal(out.res.statusCode, 404);
  assert.equal(out.calledNext, false);
});

test('does not allow a services business into the shopping dashboard', async () => {
  const out = await run(shops, request({ user: { id: 'user-1' }, businessId: 'service-1' }), { marketplace: 'shopping' });
  assert.equal(out.res.statusCode, 404);
  assert.equal(out.calledNext, false);
});

test('resolves a services business only in the services dashboard', async () => {
  const out = await run(shops, request({ user: { id: 'user-1' }, businessId: 'service-1' }), { marketplace: 'services' });
  assert.equal(out.calledNext, true);
  assert.equal(out.req.business.marketplace, 'services');
});

test('accepts legacy body business_id selection', async () => {
  const out = await run(shops, request({ user: { id: 'user-1' }, body: { business_id: 'shop-2' } }), { marketplace: 'shopping' });
  assert.equal(out.calledNext, true);
  assert.equal(out.req.businessId, 'shop-2');
});

test('accepts legacy query business_id selection', async () => {
  const out = await run(shops, request({ user: { id: 'user-1' }, query: { business_id: 'service-1' } }), { marketplace: 'services' });
  assert.equal(out.calledNext, true);
  assert.equal(out.req.businessId, 'service-1');
});

test('rejects database lookup failures without continuing', async () => {
  const out = await run(null, request({ user: { id: 'user-1' } }), { marketplace: 'shopping' }, new Error('database unavailable'));
  assert.equal(out.res.statusCode, 500);
  assert.equal(out.calledNext, false);
});


test('prefers the explicit business header over legacy body selection', async () => {
  const out = await run(shops, request({
    user: { id: 'user-1' },
    businessId: 'shop-1',
    body: { business_id: 'service-1' }
  }), { marketplace: 'shopping' });
  assert.equal(out.calledNext, true);
  assert.equal(out.req.businessId, 'shop-1');
});

test('supports authenticated user_id when id is not present', async () => {
  const out = await run([shops[0]], request({ user: { user_id: 'user-1' } }), { marketplace: 'shopping' });
  assert.equal(out.calledNext, true);
  assert.equal(out.req.businessId, 'shop-1');
});

test('requires explicit selection when marketplace scope is omitted and owner has multiple businesses', async () => {
  const out = await run(shops, request({ user: { id: 'user-1' } }));
  assert.equal(out.res.statusCode, 409);
  assert.equal(out.res.body.error, 'BUSINESS_SELECTION_REQUIRED');
  assert.deepEqual(out.res.body.businesses.map(x => x.id), ['shop-1', 'shop-2', 'shop-3', 'service-1']);
});
