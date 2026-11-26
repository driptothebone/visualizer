import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";
import {toBlobWorld, worldNodeIds} from "../visualizer/visualizer/BlobWorldWeb/state/Client.js";


test("numbered profile labels and title-only tooltips survive dashboard and Blob projections", () => {
  const elements = new Map();
  const element = id => {
    if (!elements.has(id)) elements.set(id, {id, checked: false, value: "", innerHTML: "",
      addEventListener() {}, querySelector: () => ({dataset: {status: "all"}}), querySelectorAll: () => []});
    return elements.get(id);
  };
  const page = vm.createContext({document: {getElementById: element},
    localStorage: {getItem: () => null, setItem() {}}, console, setInterval: () => 0,
    fetch: () => Promise.reject(new Error("synthetic tooltip fixture only")), AbortSignal});
  const html = fs.readFileSync(new URL("./index.html", import.meta.url), "utf8");
  vm.runInContext(html.match(/<script>([\s\S]*?)<\/script>/)[1], page);
  const render = vm.runInContext("({renderMachine})", page);
  const row = {id: "hermes-conversation-" + "1".repeat(64), provider: "hermes", displayName: "Delta 5",
    status: "available", operationalState: "free", contextFraction: .25,
    hermesConversation: {profileID: "hermes-profile-" + "2".repeat(64), profileLabel: "Delta",
      kind: "conversation", ordinal: 5, title: 'Private <title> "canary"'}};
  const wire = {schemaVersion: 1, sessions: [row]};
  const machine = {name: "Fixture Mac", origin: "local", status: "live", state: wire};
  const markup = render.renderMachine(machine);
  assert.match(markup, /title="Private &lt;title&gt; &quot;canary&quot;"/);
  assert.match(markup, />Delta 5<\/div>/);
  assert.equal(toBlobWorld(wire).projects[0].parent.label, "Delta 5");
  assert.equal(toBlobWorld(wire).projects[0].parent.tooltip, row.hermesConversation.title);
  const privateRow = {...row, displayName: "Hermes profile #12345678 5",
    hermesConversation: {...row.hermesConversation, profileLabel: "Hermes profile #12345678", title: undefined}};
  const safeWire = {...wire, sessions: [privateRow]};
  assert.ok(!render.renderMachine({...machine, state: safeWire}).includes("canary"));
  assert.equal(toBlobWorld(safeWire).projects[0].parent.tooltip, null);
  assert.equal(toBlobWorld(safeWire).projects[0].parent.label, privateRow.displayName);
});

const fixture = process.env.VISUALIZER_HERMES_WIRE_FIXTURE;
test("current Swift projected Hermes wire reaches dashboard and Blob without identity/context loss", {
  skip: fixture ? false : "Run native RegressionTests with VISUALIZER_HERMES_WIRE_FIXTURE first; fresh snapshot gate wires this automatically",
}, () => {
  const wire = JSON.parse(fs.readFileSync(fixture, "utf8"));
  assert.ok(wire.sessions.length >= 3, "native fixture proves at least three independent roots");
  const elements = new Map();
  const element = id => {
    if (!elements.has(id)) elements.set(id, {id, checked: false, value: "", innerHTML: "",
      addEventListener() {}, querySelector: () => ({dataset: {status: "all"}}), querySelectorAll: () => []});
    return elements.get(id);
  };
  const page = vm.createContext({document: {getElementById: element},
    localStorage: {getItem: () => null, setItem() {}}, console, setInterval: () => 0,
    fetch: () => Promise.reject(new Error("synthetic wire only")), AbortSignal});
  const html = fs.readFileSync(new URL("./index.html", import.meta.url), "utf8");
  vm.runInContext(html.match(/<script>([\s\S]*?)<\/script>/)[1], page);
  const render = vm.runInContext("({renderMachine, sessionRowKey, setSessionExpanded})", page);
  const machine = {name: "Fixture Mac", origin: "local", status: "live", state: wire};
  const markup = render.renderMachine(machine);
  assert.equal((markup.match(/data-profile-id=/g) || []).length, 1);
  assert.ok(!markup.includes("hermes-profile-heading"));
  assert.ok(markup.includes(`· ${wire.sessions.length}`));
  for (const row of wire.sessions) {
    assert.ok(markup.includes(row.id), "actual exported opaque root key reaches rendered row");
    assert.ok(markup.includes(row.displayName), "actual private-safe short label remains readable");
  }
  const titled = {...wire.sessions[0], displayName: "Delta 5",
    hermesConversation: {...wire.sessions[0].hermesConversation, ordinal: 5, title: 'Private <title> "canary"'}};
  const titledMarkup = render.renderMachine({...machine, state: {...wire, sessions: [titled]}});
  assert.match(titledMarkup, /title="Private &lt;title&gt; &quot;canary&quot;"/);
  assert.match(titledMarkup, />Delta 5<\/div>/);
  const titledWorld = toBlobWorld({...wire, sessions: [titled]});
  assert.equal(titledWorld.projects[0].parent.label, "Delta 5");
  assert.equal(titledWorld.projects[0].parent.tooltip, titled.hermesConversation.title);
  const privateRow = {...titled, displayName: "Hermes profile #12345678 5",
    hermesConversation: {...titled.hermesConversation, title: undefined}};
  assert.ok(!render.renderMachine({...machine, state: {...wire, sessions: [privateRow]}}).includes("canary"));
  assert.equal(toBlobWorld({...wire, sessions: [privateRow]}).projects[0].parent.tooltip, null);
  const world = toBlobWorld(wire);
  assert.deepEqual(new Set(world.projects.map(project => project.parent.id)), new Set(wire.sessions.map(row => row.id)));
  for (const row of wire.sessions) {
    const project = world.projects.find(item => item.parent.id === row.id);
    if (row.contextFraction != null) {
      assert.equal(project.parent.context, row.contextFraction);
    } else {
      assert.equal(project.parent.context, 0,
        "absent context stays empty, never a borrowed sibling reading or full-body fallback");
      assert.equal(row.contextUsed, undefined);
    }
    assert.equal(project.parent.label, row.displayName);
    assert.equal(project.parent.status, row.status);
    assert.equal(project.looseWorkers.length, (row.children || []).filter(child => child.status !== "dead").length);
  }
  const ids = worldNodeIds(world);
  assert.equal(new Set(ids).size, ids.length, "root and child ownership cannot duplicate a drawn node");
  const changed = structuredClone(wire);
  changed.sessions[0].displayName = "Renamed continuation";
  changed.sessions[0].contextFraction = 0.5;
  assert.deepEqual(worldNodeIds(toBlobWorld(changed)), ids, "context/title refresh cannot churn draw identity");
  const key = render.sessionRowKey("Fixture Mac", wire.sessions[0]);
  render.setSessionExpanded(key, true);
  assert.equal(key, render.sessionRowKey("Fixture Mac", changed.sessions[0]));
});


const liveProfilesFixture = process.env.VISUALIZER_HERMES_LIVE_PROFILES_FIXTURE;
test("ten discovered profiles produce only three live rows in dashboard and Blob World", {
  skip: liveProfilesFixture ? false : "Run PeerSessionViewTests with VISUALIZER_HERMES_LIVE_PROFILES_FIXTURE first",
}, () => {
  const wire = JSON.parse(fs.readFileSync(liveProfilesFixture, "utf8"));
  assert.equal(wire.sessions.length, 3);
  assert.deepEqual(wire.providerCounts.hermes, {total: 3, active: 1, available: 2, dead: 0});
  assert.ok(wire.sessions.every(row => row.hermesConversation.kind === "conversation"));
  const element = id => ({id, checked: false, value: "", innerHTML: "",
    addEventListener() {}, querySelector: () => ({dataset: {status: "all"}}), querySelectorAll: () => []});
  const page = vm.createContext({document: {getElementById: element},
    localStorage: {getItem: () => null, setItem() {}}, console, setInterval: () => 0,
    fetch: () => Promise.reject(new Error("synthetic live profile fixture only")), AbortSignal});
  const html = fs.readFileSync(new URL("./index.html", import.meta.url), "utf8");
  vm.runInContext(html.match(/<script>([\s\S]*?)<\/script>/)[1], page);
  const render = vm.runInContext("({renderMachine})", page);
  for (const origin of ["local", "peer"]) {
    const markup = render.renderMachine({name: "Fixture Mac", origin, status: "live", state: wire});
    for (const row of wire.sessions) assert.ok(markup.includes(row.id));
    assert.ok(!markup.includes("fixture-4"), "no closed-profile placeholder is rendered");
  }
  const world = toBlobWorld(wire);
  assert.equal(world.projects.length, 3);
  assert.equal(world.projects.filter(project => project.parent.status === "available").length, 2,
    "idle live conversations retain their sleeping blobs");
  assert.deepEqual(new Set(world.projects.map(project => project.parent.id)), new Set(wire.sessions.map(row => row.id)));
});
