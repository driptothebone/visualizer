import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
const fixture = JSON.parse(fs.readFileSync(new URL('../Tests/Fixtures/golden/quota-validity.json', import.meta.url)));
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const context = {object: x => x && typeof x === 'object' ? x : {}, array: x => Array.isArray(x) ? x : [],
  escapeHTML: String, quotaProviders: () => ['codex'], clamp: Number, resetIn: () => 'reset', timeAgo: () => 'ago', providerLabel: String,
  Date: class extends Date { static now() { return Date.parse(fixture.now); } }};
vm.createContext(context);
vm.runInContext(html.slice(html.indexOf('function renderQuotas('), html.indexOf('// Capacity-connector observations.')), context);
vm.runInContext(html.slice(html.indexOf('function limitCards('), html.indexOf('/* limits-contract:end */')), context);
for (const row of fixture.cases) test(`shared Core quota golden: ${row.name}`, () => {
  const limits = {codex: {weekly: row.window}};
  const output = context.renderQuotas(limits, 'live');
  assert.equal(output.includes('class="fill'), !row.window.isStale);
  if (!row.window.isStale) assert.ok(output.includes(`${row.window.usagePercent}%`));
  // A newer withheld local value must not replace this same-account current value.
  if (!row.window.isStale) {
    const machine = weekly => ({status:'live', state:{rateLimits:{codex:{weeklyAccountCorrelator:'shared', weekly}}}});
    const withheld = {...row.window, usagePercent:null, isStale:true, observedAt:fixture.now};
    const card = context.limitCards([machine(withheld), machine(row.window)])[0];
    assert.equal(card.rateLimits.codex.weekly.usagePercent, row.window.usagePercent);
  }
});
