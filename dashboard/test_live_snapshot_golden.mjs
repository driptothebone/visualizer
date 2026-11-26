import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";
import {toBlobWorld} from "../visualizer/visualizer/BlobWorldWeb/state/Client.js";
const fixture = JSON.parse(fs.readFileSync(new URL("../Tests/Fixtures/golden/live-sessions.json", import.meta.url)));
function page() {
  const values = new Map();
  const element = id => ({id, checked:false, value:"", innerHTML:"", addEventListener(){}, querySelector:()=>({dataset:{status:"all"}}), querySelectorAll:()=>[]});
  const context = vm.createContext({document:{getElementById:element}, localStorage:{getItem:k=>values.get(k)??null,setItem:(k,v)=>values.set(k,v)}, console, setInterval:()=>0,fetch:()=>Promise.reject(Error("fixture only")),AbortSignal});
  vm.runInContext(fs.readFileSync(new URL("index.html",import.meta.url),"utf8").match(/<script>([\s\S]*?)<\/script>/)[1],context);
  return vm.runInContext("({hermesProfileGroups,renderProviderRows,setSessionExpanded,sessionRowKey})",context);
}
test("shared root snapshot counts, states, order survive context/time changes and transport caps",()=>{
  const p=page(), rows=fixture.state.sessions;
  const ordered=p.hermesProfileGroups(rows).flatMap(g=>g.rows.map(r=>r.id));
  assert.deepEqual(Array.from(ordered),fixture.expected.order);
  assert.deepEqual(Array.from(p.hermesProfileGroups(rows).map(g=>g.label)),fixture.expected.groups);
  assert.equal(rows.length,fixture.expected.counts.total);
  assert.equal(rows.filter(r=>r.status==='working').length,fixture.expected.counts.active);
  assert.equal(rows.slice(0,fixture.transportCap).length,3);
  const world=toBlobWorld(fixture.state);
  assert.equal(world.projects.length,rows.length);
  for(const project of world.projects) assert.equal(project.parent.status,fixture.expected.status[project.parent.id]);
  const changed=rows.map(r=>({...r,contextFraction:1,timestamps:{lastActivityAt:new Date().toISOString()}}));
  assert.deepEqual(Array.from(p.hermesProfileGroups(changed).flatMap(g=>g.rows.map(r=>r.id))),fixture.expected.order);
});
