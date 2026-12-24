'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const shopping = require('../shopping');

function setup(reviews, options = {}) {
  const rangeCalls = [];
  let route;
  const shop = {
    id: 'shop-1', name: 'Test Shop', custom_type: 'Groceries',
    provider_business_types: { name: 'Groceries' }
  };
  const db = {
    from(table) {
      let fields = '';
      let start = 0;
      let end = Infinity;
      let requestedLimit = Infinity;
      const q = {
        select(value) { fields = value; return q; },
        eq() { return q; },
        order() { return q; },
        limit(value) { requestedLimit = value; return q; },
        in() { return q; },
        not() { return q; },
        range(a, b) {
          start = a;
          end = b;
          rangeCalls.push({ table, start: a, end: b });
          return q;
        },
        maybeSingle() {
          return Promise.resolve({
            data: options.shopError ? null : shop,
            error: options.shopError || null
          });
        },
        then(resolve, reject) {
          let result = { data: [], error: null };
          if (table === 'products' || table === 'order_items') {
            result = { data: [], error: options[table + 'Error'] || null };
          } else if (table === 'reviews') {
            if (fields === 'rating') {
              result = {
                data: reviews.slice(start, end + 1).map(({ rating }) => ({ rating })),
                count: reviews.length,
                error: options.ratingError || null
              };
            } else {
              result = {
                data: reviews.slice(0, requestedLimit).map((review, index) => ({
                  id: String(index + 1),
                  rating: review.rating,
                  comment: 'Review',
                  created_at: new Date(1700000000000 - index * 1000).toISOString(),
                  profiles: { full_name: 'Customer One' },
                  shop_review_photos: [],
                  shop_review_replies: []
                })),
                error: options.displayReviewError || null
              };
            }
          }
          return Promise.resolve(result).then(resolve, reject);
        }
      };
      return q;
    }
  };
  const app = {
    get(path, ...handlers) {
      if (path === '/api/shopping/shops/:id') route = handlers.at(-1);
    },
    post() {}, put() {}, patch() {}, delete() {}
  };
  shopping({
    app, db, requireAuth: () => {}, requireRole: () => {},
    wrap: fn => fn, validate: (schema, data) => schema.parse(data),
    audit: () => {}, SUPABASE_URL: ''
  });
  return { route, rangeCalls };
}

function response() {
  return {
    statusCode: 200,
    body: null,
    status(code) { this.statusCode = code; return this; },
    json(value) { this.body = value; return this; }
  };
}

test('shop profile summary uses every visible rating while displaying only the latest 30 reviews', async () => {
  const reviews = [
    ...Array.from({ length: 5 }, () => ({ rating: 1 })),
    ...Array.from({ length: 30 }, () => ({ rating: 5 }))
  ];
  const { route } = setup(reviews);
  const out = response();
  await route({ params: { id: 'shop-1' } }, out);
  assert.equal(out.body.shop_reviews.summary.count, 35);
  assert.equal(out.body.shop_reviews.summary.average, 4.4);
  assert.equal(out.body.shop_reviews.reviews.length, 30);
});

test('shop profile fails instead of returning a false zero summary when rating lookup fails', async () => {
  const { route } = setup([{ rating: 4 }], { ratingError: new Error('rating lookup failed') });
  await assert.rejects(
    route({ params: { id: 'shop-1' } }, response()),
    /rating lookup failed/
  );
});

test('shop profile paginates rating summaries beyond the 500-row batch size', async () => {
  const reviews = Array.from({ length: 1205 }, () => ({ rating: 3 }));
  const { route, rangeCalls } = setup(reviews);
  const out = response();
  await route({ params: { id: 'shop-1' } }, out);
  assert.equal(out.body.shop_reviews.summary.count, 1205);
  assert.equal(out.body.shop_reviews.summary.average, 3);
  assert.equal(out.body.shop_reviews.reviews.length, 30);
  assert.deepEqual(
    rangeCalls.filter(call => call.table === 'reviews').map(({ start, end }) => [start, end]),
    [[0, 499], [500, 999], [1000, 1499]]
  );
});
