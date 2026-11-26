// #138, PR #219 review pass 2: a machine tab's usage history is the series
// its CONNECTION delivered, never the first series with the same name. Two
// machines may share a name ("Studio" for the first machine and an added one,
// two added "Twin"s); each tab must still show its own totals.
//
// Runs the page's own helpers (selectedMachineIdentity in the main script,
// historyMachineKey/historyForMachine in the history contract) over the
// committed copy of what the app serves for that setup:
// Tests/Fixtures/linux-collector/history-machine-sources.json, written by
// LinuxOtherMachinesSourceTests (UPDATE_LINUX_COLLECTOR_FIXTURES=1) from real
// imports, the real history publication and the real /api/dashboard-state.
// Run: node --test dashboard/test_history_machine_sources.mjs
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import test from 'node:test';

const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const fixture = JSON.parse(fs.readFileSync(new URL('../Tests/Fixtures/linux-collector/history-machine-sources.json', import.meta.url), 'utf8'));

const contract = html.match(/\/\* history-contract:start \*\/([\s\S]*?)\/\* history-contract:end \*\//)[1];
const h = vm.runInNewContext(`(() => {${contract}; return {historyMachineKey, historyForMachine};})()`);

const elements = new Map();
const element = id => {
  if (!elements.has(id)) elements.set(id, {id, checked: false, value: '', hidden: false, innerHTML: '', scrollLeft: 0,
    addEventListener() {}, querySelector: () => ({dataset: {status: 'all'}}), querySelectorAll: () => []});
  return elements.get(id);
};
const context = vm.createContext({document: {getElementById: element, addEventListener() {}, dispatchEvent() {}},
  console, AbortSignal, CustomEvent: class {}, setInterval: () => 0, fetch: () => new Promise(() => {})});
vm.runInContext(html.match(/<script>([\s\S]*?)<\/script>/)[1], context);
const page = vm.runInContext('({selectedMachineIdentity, renderTabs})', context);

function select(payload, key) {
  context.payload = payload;
  vm.runInContext(`payload = globalThis.payload; selectedMachine = ${JSON.stringify(key)};`, context);
  return page.selectedMachineIdentity();
}

const tokens = doc => (doc.days || []).reduce((sum, day) => sum + Number(day.total[0] || 0), 0);
const doc = () => structuredClone(fixture.history);

test('each machine tab shows its own history, also when two machines share a name', () => {
  const payload = fixture.dashboard;
  const shown = payload.machineIDs.map(id => {
    const identity = select(payload, `id:${id}`);
    return [identity.name, identity.source, tokens(h.historyForMachine(doc(), identity))];
  });
  assert.deepEqual(shown, [
    ['This Mac', '', 500],
    ['Studio', 'first', 300],
    ['Studio', 'added:m0000000000a1', 200],
    ['Twin', 'added:m0000000000b2', 50],
    ['Twin', 'added:m0000000000c3', 70],
  ]);
});

test('a series another connection delivered is never picked by name', () => {
  const history = doc();
  // The first machine has shared nothing yet: only the added "Studio" exists.
  history.dimensions.machine.series = history.dimensions.machine.series.filter(item => item.source !== 'first');
  assert.equal(h.historyMachineKey(history, {name: 'Studio', origin: 'peer', source: 'first'}), null,
    'the first machine\'s tab is empty, not the added Studio');
  const added = history.dimensions.machine.series.find(item => item.source === 'added:m0000000000a1');
  assert.equal(h.historyMachineKey(history, {name: 'Studio', origin: 'peer', source: 'added:m0000000000a1'}), added.key);
  // Nor as "the only other machine".
  history.dimensions.machine.series = history.dimensions.machine.series.filter(item => item.label === 'This Mac' || item === added);
  assert.equal(h.historyMachineKey(history, {name: 'Renamed', origin: 'peer', source: 'first'}), null);
  // A machine whose connection was re-paired belongs to none.
  added.source = 'replaced';
  assert.equal(h.historyMachineKey(history, {name: 'Studio', origin: 'peer', source: 'first'}), null);
});

test('rows the app has not tagged yet still match by name or as the only other machine', () => {
  const history = doc();
  const first = history.dimensions.machine.series.find(item => item.source === 'first');
  delete first.source; // imported before the app recorded the connection
  assert.equal(h.historyMachineKey(history, {name: 'Studio', origin: 'peer', source: 'first'}), first.key,
    'the untagged Studio, never the added Studio that carries its own connection');
  history.dimensions.machine.series = history.dimensions.machine.series.filter(item => item.label === 'This Mac' || item === first);
  assert.equal(h.historyMachineKey(history, {name: 'Renamed', origin: 'peer', source: 'first'}), first.key);
  // An older app's page identity (no source) keeps the old rules on untagged series.
  assert.equal(h.historyMachineKey(history, {name: 'Renamed', origin: 'peer'}), first.key);
  assert.equal(h.historyMachineKey(history, {name: 'This Mac', origin: 'local'}),
    history.dimensions.machine.series.find(item => item.label === 'This Mac').key, 'This Mac unchanged');
});

test('a Settings name with "/" and "<" is shown, escaped, on the tab and in the history', async () => {
  const name = 'Studio / <Lab>';
  const payload = structuredClone(fixture.dashboard);
  payload.machines[1].name = name;
  select(payload, 'all');
  page.renderTabs();
  assert.match(element('machineTabs').innerHTML, /Studio \/ &lt;Lab&gt;<span class="origin">peer<\/span>/);
  assert.doesNotMatch(element('machineTabs').innerHTML, /<Lab>/);

  // The history section, rendered by the page itself, on that machine's tab
  // and grouped by machine on "All machines".
  const history = {schemaVersion: 1, generator: 'visualizer.usage-history', metrics: ['tokens'],
    firstDay: '2026-11-12', lastDay: '2026-11-14', dimensions: {machine: {label: 'Machine', series: [
      {key: 'machine-local', label: 'This Mac', slot: 0}, {key: 'machine-first', label: name, slot: 1, source: 'first'}]}},
    days: [{day: '2026-11-12', total: [800], machine: [[0, 500], [1, 300]]}], weeks: [],
    machines: {'machine-local': {days: [{day: '2026-11-12', total: [500], machine: [[0, 500]]}], weeks: []},
               'machine-first': {days: [{day: '2026-11-12', total: [300], machine: [[1, 300]]}], weeks: []}}};
  const listeners = {};
  const section = {clientWidth: 390, innerHTML: '', addEventListener: (event, fn) => { listeners[event] = fn; }, querySelector: () => null};
  class Clock extends Date { static now() { return Date.parse('2026-11-14T12:00:00Z'); } }
  let identity = {name, origin: 'peer', source: 'first'};
  const start = html.indexOf('/* history-contract:start */');
  vm.runInNewContext(html.slice(start, html.indexOf('</script>', start)), {
    document: {getElementById: id => id === 'usageHistory' ? section : null, addEventListener: () => {}},
    window: {addEventListener: () => {}}, Date: Clock, Intl, AbortSignal, selectedMachineIdentity: () => identity,
    fetch: async () => ({ok: true, json: async () => history}), setInterval: () => {}, COST_ESTIMATE_HELP: 'not a bill',
  });
  await new Promise(setImmediate);
  assert.match(section.innerHTML, /every provider · Studio \/ &lt;Lab&gt;<\/span>/, 'the tab\'s scope, escaped');
  assert.doesNotMatch(section.innerHTML, /<Lab>/);
  const click = attribute => value => listeners.click({target: {closest: selector =>
    selector === `[${attribute}]` ? {getAttribute: () => value} : null}});
  click('data-history-metric')('tokens');
  listeners.change({target: {id: 'historyGroup', value: 'machine'}});
  assert.match(section.innerHTML, /<strong>300<\/strong>/, 'its own tokens');
  assert.match(section.innerHTML, /<\/i>Studio \/ &lt;Lab&gt;<\/button>/, 'the machine legend, escaped');
  assert.doesNotMatch(section.innerHTML, /<Lab>/);
  identity = null; // All machines
  click('data-history-grain')('day');
  assert.match(section.innerHTML, /<strong>800<\/strong>/);
  assert.match(section.innerHTML, /<\/i>Studio \/ &lt;Lab&gt;<\/button>/);
  assert.match(section.innerHTML, /<th scope="col">Studio \/ &lt;Lab&gt;<\/th>/, 'the table header, escaped');
  assert.doesNotMatch(section.innerHTML, /<Lab>/);
});
