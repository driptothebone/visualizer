import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const code = html.slice(html.indexOf('function renderQuotas('), html.indexOf('// Capacity-connector observations.'));
const context = {object: x => x && typeof x === 'object' ? x : {}, array: x => Array.isArray(x) ? x : [],
  escapeHTML: x => String(x).replaceAll('<', '&lt;'), quotaProviders: () => ['claude', 'codex'],
  clamp: Number, resetIn: () => 'reset', timeAgo: () => '1 day ago', providerLabel: x => x};
vm.createContext(context); vm.runInContext(code, context);
vm.runInContext(html.slice(html.indexOf('function limitCards('), html.indexOf('/* limits-contract:end */')), context);
const entry = {provider: 'glm', limitID: 'fiveHour', durationMinutes: 300, percentage: 30,
  observedAt: new Date(Date.now() - 86400000).toISOString(), resetsAt: new Date(Date.now() - 1000).toISOString(),
  currentUnknown: true, ownershipVerified: true};
test('real Swift network + dashboard DTO roundtrip is renderable history only', {skip: !process.env.QUOTA_TEST_SCRATCH}, () => {
  const state = JSON.parse(fs.readFileSync(`${process.env.QUOTA_TEST_SCRATCH}/history-projection.json`, 'utf8'));
  assert.equal(state.quotaHistory.length, 1);
  const row = state.quotaHistory[0];
  assert.equal(row.account, undefined); assert.equal(row.profile, undefined);
  assert.equal(row.unknownMetadata, undefined);
  const output = context.renderQuotaHistory(state.quotaHistory);
  assert.match(output, /Last known 30%/); assert.match(output, /Current unknown/);
  assert.doesNotMatch(output, /class="fill/);
});
test('blocked and timeout health remains visible with a true-zero fresh peer reading', () => {
  for (const failureCode of ['access_blocked', 'timeout', 'http_401', 'transport']) {
    const output = context.renderQuotas({claude: {readHealth: {failureCode, attemptedAt: new Date().toISOString()},
      fiveHour: {usagePercent: 0, isStale: false, observedAt: new Date().toISOString(), resetsAt: new Date(Date.now() + 100000).toISOString()}}}, 'live');
    assert.match(output, /0%/); assert.match(output, /source/); assert.match(output, /attempted/);
    assert.doesNotMatch(output, /Waiting for Claude login|weekly.*0%/i);
  }
});
test('fresh peer survives a newer withheld same-account local reading in either source order', () => {
  const now = Date.now();
  const window = (usagePercent, observedAt, isStale) => ({usagePercent, reportedPercent: 90,
    observedAt: new Date(observedAt).toISOString(), isStale, resetsAt: new Date(now + 60000).toISOString()});
  const failed = {name: 'local', status: 'live', state: {rateLimits: {claude: {
    weeklyAccountCorrelator: 'synthetic-shared', weekly: window(null, now - 1000, true),
    readHealth: {failureCode: 'access_blocked', attemptedAt: new Date(now).toISOString()}}}}};
  const peer = {name: 'peer', status: 'live', state: {rateLimits: {claude: {
    weeklyAccountCorrelator: 'synthetic-shared', weekly: window(44, now - 2000, false)}}}};
  for (const sources of [[failed, peer], [peer, failed]]) {
    const shared = context.limitCards(sources).find(card => card.shared);
    assert.equal(shared.rateLimits.claude.weekly.usagePercent, 44);
    assert.match(context.renderQuotas(shared.rateLimits, shared.status.claude), /44%/);
    assert.doesNotMatch(context.renderQuotas(shared.rateLimits, shared.status.claude), /access blocked/);
  }
});
test('French health and historical status are readable without login advice', () => {
  context.navigator = {language: 'fr-CH'};
  try {
    assert.match(context.renderQuotas({claude: {readHealth: {failureCode: 'timeout', attemptedAt: new Date().toISOString()}}}, 'live'), /Délai|délai/);
    assert.match(context.renderQuotaHistory([entry]), /Dernière valeur 30%/);
  } finally { delete context.navigator; }
});
test('received history is explicitly labelled Other machine on the local dashboard (#138)', () => {
  const output = context.renderQuotaHistory([{...entry, source: 'peer'}]);
  assert.match(output, /Other machine/);
  assert.doesNotMatch(output, /Other Mac/);
});
test('genuine current zero remains current, not unavailable or historical', () => {
  const output = context.renderQuotas({codex: {weekly: {usagePercent: 0, isStale: false,
    observedAt: new Date().toISOString(), resetsAt: new Date(Date.now() + 100000).toISOString()}}}, 'live');
  assert.match(output, /0%/); assert.match(output, /class="fill/); assert.doesNotMatch(output, /Last known|No recent/);
});
test('history falls back to the newest saved provider window', () => {
  const cards = context.limitCards([{name: 'A', state: {quotaHistory: [entry]}}, {name: 'B', state: {quotaHistory: [{...entry, observedAt: new Date(Date.now() - 2000).toISOString(), percentage: 44}]}}]);
  assert.equal(cards.length, 1); assert.equal(cards[0].shared, false);
  assert.equal(cards[0].quotaHistory[0].percentage, 44);
});
test('history never hides current Claude source health', () => {
  vm.runInContext(html.slice(html.indexOf('function renderLimitsOverview('), html.indexOf('function renderTabs(')), context);
  const container = {innerHTML: ''};
  context.$ = () => container; context.savedProviderOrder = () => null; context.renderCapacity = () => '';
  context.visibleMachines = () => [
    {name: 'A', status: 'live', state: {rateLimits: {claude: {readHealth: {failureCode: 'access_blocked', attemptedAt: new Date().toISOString()}, weeklyAccountCorrelator: 'shared'}}, quotaHistory: [entry]}},
    {name: 'B', status: 'live', state: {rateLimits: {claude: {signedOut: true, weeklyAccountCorrelator: 'shared'}}}}
  ];
  context.renderLimitsOverview();
  assert.match(container.innerHTML, /Last known 30%/);
  assert.doesNotMatch(container.innerHTML, /Waiting for Claude login/);
  assert.match(container.innerHTML, /access blocked/);
  assert.match(container.innerHTML, /attempted/);
});
test('stale raw windows stay visible as last-known in offline peer snapshots', () => {
  for (const provider of ['claude', 'codex']) {
    const window = {usagePercent: null, reportedPercent: 30, isStale: true,
      observedAt: entry.observedAt, resetsAt: entry.resetsAt};
    const output = context.renderQuotas({[provider]: {fiveHour: window, weekly: window, fableWeekly: window}}, 'offline');
    assert.match(output, /Last known 30%/);
    assert.match(output, /reset passed/i);
    assert.match(output, /Current unknown/);
    assert.doesNotMatch(output, /class="fill/);
  }
});
test('reset-past history is explicit, never a current zero or live colored bar', () => {
  const output = context.renderQuotaHistory([entry], 'live');
  assert.match(output, /Last known 30%/); assert.match(output, /observed/); assert.match(output, /Current unknown/);
  assert.doesNotMatch(output, /class="fill|>0% · reset/);
});
test('all providers and model windows retain independent historical values', () => {
  const rows = ['claude','codex','glm','kimi'].map(provider => ({...entry, provider}));
  rows.push({...entry, limitID: 'fableWeekly', percentage: 74, resetsAt: new Date(Date.now() + 86400000).toISOString()});
  const output = context.renderQuotaHistory(rows, 'stale');
  // Claude/Codex 5-hour history is never shown; GLM/Kimi keep theirs.
  assert.equal((output.match(/Last known/g) || []).length, 3); assert.match(output, /74%/);
  assert.doesNotMatch(output, /claude · |codex · /);
});
test('Codex account windows retain distinct durations without renaming model buckets', () => {
  const five = context.renderQuotaHistory([{...entry, provider: 'codex', limitID: 'codex', durationMinutes: 300}]);
  const weekly = context.renderQuotaHistory([{...entry, provider: 'codex', limitID: 'codex', durationMinutes: 10080}]);
  const model = context.renderQuotaHistory([{...entry, provider: 'codex', limitID: 'modelA', durationMinutes: 10080}]);
  // Compact layout: provider in the one source header, window on its own row.
  assert.equal(five, '', 'stale Codex 5-hour is never shown');
  assert.match(model, /quota-history-head">codex · /);
  assert.match(weekly, /30%/); assert.match(weekly, /last known|Current unknown/);
  assert.match(weekly, /<strong>codex · Weekly<\/strong>/);
  assert.match(model, /<strong>codex · modelA<\/strong>/);
});
test('unverified account is not silently labelled current, malformed/future data withheld', () => {
  assert.match(context.renderQuotaHistory([{...entry, ownershipVerified: false}], 'live'), /Account unverified/);
  assert.equal(context.renderQuotaHistory([{...entry, observedAt: '2099-01-01T00:00:00Z'}], 'live'), '');
  assert.equal(context.renderQuotaHistory([{...entry, percentage: null}], 'live'), '');
});

test('compact history: one source header per provider and Mac, grey meter, no live colour', () => {
  const claude = {...entry, provider: 'claude', source: 'peer'};
  const rows = [{...claude, limitID: 'fiveHour', durationMinutes: 300},
    {...claude, limitID: 'weekly'}, {...claude, limitID: 'fableWeekly', percentage: 0}];
  const output = context.renderQuotaHistory(rows);
  // A week-old peer 5-hour reading must not add a grey bar.
  assert.equal((output.match(/quota-history-head/g) || []).length, 1, 'one history header for both weekly windows');
  assert.equal((output.match(/history-meter/g) || []).length, 2, 'one grey bar per weekly window');
  assert.equal((output.match(/class="fill/g) || []).length, 0, 'retained windows stay historical');
  const glm = context.renderQuotaHistory([{...entry, source: 'peer'}]);
  assert.equal((glm.match(/quota-history-head/g) || []).length, 1, 'one header, not one sentence per row');
  assert.match(glm, /glm · Other machine · last known 1 day ago/);
  assert.equal((glm.match(/history-meter/g) || []).length, 1);
});
