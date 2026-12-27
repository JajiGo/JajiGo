'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

test('provider schedule route validates real dates and uses one atomic database RPC', () => {
  const source = fs.readFileSync(path.join(__dirname, '..', 'services.js'), 'utf8');
  const start = source.indexOf("app.put('/api/provider/hours'");
  const end = source.indexOf("  }));", start);
  const route = source.slice(start, end).toLowerCase();

  assert.match(route, /validdate/);
  assert.match(source, /days_off: z\.array\(z\.string\(\)\.regex\(\/\^\\d\{4\}-\\d\{2\}-\\d\{2\}\$\/\)/);
  assert.match(route, /real calendar date/);
  assert.match(route, /db\.rpc\('save_provider_schedule'/);
  assert.doesNotMatch(route, /provider_availability'\)\.upsert/);
  assert.doesNotMatch(route, /provider_days_off'\)\.upsert/);
  assert.match(route, /p_days:\s*b\.days\.map\(\(day\)\s*=>\s*\(/);
  assert.match(route, /start_time:\s*day\.start/);
  assert.match(route, /end_time:\s*day\.end/);
});

test('provider schedule RPC replaces both tables in one transaction and is service-role only', () => {
  const migration = fs.readFileSync(
    path.join(__dirname, '..', 'migrations', '20261223140000_atomic_provider_schedule.sql'),
    'utf8'
  ).toLowerCase();

  assert.match(migration, /begin;/);
  assert.match(migration, /delete from public\.provider_availability/);
  assert.match(migration, /insert into public\.provider_availability/);
  assert.match(migration, /delete from public\.provider_days_off/);
  assert.match(migration, /insert into public\.provider_days_off/);
  assert.match(migration, /on conflict \(business_id, weekday\)/);
  assert.match(migration, /on conflict \(business_id, day\)/);
  assert.match(migration, /revoke all on function public\.save_provider_schedule/);
  assert.match(migration, /grant execute on function public\.save_provider_schedule[\s\S]*to service_role/);
  assert.match(migration, /commit;/);
});
