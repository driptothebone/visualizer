import { test } from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { readFile } from "node:fs/promises";
import { FrameGovernor, SETTLE_MS } from "../../visualizer/visualizer/BlobWorldWeb/idle.js";
import {
  GAME_RESUME_EVENT,
  HOST_MOTION_RESUME_EVENT,
  HOST_STATE_CHANGED_EVENT,
  installMotionResumeLifecycle,
} from "../../visualizer/visualizer/BlobWorldWeb/lifecycle.js";
import { StateClient, toBlobWorld } from "../../visualizer/visualizer/BlobWorldWeb/state/Client.js";

// #135: Blob World froze in a visible window until it was clicked (1.5.20).
// These tests count frames, the same way idle.test.js does, with the REAL
// BlobScene.update()/isMotionBusy()/installStateWake(), FrameGovernor,
// lifecycle and StateClient, against a fake 60-Hz Phaser loop. The page's
// poll interval is captured but NEVER fires on its own: that is the WebKit
// case (an unfocused window whose app stopped repainting has its DOM timers
// throttled and its Web Content process allowed to nap), so only the host's
// state signal, or an explicit interval tick, can deliver a change.
globalThis.Phaser = { Scene: class {} };
const { BlobScene } = await import("../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js");

const FRAME_MS = 1000 / 60;
const settle = () => new Promise((resolve) => setImmediate(resolve));

function sessionsFor(statuses) {
  return Object.entries(statuses).map(([id, status], i) => ({
    id, provider: "claude", displayName: `project ${i}`, status, contextFraction: 0.3, children: [],
  }));
}

async function makeField(statuses) {
  const field = {
    clock: 1_000, hidden: false, frames: 0, positionWrites: 0, fetches: 0, interactions: 0,
    statuses: { ...statuses },
  };
  field.documentTarget = new EventTarget();
  Object.defineProperties(field.documentTarget, {
    hidden: { get: () => field.hidden },
    visibilityState: { get: () => (field.hidden ? "hidden" : "visible") },
  });
  field.host = new EventTarget();
  for (const name of ["pointerdown", "pointermove", "wheel", "touchstart"]) {
    field.host.addEventListener(name, () => { field.interactions += 1; });
  }
  field.events = new EventEmitter();
  field.loop = {
    running: true,
    inFocus: true,
    blur() { this.inFocus = false; },
    focus() { this.inFocus = true; },
    sleep() { if (this.running) this.running = false; },
    wake() {
      if (this.running) return;
      this.running = true;
      field.frame(); // Phaser's wake() ticks once at once
    },
  };
  // Phaser wires window blur/focus to loop.blur()/focus() (VisibilityHandler).
  field.host.addEventListener("blur", () => field.loop.blur());
  field.windowFocusEvents = 0;
  field.host.addEventListener("focus", () => { field.windowFocusEvents += 1; });

  // The page's timers: the poll interval is recorded, never run by itself.
  field.intervals = [];
  field.originalWindow = globalThis.window;
  field.originalFetch = globalThis.fetch;
  globalThis.window = {
    setInterval(callback) { field.intervals.push(callback); return field.intervals.length; },
    clearInterval() {},
    setTimeout: (...args) => setTimeout(...args),
    clearTimeout: (handle) => clearTimeout(handle),
  };
  globalThis.fetch = async () => {
    field.fetches += 1;
    const body = { schemaVersion: 1, stale: false, generatedAt: new Date(field.clock).toISOString(),
      sessions: sessionsFor(field.statuses) };
    return { ok: true, status: 200, json: async () => body };
  };

  const nodes = new Map();
  const scene = {
    game: { loop: field.loop, events: field.events },
    scale: { width: 800, height: 600 },
    nodes,
    pendingDespawns: new Map(),
    despawningViews: new Map(),
    celebrating: false,
    syncNameTag() {},
    drawActiveDecor() {},
    clampedDragPoint: BlobScene.prototype.clampedDragPoint,
    motionBounds: BlobScene.prototype.motionBounds,
    isMotionBusy: BlobScene.prototype.isMotionBusy,
    installStateWake: BlobScene.prototype.installStateWake,
    // renderWorld() stand-in: the scene-wiring test below pins that the real
    // one pokes the governor first; here it applies statuses the way
    // updateNode() does (a new view.node) and spawns missing views.
    renderWorld(world) {
      field.renders = (field.renders ?? 0) + 1;
      this.idle.poke();
      for (const project of world.projects) {
        const node = project.parent;
        const view = nodes.get(node.id);
        if (view) { view.node = { ...node }; continue; }
        const i = nodes.size;
        nodes.set(node.id, {
          node: { ...node },
          motion: { id: node.id, x: 100 + i * 90, y: 120 + i * 50, vx: 22 + i, vy: 15 - i, targetSpeed: 24 + i,
                    radius: 20, boundX: 20, boundY: 20 },
          container: {
            x: 100 + i * 90, y: 120 + i * 50,
            setPosition(x, y) { this.x = x; this.y = y; field.positionWrites += 1; },
          },
        });
      }
    },
  };
  scene.idle = new FrameGovernor({
    getLoop: () => field.loop,
    host: field.host,
    documentTarget: field.documentTarget,
    now: () => field.clock,
    isBusy: () => scene.isMotionBusy(),
  });
  scene.idle.install({ events: field.events, resumeEvent: GAME_RESUME_EVENT });
  field.uninstallLifecycle = installMotionResumeLifecycle({
    getGame: () => ({ loop: field.loop, events: field.events }),
    host: field.host,
    documentTarget: field.documentTarget,
  });
  // As create() does: the client feeds renderWorld, then the host wake.
  scene.client = new StateClient();
  scene.client.start((state) => scene.renderWorld(toBlobWorld(state)), () => {});
  // Optional call only so this file also runs against the 1.5.20 scene
  // (no installStateWake) to show which cases fail there.
  scene.installStateWake?.(field.host);
  field.scene = scene;
  field.frame = () => {
    field.frames += 1;
    BlobScene.prototype.update.call(scene, 0, FRAME_MS);
  };
  field.advance = (ms) => {
    const steps = Math.round(ms / FRAME_MS);
    for (let i = 0; i < steps; i += 1) {
      field.clock += FRAME_MS;
      if (field.loop.running) field.frame();
    }
  };
  field.snapshot = () => ({ frames: field.frames, writes: field.positionWrites });
  field.positions = () => [...nodes.values()].map((view) => [view.container.x, view.container.y]);
  field.close = () => {
    scene.removeStateWake?.();
    scene.client.stop();
    scene.idle.dispose();
    field.uninstallLifecycle();
    globalThis.window = field.originalWindow;
    globalThis.fetch = field.originalFetch;
  };
  await settle(); // the first poll answers
  return field;
}

test("(a) unfocused visible window: a state change from the host resumes frames with no input", async () => {
  const field = await makeField({ alpha: "available", beta: "available" });
  try {
    field.advance(SETTLE_MS + 1_000);
    assert.equal(field.loop.running, false, "an idle, unchanged field is asleep");
    field.host.dispatchEvent(new Event("blur")); // another app is frontmost
    assert.equal(field.loop.inFocus, false);
    assert.equal(field.documentTarget.hidden, false, "the window is still visible");

    // Alpha starts working. The page's poll timer does not fire (throttled).
    field.statuses.alpha = "working";
    field.advance(30_000);
    assert.equal(field.loop.running, false, "without the host signal the change waits (the 1.5.20 freeze)");
    const before = field.snapshot();
    const fetchesBefore = field.fetches;

    field.host.dispatchEvent(new Event(HOST_STATE_CHANGED_EVENT));
    await settle();
    assert.equal(field.fetches, fetchesBefore + 1, "the host signal fetches /state at once");
    assert.equal(field.loop.running, true, "the changed world wakes the loop at once");
    field.advance(1_000);
    assert.ok(field.frames - before.frames >= 55, `frames run (${field.frames - before.frames} in 1 s)`);
    assert.ok(field.positionWrites > before.writes, "blobs move to the new layout");
    assert.equal(field.interactions, 0, "no pointer, wheel or touch input was involved");
    assert.equal(field.windowFocusEvents, 0, "and the window never took focus");
  } finally {
    field.close();
  }
});

test("(a) a host signal racing a request already in flight is not dropped", async () => {
  const field = await makeField({ alpha: "available" });
  try {
    let release;
    const gate = new Promise((resolve) => { release = resolve; });
    const realFetch = globalThis.fetch;
    // The answer is built when the request starts, so it holds the OLD state.
    globalThis.fetch = async (...args) => { const answer = realFetch(...args); await gate; return answer; };
    field.intervals.at(-1)(); // a poll starts and reads the OLD state
    assert.equal(field.scene.client.inFlight, true);
    field.statuses.alpha = "working";
    field.host.dispatchEvent(new Event(HOST_STATE_CHANGED_EVENT));
    globalThis.fetch = realFetch;
    release();
    for (let i = 0; i < 5; i += 1) await settle();
    assert.equal(field.scene.nodes.get("alpha").node.status, "working", "the follow-up fetch delivers the change");
  } finally {
    field.close();
  }
});

test("(b) a working agent keeps its working animation for as long as it works", async () => {
  const field = await makeField({ alpha: "working", idle: "available" });
  try {
    const start = field.snapshot();
    field.advance(60_000);
    assert.equal(field.loop.running, true, "the loop never sleeps under a working agent");
    const perMinute = field.frames - start.frames;
    assert.ok(perMinute >= 3_590, `60 Hz for the whole minute (${perMinute} frames)`);
    const last = field.positions();
    field.advance(1_000);
    assert.notDeepEqual(field.positions(), last, "it is still moving a minute later");

    // It stops working: the field settles and the loop sleeps again.
    field.statuses.alpha = "available";
    field.host.dispatchEvent(new Event(HOST_STATE_CHANGED_EVENT));
    await settle();
    field.advance(SETTLE_MS + 1_000);
    assert.equal(field.loop.running, false, "idle again: settles and sleeps");
    const settled = field.snapshot();
    field.advance(60_000);
    assert.deepEqual(field.snapshot(), settled);
  } finally {
    field.close();
  }
});

test("(c) all idle and unchanged: zero frames after the settle window, host signals included", async () => {
  const field = await makeField({ a: "available", b: "available", c: "available" });
  try {
    field.advance(SETTLE_MS + 1_000);
    assert.equal(field.loop.running, false);
    const before = field.snapshot();
    const resting = field.positions();
    for (let second = 0; second < 60; second += 1) {
      // The app republishes (heartbeat) and the page fetches an unchanged world.
      field.host.dispatchEvent(new Event(HOST_STATE_CHANGED_EVENT));
      await settle();
      field.advance(1_000);
    }
    assert.deepEqual(field.snapshot(), before, "zero frames and position writes per simulated minute");
    assert.deepEqual(field.positions(), resting);
    assert.ok(field.scene.client.skippedUnchanged >= 60, "the unchanged worlds were fetched and skipped");
  } finally {
    field.close();
  }
});

test("(d) hidden: zero frames even with a working agent and state changes; visible resumes it", async () => {
  const field = await makeField({ alpha: "working" });
  try {
    field.hidden = true;
    field.documentTarget.dispatchEvent(new Event("visibilitychange"));
    assert.equal(field.loop.running, false, "hiding stops the loop at once, working or not");
    const before = field.snapshot();
    field.statuses.beta = "working";
    field.host.dispatchEvent(new Event(HOST_STATE_CHANGED_EVENT));
    field.host.dispatchEvent(new Event(HOST_MOTION_RESUME_EVENT));
    await settle();
    field.advance(60_000);
    assert.deepEqual(field.snapshot(), before, "zero frames and position writes while hidden");

    field.hidden = false;
    field.documentTarget.dispatchEvent(new Event("visibilitychange"));
    assert.equal(field.loop.running, true, "shown again: frames resume");
    field.advance(SETTLE_MS * 3);
    assert.equal(field.loop.running, true, "and the working agents keep animating");
  } finally {
    field.close();
  }
});

test("(e) a click still resumes an idle, settled field, which then settles again", async () => {
  const field = await makeField({ a: "available", b: "available" });
  try {
    field.advance(SETTLE_MS + 1_000);
    assert.equal(field.loop.running, false);
    const before = field.snapshot();
    field.host.dispatchEvent(new Event("pointerdown"));
    assert.equal(field.loop.running, true);
    field.advance(1_000);
    assert.ok(field.snapshot().writes > before.writes, "blobs move after the click");
    field.advance(SETTLE_MS + 1_000);
    assert.equal(field.loop.running, false, "and settle back to sleep");
  } finally {
    field.close();
  }
});

test("scene wiring: create() installs the state wake after the client, stopRuntime removes it", async () => {
  const root = new URL("../../visualizer/visualizer/BlobWorldWeb/", import.meta.url);
  const scene = await readFile(new URL("scenes/BlobScene.js", root), "utf8");
  assert.match(scene, /this\.client\.start\([\s\S]*?\);\s*this\.installStateWake\(\);/);
  assert.match(scene, /stopRuntime\(\) \{\s*this\.removeStateWake\?\.\(\);/);
  assert.match(scene, /if \(view\.node\?\.status === "working"\) return true;/);
  // #194 adds the energy-saver names to the same import.
  assert.match(scene, /import \{ GAME_RESUME_EVENT, (?:HOST_ENERGY_SAVER_EVENT, )?HOST_STATE_CHANGED_EVENT(?:, hostEnergyPaused)? \} from "\.\.\/lifecycle\.js\?v=16bit-blob-77";/);
});

test("Blob World preserves the full T3 label and hover title for local and peer rows", () => {
  const name = "  Exact T3 thread — & <review>  ";
  for (const provider of ["claude", "codex", "opencode"]) {
    const world = toBlobWorld({ sessions: [false, true].map((remote) => ({
      id: `${provider}:${remote}`, provider, displayName: name, displayNameSource: "t3",
      status: "working", contextCapacitySource: remote ? "estimated" : "observed", remote, children: [],
    })) });
    assert.equal(world.projects.length, 2);
    for (const { parent } of world.projects) {
      assert.equal(parent.label, parent.remote ? `Est. ${name}` : name);
      assert.equal(parent.tooltip, name);
      assert.equal(parent.contextCapacitySource, parent.remote ? "estimated" : "observed");
    }
  }
});

test("the native host names the same page event and posts it after each Blob World publication", async () => {
  const repo = new URL("../../", import.meta.url);
  const read = (path) => readFile(new URL(path, repo), "utf8");
  const policy = await read("Sources/ClaudeVisualizerCore/BlobWorldRuntimePolicy.swift");
  const match = policy.match(/public static let hostStateChangedEvent = "([^"]+)"/);
  assert.ok(match, "BlobWorldRuntimePolicy names the host state event");
  assert.equal(match[1], HOST_STATE_CHANGED_EVENT, "Swift and the page agree on the event name");

  const view = await read("visualizer/visualizer/ClaudeVisualizer/Views/BlobWorldView.swift");
  assert.match(view, /name: BlobWorldRuntimePolicy\.stateChangedNotification/);
  assert.match(view, /evaluateJavaScript\(BlobWorldRuntimePolicy\.hostStateChangedScript/);

  const exporter = await read("visualizer/visualizer/ClaudeVisualizer/Services/ExternalStateExporter.swift");
  const write = exporter.indexOf("try? SecureAtomicFileWriter.write(namedData, to: blobWorldOutputURL)");
  const post = exporter.indexOf("NotificationCenter.default.post(name: BlobWorldRuntimePolicy.stateChangedNotification");
  assert.ok(write > 0 && post > write, "the exporter posts after it writes Blob World's snapshot");

  const services = await read("visualizer/visualizer/ClaudeVisualizer/Services/ExternalServices.swift");
  // #188: the feed is shared with the web dashboard's Blob World, so the push
  // no longer stops when this Mac's own Blob World listener is off.
  assert.match(services, /private func pushPeerBlobFeedToServer\(\) \{\s*(?:\/\/[^\n]*\n\s*)*defer \{ NotificationCenter\.default\.post\(name: BlobWorldRuntimePolicy\.stateChangedNotification/);
});
