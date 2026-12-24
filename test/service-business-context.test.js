'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const services = require('../services');

function makeDb(tables, calls = []) {
  return {
    from(table) {
      const filters = []; let max = Infinity;
      const q = {
        select() { return q; },
        eq(k,v) { filters.push(r => r[k] === v); calls.push([table,k,v]); return q; },
        order() { return q; },
        limit(n) { max=n; return q; },
        not(k,op,v) { filters.push(r => op === 'is' && v === null ? r[k] != null : true); return q; },
        maybeSingle() { return Promise.resolve({data:(tables[table]||[]).filter(r=>filters.every(f=>f(r)))[0]||null,error:null}); },
        then(resolve,reject) { return Promise.resolve({data:(tables[table]||[]).filter(r=>filters.every(f=>f(r))).slice(0,max),error:null}).then(resolve,reject); }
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
 {id:'service-a',owner_id:'owner-1',marketplace:'services',verification:'approved',created_at:'2026-01-01'},
 {id:'service-b',owner_id:'owner-1',marketplace:'services',verification:'approved',created_at:'2026-01-02'},
 {id:'shop-a',owner_id:'owner-1',marketplace:'shopping',verification:'approved',created_at:'2026-01-03'},
 {id:'other-service',owner_id:'owner-2',marketplace:'services',verification:'approved',created_at:'2026-01-04'}
];
test('provider dashboard requires explicit service business selection',async()=>{
 const route=setup(makeDb({businesses})).get('GET /api/provider/summary');
 await assert.rejects(route(req(),res()),e=>e.status===409 && /BUSINESS_SELECTION_REQUIRED/.test(e.message));
});
test('provider earnings include only the selected service business',async()=>{
 const calls=[];
 const db=makeDb({
  businesses,
  commission_records:[
   {business_id:'service-a',gross_kobo:1000,commission_kobo:100,settled:false,voided:false,booking_id:'bk-a'},
   {business_id:'service-b',gross_kobo:9000,commission_kobo:900,settled:false,voided:false,booking_id:'bk-b'},
   {business_id:'shop-a',gross_kobo:5000,commission_kobo:500,settled:false,voided:false,booking_id:null}
  ],
  service_bookings:[{business_id:'service-a',status:'completed'},{business_id:'service-b',status:'requested'}]
 },calls);
 const route=setup(db).get('GET /api/provider/earnings'), out=res();
 await route(req('service-a'),out);
 assert.equal(out.body.total_earned_kobo,1000);
 assert.equal(out.body.commission_owed_kobo,100);
 assert.equal(out.body.jobs_completed,1);
 assert.ok(calls.some(([t,k,v])=>t==='commission_records'&&k==='business_id'&&v==='service-a'));
 assert.ok(calls.some(([t,k,v])=>t==='service_bookings'&&k==='business_id'&&v==='service-a'));
});
test('provider dashboard rejects a shopping business ID',async()=>{
 const route=setup(makeDb({businesses})).get('GET /api/provider/summary');
 await assert.rejects(route(req('shop-a'),res()),e=>e.status===403);
});

test('provider time proposals are scoped to the selected business and fail on a concurrent status change', () => {
  const source = fs.readFileSync(path.join(__dirname, '..', 'services.js'), 'utf8');
  assert.ok(source.includes(".eq('id', x.id).eq('business_id', biz.id).eq('status', 'requested')"));
  assert.ok(source.includes("if (proposeError) throw proposeError;"));
  assert.ok(source.includes("if (!proposed) throw fail(409,"));
});

test('service booking transitions retain customer or selected-business ownership in the final update', () => {
  const source = fs.readFileSync(path.join(__dirname, '..', 'services.js'), 'utf8');
  assert.match(source, /const move = async \\(id, from, patch, scope\\) => \\{[\\s\\S]*?scope\\?\\.customer_id[\\s\\S]*?scope\\?\\.business_id[\\s\\S]*?await q\\.select\\('id'\\)\\.maybeSingle\\(\\)/);
  assert.ok(source.includes("{ business_id: biz.id }"));
  assert.ok(source.includes("{ customer_id: req.user.id }"));
  assert.match(source, /\.eq\\('id', x\\.id\\)\.eq\\('customer_id', req\.user\.id\\)\.eq\\('business_id', x\.business_id\\)\.eq\\('status', 'requested'\\)/);
  assert.match(source, /if \\(error\\) throw error;\\s*if \\(!updated\\) throw fail\\(409,/);
});
