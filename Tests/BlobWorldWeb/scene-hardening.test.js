import { test } from "node:test";
import assert from "node:assert/strict";
// Exercise actual scene methods without booting a renderer.
globalThis.Phaser = { Scene: class {} };
const { BlobScene } = await import("../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js");

test("hover title refreshes from live metadata and clears for privacy or despawn", () => {
  const view = { node: { tooltip: "Private title" } };
  const scene = { game: { canvas: { title: "" } }, hoveredBlobID: "delta-5", hideNames: false,
    nodes: new Map([["delta-5", view]]), motionBounds: () => ({ width: 800, height: 600 }) };
  const tick = () => BlobScene.prototype.update.call(scene, 0, 1000 / 60);
  tick();
  assert.equal(scene.game.canvas.title, "Private title");
  view.node.tooltip = null;
  tick();
  assert.equal(scene.game.canvas.title, "", "incoming redacted metadata clears a hovered title immediately");
  view.node.tooltip = "Updated title";
  scene.hideNames = true;
  tick();
  assert.equal(scene.game.canvas.title, "", "Hide names also hides title tooltips");
  scene.hideNames = false;
  tick();
  assert.equal(scene.game.canvas.title, "Updated title");
  scene.nodes.clear();
  tick();
  assert.equal(scene.game.canvas.title, "", "a departed conversation leaves no stale title");
});

test("dragging uses the solver's centered fallback for an undersized window", () => {
  const view = { motion: { radius: 20, boundX: 80, boundY: 60 } };
  const scene = { scale: { width: 30, height: 20 }, motionBounds: BlobScene.prototype.motionBounds };
  assert.deepEqual(BlobScene.prototype.clampedDragPoint.call(scene, view, Infinity, NaN), { x: 15, y: 10 });
});

test("resizing while held re-clamps the drag target before the scene re-pins it", () => {
  const view = { dragging: true, dragTarget: { x: 400, y: 350 }, node: { status: "available" },
    motion: { id: "held", x: 400, y: 350, vx: 0, vy: 0, radius: 20, boundX: 40, boundY: 50 },
    container: { x: 400, y: 350, setPosition(x, y) { this.x = x; this.y = y; } } };
  const scene = { nodes: new Map([["held", view]]), scale: { width: 200, height: 150 },
    syncNameTag() {}, motionBounds: BlobScene.prototype.motionBounds, clampedDragPoint: BlobScene.prototype.clampedDragPoint };
  BlobScene.prototype.update.call(scene, 0, 1000 / 60);
  assert.deepEqual(view.dragTarget, { x: 160, y: 100 });
  assert.deepEqual([view.container.x, view.container.y], [160, 100]);
});

test("shrinking a detached window preserves relative positions instead of packing the bottom wall", () => {
  const view = { motion: { x: 400, y: 600 }, container: { setPosition(x, y) { this.x = x; this.y = y; } } };
  const scene = { scale: { width: 800, height: 800, on(_name, fn) { this.resize = fn; } },
    nodes: new Map([["body", view]]), motionBounds: BlobScene.prototype.motionBounds,
    drawBackdrop() {}, renderWorld() {} };
  BlobScene.prototype.installResizeHandler.call(scene);
  scene.scale.width = 200; scene.scale.height = 200;
  scene.scale.resize();
  assert.deepEqual([view.motion.x, view.motion.y], [100, 150]);
  assert.deepEqual([view.container.x, view.container.y], [100, 150]);
});
