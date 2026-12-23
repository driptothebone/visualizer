// Run the actual dashboard script against a persistent in-memory DOM.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import {dashboardFixture, usageFixture} from './test_web_fixture.mjs';
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const elements = new Map();
function element(id) {
  if (!elements.has(id)) elements.set(id, {
    id, value: '', checked: false, hidden: /^(usage)$/.test(id), innerHTML: '', listeners: {},
    addEventListener(name, handler) { this.listeners[name] = handler; },
    querySelector: () => ({dataset: {status: 'all'}}), querySelectorAll: () => [],
  });
  return elements.get(id);
}
const context = vm.createContext({
  document: {getElementById: element}, console, AbortSignal,
  setInterval: () => 0, fetch: () => new Promise(() => {}),
});
vm.runInContext(html.match(/<script>([\s\S]*?)<\/script>/)[1], context);
const api = vm.runInContext(`({
  setPayload: value => { payload = value; render(); },
  setUsage: value => { usagePayload = value; usageKey = null; renderUsage(); },
  renderUsage, renderSession, sessionContext, sessionRowKey,
  setSessionExpanded, select: value => { selectedMachine = value; render(); },
})`, context);
// Compare rendered text semantics without treating nonbreaking spaces as words.
const dom = id => element(id).innerHTML.replaceAll('&nbsp;', ' ');

// Capacity provenance must survive rendering; older payloads retain their display.
const estimatedContext = {provider: 'codex', contextUsed: 900, contextLimit: 1000000, contextFraction: .0009, contextCapacitySource: 'estimated'};
assert.match(api.sessionContext(estimatedContext).label, /^Est\./);
assert.doesNotMatch(api.sessionContext({...estimatedContext, contextCapacitySource: 'observed'}).label, /Est\./);
assert.doesNotMatch(api.sessionContext({...estimatedContext, contextCapacitySource: undefined}).label, /Est\./);
const unavailableRow = api.renderSession({id: 'unknown-fixture', provider: 'codex', contextUsed: 900, contextCapacitySource: 'unavailable', children: []}, 'Fixture');
assert.match(unavailableRow, /900.*capacity unavailable/);
assert.doesNotMatch(unavailableRow, /class="fill/);
assert.match(api.renderSession({...estimatedContext, children: []}, 'Fixture'), /registered model maximum/);

// #4: real All machines renderer, both supported wire formats, two Macs.
for (const legacy of [false, true]) {
  for (const sameAccount of [false, true]) {
    const payload = dashboardFixture({legacy, sameAccount});
    api.setPayload(payload);
    assert.equal((dom('limitsOverview').match(/class="limit-machine"/g) || []).length, sameAccount ? 1 : 2);
    assert.equal(dom('limitsOverview').includes('same account'), sameAccount);
    assert.doesNotMatch(dom('limitsOverview'), /fixture-account/);
    api.select('1');
    assert.equal((dom('limitsOverview').match(/class="limit-machine"/g) || []).length, 1);
    assert.doesNotMatch(dom('limitsOverview'), /Fixture Desk machine/);
    api.select('all');
  }
}
const absent = dashboardFixture({sameAccount: true});
delete absent.machines[1].state.rateLimits.claude.weeklyAccountCorrelator;
api.setPayload(absent);
assert.equal((dom('limitsOverview').match(/class="limit-machine"/g) || []).length, 1);
const mixed = dashboardFixture({sameAccount: true});
mixed.machines[1].state.rateLimits.claude.weeklyAccountFingerprint = 'fixture-account-a';
delete mixed.machines[1].state.rateLimits.claude.weeklyAccountCorrelator;
api.setPayload(mixed);
assert.equal((dom('limitsOverview').match(/class="limit-machine"/g) || []).length, 1, 'incomparable encodings do not prove two accounts');

// #22: visible sections in successful and unavailable states, weekly gate.
assert.match(html, /id="weeklyCombined"/);
api.renderUsage();
assert.equal(element('usage').hidden, false);
assert.match(dom('usage'), /No usage payload/);
const payload = dashboardFixture();
api.setPayload(payload);
assert.match(dom('weeklyCombined'), /data-machines="2"/);
assert.match(dom('weeklyCombined'), /2.4M/);
payload.machines[1].state.weekly.claude.weekId = '2026-W39';
api.setPayload(payload);
assert.match(dom('weeklyCombined'), /calendar windows differ/);
assert.doesNotMatch(dom('weeklyCombined'), /2.4M/);
payload.machines[1].status = 'stale';
api.setPayload(payload);
assert.match(dom('weeklyCombined'), /partial coverage/);
payload.machines[1].status = 'live';
payload.machines[1].state.weekly.claude.weekId = '2026-W40';
payload.machines[1].state.weekly.claude.tokens = null;
api.setPayload(payload);
assert.match(dom('weeklyCombined'), /1.2M \(lower bound\)/);
api.setPayload({machines: []});
assert.match(dom('weeklyCombined'), /Weekly usage unavailable/);
api.setUsage(usageFixture);
api.setPayload(dashboardFixture());
const costHelp = "Estimated from local session logs; your provider bill is authoritative.";
assert.ok(dom('weeklyCombined').includes(costHelp), 'weekly totals explain local-log provenance without changing their layout');
for (const provider of ['claude', 'codex', 'hermes', 'opencode']) {
  assert.ok(api.renderSession({id: `cost-${provider}`, provider, displayName: 'Cost', status: 'working', costs: {totalUSD: 1.25}, children: []}, 'Fixture').includes(costHelp),
    `${provider} session costs keep their original labels plus the provenance tooltip`);
}
assert.ok(dom('usage').includes(costHelp), 'report totals include the provider-bill disclaimer');
assert.equal(element('usage').hidden, false);
assert.match(dom('usage'), /data-usage-scope="both"/);
assert.doesNotMatch(dom('usage'), /data-usage-scope="(?:api|subscription)"/);
assert.match(dom('usage'), /full on-demand filtering.*desktop/);
assert.match(dom('usage'), /independent of machine tabs/);

// #67: exported catalogue/observed maximum only; unknown never guessed.
const session = dashboardFixture().machines[0].state.sessions[0];
assert.equal(api.sessionContext(session).label, '39% · 390k / 1M');
assert.equal(api.sessionContext({...session, contextLimit: null}).label, '39%');
assert.equal(api.sessionContext({...session, contextLimit: 0}).label, '39%');
assert.equal(api.sessionContext({...session, contextUsed: null}).label, '39%');
assert.equal(api.sessionContext({...session, contextFraction: null}).label, '39% · 390k / 1M');
assert.equal(api.sessionContext({model: 'unknown'}), null);
assert.equal(api.sessionContext({...session, contextUsed: 0, contextFraction: 0}).label, '0% · 0 / 1M');
assert.equal(api.sessionContext({...session, contextFraction: 1.1}).width, 100);
const row = api.renderSession({...session, transcript: 'PRIVATE TRANSCRIPT', cwd: '/private/canary'}, 'Desk');
assert.ok(row.indexOf('39% · 390k / 1M') < row.indexOf('class="session-details" hidden'), 'context stays visible while collapsed');
assert.doesNotMatch(row, /PRIVATE TRANSCRIPT|private\/canary/);

// #26: click the name/body, retain keyed expansion with refreshed data.
const key = api.sessionRowKey('Desk', session);
const attrs = new Map([['aria-expanded', 'false']]);
const detail = {hidden: true};
const button = {dataset: {sessionKey: key}, getAttribute: key => attrs.get(key), setAttribute: (key, value) => attrs.set(key, value),
  closest: selector => selector === '.session-head' ? {querySelector: () => ({textContent: session.displayName})} : {querySelector: () => detail}};
element('machines').listeners.click({target: {closest: selector => selector === '.session' ? {querySelector: () => button} : null}});
assert.equal(detail.hidden, false);
assert.equal(attrs.get('aria-expanded'), 'true');
assert.match(api.renderSession({...session, toolCallCount: 9}, 'Desk'), /aria-expanded="true"/);
assert.match(api.renderSession({...session, toolCallCount: 9}, 'Desk'), /data-label="tools">9</);
assert.match(api.renderSession(session, 'Travel machine'), /aria-expanded="false"/);
console.log('dashboard web sections: account cards, visible reports, weekly gates, context, row detail passed');
