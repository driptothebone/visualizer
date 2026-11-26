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
  return vm.runInContext("({hermesProfileGroups,renderProviderRows,renderMachine,setSessionExpanded,sessionRowKey,providerLanes})",context);
}
test("profile aggregate is a normal collapsible session row, not a title header",()=>{
  const p=page(), rows=fixture.state.sessions;
  const markup=p.renderProviderRows(rows,"Fixture");
  assert.ok(!markup.includes('hermes-profile-heading'));
  assert.ok(markup.includes('Zulu · 2'));
  assert.match(markup,/aria-label="Expand Zulu · 2" aria-expanded="false"/);
  assert.match(markup,/data-profile-id="hermes-profile-1111[^"]*"/);
  const group=p.hermesProfileGroups(rows).find(g=>g.label==='Zulu');
  const key=p.sessionRowKey("Fixture",{provider:'hermes',id:group.profileID});
  p.setSessionExpanded(key,true);
  assert.match(p.renderProviderRows(rows,"Fixture"),/aria-label="Collapse Zulu · 2" aria-expanded="true"/);
  assert.ok(p.renderProviderRows(rows,"Fixture").includes('Zulu 1'));
  p.setSessionExpanded(key,false);
  assert.match(p.renderProviderRows(rows,"Fixture"),/aria-label="Expand Zulu · 2" aria-expanded="false"/);
  assert.ok(!p.renderProviderRows([rows.find(r=>r.id==='aa1')],"Fixture").includes('aardvark · 1'));
  assert.equal(p.renderProviderRows([],"Fixture"),'');
});

test("working filter and hide-idle never split a profile aggregate",()=>{
  const p=page();
  const machine={name:"Fixture",status:"live",state:fixture.state};
  const filters={provider:"all",status:"working",query:"",hideIdle:false};
  const lane=p.providerLanes(machine,filters).find(l=>l.provider==='hermes');
  assert.match(p.renderProviderRows(lane.rows,"Fixture"),/Zulu · 2/);
});

test("Hermes header counts eight top-level rows, not nine underlying conversations", () => {
  const p = page();
  const state = JSON.parse(fs.readFileSync(new URL("../Tests/Fixtures/golden/hermes-header-counts.json", import.meta.url)));
  const machine = {name: "Fixture", status: "live", state};
  const markup = p.renderMachine(machine);
  assert.equal(state.sessions.filter(row => row.status === "available").length, 5);
  assert.equal(state.sessions.filter(row => row.status === "working").length, 4);
  assert.equal(p.hermesProfileGroups(state.sessions).length, 8);
  assert.match(markup, /<span>8 sessions<\/span>/, "header and top-level rows must use the same grouping");
  assert.doesNotMatch(markup, /<span>9 sessions<\/span>/);
  p.setSessionExpanded(p.sessionRowKey("Fixture", {provider: "hermes", id: state.sessions[0].hermesConversation.profileID}), true);
  assert.match(p.renderMachine(machine), /<span>8 sessions<\/span>/, "expanding conversation detail does not add top-level rows");
});
