import { crowdLabelLength, crowdLabelSize, crowdScaleFor, crowdSleepSize, finiteNumber, nameShownFor, viewportSize } from "./layout.js?v=16bit-blob-85";

const TAU = Math.PI * 2;
const WALL_RESTITUTION = 0.92;
const BODY_RESTITUTION = 0.94;
// One normal idle frame at 8 Hz. Background or wake-up gaps are bounded.
const MAX_STEP_SECONDS = 0.125;
const SLEEP_PULSE_SCALE = 1.04;
const WORK_BADGE_PULSE_SCALE = 1.04;
export const CONTAINER_ANIMATION_SCALE = 1.15;

const UNKNOWN_PROCESS_PALETTE = {
  body: "#8b949e",
  highlight: "#c3c8ce",
  dark: "#4b5159",
};

function hashIdentity(value) {
  let hash = 0x811c9dc5;
  for (const character of String(value ?? "process")) {
    hash ^= character.codePointAt(0);
    hash = Math.imul(hash, 0x01000193);
  }
  return hash >>> 0;
}

export function identityKeyForProcess(identity) {
  return Array.from(String(identity ?? "process"), (character) =>
    character.codePointAt(0).toString(16).padStart(6, "0")
  ).join("");
}

function paletteFromBodyValue(value) {
  const components = [(value >>> 16) & 0xff, (value >>> 8) & 0xff, value & 0xff];
  const toHex = (values) => `#${values.map((component) =>
    Math.max(0, Math.min(255, Math.round(component))).toString(16).padStart(2, "0")
  ).join("")}`;
  return {
    body: toHex(components),
    highlight: toHex(components.map((component) => component + (255 - component) * 0.46)),
    dark: toHex(components.map((component) => component * 0.36)),
  };
}

// Neon candidate pool (s111 owner ask: "neon and bright colors wherever
// possible" — the old full-RGB grid included the dim, muddy entries that made
// the field read faded). Candidates are sampled from the bright, saturated
// shell of HSV space, dark-ink hues are dropped by a luminance floor, and a
// greedy pass enforces a minimum pairwise RGB distance so every visible
// process stays tellable apart. The floor is 40 rather than the grid's old 45
// because the neon shell is a thinner slice of color space — the trade buys a
// 131-color pool, which covers the worst-case palette churn (64 visible plus
// 64 mid-despawn in one full-field swap). Fully deterministic: assignment
// stays stable across reloads for a given process set.
const NEON_MIN_DISTANCE = 40;
// Punchier colors (s128, owner: "just the colors of the blobs more neon punchy,
// nothing else"). Each candidate keeps its hue and is pushed this far toward
// full saturation and brightness; sprites, shading ratios, eyes, labels and the
// backdrop are untouched. It squeezes the pool (closest pair 40 → ~18), so the
// allocator below keeps blobs ON SCREEN at least `MIN_ASSIGNED_DISTANCE` apart
// while there is room, and only a very crowded field falls back to closer pairs.
const PUNCH = 0.5;
const MIN_ASSIGNED_DISTANCE = 40;

function hsvToRgb(h, s, v) {
  const c = v * s;
  const x = c * (1 - Math.abs(((h / 60) % 2) - 1));
  const m = v - c;
  let r, g, b;
  if (h < 60) [r, g, b] = [c, x, 0];
  else if (h < 120) [r, g, b] = [x, c, 0];
  else if (h < 180) [r, g, b] = [0, c, x];
  else if (h < 240) [r, g, b] = [0, x, c];
  else if (h < 300) [r, g, b] = [x, 0, c];
  else [r, g, b] = [c, 0, x];
  return [Math.round((r + m) * 255), Math.round((g + m) * 255), Math.round((b + m) * 255)];
}

const PALETTE_CANDIDATES = [];
{
  const accepted = [];
  for (const value of [1.0, 0.88, 0.76, 0.64]) {
    for (const saturation of [1.0, 0.78, 0.56]) {
      for (let hue = 0; hue < 360; hue += 2) {
        const [red, green, blue] = hsvToRgb(hue, saturation, value);
        const luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue;
        if (luminance < 60) continue;
        let separated = true;
        for (const [r, g, b] of accepted) {
          if (Math.hypot(red - r, green - g, blue - b) < NEON_MIN_DISTANCE) {
            separated = false;
            break;
          }
        }
        if (!separated) continue;
        accepted.push([red, green, blue]);
        const [pr, pg, pb] = hsvToRgb(hue, saturation + (1 - saturation) * PUNCH, value + (1 - value) * PUNCH);
        PALETTE_CANDIDATES.push(paletteFromBodyValue((pr << 16) | (pg << 8) | pb));
      }
    }
  }
}

export const MAX_FLOAT_BODIES = 200; // Grid collision broad phase; worst-case pair checks stay <20k/frame.

// Sub-agents and side scripts wear the color of their top drawn ancestor.
// Resolve paths once. Undrawn parents terminate the path; cycles have no root
// and keep the participating nodes (and their descendants) independent.
export function paletteParents(nodes) {
  const drawn = new Map((nodes ?? []).map((node) => [node.id, node.parentId]));
  const roots = new Map();
  const parents = new Map();
  for (const id of drawn.keys()) {
    let current = id;
    const path = new Set();
    while (!roots.has(current) && !path.has(current)) {
      path.add(current);
      const next = drawn.get(current);
      if (!drawn.has(next)) {
        roots.set(current, current);
        break;
      }
      current = next;
    }
    const root = roots.get(current) ?? null;
    for (const node of path) roots.set(node, root);
    if (root !== null && root !== id) parents.set(id, root);
  }
  return parents;
}

export function inheritParentPalettes(assignments, parents) {
  const result = new Map(assignments ?? []);
  for (const [id, root] of parents ?? []) {
    const palette = assignments?.get(root);
    if (palette) result.set(id, palette);
  }
  return result;
}

export function retainLivePaletteAssignments(assignments, liveIds) {
  const retained = new Map();
  for (const [identity, palette] of assignments ?? []) {
    if (liveIds?.has(identity)) retained.set(identity, palette);
  }
  return retained;
}

export function paletteForRenderedStatus(identityPalette, status) {
  return status === "unknown" ? UNKNOWN_PROCESS_PALETTE : identityPalette;
}

// Context-fill "empty" ink (restored from the original standalone Blob World,
// the session’s drawBlobTexture): body pixels above the fill line render in this
// dark tint — never transparent — so a fresh blob keeps a full solid silhouette
// (no punched holes, the complaint that once got the fill deleted outright)
// while visibly reading as "context not yet consumed". The dark outline `D`
// always stays in the identity palette, so an empty blob is still recognizable.
export const EMPTY_BODY = "#1a1028";
export const EMPTY_HIGHLIGHT = "#2b1b42";

export function blobPixelColor(character, identityPalette, status, filled, x, y, sleeping) {
  const palette = paletteForRenderedStatus(identityPalette, status);
  // An unknown blob renders fully in neutral grey regardless of fill: an
  // unreported session must not claim a context level it never sent.
  const isFilled = status === "unknown" ? true : Boolean(filled);
  if (character === "B") return isFilled ? palette.body : EMPTY_BODY;
  if (character === "L") return isFilled ? palette.highlight : EMPTY_HIGHLIGHT;
  if (character === "D") return palette.dark;
  if (character === "E") return sleeping ? (isFilled ? palette.body : EMPTY_BODY) : "#000000";
  if (character === "W") return sleeping ? (isFilled ? palette.body : EMPTY_BODY) : "#ffffff";
  return null;
}

function hexRgb(hex) {
  const value = Number.parseInt(String(hex).slice(1), 16);
  return [(value >>> 16) & 0xff, (value >>> 8) & 0xff, value & 0xff];
}

export function allocateProcessPalettes(identities, existingAssignments = new Map()) {
  const ordered = [...new Set((identities ?? []).map((identity) => String(identity ?? "process")))]
    .sort((left, right) => left < right ? -1 : left > right ? 1 : 0);
  if (ordered.length > PALETTE_CANDIDATES.length) {
    throw new RangeError(`Blob World visible process capacity is ${PALETTE_CANDIDATES.length}`);
  }

  const assigned = new Map(existingAssignments ?? []);
  const candidateByBody = new Map(PALETTE_CANDIDATES.map((palette, index) => [palette.body, index]));
  const usedIndexes = new Set();
  for (const palette of assigned.values()) {
    const index = candidateByBody.get(palette.body);
    if (index !== undefined) usedIndexes.add(index);
  }

  for (const identity of ordered) {
    if (assigned.has(identity)) continue;
    const preferred = hashIdentity(identity) % PALETTE_CANDIDATES.length;
    const tooClose = (index) => {
      const [r, g, b] = hexRgb(PALETTE_CANDIDATES[index].body);
      for (const used of usedIndexes) {
        const [ur, ug, ub] = hexRgb(PALETTE_CANDIDATES[used].body);
        if (Math.hypot(r - ur, g - ug, b - ub) < MIN_ASSIGNED_DISTANCE) return true;
      }
      return false;
    };
    let selectedIndex = -1;
    // First pass keeps on-screen colors well apart; only a field too crowded
    // for that takes the nearest free color.
    for (const spaced of [true, false]) {
      for (let offset = 0; offset < PALETTE_CANDIDATES.length; offset += 1) {
        const index = (preferred + offset) % PALETTE_CANDIDATES.length;
        if (!usedIndexes.has(index) && (!spaced || !tooClose(index))) {
          selectedIndex = index;
          break;
        }
      }
      if (selectedIndex >= 0) break;
    }
    if (selectedIndex < 0) {
      throw new RangeError("Blob World process palette exhausted");
    }
    assigned.set(identity, PALETTE_CANDIDATES[selectedIndex]);
    usedIndexes.add(selectedIndex);
  }

  return assigned;
}

// A blob's resting pace is its identity's own, so the field keeps its calm
// character. Working blobs cruise faster than sleeping ones, which is the whole
// point: motion should read as activity from across the room, before you read a
// single label.
export const AWAKE_SPEED_MULTIPLIER = 2.6;
// How quickly a body converges on its resting pace. Waking up is brisk; settling
// back down is deliberately slow, so a nudge from a passing blob stays visible
// for a few seconds instead of being erased on the next frame. That decay IS the
// bump: sleepers keep their slow drift but skitter when something hits them.
const SPEED_GAIN_PER_SECOND = 0.9;
const SPEED_DECAY_PER_SECOND = 0.22;

export function restingSpeedForIdentity(identity) {
  return 12 + ((hashIdentity(identity) >>> 12) % 15);
}

export function targetSpeedFor(identity, status) {
  const resting = restingSpeedForIdentity(identity);
  return status === "working" ? resting * AWAKE_SPEED_MULTIPLIER : resting;
}

export function motionForIdentity(identity, status) {
  const hash = hashIdentity(identity);
  const angle = ((hash % 3600) / 3600) * TAU;
  const speed = targetSpeedFor(identity, status);
  return {
    vx: Math.cos(angle) * speed,
    vy: Math.sin(angle) * speed,
    targetSpeed: speed,
  };
}

/// Eases one body's speed toward its target without touching its heading, so
/// collisions keep deciding where things go and this only decides how fast.
export function relaxSpeed(body, deltaSeconds) {
  const target = Number(body?.targetSpeed);
  if (!Number.isFinite(target) || target <= 0) return;
  const speed = Math.hypot(body.vx, body.vy);
  if (speed <= 1e-4) {
    // A body stopped dead by a head-on bounce would otherwise never recover a
    // heading. Restart it along its identity angle rather than leaving it stuck.
    const angle = ((hashIdentity(body.id) % 3600) / 3600) * TAU;
    body.vx = Math.cos(angle) * target;
    body.vy = Math.sin(angle) * target;
    return;
  }
  const rate = speed > target ? SPEED_DECAY_PER_SECOND : SPEED_GAIN_PER_SECOND;
  const blend = Math.min(1, Math.max(0, rate * deltaSeconds));
  const next = speed + (target - speed) * blend;
  const factor = next / speed;
  body.vx *= factor;
  body.vy *= factor;
}

function flattenedNodes(world) {
  const nodes = [];
  for (const project of world?.projects ?? []) {
    if (project.parent) {
      nodes.push({ ...project.parent, role: "parent", projectName: project.name });
    }
    for (const helper of project.helpers ?? []) {
      nodes.push({ ...helper, role: "helper", projectName: project.name });
      for (const worker of helper.workers ?? []) {
        nodes.push({ ...worker, role: "worker", projectName: project.name });
      }
    }
    for (const worker of project.looseWorkers ?? []) {
      nodes.push({ ...worker, role: "worker", projectName: project.name });
    }
  }
  return nodes;
}

function scaleFor(role, compact) {
  return compact
    ? (role === "parent" ? 4 : role === "helper" ? 3 : 2)
    : (role === "parent" ? 6 : role === "helper" ? 4 : 3);
}

// Sprite family: robots (side scripts, s125) first, then provider shapes.
export function shapeForNode(node) {
  if (node?.kind === "robot") return "robot";
  if (node?.provider === "codex") return "square";
  if (node?.provider === "hermes") return "triangle";
  return "round";
}

function visualBoundsFor(node, scale, compact, crowd = 1, hideNames = false, helperNamesFit = true) {
  const pulsedScale = node.status === "available" ? SLEEP_PULSE_SCALE : 1;
  // Blob-blob collisions hug the BODY (s111 owner ask — the old √2
  // circumscribed radius kept cornered neighbors a full body apart, which read
  // as a huge invisible box in the small pane): round bodies are exactly the
  // 8-radius circle; the square uses 9 (edge contact keeps a hair of air,
  // corner-to-corner contact overlaps a hair — invisible in motion); the squat
  // triangle's full-width base makes 8 its true side-contact radius. Wall
  // clearance is charged separately below with the sprite's true corner
  // extent, so a cornered body still can't poke offscreen.
  const robot = node.kind === "robot";
  const cornered = robot || node.provider === "codex" || node.provider === "hermes";
  const radius = (!robot && node.provider === "codex" ? 9 : 8) * scale * pulsedScale;
  const spriteExtent = (cornered ? 8 * Math.SQRT2 : 8) * scale * pulsedScale;
  // These metrics MUST mirror the live render path — BlobScene.TYPO for sizes,
  // layout.js labelGapFor for gaps, and the label's stroke width. The s110
  // typography bump (compact labels 10/9/8) once landed only on layout.js's
  // dead computeLayout path (retired, F-093) while this live bounds math kept
  // the old 8/7/6, so resting compact labels clipped at the walls.
  const labelSize = compact
    ? (node.role === "parent" ? 10 : node.role === "helper" ? 9 : 8)
    : (node.role === "parent" ? 12 : node.role === "helper" ? 10 : 8);
  // Truncation budget (s111, owner ask): the flat 8/12 cap turned every Hermes
  // profile and project name into "servi..." — the field has the space, so
  // roots/helpers get 14/18 and workers keep a tighter budget. Wall bounds
  // are charged for the ACTUAL rendered label (min of real length and cap), so
  // short names like "api" no longer pay wall clearance for a 14-glyph box.
  const labelMaxLength = compact
    ? (node.role === "worker" ? 10 : 14)
    : (node.role === "worker" ? 12 : 18);
  // A crowded field (round 2) draws smaller, shorter names; BlobScene renders
  // the exact size and budget returned here (node.labelSize/labelMaxLength).
  const shownLabelSize = crowdLabelSize(labelSize, crowd);
  const shownLabelMaxLength = crowdLabelLength(labelMaxLength, crowd);
  const labelLength = Math.min(String(node.label ?? "session").length, shownLabelMaxLength);
  const labelGap = compact
    ? (node.role === "worker" ? 4 : 6)
    : 10;
  const labelStroke = Math.max(2, Math.round(shownLabelSize / 3));
  // Hidden names (round 2, #24, or a helper's name in a dense field) take no
  // wall clearance at all.
  const nameShown = nameShownFor(node.role, helperNamesFit, hideNames);
  // A crowded field puts each name on a plate 3px wider each side
  // (BlobScene NAME_PLATE_PAD_X).
  const platePad = crowd < 1 ? 3 : 0;
  const labelHalfWidth = !nameShown
    ? 0
    : (Math.ceil(labelLength * shownLabelSize / 2) + labelStroke + platePad) * pulsedScale;
  const labelBottom = !nameShown
    ? 0
    : (8 * scale + labelGap + shownLabelSize + labelStroke) * pulsedScale;

  // Sleep decoration (sleeping blobs only): the emanating z-z-Z stack anchors
  // at (halfH*0.72, -halfH*0.85) and steps up-and-right per glyph
  // (dx = i·0.62·size, dy = -i·0.78·size, largest glyph ≈ 1.16·size, tween
  // rise 3px) — see BlobScene.createSleepGlyphs; these terms MUST cover that
  // geometry or the stack clips at the walls. Width keeps the 3×size envelope
  // (stack spans ≈ 2.4×size); height reserves the full climb.
  const sleepSize = compact ? 10 : 13;
  const shownSleepSize = crowdSleepSize(sleepSize, crowd);
  const sleepExtentX = node.status === "available"
    ? (8 * scale * 0.72 + 3 * shownSleepSize) * pulsedScale
    : 0;
  const sleepExtentY = node.status === "available"
    ? (8 * scale * 0.85 + 2.2 * shownSleepSize + 4) * pulsedScale
    : 0;

  let workExtent = spriteExtent;
  let workYExtent = spriteExtent;
  // Robots carry no work monitor (they ARE the machine; their antenna blinks).
  if (node.status === "working" && node.kind !== "robot") {
    // MUST mirror layout.js workDecorationGeometryFor — the 0.65 factor is the
    // s111 "monitor slightly bigger" bump and both sides move together.
    const unit = Math.max(compact ? 1 : 2, Math.round(scale * 0.65));
    const workX = Math.round(6 * scale);
    const workWidth = 12 * unit;
    const workHeight = 9 * unit;
    const workY = -Math.round(workHeight * 0.4);
    const workBottom = workY + workHeight + 4 * unit;
    workExtent = (workX + unit + workWidth) * WORK_BADGE_PULSE_SCALE;
    workYExtent = Math.max(
      Math.abs(-3 + workY * WORK_BADGE_PULSE_SCALE),
      Math.abs(-3 + workBottom * WORK_BADGE_PULSE_SCALE),
    );
  }

  // Name keep-out (round 2 review): the box a shown name occupies under the
  // body, and the BODY box (sprite plus shadow) that stepFloatBodies keeps out
  // of every other shown name. Round 3: the keep-out used to charge the whole
  // "ink" (zzZ stack and work monitor too), boxes up to 1.5x the body that
  // left no room in a crowd, so shapes jammed in pockets between names and
  // shook in place (owner: "an absolute seizure"). A zzZ or monitor passing
  // under a name is harmless: names draw on their own layer above every shape.
  const labelTop = !nameShown ? 0 : (8 * scale + labelGap - labelStroke) * pulsedScale;
  const bodyHalf = 8 * scale * pulsedScale;
  const inkHalfWidth = bodyHalf;
  const inkTop = -bodyHalf;
  const inkBottom = bodyHalf + 6;

  const staticBoundX = Math.max(spriteExtent, labelHalfWidth, workExtent, sleepExtentX);
  const staticBoundY = Math.max(spriteExtent, labelBottom, workYExtent, sleepExtentY);
  return {
    // Owner 2026-10-05: blobs touch when their bodies touch. The 1.15 spawn/
    // despawn pop is a 80 ms tween, so only the WALL bounds reserve it; the
    // collision radius is the drawn body itself (it used to carry the pop too,
    // a 15% invisible ring that made rows push each other before touching).
    radius,
    staticBoundX,
    staticBoundY,
    boundX: staticBoundX * CONTAINER_ANIMATION_SCALE,
    boundY: staticBoundY * CONTAINER_ANIMATION_SCALE,
    labelMaxLength: shownLabelMaxLength,
    labelSize: shownLabelSize,
    sleepSize: shownSleepSize,
    nameShown,
    labelHalfWidth,
    labelTop,
    labelBottom,
    inkHalfWidth,
    inkTop,
    inkBottom,
  };
}

// Which nodes survive the MAX_FLOAT_BODIES cap: every root first, then
// helpers, then workers, each tier in project order. Slicing the plain
// project-order list let one root with dozens of children push whole later
// projects behind the "+N more" marker (a session vanished while another
// session's helpers stayed on screen).
function cappedByTier(allNodes, keep) {
  if (allNodes.length <= keep) return allNodes;
  const tierOf = (node) => (node.role === "parent" ? 0 : node.role === "helper" ? 1 : 2);
  const kept = new Set(
    allNodes
      .map((node, index) => ({ index, tier: tierOf(node) }))
      .sort((a, b) => a.tier - b.tier || a.index - b.index)
      .slice(0, keep)
      .map((entry) => entry.index),
  );
  return allNodes.filter((_, index) => kept.has(index));
}

export function buildFloatField(world, viewport, options = {}) {
  const allNodes = flattenedNodes(world);
  if (allNodes.length === 0) return [];

  const overflowCount = allNodes.length > MAX_FLOAT_BODIES
    ? allNodes.length - (MAX_FLOAT_BODIES - 1)
    : 0;
  const nodes = overflowCount > 0
    ? [
        ...cappedByTier(allNodes, MAX_FLOAT_BODIES - 1),
        {
          id: "blob-world-overflow",
          label: `+${overflowCount} more`,
          status: "unknown",
          // No provider: the overflow marker is a decoration, not a session,
          // so it takes the neutral round body rather than any family shape.
          provider: null,
          role: "parent",
          projectName: "Overflow",
          parentId: null,
          context: 0,
          overflowCount,
        },
      ]
    : allNodes;

  const { width, height } = viewportSize(viewport);
  const compact = Boolean(options.compact);
  const columns = Math.max(1, Math.ceil(Math.sqrt(nodes.length * width / height)));
  const rows = Math.max(1, Math.ceil(nodes.length / columns));
  const cellWidth = width / columns;
  const cellHeight = height / rows;
  const hideNames = Boolean(options.hideNames);
  // Crowd sizing (round 2): ordinary sizing while the bodies fit; past that,
  // every shape shrinks together by the stepped crowdScaleFor factor, judged
  // against THIS viewport — so the small pane and a phone shrink sooner than
  // the big window does.
  // Names reserve their own space (round 2 review), so the room they need
  // counts toward the crowd. Helper names show only if EVERY name fits at
  // normal size with room to spare (twice its box: names that only just fit
  // still jostle); otherwise only session and helper names are charged.
  const normal = nodes.map((node) => visualBoundsFor(node, scaleFor(node.role, compact), compact, 1, hideNames));
  // Crowd sizing still budgets the spawn-pop margin, so the field shrinks at
  // the same headcounts as before; only the contact distance got tighter.
  const radii = normal.map((bounds) => bounds.radius * CONTAINER_ANIMATION_SCALE);
  const nameAreaOf = (keep) => normal.reduce((sum, bounds, index) => (
    !bounds.nameShown || !keep(nodes[index])
      ? sum
      : sum + 2 * bounds.labelHalfWidth * (bounds.labelBottom - bounds.labelTop)
  ), 0);
  const allNamesArea = nameAreaOf(() => true);
  const helperNamesFit = !hideNames
    && crowdScaleFor(radii, { width, height }, HELPER_NAME_ROOM * allNamesArea) >= 1;
  const crowd = crowdScaleFor(radii, { width, height },
    helperNamesFit ? allNamesArea : nameAreaOf((node) => node.role !== "worker"));
  const shown = nodes.map((node) =>
    visualBoundsFor(node, scaleFor(node.role, compact) * crowd, compact, crowd, hideNames, helperNamesFit));
  // Round 3: names only keep clear while the field has room for them. Names
  // keep a readable floor (8px, 6 glyphs) while bodies keep shrinking, so a
  // crowded field's bodies plus names can outgrow the room the crowd scale
  // reserved; a keep-out that cannot be met only shoves shapes back and forth.
  // Past NAME_KEEP_OUT_FILL bodies may pass under names (names stay readable
  // on their own layer and plate) and names only keep apart from each other;
  // past NAMES_APART_FILL even that stops and shapes just collide as bodies.
  const nameArea = shown.reduce((sum, bounds) => sum
    + (bounds.nameShown ? 2 * bounds.labelHalfWidth * (bounds.labelBottom - bounds.labelTop) : 0), 0);
  const bodyArea = shown.reduce((sum, bounds) => sum + (2 * bounds.radius * CONTAINER_ANIMATION_SCALE) ** 2, 0);
  const nameKeepOut = bodyArea + nameArea <= NAME_KEEP_OUT_FILL * width * height;
  const namesApart = nameKeepOut || nameArea <= NAMES_APART_FILL * width * height;

  const field = nodes.map((node, index) => {
    const scale = scaleFor(node.role, compact) * crowd;
    const visualBounds = shown[index];
    const { radius, boundX, boundY } = visualBounds;
    const column = index % columns;
    const row = Math.floor(index / columns);
    const jitterHash = hashIdentity(node.id);
    const jitterX = (((jitterHash & 0xff) / 255) - 0.5) * Math.max(0, cellWidth - boundX * 2) * 0.3;
    const jitterY = ((((jitterHash >>> 8) & 0xff) / 255) - 0.5) * Math.max(0, cellHeight - boundY * 2) * 0.3;
    const x = Math.max(boundX, Math.min(width - boundX, (column + 0.5) * cellWidth + jitterX));
    const y = Math.max(boundY, Math.min(height - boundY, (row + 0.5) * cellHeight + jitterY));
    return {
      ...node,
      x,
      y,
      scale,
      radius,
      staticBoundX: visualBounds.staticBoundX,
      staticBoundY: visualBounds.staticBoundY,
      boundX,
      boundY,
      shape: shapeForNode(node),
      labelMaxLength: visualBounds.labelMaxLength,
      labelSize: visualBounds.labelSize,
      sleepSize: visualBounds.sleepSize,
      nameShown: visualBounds.nameShown,
      labelHalfWidth: visualBounds.labelHalfWidth,
      labelTop: visualBounds.labelTop,
      labelBottom: visualBounds.labelBottom,
      inkHalfWidth: visualBounds.inkHalfWidth,
      inkTop: visualBounds.inkTop,
      inkBottom: visualBounds.inkBottom,
      nameKeepOut,
      namesApart,
      crowd,
      overflowCount: node.overflowCount ?? 0,
      bobRange: 0,
      ...motionForIdentity(node.id, node.status),
    };
  });
  // Spawn positions start from a grid; relax them (positions only, no time
  // passes) so a crowded field opens with names already clear instead of
  // shoving shapes apart in its first frames.
  const settling = field.map((node) => ({ ...node, vx: 0, vy: 0 }));
  for (let pass = 0; pass < SETTLE_PASSES; pass += 1) {
    stepFloatBodies(settling, { width, height }, 0);
  }
  settling.forEach((settled, index) => {
    field[index].x = settled.x;
    field[index].y = settled.y;
  });
  return field;
}

const SETTLE_PASSES = 24;
const HELPER_NAME_ROOM = 3;
// Measured (Tests/BlobWorldWeb/round3.test.js): up to ~46% of the viewport in
// bodies plus names, shapes wander as freely with the keep-out as without it;
// names alone can keep apart up to ~32% of it in names.
export const NAME_KEEP_OUT_FILL = 0.46;
export const NAMES_APART_FILL = 0.32;

// One wall contract for simulation, spawning and dragging. If the visual is
// wider/taller than the viewport, center it: there is no legal full-ink fit.
export function clampedBodyPoint(body, bounds, x = body.x, y = body.y) {
  const { width, height } = viewportSize(bounds);
  const radius = Math.max(0, finiteNumber(body.radius));
  const bx = Math.min(width / 2, Math.max(radius, finiteNumber(body.boundX, radius)));
  const by = Math.min(height / 2, Math.max(radius, finiteNumber(body.boundY, radius)));
  return { x: Math.max(bx, Math.min(width - bx, finiteNumber(x, width / 2))),
    y: Math.max(by, Math.min(height - by, finiteNumber(y, height / 2))) };
}

function clampToBounds(body, bounds) {
  const radius = Math.max(0, finiteNumber(body.radius));
  const boundX = Math.max(radius, finiteNumber(body.boundX, radius));
  const boundY = Math.max(radius, finiteNumber(body.boundY, radius));
  const minX = Math.min(boundX, bounds.width / 2);
  const maxX = bounds.width - minX;
  const minY = Math.min(boundY, bounds.height / 2);
  const maxY = bounds.height - minY;

  if (minX === maxX) {
    body.x = minX;
    body.vx = 0;
  } else if (body.x < minX) {
    body.x = minX;
    body.vx = Math.abs(body.vx) * WALL_RESTITUTION;
  } else if (body.x > maxX) {
    body.x = maxX;
    body.vx = -Math.abs(body.vx) * WALL_RESTITUTION;
  }
  if (minY === maxY) {
    body.y = minY;
    body.vy = 0;
  } else if (body.y < minY) {
    body.y = minY;
    body.vy = Math.abs(body.vy) * WALL_RESTITUTION;
  } else if (body.y > maxY) {
    body.y = maxY;
    body.vy = -Math.abs(body.vy) * WALL_RESTITUTION;
  }
}

function resolveCollision(left, right) {
  let dx = right.x - left.x;
  let dy = right.y - left.y;
  const minimumDistance = left.radius + right.radius;
  let distanceSquared = dx * dx + dy * dy;
  if (distanceSquared >= minimumDistance * minimumDistance) return;

  if (distanceSquared < 1e-8) {
    const direction = hashIdentity(left.id) <= hashIdentity(right.id) ? 1 : -1;
    dx = direction;
    dy = 0;
    distanceSquared = 1;
  }
  const distance = Math.sqrt(distanceSquared);
  const nx = dx / distance;
  const ny = dy / distance;
  const overlap = minimumDistance - distance;
  const leftWeight = left.pinned ? 0 : 1;
  const rightWeight = right.pinned ? 0 : 1;
  const weight = leftWeight + rightWeight;
  if (!weight) return;
  left.x -= nx * overlap * leftWeight / weight;
  left.y -= ny * overlap * leftWeight / weight;
  right.x += nx * overlap * rightWeight / weight;
  right.y += ny * overlap * rightWeight / weight;

  const relativeNormalVelocity = (right.vx - left.vx) * nx + (right.vy - left.vy) * ny;
  if (relativeNormalVelocity >= 0) return;
  const impulse = -(1 + BODY_RESTITUTION) * relativeNormalVelocity / weight;
  left.vx -= impulse * nx * leftWeight;
  left.vy -= impulse * ny * leftWeight;
  right.vx += impulse * nx * rightWeight;
  right.vy += impulse * ny * rightWeight;
}

// A signed 16-bit row fits every normal viewport. Keep the old unambiguous
// key outside that range so a distant body can never alias another cell.
function collisionCell(x, y) {
  if (x >= -32768 && x < 32768 && y >= -32768 && y < 32768) return x * 65536 + y;
  return String(x) + ":" + y;
}

export function collisionCandidatePairs(bodies) {
  if (bodies.length < 2) return [];
  const maximumRadius = bodies.reduce(
    (maximum, body) => Math.max(maximum, Math.max(0, Number(body.radius) || 0)),
    1,
  );
  const cellSize = Math.max(1, maximumRadius * 2);
  const buckets = new Map();
  const pairs = [];

  for (const body of bodies) {
    const cellX = Math.floor((Number(body.x) || 0) / cellSize);
    const cellY = Math.floor((Number(body.y) || 0) / cellSize);

    for (let offsetY = -1; offsetY <= 1; offsetY += 1) {
      for (let offsetX = -1; offsetX <= 1; offsetX += 1) {
        const nearby = buckets.get(collisionCell(cellX + offsetX, cellY + offsetY));
        if (!nearby) continue;
        for (const other of nearby) {
          const dx = body.x - other.x;
          const dy = body.y - other.y;
          const minimumDistance = body.radius + other.radius;
          if (dx * dx + dy * dy < minimumDistance * minimumDistance) {
            pairs.push([other, body]);
          }
        }
      }
    }

    const key = collisionCell(cellX, cellY);
    const bucket = buckets.get(key);
    if (bucket) bucket.push(body);
    else buckets.set(key, [body]);
  }

  return pairs;
}

export function stepFloatBodies(bodies, bounds, deltaSeconds) {
  const { width, height } = viewportSize(bounds);
  // A 5 fps sleeper still travels the same distance per second. Split a
  // longer frame so it cannot cross another body in a single large step.
  const elapsed = Math.max(0, finiteNumber(deltaSeconds));
  const safeBounds = { width, height };
  // A suspended clock resumes with a single bounded step.
  if (elapsed > 2 * MAX_STEP_SECONDS) return advanceBodies(bodies, safeBounds, MAX_STEP_SECONDS);
  if (elapsed > MAX_STEP_SECONDS) {
    advanceBodies(bodies, safeBounds, elapsed / 2);
    return advanceBodies(bodies, safeBounds, elapsed / 2);
  }
  return advanceBodies(bodies, safeBounds, elapsed);
}

function advanceBodies(bodies, safeBounds, delta) {
  const { width, height } = safeBounds;

  for (const body of bodies) {
    body.x = finiteNumber(body.x, width / 2);
    body.y = finiteNumber(body.y, height / 2);
    body.vx = finiteNumber(body.vx);
    body.vy = finiteNumber(body.vy);
    body.radius = Math.max(0, finiteNumber(body.radius));
    body.boundX = Math.max(body.radius, finiteNumber(body.boundX, body.radius));
    body.boundY = Math.max(body.radius, finiteNumber(body.boundY, body.radius));
    if (body.pinned) {
      body.vx = 0;
      body.vy = 0;
    } else {
      relaxSpeed(body, delta);
      body.x += body.vx * delta;
      body.y += body.vy * delta;
    }
    clampToBounds(body, safeBounds);
  }

  for (const [left, right] of collisionCandidatePairs(bodies)) {
    resolveCollision(left, right);
  }
  // Owner 2026-10-05: names are labels, not bodies. They draw on their own
  // layer above every shape, so shapes no longer bump into or get shoved by a
  // name (long names made blobs collide with empty air while dragging).
  // resolveNameClearance stays available but the live step no longer runs it.

  for (const body of bodies) clampToBounds(body, safeBounds);
  return bodies;
}

const NAME_NUDGE_PX = 3;
// Round 3: a live frame moves a shape out of a name at this speed, not by
// NAME_NUDGE_PX twice a frame (360px/s, a jolt on every frame of a crowd).
// Only the spawn settle (no time passing) uses the whole NAME_NUDGE_PX.
export const NAME_NUDGE_SPEED = 90;

// How much of a name push its owner takes back: half, like a body collision
// (resolveCollision). Round 2 split it by mass, so light helpers barely pushed
// back; with the name shielding a session from below, helpers then only hit it
// from above and the sessions sank.
const NAME_OWNER_SHARE = 0.5;
// Names are attached to their bodies, not independent soft obstacles. All
// contacts transmit the same bump: softening only the below-body contacts
// insulates sessions from upward impacts and leaves them in bottom lanes.
const NAME_RESTITUTION = BODY_RESTITUTION;

/// [left, right, top, bottom] of the box a shape keeps out of other names:
/// its body and shadow (round 3: not its zzZ or monitor).
export function inkBoxOf(body) {
  const radius = Number(body.radius) || 0;
  const reach = Number(body.inkHalfWidth) || radius;
  return [
    body.x - reach,
    body.x + reach,
    body.y + (Number(body.inkTop) || -radius),
    body.y + (Number(body.inkBottom) || radius),
  ];
}

function hasShownName(body) {
  return Number(body.labelHalfWidth) > 0 && Number(body.labelBottom) > Number(body.labelTop);
}

// A name its field keeps clear of other shapes (nameKeepOut) or at least of
// other names (namesApart), as far as the field has room for it.
function keepsNameClear(body) {
  return (body.nameKeepOut !== false || body.namesApart === true) && hasShownName(body);
}

// Moves `mover` by (`dx`, 0) or (0, `dy`) — the cheaper one first, the other
// when the wall would push it straight back in. Returns the axis it moved
// along ("x" or "y"), or null when neither stays inside the walls (the caller
// then moves the other shape instead). Position only: velocity is settled once
// per contact by bounceOffName, never per nudge.
function shiftWithinWalls(mover, rawDx, rawDy, bounds, force = false, onlyAxis = null, nudge = NAME_NUDGE_PX) {
  // A nudge, not a jump: at most `nudge` per pass, so a shape slides out of a
  // name over a few frames instead of teleporting.
  const dx = Math.max(-nudge, Math.min(nudge, rawDx));
  const dy = Math.max(-nudge, Math.min(nudge, rawDy));
  const boundX = Number(mover.boundX) || 0;
  const boundY = Number(mover.boundY) || 0;
  const fitsX = (x) => !bounds || (x >= boundX - 1e-6 && x <= bounds.width - boundX + 1e-6);
  const fitsY = (y) => !bounds || (y >= boundY - 1e-6 && y <= bounds.height - boundY + 1e-6);
  const options = onlyAxis ? [onlyAxis] : Math.abs(rawDx) <= Math.abs(rawDy) ? ["x", "y"] : ["y", "x"];
  for (const axis of options) {
    if (axis === "x" && (force || fitsX(mover.x + dx))) {
      mover.x += dx;
      return "x";
    }
    if (axis === "y" && (force || fitsY(mover.y + dy))) {
      mover.y += dy;
      return "y";
    }
  }
  return null;
}

// Round 3 (owner: "the blobs seem to be having an absolute seizure"): the
// round-2 keep-out reversed a shape's velocity on EVERY nudge, and a crowded
// shape touches a name every pass, so it reversed 30-55 times a second and
// stood still, shaking. A name is now bounced off like a body: once, only
// while the two are still closing along the push axis, and shared by the same
// split as the push. Once they separate, later nudges move positions only.
// Bumps transmit the same restitution as body/body contacts. Calm motion
// comes from the closing-only impulse and bounded nudge, not directional loss.
// `sign` points from the name's owner toward the intruder along `axis`.
function bounceOffName(intruder, owner, axis, sign, ownerShare) {
  const key = axis === "x" ? "vx" : "vy";
  const closing = ((Number(intruder[key]) || 0) - (Number(owner[key]) || 0)) * sign;
  if (!(closing < 0)) return;
  const change = (1 + NAME_RESTITUTION) * closing * sign;
  if (!intruder.pinned) intruder[key] -= change * (1 - ownerShare);
  if (!owner.pinned) owner[key] += change * ownerShare;
}

/// Name keep-out (round 2 review: "names and the small monitor icons overlap
/// neighbouring shapes"). A shown name owns the box under its body: any other
/// shape whose body (round 3: not its monitor or zzZ) or name enters it is
/// pushed out — only names, or nothing, once the field is too full for that
/// (nameKeepOut / namesApart, set by buildFloatField). Only
/// shapes with a shown name are checked against everyone, which in a crowd is
/// just the sessions (helper names step out of a dense field). A held
/// (`pinned`) shape never moves; the other one yields.
export function resolveNameClearance(bodies, bounds = null, deltaSeconds = 0) {
  const named = bodies.filter(keepsNameClear);
  if (named.length === 0) return bodies;
  const nudge = deltaSeconds > 0 ? Math.min(NAME_NUDGE_PX, NAME_NUDGE_SPEED * deltaSeconds) : NAME_NUDGE_PX;
  for (const owner of named) {
    for (const other of bodies) {
      if (other === owner) continue;
      const boxes = owner.nameKeepOut !== false ? [inkBoxOf(other)] : [];
      if (keepsNameClear(other)) {
        boxes.push([other.x - other.labelHalfWidth, other.x + other.labelHalfWidth,
          other.y + other.labelTop, other.y + other.labelBottom]);
      }
      for (const [x0, x1, y0, y1] of boxes) {
        // Re-read every time: the owner may have stepped away already.
        const left = owner.x - owner.labelHalfWidth;
        const right = owner.x + owner.labelHalfWidth;
        const top = owner.y + owner.labelTop;
        const bottom = owner.y + owner.labelBottom;
        const centreX = owner.x;
        const centreY = (top + bottom) / 2;
        const overlapX = Math.min(right, x1) - Math.max(left, x0);
        const overlapY = Math.min(bottom, y1) - Math.max(top, y0);
        if (overlapX <= 0 || overlapY <= 0) continue;
        // The distance that clears the box completely (not the overlap: an
        // intruder taller than a name would stay half inside).
        const dx = (x0 + x1) / 2 >= centreX ? right - x0 : left - x1;
        const dy = (y0 + y1) / 2 >= centreY ? bottom - y0 : top - y1;
        // The intruder yields; if a wall (or a hand) holds it, the name's
        // owner steps away instead; as a last resort the intruder is moved
        // anyway and the wall clamp settles it next step.
        // The push is SHARED like a collision (NAME_OWNER_SHARE), so
        // pressure on a name reaches its owner — a one-sided push sank every
        // session to the bottom of the field. A held shape never moves; a
        // wall that blocks the intruder makes the owner step away instead.
        const ownerShare = owner.pinned ? 0 : other.pinned ? 1 : NAME_OWNER_SHARE;
        let axis = null;
        let share = ownerShare;
        if (!other.pinned && ownerShare < 1) {
          axis = shiftWithinWalls(other, dx * (1 - ownerShare), dy * (1 - ownerShare), bounds, false, null, nudge);
          if (axis && ownerShare > 0) {
            shiftWithinWalls(owner, -dx * ownerShare, -dy * ownerShare, bounds, false, axis, nudge);
          }
        }
        if (!axis && !owner.pinned) {
          axis = shiftWithinWalls(owner, -dx, -dy, bounds, false, null, nudge);
          share = 1;
        }
        if (!axis && !other.pinned) {
          axis = shiftWithinWalls(other, dx, dy, bounds, true, null, nudge);
          share = 0;
        }
        if (axis) bounceOffName(other, owner, axis, Math.sign(axis === "x" ? dx : dy) || 1, share);
      }
    }
  }
  return bodies;
}
