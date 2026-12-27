'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const services = require('../services');

function makeDb(tables, calls = [], errors = {}) {
  return {
    from(table) {
      const filters = []; let max = Infinity;
      const q = {
        select() { return q; },
        eq(k,v) { filters.push(r => r[k] === v); calls.push([table,k,v]); return q; },
        order() { return q; },
        limit(n) { max=n; return q; },
        not(k,op,v) { filters.push(r => op === 'is' && v === null ? r[k] != null : true); return q; },
        maybeSingle() { return Promise.resolve({data:(tables[table]||[]).filter(r=>filters.every(f=>f(r)))[0]||null,error:errors[table]||null}); },
        then(resolve,reject) { return Promise.resolve({data:(tables[table]||[]).filter(r=>filters.every(f=>f(r))).slice(0,max),error:errors[table]||null}).then(resolve,reject); }
      };
      return q;
    }
  };
}
function setup(db) {
  const routes=new Map(), app={
    get(p,...h){routes.set('GET '+p,h.at(-1));},
    post(p,...h){routes.set('POST '+p,h.at(-1));},
    put(p,...h){routes.set('PUT '+p,h.at(-1));},
    patch(p,...h){routes.set('PATCH '+p,h.at(-1));},
    delete(p,...h){routes.set('DELETE '+p,h.at(-1));}
  };
  services({app,db,requireAuth:(_q,_s,n)=>n(),requireRole:()=> (_q,_s,n)=>n(),wrap:f=>f,validate:(s,d)=>s.parse(d),SUPABASE_URL:""});
  return routes;
}
function req(id=''){return {user:{id:'owner-1'},query:{},body:{},get:n=>n==='x-business-id'?id:''};}
function res(){return {statusCode:200,body:null,status(c){this.statusCode=c;return this;},json(b){this.body=b;return this;}};}
const businesses=[
 {id:'20000000-0000-4000-8000-000000000001',owner_id:'owner-1',marketplace:'services',verification:'approved',custom_type:'Electrical services',created_at:'2026-01-01'},
 {id:'20000000-0000-4000-8000-000000000002',owner_id:'owner-1',marketplace:'services',verification:'approved',created_at:'2026-01-02'},
 {id:'10000000-0000-4000-8000-000000000001',owner_id:'owner-1',marketplace:'shopping',verification:'approved',created_at:'2026-01-03'},
 {id:'30000000-0000-4000-8000-000000000002',owner_id:'owner-2',marketplace:'services',verification:'approved',created_at:'2026-01-04'}
];
test('provider dashboard requires explicit service business selection',async()=>{
 const route=setup(makeDb({businesses})).get('GET /api/provider/summary');
 await assert.rejects(route(req(),res()),e=>e.status===409 && /BUSINESS_SELECTION_REQUIRED/.test(e.message));
});
test('provider summary exposes the selected custom business category',async()=>{
 const route=setup(makeDb({businesses,service_bookings:[]})).get('GET /api/provider/summary'), out=res();
 await route(req('20000000-0000-4000-8000-000000000001'),out);
 assert.equal(out.body.provider.type,'Electrical services');
 assert.equal(out.body.provider.business_type_id,null);
});
test('provider earnings include only the selected service business',async()=>{
 const calls=[];
 const db=makeDb({
  businesses,
  commission_records:[
   {business_id:'20000000-0000-4000-8000-000000000001',gross_kobo:1000,commission_kobo:100,settled:false,voided:false,booking_id:'bk-a'},
   {business_id:'20000000-0000-4000-8000-000000000002',gross_kobo:9000,commission_kobo:900,settled:false,voided:false,booking_id:'bk-b'},
   {business_id:'10000000-0000-4000-8000-000000000001',gross_kobo:5000,commission_kobo:500,settled:false,voided:false,booking_id:null}
  ],
  service_bookings:[{business_id:'20000000-0000-4000-8000-000000000001',status:'completed'},{business_id:'20000000-0000-4000-8000-000000000002',status:'requested'}]
 },calls);
 const route=setup(db).get('GET /api/provider/earnings'), out=res();
 await route(req('20000000-0000-4000-8000-000000000001'),out);
 assert.equal(out.body.total_earned_kobo,1000);
 assert.equal(out.body.commission_owed_kobo,100);
 assert.equal(out.body.jobs_completed,1);
 assert.ok(calls.some(([t,k,v])=>t==='commission_records'&&k==='business_id'&&v==='20000000-0000-4000-8000-000000000001'));
 assert.ok(calls.some(([t,k,v])=>t==='service_bookings'&&k==='business_id'&&v==='20000000-0000-4000-8000-000000000001'));
});
test('provider dashboard rejects a shopping business ID',async()=>{
 const route=setup(makeDb({businesses})).get('GET /api/provider/summary');
 await assert.rejects(route(req('10000000-0000-4000-8000-000000000001'),res()),e=>e.status===403);
});

test('specialist service businesses receive dedicated provider dashboard profiles and workflows', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  for (const category of [
    'Cooling & refrigeration workshop',
    'Solar & inverter services',
    'Welding & metal fabrication',
    'Lock & key services',
    'Tyre & battery services',
    'Aluminium & glass workshop',
    'Building & masonry services',
    'CCTV & satellite installation',
    'Dispatch & courier service',
    'Driver & transport service',
    'Gardening & landscaping',
    'Home assistance services',
    'Painting & finishing',
    'POP ceiling & finishing',
    'Printing & design studio',
    'Tiling & floor installation',
    'Tutoring & lessons',
  ]) assert.ok(html.includes(category), category);
  for (const workflow of [
    'Your cooling and refrigeration workflow',
    'Your solar and inverter workflow',
    'Your metalwork workflow',
    'Your locksmith workflow',
    'Your tyre and battery workflow',
    'Your aluminium and glass workflow',
    'Your building and masonry workflow',
    'Your CCTV and satellite workflow',
    'Your dispatch and courier workflow',
    'Your driver and transport workflow',
    'Your gardening workflow',
    'Your home-assistance workflow',
    'Your painting workflow',
    'Your POP ceiling workflow',
    'Your printing and design workflow',
    'Your tiling workflow',
    'Your tutoring workflow',
  ]) assert.ok(html.includes(workflow), workflow);
});


test('registered specialist categories receive category-specific dashboard tab labels', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  for (const label of [
    'Cooling repair requests', 'AC & fridge services',
    'Site assessments', 'Solar packages',
    'Fabrication enquiries', 'Fabrication services',
    'Lock & key requests', 'Lock & key services',
    'Tyre & battery requests', 'Tyre & battery services',
    'Measurement requests', 'Windows & glass',
    'Site enquiries', 'Building services',
    'Installation requests', 'CCTV & satellite services',
    'Pickup requests', 'Delivery areas & rates',
    'Trip requests', 'Transport options',
    'Garden enquiries', 'Garden services',
    'Home-support requests', 'Support services',
    'Painting enquiries', 'Painting services',
    'Ceiling enquiries', 'Ceiling designs',
    'Print & design orders', 'Orders in production',
    'Tiling enquiries', 'Tiling services',
    'Lesson enquiries', 'Subjects & lessons',
  ]) assert.ok(html.includes(label), label);
});


test('catering providers receive a food-order workflow separate from event decoration', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  for (const text of [
    'Catering & food service',
    'Your catering workflow',
    'Publish menus, meal packages and serving options',
    'Track confirmed food orders, preparation and dispatch',
    'Catering enquiries',
    'Food orders in progress',
    'Menus & packages',
    'Kitchen schedule',
  ]) assert.ok(html.includes(text), text);
});


test('provider earnings fail closed when commission or booking reads fail', async () => {
 const dbError = new Error('database read failed');
 const commissionRoute = setup(makeDb({businesses}, [], {commission_records:dbError})).get('GET /api/provider/earnings');
 await assert.rejects(commissionRoute(req('20000000-0000-4000-8000-000000000001'),res()), error => error === dbError);
 const bookingRoute = setup(makeDb({businesses,commission_records:[]}, [], {service_bookings:dbError})).get('GET /api/provider/earnings');
 await assert.rejects(bookingRoute(req('20000000-0000-4000-8000-000000000001'),res()), error => error === dbError);
});

test('admin commissions owed fails closed instead of reporting a false zero on query error', async () => {
 const dbError = new Error('commission read failed');
 const route = setup(makeDb({}, [], {commission_records:dbError})).get('GET /api/admin/commissions-owed');
 await assert.rejects(route(req(),res()), error => error === dbError);
});
