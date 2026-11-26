import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
function page() {
  const container = {innerHTML: ''};
  const context = {object: x => x && typeof x === 'object' ? x : {}, array: x => Array.isArray(x) ? x : [],
    escapeHTML: String, quotaProviders: () => ['claude', 'codex'], clamp: Number, resetIn: () => 'reset',
    timeAgo: () => '3 days ago', savedProviderOrder: () => null, renderCapacity: () => '', $: () => container};
  vm.createContext(context);
  vm.runInContext(html.slice(html.indexOf('function renderQuotas('), html.indexOf('// Capacity-connector observations.')), context);
  vm.runInContext(html.slice(html.indexOf('function limitCards('), html.indexOf('function renderTabs(')), context);
  return {context, container};
}
const win = (usagePercent, isStale = false) => ({usagePercent, reportedPercent: usagePercent,
  isStale, observedAt: new Date(Date.now() - 1000).toISOString(), resetsAt: new Date(Date.now() + 3600000).toISOString()});
const machine = (correlator, limits, extra = {}) => ({name: 'Synthetic Mac', origin: 'local', status: 'live',
  state: {rateLimits: {claude: {weeklyAccountCorrelator: correlator, ...limits}}, ...extra}});

test('same-account current reading suppresses per-machine expired warning, including machine tab', () => {
  const {context, container} = page();
  const failed = machine('shared', {readHealth: {failureCode: 'expired', attemptedAt: new Date().toISOString()}});
  const current = machine('shared', {weekly: win(78), fableWeekly: win(0)});
  for (const sources of [[failed, current], [current, failed]]) {
    context.payload = {machines: sources}; context.visibleMachines = () => sources;
    context.renderLimitsOverview();
    assert.match(container.innerHTML, /78%/);
    assert.doesNotMatch(container.innerHTML, /credential expired|claude · source/);
    context.visibleMachines = () => [failed];
    context.renderLimitsOverview();
    assert.doesNotMatch(container.innerHTML, /credential expired/);
  }
});

test('different, unproven and stale accounts never hide a source failure', () => {
  for (const [proof, status, stale] of [['different', 'live', false], [undefined, 'live', false], ['shared', 'stale', false], ['shared', 'live', true]]) {
    const {context, container} = page();
    const failed = machine('shared', {readHealth: {failureCode: 'expired'}});
    const other = {...machine(proof, {weekly: win(78, stale)}), status};
    context.payload = {machines: [failed, other]}; context.visibleMachines = () => context.payload.machines;
    context.renderLimitsOverview();
    assert.match(container.innerHTML, /credential expired/);
  }
});

test('serving Mac row choices apply to current and history even on a peer tab; only current 80% overrides', () => {
  const {context, container} = page();
  const rows = {claudeFiveHour: false, claudeWeekly: true, claudeFable: false, codexFiveHour: false, codexWeekly: true};
  const local = machine('shared', {fiveHour: win(3), weekly: win(78), fableWeekly: win(0)}, {rateLimitRows: rows});
  const history = [{provider: 'claude', limitID: 'fiveHour', percentage: 3, currentUnknown: true,
    ownershipVerified: true, observedAt: new Date(Date.now() - 259200000).toISOString()}];
  const peer = {...machine('shared', {fiveHour: win(3), weekly: win(78), fableWeekly: win(0)}, {quotaHistory: history,
    rateLimitRows: {...rows, claudeFiveHour: true, claudeFable: true}}), origin: 'peer'};
  context.payload = {machines: [local, peer]};
  for (const selected of [[local, peer], [peer]]) {
    context.visibleMachines = () => selected; context.renderLimitsOverview();
    assert.match(container.innerHTML, /78%/);
    assert.doesNotMatch(container.innerHTML, /Fable 5|5-hour<|Last known 3%/);
  }
  peer.state.rateLimits.claude.fiveHour = win(80);
  peer.state.rateLimits.claude.fableWeekly = win(79);
  context.renderLimitsOverview();
  assert.match(container.innerHTML, /5-hour/); assert.match(container.innerHTML, /80%/);
  assert.doesNotMatch(container.innerHTML, /Fable 5|Last known 3%/);
});

test('legacy missing row choices retain compatibility and no zero is invented', () => {
  const {context} = page();
  assert.match(context.renderQuotas({claude: {fiveHour: win(0), fableWeekly: win(0)}}, 'live'), /Fable 5/);
  assert.equal(context.renderQuotas({claude: {}}, 'live'), '');
});
