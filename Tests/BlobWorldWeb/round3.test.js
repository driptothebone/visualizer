// Round 3 (owner, 2026-10-01 evening) — Blob World "seizure":
//   "the blobs seem to be having an absolute seizure. Only one is moving ...
//    when there's too much on the screen they collide or ... get in a weird
//    blocked state. I was able to reproduce it when you move them around."
//
// Root cause (round 2 review, 72ca6de): the name keep-out treated every
// shape's whole drawing (body, zzZ stack, work monitor) as a solid box that
// must stay out of every shown name. Those boxes plus the names needed more
// room than a crowded field has, so shapes were shoved from one name into the
// next, reversing direction 30-55 times a second and going nowhere. These tests
// replay a mixed-provider fixture and a crowd, drag a blob into it, and require every
// blob to keep wandering.
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  buildFloatField,
  inkBoxOf,
  NAME_KEEP_OUT_FILL,
  NAME_NUDGE_SPEED,
  NAMES_APART_FILL,
  resolveNameClearance,
  stepFloatBodies,
} from "../../visualizer/visualizer/BlobWorldWeb/scenes/motion.js";
import { toBlobWorld } from "../../visualizer/visualizer/BlobWorldWeb/state/Client.js";

const SMALL_PANE = { width: 488, height: 420 };
const PHONE = { width: 390, height: 640 };
const FRAME = 1 / 60;

// A synthetic fixture: two Claude sessions, three Codex, six Hermes
// profiles, one of them working, every name shown.
const FIXTURE_WORLD = [
  ["d0000", "claude", "available"],
  ["d00000000000001", "claude", "available"],
  ["d00000000000000002", "codex", "available"],
  ["d000000000000000003", "codex", "available"],
  ["d00000000000004", "codex", "available"],
  ["S01", "hermes", "working"],
  ["P01", "hermes", "available"],
  ["C001", "hermes", "available"],
  ["F00001", "hermes", "available"],
  ["B01", "hermes", "available"],
  ["J001", "hermes", "available"],
];

function worldWith(extraSessions) {
  const rows = [...FIXTURE_WORLD];
  for (let i = 0; i < extraSessions; i += 1) {
    rows.push([`session-${i}`, ["claude", "codex", "hermes"][i % 3], i % 4 ? "available" : "working"]);
  }
  return toBlobWorld({
    sessions: rows.map(([displayName, provider, status], index) => ({
      id: `session-id-${index}`, provider, displayName, status, contextFraction: 0.5,
      children: [], backgroundTasks: [],
    })),
  });
}

// Runs `frames` frames, calling `hold(frame)` before and after each physics
// step like BlobScene.update does for a held blob. Returns each body's track.
function run(field, viewport, frames, hold = null) {
  const tracks = field.map(() => []);
  for (let frame = 0; frame < frames; frame += 1) {
    hold?.(frame);
    stepFloatBodies(field, viewport, FRAME);
    hold?.(frame);
    field.forEach((body, index) => tracks[index].push([body.x, body.y, body.vx, body.vy]));
  }
  return tracks;
}

// Share of one-second windows (sampled every quarter second) in which a body
// ended within 3px of where it started: shaking or boxed in, not wandering.
function stuckShare(track) {
  let windows = 0;
  let stuck = 0;
  for (let start = 0; start + 60 < track.length; start += 15) {
    windows += 1;
    const [x0, y0] = track[start];
    const [x1, y1] = track[start + 60];
    if (Math.hypot(x1 - x0, y1 - y0) < 3) stuck += 1;
  }
  return windows ? stuck / windows : 0;
}

// Visible heading reversals per second: frames where a shape moving at a
// visible pace (5px/s or more) turned by more than 120 degrees. A wall or a
// bump does it now and then; the seizure did it dozens of times a second.
const VISIBLE_SPEED = 5;
function reversalsPerSecond(track) {
  let reversals = 0;
  for (let i = 1; i < track.length; i += 1) {
    const [, , ax, ay] = track[i - 1];
    const [, , bx, by] = track[i];
    const a = Math.hypot(ax, ay);
    const b = Math.hypot(bx, by);
    if (a >= VISIBLE_SPEED && b >= VISIBLE_SPEED && (ax * bx + ay * by) / (a * b) < -0.5) reversals += 1;
  }
  return reversals / (track.length * FRAME);
}

function assertEveryBlobWanders(field, tracks, phase, perBlob = 0.25, skip = new Set()) {
  field.forEach((body, index) => {
    if (skip.has(body.id)) return;
    const stuck = stuckShare(tracks[index]);
    const reversals = reversalsPerSecond(tracks[index]);
    assert.ok(stuck <= perBlob, `${phase}: ${body.label} stood still in ${Math.round(stuck * 100)}% of seconds`);
    assert.ok(reversals <= 4, `${phase}: ${body.label} reversed ${reversals.toFixed(1)} times a second`);
  });
  const mean = tracks.reduce((sum, track, index) => sum + (skip.has(field[index].id) ? 0 : stuckShare(track)), 0)
    / (field.length - skip.size);
  assert.ok(mean <= 0.06, `${phase}: blobs stood still in ${Math.round(mean * 100)}% of seconds on average`);
}

// Reproduce crowding: let the world wander, drag one blob into the middle of
// the crowd and hold it there, release it with a small fling, keep watching.
function dragIntoCrowd(viewport, extraSessions, perBlob = 0.25, options = { compact: true }) {
  const field = buildFloatField(worldWith(extraSessions), viewport, options);
  assertEveryBlobWanders(field, run(field, viewport, 600), `${field.length} shapes, wandering`, perBlob);

  const held = field.find((body) => body.label === "S01");
  const from = { x: held.x, y: held.y };
  const to = { x: viewport.width / 2, y: viewport.height / 2 };
  const hold = (frame) => {
    const t = Math.min(1, frame / 90);
    held.pinned = true;
    held.x = from.x + (to.x - from.x) * t;
    held.y = from.y + (to.y - from.y) * t;
    held.vx = 0;
    held.vy = 0;
  };
  const during = run(field, viewport, 240, hold);
  // While held the others still move (a held blob only parks itself).
  field.forEach((body, index) => {
    if (body === held) return;
    assert.ok(reversalsPerSecond(during[index]) <= 4, `while dragging: ${body.label} shook`);
  });

  held.pinned = false;
  held.vx = 60;
  held.vy = -30;
  assertEveryBlobWanders(field, run(field, viewport, 600), `${field.length} shapes, after the drop`, perBlob);
  return field;
}

test("a mixed-provider fixture: every blob keeps wandering, before and after a blob is dragged into the crowd", () => {
  const field = dragIntoCrowd(SMALL_PANE, 0);
  assert.equal(field.length, 11);
  assert.ok(field.every((body) => body.nameShown), "every name still shows");
  assert.ok(field.every((body) => body.nameKeepOut), "and keeps clear: the pane has room for these names");
});

test("a crowded pane (23 sessions, names kept clear) does not seize up around a drag", () => {
  const field = dragIntoCrowd(SMALL_PANE, 12);
  assert.ok(field[0].crowd < 1, "the crowd shrink is still on");
  assert.ok(field.every((body) => body.nameKeepOut));
});

test("an over-full pane and a phone (41 and 71 sessions) keep moving too", () => {
  for (const viewport of [SMALL_PANE, PHONE]) {
    // 71 named sessions pack the pane at the minimum size: plain body packing
    // can box one blob in for up to ~30% of seconds there, exactly as crowd
    // sizing alone did before the keep-out existed (5c1e9f7). The average and
    // the shaking limit stay as strict as everywhere else.
    for (const [extra, perBlob] of [[30, 0.25], [60, 0.35]]) {
      const field = dragIntoCrowd(viewport, extra, perBlob);
      assert.ok(field.every((body) => body.nameShown), "session names still show");
    }
  }
});

test("names keep clear only as far as the field has room for it", () => {
  const area = SMALL_PANE.width * SMALL_PANE.height;
  const namesOf = (field) => field.reduce((sum, body) => sum
    + (body.labelHalfWidth > 0 ? 2 * body.labelHalfWidth * (body.labelBottom - body.labelTop) : 0), 0) / area;
  const bodiesOf = (field) => field.reduce((sum, body) => sum + (2 * body.radius * 1.15) ** 2, 0) / area;
  const roomy = buildFloatField(worldWith(0), SMALL_PANE, { compact: true });
  const full = buildFloatField(worldWith(30), SMALL_PANE, { compact: true });
  const packed = buildFloatField(worldWith(100), SMALL_PANE, { compact: true });

  assert.ok(bodiesOf(roomy) + namesOf(roomy) <= NAME_KEEP_OUT_FILL);
  assert.ok(roomy.every((body) => body.nameKeepOut === true), "room to spare: names keep clear of every shape");

  assert.ok(bodiesOf(full) + namesOf(full) > NAME_KEEP_OUT_FILL,
    "names keep a readable floor, so 41 named sessions outgrow the pane");
  assert.ok(namesOf(full) <= NAMES_APART_FILL);
  assert.ok(full.every((body) => body.nameKeepOut === false && body.namesApart === true),
    "so bodies may pass under names, but names still keep apart from each other");

  assert.ok(namesOf(packed) > NAMES_APART_FILL);
  assert.ok(packed.every((body) => body.nameKeepOut === false && body.namesApart === false),
    "111 named sessions: shapes just collide as bodies");

  // A body inside a name is left alone once the field has stepped aside...
  const owner = { ...full[0], x: 200, y: 100, vx: 0, vy: 0 };
  const intruder = { ...full[1], x: 200, y: 100 + owner.labelBottom - 2, vx: 0, vy: -10, labelHalfWidth: 0 };
  resolveNameClearance([owner, intruder], SMALL_PANE, FRAME);
  assert.equal(intruder.y, 100 + owner.labelBottom - 2);
  assert.equal(intruder.vy, -10);
  // ...but a name lying on another name is still moved off it.
  const neighbour = { ...full[1], x: 200, y: 104, vx: 0, vy: 0 };
  const before = Math.abs(neighbour.y - owner.y);
  for (let frame = 0; frame < 30; frame += 1) resolveNameClearance([owner, neighbour], SMALL_PANE, FRAME);
  assert.ok(Math.abs(neighbour.y - owner.y) > before, "the two names were pushed apart");
});

test("the keep-out guards names against bodies, not zzZ stacks or monitors", () => {
  const field = buildFloatField(worldWith(0), SMALL_PANE, { compact: true });
  for (const body of field) {
    const [left, right, top, bottom] = inkBoxOf(body);
    const half = body.radius; // the collision radius is the drawn body (no spawn-pop margin)
    assert.ok(right - left <= 2 * half + 1e-6, `${body.label}: the box is the body's width`);
    assert.ok(body.y - top <= half + 1e-6, `${body.label}: no zzZ stack above the body`);
    assert.ok(bottom - body.y <= half + 6 + 1e-6, `${body.label}: body and shadow only`);
  }
});

test("a shape that runs into a name bounces once and slides out gently, not every frame", () => {
  const owner = { id: "d0000", x: 200, y: 100, vx: 0, vy: 0, radius: 20, boundX: 30, boundY: 30,
    labelHalfWidth: 40, labelTop: 26, labelBottom: 40, inkHalfWidth: 17, inkTop: -17, inkBottom: 23 };
  const intruder = { id: "helper", x: 200, y: 150, vx: 0, vy: -20, radius: 6, boundX: 8, boundY: 8,
    inkHalfWidth: 5, inkTop: -5, inkBottom: 11 };
  const bounds = { width: 400, height: 300 };
  // Equal shares, like a body collision: the pair's closing speed reverses
  // once (the light intruder nearly stops, the owner takes the bump).
  const closingSpeed = () => intruder.vy - owner.vy;
  let reversals = 0;
  let previous = closingSpeed();
  for (let frame = 0; frame < 60; frame += 1) {
    const y = intruder.y;
    resolveNameClearance([owner, intruder], bounds, FRAME);
    assert.ok(Math.abs(intruder.y - y) <= NAME_NUDGE_SPEED * FRAME + 1e-9, "a nudge per frame is small");
    if (Math.sign(closingSpeed()) !== Math.sign(previous)) reversals += 1;
    previous = closingSpeed();
    intruder.y += intruder.vy * FRAME;
    owner.y += owner.vy * FRAME;
  }
  assert.equal(reversals, 1, "one bounce, then they are parting and later nudges only move them");
  assert.ok(closingSpeed() > 0, "they part");
  assert.ok(owner.vy < 0, "the name's owner takes its share of the bump");
});
