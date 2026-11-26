// Metric tests for scenes/layout.js. Run with: node --test Tests/BlobWorldWeb/*.test.js
//
// layout.js used to own a full grid layout (computeLayout); the scene moved to
// motion.js buildFloatField and the dead path was retired (F-093), so only the
// live render metrics are guarded here. The layout-vs-bounds sync invariants
// live in motion.test.js, asserted against the live path.

import { test } from "node:test";
import assert from "node:assert/strict";
import {
  labelGapFor,
  truncateLabel,
  workDecorationGeometryFor,
} from "../../visualizer/visualizer/BlobWorldWeb/scenes/layout.js";

test("labelGapFor keeps compact worker labels inside their reserved band", () => {
  assert.equal(labelGapFor("parent", true), 6);
  assert.equal(labelGapFor("helper", true), 6);
  assert.equal(labelGapFor("worker", true), 4);
  assert.equal(labelGapFor("worker", false), 10);
});

test("workDecorationGeometryFor declares maxima covering the pulsed monitor", () => {
  // The work badge pulses to 1.04 with a -3px lift (motion.js
  // WORK_BADGE_PULSE_SCALE / the workTween's y offset). maxRight/maxBottom are
  // what layout consumers charge for the badge, so they must cover the drawn
  // static extents under that pulse at every scale the scene renders
  // (compact 2-4, desktop 3-6, guardian 8).
  for (const compact of [false, true]) {
    for (const scale of [2, 3, 4, 6, 8]) {
      const geometry = workDecorationGeometryFor(scale, compact);
      const context = `scale=${scale} compact=${compact}`;
      assert.ok(geometry.unit >= (compact ? 1 : 2), `${context}: unit keeps its minimum pixel size`);
      assert.equal(geometry.width, 12 * geometry.unit, `${context}: monitor is 12 units wide`);
      assert.equal(geometry.height, 9 * geometry.unit, `${context}: monitor is 9 units tall`);
      const staticRight = geometry.x + geometry.unit + geometry.width;
      const staticBottom = geometry.y + geometry.height + 4 * geometry.unit;
      assert.ok(geometry.maxRight >= staticRight * 1.04,
        `${context}: pulsed right edge stays inside the declared maximum`);
      assert.ok(geometry.maxBottom >= -3 + staticBottom * 1.04,
        `${context}: lifted + pulsed bottom edge stays inside the declared maximum`);
    }
  }
});

test("truncateLabel keeps the ordinal that tells siblings apart", () => {
  assert.equal(truncateLabel("visualizer A1", 12), "visuali.. A1");
  assert.equal(truncateLabel("visualizer A1", 10), "visua.. A1");
  assert.equal(truncateLabel("visualizer A2", 10), "visua.. A2");
  assert.equal(truncateLabel("P01 W12", 10), "P01 W12");
  assert.equal(truncateLabel("demo_app_M5", 10), "demo_.._M5");
  assert.equal(truncateLabel("Run the full audit", 10), "Run the...");
  assert.equal(truncateLabel("short", 10), "short");
  for (const [label, max] of [["visualizer A2", 10], ["abcdefghijklmnop", 12], ["x y 7", 4]]) {
    assert.ok(truncateLabel(label, max).length <= max, `${label} fits ${max}`);
  }
});
