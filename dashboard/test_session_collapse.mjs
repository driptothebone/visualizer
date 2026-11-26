import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";

const html = fs.readFileSync(new URL("./index.html", import.meta.url), "utf8");
const script = html.match(/<script>([\s\S]*?)<\/script>/)?.[1];
assert.ok(script, "the real dashboard script is available");

const values = new Map();
const localStorage = {
  getItem: key => values.get(key) ?? null,
  setItem: (key, value) => values.set(key, value),
};
function page(storage = localStorage) {
  const elements = new Map();
  function element(id) {
    if (!elements.has(id)) elements.set(id, {
      id, checked: false, value: "", innerHTML: "", listeners: {}, blocks: [],
      addEventListener(name, handler) { this.listeners[name] = handler; },
      querySelector: () => ({dataset: {status: "all"}}),
      querySelectorAll() { return this.blocks; },
    });
    return elements.get(id);
  }
  const context = vm.createContext({
    document: {getElementById: element},
    localStorage: storage,
    console,
    setInterval: () => 0,
    fetch: () => Promise.reject(new Error("fixture only")),
    AbortSignal,
  });
  vm.runInContext(script, context);
  return {
    ...vm.runInContext("({ renderSession, sessionRowKey, setSessionExpanded, renderMachine, providerLanes })", context),
    element,
  };
}

const child = {id: "agent-1", provider: "claude", displayName: "Agent", status: "working", children: []};
const parent = {id: "parent", provider: "claude", displayName: "Parent", status: "agentsWorking", children: [child]};
const solo = {id: "solo", provider: "claude", displayName: "Solo", status: "working", children: []};
const first = page();
// Render the same exact title independently in each producer's lane. The
// browser must escape it, not synthesize an ordinal, parse it as HTML, or
// let a matching title on another machine change the session's identity.
for (const provider of ["claude", "codex", "opencode"]) {
  const title = "  Exact T3 — & <review>  ";
  const named = {...solo, provider, displayName: title, displayNameSource: "t3"};
  for (const [name, origin] of [["Mini", "local"], ["Laptop", "peer"], ["Linux", "peer"]]) {
    const markup = first.renderMachine({name, origin, status: "live", state: {sessions: [named, {...named, id: "other"}]}});
    assert.equal((markup.match(/class="session-name" data-name-source="t3"[^>]*>  Exact T3 — &amp; &lt;review&gt;  <\/div>/g) || []).length, 2);
    assert.ok(!markup.includes("<review>"));
  }
}
assert.match(first.renderSession(parent, "Desk"), /aria-label="Expand Parent" aria-expanded="false"/,
  "a session with sub-agents starts collapsed independently of its Agents subsection");
assert.match(first.renderSession(parent, "Desk"), /class="children">/,
  "the child is visible while its parent is open");
assert.match(first.renderSession(solo, "Desk"), /aria-label="Expand Solo" aria-expanded="false"/,
  "a session without sub-agents starts collapsed");
assert.match(first.renderSession(solo, "Desk"), /class="session-details" hidden>/);

const key = first.sessionRowKey("Desk", parent);
const attributes = new Map([["aria-expanded", "true"]]);
const detail = {hidden: false};
const button = {
  dataset: {sessionKey: key},
  getAttribute: name => attributes.get(name),
  setAttribute: (name, value) => attributes.set(name, value),
  closest: selector => selector === ".session-head"
    ? {querySelector: () => ({textContent: "Parent"})}
    : {querySelector: () => detail},
};
// A session tap is not a provider-lane tap.
first.element("machines").listeners.click({target: {closest: selector => ["[data-provider-toggle]", ".session-subsection > summary"].includes(selector) ? null : button}});
assert.equal(detail.hidden, true, "the click hides the real row details");
assert.equal(attributes.get("aria-expanded"), "false");
assert.equal(attributes.get("aria-label"), "Expand Parent");
assert.equal(JSON.parse(values.get("visualizer.sessionRows.v1"))[key], false,
  "the choice is stored in this browser");
assert.match(first.renderSession(parent, "Desk"), /class="session-details" hidden>/,
  "polling the page keeps the collapsed choice");

const reloaded = page();
assert.match(reloaded.renderSession(parent, "Desk"), /aria-label="Expand Parent" aria-expanded="false"/,
  "reload keeps the choice");
assert.match(reloaded.renderSession(parent, "Laptop"), /aria-label="Expand Parent" aria-expanded="false"/,
  "one machine does not change another machine's row");
reloaded.setSessionExpanded(key, true);
assert.match(page().renderSession(parent, "Desk"), /aria-label="Collapse Parent" aria-expanded="true"/,
  "the row can be reopened and the choice survives reload");

const unavailable = page({getItem() { throw Error("denied"); }, setItem() { throw Error("denied"); }});
unavailable.setSessionExpanded(unavailable.sessionRowKey("Desk", solo), true);
assert.match(unavailable.renderSession(solo, "Desk"), /aria-expanded="true"/,
  "the page still works when browser storage is unavailable");

// Provider lanes collapse like the desktop dashboard's provider sections: the
// whole header is the button, the lane keeps its count, and the choice is
// remembered per provider in this browser, for every machine's lane.
const machine = {name: "Desk", origin: "local", state: {sessions: [solo, {...solo, id: "x1", provider: "codex"}]}};
const lanes = page();
let laneHTML = lanes.renderMachine(machine);
assert.match(laneHTML, /<button class="provider-header" type="button" data-provider-toggle="claude" aria-expanded="true" aria-label="Collapse Claude">/,
  "a lane starts open and its whole header is a button");
assert.match(laneHTML, /data-provider="claude" data-collapsed="false">[\s\S]*?<div class="provider-body">/);
function laneBlock(provider) {
  const attributes = new Map([["aria-expanded", "true"]]);
  const body = {hidden: false};
  const toggle = {dataset: {providerToggle: provider}, setAttribute: (name, value) => attributes.set(name, value),
                  querySelector: () => ({textContent: provider === "claude" ? "Claude" : "Codex"})};
  const block = {dataset: {provider, collapsed: "false"}, attributes, body,
                 querySelector: selector => selector === ".provider-body" ? body : toggle};
  return {block, toggle};
}
const mini = laneBlock("claude"), laptop = laneBlock("claude"), codexLane = laneBlock("codex");
lanes.element("machines").blocks = [mini.block, codexLane.block, laptop.block];
lanes.element("machines").listeners.click({target: {closest: selector => selector === "[data-provider-toggle]" ? mini.toggle : null}});
assert.equal(mini.block.body.hidden, true, "the tap collapses the lane");
assert.equal(laptop.block.body.hidden, true, "every machine's lane for that provider follows the one choice");
assert.equal(codexLane.block.body.hidden, false, "another provider's lane is untouched");
assert.equal(mini.block.attributes.get("aria-expanded"), "false");
assert.equal(mini.block.attributes.get("aria-label"), "Expand Claude");
assert.deepEqual(JSON.parse(values.get("visualizer.providerCollapsed.v1")), {claude: true}, "the choice is stored per provider");
laneHTML = lanes.renderMachine(machine);
assert.match(laneHTML, /data-provider-toggle="claude" aria-expanded="false" aria-label="Expand Claude">[\s\S]*?1 session/,
  "polling keeps the lane collapsed and its header still counts the sessions");
assert.match(laneHTML, /data-provider="claude" data-collapsed="true">[\s\S]*?<div class="provider-body" hidden>/);
assert.match(page().renderMachine(machine), /data-provider-toggle="claude" aria-expanded="false"/, "reload keeps the lane collapsed");
assert.match(page().renderMachine(machine), /data-provider-toggle="codex" aria-expanded="true"/, "other providers stay open");
lanes.element("machines").listeners.click({target: {closest: selector => selector === "[data-provider-toggle]" ? mini.toggle : null}});
assert.equal(mini.block.body.hidden, false, "a second tap reopens the lane");
assert.deepEqual(JSON.parse(values.get("visualizer.providerCollapsed.v1")), {});
const noStorage = page({getItem() { throw Error("denied"); }, setItem() { throw Error("denied"); }});
noStorage.element("machines").blocks = [laneBlock("claude").block];
noStorage.element("machines").listeners.click({target: {closest: selector => selector === "[data-provider-toggle]" ? laneBlock("claude").toggle : null}});
assert.match(noStorage.renderMachine(machine), /data-provider-toggle="claude" aria-expanded="false"/,
  "collapsing still works when browser storage is unavailable");

// Concurrent Hermes: consume explicit opaque profile metadata, not names.
const groupID = "hermes-profile-" + "1".repeat(64);
const rootRows = [1, 2, 3].map(index => ({
  id: `opaque-root-${index}`, provider: "hermes", displayName: "Same conversation",
  status: "available", contextUsed: index * 1000, children: [],
  hermesConversation: {profileID: groupID, profileLabel: "<img src=x onerror=bad>", kind: "conversation"},
}));
const groupMachine = rows => ({name: "Fixture Mac", origin: "local", status: "live", state: {sessions: rows}});
const grouped = page();
const groupHTML = grouped.renderMachine(groupMachine(rootRows));
assert.equal((groupHTML.match(/data-profile-id=/g) || []).length, 1,
  "three roots get one normal aggregate session row");
assert.doesNotMatch(groupHTML, /hermes-profile-heading/);
assert.match(groupHTML, /&gt; · 3/);
assert.match(groupHTML, /&lt;img src=x onerror=bad&gt;/, "profile labels are escaped text");
assert.ok(!groupHTML.includes("<img src=x"));
// Drive the real delegated click handler for a profile row, then reload.
const profileKey = grouped.sessionRowKey("Fixture Mac", {provider:"hermes",id:groupID});
const profileAttributes = new Map([["aria-expanded", "false"]]);
const profileDetails = {hidden:true};
const profileButton = {
  dataset:{sessionKey:profileKey}, getAttribute:name=>profileAttributes.get(name),
  setAttribute:(name,value)=>profileAttributes.set(name,value),
  closest:selector=>selector===".session-head" ? {querySelector:()=>({textContent:"Fixture profile · 3"})}
    : {querySelector:()=>profileDetails},
};
grouped.element("machines").listeners.click({target:{closest:selector=>["[data-provider-toggle]", ".session-subsection > summary"].includes(selector) ? null : profileButton}});
assert.equal(profileDetails.hidden,false);
assert.equal(profileAttributes.get("aria-expanded"),"true");
assert.match(page().renderMachine(groupMachine(rootRows)), /aria-expanded="true"/);
assert.equal(JSON.parse(values.get("visualizer.sessionRows.v1"))[profileKey],true);
const otherRows = rootRows.slice(0, 2).map((row, index) => ({...row, id: `other-root-${index}`,
  hermesConversation: {...row.hermesConversation, profileID: "hermes-profile-" + "2".repeat(64)}}));
assert.equal((grouped.renderMachine(groupMachine([...rootRows, ...otherRows]))
  .match(/data-profile-id=/g) || []).length, 2,
  "identical profile labels cannot merge distinct explicit groups");
const unrelated = {...rootRows[0], id: "epsilon", displayName: "ZZ Epsilon",
  hermesConversation: {...rootRows[0].hermesConversation, profileID: "hermes-profile-" + "3".repeat(64), profileLabel: "Epsilon"}};
const boundedHTML = grouped.renderMachine(groupMachine([rootRows[0], unrelated, rootRows[1]]));
assert.equal((boundedHTML.match(/data-profile-id=/g) || []).length, 1);
assert.ok(boundedHTML.indexOf("opaque-root-2") < boundedHTML.indexOf("ZZ Epsilon"),
  "the unrelated profile follows the completed aggregate and its children");

const oldRoot = {...rootRows[0]}; delete oldRoot.hermesConversation;
assert.equal(grouped.renderMachine(groupMachine([rootRows[0]])), grouped.renderMachine(groupMachine([oldRoot])),
  "single-root metadata leaves the old compact markup unchanged");
assert.ok(!grouped.renderMachine(groupMachine(rootRows.map(row => ({...row, hermesConversation: null}))))
  .includes("hermes-profile-heading"), "older peers are not grouped by shared labels");
const rootKey = grouped.sessionRowKey("Fixture Mac", rootRows[1]);
grouped.setSessionExpanded(rootKey, true);
assert.match(grouped.renderSession({...rootRows[1], displayName: "Renamed continuation"}, "Fixture Mac"), /aria-expanded="true"/,
  "continuation/title change preserves the root's independent disclosure key");
assert.match(grouped.renderSession(rootRows[0], "Fixture Mac"), /aria-expanded="false"/,
  "one root's disclosure cannot open its same-name sibling");

const expired = {...rootRows[0], status: "unknown", operationalState: "unknown"};
const retainedLane = grouped.providerLanes(groupMachine([expired]),
  {provider: "all", status: "all", query: "", hideIdle: true}).find(lane => lane.provider === "hermes");
assert.equal(retainedLane.rows.length, 0,
  "retained context with no operational authority cannot keep a root in use in Hide idle");
assert.equal(retainedLane.hiddenIdle, 1);
assert.ok(!grouped.renderMachine(groupMachine(rootRows.map(row => ({...row,
  hermesConversation: {...row.hermesConversation, profileLabel: "🌟".repeat(100)}}))))
  .includes("hermes-profile-heading"), "UTF-8 metadata byte cap matches the native decoder, not UTF-16 code-unit length");

const unresolved = {...rootRows[0], hermesConversation: {...rootRows[0].hermesConversation, kind: "unresolved"}};
assert.doesNotMatch(grouped.renderSession(unresolved, "Fixture Mac"), /Ancestry unavailable/,
  "internal ancestry diagnostics are not visible conversation content");
assert.doesNotMatch(grouped.renderSession({...unresolved, hermesConversation: {...unresolved.hermesConversation, profileID: "invalid"}}, "Fixture Mac"), /Ancestry unavailable/,
  "malformed optional metadata is not promoted to a lineage claim");

console.log("dashboard session collapse tests passed");
