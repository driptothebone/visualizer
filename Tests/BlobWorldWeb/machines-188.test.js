import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { MACHINES_MESSAGE_TYPE, machineCountIn } from "../../visualizer/visualizer/BlobWorldWeb/state/Client.js";

// #188: the web dashboard's Blob World shows the same machines as the app's,
// and its overlay names how many. The scene, inside the overlay's
// same-origin frame, tells its parent the count; at the top level (the app's
// own window) it tells nobody.
globalThis.Phaser = { Scene: class {} };
const { BlobScene } = await import("../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js");

function framedHost() {
  const sent = [];
  const parent = { postMessage: (message, origin) => sent.push({ message, origin }) };
  return { sent, host: { parent, location: { origin: "http://127.0.0.1:8077" } } };
}

test("the framed scene tells its parent the machine count, to its own origin only", () => {
  const { sent, host } = framedHost();
  const scene = {};
  BlobScene.prototype.reportMachineCount.call(scene, 2, host);
  assert.deepEqual(sent, [{ message: { type: MACHINES_MESSAGE_TYPE, count: 2 }, origin: "http://127.0.0.1:8077" }]);
  // An unchanged count sends nothing more; a changed one is sent once.
  BlobScene.prototype.reportMachineCount.call(scene, 2, host);
  BlobScene.prototype.reportMachineCount.call(scene, 3, host);
  BlobScene.prototype.reportMachineCount.call(scene, 3, host);
  assert.deepEqual(sent.map(entry => entry.message.count), [2, 3]);
});

test("at the top level (the app's own Blob World window) nothing is posted", () => {
  const sent = [];
  const host = { location: { origin: "http://127.0.0.1:7777" }, postMessage: (...args) => sent.push(args) };
  host.parent = host;
  BlobScene.prototype.reportMachineCount.call({}, 2, host);
  assert.equal(sent.length, 0);
  BlobScene.prototype.reportMachineCount.call({}, 2, { location: host.location });
  assert.equal(sent.length, 0);
});

test("a parent that refuses the message does not break the scene, and is retried", () => {
  let calls = 0;
  const host = { location: { origin: "http://127.0.0.1:8077" },
    parent: { postMessage: () => { calls += 1; throw new Error("detached"); } } };
  const scene = {};
  const warn = console.warn;
  console.warn = () => {};
  try {
    BlobScene.prototype.reportMachineCount.call(scene, 2, host);
    BlobScene.prototype.reportMachineCount.call(scene, 2, host);
  } finally {
    console.warn = warn;
  }
  assert.equal(calls, 2, "a count that never arrived is sent again with the next state");
});

test("every live state the scene draws reports its machine count first", async () => {
  const source = await readFile(new URL("../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js", import.meta.url), "utf8");
  assert.match(source,
    /this\.client\.start\(\s*\(state, diff\) => \{\s*this\.reportMachineCount\(machineCountIn\(state\)\);\s*this\.renderWorld\(toBlobWorld\(state\), diff, \{ live: true \}\);/);
  // The app's document for a three-machine roster: this one plus two others.
  const state = { machineCount: 3, sessions: [
    { id: "a", remote: false }, { id: "b", remote: true, machine: "linux-fixture" },
    { id: "c", remote: true, machine: "Fixture laptop" }] };
  assert.equal(machineCountIn(state), 3);
});
