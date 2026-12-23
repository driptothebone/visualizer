import { test } from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { readFile } from "node:fs/promises";
import { FrameGovernor, NATIVE_CLOCK, NATIVE_FRAME, NATIVE_IDLE_FPS, NATIVE_VISIBLE, NATIVE_VISIBILITY_EVENT, SETTLE_MS } from "../../visualizer/visualizer/BlobWorldWeb/idle.js";
import {
  GAME_RESUME_EVENT,
} from "../../visualizer/visualizer/BlobWorldWeb/lifecycle.js";
import { CLOCK_MS, installTestClock } from "./frame-clock-fixture.js";

// Drive the real scene update and frame scheduler with a simulated clock.
globalThis.Phaser = { Scene: class {} };
const { BlobScene } = await import("../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js");


function makeWorld({ bodies = 6, native = false } = {}) {
  const world = {
    clock: 1_000,
    hidden: false,
    frames: 0,
    positionWrites: 0,

  };
  world.documentTarget = new EventTarget();
  Object.defineProperties(world.documentTarget, {
    hidden: { get: () => world.hidden },
    visibilityState: { get: () => (world.hidden ? "hidden" : "visible") },
  });
  world.host = new EventTarget();
  world.host[NATIVE_CLOCK] = native;
  world.events = new EventEmitter();
  world.loop = { sleep() {} };
  installTestClock(world);

  const nodes = new Map();
  for (let i = 0; i < bodies; i += 1) {
    const view = {
      node: { status: "available" },
      motion: { id: `b${i}`, x: 100 + i * 80, y: 120 + i * 40, vx: 20 + i, vy: 14 - i, targetSpeed: 20 + i,
                radius: 20, boundX: 20, boundY: 20 },
      container: {
        x: 100 + i * 80, y: 120 + i * 40,
        setPosition(x, y) { this.x = x; this.y = y; world.positionWrites += 1; },
      },
    };
    nodes.set(`b${i}`, view);
  }
  const scene = {
    game: { loop: world.loop, events: world.events },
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
  };
  scene.idle = new FrameGovernor({
    getLoop: () => world.loop,
    host: world.host,
    documentTarget: world.documentTarget,
    now: () => world.clock,
    isBusy: () => scene.isMotionBusy(),
  });
  scene.idle.install({ events: world.events, resumeEvent: GAME_RESUME_EVENT });
  world.scene = scene;
  world.frame = (delta) => {
    world.frames += 1;
    BlobScene.prototype.update.call(scene, 0, delta);
  };
  /// Advance wall time; a frame runs at each 60-Hz tick only while awake.
  world.advance = (ms) => {
    const steps = Math.round(ms / CLOCK_MS);
    for (let i = 0; i < steps; i += 1) {
      world.tickClock();
    }
  };
  world.snapshot = () => ({ frames: world.frames, writes: world.positionWrites });
  scene.idle.poke(); // the first draw, as create() does
  return world;
}

function positions(world) {
  return [...world.scene.nodes.values()].map((view) => [view.container.x, view.container.y]);
}

test("all asleep: 480 frames in a minute and continuous drift", () => {
  const world = makeWorld();
  world.advance(SETTLE_MS + 1_000);
  const before = world.snapshot();
  const resting = positions(world);
  world.advance(60_000);
  assert.equal(world.frames - before.frames, 480);
  assert.equal(world.positionWrites - before.writes, 480 * 6);
  assert.notDeepEqual(positions(world), resting);
});

test("interaction draws at full rate, then returns to 8 fps", () => {
  const world = makeWorld();
  world.advance(SETTLE_MS + 1_000);
  for (const name of ["pointermove", "pointerdown", "wheel", "touchstart", "resize"]) {
    const before = world.frames;
    world.host.dispatchEvent(new Event(name));
    world.advance(500);
    assert.equal(world.frames - before, 30, name);
    world.advance(SETTLE_MS);
    const settled = world.frames;
    world.advance(1_000);
    assert.equal(world.frames - settled, 8, name);
  }
});

test("dragging, despawn and celebration each keep full-rate frames", () => {
  const world = makeWorld();
  const view = world.scene.nodes.get("b0");
  for (const busy of [
    (on) => { view.dragging = on; },
    (on) => { world.scene.celebrating = on; },
    (on) => {
      if (on) world.scene.despawningViews.set("old", {});
      else world.scene.despawningViews.clear();
    },
  ]) {
    busy(true);
    world.advance(1_000);
    const before = world.frames;
    world.advance(1_000);
    assert.equal(world.frames - before, 60);
    busy(false);
    world.advance(1_000);
    const settled = world.frames;
    world.advance(1_000);
    assert.equal(world.frames - settled, 8);
  }
});

test("a hidden browser page draws nothing, then resumes when visible", () => {
  const world = makeWorld();
  world.hidden = true;
  world.documentTarget.dispatchEvent(new Event("visibilitychange"));
  const before = world.snapshot();
  world.host.dispatchEvent(new Event("pointermove"));
  world.scene.idle.poke();
  world.advance(60_000);
  assert.deepEqual(world.snapshot(), before);

  world.hidden = false;
  world.documentTarget.dispatchEvent(new Event("visibilitychange"));
  world.advance(1_000);
  assert.equal(world.frames - before.frames, 8);
});

test("native frames work without browser callbacks or focus and respect Energy saver", () => {
  const world = makeWorld({ native: true });
  world.hidden = true; // WebKit may mark the document hidden despite native visibility.
  world.advance(30_000);
  assert.equal(world.frames, 0);
  world.host[NATIVE_VISIBLE] = true;
  world.host.dispatchEvent(new Event(NATIVE_VISIBILITY_EVENT));
  world.clock += 500; // WebKit delivered no waiting JS callback.
  assert.equal(world.host[NATIVE_FRAME](), NATIVE_IDLE_FPS);
  for (let i = 1; i < 450; i += 1) {
    world.advance(1000 / NATIVE_IDLE_FPS);
    assert.equal(world.host[NATIVE_FRAME](), NATIVE_IDLE_FPS);
  }
  assert.equal(world.frames, 450);

  world.host.dispatchEvent(new Event("pointerdown"));
  assert.equal(world.host[NATIVE_FRAME](), 60);
  world.scene.idle.setPaused(true);
  const paused = world.snapshot();
  assert.equal(world.host[NATIVE_FRAME](), 0);
  assert.deepEqual(world.snapshot(), paused);
  world.scene.idle.setPaused(false);
  assert.equal(world.host[NATIVE_FRAME](), 60);
  world.host[NATIVE_VISIBLE] = false;
  world.host.dispatchEvent(new Event(NATIVE_VISIBILITY_EVENT));
  assert.equal(world.host[NATIVE_FRAME](), 0);
  world.scene.idle.dispose();
  assert.equal(world.host[NATIVE_FRAME], undefined);
});

test("healthy native views use the page clock and resume it after visibility changes", () => {
  const world = makeWorld({ native: true });
  world.host[NATIVE_VISIBLE] = true;
  world.host.dispatchEvent(new Event(NATIVE_VISIBILITY_EVENT));
  world.advance(2_000);
  assert.equal(world.frames, 15);
  assert.equal(world.host[NATIVE_FRAME](), 0, "the watchdog leaves the working scheduler alone");

  world.host[NATIVE_VISIBLE] = false;
  world.host.dispatchEvent(new Event(NATIVE_VISIBILITY_EVENT));
  world.advance(2_000);
  assert.equal(world.frames, 15);
  world.host[NATIVE_VISIBLE] = true;
  world.host.dispatchEvent(new Event(NATIVE_VISIBILITY_EVENT));
  world.advance(2_000);
  assert.equal(world.frames, 30);
});

test("dispose cancels a pending browser frame and removes all listeners", () => {
  const world = makeWorld();
  world.scene.idle.dispose();
  world.host.dispatchEvent(new Event("pointermove"));
  world.events.emit(GAME_RESUME_EVENT);
  world.advance(1_000);
  assert.equal(world.frames, 0);
  assert.equal(world.events.listenerCount(GAME_RESUME_EVENT), 0);
});

test("idle.js ships: bundle allowlist, Xcode membership and cache buster", async () => {
  const repo = new URL("../../", import.meta.url);
  const http = await readFile(new URL("Sources/ClaudeVisualizerCore/DashboardLocalHTTP.swift", repo), "utf8");
  assert.match(http, /"idle\.js"/);
  const pbx = await readFile(new URL("visualizer/visualizer.xcodeproj/project.pbxproj", repo), "utf8");
  assert.match(pbx, /BlobWorldWeb\/idle\.js,/);
  const scene = await readFile(new URL("visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js", repo), "utf8");
  assert.match(scene, /idle\.js\?v=16bit-blob-86/);
});
