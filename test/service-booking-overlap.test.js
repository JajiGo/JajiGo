'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const source = fs.readFileSync(path.join(__dirname, '..', 'services.js'), 'utf8');
const migration = fs.readFileSync(path.join(__dirname, '..', 'migrations', '20261223060000_service_booking_overlap_guard.sql'), 'utf8');

test('booking API requires a configured duration and checks the entire working-hours window', () => {
  assert.match(source, /async function checkSlot\(businessId, iso, durationMinutes\)/);
  assert.match(source, /!Number\.isInteger\(durationMinutes\).*?durationMinutes < 5.*?durationMinutes > 1440/s);
  assert.match(source, /endLocal\.day !== l\.day.*?endLocal\.time > h\.end_time/s);
  assert.match(source, /duration_minutes_snapshot/);
  assert.match(source, /bookedStart < end\.getTime\(\) && bookedEnd > t/);
  assert.match(source, /duration_minutes, businesses\(id, owner_id/);
  assert.match(source, /service_listings\(title, quote_required, duration_minutes\)/);
});

test('all scheduled booking paths pass the service duration into slot validation', () => {
  assert.match(source, /checkSlot\(s\.business_id, b\.scheduled_at, s\.duration_minutes\)/);
  assert.match(source, /checkSlot\(x\.business_id, when, x\.service_listings\.duration_minutes\)/);
  assert.match(source, /checkSlot\(x\.business_id, x\.proposed_at, x\.service_listings\.duration_minutes\)/);
  assert.match(source, /checkSlot\(biz\.id, b\.scheduled_at, x\.service_listings\.duration_minutes\)/);
});

test('database exclusion conflicts become a retryable HTTP conflict and do not notify', () => {
  assert.match(source, /error\?\.code === '23P01'.*?error\?\.code === '40P01'.*?throw fail\(409/s);
  const insertStart = source.indexOf("app.post('/api/services/bookings'");
  const notifyAt = source.indexOf('await notify(s.businesses.owner_id', insertStart);
  const conflictAt = source.indexOf("error?.code === '23P01'", insertStart);
  assert.ok(conflictAt > insertStart && notifyAt > conflictAt);
});

test('PostgreSQL snapshots duration and rejects overlapping active bookings per business', () => {
  assert.match(migration, /duration_minutes_snapshot integer/);
  assert.match(migration, /scheduled_end_at timestamptz/);
  assert.match(migration, /tstzrange\(scheduled_at, scheduled_end_at, '\[\)'\) with &&/);
  assert.match(migration, /service_duration_required_for_booking/);
  assert.match(migration, /before insert or update/);
  assert.match(migration, /revoke execute on function public\.set_service_booking_duration_snapshot\(\)[\s\S]*?from public, anon, authenticated/i);
  assert.match(migration, /exclude using gist\s*\(\s*business_id with =/i);
  assert.match(migration, /tstzrange\([\s\S]*?\) with &&/);
  assert.match(migration, /'requested','quoted','accepted','provider_on_the_way','in_progress','scheduled'/);
  assert.match(migration, /Cannot enable appointment overlap protection[\s\S]*active bookings/);
});
