import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const code = html.slice(html.indexOf('function renderQuotas('), html.indexOf('// Capacity-connector observations.'));
const context = {
  object: value => value && typeof value === 'object' ? value : {},
  array: value => Array.isArray(value) ? value : [], timeAgo: () => '1 day ago',
  quotaProviders: () => ['codex'], escapeHTML: String,
  clamp: value => Math.max(0, Math.min(100, Number(value))), resetIn: () => 'synthetic reset',
};
vm.createContext(context);
vm.runInContext(code, context);
test('Codex stale evidence is not a current zero and safe diagnostics are visible', () => {
  const rendered = context.renderQuotas({codex: {failureCode: 'timeout', weeklySource: 'Hermes Codex account API',
    weeklyFetchedAt: '2026-01-01T00:00:00Z', weekly: {reportedPercent: 37, isStale: true,
      observedAt: '2026-01-01T00:00:00Z', resetsAt: '2099-01-01T00:00:00Z'}}}, 'live');
  assert.match(rendered, /No recent reading/);
  assert.match(rendered, /request timed out/);
  assert.match(rendered, /Hermes Codex account API/);
  assert.match(rendered, /Last known 37%/);
  assert.match(rendered, /Current unknown/);
  assert.match(rendered, /history-meter/);
  assert.doesNotMatch(rendered, /0%|class="fill/);
});
test('web renders Core validity without imposing its own observation-age cutoff', () => {
  const output = context.renderQuotas({codex: {weekly: {usagePercent: 37, isStale: false,
    observedAt: new Date(Date.now() - 601000).toISOString(), resetsAt: new Date(Date.now() + 86400000).toISOString()}}}, 'live');
  assert.match(output, /37%/);
  assert.match(output, /class="fill/);
  assert.doesNotMatch(output, /No recent reading/);
});
test('unknown diagnostic text cannot enter web output', () => {
  const rendered = context.renderQuotas({codex: {
    failureCode: '/synthetic/private/token-value',
    weeklySource: '/synthetic/private/source-value',
    weeklyFetchedAt: '2026-01-01T00:00:00Z',
  }}, 'live');
  assert.doesNotMatch(rendered, /private|token-value|source-value/);
});
