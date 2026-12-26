// JajiGo complaints and dispute center.
// A complaint is about the customer's own order or booking. Evidence photos are private. The admin resolves it with a written note.
// NO money moves automatically: refunds follow JajiGo's existing payment and admin procedures.
const crypto = require('crypto');
const { z } = require('zod');
const rateLimit = require('express-rate-limit');

module.exports = function complaints({ app, db, requireAuth, requireRole, wrap, validate }) {
  const fail = (status, msg) => Object.assign(new Error(msg), { status });
  const uuid = (v) => { if (!z.string().uuid().safeParse(v).success) throw fail(400, 'Invalid id'); return v; };
  const limiter = rateLimit({ windowMs: 60 * 60 * 1000, max: 40, standardHeaders: true });
  const notify = (user_id, title, body, kind, link) => db.from('notifications').insert({ user_id, title, body, kind, link: link || null });
  const shortName = (n) => { const p = String(n || 'Customer').trim().split(/\s+/); return p.length > 1 ? `${p[0]} ${p[p.length - 1][0].toUpperCase()}.` : p[0]; };
  const BUCKET = 'complaints', MAX_BYTES = 3 * 1024 * 1024;
  const OPEN = ['submitted', 'under_review', 'waiting_info'];
  const CATS = ['missing_items', 'wrong_product', 'damaged_product', 'poor_service', 'provider_misconduct', 'delivery_problem', 'payment_problem', 'other'];
  const event = (complaint_id, actor_id, ev, note) => db.from('complaint_events').insert({ complaint_id, actor_id, event: ev, note: note || null });
  const isImage = (buf) => (buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff) || buf.slice(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) || (buf.slice(0, 4).toString() === 'RIFF' && buf.slice(8, 12).toString() === 'WEBP');

  async function checkPhotos(paths, uid) {
    for (const p of paths) {
      if (!p.startsWith(uid + '/') || p.includes('..')) throw fail(400, 'Invalid photo');
      const { data, error } = await db.storage.from(BUCKET).download(p);
      if (error || !data) throw fail(400, 'A photo was not uploaded. Please try again.');
      const buf = Buffer.from(await data.arrayBuffer());
      if (buf.length > MAX_BYTES || !isImage(buf)) { await db.storage.from(BUCKET).remove([p]); throw fail(400, 'Photos must be real JPEG, PNG or WebP images under 3 MB.'); }
    }
  }
  async function admins() { const { data } = await db.from('profiles').select('id').eq('role', 'admin').eq('is_active', true); return (data || []).map((x) => x.id); }

  app.post('/api/complaints/upload-url', requireAuth, limiter, wrap(async (req, res) => {
    const b = validate(z.object({ ext: z.enum(['jpg', 'png', 'webp']) }), req.body);
    const path = `${req.user.id}/${crypto.randomUUID()}.${b.ext}`;
    const { data, error } = await db.storage.from(BUCKET).createSignedUploadUrl(path);
    if (error) throw error;
    res.json({ signed_url: data.signedUrl, path });
  }));

  // ---------- file a complaint ----------
  app.post('/api/complaints', requireAuth, limiter, wrap(async (req, res) => {
    const b = validate(z.object({ category: z.enum(CATS), description: z.string().trim().min(10).max(2000), order_id: z.string().uuid().optional(), booking_id: z.string().uuid().optional(), photo_paths: z.array(z.string().max(200)).max(4).optional() }), req.body);
    if (b.order_id && b.booking_id) throw fail(400, 'Choose either an order or a booking.');
    const { count } = await db.from('complaints').select('id', { count: 'exact', head: true }).eq('customer_id', req.user.id).in('status', OPEN);
    if ((count || 0) >= 5) throw fail(400, 'You have 5 open complaints. Please wait for them to be resolved.');
    const paths = [...new Set(b.photo_paths || [])];
    await checkPhotos(paths, req.user.id);
    const { data: c, error } = await db.from('complaints').insert({ customer_id: req.user.id, category: b.category, description: b.description, order_id: b.order_id || null, booking_id: b.booking_id || null }).select('id, ref, business_id').single();
    if (error) {
      const m = String(error.message || '');
      if (error.code === '23505') throw fail(409, 'You already have an open complaint about this. Please add to that one instead.');
      if (m.includes('not_your')) throw fail(403, 'You can only report a problem with your own orders and bookings.');
      throw fail(400, 'Could not submit the complaint.');
    }
    if (paths.length) await db.from('complaint_photos').insert(paths.map((storage_path) => ({ complaint_id: c.id, uploaded_by: req.user.id, storage_path })));
    await event(c.id, req.user.id, 'submitted', null);
    if (c.business_id) { const { data: biz } = await db.from('businesses').select('owner_id').eq('id', c.business_id).single(); if (biz && biz.owner_id !== req.user.id) await notify(biz.owner_id, 'A customer reported a problem', `Complaint ${c.ref}. Please open it and reply.`, 'complaint', `#/complaint/${c.id}`); }
    for (const a of await admins()) await notify(a, 'New complaint ' + c.ref, 'A customer needs help.', 'complaint', `#/admincase/${c.id}`);
    res.status(201).json({ id: c.id, ref: c.ref });
  }));

  // ---------- lists ----------
  app.get('/api/complaints', requireAuth, wrap(async (req, res) => {
    if (req.query.scope === 'business') {
      const requestedId = String(req.get('x-business-id') || req.query.business_id || '').trim();
      let bizQuery = db.from('businesses').select('id').eq('owner_id', req.user.id);
      if (requestedId) bizQuery = bizQuery.eq('id', requestedId);
      const { data: businesses, error: bizError } = await bizQuery.order('created_at', { ascending: true }).limit(2);
      if (bizError) throw bizError;
      if (!businesses || !businesses.length) return res.json({ complaints: [] });
      if (!requestedId && businesses.length > 1) throw fail(409, 'BUSINESS_SELECTION_REQUIRED: Select the business whose complaints you want to view.');
      const biz = businesses[0];
      const { data } = await db.from('complaints').select('id, ref, category, status, created_at, profiles(full_name)').eq('business_id', biz.id).order('created_at', { ascending: false }).limit(50);
      return res.json({ complaints: (data || []).map((x) => ({ id: x.id, ref: x.ref, category: x.category, status: x.status, created_at: x.created_at, who: shortName(x.profiles && x.profiles.full_name) })) });
    }
    const { data } = await db.from('complaints').select('id, ref, category, status, created_at, businesses(name)').eq('customer_id', req.user.id).order('created_at', { ascending: false }).limit(50);
    res.json({ complaints: (data || []).map((x) => ({ id: x.id, ref: x.ref, category: x.category, status: x.status, created_at: x.created_at, who: x.businesses ? x.businesses.name : 'JajiGo' })) });
  }));

  // who is looking at this complaint?
  async function access(id, user, req) {
    const { data: c, error } = await db.from('complaints').select('*, businesses(id, name, public_id, owner_id), profiles(full_name, public_id, phone)').eq('id', id).maybeSingle();
    if (error) throw error;
    if (!c) throw fail(404, 'Complaint not found');
    const role = user.role === 'admin' ? 'admin' : c.customer_id === user.id ? 'customer' : c.businesses && c.businesses.owner_id === user.id ? 'business' : null;
    if (!role) throw fail(404, 'Complaint not found');

    // Business owners must operate inside the exact selected business context.
    // A shared owner account is not permission to cross-read another shop's cases.
    if (role === 'business') {
      const requestedId = String(req.get('x-business-id') || req.query.business_id || req.body?.business_id || '').trim();
      if (requestedId) {
        if (requestedId !== c.businesses.id) throw fail(404, 'Complaint not found');
      } else {
        const { data: owned, error: ownedError } = await db.from('businesses')
          .select('id').eq('owner_id', user.id).order('created_at', { ascending: true }).limit(2);
        if (ownedError) throw ownedError;
        if ((owned || []).length > 1) throw fail(409, 'BUSINESS_SELECTION_REQUIRED: Select the business this complaint belongs to.');
        if (!owned || owned.length !== 1 || owned[0].id !== c.businesses.id) throw fail(404, 'Complaint not found');
      }
    }
    return { c, role };
  }

  app.get('/api/complaints/:id', requireAuth, wrap(async (req, res) => {
    const { c, role } = await access(uuid(req.params.id), req.user, req);
    const [msgs, photos, evs] = await Promise.all([
      db.from('complaint_messages').select('id, sender_role, body, created_at').eq('complaint_id', c.id).order('created_at'),
      db.from('complaint_photos').select('id, storage_path, created_at').eq('complaint_id', c.id).order('created_at'),
      db.from('complaint_events').select('event, note, created_at').eq('complaint_id', c.id).order('id')]);
    const urls = [];
    for (const p of photos.data || []) { const { data } = await db.storage.from(BUCKET).createSignedUrl(p.storage_path, 180); urls.push({ id: p.id, url: data ? data.signedUrl : null }); }
    let related = null;
    if (c.order_id) { const { data: o } = await db.from('orders').select('id, status, total_kobo, created_at').eq('id', c.order_id).maybeSingle(); related = o ? { type: 'order', id: o.id, status: o.status, total_kobo: o.total_kobo } : null; }
    if (c.booking_id) { const { data: b } = await db.from('service_bookings').select('id, status, service_listings(title)').eq('id', c.booking_id).maybeSingle(); related = b ? { type: 'booking', id: b.id, status: b.status, title: b.service_listings && b.service_listings.title } : null; }
    res.json({ role, can_reply: OPEN.includes(c.status),
      complaint: { id: c.id, ref: c.ref, category: c.category, description: c.description, status: c.status, resolution: c.resolution, created_at: c.created_at, resolved_at: c.resolved_at },
      related, business: c.businesses ? { name: c.businesses.name, public_id: c.businesses.public_id } : null,
      customer: role === 'admin' ? { name: c.profiles.full_name, public_id: c.profiles.public_id, phone: c.profiles.phone } : { name: role === 'customer' ? 'You' : shortName(c.profiles && c.profiles.full_name) },
      messages: msgs.data || [], photos: urls, events: evs.data || [] });
  }));

  // ---------- talk about it ----------
  app.post('/api/complaints/:id/messages', requireAuth, limiter, wrap(async (req, res) => {
    const b = validate(z.object({ body: z.string().trim().min(1).max(2000) }), req.body);
    const { c, role } = await access(uuid(req.params.id), req.user, req);
    if (!OPEN.includes(c.status)) throw fail(400, 'This complaint is closed.');
    await db.from('complaint_messages').insert({ complaint_id: c.id, sender_id: req.user.id, sender_role: role, body: b.body });
    if (role === 'customer' && c.status === 'waiting_info') { await db.from('complaints').update({ status: 'under_review', updated_at: new Date().toISOString() }).eq('id', c.id); await event(c.id, req.user.id, 'under_review', 'Customer replied'); }
    const link = (to) => (to === 'admin' ? `#/admincase/${c.id}` : `#/complaint/${c.id}`);
    if (role !== 'customer') await notify(c.customer_id, `New message on ${c.ref}`, b.body.slice(0, 100), 'complaint', link('customer'));
    if (role !== 'business' && c.businesses && c.businesses.owner_id !== req.user.id) await notify(c.businesses.owner_id, `New message on ${c.ref}`, b.body.slice(0, 100), 'complaint', link('business'));
    if (role !== 'admin') for (const a of await admins()) await notify(a, `New message on ${c.ref}`, b.body.slice(0, 100), 'complaint', link('admin'));
    res.status(201).json({ ok: true });
  }));

  app.post('/api/complaints/:id/photos', requireAuth, limiter, wrap(async (req, res) => {
    const b = validate(z.object({ path: z.string().max(200) }), req.body);
    const { c, role } = await access(uuid(req.params.id), req.user, req);
    if (role !== 'customer') throw fail(403, 'Only the customer can add evidence photos.');
    if (!OPEN.includes(c.status)) throw fail(400, 'This complaint is closed.');
    const { count } = await db.from('complaint_photos').select('id', { count: 'exact', head: true }).eq('complaint_id', c.id);
    if ((count || 0) >= 6) throw fail(400, 'You can add up to 6 photos.');
    await checkPhotos([b.path], req.user.id);
    await db.from('complaint_photos').insert({ complaint_id: c.id, uploaded_by: req.user.id, storage_path: b.path });
    res.status(201).json({ ok: true });
  }));

  // ---------- ADMIN ----------
  const admin = [requireAuth, requireRole('admin')];
  app.get('/api/admin/complaints', ...admin, wrap(async (req, res) => {
    let q = db.from('complaints').select('id, ref, category, status, created_at, businesses(name), profiles(full_name, public_id)').order('created_at', { ascending: false }).limit(100);
    if (['submitted', 'under_review', 'waiting_info', 'resolved', 'rejected'].includes(req.query.status)) q = q.eq('status', req.query.status);
    const { data } = await q;
    res.json({ complaints: (data || []).map((x) => ({ id: x.id, ref: x.ref, category: x.category, status: x.status, created_at: x.created_at, business: x.businesses && x.businesses.name, customer: x.profiles && x.profiles.full_name, customer_id: x.profiles && x.profiles.public_id })) });
  }));
  app.patch('/api/admin/complaints/:id', ...admin, limiter, wrap(async (req, res) => {
    const b = validate(z.object({ status: z.enum(['under_review', 'waiting_info', 'resolved', 'rejected']), note: z.string().trim().max(1000).optional() }), req.body);
    if (['waiting_info', 'resolved', 'rejected'].includes(b.status) && !b.note) throw fail(400, b.status === 'waiting_info' ? 'Write what you need from the customer.' : b.status === 'resolved' ? 'Write how it was resolved.' : 'Write the reason for rejecting.');
    const { c } = await access(uuid(req.params.id), req.user, req);
    if (['resolved', 'rejected'].includes(c.status)) throw fail(400, 'This complaint is already closed.');
    const patch = { status: b.status, updated_at: new Date().toISOString() };
    if (['resolved', 'rejected'].includes(b.status)) { patch.resolution = b.note; patch.resolved_at = new Date().toISOString(); }
    await db.from('complaints').update(patch).eq('id', c.id);
    if (b.note && ['under_review', 'waiting_info'].includes(b.status)) await db.from('complaint_messages').insert({ complaint_id: c.id, sender_id: req.user.id, sender_role: 'admin', body: b.note });
    await event(c.id, req.user.id, b.status, b.note);
    const titles = { under_review: 'We are looking into it', waiting_info: 'We need more information', resolved: 'Your complaint was resolved', rejected: 'Your complaint was closed' };
    await notify(c.customer_id, `${c.ref}: ${titles[b.status]}`, (b.note || '').slice(0, 120), 'complaint', `#/complaint/${c.id}`);
    if (['resolved', 'rejected'].includes(b.status) && c.businesses && c.businesses.owner_id !== c.customer_id) await notify(c.businesses.owner_id, `${c.ref} was ${b.status}`, (b.note || '').slice(0, 120), 'complaint', `#/complaint/${c.id}`);
    res.json({ ok: true });
  }));

  // find any customer, shop or provider by their JajiGo ID
  app.get('/api/admin/lookup', ...admin, limiter, wrap(async (req, res) => {
    const code = String(req.query.code || '').trim().toUpperCase();
    if (!/^J[CPS][0-9]{6}$/.test(code)) throw fail(400, 'A JajiGo ID looks like JC123456, JP123456 or JS123456.');
    let out = null;
    if (code.startsWith('JC')) {
      const { data: p } = await db.from('profiles').select('id, full_name, phone, role, is_active, public_id, created_at').eq('public_id', code).maybeSingle();
      if (p) {
        const { data: u } = await db.auth.admin.getUserById(p.id);
        const { data: businesses, error: businessError } = await db.from('businesses')
          .select('id, name, marketplace, verification, public_id')
          .eq('owner_id', p.id).order('created_at', { ascending: true });
        if (businessError) throw businessError;
        out = { kind: 'customer', name: p.full_name, public_id: p.public_id, phone: p.phone,
          email: u && u.user ? u.user.email : null, role: p.role, active: p.is_active,
          joined: p.created_at, businesses: businesses || [] };
      }
    } else {
      const { data: b } = await db.from('businesses').select('id, name, marketplace, verification, public_id, phone, address, owner_id').eq('public_id', code).maybeSingle();
      if (b) { const { data: p } = await db.from('profiles').select('full_name, phone, public_id').eq('id', b.owner_id).single(); const { data: u } = await db.auth.admin.getUserById(b.owner_id);
        out = { kind: b.marketplace === 'services' ? 'provider' : 'shop', name: b.name, public_id: b.public_id, phone: b.phone || p.phone, email: u && u.user ? u.user.email : null, verification: b.verification, address: b.address, owner: p.full_name, owner_id: p.public_id }; }
    }
    if (!out) throw fail(404, 'No one has that JajiGo ID.');
    await db.from('financial_audit_log').insert({ actor_id: req.user.id, action: 'admin_lookup', entity: 'jajigo_id', entity_id: code, details: {} });
    res.json({ result: out });
  }));
};
