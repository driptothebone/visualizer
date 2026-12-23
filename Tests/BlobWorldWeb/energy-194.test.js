import { test } from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { readFile } from "node:fs/promises";
import { FrameGovernor } from "../../visualizer/visualizer/BlobWorldWeb/idle.js";
import {
  GAME_RESUME_EVENT,
  HOST_ENERGY_SAVER_EVENT,
  HOST_ENERGY_SAVER_GLOBAL,
  HOST_MOTION_RESUME_EVENT,
  HOST_STATE_CHANGED_EVENT,
  hostEnergyPaused,
  installMotionResumeLifecycle,
} from "../../visualizer/visualizer/BlobWorldWeb/lifecycle.js";
import { StateClient, toBlobWorld } from "../../visualizer/visualizer/BlobWorldWeb/state/Client.js";
import { CLOCK_MS, installTestClock } from "./frame-clock-fixture.js";

// #194 Energy saver: while the app says nothing of visualizer is looked at,
// Blob World runs no frames and does not poll, and keeps its last world on
// screen; the next look fetches at once and lets the field move again. The
// REAL BlobScene.update()/motionRate()/installStateWake()/
// installEnergySaver(), FrameGovernor, lifecycle and StateClient run against
// a fake 60-Hz Phaser loop and fake page timers (an interval fires only when
// the test advances time, and only while it is armed).
globalThis.Phaser = { Scene: class {} };
const { BlobScene } = await import("../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js");

const POLL_MS = 1500;
const settle = () => new Promise((resolve) => setImmediate(resolve));
const paused = (value) => new CustomEvent(HOST_ENERGY_SAVER_EVENT, { detail: { paused: value } });

function sessionsFor(statuses) {
  return Object.entries(statuses).map(([id, status], i) => ({
    id, provider: "claude", displayName: `project ${i}`, status, contextFraction: 0.3, children: [],
  }));
}

async function makeField(statuses, { hostGlobal } = {}) {
  const field = { clock: 1_000, hidden: false, frames: 0, positionWrites: 0, fetches: 0, statuses: { ...statuses } };
  field.documentTarget = new EventTarget();
  Object.defineProperties(field.documentTarget, {
    hidden: { get: () => field.hidden },
    visibilityState: { get: () => (field.hidden ? "hidden" : "visible") },
  });
  field.host = new EventTarget();
  if (hostGlobal !== undefined) field.host[HOST_ENERGY_SAVER_GLOBAL] = hostGlobal;
  field.events = new EventEmitter();
  field.loop = {
    running: true,
    focus() {},
    sleep() { if (this.running) this.running = false; },
    wake() {
      if (this.running) return;
      this.running = true;
      field.frame(); // Phaser's wake() ticks once at once
    },
  };

  // Page timers: armed intervals are kept by id; `advance` fires them.
  field.intervals = new Map();
  let nextId = 0;
  field.originalWindow = globalThis.window;
  field.originalFetch = globalThis.fetch;
  globalThis.window = {
    setInterval(callback, ms) { nextId += 1; field.intervals.set(nextId, { callback, ms, due: field.clock + ms }); return nextId; },
    clearInterval(id) { field.intervals.delete(id); },
    setTimeout: (...args) => setTimeout(...args),
    clearTimeout: (handle) => clearTimeout(handle),
  };
  globalThis.fetch = async () => {
    field.fetches += 1;
    const body = { schemaVersion: 1, stale: false, generatedAt: new Date(field.clock).toISOString(),
      sessions: sessionsFor(field.statuses) };
    return { ok: true, status: 200, json: async () => body };
  };

  installTestClock(field);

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
    motionRate: BlobScene.prototype.motionRate,
    installStateWake: BlobScene.prototype.installStateWake,
    installEnergySaver: BlobScene.prototype.installEnergySaver,
    // renderWorld() stand-in (as in freeze-135.test.js): poke, then apply.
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
    sceneRate: () => scene.motionRate(),
  });
  scene.idle.install({ events: field.events, resumeEvent: GAME_RESUME_EVENT });
  field.uninstallLifecycle = installMotionResumeLifecycle({
    getGame: () => ({ loop: field.loop, events: field.events }),
    host: field.host,
    documentTarget: field.documentTarget,
  });
  // Apply any existing pause before the very first request.
  scene.client = new StateClient({ pollIntervalMs: POLL_MS });
  scene.installEnergySaver(field.host, field.documentTarget);
  scene.client.start((state) => scene.renderWorld(toBlobWorld(state)), () => {});
  scene.installStateWake(field.host);
  field.scene = scene;
  field.frame = (delta) => {
    field.frames += 1;
    BlobScene.prototype.update.call(scene, 0, delta);
  };
  /// Wall time passes: a frame at each 60-Hz tick while the loop runs, and
  /// every armed interval fires when it is due.
  field.advance = async (ms) => {
    const steps = Math.round(ms / CLOCK_MS);
    for (let i = 0; i < steps; i += 1) {
      field.tickClock();
      for (const timer of [...field.intervals.values()]) {
        if (field.clock < timer.due) continue;
        timer.due += timer.ms;
        timer.callback();
        await settle();
      }
    }
  };
  field.positions = () => [...nodes.values()].map((view) => [view.container.x, view.container.y]);
  field.close = () => {
    scene.removeStateWake?.();
    scene.removeEnergySaver?.();
    scene.client.stop();
    scene.idle.dispose();
    field.uninstallLifecycle();
    globalThis.window = field.originalWindow;
    globalThis.fetch = field.originalFetch;
  };
  await settle(); // the first poll answers
  return field;
}

test("saver on, nothing looked at: 0 frames, 0 polls, 0 position writes over a 10-minute test window", async () => {
  // A working blob keeps an unpaused field animating forever (#135), so this
  // is the hardest case. The document is even left "visible": the pause
  // alone must hold the field still.
  const field = await makeField({ alpha: "working", beta: "available" });
  try {
    await field.advance(2_000);
    assert.equal(field.scene.idle.frameRate(), 30, "a working field animates while looked at");
    assert.ok(field.intervals.size === 1, "the poll interval is armed");

    field.host.dispatchEvent(paused(true));
    assert.equal(field.scene.idle.frameRate(), 0, "the pause stops the loop at once");
    assert.equal(field.intervals.size, 0, "and disarms the poll interval");
    const frames = field.frames;
    const writes = field.positionWrites;
    const fetches = field.fetches;
    const shown = field.positions();

    // Ten minutes in which everything that normally wakes the page happens.
    for (let minute = 0; minute < 10; minute += 1) {
      field.statuses.beta = minute % 2 ? "working" : "available";
      field.host.dispatchEvent(new Event(HOST_STATE_CHANGED_EVENT));
      field.host.dispatchEvent(new Event(HOST_MOTION_RESUME_EVENT));
      field.host.dispatchEvent(new Event("focus"));
      field.host.dispatchEvent(new Event("pageshow"));
      field.documentTarget.dispatchEvent(new Event("visibilitychange"));
      field.events.emit(GAME_RESUME_EVENT);
      await field.advance(60_000);
    }
    assert.equal(field.frames - frames, 0, "Blob World renders 0 frames while paused");
    assert.equal(field.positionWrites - writes, 0, "no blob moves");
    assert.equal(field.fetches - fetches, 0, "no /state request");
    assert.equal(field.intervals.size, 0, "no page timer is armed");
    assert.deepEqual(field.positions(), shown, "the last world stays on screen, frozen where it was");
    assert.equal(field.scene.nodes.size, 2, "no blob was dropped (no blank picture)");
  } finally {
    field.close();
  }
});

test("a hidden browser stops polling until it is visible and Energy saver is off, in either order", async () => {
  const field = await makeField({ alpha: "available" });
  const hide = (hidden) => {
    field.hidden = hidden;
    field.documentTarget.dispatchEvent(new Event("visibilitychange"));
  };
  const save = (on) => field.host.dispatchEvent(paused(on));
  try {
    for (const [first, second] of [[hide, save], [save, hide]]) {
      const before = field.fetches;
      first(true);
      assert.equal(field.intervals.size, 0);
      await field.advance(10_000);
      second(true);
      first(false);
      field.host.dispatchEvent(new Event(HOST_STATE_CHANGED_EVENT));
      await field.advance(10_000);
      assert.equal(field.fetches, before, "the other pause is still active");
      assert.equal(field.intervals.size, 0);
      second(false);
      await settle();
      assert.equal(field.fetches, before + 1, "exactly one immediate refresh on return");
      assert.equal(field.intervals.size, 1);
    }
  } finally {
    field.close();
  }
});

test("native visibility comes from the host, with a slower polling fallback", async () => {
  const field = await makeField({ alpha: "available" });
  try {
    globalThis.blobWorldNativeClock = field.host.blobWorldNativeClock = true;
    assert.equal(new StateClient().pollIntervalMs, 10_000);
    const before = field.fetches;
    field.hidden = true;
    field.documentTarget.dispatchEvent(new Event("visibilitychange"));
    field.host.dispatchEvent(new Event(HOST_STATE_CHANGED_EVENT));
    await settle();
    assert.equal(field.fetches, before + 1);
    field.host.dispatchEvent(paused(true));
    assert.equal(field.intervals.size, 0);
  } finally {
    delete globalThis.blobWorldNativeClock;
    field.close();
  }
  assert.equal(new StateClient().pollIntervalMs, POLL_MS);
});

test("the next look fetches at once, re-arms the poll and lets the field move again", async () => {
  const field = await makeField({ alpha: "available" });
  try {
    field.host.dispatchEvent(paused(true));
    field.statuses.alpha = "working";
    await field.advance(30_000);
    const fetches = field.fetches;
    assert.equal(field.scene.nodes.get("alpha").node.status, "available", "paused: the change waits");

    field.host.dispatchEvent(paused(false));
    await settle();
    assert.equal(field.fetches, fetches + 1, "resuming fetches /state at once");
    assert.equal(field.scene.nodes.get("alpha").node.status, "working", "and shows the change it missed");
    assert.equal(field.scene.idle.frameRate(), 60, "the field moves again");
    assert.equal(field.intervals.size, 1, "the poll interval is armed again");
    const frames = field.frames;
    await field.advance(1_000);
    assert.ok(field.frames - frames >= 55, `frames run (${field.frames - frames} in 1 s)`);
    await field.advance(POLL_MS * 2);
    assert.ok(field.fetches >= fetches + 3, "and the regular poll is back");
  } finally {
    field.close();
  }
});

test("a pause the host sent before the scene listened (its global) is honoured", async () => {
  const field = await makeField({ alpha: "working" }, { hostGlobal: true });
  try {
    assert.equal(field.scene.energyPaused, true);
    assert.equal(field.fetches, 0, "even the initial request waits");
    assert.equal(field.intervals.size, 0, "no poll interval while paused");
    const before = { frames: field.frames, fetches: field.fetches };
    field.host.dispatchEvent(new Event(HOST_MOTION_RESUME_EVENT));
    await field.advance(60_000);
    assert.equal(field.frames, before.frames, "no frame");
    assert.equal(field.fetches, before.fetches, "no poll");
  } finally {
    field.close();
  }
});

test("saver off (no pause ever sent): the page keeps today's poll and frames", async () => {
  const field = await makeField({ alpha: "working" });
  try {
    const before = { frames: field.frames, fetches: field.fetches };
    await field.advance(POLL_MS * 4 + 10);
    assert.ok(field.fetches - before.fetches >= 4, "polls every 1.5 s");
    assert.ok(field.frames - before.frames >= 179, "a working blob animates");
    assert.equal(hostEnergyPaused(null, {}), false, "a browser tab with no host is never paused");
  } finally {
    field.close();
  }
});

test("Swift and the page agree on the energy-saver event and global; the scene wires and unwires it", async () => {
  const repo = new URL("../../", import.meta.url);
  const read = (path) => readFile(new URL(path, repo), "utf8");
  const policy = await read("Sources/ClaudeVisualizerCore/BlobWorldRuntimePolicy.swift");
  assert.equal(policy.match(/public static let hostEnergySaverEvent = "([^"]+)"/)?.[1], HOST_ENERGY_SAVER_EVENT);
  assert.equal(policy.match(/public static let hostEnergySaverGlobal = "([^"]+)"/)?.[1], HOST_ENERGY_SAVER_GLOBAL);
  assert.match(policy, /new CustomEvent\('\\\(hostEnergySaverEvent\)', \{ detail: \{ paused: \\\(paused\) \} \}\)/);
  const scene = await read("visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js");
  assert.match(scene, /this\.installEnergySaver\(\);\s*this\.client\.start\(/);
  assert.match(scene, /stopRuntime\(\) \{\s*this\.removeStateWake\?\.\(\);\s*this\.removeEnergySaver\?\.\(\);/);
  const host = await read("visualizer/visualizer/ClaudeVisualizer/Views/BlobWorldView.swift");
  assert.match(host, /name: EnergySaverRules\.displayPauseChangedNotification/);
  assert.match(host, /BlobWorldRuntimePolicy\.hostEnergySaverScript\(paused: paused\)/);
});
