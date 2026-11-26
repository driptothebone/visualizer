import { test } from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { readFile } from "node:fs/promises";
import { FrameGovernor, SETTLE_MS } from "../../visualizer/visualizer/BlobWorldWeb/idle.js";
import {
  GAME_RESUME_EVENT,
  HOST_MOTION_RESUME_EVENT,
  installMotionResumeLifecycle,
} from "../../visualizer/visualizer/BlobWorldWeb/lifecycle.js";

// #127: Blob World runs no frames while nothing changes. These tests drive the
// REAL BlobScene.update() and FrameGovernor against a fake 60-Hz Phaser loop
// and count frames and blob position writes.
globalThis.Phaser = { Scene: class {} };
const { BlobScene } = await import("../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js");

const FRAME_MS = 1000 / 60;

/// A 60-Hz Phaser loop stand-in: frames run only while `running`, wake() runs
/// one frame synchronously (as Phaser's does), sleep() stops them.
function makeWorld({ bodies = 6 } = {}) {
  const world = {
    clock: 1_000,
    hidden: false,
    frames: 0,
    positionWrites: 0,
    wakes: 0,
    sleeps: 0,
  };
  world.documentTarget = new EventTarget();
  Object.defineProperties(world.documentTarget, {
    hidden: { get: () => world.hidden },
    visibilityState: { get: () => (world.hidden ? "hidden" : "visible") },
  });
  world.host = new EventTarget();
  world.events = new EventEmitter();
  world.loop = {
    running: true,
    focus() {},
    sleep() { if (!this.running) return; this.running = false; world.sleeps += 1; },
    wake() {
      if (this.running) return;
      this.running = true;
      world.wakes += 1;
      world.frame(); // Phaser's wake() ticks once immediately
    },
  };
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
  world.frame = () => {
    world.frames += 1;
    BlobScene.prototype.update.call(scene, 0, FRAME_MS);
  };
  /// Advance wall time; a frame runs at each 60-Hz tick only while awake.
  world.advance = (ms) => {
    const steps = Math.round(ms / FRAME_MS);
    for (let i = 0; i < steps; i += 1) {
      world.clock += FRAME_MS;
      if (world.loop.running) world.frame();
    }
  };
  world.snapshot = () => ({ frames: world.frames, writes: world.positionWrites });
  scene.idle.poke(); // the first draw, as create() does
  return world;
}

function positions(world) {
  return [...world.scene.nodes.values()].map((view) => [view.container.x, view.container.y]);
}

test("unchanged world: frames and position writes stop after the settle window and stay at zero for a simulated minute", () => {
  const world = makeWorld();
  world.advance(SETTLE_MS + 1_000);
  assert.equal(world.loop.running, false, "the loop is asleep once the world has been quiet");
  assert.ok(world.frames > 0, "the settle window itself still animates");

  const before = world.snapshot();
  const resting = positions(world);
  world.advance(60_000);
  const after = world.snapshot();
  assert.equal(after.frames - before.frames, 0, "zero frames per simulated minute once settled");
  assert.equal(after.writes - before.writes, 0, "zero blob position writes per simulated minute once settled");
  assert.deepEqual(positions(world), resting, "a settled field does not drift");
  // The baseline this replaces: 60 Hz forever = 3,600 frames per minute.
  assert.ok(world.frames < 700, `settle window is bounded (${world.frames} frames)`);
});

test("the blobs finish their current movement first: frames run for the whole settle window", () => {
  const world = makeWorld();
  const start = positions(world);
  world.advance(SETTLE_MS - 500);
  assert.equal(world.loop.running, true, "still animating inside the settle window");
  assert.notDeepEqual(positions(world), start, "blobs move while settling");
});

test("a live change (new world) wakes the sleeping loop and animates, then settles again", () => {
  const world = makeWorld();
  world.advance(SETTLE_MS + 1_000);
  assert.equal(world.loop.running, false);
  const asleep = world.snapshot();

  // renderWorld() does this on every changed world: add the new blob, then poke.
  const arrived = positions(world);
  // An idle newcomer: a working one keeps the loop awake while it works
  // (#135, freeze-135.test.js), so it would never settle here.
  world.scene.nodes.set("new", {
    node: { status: "available" },
    motion: { id: "new", x: 700, y: 500, vx: -40, vy: -30, targetSpeed: 40, radius: 20, boundX: 20, boundY: 20 },
    container: { x: 700, y: 500, setPosition(x, y) { this.x = x; this.y = y; world.positionWrites += 1; } },
  });
  world.scene.idle.poke();
  assert.equal(world.loop.running, true, "a changed world resumes frames at once");
  world.advance(3_000);
  const moved = world.scene.nodes.get("new").container;
  assert.ok(moved.x < 700 && moved.y < 500, "the new blob animates to its new position");
  assert.notDeepEqual(positions(world).slice(0, arrived.length), arrived, "existing blobs animate again too");
  assert.ok(world.snapshot().frames > asleep.frames);

  world.advance(SETTLE_MS + 1_000);
  assert.equal(world.loop.running, false, "and it settles back to sleep");
  const settled = world.snapshot();
  world.advance(60_000);
  assert.deepEqual(world.snapshot(), settled);
});

test("pointer, wheel, touch and resize each resume frames; each then settles", () => {
  for (const name of ["pointermove", "pointerdown", "wheel", "touchstart", "resize"]) {
    const world = makeWorld();
    world.advance(SETTLE_MS + 1_000);
    assert.equal(world.loop.running, false, `${name}: asleep before the interaction`);
    const before = world.snapshot();
    world.host.dispatchEvent(new Event(name));
    assert.equal(world.loop.running, true, `${name}: resumes frames`);
    world.advance(1_000);
    assert.ok(world.snapshot().frames > before.frames, `${name}: frames run`);
    assert.ok(world.snapshot().writes > before.writes, `${name}: blobs move again`);
    world.advance(SETTLE_MS + 1_000);
    assert.equal(world.loop.running, false, `${name}: settles back to sleep`);
  }
});

test("continuous interaction keeps frames running and the settle window starts after it ends", () => {
  const world = makeWorld();
  world.advance(SETTLE_MS + 1_000);
  for (let second = 0; second < 30; second += 1) {
    world.host.dispatchEvent(new Event("pointermove"));
    world.advance(1_000);
    assert.equal(world.loop.running, true, `still awake ${second + 1}s into a gesture`);
  }
  world.advance(SETTLE_MS - 1_000);
  assert.equal(world.loop.running, true);
  world.advance(2_000);
  assert.equal(world.loop.running, false);
});

test("a held blob keeps the loop awake until it is dropped", () => {
  const world = makeWorld();
  const held = world.scene.nodes.get("b0");
  held.dragging = true;
  held.dragTarget = { x: 300, y: 300 };
  world.advance(SETTLE_MS * 3);
  assert.equal(world.loop.running, true, "a drag is never put to sleep under the pointer");
  held.dragging = false;
  held.dragTarget = null;
  world.advance(SETTLE_MS + 1_000);
  assert.equal(world.loop.running, false);
});

test("despawn and celebration in flight keep frames running until they finish", () => {
  const world = makeWorld();
  world.scene.despawningViews.set("gone", {});
  world.advance(SETTLE_MS * 2);
  assert.equal(world.loop.running, true);
  world.scene.despawningViews.clear();
  world.scene.celebrating = true;
  world.advance(SETTLE_MS * 2);
  assert.equal(world.loop.running, true);
  world.scene.celebrating = false;
  world.advance(SETTLE_MS + 1_000);
  assert.equal(world.loop.running, false);
});

test("hidden page: no frames at all, interaction and changes do not wake it, visible resumes", () => {
  const world = makeWorld();
  world.hidden = true;
  world.documentTarget.dispatchEvent(new Event("visibilitychange"));
  assert.equal(world.loop.running, false, "hiding puts the loop to sleep immediately");

  const before = world.snapshot();
  world.advance(60_000);
  world.host.dispatchEvent(new Event("pointermove"));
  world.host.dispatchEvent(new Event("wheel"));
  world.scene.idle.poke(); // a changed world arrives while hidden
  world.events.emit(GAME_RESUME_EVENT);
  world.advance(60_000);
  assert.deepEqual(world.snapshot(), before, "zero frames and position writes while hidden");
  assert.equal(world.loop.running, false);

  world.hidden = false;
  world.documentTarget.dispatchEvent(new Event("visibilitychange"));
  assert.equal(world.loop.running, true, "becoming visible resumes frames");
  world.advance(1_000);
  assert.ok(world.snapshot().frames > before.frames);
  world.advance(SETTLE_MS + 1_000);
  assert.equal(world.loop.running, false, "and it settles again");
});

test("a frame that finds the page hidden puts the loop to sleep", () => {
  const world = makeWorld();
  world.hidden = true; // no visibilitychange delivered
  world.advance(FRAME_MS * 2);
  assert.equal(world.loop.running, false);
});

test("host resume: the hold is in place before the first frame, so it does not re-sleep at once", () => {
  const world = makeWorld();
  const uninstall = installMotionResumeLifecycle({
    getGame: () => ({ loop: world.loop, events: world.events }),
    host: world.host,
    documentTarget: world.documentTarget,
  });
  world.advance(SETTLE_MS + 1_000);
  assert.equal(world.loop.running, false);
  world.host.dispatchEvent(new Event(HOST_MOTION_RESUME_EVENT));
  assert.equal(world.loop.running, true, "the host's visible signal resumes a sleeping field");
  world.advance(2_000);
  assert.equal(world.loop.running, true);
  world.advance(SETTLE_MS + 1_000);
  assert.equal(world.loop.running, false);

  // Hidden: a host/focus/pageshow resume must not run a frame.
  world.hidden = true;
  const before = world.snapshot();
  world.host.dispatchEvent(new Event(HOST_MOTION_RESUME_EVENT));
  world.host.dispatchEvent(new Event("focus"));
  world.host.dispatchEvent(new Event("pageshow"));
  assert.deepEqual(world.snapshot(), before);
  assert.equal(world.loop.running, false);
  uninstall();
});

test("dispose removes every listener", () => {
  const world = makeWorld();
  world.advance(SETTLE_MS + 1_000);
  world.scene.idle.dispose();
  world.host.dispatchEvent(new Event("pointermove"));
  world.events.emit(GAME_RESUME_EVENT);
  assert.equal(world.loop.running, false);
  assert.equal(world.events.listenerCount(GAME_RESUME_EVENT), 0);
});

test("scene wiring: governor created in create(), poked by renderWorld and the milestone, ticked by update(), no fps cap", async () => {
  const root = new URL("../../visualizer/visualizer/BlobWorldWeb/", import.meta.url);
  const scene = await readFile(new URL("scenes/BlobScene.js", root), "utf8");
  const main = await readFile(new URL("main.js", root), "utf8");
  assert.match(scene, /create\(\) \{[\s\S]*?this\.idle = new FrameGovernor\(/);
  assert.match(scene, /renderWorld\(rawWorld, diff, options = \{\}\) \{\s*(?:\/\/[^\n]*\n\s*)*this\.idle\?\.poke\(\);/);
  assert.match(scene, /playMilestone\(layout\) \{\s*this\.celebrating = true;\s*this\.idle\?\.poke\(/);
  assert.match(scene, /\n    this\.idle\?\.tick\(\);\n  \}\n\n  \/\/\/ Keeps a name/);
  assert.match(scene, /stopRuntime\(\) \{[\s\S]*?this\.idle\?\.dispose\(\)/);
  assert.doesNotMatch(main, /fps\s*:|forceSetTimeOut|setLimit|hasFpsLimit/, "no fps cap stands in for sleeping");
});

test("idle.js ships: bundle allowlist, Xcode membership and cache buster", async () => {
  const repo = new URL("../../", import.meta.url);
  const http = await readFile(new URL("Sources/ClaudeVisualizerCore/DashboardLocalHTTP.swift", repo), "utf8");
  assert.match(http, /"idle\.js"/);
  const pbx = await readFile(new URL("visualizer/visualizer.xcodeproj/project.pbxproj", repo), "utf8");
  assert.match(pbx, /BlobWorldWeb\/idle\.js,/);
  const scene = await readFile(new URL("visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js", repo), "utf8");
  assert.match(scene, /idle\.js\?v=16bit-blob-77/);
});
