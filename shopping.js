// JajiGo Shopping marketplace API (Step 3)
const crypto = require('crypto');
const { z } = require('zod');

module.exports = function shopping({ app, db, requireAuth, requireRole, wrap, validate, audit, SUPABASE_URL }) {
  const SHOP_FIELDS = 'id, name, description, address, phone, logo_url, cover_url, opening_hours, offers_delivery, morning_rush_approved, business_type_id, custom_type, provider_business_types(name)';
  const PRODUCT_FIELDS = 'id, business_id, category_id, name, description, price_kobo, discount_percent, stock, is_morning_rush, product_images(image_url, sort_order)';
  const finalPrice = (p) => Math.round(p.price_kobo * (100 - (p.discount_percent || 0)) / 100);
  const fail = (status, msg) => Object.assign(new Error(msg), { status });
  const escapeLike = (s) => s.replace(/[^\p{L}\p{N} -]/gu, ' ').trim();

  async function approvedShopIds() {
    const { data } = await db.from('businesses').select('id').eq('marketplace', 'shopping').eq('verification', 'approved');
    return (data || []).map((b) => b.id);
  }
  // The caller's approved Shopping business (sellers only touch their own)
  async function myShop(req) {
    const requestedId = String(req.get('x-business-id') || req.query.business_id || req.body?.business_id || '').trim();
    let q = db.from('businesses').select('*').eq('owner_id', req.user.id).eq('marketplace', 'shopping');
    if (requestedId) q = q.eq('id', requestedId);
    const { data, error } = await q.order('created_at', { ascending: true }).limit(2);
    if (error) throw error;
    const rows = data || [];
    if (!rows.length) throw fail(403, 'Register a Shopping seller business first, or check your selected business.');
    if (!requestedId && rows.length > 1) throw fail(409, 'BUSINESS_SELECTION_REQUIRED: Choose a shop using the business selector and try again.');
    const shop = rows[0];
    if (shop.verification !== 'approved') throw fail(403, 'Your shop is not approved yet');
    return shop;
  }
  const notify = (user_id, title, body, kind) => db.from('notifications').insert({ user_id, title, body, kind });

  // ---------- PUBLIC BROWSING ----------
  app.get('/api/shopping/categories', wrap(async (req, res) => {
    const { data } = await db.from('shopping_categories').select('id, name').eq('is_active', true).order('name');
    res.json({ categories: data });
  }));

  app.get('/api/shopping/shop-types', wrap(async (req, res) => {
    const { data: registered, error: registeredError } = await db.from('provider_business_types').select('name')
      .eq('marketplace', 'shopping').eq('is_active', true).order('name');
    if (registeredError) throw registeredError;
    const customRows = [];
    for (let offset = 0; ; offset += 500) {
      const { data, error } = await db.from('businesses').select('custom_type')
        .eq('marketplace', 'shopping').eq('verification', 'approved')
        .not('custom_type', 'is', null).order('custom_type').order('id', { ascending: true }).range(offset, offset + 499);
      if (error) throw error;
      const page = data || [];
      customRows.push(...page);
      if (page.length < 500) break;
    }
    const names = new Set();
    (registered || []).forEach((row) => {
      const name = String(row.name || '').trim();
      if (name) names.add(name);
    });
    customRows.forEach((row) => {
      const name = String(row.custom_type || '').trim();
      if (name) names.add(name);
    });
    res.json({ shop_types: [...names].sort((a, b) => a.localeCompare(b)) });
  }));

  app.get('/api/shopping/shops', wrap(async (req, res) => {
    const requestedLimit = Number.parseInt(req.query.limit, 10);
    const requestedOffset = Number.parseInt(req.query.offset, 10);
    const pageSize = Number.isFinite(requestedLimit) ? Math.max(1, Math.min(50, requestedLimit)) : 50;
    const offset = Number.isFinite(requestedOffset) ? Math.max(0, Math.min(1000000, requestedOffset)) : 0;
    let q = db.from('businesses').select(SHOP_FIELDS, { count: 'exact' })
      .eq('marketplace', 'shopping').eq('verification', 'approved')
      .order('created_at', { ascending: false }).order('id', { ascending: true });
    const rawTerm = req.query.q == null ? '' : String(req.query.q).trim();
    const term = rawTerm ? escapeLike(rawTerm).slice(0, 80) : '';
    if (rawTerm && !term) return res.json({ shops: [], pagination: { limit: pageSize, offset, total: 0, has_more: false, next_offset: null } });
    if (term) q = q.or(`name.ilike.%${term}%,address.ilike.%${term}%,custom_type.ilike.%${term}%`);
    if (req.query.morning_rush === 'true') q = q.eq('morning_rush_approved', true);
    const { data, count, error } = await q.range(offset, offset + pageSize - 1);
    if (error) throw error;
    const shops = data || [];
    const hasMore = shops.length === pageSize && (count == null || offset + shops.length < count);
    res.json({
      shops,
      pagination: {
        limit: pageSize,
        offset,
        total: Number.isFinite(count) ? count : null,
        has_more: hasMore,
        next_offset: hasMore ? offset + shops.length : null,
      },
    });
  }));

  app.get('/api/shopping/shops/:id', wrap(async (req, res) => {
    const { data: shop, error: shopError } = await db.from('businesses').select(SHOP_FIELDS).eq('id', req.params.id).eq('marketplace', 'shopping').eq('verification', 'approved').maybeSingle();
    if (shopError) throw shopError;
    if (!shop) return res.status(404).json({ error: 'Shop not found' });
    const [pr, rr, sr] = await Promise.all([
      db.from('products').select(PRODUCT_FIELDS).eq('business_id', shop.id).eq('is_available', true).eq('is_approved', true).order('created_at', { ascending: false }),
      db.from('reviews').select('id, rating, comment, created_at, profiles(full_name), shop_review_photos(image_url), shop_review_replies(body, businesses(name))').eq('business_id', shop.id).eq('status', 'visible').order('created_at', { ascending: false }).limit(30),
      db.from('order_items').select('quantity, product_id, orders!inner(business_id, status)').eq('orders.business_id', shop.id).in('orders.status', ['delivered', 'completed']).not('product_id', 'is', null),
    ]);
    if (pr.error) throw pr.error;
    if (rr.error) throw rr.error;
    if (sr.error) throw sr.error;
    const products = pr.data || [], reviews = rr.data || [], soldRows = sr.data || [], sales = {};
    soldRows.forEach((x) => { if (x.product_id) sales[x.product_id] = (sales[x.product_id] || 0) + Number(x.quantity || 0); });
    const bestIds = Object.entries(sales).sort((a,b) => b[1]-a[1]).slice(0,6);
    const best = products.filter(p => bestIds.some(([id]) => id === p.id)).sort((a,b) => (sales[b.id]||0)-(sales[a.id]||0)).map(p => ({ ...p, sold_count: sales[p.id], final_price_kobo: finalPrice(p) }));
    let ratingCount = 0, ratingSum = 0;
    for (let offset = 0; ; offset += 500) {
      const { data, count, error } = await db.from('reviews').select('rating', { count: 'exact' })
        .eq('business_id', shop.id).eq('status', 'visible').range(offset, offset + 499);
      if (error) throw error;
      const page = data || [];
      ratingCount += page.length;
      ratingSum += page.reduce((sum, review) => sum + Number(review.rating || 0), 0);
      if (page.length < 500 || (Number.isFinite(count) && offset + page.length >= count)) break;
    }
    const count = ratingCount, average = count ? Math.round(ratingSum / count * 10) / 10 : 0;
    const type = shop.custom_type || (Array.isArray(shop.provider_business_types) ? shop.provider_business_types[0]?.name : shop.provider_business_types?.name) || 'Local shop';
    res.json({ shop: { ...shop, business_type: type }, products: products.map(p => ({ ...p, final_price_kobo: finalPrice(p) })), best_sellers: best, shop_reviews: { summary: { count, average }, reviews: reviews.map(r => { const reply = Array.isArray(r.shop_review_replies) ? r.shop_review_replies[0] : r.shop_review_replies; return { id:r.id, rating:r.rating, comment:r.comment, created_at:r.created_at, customer_name:(r.profiles?.full_name||'Customer').trim().split(/\s+/)[0], photos:r.shop_review_photos||[], reply:reply?{body:reply.body,shop:reply.businesses?.name}:null }; }) } });
  }));

  app.get('/api/shopping/products', wrap(async (req, res) => {
    const ids = await approvedShopIds();
    if (!ids.length) return res.json({ products: [] });
    let q = db.from('products').select(PRODUCT_FIELDS).in('business_id', ids)
      .eq('is_available', true).eq('is_approved', true).gt('stock', 0).limit(60);
    if (req.query.q) q = q.ilike('name', `%${escapeLike(String(req.query.q))}%`);
    if (req.query.category_id) q = q.eq('category_id', Number(req.query.category_id));
    if (req.query.shop_id) q = q.eq('business_id', String(req.query.shop_id));
    if (req.query.min_price) q = q.gte('price_kobo', Number(req.query.min_price));
    if (req.query.max_price) q = q.lte('price_kobo', Number(req.query.max_price));
    if (req.query.morning_rush === 'true') q = q.eq('is_morning_rush', true).eq('morning_rush_status', 'approved');
    const { data } = await q;
    res.json({ products: (data || []).map((p) => ({ ...p, final_price_kobo: finalPrice(p) })) });
  }));

  // ---------- CART ----------
  app.get('/api/shopping/cart', requireAuth, wrap(async (req, res) => {
    const { data } = await db.from('shopping_cart_items')
      .select('quantity, products(id, business_id, name, price_kobo, discount_percent, stock, is_available)').eq('customer_id', req.user.id);
    const items = (data || []).map((i) => ({ product_id: i.products.id, business_id: i.products.business_id, name: i.products.name,
      quantity: i.quantity, unit_price_kobo: finalPrice(i.products), in_stock: i.products.is_available && i.products.stock >= i.quantity }));
    res.json({ items, subtotal_kobo: items.reduce((s, i) => s + i.unit_price_kobo * i.quantity, 0) });
  }));

  app.put('/api/shopping/cart', requireAuth, wrap(async (req, res) => {
    const b = validate(z.object({ product_id: z.string().uuid(), quantity: z.number().int().min(0).max(50) }), req.body);
    if (b.quantity === 0) {
      await db.from('shopping_cart_items').delete().eq('customer_id', req.user.id).eq('product_id', b.product_id);
      return res.json({ ok: true });
    }
    const ids = await approvedShopIds();
    const { data: p } = await db.from('products').select('id, business_id, stock, is_available, is_approved').eq('id', b.product_id).maybeSingle();
    if (!p || !ids.includes(p.business_id) || !p.is_available || !p.is_approved) throw fail(404, 'Product not available');
    if (p.stock < b.quantity) throw fail(400, `Only ${p.stock} left in stock`);
    await db.from('shopping_cart_items').upsert({ customer_id: req.user.id, product_id: b.product_id, quantity: b.quantity }, { onConflict: 'customer_id,product_id' });
    res.json({ ok: true });
  }));

  // ---------- ATOMIC CHECKOUT (one transaction across every Shopping business) ----------
  app.post('/api/shopping/orders', requireAuth, wrap(async (req, res) => {
    const b = validate(z.object({
      fulfilment: z.enum(['delivery', 'pickup']),
      delivery_address: z.string().min(5).max(300).optional(),
      scheduled_for: z.string().datetime().optional(),
      visitor_key: z.string().uuid().optional(),
      checkout_key: z.string().uuid().optional(),
    }), req.body);
    if (b.fulfilment === 'delivery' && !b.delivery_address) throw fail(400, 'Delivery address is required');

    // The client should reuse this key when retrying the same checkout after a
    // network timeout. A server-generated fallback preserves compatibility.
    const requestKey = b.checkout_key || req.get('idempotency-key') || crypto.randomUUID();
    if (!z.string().uuid().safeParse(requestKey).success) throw fail(400, 'Invalid checkout idempotency key');

    const { data, error } = await db.rpc('create_shopping_checkout', {
      p_customer_id: req.user.id,
      p_fulfilment: b.fulfilment,
      p_delivery_address: b.delivery_address || null,
      p_scheduled_for: b.scheduled_for || null,
      p_visitor_key: b.visitor_key || null,
      p_request_key: requestKey,
    });
    if (error) {
      const message = String(error.message || 'Checkout failed');
      if (message.startsWith('CHECKOUT_EMPTY:') || message.startsWith('CHECKOUT_INVALID:') ||
          message.startsWith('CHECKOUT_UNAVAILABLE:')) {
        throw fail(400, message.replace(/^CHECKOUT_[A-Z]+:\\s*/, ''));
      }
      if (message.startsWith('CHECKOUT_STOCK:') || message.startsWith('CHECKOUT_IN_PROGRESS:')) {
        throw fail(409, message.replace(/^CHECKOUT_[A-Z]+:\\s*/, ''));
      }
      throw error;
    }
    if (!data || !Array.isArray(data.orders)) throw new Error('Checkout returned an invalid response');

    // Notifications are best-effort and deliberately outside the money/order
    // transaction. A notification outage must not undo a successfully placed order.
    if (!data.replayed) {
      for (const order of data.orders) {
        try {
          const { data: shop } = await db.from('businesses').select('owner_id')
            .eq('id', order.business_id).maybeSingle();
          if (shop?.owner_id) {
            await notify(shop.owner_id, 'New order',
              `You have a new order of ₦${(Number(order.total_kobo) / 100).toLocaleString()}`, 'order');
          }
        } catch (_) { /* notification retry can be handled separately */ }
      }
    }
    res.status(201).json(data);
  }));

  // ---------- CUSTOMER ORDERS ----------
  app.get('/api/shopping/orders', requireAuth, wrap(async (req, res) => {
    const { data } = await db.from('orders').select('id, status, fulfilment, total_kobo, created_at, businesses(name, logo_url)')
      .eq('customer_id', req.user.id).order('created_at', { ascending: false }).limit(50);
    res.json({ orders: data });
  }));

  app.get('/api/shopping/orders/:id', requireAuth, wrap(async (req, res) => {
    const { data } = await db.from('orders').select('*, order_items(*), businesses(name, phone, address)')
      .eq('id', req.params.id).eq('customer_id', req.user.id).maybeSingle();
    if (!data) throw fail(404, 'Order not found');
    res.json({ order: data }); // includes delivery_code so ONLY the customer sees it
  }));

  app.post('/api/shopping/orders/:id/cancel', requireAuth, wrap(async (req, res) => {
    const { data, error } = await db.rpc('cancel_shopping_order_atomic', {
      p_order_id: req.params.id,
      p_customer_id: req.user.id,
      p_business_id: null,
      p_expected_status: 'pending',
      p_target_status: 'cancelled',
      p_reason: 'Cancelled by customer',
    });
    if (error) {
      if (String(error.message || '').startsWith('ORDER_STATUS_CONFLICT:')) throw fail(409, 'This order can no longer be cancelled.');
      if (String(error.message || '').startsWith('ORDER_CANCEL_INVALID:')) throw fail(400, 'Only pending orders can be cancelled.');
      throw error;
    }
    if (!data?.id) throw fail(409, 'This order can no longer be cancelled.');
    res.json({ ok: true });
  }));

  app.post('/api/shopping/orders/:id/complete', requireAuth, wrap(async (req, res) => {
    const { data } = await db.from('orders').update({ status: 'completed', updated_at: new Date().toISOString() })
      .eq('id', req.params.id).eq('customer_id', req.user.id).eq('status', 'delivered').select('id').maybeSingle();
    if (!data) throw fail(400, 'Order is not delivered yet');
    res.json({ ok: true });
  }));

  app.post('/api/shopping/orders/:id/review', requireAuth, wrap(async (req, res) => {
    const b = validate(z.object({ rating: z.number().int().min(1).max(5), comment: z.string().max(500).optional() }), req.body);
    const { data: o } = await db.from('orders').select('id, business_id, status').eq('id', req.params.id).eq('customer_id', req.user.id).maybeSingle();
    if (!o || !['delivered', 'completed'].includes(o.status)) throw fail(400, 'You can review after delivery');
    const { data: shop } = await db.from('businesses').select('owner_id, marketplace').eq('id', o.business_id).maybeSingle();
    if (!shop || shop.marketplace !== 'shopping') throw fail(404, 'Shopping shop not found');
    if (shop.owner_id === req.user.id) throw fail(403, 'You cannot review your own shop');
    const { error } = await db.from('reviews').insert({ customer_id: req.user.id, business_id: o.business_id, order_id: o.id, ...b });
    if (error) throw fail(409, 'You already reviewed this order');
    res.status(201).json({ ok: true });
  }));

  // ---------- SELLER: ORDERS ----------
  app.get('/api/seller/orders', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    let q = db.from('orders').select('id, status, fulfilment, total_kobo, delivery_address, created_at, is_morning_rush, order_items(name, quantity, unit_price_kobo), profiles(full_name, phone)')
      .eq('business_id', shop.id).order('created_at', { ascending: false }).limit(100);
    if (req.query.status) q = q.eq('status', String(req.query.status));
    const { data } = await q;
    res.json({ orders: data });
  }));

  const NEXT = { pending: ['accepted', 'rejected'], accepted: ['preparing', 'cancelled'], preparing: ['ready', 'cancelled'], ready: ['on_the_way', 'delivered'], on_the_way: ['delivered'] };
  app.patch('/api/seller/orders/:id/status', requireAuth, wrap(async (req, res) => {
    const b = validate(z.object({ status: z.string(), code: z.string().optional(), reason: z.string().max(300).optional() }), req.body);
    const shop = await myShop(req);
    const { data: o } = await db.from('orders').select('id, status, fulfilment, delivery_code, customer_id').eq('id', req.params.id).eq('business_id', shop.id).maybeSingle();
    if (!o) throw fail(404, 'Order not found');
    if (!(NEXT[o.status] || []).includes(b.status)) throw fail(400, `Cannot move an order from ${o.status} to ${b.status}`);
    if (b.status === 'on_the_way' && o.fulfilment !== 'delivery') throw fail(400, 'Pickup orders cannot go out for delivery');
    if (['rejected', 'cancelled'].includes(b.status) && !b.reason) throw fail(400, 'A reason is required');
    if (b.status === 'delivered' && b.code !== o.delivery_code) throw fail(400, 'Wrong delivery code. Ask the customer for the code in their app.');
    if (['rejected', 'cancelled'].includes(b.status)) {
      const { data: cancelled, error } = await db.rpc('cancel_shopping_order_atomic', {
        p_order_id: o.id,
        p_customer_id: null,
        p_business_id: shop.id,
        p_expected_status: o.status,
        p_target_status: b.status,
        p_reason: b.reason,
      });
      if (error) {
        if (String(error.message || '').startsWith('ORDER_STATUS_CONFLICT:')) throw fail(409, 'Order status changed. Refresh and try again.');
        if (String(error.message || '').startsWith('ORDER_CANCEL_INVALID:')) throw fail(400, 'This order cannot be cancelled at this stage.');
        throw error;
      }
      if (!cancelled?.id) throw fail(409, 'Order status changed. Refresh and try again.');
    } else {
      const { data: updated, error } = await db.from('orders').update({ status: b.status, cancel_reason: null, updated_at: new Date().toISOString() }).eq('id', o.id).eq('status', o.status).select('id').maybeSingle();
      if (error) throw error;
      if (!updated) throw fail(409, 'Order status changed. Refresh and try again.');
    }
    await notify(o.customer_id, 'Order update', `Your order is now: ${b.status.replace(/_/g, ' ')}`, 'order');
    res.json({ ok: true });
  }));

  // ---------- SELLER: PRODUCTS ----------
  const productSchema = z.object({
    name: z.string().min(2).max(120), description: z.string().max(1000).optional(),
    category_id: z.number().int().optional(), price_kobo: z.number().int().min(0),
    discount_percent: z.number().int().min(0).max(100).optional(), stock: z.number().int().min(0),
    low_stock_alert: z.number().int().min(0).optional(), is_available: z.boolean().optional(),
    image_urls: z.array(z.string().url()).max(6).optional(),
  });
  const validImage = (u) => u.startsWith(`${SUPABASE_URL}/storage/v1/object/public/product-images/`);

  app.get('/api/seller/products', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    const { data } = await db.from('products').select('*, product_images(image_url, sort_order)').eq('business_id', shop.id).order('created_at', { ascending: false });
    res.json({ products: data, low_stock: (data || []).filter((p) => p.stock <= p.low_stock_alert).map((p) => p.id) });
  }));

  app.post('/api/seller/products', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    const { image_urls = [], ...p } = validate(productSchema, req.body);
    if (!image_urls.every(validImage)) throw fail(400, 'Images must be uploaded through JajiGo');
    const { data, error } = await db.from('products').insert({ ...p, business_id: shop.id }).select('id').single();
    if (error) throw error;
    if (image_urls.length) await db.from('product_images').insert(image_urls.map((image_url, i) => ({ product_id: data.id, image_url, sort_order: i })));
    res.status(201).json({ id: data.id });
  }));

  app.patch('/api/seller/products/:id', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    const { image_urls, ...p } = validate(productSchema.partial(), req.body);
    if (image_urls && !image_urls.every(validImage)) throw fail(400, 'Images must be uploaded through JajiGo');
    const { data } = await db.from('products').update(p).eq('id', req.params.id).eq('business_id', shop.id).select('id').maybeSingle();
    if (!data) throw fail(404, 'Product not found');
    if (image_urls) {
      await db.from('product_images').delete().eq('product_id', data.id);
      if (image_urls.length) await db.from('product_images').insert(image_urls.map((image_url, i) => ({ product_id: data.id, image_url, sort_order: i })));
    }
    res.json({ ok: true });
  }));

  app.delete('/api/seller/products/:id', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    const { error } = await db.from('products').delete().eq('id', req.params.id).eq('business_id', shop.id);
    if (error) { // product appears in past orders: hide it instead of breaking history
      await db.from('products').update({ is_available: false }).eq('id', req.params.id).eq('business_id', shop.id);
      return res.json({ ok: true, archived: true });
    }
    res.json({ ok: true });
  }));


  // ---------- PUBLIC: PROMOTION EVENT TRACKING ----------
  app.post('/api/shopping/promotion-events', wrap(async (req, res) => {
    const b = validate(z.object({
      product_id: z.string().uuid(),
      visitor_key: z.string().uuid(),
      event_type: z.enum(['impression', 'click', 'add_to_cart'])
    }), req.body);
    const { data: product } = await db.from('products')
      .select('id, business_id, discount_percent, is_available, is_approved, stock')
      .eq('id', b.product_id).maybeSingle();
    if (!product || !product.discount_percent || !product.is_available || !product.is_approved || product.stock < 1) {
      return res.json({ ok: true, tracked: false });
    }
    const { error } = await db.from('promotion_events').insert({
      business_id: product.business_id, product_id: product.id,
      visitor_key: b.visitor_key, event_type: b.event_type, event_day: new Date().toISOString().slice(0,10)
    });
    if (error && error.code !== '23505') throw error;
    res.json({ ok: true, tracked: true });
  }));

  // ---------- SELLER: PROMOTION PERFORMANCE ----------
  app.get('/api/seller/promotion-performance', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    const days = [7, 30, 90].includes(Number(req.query.days)) ? Number(req.query.days) : 30;
    const since = new Date(Date.now() - days * 86400000).toISOString();
    const { data: products, error: pe } = await db.from('products')
      .select('id, name, discount_percent').eq('business_id', shop.id).gt('discount_percent', 0);
    if (pe) throw pe;
    const ids = (products || []).map(p => p.id);
    const { data: events, error: ee } = ids.length
      ? await db.from('promotion_events').select('product_id, event_type, visitor_key, order_id')
        .eq('business_id', shop.id).gte('created_at', since).in('product_id', ids).limit(10000)
      : { data: [], error: null };
    if (ee) throw ee;
    const byProduct = {};
    for (const p of products || []) byProduct[p.id] = { product_id:p.id, name:p.name, discount_percent:p.discount_percent, views:0, clicks:0, add_to_cart:0, attributed_orders:0, attributed_revenue_kobo:0 };
    for (const e of events || []) {
      const x = byProduct[e.product_id]; if (!x) continue;
      if (e.event_type === 'impression') x.views++;
      if (e.event_type === 'click') x.clicks++;
      if (e.event_type === 'add_to_cart') x.add_to_cart++;
      if (e.event_type === 'purchase') x.attributed_orders++;
    }
    const purchaseIds = [...new Set((events || []).filter(e=>e.event_type==='purchase'&&e.order_id).map(e=>e.order_id))];
    if (purchaseIds.length) {
      const { data: lines, error: lineError } = await db.from('order_items')
        .select('product_id, order_id, unit_price_kobo, quantity, orders!inner(business_id, status, payment_status)')
        .in('order_id', purchaseIds).in('product_id', ids)
        .eq('orders.business_id', shop.id).eq('orders.payment_status','paid').in('orders.status',['delivered','completed']);
      if (lineError) throw lineError;
      for (const line of lines || []) if (byProduct[line.product_id]) byProduct[line.product_id].attributed_revenue_kobo += Number(line.unit_price_kobo||0)*Number(line.quantity||0);
    }
    const productRows=Object.values(byProduct).map(x=>({...x,conversion_rate:x.views?Math.round(x.attributed_orders/x.views*1000)/10:0}));
    const totals=productRows.reduce((a,x)=>({views:a.views+x.views,clicks:a.clicks+x.clicks,add_to_cart:a.add_to_cart+x.add_to_cart,attributed_revenue_kobo:a.attributed_revenue_kobo+x.attributed_revenue_kobo}),{views:0,clicks:0,add_to_cart:0,attributed_revenue_kobo:0});
    totals.attributed_orders=purchaseIds.length;
    res.json({ range_days:days, totals, products:productRows.sort((a,b)=>b.attributed_orders-a.attributed_orders||b.clicks-a.clicks) });
  }));

  // ---------- SELLER: PRODUCT PROMOTIONS ----------
  app.get('/api/seller/promotions', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    const { data, error } = await db.from('products')
      .select('id, name, price_kobo, discount_percent, stock, is_available, is_approved, product_images(image_url, sort_order)')
      .eq('business_id', shop.id).order('created_at', { ascending: false });
    if (error) throw error;
    res.json({ products: data || [] });
  }));

  app.patch('/api/seller/promotions/:id', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    const b = validate(z.object({ discount_percent: z.number().int().min(0).max(90) }), req.body);
    const { data: product } = await db.from('products')
      .select('id, stock, is_available, is_approved')
      .eq('id', req.params.id).eq('business_id', shop.id).maybeSingle();
    if (!product) throw fail(404, 'Product not found in your shop');
    if (b.discount_percent > 0 && (!product.is_available || !product.is_approved || product.stock < 1)) {
      throw fail(400, 'Only approved, available products with stock can be promoted');
    }
    const { error } = await db.from('products').update({ discount_percent: b.discount_percent })
      .eq('id', product.id).eq('business_id', shop.id);
    if (error) throw error;
    res.json({ ok: true, discount_percent: b.discount_percent });
  }));

  app.get('/api/seller/shop', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    res.json({ shop: { id: shop.id, name: shop.name, cover_url: shop.cover_url || null } });
  }));
  app.patch('/api/seller/shop/banner', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    const b = validate(z.object({ cover_url: z.string().url().nullable() }), req.body);
    const allowed = b.cover_url === null || b.cover_url.startsWith(`${SUPABASE_URL}/storage/v1/object/public/covers/${req.user.id}/`);
    if (!allowed) throw fail(400, 'Please upload the banner through JajiGo first.');
    const { error } = await db.from('businesses').update({ cover_url: b.cover_url }).eq('id', shop.id).eq('owner_id', req.user.id);
    if (error) throw error;
    res.json({ ok: true, cover_url: b.cover_url });
  }));
  app.get('/api/seller/summary', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    const { data } = await db.from('orders').select('status, payment_status, subtotal_kobo, created_at').eq('business_id', shop.id);
    const counts = {}; let sales = 0;
    for (const o of data || []) { counts[o.status] = (counts[o.status] || 0) + 1; if (o.payment_status === 'paid' && ['delivered', 'completed'].includes(o.status)) sales += Number(o.subtotal_kobo || 0); }
    const businessType = (shop.provider_business_types && shop.provider_business_types.name) || shop.custom_type || 'Shop';
    res.json({ shop: { id: shop.id, name: shop.name, business_type: businessType, business_type_id: shop.business_type_id || null, custom_type: shop.custom_type || null }, order_counts: counts, total_sales_kobo: sales });
  }));


  // ---------- SELLER: CUSTOMER RETENTION INSIGHTS ----------
  app.get('/api/seller/customers', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    const days = [30, 90, 180, 365].includes(Number(req.query.days)) ? Number(req.query.days) : 90;
    const since = new Date(Date.now() - days * 86400000).toISOString();
    const { data: orders, error } = await db.from('orders')
      .select('id, customer_id, status, payment_status, subtotal_kobo, created_at, profiles(full_name)')
      .eq('business_id', shop.id).gte('created_at', since)
      .order('created_at', { ascending: false }).limit(2000);
    if (error) throw error;
    const customers = new Map();
    for (const o of orders || []) {
      if (!o.customer_id) continue;
      let c = customers.get(o.customer_id);
      if (!c) {
        c = { id:o.customer_id, name:o.profiles?.full_name || 'Customer', orders:0, completed_orders:0, paid_spend_kobo:0, last_order_at:o.created_at };
        customers.set(o.customer_id, c);
      }
      c.orders++;
      if (['delivered','completed'].includes(o.status)) c.completed_orders++;
      if (o.payment_status === 'paid' && ['delivered','completed'].includes(o.status)) c.paid_spend_kobo += Number(o.subtotal_kobo || 0);
      if (o.created_at && (!c.last_order_at || o.created_at > c.last_order_at)) c.last_order_at = o.created_at;
    }
    const list = [...customers.values()].sort((a,b) => b.orders-a.orders || b.paid_spend_kobo-a.paid_spend_kobo);
    const repeat = list.filter(c => c.orders >= 2);
    res.json({
      range_days:days, total_customers:list.length, repeat_customers:repeat.length,
      repeat_rate:list.length ? Math.round(repeat.length/list.length*1000)/10 : 0,
      paid_customer_spend_kobo:list.reduce((n,c)=>n+c.paid_spend_kobo,0),
      repeat_customer_spend_kobo:repeat.reduce((n,c)=>n+c.paid_spend_kobo,0),
      customers:list.slice(0,30)
    });
  }));

  // ---------- SELLER: VERIFIED SALES ANALYTICS ----------
  app.get('/api/seller/analytics', requireAuth, wrap(async (req, res) => {
    const shop = await myShop(req);
    const range = [7, 30, 90].includes(Number(req.query.days)) ? Number(req.query.days) : 30;
    const since = new Date(Date.now() - range * 86400000).toISOString();
    const { data: orders, error } = await db.from('orders')
      .select('id, status, payment_status, subtotal_kobo, created_at, order_items(product_id, name, quantity, unit_price_kobo)')
      .eq('business_id', shop.id).gte('created_at', since).order('created_at', { ascending: true }).limit(1000);
    if (error) throw error;
    const rows = orders || [];
    const paid = rows.filter(o => o.payment_status === 'paid' && ['delivered', 'completed'].includes(o.status));
    const paidIds = paid.map(o => o.id);
    const { data: commissions, error: commissionError } = paidIds.length
      ? await db.from('commission_records').select('order_id, commission_kobo, mode, voided').eq('business_id', shop.id).in('order_id', paidIds).eq('voided', false)
      : { data: [], error: null };
    if (commissionError) throw commissionError;
    const commissionRows = commissions || [];
    const commissionByOrder = Object.fromEntries(commissionRows.map(x => [x.order_id, x]));
    const gross = paid.reduce((n,o) => n + Number(o.subtotal_kobo || 0), 0);
    const commission = commissionRows.reduce((n,x) => n + Number(x.commission_kobo || 0), 0);
    const daily = {};
    for (const o of paid) {
      const day = new Date(o.created_at).toISOString().slice(0,10);
      daily[day] = (daily[day] || 0) + Number(o.subtotal_kobo || 0);
    }
    const productMap = {};
    for (const o of paid) for (const item of o.order_items || []) {
      const key = item.product_id || item.name;
      if (!productMap[key]) productMap[key] = { product_id:item.product_id, name:item.name, units:0, revenue_kobo:0 };
      productMap[key].units += Number(item.quantity || 0);
      productMap[key].revenue_kobo += Number(item.unit_price_kobo || 0) * Number(item.quantity || 0);
    }
    const { data: products, error: productError } = await db.from('products')
      .select('id, name, stock, low_stock_alert, is_available, discount_percent')
      .eq('business_id', shop.id).order('stock', { ascending: true }).limit(100);
    if (productError) throw productError;
    const counts = {};
    for (const o of rows) counts[o.status] = (counts[o.status] || 0) + 1;
    res.json({
      range_days:range, total_orders:rows.length, paid_completed_orders:paid.length, order_counts:counts,
      gross_sales_kobo:gross, commission_recorded_kobo:commission,
      estimated_seller_net_kobo:Math.max(0,gross-commission),
      orders_missing_commission:paid.filter(o=>!commissionByOrder[o.id]).length,
      daily_sales:Object.entries(daily).sort((a,b)=>a[0].localeCompare(b[0])).map(([date,sales_kobo])=>({date,sales_kobo})),
      top_products:Object.values(productMap).sort((a,b)=>b.units-a.units).slice(0,5),
      low_stock:(products||[]).filter(p=>Number(p.stock)<=Number(p.low_stock_alert||0)).slice(0,10),
      active_promotions:(products||[]).filter(p=>Number(p.discount_percent||0)>0).length
    });
  }));

  // ---------- SIGNED IMAGE UPLOADS (user can only write inside their own folder) ----------
  app.post('/api/uploads/sign', requireAuth, wrap(async (req, res) => {
    const b = validate(z.object({ bucket: z.enum(['logos', 'covers', 'product-images', 'portfolio', 'documents']), filename: z.string().min(1).max(100) }), req.body);
    const ext = (b.filename.split('.').pop() || '').toLowerCase();
    if (!['jpg', 'jpeg', 'png', 'webp', 'pdf'].includes(ext) || (ext === 'pdf' && b.bucket !== 'documents')) throw fail(400, 'Unsupported file type');
    const path = `${req.user.id}/${crypto.randomUUID()}.${ext}`;
    const { data, error } = await db.storage.from(b.bucket).createSignedUploadUrl(path);
    if (error) throw error;
    res.json({ signed_url: data.signedUrl, token: data.token, path, public_url: `${SUPABASE_URL}/storage/v1/object/public/${b.bucket}/${path}` });
  }));
};
