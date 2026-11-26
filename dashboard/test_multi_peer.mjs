// #94: the Mac reads several other machines; the web dashboard lists each one
// under its own name, and a machine that is down is simply absent from the
// payload (the app drops it), never hiding the others.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import test from 'node:test';

import {dashboardFixture} from './test_web_fixture.mjs';

const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const elements = new Map();
const element = id => {
  if (!elements.has(id)) elements.set(id, {id, checked: false, value: '', hidden: false, innerHTML: '', scrollLeft: 0,
    addEventListener() {}, querySelector: () => ({dataset: {status: 'all'}}), querySelectorAll: () => []});
  return elements.get(id);
};
const context = vm.createContext({document: {getElementById: element, addEventListener() {}, dispatchEvent() {}},
  console, AbortSignal, CustomEvent: class {}, setInterval: () => 0, fetch: () => new Promise(() => {})});
vm.runInContext(html.match(/<script>([\s\S]*?)<\/script>/)[1], context);
const api = vm.runInContext('({renderMachine, renderTabs, visibleMachines})', context);

// The app's three machines: this Mac, a Mac peer and a Linux
// collector, each with its own rows.
function threeMachines() {
  const payload = dashboardFixture();
  const linuxPeer = structuredClone(payload.machines[1]);
  linuxPeer.name = 'Fixture Linux';
  linuxPeer.state.machineName = 'Fixture Linux';
  linuxPeer.state.platform = 'linux';
  linuxPeer.state.sessions[0].displayName = 'Collector task';
  linuxPeer.state.sessions[0].id = 'fixture-linux-session';
  payload.machines.push(linuxPeer);
  return payload;
}

function show(payload, selected = 'all') {
  context.payload = payload;
  vm.runInContext(`payload = globalThis.payload; selectedMachine = ${JSON.stringify(selected)};`, context);
}

test('two other machines are two tabs, each under its own name', () => {
  show(threeMachines());
  api.renderTabs();
  const tabs = element('machineTabs').innerHTML;
  assert.match(tabs, /All machines<span class="origin">3<\/span>/);
  for (const [name, origin] of [['Fixture Desk machine', 'local'], ['Fixture Travel machine', 'peer'], ['Fixture Linux', 'peer']]) {
    assert.match(tabs, new RegExp(`${name}<span class="origin">${origin}</span>`));
  }
  assert.equal(api.visibleMachines().length, 3);
});

test('each machine renders its own rows under its own name', () => {
  const payload = threeMachines();
  show(payload);
  const travel = api.renderMachine(payload.machines[1]);
  const linuxPeer = api.renderMachine(payload.machines[2]);
  assert.match(travel, /<h2>Fixture Travel machine<span class="tag">peer<\/span><\/h2>/);
  assert.match(linuxPeer, /<h2>Fixture Linux<span class="tag">peer<\/span><\/h2>/);
  assert.match(travel, /Review/);
  assert.doesNotMatch(travel, /Collector task/, 'the Mac peer never shows the Linux rows');
  assert.match(linuxPeer, /Collector task/);
  assert.doesNotMatch(linuxPeer, />Review</, 'and the Linux machine never shows the Mac peer rows');
  // Selecting one machine shows that machine only.
  show(payload, '2');
  assert.deepEqual(api.visibleMachines().map(machine => machine.name), ['Fixture Linux']);
});

test('a machine that is down is absent and hides no other', () => {
  const payload = threeMachines();
  payload.machines.splice(1, 1); // the travel machine is down: the app leaves it out
  payload.peer = {enabled: true, status: 'unreachable'};
  show(payload);
  api.renderTabs();
  const tabs = element('machineTabs').innerHTML;
  assert.match(tabs, /All machines<span class="origin">2<\/span>/);
  assert.match(tabs, /Fixture Linux<span class="origin">peer<\/span>/);
  assert.doesNotMatch(tabs, /Fixture Travel machine/);
  assert.deepEqual(api.visibleMachines().map(machine => machine.name), ['Fixture Desk machine', 'Fixture Linux']);
});

// Selection follows the machine's stable id, not its list position: an earlier
// machine dropping out must never move the selection onto a different one.
const apiSelection = vm.runInContext('({fetchPayload, selectedMachineIdentity, getSelected: () => selectedMachine})', context);

function fourMachines({ids = true} = {}) {
  const payload = threeMachines();
  const c = structuredClone(payload.machines[2]);
  c.name = 'Fixture C';
  c.state.machineName = 'Fixture C';
  payload.machines[1].name = 'Fixture A';
  payload.machines[2].name = 'Fixture B';
  payload.machines.push(c);
  // What the app sends once machines are added: identities parallel to `machines`.
  if (ids) payload.machineIDs = ['local', 'peer', 'peer:mB', 'peer:mC'];
  return payload;
}

// The app leaves a machine that is down out of both lists together.
function drop(payload, index, count = 1) {
  payload.machines.splice(index, count);
  if (payload.machineIDs) payload.machineIDs.splice(index, count);
  return payload;
}

async function poll(payload) {
  context.fetch = async () => ({status: 200, ok: true, json: async () => structuredClone(payload)});
  await apiSelection.fetchPayload();
}

function names() { return api.visibleMachines().map(machine => machine.name); }

test('an earlier machine dropping out keeps a later machine selected, and it coming back changes nothing', async () => {
  const full = fourMachines();
  await poll(full);
  api.renderTabs();
  const key = 'id:peer:mB';
  assert.match(element('machineTabs').innerHTML, new RegExp(`data-machine="${key}">Fixture B`));
  vm.runInContext(`selectedMachine = ${JSON.stringify(key)};`, context);
  assert.deepEqual(names(), ['Fixture B']);

  // Fixture A is down: [local, B, C]. Index 2 is now C, but B stays selected.
  const withoutA = drop(fourMachines(), 1);
  await poll(withoutA);
  assert.equal(apiSelection.getSelected(), key);
  assert.deepEqual(names(), ['Fixture B']);
  assert.equal(apiSelection.selectedMachineIdentity().name, 'Fixture B');
  api.renderTabs();
  assert.match(element('machineTabs').innerHTML, new RegExp(`tab active" data-machine="${key}">Fixture B`));

  // Fixture A is back: still B.
  await poll(full);
  assert.equal(apiSelection.getSelected(), key);
  assert.deepEqual(names(), ['Fixture B']);
});

test('the selected machine going away resets to all machines, never to another one', async () => {
  await poll(fourMachines());
  vm.runInContext('selectedMachine = "id:peer:mB";', context);
  const withoutB = drop(fourMachines(), 2);
  await poll(withoutB);
  assert.equal(apiSelection.getSelected(), 'all');
  assert.deepEqual(names(), ['Fixture Desk machine', 'Fixture A', 'Fixture C']);
});

test('a document without machine ids still selects by position, as before', async () => {
  await poll(fourMachines({ids: false}));
  api.renderTabs();
  assert.match(element('machineTabs').innerHTML, /data-machine="2">Fixture B/);
  vm.runInContext('selectedMachine = "2";', context);
  assert.deepEqual(names(), ['Fixture B']);
  const shorter = drop(fourMachines({ids: false}), 2, 2);
  await poll(shorter);
  assert.equal(apiSelection.getSelected(), 'all');
});

test('a machine list that does not match the machines is ignored, not trusted', async () => {
  for (const bad of [['local', 'peer'], ['local', 'peer', 'peer:mB', 'peer:mB'], ['local', 'peer', '', 'peer:mC'], 'local']) {
    const payload = fourMachines();
    payload.machineIDs = bad;
    await poll(payload);
    api.renderTabs();
    assert.match(element('machineTabs').innerHTML, /data-machine="2">Fixture B/, JSON.stringify(bad));
  }
});

test('this Mac and the first other machine keep their identity when the other drops out', async () => {
  await poll(fourMachines());
  vm.runInContext('selectedMachine = "id:peer";', context); // the first other machine
  assert.deepEqual(names(), ['Fixture A']);
  await poll(drop(fourMachines(), 0)); // this Mac's own snapshot goes stale
  assert.equal(apiSelection.getSelected(), 'id:peer', 'not moved onto whichever machine is now first');
  assert.deepEqual(names(), ['Fixture A']);
});

// #125: any number of machines. This Mac, the first other machine and six
// added ones, one of which is down (the app leaves it out of both lists).
function manyMachines() {
  const payload = threeMachines();
  const template = payload.machines[2];
  payload.machines.length = 2;
  payload.machineIDs = ['local', 'peer'];
  for (let index = 1; index <= 6; index += 1) {
    const machine = structuredClone(template);
    machine.name = `Fixture collector ${index}`;
    machine.state.machineName = machine.name;
    machine.state.sessions[0].id = `fixture-collector-${index}-session`;
    machine.state.sessions[0].displayName = `Collector ${index} task`;
    payload.machines.push(machine);
    payload.machineIDs.push(`peer:m${index}`);
  }
  return payload;
}

test('eight machines are eight tabs, each under its own name with its own rows', async () => {
  const payload = manyMachines();
  vm.runInContext('selectedMachine = "all";', context);
  await poll(payload);
  api.renderTabs();
  const tabs = element('machineTabs').innerHTML;
  assert.match(tabs, /All machines<span class="origin">8<\/span>/);
  for (let index = 1; index <= 6; index += 1) {
    assert.match(tabs, new RegExp(`data-machine="id:peer:m${index}">Fixture collector ${index}<span class="origin">peer</span>`));
    const html = api.renderMachine(payload.machines[index + 1]);
    assert.match(html, new RegExp(`Collector ${index} task`));
    for (let other = 1; other <= 6; other += 1) {
      if (other !== index) assert.doesNotMatch(html, new RegExp(`Collector ${other} task`), 'never another machine\'s rows');
    }
  }
  assert.equal(api.visibleMachines().length, 8);
});

test('one of many machines down is absent, hides none, and moves no selection', async () => {
  await poll(manyMachines());
  vm.runInContext('selectedMachine = "id:peer:m5";', context);
  assert.deepEqual(names(), ['Fixture collector 5']);
  const withoutThird = drop(manyMachines(), 4); // Fixture collector 3 is down
  await poll(withoutThird);
  assert.equal(apiSelection.getSelected(), 'id:peer:m5');
  assert.deepEqual(names(), ['Fixture collector 5']);
  vm.runInContext('selectedMachine = "all";', context);
  assert.deepEqual(names(), ['Fixture Desk machine', 'Fixture Travel machine', 'Fixture collector 1', 'Fixture collector 2',
    'Fixture collector 4', 'Fixture collector 5', 'Fixture collector 6']);
  api.renderTabs();
  assert.match(element('machineTabs').innerHTML, /All machines<span class="origin">7<\/span>/);
  assert.doesNotMatch(element('machineTabs').innerHTML, /Fixture collector 3/);
});
