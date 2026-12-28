'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const migration = fs.readFileSync(
  path.join(__dirname, '..', 'migrations', '20261225_correct_credit_payment_audit_amounts.sql'),
  'utf8'
);

test('wallet-credit settlement audit records zero external cash and identifies the credit channel', () => {
  assert.match(
    migration,
    /'cash',\s*case\s+when\s+pr\.channel\s*=\s*'jajigo_credit'\s+then\s+0\s+else\s+pr\.amount_kobo\s+end/i
  );
  assert.match(migration, /'credit',\s*o\.credit_applied_kobo/i);
  assert.match(migration, /'payment_channel',\s*pr\.channel/i);
});

test('credit audit correction preserves subtotal-based commission and provider net calculation', () => {
  assert.match(migration, /comm\s*:=\s*round\(o\.subtotal_kobo\s*\*\s*rate\s*\/\s*100\)/i);
  assert.match(migration, /net\s*:=\s*o\.total_kobo\s*-\s*comm/i);
  assert.match(migration, /'commission',\s*comm/i);
  assert.match(migration, /'net',\s*net/i);
});
