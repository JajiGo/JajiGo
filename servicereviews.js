// JajiGo SERVICE reviews (kept completely separate from product reviews).
// Only the customer of a COMPLETED booking can review it, once. Providers can reply once (editable). Admins can hide/restore with a logged reason.
const { z } = require('zod');
const rateLimit = require('express-rate-limit');

module.exports = function serviceReviews({ app, db, requireAuth, requireRole, wrap, validate, SUPABASE_URL }) {
  const fail = (status, msg) => Object.assign(new Error(msg), { status });
  const uuid = (v) => { if (!z.string().uuid().safeParse(v).success) throw fail(400, 'Invalid id'); return v; };
  const limiter = rateLimit({ windowMs: 60 * 60 * 1000, max: 40, standardHeaders: true });
  const notify = (user_id, title, body, kind, link) => db.from('notifications').insert({ user_id, title, body, kind, link: link || null });
  const shortName = (n) => { const p = String(n || 'Customer').trim().split(/\s+/); return p.length > 1 ? `${p[0]} ${p[p.length - 1][0].toUpperCase()}.` : p[0]; };
  const EDIT_DAYS = 14, MAX_PHOTOS = 3, MAX_BYTES = 2 * 1024 * 1024, BUCKET = 'review-photos';
  const PREFIX = `${SUPABASE_URL}/storage/v1/object/public/${BUCKET}/`;
  const modlog = (admin_id, action, review_id, reason) => db.from('moderation_log').insert({ admin_id, action, review_id, reason });
  const star = z.number().int().min(1).max(5);

  // photos must be real images that this customer uploaded through JajiGo (signed upload at /api/reviews/upload-url)
  async function verifyPhotos(urls, uid, ownReviewId) {
    for (const u of urls) {
      if (!u.startsWith(PREFIX)) throw fail(400, 'Photos must be uploaded through JajiGo');
      const path = decodeURIComponent(u.slice(PREFIX.length));
      if (!path.startsWith(uid + '/') || path.includes('..')) throw fail(400, 'Invalid photo');
      const { data: used } = await db.from('service_review_photos').select('review_id').eq('image_url', u).maybeSingle();
      if (used && used.review_id !== ownReviewId) throw fail(400, 'That photo is already used');
      const { data, error } = await db.storage.from(BUCKET).download(path);
      if (error || !data) throw fail(400, 'Photo upload not found. Please upload it again.');
      const buf = Buffer.from(await data.arrayBuffer());
      const ok = (buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff) || buf.slice(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) || (buf.slice(0, 4).toString() === 'RIFF' && buf.slice(8, 12).toString() === 'WEBP');
      if (buf.length > MAX_BYTES || !ok) { await db.storage.from(BUCKET).remove([path]); throw fail(400, 'Only real JPEG, PNG or WebP photos under 2 MB are allowed'); }
    }
  }
  const pathOf = (u) => decodeURIComponent(u.slice(PREFIX.length));
  const body = { rating: star, professionalism: star.optional(), punctuality: star.optional(), value_for_money: star.optional(), communication: star.optional(),
    comment: z.string().trim().max(2000).optional(), image_urls: z.array(z.string().url()).max(MAX_PHOTOS).optional() };
  const SUBS = ['professionalism', 'punctuality', 'value_for_money', 'communication'];

  // ---------- PUBLIC: provider reviews ----------
  app.get('/api/services/providers/:id/reviews', wrap(async (req, res) => {
    const id = uuid(req.params.id);
    const { data: rows } = await db.from('service_reviews')
      .select('id, rating, professionalism, punctuality, value_for_money, communication, comment, created_at, updated_at, customer_id, profiles(full_name), service_review_photos(image_url), service_review_replies(body)')
      .eq('business_id', id).eq('status', 'visible').order('created_at', { ascending: false }).limit(100);
    const list = rows || [], count = list.length, dist = { 1: 0, 2: 0, 3: 0, 4: 0, 5: 0 };
    list.forEach((r) => dist[r.rating]++);
    const avg = (k) => { const v = list.map((r) => r[k]).filter((x) => x != null); return v.length ? Math.round((v.reduce((s, x) => s + x, 0) / v.length) * 10) / 10 : null; };
    const percent = {}; for (const k of [1, 2, 3, 4, 5]) percent[k] = count ? Math.round((dist[k] * 100) / count) : 0;
    const { count: jobs } = await db.from('service_bookings').select('id', { count: 'exact', head: true }).eq('business_id', id).eq('status', 'completed');
    res.json({ summary: { count, average: avg('rating') || 0, percent, jobs_completed: jobs || 0, professionalism: avg('professionalism'), punctuality: avg('punctuality'), value_for_money: avg('value_for_money'), communication: avg('communication') },
      reviews: list.slice(0, 50).map((r) => { const rep = Array.isArray(r.service_review_replies) ? r.service_review_replies[0] : r.service_review_replies;
        return { id: r.id, name: shortName(r.profiles && r.profiles.full_name), rating: r.rating, professionalism: r.professionalism, punctuality: r.punctuality, value_for_money: r.value_for_money, communication: r.communication,
          comment: r.comment, created_at: r.created_at, photos: r.service_review_photos || [], reply: rep ? { body: rep.body } : null }; }) });
  }));
  // small star summary for provider cards
  app.get('/api/services/ratings', wrap(async (req, res) => {
    const ids = String(req.query.ids || '').split(',').filter(Boolean).slice(0, 60);
    if (!ids.every((i) => z.string().uuid().safeParse(i).success)) throw fail(400, 'Invalid id');
    if (!ids.length) return res.json({ ratings: {} });
    const { data } = await db.from('service_reviews').select('business_id, rating').in('business_id', ids).eq('status', 'visible');
    const acc = {}; (data || []).forEach((x) => { const o = (acc[x.business_id] ||= { sum: 0, count: 0 }); o.sum += x.rating; o.count++; });
    const ratings = {}; for (const k in acc) ratings[k] = { average: Math.round((acc[k].sum / acc[k].count) * 10) / 10, count: acc[k].count };
    res.json({ ratings });
  }));

  // ---------- CUSTOMER ----------
  app.get('/api/services/bookings/:id/my-review', requireAuth, wrap(async (req, res) => {
    const { data: r } = await db.from('service_reviews').select('id, rating, professionalism, punctuality, value_for_money, communication, comment, status, created_at, service_review_photos(image_url), service_review_replies(body)')
      .eq('booking_id', uuid(req.params.id)).eq('customer_id', req.user.id).maybeSingle();
    if (!r) return res.json({ review: null });
    const rep = Array.isArray(r.service_review_replies) ? r.service_review_replies[0] : r.service_review_replies;
    res.json({ review: { ...r, photos: r.service_review_photos || [], reply: rep ? rep.body : null, can_edit: r.status === 'visible' && Date.now() - new Date(r.created_at) < EDIT_DAYS * 86400000 } });
  }));

  app.post('/api/services/bookings/:id/review', requireAuth, limiter, wrap(async (req, res) => {
    const b = validate(z.object(body), req.body);
    const { data: bk } = await db.from('service_bookings').select('id, status, customer_id, business_id, service_listings(title), businesses(owner_id)').eq('id', uuid(req.params.id)).eq('customer_id', req.user.id).maybeSingle();
    if (!bk) throw fail(404, 'Booking not found');
    if (bk.status !== 'completed') throw fail(400, 'You can review a job after it is completed.');
    if (bk.businesses.owner_id === req.user.id) throw fail(403, 'You cannot review your own business');
    const urls = [...new Set(b.image_urls || [])];
    await verifyPhotos(urls, req.user.id, null);
    const { image_urls, ...fields } = b;
    const { data: r, error } = await db.from('service_reviews').insert({ ...fields, comment: b.comment || null, booking_id: bk.id, business_id: bk.business_id, customer_id: req.user.id }).select('id').single();
    if (error) throw fail(error.code === '23505' ? 409 : 400, error.code === '23505' ? 'You already reviewed this job.' : 'Could not save the review.');
    if (urls.length) await db.from('service_review_photos').insert(urls.map((image_url) => ({ review_id: r.id, image_url })));
    await notify(bk.businesses.owner_id, 'New customer review', `${shortName(req.user.full_name)} left ${b.rating} stars for ${bk.service_listings.title}.`, 'review', '#/provider');
    res.status(201).json({ id: r.id });
  }));

  app.patch('/api/services/reviews/:id', requireAuth, limiter, wrap(async (req, res) => {
    const b = validate(z.object(body).partial(), req.body);
    const { data: r } = await db.from('service_reviews').select('id, status, created_at').eq('id', uuid(req.params.id)).eq('customer_id', req.user.id).maybeSingle();
    if (!r) throw fail(404, 'Review not found');
    if (r.status !== 'visible') throw fail(403, 'This review was moderated and cannot be edited.');
    if (Date.now() - new Date(r.created_at) > EDIT_DAYS * 86400000) throw fail(400, `Reviews can be edited for ${EDIT_DAYS} days.`);
    const { image_urls, ...fields } = b;
    if (image_urls) {
      const urls = [...new Set(image_urls)];
      await verifyPhotos(urls, req.user.id, r.id);
      const { data: old } = await db.from('service_review_photos').select('image_url').eq('review_id', r.id);
      const gone = (old || []).map((x) => x.image_url).filter((u) => !urls.includes(u));
      await db.from('service_review_photos').delete().eq('review_id', r.id);
      if (urls.length) await db.from('service_review_photos').insert(urls.map((image_url) => ({ review_id: r.id, image_url })));
      if (gone.length) await db.storage.from(BUCKET).remove(gone.map(pathOf));
    }
    await db.from('service_reviews').update({ ...fields, updated_at: new Date().toISOString() }).eq('id', r.id);
    res.json({ ok: true });
  }));

  app.post('/api/services/reviews/:id/report', requireAuth, limiter, wrap(async (req, res) => {
    const b = validate(z.object({ reason: z.string().trim().min(5).max(500) }), req.body);
    const { data: r } = await db.from('service_reviews').select('id, customer_id').eq('id', uuid(req.params.id)).maybeSingle();
    if (!r) throw fail(404, 'Review not found');
    if (r.customer_id === req.user.id) throw fail(400, 'You cannot report your own review');
    const { error } = await db.from('service_review_reports').insert({ review_id: r.id, reporter_id: req.user.id, reason: b.reason });
    if (error) throw fail(409, 'You already reported this review');
    res.status(201).json({ ok: true });
  }));

  // ---------- PROVIDER ----------
  async function myProvider(req) {
    const requestedId = String(req.get('x-business-id') || req.query.business_id || req.body?.business_id || '').trim();
    let q = db.from('businesses').select('id').eq('owner_id', req.user.id).eq('marketplace', 'services');
    if (requestedId) q = q.eq('id', requestedId);
    const { data, error } = await q.order('created_at', { ascending: true }).limit(2);
    if (error) throw error;
    const rows = data || [];
    if (!rows.length) throw fail(403, 'No service business found for this account');
    if (!requestedId && rows.length > 1) throw fail(409, 'BUSINESS_SELECTION_REQUIRED: Select the business you want to manage.');
    const business = rows[0];
    return business.id;
  }
  app.get('/api/provider/reviews', requireAuth, wrap(async (req, res) => {
    const bid = await myProvider(req);
    const { data } = await db.from('service_reviews').select('id, rating, professionalism, punctuality, value_for_money, communication, comment, created_at, profiles(full_name), service_review_photos(image_url), service_review_replies(body)')
      .eq('business_id', bid).eq('status', 'visible').order('created_at', { ascending: false }).limit(100);
    res.json({ reviews: (data || []).map((r) => { const rep = Array.isArray(r.service_review_replies) ? r.service_review_replies[0] : r.service_review_replies;
      const { profiles, service_review_photos, service_review_replies, ...rest } = r; return { ...rest, name: shortName(profiles && profiles.full_name), photos: service_review_photos || [], reply: rep ? rep.body : null }; }) });
  }));
  app.put('/api/provider/reviews/:id/reply', requireAuth, limiter, wrap(async (req, res) => {
    const b = validate(z.object({ body: z.string().trim().min(2).max(1000) }), req.body);
    const bid = await myProvider(req);
    const { data: r } = await db.from('service_reviews').select('id, customer_id').eq('id', uuid(req.params.id)).eq('business_id', bid).eq('status', 'visible').maybeSingle();
    if (!r) throw fail(404, 'Review not found for your business');
    const { data: old } = await db.from('service_review_replies').select('review_id').eq('review_id', r.id).maybeSingle();
    await db.from('service_review_replies').upsert({ review_id: r.id, business_id: bid, body: b.body, updated_at: new Date().toISOString() }, { onConflict: 'review_id' });
    if (!old) await notify(r.customer_id, 'The provider replied to your review', b.body.slice(0, 120), 'review_reply', '#/bookings');
    res.json({ ok: true });
  }));

  // ---------- ADMIN ----------
  const admin = [requireAuth, requireRole('admin')];
  app.get('/api/admin/service-reviews', ...admin, wrap(async (req, res) => {
    const { data: reports } = await db.from('service_review_reports').select('id, reason, created_at, service_reviews(id, rating, comment, status, businesses(name))').eq('status', 'open').order('created_at').limit(100);
    const { data: reviews } = await db.from('service_reviews').select('id, rating, comment, status, created_at, profiles(full_name), businesses(name)').order('created_at', { ascending: false }).limit(100);
    res.json({ reports: reports || [], reviews: reviews || [] });
  }));
  app.patch('/api/admin/service-reviews/:id', ...admin, wrap(async (req, res) => {
    const b = validate(z.object({ action: z.enum(['hide', 'restore']), reason: z.string().trim().min(3).max(500) }), req.body);
    const { data: r } = await db.from('service_reviews').update({ status: b.action === 'hide' ? 'hidden' : 'visible' }).eq('id', uuid(req.params.id)).select('id, customer_id').maybeSingle();
    if (!r) throw fail(404, 'Review not found');
    await modlog(req.user.id, 'service_' + b.action, r.id, b.reason);
    if (b.action === 'hide') {
      await db.from('service_review_reports').update({ status: 'actioned' }).eq('review_id', r.id).eq('status', 'open');
      await notify(r.customer_id, 'Your review was hidden', b.reason, 'moderation', '#/bookings');
    }
    res.json({ ok: true });
  }));
  app.patch('/api/admin/service-reports/:id', ...admin, wrap(async (req, res) => {
    const { data } = await db.from('service_review_reports').update({ status: 'dismissed' }).eq('id', uuid(req.params.id)).eq('status', 'open').select('id, review_id').maybeSingle();
    if (!data) throw fail(404, 'Report not found');
    await modlog(req.user.id, 'service_dismiss_report', data.review_id, 'Report dismissed');
    res.json({ ok: true });
  }));
};
