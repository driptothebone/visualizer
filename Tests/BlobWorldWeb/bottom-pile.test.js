import { test } from "node:test";
import assert from "node:assert/strict";
import { buildFloatField, stepFloatBodies } from "../../visualizer/visualizer/BlobWorldWeb/scenes/motion.js";

const PANE = { width: 488, height: 420 };
const FRAME = 1 / 60;

// Synthetic owner-sized crowd: four Hermes, five Claude, nine small helpers.
// No private session identifiers or captured state.
export function ownerCrowd(allAsleep = false) {
  return { projects: Array.from({ length: 9 }, (_, i) => ({
    name: `project-${i}`,
    parent: { id: `root-${i}`, label: i < 4 ? "Hermes session" : "Claude session",
      provider: i < 4 ? "hermes" : "claude", status: !allAsleep && i < 3 ? "working" : "available" },
    looseWorkers: [{ id: `helper-${i}`, label: "helper", provider: i < 4 ? "hermes" : "claude",
      status: allAsleep ? "available" : "working" }],
  })) };
}

function distribution(field, seconds = 600) {
  const roots = field.filter((body) => body.role === "parent");
  let meanY = 0, bottomShare = 0, samples = 0;
  const thirds = [0, 0, 0];
  const tracks = field.map(() => ({ minX: Infinity, maxX: -Infinity, minY: Infinity, maxY: -Infinity, last: null, still: 0, longestStill: 0 }));
  let pileRun = 0, longestPileRun = 0;
  let maxSpeed = 0;
  let speedSum = 0;
  for (let frame = 0; frame < seconds * 60; frame++) {
    stepFloatBodies(field, PANE, FRAME);
    if (frame <= 120 * 60 || frame % 60) continue;
    field.forEach((body, i) => {
      assert.ok([body.x, body.y, body.vx, body.vy].every(Number.isFinite));
      const speed = Math.hypot(body.vx, body.vy);
      maxSpeed = Math.max(maxSpeed, speed);
      speedSum += speed;
      tracks[i].minY = Math.min(tracks[i].minY, body.y);
      tracks[i].maxY = Math.max(tracks[i].maxY, body.y);
      tracks[i].minX = Math.min(tracks[i].minX, body.x);
      tracks[i].maxX = Math.max(tracks[i].maxX, body.x);
      const last = tracks[i].last;
      tracks[i].still = last && Math.hypot(body.x - last.x, body.y - last.y) < 3 ? tracks[i].still + 1 : 0;
      tracks[i].longestStill = Math.max(tracks[i].longestStill, tracks[i].still);
      tracks[i].last = { x: body.x, y: body.y };
    });
    pileRun = roots.filter((b) => b.y > PANE.height * 0.75).length >= 5 ? pileRun + 1 : 0;
    longestPileRun = Math.max(longestPileRun, pileRun);
    for (const body of roots) {
      const y = body.y / PANE.height;
      meanY += y;
      bottomShare += Number(y > 0.75);
      thirds[Math.min(2, Math.floor(y * 3))]++;
      samples++;
    }
  }
  return { meanY: meanY / samples, bottomShare: bottomShare / samples, thirds: thirds.map((n) => n / samples),
    maxSpeed, meanSpeed: speedSum / (samples * field.length / roots.length),
    minTravelSpan: Math.min(...tracks.map((t) => Math.hypot(t.maxX - t.minX, t.maxY - t.minY))),
    longestStill: Math.max(...tracks.map((t) => t.longestStill)), longestPileRun };
}

for (const asleep of [false, true]) {
  test(`one simulated hour: ${asleep ? "all asleep" : "mixed awake/asleep"} stays spread, calm and unstuck`, () => {
    const stats = distribution(buildFloatField(ownerCrowd(asleep), PANE, { compact: true }), 3600);
    console.log(`one hour (${asleep ? "asleep" : "mixed"}):`, JSON.stringify(stats));
    assert.ok(stats.meanY > 0.4 && stats.meanY < 0.6);
    assert.ok(stats.bottomShare < 0.35);
    assert.ok(stats.thirds.every((share) => share > 0.2 && share < 0.45));
    // A wide named crowd can form moving rows: requiring every body to swap
    // rows tests mixing, not sticking. Check travel AND sustained stillness,
    // and measure the owner's symptom (a majority piled in the bottom quarter).
    assert.ok(stats.minTravelSpan > 100, "every blob travels more than a body diameter, rather than sticking in a corner");
    assert.ok(stats.longestStill < 30, "no blob shakes in place for half a minute");
    assert.ok(stats.longestPileRun < 60, "no bottom-majority pile persists for a minute");
    assert.ok(stats.maxSpeed < 150 && stats.meanSpeed > 5, "no energy explosion or collapse");
  });
}

test("Hide names preserves full-area motion without invisible label keep-outs", () => {
  const field = buildFloatField(ownerCrowd(), PANE, { compact: true, hideNames: true });
  assert.ok(field.every((body) => !body.nameShown && body.labelHalfWidth === 0));
  const stats = distribution(field);
  assert.ok(stats.meanY > 0.4 && stats.meanY < 0.6 && stats.bottomShare < 0.35);
});

test("a shown name is a label, not a body: shapes pass under it untouched (owner 2026-10-05)", () => {
  const owner = { id: "owner", x: 200, y: 150, vx: 0, vy: 0, radius: 32,
    boundX: 80, boundY: 60, labelHalfWidth: 73, labelTop: 35, labelBottom: 51, nameKeepOut: true };
  // The helper sits inside the owner's name box, well clear of its body.
  const helper = { id: "helper", x: 260, y: 192, vx: -40, vy: 0, radius: 8, boundX: 12, boundY: 12,
    inkHalfWidth: 8, inkTop: -8, inkBottom: 14 };
  stepFloatBodies([owner, helper], PANE, FRAME);
  assert.equal(owner.vx, 0, "the name did not bump its owner");
  assert.equal(owner.vy, 0);
  assert.ok(helper.vx < 0, "the helper kept moving through the name");
});

test("nine named sessions and nine helpers do not persistently pile along the bottom", () => {
  const field = buildFloatField(ownerCrowd(), PANE, { compact: true });
  assert.equal(field.length, 18);
  assert.ok(field.filter((b) => b.role === "parent").every((b) => b.nameShown && b.nameKeepOut));
  const stats = distribution(field);
  console.log("owner-sized crowd, seconds 120–600:", JSON.stringify(stats));
  assert.ok(stats.meanY > 0.4 && stats.meanY < 0.6, `vertical centroid ${stats.meanY}`);
  assert.ok(stats.bottomShare < 0.35, `persistent bottom-quarter occupancy ${stats.bottomShare}`);
  // Names no longer push (owner 2026-10-05), so the crowd may sit a bit more
  // in the middle; what matters is that no third is empty and the bottom does not fill.
  assert.ok(stats.thirds.every((share) => share > 0.2 && share < 0.5), `vertical thirds ${stats.thirds}`);
  assert.ok(stats.thirds[2] < 0.4, `bottom third ${stats.thirds[2]}`);
});
