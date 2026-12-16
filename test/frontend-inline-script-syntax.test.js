'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

test('public browser application inline JavaScript parses successfully', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  const scripts = [...html.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script>/gi)];
  assert.ok(scripts.length > 0, 'expected at least one inline application script');
  for (const script of scripts) {
    assert.doesNotThrow(() => new vm.Script(script[1]), 'inline JavaScript must be syntactically valid');
  }
});
