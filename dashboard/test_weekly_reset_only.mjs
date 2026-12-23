import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
function page() {
  const context = {object: x => x && typeof x === 'object' ? x : {}, array: x => Array.isArray(x) ? x : [],
    escapeHTML: String, quotaProviders: () => ['claude', 'codex'], clamp: Number, resetIn: () => 'reset', timeAgo: () => '10 h ago'};
  vm.createContext(context);
  vm.runInContext(html.slice(html.indexOf('function renderQuotas('), html.indexOf('// Capacity-connector observations.')), context);
  return context;
}
for (const provider of ['claude', 'codex']) {
  for (const age of [19 * 60, 10 * 3600]) {
    test(`${provider} ${age}s-old weekly is coloured on desktop and phone, including offline same-account peer`, () => {
      const context = page();
      const window = {usagePercent: null, reportedPercent: 23, isStale: true,
        observedAt: new Date(Date.now() - age * 1000).toISOString(), resetsAt: new Date(Date.now() + 86400000).toISOString()};
      for (const status of ['live', 'stale', 'unreachable']) {
        const rendered = context.renderQuotas({[provider]: {weeklyAccountFingerprint: 'synthetic-same-account', weekly: window,
          ...(provider === 'claude' ? {fableWeekly: {...window, reportedPercent: 12}} : {})}}, status);
        assert.match(rendered, /23%/);
        assert.match(rendered, /class="fill/);
        assert.doesNotMatch(rendered, /history-meter|last known|Current unknown/);
      }
    });
  }
  test(`${provider} past reset starts at zero, never old percentage`, () => {
    const rendered = page().renderQuotas({[provider]: {weeklyAccountFingerprint: 'synthetic', weekly: {
      usagePercent: 23, reportedPercent: 23, isStale: false, observedAt: new Date(Date.now() - 36000000).toISOString(),
      resetsAt: new Date(Date.now() - 1000).toISOString()}}}, 'live');
    assert.match(rendered, /0%/);
    assert.doesNotMatch(rendered, /23%|history-meter|Current unknown/);
  });
}
test('verified saved weekly history shows the provider, retained percentage and age', () => {
  const context = page();
  for (const limitID of ['weekly', 'fableWeekly']) {
    const row = {provider: 'claude', limitID, percentage: 23, ownershipVerified: true, currentUnknown: false,
      observedAt: new Date(Date.now() - 36000000).toISOString(), resetsAt: new Date(Date.now() + 86400000).toISOString()};
    const rendered = context.renderQuotaHistory([row]);
    assert.match(rendered, /23%/);
    assert.match(rendered, /claude · (Weekly|Fable · weekly)/);
    assert.match(rendered, /history-meter|last known|Current unknown/);
    row.resetsAt = new Date(Date.now() - 1000).toISOString();
    assert.match(context.renderQuotaHistory([row]), /reset passed/);
  }
});
