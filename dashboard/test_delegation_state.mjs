import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import {toBlobWorld} from '../visualizer/visualizer/BlobWorldWeb/state/Client.js';

const golden = JSON.parse(fs.readFileSync(new URL('../Tests/Fixtures/golden/live-sessions.json', import.meta.url)));
const elements = new Map();
const element = id => {
  if (!elements.has(id)) elements.set(id, {checked:false,value:'',innerHTML:'',addEventListener(){},querySelector:()=>({dataset:{status:'all'}}),querySelectorAll:()=>[]});
  return elements.get(id);
};
const page = vm.createContext({document:{getElementById:element},localStorage:{getItem:()=>null,setItem(){}},console,setInterval:()=>0,
  fetch:()=>Promise.reject(new Error('synthetic only')),AbortSignal});
const html = fs.readFileSync(new URL('./index.html',import.meta.url),'utf8');
vm.runInContext(html.match(/<script>([\s\S]*?)<\/script>/)[1],page);
const render = vm.runInContext('({stateOf,sessionIsAvailable,runTimerStart,hermesProfileGroups,aggregateHermesProfile,renderMachine})',page);

test('idle roots with working children stay available and have no run timer across web/profile/Blob projections',()=>{
  const root = golden.state.sessions.find(row=>row.id==='b1');
  assert.equal(root.operationalState,'agentsWorking','shared Swift/node golden includes a delegating idle root');
  assert.equal(render.sessionIsAvailable(root),true);
  assert.equal(render.runTimerStart(root),null);
  assert.equal(render.runTimerStart({...root,timestamps:{...root.timestamps,currentTaskStartedAt:golden.now}}),null,'legacy child-derived start must not become a root timer');
  const groups=render["hermesProfileGroups"](golden.state.sessions);
  const group=groups.find(value=>value.rows.some(row=>row.id==='b1'));
  assert.equal(group.working,false,'an agents-only conversation does not promote its profile to Working');
  const aggregate=render.aggregateHermesProfile(group);
  assert.equal(aggregate.status,'available');
  assert.equal(aggregate.operationalState,'agentsWorking');
  assert.equal(render.runTimerStart(aggregate),null);
  const markup=render.renderMachine({name:'Fixture Mac',origin:'local',status:'live',state:golden.state});
  assert.match(markup,/Available · 1 agent working/,'profile aggregate keeps the truthful available-with-workers label');
  const world=toBlobWorld(golden.state);
  const beta=world.projects.find(project=>project.parent.id===root.id);
  assert.ok(beta,'profile is retained in Blob World');
  assert.equal(beta.parent.status,'available');
  assert.ok(beta.looseWorkers.some(row=>row.status==='working'),'child remains working');
});

test('a root own turn keeps its own run timer',()=>{
  const root={...golden.state.sessions.find(row=>row.id==='a1'),timestamps:{currentTaskStartedAt:golden.now}};
  assert.equal(render.stateOf(root),'working');
  assert.equal(render.runTimerStart(root),Date.parse(golden.now));
});
