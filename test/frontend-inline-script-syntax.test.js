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

test('account switching clears stale business selection and dashboard state', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.match(html, /const resetBusinessContext=\(\)=>\{[\s\S]*?localStorage\.removeItem\('j_business_id'\);GC\.clear\(\)\}/);
  assert.match(html, /function sess\(r\)\{const previousUserId=S\.u&&S\.u\.id;[\s\S]*?if\(previousUserId!==r\.user\.id\)resetBusinessContext\(\)/);
  assert.match(html, /out:\(\)=>\{S\.t=null;S\.u=null;localStorage\.clear\(\);resetBusinessContext\(\)/);
  assert.match(html, /window\.addEventListener\('storage',[\s\S]*?S\.t=nextToken;S\.u=nextUser/);
  assert.match(html, /previousUserId!==nextUserId\|\|!nextToken\)\{resetBusinessContext\(\);location\.hash=nextToken\?'#\/home':'#\/me';GC\.clear\(\);route\(\)\}/);
});


test('shopping discovery exposes real shop categories and filters shops by category', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.match(html, /const shopTypeName=x=>\(x\.provider_business_types&&x\.provider_business_types\.name\)\|\|x\.custom_type\|\|'Local shop'/);
  assert.match(html, /const shopList=shopRows\.filter\(x=>\{/);
  assert.match(html, /data-a=\"shoptype\"/);
  assert.match(html, /shoptype:\(id\)=>\{S\.shopType=id;route\(\)\}/);
  assert.match(html, /data-a=\"loadshops\"/);
  assert.match(html, /S\.shopRows=\(S\.shopRows\|\|\[\]\)\.concat\(r\.shops\|\|\[\]\)/);
  assert.match(html, /limit=30&offset=/);
});


test('customer shop profiles use category-specific product section headings', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.match(html, /const shopProductHeading=type=>\{/);
  assert.match(html, /Menu & food/);
  assert.match(html, /Electronics & devices/);
  assert.match(html, /Hardware & building materials/);
  assert.match(html, /Groceries & everyday essentials/);
  assert.match(html, /shopProductHeading\(sh\.business_type\|\|sh\.custom_type\)/);
});


test('customer shop profiles group products by real marketplace category', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.match(html, /api\('\/shopping\/categories'\)\.catch\(\(\)=>\(\{categories:\[\]\}\)\)/);
  assert.match(html, /productCategories\.map\(cat=>\(\{category:cat,items:profileProducts\.filter/);
  assert.match(html, /groupedProducts\.map\(g=>secH\(esc\(g\.category\.name\)\)\+prods\(g\.items\)\)/);
  assert.match(html, /uncategorized\.length\?secH\('Other products'\)/);
});


test('customer shop profile falls back to its business heading when category lookup fails', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.match(html, /uncategorized=productCategories\.length\?profileProducts\.filter/);
  assert.match(html, /productCategories\.length\?groupedProducts\.map/);
  assert.match(html, /profileProducts\.length\?secH\(shopProductHeading\(sh\.business_type\|\|sh\.custom_type\)\)\+prods\(profileProducts\)/);
});


test('bottom navigation uses accessible translucent glass styling', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.match(html, /nav\.tabs\{[^}]*backdrop-filter:blur\(22px\) saturate\(165%\)/);
  assert.match(html, /nav\.tabs\{[^}]*-webkit-backdrop-filter:blur\(22px\) saturate\(165%\)/);
  assert.match(html, /nav\.tabs\{[^}]*env\(safe-area-inset-bottom,0px\)/);
});


test('shop discovery trusts API text search and only filters locally by category', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  const filter = html.match(/const shopList=shopRows\.filter\(x=>\{[\s\S]*?\}\);/);
  assert.ok(filter);
  assert.match(filter[0], /matchesType/);
  assert.doesNotMatch(filter[0], /matchesQuery|S\.q/);
  assert.match(html, /encodeURIComponent\(S\.q\)/);
});

test('changing explore category clears stale shop search results and pagination', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.match(html, /gocat:\(id\)=>\{S\.cat=id;S\.q='';S\.shopRows=null;S\.shopPagination=null;/);
});


test('floating shopping cart remains visible in the premium home design', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.match(html, /<a class="fl fl-cart" id="flc"/);
  assert.doesNotMatch(html, /\\.fl-cart\\{display:none\\}/);
});


test('business picker clears a stale selection from another marketplace before showing choices', () => {
  const html = fs.readFileSync(path.join(__dirname, '..', 'public', 'index.html'), 'utf8');
  assert.match(html, /let selected=list\.find\(b=>b\.id===S\.businessId\);[\s\S]*?if\(!selected&&S\.businessId\)\{S\.businessId='';localStorage\.removeItem\('j_business_id'\);GC\.clear\(\)\}/);
  assert.match(html, /const apiRaw=async\(p,o=\{\},retry=true\)=>\{[\s\S]*?S\.businessId\?\{'x-business-id':S\.businessId\}:\{\}/);
});
