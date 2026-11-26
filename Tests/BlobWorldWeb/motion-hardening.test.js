import { test } from "node:test";
import assert from "node:assert/strict";
import { buildFloatField, stepFloatBodies } from "../../visualizer/visualizer/BlobWorldWeb/scenes/motion.js";
import { compactLayoutFor, crowdScaleFor } from "../../visualizer/visualizer/BlobWorldWeb/scenes/layout.js";

const world = { projects: [{ name: "test", parent: { id: "sleeper", label: "Long session name", status: "available", provider: "hermes" } }] };

test("non-finite viewport dimensions never create non-finite layout", () => {
  for (const value of [NaN, Infinity, -Infinity, undefined, 0, -1]) {
    const bounds = { width: value, height: value };
    const [body] = buildFloatField(world, bounds, { compact: true });
    for (const key of ["x", "y", "radius", "boundX", "boundY", "vx", "vy"]) assert.ok(Number.isFinite(body[key]), `${key}: ${value}`);
    assert.equal(compactLayoutFor("auto", bounds), true);
    assert.ok(Number.isFinite(crowdScaleFor([Infinity, NaN], bounds, Infinity)));
  }
});

test("an invalid body is repaired before it can poison neighbouring motion", () => {
  const bounds = { width: 488, height: 420 };
  const body = { id: "bad", x: NaN, y: Infinity, vx: Infinity, vy: NaN, radius: Infinity, boundX: NaN, boundY: Infinity, targetSpeed: 20 };
  const healthy = buildFloatField(world, bounds, { compact: true })[0];
  for (const dt of [NaN, Infinity, -Infinity, -1, 1 / 60]) stepFloatBodies([body, healthy], bounds, dt);
  for (const b of [body, healthy]) for (const key of ["x", "y", "vx", "vy", "radius", "boundX", "boundY"]) assert.ok(Number.isFinite(b[key]), key);
});

test("an oversized visual envelope stays centered in a tiny viewport, not offscreen", () => {
  for (const bounds of [{ width: 1, height: 1 }, { width: 30, height: 20 }]) {
    const [body] = buildFloatField(world, bounds, { compact: true });
    assert.equal(body.x, bounds.width / 2);
    assert.equal(body.y, bounds.height / 2);
    for (let frame = 0; frame < 120; frame++) stepFloatBodies([body], bounds, 1 / 60);
    assert.equal(body.x, bounds.width / 2);
    assert.equal(body.y, bounds.height / 2);
    assert.equal(body.vx, 0);
    assert.equal(body.vy, 0);
  }
});

test("a held blob is not relaunched or displaced by body collisions", () => {
  const held = { id: "held", x: 200, y: 200, vx: 0, vy: 0, radius: 20, targetSpeed: 50, pinned: true };
  const neighbour = { id: "moving", x: 235, y: 200, vx: -20, vy: 0, radius: 20 };
  stepFloatBodies([held, neighbour], { width: 488, height: 420 }, 1 / 60);
  assert.deepEqual([held.x, held.y, held.vx, held.vy], [200, 200, 0, 0]);
  assert.ok(neighbour.x >= 240 && neighbour.vx > 0, "only the neighbour yields to the held body");
});

test("0, 1, 120 and 200 bodies survive pane, detached, phone and tiny resizes", () => {
  for (const count of [0, 1, 120, 200]) {
    const world = { projects: Array.from({ length: count }, (_, i) => ({
      parent: { id: `body-${i}`, label: `session ${i}`, status: i % 3 ? "available" : "working", provider: ["claude", "hermes", "codex"][i % 3] },
    })) };
    let previous = new Map();
    for (const bounds of [{ width: 488, height: 420 }, { width: 1200, height: 800 },
      { width: 390, height: 640 }, { width: 80, height: 60 }, { width: 488, height: 420 }]) {
      const field = buildFloatField(world, bounds, { compact: compactLayoutFor("auto", bounds) });
      assert.equal(field.length, count);
      for (const body of field) {
        const old = previous.get(body.id);
        if (old) Object.assign(body, { x: old.x, y: old.y, vx: old.vx, vy: old.vy });
      }
      for (let frame = 0; frame < 120; frame++) stepFloatBodies(field, bounds, 1 / 60);
      for (const body of field) {
        assert.ok([body.x, body.y, body.vx, body.vy].every(Number.isFinite));
        const bx = Math.min(body.boundX, bounds.width / 2);
        const by = Math.min(body.boundY, bounds.height / 2);
        assert.ok(body.x >= bx && body.x <= bounds.width - bx);
        assert.ok(body.y >= by && body.y <= bounds.height - by);
      }
      previous = new Map(field.map((b) => [b.id, b]));
    }
  }
});

test("a stopped sleeping blob recovers its resting motion after the window grows", () => {
  const [body] = buildFloatField(world, { width: 1, height: 1 }, { compact: true });
  stepFloatBodies([body], { width: 1, height: 1 }, 1 / 60);
  assert.equal(Math.hypot(body.vx, body.vy), 0);
  for (let i = 0; i < 120; i++) stepFloatBodies([body], { width: 488, height: 420 }, 1 / 60);
  assert.ok(Math.hypot(body.vx, body.vy) > 5);
});
