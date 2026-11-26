// Synthetic-only #87: execute the shipped report renderer, without a listener.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import test from 'node:test';

const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const elements = new Map();
const element = id => {
  if (!elements.has(id)) elements.set(id, {
    id, value: '', innerHTML: '', hidden: false, checked: false,
    addEventListener() {}, querySelector: () => ({dataset: {status: 'all'}}),
    querySelectorAll: () => [],
  });
  return elements.get(id);
};
const context = vm.createContext({
  document: {getElementById: element}, console, AbortSignal,
  setInterval: () => 0, fetch: () => new Promise(() => {}),
});
vm.runInContext(html.match(/<script>([\s\S]*?)<\/script>/)[1], context);
const api = vm.runInContext('({renderUsageRow, renderUsageDrilldown, renderUsageSeparate, usageRemainder, usageRowsOf, usageSection, usageSessionForest, renderUsageSessions, usageSessionPages})', context);
const peer = code => 'pu2-' + code + 'a'.repeat(56);
const row = (key, label = key, tokens = 10) => ({key, label, totals: {totalTokens: tokens}, measurementSources: ['hermes.session_model_usage.v1']});
const text = rendered => rendered.match(/class="usage-row-label" title="[^"]*">([^<]*)</)[1];

test('sessions have one tree with fifty roots per page and retained child details', () => {
  const rows = Array.from({length: 55}, (_, index) => row(`r${String(index).padStart(2, '0')}`));
  rows.push(row('child', 'Helper child'));
  const entry = {period: {grain: 'day', key: '2026-10-26'}, filters: {billingScope: 'both'},
    totals: {totalTokens: 560}, sessionParents: {child: 'r00'}};
  const section = {dimension: 'child_session', rows};
  const forest = api.usageSessionForest(rows, entry.sessionParents);
  assert.equal(forest.roots.length, 55);
  assert.deepEqual(Array.from(forest.children.get('r00')), ['child']);
  const first = api.renderUsageSessions(entry, section);
  assert.equal((first.match(/class="usage-row"/g) || []).length, 51);
  assert.match(first, /<details class="usage-session">/);
  assert.match(first, /Page 1 of 2/);
  assert.doesNotMatch(first, /Not delegated|Parent sessions/);
  api.usageSessionPages.set('day:2026-10-26:both', 1);
  const second = api.renderUsageSessions(entry, section);
  assert.equal((second.match(/class="usage-row"/g) || []).length, 5);
  assert.match(second, /Page 2 of 2/);
  api.usageSessionPages.clear();
});

test('ancestry cycles and missing parents retain all measured sessions', () => {
  const forest = api.usageSessionForest([row('a'), row('b'), row('orphan')], {a: 'b', b: 'a', orphan: 'missing'});
  assert.equal(forest.keyed.size, 3);
  assert.ok(forest.roots.includes('missing'));
  assert.equal(forest.roots.length, 2);
});

test('private projects are generic, while valid shared names remain visible', () => {
  assert.equal(text(api.renderUsageRow(row(peer('01234567')), 'project')), 'Other machine project');
  assert.equal(text(api.renderUsageRow(row('gamma', 'gamma'), 'project')), 'gamma');
  assert.equal(text(api.renderUsageRow(row('alpha', 'alpha'), 'profile')), 'alpha');
  assert.doesNotMatch(api.renderUsageRow(row(peer('01234567')), 'profile'), /Private profile #/);
});

test('valid peer profiles use compact distinguishable labels, preserving the published tooltip', () => {
  for (const code of ['01234567', '89abcdef']) {
    const rendered = api.renderUsageRow(row(peer(code)), 'profile');
    assert.equal(text(rendered), `Other machine · profile ${code}`);
    assert.ok(rendered.includes(`title="${peer(code)}"`));
  }
});

test('private parent and child sessions use the native fallback without inventing an owner', () => {
  for (const dimension of ['parent_session', 'child_session']) {
    for (const code of ['01234567', '89abcdef']) {
      const rendered = api.renderUsageRow(row(peer(code)), dimension);
      assert.equal(text(rendered), `Other machine · session ${code}`);
      assert.ok(rendered.includes(`title="${peer(code)}"`));
    }
  }
});

test('generic labels and malformed peer tokens retain their existing presentation', () => {
  const valid = peer('01234567');
  const keys = ['integration', 'Agent 1', 'session-abcdef123456', '', null,
    'pu2-short', valid.slice(0, -1), valid + 'a', valid + '\n', ' ' + valid,
    valid.toUpperCase(), 'Pu2-' + valid.slice(4), valid.slice(0, -1) + 'g',
    valid.slice(0, -1) + 'é'];
  for (const dimension of ['profile', 'parent_session', 'child_session']) {
    for (const key of keys) {
      const label = key || 'Published generic label';
      assert.equal(text(api.renderUsageRow(row(key, label), dimension)),
        dimension === 'child_session' && key == null ? 'No session ID recorded' :
        dimension === 'parent_session' && key == null ? 'No parent session recorded' : label.trim());
    }
  }
  for (const dimension of ['model', 'provider', 'harness', 'machine']) {
    assert.equal(text(api.renderUsageRow(row(valid, 'Published safe label'), dimension)), 'Published safe label');
  }
  assert.equal(text(api.renderUsageRow(row(null, ''), 'profile')), 'Unattributed (source reported no value)');
  assert.equal(text(api.renderUsageRow(row('integration', valid), 'profile')), valid,
    'a token-shaped label cannot reclassify an ordinary identity');
});

test('the real renderer escapes labels, technical tooltips and source names', () => {
  const hostile = '\"><img src=x onerror=alert(1)>&\'';
  const escaped = '&quot;&gt;&lt;img src=x onerror=alert(1)&gt;&amp;&#39;';
  const item = {...row('ordinary-key', hostile), measurementSources: [hostile]};
  const rendered = api.renderUsageRow(item, 'profile');
  assert.equal(text(rendered), escaped);
  assert.ok(rendered.includes(`title="${escaped}"`));
  assert.ok(rendered.includes(`<span class="usage-source">${escaped}</span>`));
  assert.doesNotMatch(rendered, /<img|title=""><|<script/);
  const compact = api.renderUsageRow(row(peer('01234567'), hostile), 'profile');
  assert.equal(text(compact), 'Other machine · profile 01234567');
  assert.ok(compact.includes(`title="${escaped}"`));
});

test('compact code collisions do not merge, sort, mutate or reattribute report rows', () => {
  const key = peer('01234567');
  const collision = key.slice(0, -1) + 'b';
  const sections = ['profile', 'project', 'child_session'].map(dimension => ({
    dimension, dimensionLabel: dimension, truncated: true,
    rows: [row(collision, collision, 30), row(key, key, 20), row('local-fixture', 'Integration', 10)],
  }));
  const entry = {totals: {totalTokens: 100}, sections};
  const before = JSON.stringify(entry);
  for (const section of sections) {
    const rows = api.usageRowsOf(api.usageSection(entry, section.dimension));
    assert.equal(api.usageRemainder(100, rows), 40);
  }
  const rendered = api.renderUsageDrilldown(entry);
  assert.equal((rendered.match(/class="usage-row"/g) || []).length, 9);
  assert.match(rendered, />Other machine · profile 01234567 · 1</);
  assert.match(rendered, />Other machine · profile 01234567 · 2</);
  assert.match(rendered, />Other machine · session 01234567 · 1</);
  assert.match(rendered, />Other machine · session 01234567 · 2</);
  assert.doesNotMatch(rendered, />[^<]*#[0-9a-f]{6,}</);
  assert.equal((rendered.match(/<span>40<\/span>/g) || []).length, 3);
  assert.ok(rendered.indexOf(`title="${collision}"`) < rendered.indexOf(`title="${key}"`));
  assert.equal(JSON.stringify(entry), before, 'wire identities, row order, measurements and coverage are unchanged');
  assert.deepEqual(sections[0].rows.map(item => item.key), [collision, key, 'local-fixture']);
  const separate = api.renderUsageSeparate({sections: [{dimension: 'machine', rows: [row(key, 'Other machine')]}]});
  assert.equal(text(separate), 'Other machine');
});
