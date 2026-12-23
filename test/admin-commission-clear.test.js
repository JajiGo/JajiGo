'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const services = fs.readFileSync(path.join(__dirname, '..', 'services.js'), 'utf8');
const ui = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
const migration = fs.readFileSync(
  path.join(__dirname, '..', 'migrations', '20261223190000_atomic_provider_commission_clear.sql'),
  'utf8'
);

test('admin commission clearing requires a receipt reference and uses the atomic RPC', () => {
  const start = services.indexOf("app.post('/api/admin/commissions/clear'");
  const end = services.indexOf("}));", start);
  assert.notEqual(start, -1);
  const route = services.slice(start, end);
  assert.match(route, /payment_reference:\s*z\.string\(\)\.trim\(\)\.min\(3\)\.max\(120\)/);
  assert.match(route, /db\.rpc\('clear_provider_commissions_atomic'/);
  assert.match(route, /p_admin_id:\s*req\.user\.id/);
  assert.doesNotMatch(route, /from\('commission_records'\)\.update\(\{\s*settled:\s*true/);
});

test('admin commission UI collects a receipt or transfer reference before clearing', () => {
  assert.match(ui, /Receipt \/ transfer reference/);
  assert.match(ui, /commref-\$\{o\.business_id\}/);
  assert.match(ui, /payment_reference\s*\}\}\);toast\('Commission received/);
});

test('commission clear RPC locks outstanding records and writes financial audit atomically', () => {
  assert.match(migration, /for update/);
  assert.match(migration, /update public\.commission_records cr[\s\S]*?returning cr\.id, cr\.commission_kobo/);
  assert.match(migration, /insert into public\.financial_audit_log\(action, entity, entity_id, details\)/);
  assert.match(migration, /'provider_commission_received'/);
  assert.match(migration, /p\.role::text = 'admin' and coalesce\(p\.is_active, false\)/);
  assert.match(migration, /'payment_reference', reference/);
  assert.match(migration, /'record_ids', record_ids/);
  assert.match(migration, /'total_kobo', total_kobo/);
  assert.match(migration, /financial_audit_provider_commission_reference_unique/);
  assert.match(migration, /revoke all on function public\.clear_provider_commissions_atomic\(uuid, uuid, text\)/);
  assert.match(migration, /grant execute on function public\.clear_provider_commissions_atomic\(uuid, uuid, text\)[\s\S]*?to service_role/);
});
