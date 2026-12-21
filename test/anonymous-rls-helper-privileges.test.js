'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const migration = fs.readFileSync(
  path.join(__dirname, '..', 'migrations', '20261221_restrict_anonymous_rls_helpers.sql'),
  'utf8'
);

const helpers = [
  ['current_role_of_user', ''],
  ['is_admin', ''],
  ['owns_business', 'uuid']
];

test('SECURITY DEFINER RLS helpers are not executable by anonymous or PUBLIC callers', () => {
  for (const [name, args] of helpers) {
    const signature = `public.${name}(${args})`;
    assert.ok(
      migration.includes(`revoke all on function ${signature} from public, anon;`),
      `missing PUBLIC/anon revocation for ${name}`
    );
    assert.ok(
      migration.includes(`grant execute on function ${signature} to authenticated, service_role;`),
      `authenticated RLS execution must remain available for ${name}`
    );
  }
});
