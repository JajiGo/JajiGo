'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const services = require('../services');

function makeDb(tables, calls = [], rpcResult = { data: [], error: null }) {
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
    },
    async rpc(name, args) { calls.push(['rpc', name, args]); return rpcResult; }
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
 const db=makeDb({businesses},calls,{
  data:[{jobs_completed:1,jobs_open:0,total_earned_kobo:1000,commission_owed_kobo:100,commission_cleared_kobo:0}],
  error:null
 });
 const route=setup(db).get('GET /api/provider/earnings'), out=res();
 await route(req('service-a'),out);
 assert.equal(out.body.total_earned_kobo,1000);
 assert.equal(out.body.commission_owed_kobo,100);
 assert.equal(out.body.jobs_completed,1);
 assert.equal(out.body.commission_cleared_kobo,0);
 assert.ok(calls.some(call=>call[0]==='rpc'&&call[1]==='get_service_business_earnings_summary'&&call[2].p_owner==='owner-1'&&call[2].p_business==='service-a'));
 assert.ok(!calls.some(call=>call[0]==='commission_records'||call[0]==='service_bookings'));
});

test('provider earnings fail closed when the database aggregate fails',async()=>{
 const db=makeDb({businesses},[],{data:null,error:{message:'service earnings unavailable'}});
 const route=setup(db).get('GET /api/provider/earnings');
 await assert.rejects(route(req('service-a'),res()),e=>e.message==='service earnings unavailable');
});
test('admin commission owed report uses complete database aggregate and admin scope',async()=>{
 const calls=[];
 const rows=[{business_id:'shop-a',name:'Shop A',marketplace:'shopping',phone:'08000000000',owed_kobo:4500,jobs:7}];
 const db=makeDb({},calls,{data:rows,error:null});
 const route=setup(db).get('GET /api/admin/commissions-owed');
 const request=req();
 request.user.id='admin-1';
 const out=res();
 await route(request,out);
 assert.deepEqual(out.body,{owed:rows});
 assert.ok(calls.some(call=>call[0]==='rpc'&&call[1]==='get_admin_commission_owed_summary'&&call[2].p_admin==='admin-1'));
 assert.ok(!calls.some(call=>call[0]==='commission_records'));
});

test('admin commission owed report fails closed when aggregate read fails',async()=>{
 const db=makeDb({},[],{data:null,error:{message:'commission report unavailable'}});
 const route=setup(db).get('GET /api/admin/commissions-owed');
 const request=req();
 request.user.id='admin-1';
 await assert.rejects(route(request,res()),e=>e.message==='commission report unavailable');
});

test('admin commission clearing uses one atomic database transaction',async()=>{
 const calls=[];
 const db=makeDb({},calls,{data:{ok:true,total_kobo:2500,records:3},error:null});
 const route=setup(db).get('POST /api/admin/commissions/clear');
 const request=req();
 request.user.id='admin-1';
 request.body={business_id:'20000000-0000-4000-8000-000000000001'};
 const out=res();
 await route(request,out);
 assert.deepEqual(out.body,{ok:true,total_kobo:2500,records:3});
 assert.ok(calls.some(call=>call[0]==='rpc'&&call[1]==='clear_service_business_commission'&&call[2].p_admin==='admin-1'&&call[2].p_business===request.body.business_id));
});

test('admin commission clearing fails closed when the database transaction fails',async()=>{
 const db=makeDb({},[],{data:null,error:{message:'audit insert failed'}});
 const route=setup(db).get('POST /api/admin/commissions/clear');
 const request=req();
 request.user.id='admin-1';
 request.body={business_id:'20000000-0000-4000-8000-000000000001'};
 await assert.rejects(route(request,res()),e=>e.message==='audit insert failed');
});

test('atomic commission clear migration updates ledger status, audit and notification in one function',()=>{
 const migration=fs.readFileSync(path.join(__dirname,'..','migrations','20261224160000_atomic_service_commission_clear.sql'),'utf8');
 assert.match(migration,/create or replace function public\.clear_service_business_commission/);
 assert.match(migration,/p\.role::text = 'admin'/);
 assert.match(migration,/for update/);
 assert.match(migration,/update public\.commission_records[\s\S]*not coalesce\(cr\.voided, false\)/);
 assert.match(migration,/insert into public\.financial_audit_log/);
 assert.match(migration,/insert into public\.notifications/);
 assert.match(migration,/grant execute on function public\.clear_service_business_commission[\s\S]*to service_role/);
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
  assert.ok(source.includes('const move = async (id, from, patch, scope) => {'));
  assert.ok(source.includes('if (scope?.customer_id) q = q.eq(\'customer_id\', scope.customer_id);'));
  assert.ok(source.includes('if (scope?.business_id) q = q.eq(\'business_id\', scope.business_id);'));
  assert.ok(source.includes(".eq('id', x.id).eq('customer_id', req.user.id).eq('business_id', x.business_id).eq('status', 'requested')"));
  assert.ok(source.includes('if (error) throw error;'));
  assert.ok(source.includes('if (!updated) throw fail(409,'));
});

test('service earnings summary migration is owner-scoped, complete and read-only', () => {
  const migration = fs.readFileSync(
    path.join(__dirname, '..', 'migrations', '20261224153000_service_business_earnings_summary.sql'),
    'utf8'
  );
  assert.match(migration, /create or replace function public\.get_service_business_earnings_summary/);
  assert.match(migration, /b\.id = p_business[\s\S]*b\.owner_id = p_owner[\s\S]*b\.marketplace::text = 'services'/);
  assert.match(migration, /count\(\*\)[\s\S]*status::text = 'completed'/);
  assert.match(migration, /status::text in \('requested','quoted','accepted','provider_on_the_way','in_progress'\)/);
  assert.match(migration, /and not coalesce\(cr\.voided, false\)/);
  assert.match(migration, /grant execute on function public\.get_service_business_earnings_summary[\s\S]*to service_role/);
});

test('admin commission owed summary migration authorizes admins and aggregates all eligible rows',()=>{
 const migration=fs.readFileSync(path.join(__dirname,'..','migrations','20261224163000_admin_commission_owed_summary.sql'),'utf8');
 assert.match(migration,/create or replace function public\.get_admin_commission_owed_summary/);
 assert.match(migration,/p\.role::text = 'admin'/);
 assert.match(migration,/sum\(cr\.commission_kobo\)/);
 assert.match(migration,/count\(\*\)::bigint/);
 assert.match(migration,/not coalesce\(cr\.settled,false\)[\s\S]*not coalesce\(cr\.voided,false\)/);
 assert.match(migration,/grant execute on function public\.get_admin_commission_owed_summary[\s\S]*to service_role/);
});

test('service earnings summary only reports provider-collected commissions as owed or cleared', () => {
 const migration=fs.readFileSync(path.join(__dirname,'..','migrations','20261224153000_service_business_earnings_summary.sql'),'utf8');
 assert.match(migration,/commission_kobo\) filter \([\s\S]*where cr\.mode::text = 'provider_collects'[\s\S]*and not coalesce\(cr\.settled, false\)/);
 assert.match(migration,/commission_kobo\) filter \([\s\S]*where cr\.mode::text = 'provider_collects'[\s\S]*and coalesce\(cr\.settled, false\)/);
 assert.match(migration,/sum\(cr\.gross_kobo\)/);
});


test('Services commission earnings and clearing require a completed linked booking', () => {
  const earnings = fs.readFileSync(path.join(__dirname, '..', 'migrations', '20261224153000_service_business_earnings_summary.sql'), 'utf8');
  const clearing = fs.readFileSync(path.join(__dirname, '..', 'migrations', '20261224160000_atomic_service_commission_clear.sql'), 'utf8');
  const admin = fs.readFileSync(path.join(__dirname, '..', 'migrations', '20261224163000_admin_commission_owed_summary.sql'), 'utf8');
  assert.ok(earnings.includes("join public.service_bookings sb"));
  assert.ok(earnings.includes("sb.status::text = 'completed'"));
  assert.ok(clearing.includes("from public.service_bookings sb"));
  assert.ok(clearing.includes("sb.status::text = 'completed'"));
  assert.ok(admin.includes("b.marketplace::text <> 'services'"));
  assert.ok(admin.includes("sb.status::text = 'completed'"));
});
