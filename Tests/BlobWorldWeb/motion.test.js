import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import {
  allocateProcessPalettes,
  blobPixelColor,
  buildFloatField,
  shapeForNode,
  collisionCandidatePairs,
  CONTAINER_ANIMATION_SCALE,
  identityKeyForProcess,
  inheritParentPalettes,
  MAX_FLOAT_BODIES,
  motionForIdentity,
  paletteForRenderedStatus,
  retainLivePaletteAssignments,
  paletteParents,
  stepFloatBodies,
} from "../../visualizer/visualizer/BlobWorldWeb/scenes/motion.js";
import { labelGapFor } from "../../visualizer/visualizer/BlobWorldWeb/scenes/layout.js";

const VIEWPORT = { width: 520, height: 420 };

function session(id, provider, role, children = []) {
  return {
    id,
    label: id,
    status: "working",
    projectName: `${id}-project`,
    provider,
    role,
    children,
  };
}

test("floating field includes every root and descendant in one bounded screen", () => {
  const nestedWorkers = [
    session("claude-worker-a", "claude", "worker"),
    session("claude-worker-b", "claude", "worker"),
  ];
  const world = {
    projects: [
      {
        name: "claude-project",
        parent: session("claude-root", "claude", "parent"),
        helpers: [{
          ...session("claude-helper", "claude", "helper"),
          workers: nestedWorkers,
        }],
        looseWorkers: [session("claude-loose", "claude", "worker")],
      },
      {
        name: "codex-project",
        parent: session("codex-root", "codex", "parent"),
        helpers: [],
        looseWorkers: Array.from({ length: 14 }, (_, index) =>
          session(`codex-worker-${index}`, "codex", "worker")
        ),
      },
      {
        name: "hermes-project",
        parent: session("hermes-root", "hermes", "parent"),
        helpers: [],
        looseWorkers: [],
      },
    ],
  };

  const nodes = buildFloatField(world, VIEWPORT, { compact: true });
  assert.equal(nodes.length, 21, "floating mode must not cap dense process counts");
  assert.equal(new Set(nodes.map((node) => node.id)).size, nodes.length);
  nodes.forEach((node) => {
    assert.ok(node.x >= node.boundX && node.x <= VIEWPORT.width - node.boundX, `${node.id} and its label/badge fit horizontally`);
    assert.ok(node.y >= node.boundY && node.y <= VIEWPORT.height - node.boundY, `${node.id} and its label/badge fit vertically`);
    assert.equal(node.bobRange, 0, "container motion replaces local bobbing");
  });
  const claudeRoot = nodes.find((node) => node.id === "claude-root");
  const codexRoot = nodes.find((node) => node.id === "codex-root");
  const hermesRoot = nodes.find((node) => node.id === "hermes-root");
  assert.equal(claudeRoot.shape, "round");
  assert.equal(codexRoot.shape, "square");
  assert.equal(hermesRoot.shape, "triangle",
    "Hermes gets its own sprite family so the three run paths read apart at a glance");
  // Collision radii hug the BODY (s111 round 9, owner ask): the old √2
  // circumscribed envelope kept cornered neighbors a full body apart, which
  // read as a huge invisible box in the small pane. The square keeps a hair
  // more than round (edge contact), the squat triangle's full-width base makes
  // the round radius its true side-contact circle, and NOTHING pays the
  // diagonal anymore — that clearance moved to the wall bounds.
  assert.ok(codexRoot.radius > claudeRoot.radius,
    "square edge contact keeps a hair more than the round body");
  assert.equal(hermesRoot.radius, claudeRoot.radius,
    "the squat triangle's full-width base shares the round body radius");
  assert.ok(codexRoot.radius < 8 * Math.SQRT2 * codexRoot.scale,
    "no shape pays the circumscribed diagonal for blob-blob collisions");
});

test("motion and live-set palettes are stable per process but distinct across processes", () => {
  assert.deepEqual(motionForIdentity("process-a"), motionForIdentity("process-a"));
  assert.notDeepEqual(motionForIdentity("process-a"), motionForIdentity("process-b"));

  const identities = ["process-a", "process-b", "process-226", "process-1168"];
  const first = allocateProcessPalettes(identities);
  const repeated = allocateProcessPalettes([...identities].reverse());
  assert.deepEqual(first, repeated, "allocation is stable and independent of input order");
  const expanded = allocateProcessPalettes(["a-new-process", ...identities], first);
  for (const identity of identities) {
    assert.deepEqual(expanded.get(identity), first.get(identity),
      "existing scene-lifetime palette assignments survive live-set churn");
  }
  assert.notEqual(expanded.get("a-new-process").body, first.get("process-a").body);
  assert.equal(new Set([...first.values()].map((palette) => palette.body)).size, identities.length,
    "all simultaneously visible processes receive distinct body colors");
  assert.notDeepEqual(first.get("process-226"), first.get("process-1168"),
    "known base-hash palette collision is resolved in the live set");
  assert.notEqual(identityKeyForProcess("a:b"), identityKeyForProcess("a/b"),
    "texture identity cannot alias punctuation-distinct process IDs");
  assert.notEqual(identityKeyForProcess("process-44139"), identityKeyForProcess("process-149524"),
    "texture identity is injective for the reviewer's known 32-bit hash collision");
  for (const color of Object.values(first.get("process-a"))) {
    assert.match(color, /^#[0-9a-f]{6}$/i);
  }

  const rgb = (hex) => {
    const value = Number.parseInt(hex.slice(1), 16);
    return [(value >>> 16) & 0xff, (value >>> 8) & 0xff, value & 0xff];
  };
  const closestPair = (colors) => {
    let minimum = Number.POSITIVE_INFINITY;
    for (let left = 0; left < colors.length; left += 1) {
      for (let right = left + 1; right < colors.length; right += 1) {
        const a = rgb(colors[left]);
        const b = rgb(colors[right]);
        minimum = Math.min(minimum, Math.hypot(a[0] - b[0], a[1] - b[1], a[2] - b[2]));
      }
    }
    return minimum;
  };
  // s128 punchy colors: the pool is squeezed toward full saturation, so the
  // allocator keeps ON-SCREEN colors ≥ 40 apart while there is room — a normal
  // field (the owner runs ~18 blobs; measured to hold through 48).
  for (let seed = 0; seed < 5; seed += 1) {
    const field = allocateProcessPalettes(Array.from({ length: 48 }, (_, index) => `field-${seed}-${index}`));
    const minimum = closestPair([...field.values()].map((palette) => palette.body));
    assert.ok(minimum >= 40, `48 blobs on screen stay perceptually separated; minimum was ${minimum}`);
  }
  // A worst-case churn field (64 visible + 64 mid-despawn) still gets a
  // distinct color for every blob, only closer together.
  const crowded = allocateProcessPalettes(Array.from({ length: 128 }, (_, index) => `crowded-${index}`));
  assert.equal(crowded.size, 128);
  const crowdedColors = [...crowded.values()].map((palette) => palette.body);
  assert.equal(new Set(crowdedColors).size, 128, "every crowded blob still has its own color");
  assert.ok(closestPair(crowdedColors) >= 15, "a crowded field degrades gracefully, never to lookalikes");

  const retained = retainLivePaletteAssignments(expanded, new Set(["process-a", "a-new-process"]));
  assert.deepEqual([...retained.keys()].sort(), ["a-new-process", "process-a"],
    "departed process palettes do not accumulate across polling churn");
});

test("context fill renders empty pixels in dark ink — visible, never punched holes", () => {
  // This test used to assert the OPPOSITE — that unfilled body pixels keep the
  // identity color — which is how the context fill came to be deleted and
  // stayed deleted (the same lock-in mechanism as the zzZ glyph). The owner
  // wanted the fill back: a blob starts as a dark hollow body and fills with
  // its identity color as the session consumes context. The legitimate
  // complaint underneath the old assertion was transparency (holes punched in
  // the sprite), so the guarantees now are: unfilled pixels render a REAL dark
  // color (never null/transparent), and the outline always keeps the identity
  // palette so an empty blob is still recognizable.
  const palettes = allocateProcessPalettes(Array.from({ length: 48 }, (_, index) => `fresh-${index}`));
  const renderedFilledColors = [];
  for (const palette of palettes.values()) {
    const unknown = paletteForRenderedStatus(palette, "unknown");
    assert.equal(unknown.body, "#8b949e");
    // Unknown blobs render full grey regardless of fill: an unreported session
    // must not claim a context level it never sent.
    assert.equal(blobPixelColor("B", palette, "unknown", false, 0, 0, false), "#8b949e");

    const emptyBody = blobPixelColor("B", palette, "working", false, 0, 0, false);
    const emptyHighlight = blobPixelColor("L", palette, "working", false, 1, 0, false);
    assert.match(emptyBody, /^#[0-9a-f]{6}$/i, "unfilled body pixels are a real color, not a hole");
    assert.match(emptyHighlight, /^#[0-9a-f]{6}$/i, "unfilled highlight pixels are a real color, not a hole");
    assert.notEqual(emptyBody, palette.body, "unfilled body pixels visibly differ from the filled body");
    assert.equal(blobPixelColor("B", palette, "working", true, 0, 0, false), palette.body);
    assert.equal(blobPixelColor("L", palette, "working", true, 1, 0, false), palette.highlight);
    assert.equal(blobPixelColor("D", palette, "working", false, 0, 0, false), palette.dark,
      "the outline keeps the identity palette even on an empty blob");
    // Awake eyes stay black/white at every fill level — the face never fades.
    assert.equal(blobPixelColor("E", palette, "working", false, 0, 0, false), "#000000");
    assert.equal(blobPixelColor("W", palette, "working", false, 0, 0, false), "#ffffff");
    renderedFilledColors.push(blobPixelColor("B", palette, "working", true, 0, 0, false));
  }

  const rgb = (hex) => {
    const value = Number.parseInt(hex.slice(1), 16);
    return [(value >>> 16) & 0xff, (value >>> 8) & 0xff, value & 0xff];
  };
  let minimumDistance = Number.POSITIVE_INFINITY;
  for (let left = 0; left < renderedFilledColors.length; left += 1) {
    for (let right = left + 1; right < renderedFilledColors.length; right += 1) {
      const a = rgb(renderedFilledColors[left]);
      const b = rgb(renderedFilledColors[right]);
      minimumDistance = Math.min(minimumDistance, Math.hypot(a[0] - b[0], a[1] - b[1], a[2] - b[2]));
    }
  }
  assert.ok(minimumDistance >= 40,
    `filled rendered identity pixels stay separated; minimum was ${minimumDistance}`);
});

test("blob colors are punchy: the pool sits near full saturation and brightness (s128)", () => {
  const colors = [...allocateProcessPalettes(Array.from({ length: 128 }, (_, index) => `punch-${index}`)).values()]
    .map((palette) => palette.body);
  let saturation = 0;
  let value = 0;
  for (const hex of colors) {
    const n = Number.parseInt(hex.slice(1), 16);
    const channels = [(n >>> 16) & 0xff, (n >>> 8) & 0xff, n & 0xff];
    const max = Math.max(...channels);
    const min = Math.min(...channels);
    saturation += max ? (max - min) / max : 0;
    value += max / 255;
  }
  // Before s128 the pool averaged saturation 0.79 / brightness 0.89.
  assert.ok(saturation / colors.length >= 0.88, `average saturation ${saturation / colors.length}`);
  assert.ok(value / colors.length >= 0.93, `average brightness ${value / colors.length}`);
});

test("animated sleep decorations and Codex corners remain inside declared bounds", () => {
  const world = {
    projects: [{
      name: "sleeping-codex",
      parent: { ...session("sleeping-codex", "codex", "parent"), status: "available" },
      helpers: [],
      looseWorkers: [],
    }],
  };
  const [node] = buildFloatField(world, VIEWPORT, { compact: true });
  const pulse = 1.04;
  const squareCornerRadius = 8 * Math.SQRT2 * node.scale * pulse;
  // Real render metrics (s111): compact TYPO.sleep is 10 and Press Start 2P
  // glyphs are square, so "zzZ" spans ≈ 3 × 10; the compact parent label
  // is 10px with a max(2, size/3) stroke. The old model (glyph 3×6, label 8px,
  // no stroke) is how the s110 typography bump drifted past these bounds.
  const sleepRight = (8 * node.scale * 0.72 + 3 * 10) * pulse;
  const labelBottom = (8 * node.scale + 6 + 10 + 3) * pulse;
  const labelHalfWidth = (Math.ceil(8 * 10 / 2) + 3) * pulse;

  // s111 round 9: the collision radius hugs the body, so the pulsed corner
  // diagonal is now a WALL concern — the sprite still can't poke offscreen,
  // but neighbors no longer keep diagonal-length air between bodies.
  assert.ok(node.radius < squareCornerRadius,
    "blob-blob collision hugs the body instead of the circumscribed diagonal");
  assert.ok(node.boundX >= squareCornerRadius,
    "wall clearance still covers pulsed square corners horizontally");
  assert.ok(node.boundY >= squareCornerRadius,
    "wall clearance still covers pulsed square corners vertically");
  assert.ok(node.boundX >= sleepRight, "available zzZ decoration stays inside horizontal wall bounds");
  assert.ok(node.boundX >= labelHalfWidth, "the 10px stroked compact label stays inside horizontal wall bounds");
  assert.ok(node.boundY >= labelBottom, "pulsed label stays inside vertical wall bounds");
  assert.ok(node.boundX >= node.staticBoundX * CONTAINER_ANIMATION_SCALE,
    "wall bounds reserve root spawn/despawn scale horizontally");
  assert.ok(node.boundY >= node.staticBoundY * CONTAINER_ANIMATION_SCALE,
    "wall bounds reserve root spawn/despawn scale vertically");
});

test("field draws 120 live identities without overflow under its safety ceiling", () => {
  const nodes = Array.from({ length: 120 }, (_, i) => ({ id: `agent-${i}`, role: "worker", status: "working", label: `Agent ${i}` }));
  const field = buildFloatField({ projects: [{ parent: nodes[0], helpers: [], looseWorkers: nodes.slice(1) }] }, { width: 900, height: 600 });
  assert.equal(field.length, 120);
  assert.ok(!field.some((node) => node.id === "blob-world-overflow"));
  assert.ok(field[1].scale < buildFloatField({ projects: [{ parent: nodes[0], helpers: [], looseWorkers: [nodes[1]] }] }, { width: 900, height: 600 })[1].scale);
});

test("bounded production field represents extreme density with explicit overflow", () => {
  const world = {
    projects: Array.from({ length: 4_160 }, (_, index) => ({
      name: `dense-${index}`,
      parent: session(`dense-${index}`, index % 2 === 0 ? "claude" : "codex", "parent"),
      helpers: [],
      looseWorkers: [],
    })),
  };
  const bodies = buildFloatField(world, { width: 488, height: 420 });
  assert.equal(bodies.length, MAX_FLOAT_BODIES);
  const overflow = bodies.find((body) => body.id === "blob-world-overflow");
  assert.ok(overflow, "extreme density remains explicit rather than silently dropping identities");
  assert.equal(overflow.overflowCount, 4_160 - (MAX_FLOAT_BODIES - 1));
  assert.ok(bodies.every((body) => body.x >= body.boundX && body.x <= 488 - body.boundX));
  assert.ok(bodies.every((body) => body.y >= body.boundY && body.y <= 420 - body.boundY));
  const pairs = collisionCandidatePairs(bodies);
  assert.ok(pairs.length <= MAX_FLOAT_BODIES * (MAX_FLOAT_BODIES - 1) / 2,
    `actual bounded field limits overlap allocations, got ${pairs.length}`);
});

test("collision broad phase never drops a real overlap behind non-colliding candidates", () => {
  const near = { id: "near", x: 99, y: 99, radius: 10 };
  const decoys = Array.from({ length: 12 }, (_, index) => ({
    id: `decoy-${index}`,
    x: 80,
    y: 80,
    radius: 10,
  }));
  const target = { id: "target", x: 100, y: 100, radius: 10 };
  const pairs = collisionCandidatePairs([near, ...decoys, target]);
  assert.ok(pairs.some(([left, right]) =>
    new Set([left.id, right.id]).size === 2
    && [left.id, right.id].includes("near")
    && [left.id, right.id].includes("target")),
  "the genuinely overlapping near/target pair must survive broad-phase selection");
});

test("floating bodies bounce gently from screen edges", () => {
  const body = { id: "edge", x: 94, y: 50, vx: 24, vy: 3, radius: 8 };
  stepFloatBodies([body], { width: 100, height: 100 }, 1);
  assert.equal(body.x, 92);
  assert.ok(body.vx < 0, "right-wall impact reverses horizontal velocity");
  assert.ok(body.vy > 0, "unaffected velocity component is preserved");
});

test("grid neighbours still collide across negative and outlying cell boundaries", () => {
  const bodies = [];
  for (const edge of [-1_000_000, -32768, -1, 0, 32768, 1_000_000]) {
    const x = edge * 20;
    bodies.push({ x, y: x - 1, radius: 10 }, { x, y: x + 1, radius: 10 });
  }
  const expected = [];
  for (let i = 0; i < bodies.length; i++) {
    for (let j = 0; j < i; j++) {
      const a = bodies[i], b = bodies[j];
      if (Math.hypot(a.x - b.x, a.y - b.y) < a.radius + b.radius) expected.push([b, a]);
    }
  }
  assert.deepEqual(collisionCandidatePairs(bodies), expected);
});

test("floating bodies separate and exchange their approaching velocity on collision", () => {
  const left = { id: "left", x: 45, y: 50, vx: 18, vy: 0, radius: 10 };
  const right = { id: "right", x: 55, y: 50, vx: -18, vy: 0, radius: 10 };
  stepFloatBodies([left, right], { width: 100, height: 100 }, 0);
  assert.ok(left.x <= 40 && right.x >= 60, "overlap is fully separated");
  assert.ok(left.vx < 0 && right.vx > 0, "approaching bodies bounce apart");
});

test("dense motion remains finite and bounded over time", () => {
  const bodies = Array.from({ length: 18 }, (_, index) => {
    const motion = motionForIdentity(`body-${index}`);
    return {
      id: `body-${index}`,
      x: 20 + (index % 6) * 32,
      y: 20 + Math.floor(index / 6) * 32,
      radius: 10,
      ...motion,
    };
  });

  for (let frame = 0; frame < 600; frame += 1) {
    stepFloatBodies(bodies, { width: 220, height: 140 }, 1 / 60);
  }

  bodies.forEach((body) => {
    assert.ok(Number.isFinite(body.x) && Number.isFinite(body.y));
    assert.ok(Number.isFinite(body.vx) && Number.isFinite(body.vy));
    assert.ok(body.x >= body.radius && body.x <= 220 - body.radius);
    assert.ok(body.y >= body.radius && body.y <= 140 - body.radius);
  });
});

test("BlobScene drives containers from the floating field without polling snap-back", async () => {
  const sceneURL = new URL(
    "../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js",
    import.meta.url,
  );
  const source = await readFile(sceneURL, "utf8");
  // Assert the scene pulls its motion primitives from motion.js with a
  // cache-buster, without freezing either the version or the exact import list —
  // pinning both meant adding one export broke an unrelated motion assertion.
  const motionImport = source.match(/import \{([^}]+)\} from "\.\/motion\.js\?v=[\w.-]+"/);
  assert.ok(motionImport, "BlobScene must import motion.js with a cache-buster");
  for (const symbol of [
    "allocateProcessPalettes",
    "blobPixelColor",
    "buildFloatField",
    "identityKeyForProcess",
    "retainLivePaletteAssignments",
    "stepFloatBodies",
  ]) {
    assert.ok(motionImport[1].includes(symbol), `BlobScene must import ${symbol}`);
  }
  assert.match(source, /layoutFor\(world\)[\s\S]*return buildFloatField\(/);
  assert.match(source, /update\(_time, deltaMs\)[\s\S]*stepFloatBodies\(/);
  assert.match(source, /this\.ownProcessPalettes = allocateProcessPalettes\(\s*layout\.map\(\(node\) => node\.id\)\.filter\(\(id\) => !parents\.has\(id\)\),\s*previous,\s*\)/,
    "only independently colored nodes consume slots");
  assert.match(source, /this\.processPalettes = inheritParentPalettes\(this\.ownProcessPalettes, parents\)/,
    "every drawn node gets either its own palette or its root's palette");
  assert.match(source, /retainedIds = new Set\(\[\.\.\.liveIds, \.\.\.this\.nodes\.keys\(\)\]\.filter\(\(id\) => !parents\.has\(id\)\)\)[\s\S]*retainLivePaletteAssignments\(this\.ownProcessPalettes, retainedIds\)/,
    "polling retains only independent palettes for live or actively despawning nodes");
  assert.match(source, /this\.processPalettes\.get\(processId\)/);
  assert.match(source, /available:\s*0xffffff/,
    "available processes retain their individual colors; sleep decoration carries status");
  assert.match(source, /unknown:\s*0x[0-9a-f]+/i,
    "unknown authority is rendered explicitly rather than inheriting available styling");
  // This assertion used to be inverted — it FORBADE the sleep glyph, on the
  // grounds that it was an "unreadable tiny text artifact". That is how the
  // glyph came to be deleted and stayed deleted: the removal was locked in by
  // a test. It returned in s110 and evolved in s111 into the anime-style
  // emanating z-z-Z stack (three staggered glyphs); the assertion guards the
  // stack's presence so a cleanup can never silently strip resting blobs of
  // their sleep signal again.
  assert.match(source, /createSleepGlyphs\(/,
    "resting blobs must carry the emanating sleep-glyph stack");
  assert.match(source, /\["z", "z", "Z"\]/,
    "the sleep stack is the three-glyph anime z-z-Z");
  assert.match(source, /identityKeyForProcess\(projectName\)/,
    "texture keys use the complete process identity rather than a collidable hash");
  assert.match(source, /releaseProcessResources\(id\)[\s\S]*getTextureKeys\(\)[\s\S]*textures\.remove\(key\)/,
    "departed identity textures are evicted after safe despawn");

  const updateNode = source.match(/updateNode\(view, node\) \{([\s\S]*?)\n  \}\n\n  \/\/ v0\.4: brief/)?.[1] ?? "";
  assert.ok(updateNode, "updateNode remains inspectable");
  assert.doesNotMatch(updateNode, /targets:\s*view\.container/,
    "state polling must not tween a moving container back to a layout coordinate");
});

test("BlobScene carries the s111 interaction + fill features", async () => {
  const sceneURL = new URL(
    "../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js",
    import.meta.url,
  );
  const source = await readFile(sceneURL, "utf8");

  // Context fill: the texture key quantizes the fill level and the drawer fills
  // bottom-up. Restored from the original standalone Blob World — do not let a
  // "sprites must stay solid" cleanup delete it again (the empty pixels render
  // dark ink, not holes; see motion.js EMPTY_BODY).
  assert.match(source, /textureKeyFor\(projectName, role, contextBucket/,
    "texture identity must carry the context-fill bucket");
  assert.match(source, /const filledFromY = size - Math\.round/,
    "drawBlobTexture must fill the body bottom-up from the context level");
  assert.match(source, /y >= filledFromY/,
    "per-pixel fill decision must reach blobPixelColor");
  assert.match(source, /SPRITE_GRIDS\["blob-round-parent"\], 0, true\)/,
    "the empty-world guardian is drawn empty (fill 0), as in the original");

  // Drag: blobs are grabbable, and the held blob is re-pinned after the physics
  // step so it acts as an infinite mass rather than being shoved by neighbors.
  assert.match(source, /setInteractive\(\{ useHandCursor: true, draggable: true \}\)/,
    "blob sprites must be draggable");
  for (const event of ["dragstart", "drag", "dragend"]) {
    assert.match(source, new RegExp(`this\\.input\\.on\\("${event}"`),
      `scene must handle ${event}`);
  }
  assert.match(source, /clampedDragPoint/,
    "dragged blobs stay inside the same wall bounds their wandering respects");

  // Peer-machine blobs wear grey names; local names stay white.
  assert.match(source, /node\.remote \? REMOTE_LABEL_COLOR : "#f2f6fb"/,
    "remote blobs must be visually distinguished by a grey label");

  // The hide-sleepers toggle (?awake=1) filters the world through the pure
  // awakeOnlyWorld helper before layout, so sleeping fleets collapse to the
  // "no active sessions" guardian.
  assert.match(source, /this\.awakeOnly = params\.get\("awake"\) === "1"/,
    "the scene must read the awake-only query flag");
  assert.match(source, /this\.awakeOnly \? awakeOnlyWorld\(rawWorld\) : rawWorld/,
    "renderWorld must apply the awake-only filter before layout");

  // Sleep and work decorations are animated: the z-z-Z stack pulses each
  // glyph on a staggered phase (the anime "emanating" effect) and the
  // monitor's cursor blinks while the blob works. All decoration tweens are
  // ALWAYS-RUNNING — visibility gates their rendering — because the paused-
  // then-resumed first cut shipped a visibly static zzZ (s111): a decoration
  // tween must never depend on state-branch bookkeeping to be alive.
  const sleepGlyphsBlock = source.match(/createSleepGlyphs\(x, y, fontSize\) \{([\s\S]*?)\n  \}/)?.[1] ?? "";
  assert.ok(sleepGlyphsBlock, "the sleep-glyph factory remains inspectable");
  assert.doesNotMatch(sleepGlyphsBlock, /paused/,
    "the sleep-glyph tweens must run unconditionally, never gated on resume choreography");
  assert.match(sleepGlyphsBlock, /delay: \(index \* period\) \/ 3/,
    "the three glyphs pulse on staggered phases so the sleep reads as emanating");
  const cursorBlock = source.match(/const cursorBlinkTween = this\.tweens\.add\(\{([\s\S]*?)\}\);/)?.[1] ?? "";
  assert.ok(cursorBlock, "the monitor cursor blinks while working");
  assert.match(cursorBlock, /targets: workCursor/,
    "the blink tween drives the dedicated cursor graphics");
  assert.doesNotMatch(cursorBlock, /paused/,
    "the cursor blink must run unconditionally, never gated on resume choreography");

  // Hermes renders as the triangle family (▽ — full-width eye rows, fill rises
  // from the point), alongside round (claude) and square (codex).
  for (const key of ["blob-triangle-parent", "blob-triangle-helper", "blob-triangle-worker"]) {
    assert.ok(source.includes(`"${key}"`), `sprite grids must include ${key}`);
  }
  assert.match(source, /shapeForNode\(\{ provider, kind \}\)/,
    "textures pick their sprite family through motion.js shapeForNode");
  assert.ok(source.includes('"blob-robot-worker"'), "side-script robots have their own sprite grid");
  assert.match(source, /node\.kind === "robot"\) this\.pauseWorkTweens\(view\)/,
    "a working robot never runs the monitor pulse (its antenna LED would drift)");

  // Sleeping blobs sit a notch dimmer than working ones so activity catches
  // the eye first; the fade is body-only (labels stay fully readable).
  assert.match(source, /setAlpha\(isSleeping\(node\) \? SLEEP_BODY_ALPHA : 1\)/,
    "available blobs must render slightly faded relative to working blobs");
});

test("BlobScene backdrop is the CRT ops-room, not the cave", async () => {
  const sceneURL = new URL(
    "../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js",
    import.meta.url,
  );
  const source = await readFile(sceneURL, "utf8");

  // s111 owner pick: the cave backdrop was replaced by a CRT ops-room — a
  // phosphor grid behind the blobs, scanlines OVER the whole scene (that
  // overlay is what makes it a CRT rather than wallpaper), a slow additive
  // raster sweep, and a Bayer-dithered pixel vignette in the corners.
  assert.doesNotMatch(source, /cave-tile/, "the cave backdrop is retired");
  assert.match(source, /this\.textures\.get\("crt-grid-tile"\)\.getSourceImage\(\)/);
  assert.match(source, /createPattern\(tile, "repeat"\)/, "the static grid is tiled once as part of the vignette");
  assert.doesNotMatch(source, /this\.add\.tileSprite/, "no full-viewport tile sprites re-render on every frame");
  const page = await readFile(new URL("../index.html", sceneURL), "utf8");
  const overlay = page.match(/#game::after\s*\{([\s\S]*?)\}/)?.[1] ?? "";
  assert.match(overlay, /pointer-events: none/, "the scanline layer lets drags through");
  assert.match(overlay, /repeating-linear-gradient\(to bottom, transparent 0 2px, rgba\(0,0,0,0\.088\) 2px 3px\)/,
    "the same scanlines overlay all the sprites and labels");
  assert.match(source, /BAYER_4X4/, "the vignette is ordered-dithered, keeping the pixel vibe");
  assert.match(source, /crt-vignette-\$\{w\}x\$\{h\}/,
    "the vignette texture is keyed per screen size");
  // Round-9 owner report: the stipple dots crawled over blobs parked near an
  // edge when the vignette overlaid the scene. It darkens the BACKDROP only —
  // above the grid, below every blob; only the uniform scanlines sit on top.
  const vignetteBlock = source.match(/drawVignette\(width, height\) \{([\s\S]*?)\n  \}/)?.[1] ?? "";
  assert.ok(vignetteBlock, "the vignette builder remains inspectable");
  assert.match(vignetteBlock, /setDepth\(-9\)/,
    "the dithered vignette sits behind the blobs, never over their sprites");
  assert.match(source, /this\.textures\.remove\(staleKey\)/,
    "stale vignette sizes evict their canvas texture");

  // The raster sweep is a pure decoration: per the s111 rule its tween is
  // ALWAYS-RUNNING — visibility/alpha carry the effect, never resume
  // choreography.
  const sweepBlock = source.match(/this\.sweepTween = this\.tweens\.add\(\{([\s\S]*?)\}\);/)?.[1] ?? "";
  assert.ok(sweepBlock, "the raster sweep tween remains inspectable");
  assert.doesNotMatch(sweepBlock, /paused/,
    "the sweep must run unconditionally, never gated on resume choreography");
  assert.match(sweepBlock, /repeat: -1/, "the sweep loops forever");
});

test("work-badge geometry stays synchronized between layout.js and motion.js", async () => {
  // The 0.65 unit factor (s111 "monitor slightly bigger") lives in BOTH
  // layout.js workDecorationGeometryFor (render) and motion.js visualBoundsFor
  // (wall bounds). The s110 typography bump drifted exactly this way — one side
  // updated, the other stale — so the factor is asserted in both sources.
  for (const rel of ["scenes/layout.js", "scenes/motion.js"]) {
    const url = new URL(`../../visualizer/visualizer/BlobWorldWeb/${rel}`, import.meta.url);
    const source = await readFile(url, "utf8");
    assert.match(source, /scale \* 0\.65/, `${rel} must carry the shared work-badge unit factor`);
  }
});

test("label typography and gaps stay synchronized between BlobScene and the live bounds math", async () => {
  // The s110 drift: TYPO was bumped to compact 10/9/8 while visualBoundsFor
  // kept 8/7/6, so resting compact labels clipped at the walls. The dead
  // computeLayout path the bump originally landed on is retired (F-093);
  // visualBoundsFor is now the one place wall bounds read label metrics, so its
  // inline sizes are asserted against BlobScene.TYPO and layout.js labelGapFor.
  const sceneSource = await readFile(new URL(
    "../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js", import.meta.url), "utf8");
  const motionSource = await readFile(new URL(
    "../../visualizer/visualizer/BlobWorldWeb/scenes/motion.js", import.meta.url), "utf8");

  const typoFor = (mode) => {
    const block = sceneSource.match(new RegExp(`${mode}: \\{([\\s\\S]*?)\\}`))?.[1] ?? "";
    assert.ok(block, `BlobScene.TYPO.${mode} remains inspectable`);
    const read = (key) => Number(block.match(new RegExp(`${key}: (\\d+)`))?.[1]);
    return {
      parent: read("parentLabel"),
      helper: read("helperLabel"),
      worker: read("workerLabel"),
      sleep: read("sleep"),
    };
  };
  const desktop = typoFor("desktop");
  const compact = typoFor("compact");

  const labelSize = motionSource.match(
    /const labelSize = compact\s*\? \(node\.role === "parent" \? (\d+) : node\.role === "helper" \? (\d+) : (\d+)\)\s*: \(node\.role === "parent" \? (\d+) : node\.role === "helper" \? (\d+) : (\d+)\)/,
  );
  assert.ok(labelSize, "visualBoundsFor's label sizes remain inspectable");
  assert.deepEqual(
    labelSize.slice(1).map(Number),
    [compact.parent, compact.helper, compact.worker,
      desktop.parent, desktop.helper, desktop.worker],
    "visualBoundsFor label sizes must match BlobScene.TYPO in both modes",
  );

  const sleepSize = motionSource.match(/const sleepSize = compact \? (\d+) : (\d+)/);
  assert.ok(sleepSize, "visualBoundsFor's sleep-glyph size remains inspectable");
  assert.deepEqual(
    sleepSize.slice(1).map(Number),
    [compact.sleep, desktop.sleep],
    "visualBoundsFor sleep size must match BlobScene.TYPO.sleep in both modes",
  );

  const labelGap = motionSource.match(
    /const labelGap = compact\s*\? \(node\.role === "worker" \? (\d+) : (\d+)\)\s*: (\d+)/,
  );
  assert.ok(labelGap, "visualBoundsFor's label gaps remain inspectable");
  assert.deepEqual(
    labelGap.slice(1).map(Number),
    [labelGapFor("worker", true), labelGapFor("parent", true), labelGapFor("parent", false)],
    "visualBoundsFor label gaps must match the layout.js labelGapFor the scene renders with",
  );
});

test("label truncation budget is role-aware and bounds charge for the actual label", () => {
  const worldFor = (label) => ({
    projects: [{
      name: "truncation",
      parent: { ...session("root-blob", "claude", "parent"), label },
      helpers: [],
      looseWorkers: [{ ...session("kid-blob", "claude", "worker"), label: "a-worker-name" }],
    }],
  });

  const compactNodes = buildFloatField(worldFor("Services Hub"), VIEWPORT, { compact: true });
  const compactRoot = compactNodes.find((node) => node.id === "root-blob");
  const compactKid = compactNodes.find((node) => node.id === "kid-blob");
  // "Services Hub" is 12 chars — the old flat cap of 8 rendered it "servi...";
  // roots now get 14 compact / 18 desktop, workers 10 / 12.
  assert.equal(compactRoot.labelMaxLength, 14);
  assert.equal(compactKid.labelMaxLength, 10);

  const desktopNodes = buildFloatField(worldFor("Services Hub"), { width: 900, height: 600 }, {});
  assert.equal(desktopNodes.find((node) => node.id === "root-blob").labelMaxLength, 18);
  assert.equal(desktopNodes.find((node) => node.id === "kid-blob").labelMaxLength, 12);

  // Wall bounds scale with the rendered label, so "S01" doesn't pay clearance
  // for a 14-glyph box while a long name still keeps its glyphs inside walls.
  // Compared on sleeping roots — a working root's monitor badge extent
  // dominates boundX and would mask the label term for both.
  const sleepingWorldFor = (label) => {
    const world = worldFor(label);
    world.projects[0].parent.status = "available";
    return world;
  };
  const shortRoot = buildFloatField(sleepingWorldFor("S01"), VIEWPORT, { compact: true })
    .find((node) => node.id === "root-blob");
  const longRoot = buildFloatField(sleepingWorldFor("Services Hub"), VIEWPORT, { compact: true })
    .find((node) => node.id === "root-blob");
  assert.ok(shortRoot.boundX < longRoot.boundX,
    "a 3-glyph label must reserve less wall clearance than a 12-glyph label");
});

test("shapeForNode: robots first, then provider families", () => {
  assert.equal(shapeForNode({ kind: "robot", provider: "codex" }), "robot");
  assert.equal(shapeForNode({ provider: "codex" }), "square");
  assert.equal(shapeForNode({ provider: "hermes" }), "triangle");
  assert.equal(shapeForNode({ provider: "opencode" }), "round");
  assert.equal(shapeForNode({ provider: null }), "round");
});

test("buildFloatField caps by tier: every root survives before any child", () => {
  const big = {
    id: "big", name: "big",
    parent: { id: "big", label: "big", status: "working", provider: "claude" },
    helpers: [],
    looseWorkers: Array.from({ length: MAX_FLOAT_BODIES + 5 }, (_, i) => ({
      id: `big-c${i}`, label: `big A${i}`, status: "working", provider: "claude",
    })),
  };
  const later = Array.from({ length: 10 }, (_, i) => ({
    id: `h${i}`, name: `h${i}`,
    parent: { id: `h${i}`, label: `h${i}`, status: "available", provider: "hermes" },
    helpers: [], looseWorkers: [],
  }));
  const field = buildFloatField({ projects: [big, ...later] }, { width: 800, height: 600 });
  const ids = new Set(field.map((node) => node.id));
  for (let i = 0; i < 10; i++) assert.ok(ids.has(`h${i}`), `root h${i} must not hide behind the overflow marker`);
  assert.ok(ids.has("big"));
  assert.equal(field.length, MAX_FLOAT_BODIES);
  assert.ok(ids.has("blob-world-overflow"));
});

test("robots carry no work-monitor clearance and use a cornered wall extent", () => {
  const world = (kind) => ({ projects: [{
    id: "p", name: "p",
    parent: { id: "p", label: "p", status: "working", provider: "claude" },
    helpers: [],
    looseWorkers: [{ id: "x", label: "x", status: "working", provider: "claude", kind }],
  }] });
  const robot = buildFloatField(world("robot"), { width: 800, height: 600 }).find((n) => n.id === "x");
  const agent = buildFloatField(world(undefined), { width: 800, height: 600 }).find((n) => n.id === "x");
  assert.equal(robot.shape, "robot");
  assert.ok(robot.staticBoundX < agent.staticBoundX, "no monitor to clear beside a robot");
});

test("sub-agents and robots inherit the top drawn ancestor's palette", () => {
  // Descendants can appear before their parents, including under a drawn
  // orphan. No borrowed palette takes a slot in the independent allocator.
  const nodes = [
    { id: "worker", parentId: "helper" },
    { id: "job", kind: "robot", parentId: "worker" },
    { id: "orphan", parentId: "not-drawn" },
    { id: "helper", parentId: "root" },
    { id: "orphan-helper", parentId: "orphan" },
    { id: "root" },
  ];
  const parents = paletteParents(nodes);
  assert.deepEqual(parents, new Map([
    ["worker", "root"], ["job", "root"], ["helper", "root"], ["orphan-helper", "orphan"],
  ]));
  const own = allocateProcessPalettes(nodes.map((node) => node.id).filter((id) => !parents.has(id)));
  assert.deepEqual([...own.keys()], ["orphan", "root"]);
  const result = inheritParentPalettes(own, parents);
  for (const id of ["worker", "job", "helper"]) assert.equal(result.get(id), result.get("root"));
  assert.equal(result.get("orphan-helper"), result.get("orphan"));
  assert.notEqual(result.get("orphan"), result.get("root"));
});

test("cycles and self-parent links keep independent palettes", () => {
  const nodes = [
    {id: "a", parentId: "b"}, {id: "b", parentId: "a"},
    {id: "cycle-child", parentId: "a"}, {id: "self", parentId: "self"},
    {id: "root"}, {id: "child", parentId: "root"},
  ];
  const parents = paletteParents(nodes);
  assert.deepEqual(parents, new Map([["child", "root"]]));
  const own = allocateProcessPalettes(nodes.map((node) => node.id).filter((id) => !parents.has(id)));
  const result = inheritParentPalettes(own, parents);
  assert.equal(result.get("child"), result.get("root"));
  assert.equal(new Set(own.values()).size, own.size, "cyclic nodes have distinct own colors");
});

test("the simplified robot keeps its antenna LED and eye rows (s126)", async () => {
  const source = await readFile(new URL(
    "../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js",
    import.meta.url,
  ), "utf8");
  const grid = source.split('"blob-robot-worker": [')[1].split("],")[0];
  const rows = grid.match(/"([.DLBEW]{16})"/g).map((row) => row.slice(1, -1));
  assert.equal(rows.length, 16);
  assert.equal(rows[1].slice(7, 9), "DD", "antenna tip at cols 7-8, row 1 (the LED anchor)");
  assert.equal(rows[6].slice(5, 7), "WW", "eyes at row 6 so the sleep lids still cover them");
  assert.equal(rows[6].slice(9, 11), "WW");
  assert.ok(rows.every((row) => row[0] === "." && row[15] === "."), "no ear bolts at the edges");
  assert.match(source, /\+ `-\$\{palette\.body\.replace\("#", ""\)\}`/,
    "a robot's texture key carries its borrowed color so a color change redraws it");
});
