import { test } from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { readFile } from "node:fs/promises";
import { FrameGovernor, NATIVE_CLOCK, NATIVE_FRAME, SETTLE_MS } from "../../visualizer/visualizer/BlobWorldWeb/idle.js";
import {
  GAME_RESUME_EVENT,
} from "../../visualizer/visualizer/BlobWorldWeb/lifecycle.js";
import { CLOCK_MS, installTestClock } from "./frame-clock-fixture.js";

// Drive the real scene update and frame scheduler with a simulated clock.
globalThis.Phaser = { Scene: class {} };
const { BlobScene } = await import("../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js");


function makeWorld({ bodies = 6, native = false, reducedMotion = false } = {}) {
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
    reducedMotion,
    nodes,
    pendingDespawns: new Map(),
    despawningViews: new Map(),
    celebrating: false,
    syncNameTag() {},
    drawActiveDecor() {},
    clampedDragPoint: BlobScene.prototype.clampedDragPoint,
    motionBounds: BlobScene.prototype.motionBounds,
    motionRate: BlobScene.prototype.motionRate,
  };
  scene.idle = new FrameGovernor({
    getLoop: () => world.loop,
    host: world.host,
    documentTarget: world.documentTarget,
    now: () => world.clock,
    sceneRate: () => scene.motionRate(),
    onDemand: reducedMotion,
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

test("Reduced Motion draws one still frame per change, including when a worker is busy", () => {
  for (const native of [false, true]) {
    const world = makeWorld({ reducedMotion: true, native });
    const before = positions(world);
    world.scene.nodes.get("b0").node.status = "working";
    world.advance(10_000);
    assert.equal(world.frames, 1);
    if (native) assert.equal(world.host[NATIVE_FRAME](), 0);
    world.scene.idle.poke();
    world.scene.idle.poke();
    world.advance(5_000);
    assert.equal(world.frames, 2);
    world.scene.idle.setPaused(true);
    world.scene.idle.poke();
    world.advance(5_000);
    assert.equal(world.frames, 2);
    world.scene.idle.setPaused(false);
    world.advance(5_000);
    assert.equal(world.frames, 3);
    assert.deepEqual(positions(world), before);
  }
});

test("sleepers share three rasterised glyphs and keep their own visible sleep indicators", () => {
  const keys = new Set();
  const images = [];
  let destroyed = 0;
  const scene = {
    reducedMotion: true,
    add: {
      container: () => ({ add(image) { images.push(image); } }),
      image: (x, y, key) => ({
        key, setScale() { return this; }, setOrigin() { return this; },
        setAlpha(alpha) { this.alpha = alpha; return this; },
      }),
    },
    make: { text: () => ({ canvas: { width: 25, height: 28 }, destroy() { destroyed++; } }) },
    textures: {
      exists: (key) => keys.has(key),
      createCanvas(key) {
        keys.add(key);
        return { getContext: () => ({ drawImage() {} }), refresh() {} };
      },
    },
    tweens: { add: (config) => config },
  };
  for (let i = 0; i < 60; i++) {
    const stack = BlobScene.prototype.createSleepGlyphs.call(scene, 0, 0, 12);
    assert.deepEqual(stack.tweens.map(t => t.delay), [0, 800, 1600]);
  }
  assert.equal(keys.size, 3);
  assert.equal(destroyed, 3);
  assert.equal(new Set(images).size, 180);
  assert.ok(images.every(image => image.alpha === 1));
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
  for (let i = 0; i < 300; i += 1) {
    world.advance(200);
    assert.equal(world.host[NATIVE_FRAME](), 5);
  }
  assert.equal(world.frames, 300);

  world.host.dispatchEvent(new Event("pointerdown"));
  assert.equal(world.host[NATIVE_FRAME](), 60);
  world.scene.idle.setPaused(true);
  const paused = world.snapshot();
  assert.equal(world.host[NATIVE_FRAME](), 0);
  assert.deepEqual(world.snapshot(), paused);
  world.scene.idle.setPaused(false);
  assert.equal(world.host[NATIVE_FRAME](), 60);
  world.scene.idle.dispose();
  assert.equal(world.host[NATIVE_FRAME], undefined);
});

test("the lower desktop cadence preserves resting travel and wakes immediately", () => {
  const world = makeWorld({ native: true, bodies: 1 });
  world.hidden = true;
  world.clock += SETTLE_MS;
  const pulse = world.host[NATIVE_FRAME];
  assert.equal(pulse(), 5);
  world.scene.nodes.get("b0").motion.targetSpeed = Math.hypot(20, 14);
  const [[x, y]] = positions(world);
  for (let i = 0; i < 5; i++) {
    world.clock += 201;
    pulse();
  }
  const [[endX, endY]] = positions(world);
  assert.ok(Math.abs(endX - x - 20 * 1.005) < 1e-6);
  assert.ok(Math.abs(endY - y - 14 * 1.005) < 1e-6);
  world.host.dispatchEvent(new Event("pointerdown"));
  assert.equal(pulse(), 60);
  world.scene.idle.dispose();
});

test("an unfocused desktop can keep an all-asleep world moving overnight", () => {
  const world = makeWorld({ native: true });
  world.hidden = true;
  world.clock += SETTLE_MS;
  const pulse = world.host[NATIVE_FRAME];
  const rate = pulse();
  assert.ok(rate === 5);
  for (let hour = 1; hour <= 8; hour++) {
    const before = positions(world);
    const frames = world.frames;
    for (let i = 0; i < 3600 * rate; i++) {
      world.clock += 1000 / rate;
      pulse();
    }
    assert.equal(world.frames - frames, 3600 * rate);
    const after = positions(world);
    for (const [i, [x, y]] of after.entries()) {
      assert.ok(Number.isFinite(x) && Number.isFinite(y));
      assert.notDeepEqual([x, y], before[i], "each sleeper moves in hour " + hour);
    }
  }
  world.scene.nodes.get("b2").node.status = "working";
  assert.equal(pulse(), 30);
  world.scene.idle.dispose();
});

test("native watchdog leaves a responsive page in charge without double drawing", () => {
  const world = makeWorld({ native: true });
  world.advance(2000);
  const pulse = () => world.host[NATIVE_FRAME]();
  assert.equal(pulse(), 2);
  const before = world.frames;
  for (let i = 0; i < 120; i++) {
    world.advance(500);
    assert.equal(pulse(), 2);
  }
  assert.equal(world.frames - before, 300);
  world.scene.idle.setPaused(true);
  world.advance(2000);
  assert.equal(pulse(), 0);
  assert.equal(world.frames - before, 300);
  world.scene.idle.setPaused(false);
  assert.equal(pulse(), 2);
  world.advance(500);
  assert.equal(pulse(), 2);
  assert.equal(world.frames - before, 331);
});

test("a visible page losing its timers hands off and cancels the delayed frame", () => {
  const world = makeWorld({ native: true });
  world.advance(2000);
  const pulse = () => world.host[NATIVE_FRAME]();
  assert.equal(pulse(), 2);
  world.advance(500);
  assert.equal(pulse(), 2);
  world.clock += 500; // No browser callbacks in this half second.
  assert.equal(pulse(), 5);
  const before = world.frames;
  for (let i = 0; i < 40; i++) {
    world.advance(200);
    assert.equal(pulse(), 5);
  }
  assert.equal(world.frames - before, 40, "a late callback must not start another loop");
  world.hidden = true;
  world.documentTarget.dispatchEvent(new Event("visibilitychange"));
  world.advance(200);
  assert.equal(pulse(), 5);
  world.hidden = false;
  world.documentTarget.dispatchEvent(new Event("visibilitychange"));
  world.advance(200);
  assert.equal(pulse(), 2);
  world.advance(500);
  assert.equal(pulse(), 2);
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
  assert.match(scene, /idle\.js\?v=16bit-blob-85/);
});
