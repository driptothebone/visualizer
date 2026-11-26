import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import test from 'node:test';

import {dashboardFixture} from './test_web_fixture.mjs';

const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const elements = new Map();
const element = id => {
  if (!elements.has(id)) elements.set(id, {id, checked: true, value: '', hidden: false, innerHTML: '',
    addEventListener() {}, querySelector: () => ({dataset: {status: 'all'}}), querySelectorAll: () => []});
  return elements.get(id);
};
const context = vm.createContext({document: {getElementById: element}, console, AbortSignal,
  setInterval: () => 0, fetch: () => new Promise(() => {})});
vm.runInContext(html.match(/<script>([\s\S]*?)<\/script>/)[1], context);
const api = vm.runInContext('({renderSession, renderMachine, sessionRowKey, setSessionExpanded})', context);
const session = {id: 'fixture-root', provider: 'hermes', displayName: 'Fixture profile', status: 'available',
  toolCounts: {Read: 7, terminal: 2}, toolCallCount: 9,
  children: Array.from({length: 30}, (_, i) => ({id: `fixture-child-${i}`, displayName: `Agent ${i + 1}`,
    provider: 'hermes', status: i % 2 ? 'working' : 'dead', model: `fixture-model-${i}`, toolCounts: {Read: i + 1}}))};

test('peer parent, Agents and Tools default independently collapsed with metadata above24', () => {
  const rendered = api.renderSession(session, 'Other Mac');
  assert.match(rendered, /aria-expanded="false"/);
  assert.match(rendered, /<details class="session-subsection"[^>]*><summary>Agents \(15 active \/ 30 shown\)<\/summary>/);
  assert.match(rendered, /<details class="session-subsection"[^>]*><summary>Tools<\/summary>/);
  assert.equal((rendered.match(/class="session child"/g) || []).length, 30);
  assert.match(rendered, /fixture-model-29/);
  assert.match(rendered, /Read: 7/);
  assert.match(rendered, /terminal: 2/);
});

test('opening one subsection survives redraw without opening the other or children', () => {
  const key = api.sessionRowKey('Other Mac', session);
  api.setSessionExpanded(key, true);
  api.setSessionExpanded(key + ':agents', true);
  const rendered = api.renderSession(session, 'Other Mac');
  assert.match(rendered, /data-section-key="[^"]*:agents" open><summary>Agents/);
  assert.match(rendered, /data-section-key="[^"]*:tools"><summary>Tools/);
  assert.match(rendered, /class="session child"[\s\S]*?aria-expanded="false"/);
});

test('real browser preserves independent peer disclosures across refresh in both themes', {skip: !process.env.PLAYWRIGHT_MODULE}, async () => {
  const {chromium} = await import(process.env.PLAYWRIGHT_MODULE);
  const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_EXECUTABLE});
  try {
    for (const theme of ['retro', 'standard']) {
      const page = await browser.newPage({viewport: {width: 700, height: 1000}});
      const payload = dashboardFixture();
      payload.machines = [payload.machines[1]];
      payload.machines[0].name = 'Other Mac';
      payload.machines[0].state.sessions = [session];
      await page.route('**/*', route => {
        const path = new URL(route.request().url()).pathname;
        if (path === '/') return route.fulfill({contentType: 'text/html', body: html});
        if (path === '/api/dashboard-state') return route.fulfill({json: payload});
        return route.fulfill({status: 404, json: {error: 'Fixture only'}});
      });
      await page.goto('http://visualizer.fixture/');
      await page.locator('#themePicker').selectOption(theme);
      await page.locator('#hideIdle').uncheck();
      await page.locator('#showCompleted').check();
      const parent = page.locator('.session:not(.child)').first();
      await parent.locator(':scope > .session-head .session-name').click();
      const agents = parent.locator(':scope > .session-details > details[data-section-key$=":agents"]');
      const tools = parent.locator(':scope > .session-details > details[data-section-key$=":tools"]');
      assert.equal(await agents.getAttribute('open'), null);
      assert.equal(await tools.getAttribute('open'), null);
      await agents.locator(':scope > summary').click();
      assert.equal(await agents.evaluate(node => node.open), true);
      assert.equal(await tools.evaluate(node => node.open), false);
      assert.equal(await agents.locator('.session.child').count(), 30);
      await page.evaluate(() => fetchPayload());
      assert.equal(await agents.evaluate(node => node.open), true, `${theme}: retained after refresh`);
      assert.equal(await tools.evaluate(node => node.open), false);
      const child = agents.locator('.session.child').filter({hasText: 'Agent 30'});
      await child.locator(':scope > .session-head .session-name').click();
      assert.match(await child.innerText(), /fixture-model-29/);
      await tools.locator(':scope > summary').click();
      assert.match(await tools.innerText(), /Read: 7/);
      await agents.locator(':scope > summary').click();
      assert.equal(await tools.evaluate(node => node.open), true, 'closing Agents does not close Tools');
      await page.close();
    }
  } finally { await browser.close(); }
});

// P6: the Mac's /api/dashboard-state peer machine built from the Linux
// collector's golden session (CollectorLinuxTests/LinuxPeerDisplayTests
// asserts this committed copy is what the Swift re-export produces).
const linuxMachine = JSON.parse(fs.readFileSync(
  new URL('../Tests/Fixtures/linux-collector/dashboard-peer-machine.json', import.meta.url), 'utf8'));

test('a Linux peer row shows machine, tool, model and backend as separate values', () => {
  const machine = linuxMachine;
  assert.equal(machine.name, 'linux-fixture');
  assert.equal(machine.state.platform, 'linux');
  const row = machine.state.sessions.find(item => item.provider === 'hermes');
  const rendered = api.renderMachine({origin: 'peer', ...machine});
  assert.match(rendered, /data-label="provider">fixture-backend-beta</, 'the backend has its own field');
  assert.match(rendered, /data-label="route">Fixture Route</);
  assert.match(rendered, /data-part="model"[^>]*>fixture-model-alpha</, 'the model stays in the summary');
  assert.ok(api.sessionRowKey(machine.name, row).includes('"linux-fixture"'), 'rows are keyed by where they ran');
  const lanes = vm.runInContext('PROVIDER_IDENTITY', context);
  assert.equal(lanes[row.provider].label, 'Hermes', 'the tool is the lane');
  const values = [machine.name, lanes[row.provider].label, row.model, row.backendProvider];
  assert.equal(new Set(values).size, 4, 'four distinct values, none derived from another');
});

test('a Linux peer row without a backend shows none, never the tool or the model', () => {
  const row = linuxMachine.state.sessions.find(item => item.provider === 'opencode');
  assert.equal(row.backendProvider, undefined);
  const rendered = api.renderSession(row, linuxMachine.name, false, null, true);
  assert.doesNotMatch(rendered, /data-label="provider"/);
  assert.doesNotMatch(rendered, /data-label="route"/);
  assert.match(rendered, /fixture-model-gamma/);
});

// Mac controls (review pass 1): the backend line belongs to a Linux peer only.
// A local row, and a row of a peer that sends no platform, render exactly as
// they did before P6 even when the row carries a backend.
test('a Mac machine renders exactly as before, with or without a backend on its rows', () => {
  const stripBackend = machine => {
    const copy = JSON.parse(JSON.stringify(machine));
    for (const row of copy.state.sessions) delete row.backendProvider;
    return copy;
  };
  const noPlatform = JSON.parse(JSON.stringify(linuxMachine));
  delete noPlatform.state.platform;
  assert.ok(noPlatform.state.sessions.some(row => row.backendProvider), 'the control row does carry a backend');
  for (const origin of ['local', 'peer']) {
    const withBackend = api.renderMachine({origin, ...noPlatform});
    assert.doesNotMatch(withBackend, /data-label="provider"/, `${origin} Mac: no backend field`);
    assert.equal(withBackend, api.renderMachine({origin, ...stripBackend(noPlatform)}),
      `${origin} Mac: identical to the same rows without the backend`);
  }
  // A local machine never takes the Linux path, even if its export names one.
  const localLinux = api.renderMachine({origin: 'local', ...linuxMachine});
  assert.doesNotMatch(localLinux, /data-label="provider"/);
  const macOs = JSON.parse(JSON.stringify(linuxMachine));
  macOs.state.platform = 'macos';
  assert.doesNotMatch(api.renderMachine({origin: 'peer', ...macOs}), /data-label="provider"/);
  // Linux keeps it, so the controls above are not vacuous.
  assert.match(api.renderMachine({origin: 'peer', ...linuxMachine}), /data-label="provider">fixture-backend-beta</);
});

test('an older peer row without the new fields renders as before', () => {
  const row = linuxMachine.state.sessions.find(item => item.provider === 'hermes');
  const older = Object.fromEntries(Object.entries(row).filter(([key]) => !['backendProvider', 'route', 'routing'].includes(key)));
  const rendered = api.renderSession(older, 'Other Mac');
  assert.doesNotMatch(rendered, /data-label="provider"/);
  assert.doesNotMatch(rendered, /data-label="route"/);
  assert.match(rendered, /fixture-model-alpha/);
});

test('peer quota history is labelled with the first machine\'s name, and Other machine otherwise (#138)', () => {
  const history = [{provider: 'kimi', source: 'peer', limitID: 'fixture-window', percentage: 40,
    currentUnknown: true, observedAt: new Date(Date.now() - 60000).toISOString()}];
  const render = vm.runInContext('renderQuotaHistory', context);
  const setPayload = value => vm.runInContext(`payload = ${JSON.stringify(value)}`, context);
  setPayload({machines: [{origin: 'peer', name: 'linux-fixture', state: {platform: 'linux'}}]});
  assert.match(render(history), /kimi · linux-fixture · last known/);
  setPayload({machines: [{origin: 'peer', name: '<b>x</b>', state: {platform: 'linux'}}]});
  assert.match(render(history), /kimi · &lt;b&gt;x&lt;\/b&gt; · last known/, 'a peer name is escaped');
  // A Mac peer is shown by the name the app gives it (the owner's name on the Mac).
  setPayload({machines: [{origin: 'peer', name: 'Studio fixture', state: {}}]});
  assert.match(render(history), /kimi · Studio fixture · last known/);
  // Unnamed: the app's neutral label, or the old fixed wire label, never shows "Other Mac".
  for (const unnamed of ['Other Mac', 'Other machine', '']) {
    setPayload({machines: [{origin: 'peer', name: unnamed, state: {}}]});
    const rendered = render(history);
    assert.match(rendered, /kimi · Other machine · last known/);
    assert.doesNotMatch(rendered, /Other Mac/);
  }
  setPayload(null);
  assert.match(render(history), /kimi · Other machine · last known/);
  // With added machines the limits stay the FIRST machine's (machineIDs "peer"),
  // even when an added one is listed before it.
  setPayload({machineIDs: ['local', 'peer:extra', 'peer'], machines: [{origin: 'local', name: 'This Mac'},
    {origin: 'peer', name: 'linux-fixture', state: {platform: 'linux'}}, {origin: 'peer', name: 'Studio fixture', state: {}}]});
  assert.match(render(history), /kimi · Studio fixture · last known/);
  setPayload({machineIDs: ['local', 'peer:extra'], machines: [{origin: 'local', name: 'This Mac'},
    {origin: 'peer', name: 'linux-fixture', state: {platform: 'linux'}}]});
  assert.match(render(history), /kimi · Other machine · last known/, 'an added machine never lends its name');
  setPayload(null);
  context.navigator = {language: 'fr-CH'};
  try {
    const french = render(history);
    assert.match(french, /kimi · Autre machine · dernière valeur/);
    assert.doesNotMatch(french, /Autre Mac/);
  } finally { delete context.navigator; }
});

test('old peers without tool or child metadata render without invented detail', () => {
  const rendered = api.renderSession({id: 'old', provider: 'hermes', children: [{id: 'legacy', status: 'unknown'}]}, 'Other Mac');
  assert.doesNotMatch(rendered, /<summary>Tools<\/summary>/);
  assert.match(rendered, /Status unknown|status unknown|unavailable|unknown/);
});
