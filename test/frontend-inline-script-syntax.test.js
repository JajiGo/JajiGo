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
    try { new vm.Script(script[1], { filename: 'public/index.html inline script' }); }
    catch (error) { assert.fail(`inline JavaScript syntax error: ${error.stack}`); }
  }
});
