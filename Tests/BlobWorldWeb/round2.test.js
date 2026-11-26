// Round 2 (owner, 2026-10-01) — Blob World:
//   * the 100 celebration triggers on the TOTAL of shapes in the window,
//     never on one session's lane;
//   * shapes scale down smoothly as the count rises, keep their size when few;
//   * "Hide names" (#24) next to "Hide idle", remembered;
//   * the detachable window (#25) asks the scene for ?compact=auto.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";
import { buildFloatField, inkBoxOf, MAX_FLOAT_BODIES, resolveNameClearance, stepFloatBodies } from "../../visualizer/visualizer/BlobWorldWeb/scenes/motion.js";
import {
  compactLayoutFor,
  crowdLabelSize,
  crowdScaleFor,
  CROWD_FILL_TARGET,
  CROWD_STEP,
  MILESTONE_REARM_BELOW,
  MILESTONE_STORAGE_KEY,
  MILESTONE_TOTAL,
  MIN_CROWD_SCALE,
  MIN_READABLE_LABEL_PX,
  milestoneStep,
  nameShownFor,
  namesHiddenFor,
  shapeFamiliesIn,
  totalShapeCount,
} from "../../visualizer/visualizer/BlobWorldWeb/scenes/layout.js";
import { toBlobWorld } from "../../visualizer/visualizer/BlobWorldWeb/state/Client.js";

const repo = (relative) => new URL(`../../${relative}`, import.meta.url);
const SMALL_PANE = { width: 488, height: 420 };
const PHONE = { width: 390, height: 640 };
const BIG_WINDOW = { width: 1200, height: 760 };
const WINDOW = { width: 900, height: 575 };

// A /state document with `total` shapes spread over sessions of every family —
// Claude blobs, Codex squares, Hermes triangles, OpenCode — plus robots, with
// no session anywhere near 100 on its own.
function mixedState(total, perSession = 25) {
  const providers = ["claude", "codex", "hermes", "opencode"];
  const roots = Math.max(1, Math.ceil(total / perSession));
  const sessions = Array.from({ length: roots }, (_, i) => ({
    id: `root-${i}`,
    provider: providers[i % providers.length],
    displayName: `session ${i}`,
    status: "working",
    contextFraction: 0.5,
    children: [],
    backgroundTasks: [],
  }));
  for (let n = 0; n < total - roots; n += 1) {
    const root = sessions[n % roots];
    if (n % 5 === 4) root.backgroundTasks.push({ id: `bg-${n}`, kind: "shell", label: "uv run", process: "running" });
    else root.children.push({ id: `agent-${n}`, displayName: `Agent ${n}`, status: n % 3 ? "working" : "available", contextFraction: 0.4 });
  }
  return { sessions };
}

function fieldFor(total, viewport = SMALL_PANE, options = { compact: true }) {
  return buildFloatField(toBlobWorld(mixedState(total)), viewport, options);
}

// ---- 100 celebration: the TOTAL -------------------------------------------

test("100 shapes across many sessions trigger the celebration; no lane is anywhere near 100", () => {
  const world = toBlobWorld(mixedState(100));
  assert.ok(world.projects.length >= 4, "the shapes are spread over several sessions");
  assert.ok(world.projects.every((project) => project.liveCount < 50), "no single lane reaches 100 (the old trigger)");
  const field = buildFloatField(world, SMALL_PANE, { compact: true });
  assert.equal(totalShapeCount(field), 100);
  assert.deepEqual(shapeFamiliesIn(field), ["round", "square", "triangle", "robot"],
    "blobs, squares, triangles and robots all count");
  assert.deepEqual(milestoneStep(totalShapeCount(field), false), { play: true, celebrated: true });
});

test("99 shapes do not trigger it; one more does", () => {
  assert.equal(totalShapeCount(fieldFor(99)), 99);
  assert.deepEqual(milestoneStep(99, false), { play: false, celebrated: false });
  assert.deepEqual(milestoneStep(100, false), { play: true, celebrated: true });
  assert.deepEqual(milestoneStep(MILESTONE_TOTAL + 37, false).play, true, "arriving above 100 still celebrates once");
});

test("the celebration plays once per crowd and re-arms only after the field thins out", () => {
  let celebrated = false;
  const plays = [];
  for (const total of [80, 100, 101, 99, 100, 95, MILESTONE_REARM_BELOW, MILESTONE_REARM_BELOW - 1, 100, 120]) {
    const step = milestoneStep(total, celebrated);
    celebrated = step.celebrated;
    if (step.play) plays.push(total);
  }
  assert.deepEqual(plays, [100, 100], "hovering around 100 does not replay; dropping below the re-arm line does");
});

test("the +N more marker counts as the N shapes it stands for", () => {
  const field = fieldFor(260, BIG_WINDOW, {});
  assert.equal(field.length, MAX_FLOAT_BODIES);
  assert.equal(totalShapeCount(field), 260);
});

test("the scene counts the total, keeps one storage key, and only on real readings", () => {
  const scene = readFileSync(repo("visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js"), "utf8");
  assert.match(scene, /const total = totalShapeCount\(layout\);/);
  assert.match(scene, /milestoneStep\(total, this\.milestoneCelebrated\)/);
  assert.match(scene, /if \(options\.live\) this\.checkMilestones\(layout\);/,
    "the empty placeholder world before the first poll neither plays nor re-arms it");
  // #188: the live callback also reports the machine count before drawing.
  assert.match(scene, /\(state, diff\) => \{\s*this\.reportMachineCount\(machineCountIn\(state\)\);\s*this\.renderWorld\(toBlobWorld\(state\), diff, \{ live: true \}\);/);
  assert.doesNotMatch(scene, /liveCount < 100/, "the per-lane trigger is gone");
  assert.equal(MILESTONE_STORAGE_KEY, "blobworld-100:total");
});

// ---- Crowd sizing ----------------------------------------------------------

test("a few shapes keep today's size in the small pane, on a phone and in a big window", () => {
  for (const [viewport, options, base] of [[SMALL_PANE, { compact: true }, 4], [PHONE, { compact: true }, 4], [BIG_WINDOW, {}, 6]]) {
    const field = fieldFor(6, viewport, options);
    const root = field.find((node) => node.role === "parent");
    assert.equal(root.crowd, 1, `few shapes are not shrunk at ${viewport.width}x${viewport.height}`);
    assert.equal(root.scale, base);
    assert.ok(field.every((node) => node.nameShown), "and every name shows");
  }
});

test("shapes shrink smoothly — never growing, in small steps — as the count rises", () => {
  for (const viewport of [SMALL_PANE, PHONE]) {
    let previous = 1;
    for (let total = 1; total <= 200; total += 1) {
      const crowd = fieldFor(total, viewport)[0].crowd;
      assert.ok(crowd <= previous + 1e-9, `${total} shapes never draw bigger than ${total - 1}`);
      assert.ok(previous - crowd <= CROWD_STEP + 1e-9, `${total} shapes shrink by at most one step (${previous} → ${crowd})`);
      assert.ok(crowd >= MIN_CROWD_SCALE);
      previous = crowd;
    }
    assert.ok(previous < 0.75, "a crowded small field really is smaller");
  }
});

test("a crowded world of 120 shapes fits the small pane and a phone", () => {
  for (const viewport of [SMALL_PANE, PHONE]) {
    const field = fieldFor(120, viewport);
    assert.equal(field.length, 120);
    const footprint = field.reduce((sum, node) => sum + (2 * node.radius) ** 2, 0);
    assert.ok(footprint <= CROWD_FILL_TARGET * viewport.width * viewport.height * 1.0001,
      `bodies cover at most ${CROWD_FILL_TARGET} of ${viewport.width}x${viewport.height} (got ${(footprint / (viewport.width * viewport.height)).toFixed(2)})`);
    assert.ok(field.every((node) => node.x >= node.boundX - 1e-6 && node.x <= viewport.width - node.boundX + 1e-6));
    assert.ok(field.every((node) => node.y >= node.boundY - 1e-6 && node.y <= viewport.height - node.boundY + 1e-6));
  }
});

test("the same crowd shrinks less in a big window than in the small pane", () => {
  const small = fieldFor(120, SMALL_PANE)[0].crowd;
  const big = fieldFor(120, BIG_WINDOW, {})[0].crowd;
  assert.ok(big > small, `big window ${big} vs small pane ${small}`);
});

test("crowded names stay readable: never under 8px, and helper names show only when every name fits", () => {
  for (const total of [10, 60, 120, 200]) {
    for (const node of fieldFor(total)) {
      assert.ok(node.labelSize >= MIN_READABLE_LABEL_PX, `${total} shapes: ${node.labelSize}px name`);
    }
  }
  assert.equal(crowdLabelSize(12, 0.45), 9, "a big name shrinks in a crowd");
  assert.equal(crowdLabelSize(9, 0.45), 8, "but never under the readable floor");
  // One rule for the pane, the phone and the window.
  for (const [viewport, options] of [[SMALL_PANE, { compact: true }], [PHONE, { compact: true }], [WINDOW, {}]]) {
    assert.ok(fieldFor(6, viewport, options).every((node) => node.nameShown), "a few shapes keep every name");
    for (const total of [40, 120]) {
      const field = fieldFor(total, viewport, options);
      assert.ok(field.filter((node) => node.role === "parent").every((node) => node.nameShown),
        `${total} shapes at ${viewport.width}x${viewport.height}: session names stay`);
      assert.ok(field.filter((node) => node.role === "worker").every((node) => !node.nameShown),
        `${total} shapes at ${viewport.width}x${viewport.height}: sub-agent and robot names step out`);
    }
  }
  assert.equal(nameShownFor("worker", false), false);
  assert.equal(nameShownFor("parent", false), true);
});

// ---- Names keep clear (round 2 review) --------------------------------------

function intrusions(field, viewport) {
  let count = 0;
  for (const owner of field) {
    if (!(owner.labelHalfWidth > 0)) continue;
    const name = [owner.x - owner.labelHalfWidth, owner.x + owner.labelHalfWidth, owner.y + owner.labelTop, owner.y + owner.labelBottom];
    for (const other of field) {
      if (other === owner) continue;
      const [x0, x1, y0, y1] = inkBoxOf(other, viewport);
      if (Math.min(name[1], x1) - Math.max(name[0], x0) > 1 && Math.min(name[3], y1) - Math.max(name[2], y0) > 1) count += 1;
    }
  }
  return count;
}

test("a shape that drifts into a name is nudged out; a wall makes the owner step away; a held shape never moves", () => {
  const owner = { id: "owner", x: 200, y: 100, vx: 0, vy: 0, radius: 20, boundX: 30, boundY: 30,
    labelHalfWidth: 40, labelTop: 26, labelBottom: 40, inkHalfWidth: 20, inkTop: -20, inkBottom: 22 };
  const intruder = { id: "helper", x: 230, y: 133, vx: -5, vy: 0, radius: 6, boundX: 8, boundY: 8,
    inkHalfWidth: 6, inkTop: -6, inkBottom: 8 };
  const bodies = [owner, intruder];
  const bounds = { width: 400, height: 300 };
  const before = intrusions(bodies, bounds);
  for (let pass = 0; pass < 10; pass += 1) resolveNameClearance(bodies, bounds);
  assert.equal(before, 1);
  assert.equal(intrusions(bodies, bounds), 0, "the helper left the name");
  assert.equal(owner.x, 200, "the owner stayed put");

  const held = { ...intruder, x: 200, y: 133, pinned: true };
  const owner2 = { ...owner };
  for (let pass = 0; pass < 20; pass += 1) resolveNameClearance([owner2, held], bounds);
  assert.equal(held.x, 200, "a held shape never moves");
  assert.equal(held.y, 133);
  assert.equal(intrusions([owner2, held], bounds), 0, "the owner stepped away from the held shape instead");
});

test("keeping names clear does not sink the sessions to the bottom of the field", () => {
  // The keep-out pushes back on a name's owner like a collision; a one-sided
  // push let crowd pressure from above sink every session (~45% → ~85% down).
  for (const [viewport, options] of [[SMALL_PANE, { compact: true }], [PHONE, { compact: true }], [WINDOW, {}]]) {
    const field = fieldFor(120, viewport, options);
    const sessions = field.filter((node) => node.role === "parent");
    let sum = 0;
    let samples = 0;
    for (let frame = 0; frame < 3600; frame += 1) {
      stepFloatBodies(field, viewport, 1 / 60);
      if (frame < 600 || frame % 60) continue;
      sum += sessions.reduce((total, node) => total + node.y, 0) / sessions.length / viewport.height;
      samples += 1;
    }
    const mean = sum / samples;
    assert.ok(mean > 0.3 && mean < 0.7, `${viewport.width}x${viewport.height}: sessions average ${Math.round(mean * 100)}% down`);
  }
});

test("names draw on their own layer above every shape and monitor, on a plate in a crowd", () => {
  const scene = readFileSync(repo("visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js"), "utf8");
  const layer = Number(/const NAME_LAYER_DEPTH = (\d+);/.exec(scene)?.[1]);
  assert.ok(layer > 3 && layer < 39, "above the shapes (depth 1-3), below the CRT sweep and scanlines");
  assert.match(scene, /\.setOrigin\(0\.5, 0\)\.setDepth\(NAME_LAYER_DEPTH\);/);
  assert.match(scene, /body\.add\(\[shadow, sprite, workGroup, sleep\.container, overflowText\]\);/,
    "the name is not inside the shape's container, so neighbours cannot paint over it");
  assert.match(scene, /container\.setDepth\(node\.role === "parent" \? 3 : node\.role === "helper" \? 2 : 1\);/);
  assert.match(scene, /\.\.\.\(crowded \? \{ backgroundColor: NAME_PLATE_COLOR/);
  assert.match(scene, /this\.syncNameTag\(view\);/);
});

test("crowdScaleFor is 1 when the bodies fit and stepped otherwise", () => {
  assert.equal(crowdScaleFor([10, 10], SMALL_PANE), 1);
  const crowd = crowdScaleFor(Array(300).fill(40), SMALL_PANE);
  assert.equal(crowd, MIN_CROWD_SCALE);
  const mid = crowdScaleFor(Array(60).fill(20), SMALL_PANE);
  assert.ok(mid < 1 && mid > MIN_CROWD_SCALE);
  assert.ok(Math.abs(mid / CROWD_STEP - Math.round(mid / CROWD_STEP)) < 1e-9, "the scale sits on a step");
});

// ---- Hide names (#24) ------------------------------------------------------

test("Hide names drops every name and the wall room it took; badges are untouched", () => {
  const shown = fieldFor(8);
  const hidden = fieldFor(8, SMALL_PANE, { compact: true, hideNames: true });
  assert.ok(hidden.every((node) => node.nameShown === false), "no blob, square, triangle or robot keeps a name");
  for (const node of hidden) {
    const twin = shown.find((other) => other.id === node.id);
    assert.equal(node.scale, twin.scale, "hiding names does not change the shapes");
    assert.ok(node.boundY <= twin.boundY, "a hidden name no longer needs room under the body");
  }
  assert.equal(nameShownFor("parent", 1, true), false);
  assert.equal(namesHiddenFor("0"), true);
  assert.equal(namesHiddenFor(null), false);
  assert.equal(namesHiddenFor("1"), false);
});

test("the scene reads ?names=0 and hides only the name text", () => {
  const scene = readFileSync(repo("visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js"), "utf8");
  assert.match(scene, /this\.hideNames = namesHiddenFor\(params\.get\("names"\)\);/);
  assert.match(scene, /\{ compact: this\.compact, hideNames: this\.hideNames \}/);
  assert.match(scene, /label\.setVisible\(node\.nameShown \?\? !this\.hideNames\);/);
});

function loadOverlay(storage) {
  const html = readFileSync(repo("dashboard/index.html"), "utf8");
  const script = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map((block) => block[1])[1];
  const listeners = new Map();
  const elements = new Map();
  const tags = Object.fromEntries([...html.matchAll(/<button[^>]*id="(blobWorld\w+)"[^>]*>/g)]
    .map((match) => [match[1], match[0]]));
  const element = (id) => {
    const attributes = {};
    const pressed = /aria-pressed="(\w+)"/.exec(tags[id] ?? "")?.[1];
    if (pressed) attributes["aria-pressed"] = pressed;
    return {
      id, hidden: id === "blobWorldOverlay", src: undefined, textContent: "", attributes,
      getAttribute(name) { return this.attributes[name] ?? null; },
      setAttribute(name, value) { this.attributes[name] = String(value); },
      removeAttribute(name) { delete this.attributes[name]; if (name === "src") this.src = undefined; },
      addEventListener(type, handler) { listeners.set(`${id}:${type}`, handler); },
      classList: { toggle() {} },
    };
  };
  const document = {
    getElementById(id) {
      if (!elements.has(id)) elements.set(id, element(id));
      return elements.get(id);
    },
    addEventListener(type, handler) { listeners.set(`document:${type}`, handler); },
  };
  const localStorage = {
    getItem: (key) => (storage.has(key) ? storage.get(key) : null),
    setItem: (key, value) => storage.set(key, String(value)),
  };
  vm.runInContext(script, vm.createContext({
    document, console, localStorage,
    fetch: () => Promise.resolve({ ok: true, status: 200 }),
  }));
  return { element: (id) => document.getElementById(id), click: (id) => listeners.get(`${id}:click`)({}) };
}

const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

test("the web dashboard's Hide names sits next to Hide sleepers and is remembered", async () => {
  const html = readFileSync(repo("dashboard/index.html"), "utf8");
  assert.match(html, /id="blobWorldAwake"[^>]*>Hide sleepers<\/button>\s*<button class="blob-toggle" id="blobWorldNames" type="button" aria-pressed="false">Hide names<\/button>/);

  const storage = new Map();
  const first = loadOverlay(storage);
  first.click("blobWorldOpen");
  await settle();
  assert.equal(first.element("blobWorldFrame").src, "/blobworld/", "names and sleepers show by default (#215)");
  first.click("blobWorldNames");
  assert.equal(first.element("blobWorldNames").getAttribute("aria-pressed"), "true");
  assert.equal(first.element("blobWorldNames").textContent, "Show names");
  assert.equal(first.element("blobWorldFrame").src, "/blobworld/?names=0", "the live frame drops the names");
  first.click("blobWorldAwake");
  assert.equal(first.element("blobWorldFrame").src, "/blobworld/?awake=1&names=0", "the two switches combine");

  // A new visit to the page remembers the choice.
  const second = loadOverlay(storage);
  assert.equal(second.element("blobWorldNames").getAttribute("aria-pressed"), "true");
  second.click("blobWorldOpen");
  await settle();
  assert.equal(second.element("blobWorldFrame").src, "/blobworld/?names=0");
  second.click("blobWorldNames");
  assert.equal(second.element("blobWorldFrame").src, "/blobworld/");
  assert.equal(storage.get("visualizer.blobWorldHideNames"), "false");
});

// ---- Detachable window (#25) ----------------------------------------------

test("?compact=auto picks compact metrics for a small window and desktop ones for a roomy one", () => {
  assert.equal(compactLayoutFor("auto", { width: 488, height: 420 }), true);
  assert.equal(compactLayoutFor("auto", { width: 1000, height: 420 }), true, "a short window stays compact");
  assert.equal(compactLayoutFor("auto", { width: 900, height: 620 }), false);
  assert.equal(compactLayoutFor("auto", { width: 0, height: 0 }), true, "unknown geometry starts small");
  const scene = readFileSync(repo("visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js"), "utf8");
  assert.match(scene, /if \(this\.compactParam === "auto"\) \{/, "the scene re-decides as the window resizes");
});
