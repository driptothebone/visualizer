// Shared render metrics for BlobScene — label gaps, the work-badge monitor
// geometry, crowd sizing, the Hide names switch and the 100 celebration's
// trigger. Phaser-free so they're unit-testable.
//
// The grid-layout path that used to live here (computeLayout) was retired once
// the scene moved to motion.js buildFloatField (F-093): one path owns the
// metrics now, so a typography or badge change cannot land on a dead path
// while the live bounds math in motion.js visualBoundsFor drifts.

// Phones (s127, owner: "on the phone the blobs are too big, they have no room
// to bounce"). The web dashboard's Blob World overlay on a phone is about the
// size of the app's embedded pane, so a touch-first narrow viewport takes the
// SAME compact metrics (sprite scale, TYPO.compact label sizes, gaps) rather
// than a third tier: one set of small-field numbers keeps the layout.js <->
// BlobScene TYPO <-> motion.js visualBoundsFor sync rule at two columns. An
// explicit ?compact=1 / ?compact=0 always wins; a mouse-driven window (the Mac
// app's WKWebView, a desktop browser) never switches on its own unless it asks
// for ?compact=auto (the detachable window, below).
// DOM sizes can briefly be zero during detach; reject non-finite geometry at
// the layout boundary rather than letting Infinity/NaN enter the solver.
export function finiteNumber(value, fallback = 0) {
  const number = Number(value);
  return Number.isFinite(number) ? number : fallback;
}

export function viewportSize(viewport = {}) {
  return { width: Math.max(1, finiteNumber(viewport?.width, 1)),
    height: Math.max(1, finiteNumber(viewport?.height, 1)) };
}

export const PHONE_COMPACT_MAX_SIDE = 600;

// The detachable macOS window (round 2, #25) is resizable from a pane-sized
// sliver to a full screen, so it asks for `?compact=auto`: the compact metrics
// while the window is small, the desktop ones once it is roomy. The scene
// re-decides on every resize (BlobScene.onResize).
export const AUTO_COMPACT_MAX_WIDTH = 720;
export const AUTO_COMPACT_MAX_HEIGHT = 480;

export function compactLayoutFor(compactParam, viewport = {}) {
  if (compactParam === "1") return true;
  if (compactParam === "0") return false;
  if (compactParam === "auto") {
    const width = finiteNumber(viewport.width);
    const height = finiteNumber(viewport.height);
    if (!(width > 0) || !(height > 0)) return true;
    return width < AUTO_COMPACT_MAX_WIDTH || height < AUTO_COMPACT_MAX_HEIGHT;
  }
  if (!viewport.coarsePointer) return false;
  const width = finiteNumber(viewport.width);
  const height = finiteNumber(viewport.height);
  if (!(width > 0) || !(height > 0)) return false;
  return Math.min(width, height) < PHONE_COMPACT_MAX_SIDE;
}

export function labelGapFor(role, compact = false) {
  if (!compact) return 10;
  return role === "worker" ? 4 : 6;
}

export function workDecorationGeometryFor(scale, compact = false) {
  // 0.65 (was 0.5) — s111 owner ask: the pixel monitor read as tiny next to the
  // sprite. MUST mirror the inline unit calc in motion.js visualBoundsFor.
  const unit = Math.max(compact ? 1 : 2, Math.round(scale * 0.65));
  const width = 12 * unit;
  const height = 9 * unit;
  const x = Math.round(8 * scale * 0.75);
  const y = -Math.round(height * 0.4);
  const staticRight = x + unit + width;
  const staticBottom = y + height + 4 * unit;
  return {
    unit,
    width,
    height,
    x,
    y,
    maxRight: Math.max(staticRight, staticRight * 1.04),
    maxBottom: Math.max(staticBottom, -3 + staticBottom * 1.04),
  };
}

// Fits a label to `maxLength` glyphs. A trailing ordinal ("visualizer A2",
// "Agent W12", "demo_app_M5") is kept: it is the only part that tells sibling
// agents apart, and plain prefix truncation rendered every workflow agent as
// "Workflow ..." and both of a project's agents as "visualize..." (s125 audit).
export function truncateLabel(label, maxLength) {
  const text = String(label ?? "");
  if (text.length <= maxLength) return text;
  const ordinal = /[\s_]([A-Za-z]{0,2}\d{1,3})$/.exec(text);
  if (ordinal && maxLength - ordinal[0].length >= 5) {
    return `${text.slice(0, maxLength - ordinal[0].length - 2)}..${ordinal[0]}`;
  }
  return `${text.slice(0, Math.max(1, maxLength - 3))}...`;
}

// "Hide names" (round 2, #24): `?names=0` drops every blob, robot and square
// name for a cleaner field. Badges, sleep glyphs and tool monitors stay.
export function namesHiddenFor(namesParam) {
  return namesParam === "0";
}

// ---- Crowd sizing (round 2, owner: "when it gets kind of heavy ... they
// don't have much space") ---------------------------------------------------
//
// Shapes keep their normal size while the field has room. Once the bodies'
// footprint passes CROWD_FILL_TARGET of the viewport, every shape scales down
// together so a crowded world still fits the small pane or a phone. The
// scale is continuous in the crowd but STEPPED (CROWD_STEP), so one blob
// arriving does not rebuild every sprite: the field changes size only when the
// crowd crosses a step, and BlobScene eases each body to its new size.
export const CROWD_FILL_TARGET = 0.42;
export const CROWD_STEP = 0.05;
export const MIN_CROWD_SCALE = 0.45;
// Press Start 2P has no small-size hinting: below 8px names turn into shapes.
export const MIN_READABLE_LABEL_PX = 8;
export const MIN_SLEEP_GLYPH_PX = 7;
export const MIN_CROWD_LABEL_LENGTH = 6;

/// `radii` are the bodies' collision radii at their NORMAL size. Returns 1 when
/// they fit, otherwise the largest step that fits, never below MIN_CROWD_SCALE.
/// `reservedArea` is extra room that must stay free at normal size — the
/// boxes the session names reserve (round 2 review).
export function crowdScaleFor(radii, viewport = {}, reservedArea = 0) {
  const width = finiteNumber(viewport.width);
  const height = finiteNumber(viewport.height);
  if (!(width > 0) || !(height > 0)) return 1;
  const footprint = (radii ?? []).reduce((sum, radius) => {
    const r = Math.max(0, finiteNumber(radius));
    return sum + (2 * r) * (2 * r);
  }, Math.max(0, finiteNumber(reservedArea)));
  if (footprint <= 0) return 1;
  const raw = Math.sqrt((CROWD_FILL_TARGET * width * height) / footprint);
  if (raw >= 1) return 1;
  const stepped = Math.floor(raw / CROWD_STEP + 1e-9) * CROWD_STEP;
  return Math.max(MIN_CROWD_SCALE, Math.round(stepped * 100) / 100);
}

/// Names shrink with the crowd, but never below the readable floor (a name
/// already at or under the floor keeps its size).
export function crowdLabelSize(baseSize, crowd = 1) {
  if (!(crowd < 1)) return baseSize;
  const scaled = Math.round(baseSize * (0.55 + 0.45 * crowd));
  return Math.min(baseSize, Math.max(MIN_READABLE_LABEL_PX, scaled));
}

/// Fewer glyphs per name in a crowd, so neighbouring names overlap less.
export function crowdLabelLength(baseLength, crowd = 1) {
  if (!(crowd < 1)) return baseLength;
  const scaled = Math.round(baseLength * (0.4 + 0.6 * crowd));
  return Math.min(baseLength, Math.max(MIN_CROWD_LABEL_LENGTH, scaled));
}

/// Helper names (sub-agents and robots, the worker role) show only while
/// EVERY name fits the field with its reserved box (round 2 review: crowded
/// names and monitors overlapped and read as noise). Otherwise only session
/// and helper names stay, in every size — pane, phone and window alike.
/// "Hide names" still hides every name.
export function nameShownFor(role, helperNamesFit = true, hideNames = false) {
  if (hideNames) return false;
  return role !== "worker" || Boolean(helperNamesFit);
}

export function crowdSleepSize(baseSize, crowd = 1) {
  if (!(crowd < 1)) return baseSize;
  const scaled = Math.round(baseSize * (0.5 + 0.5 * crowd));
  return Math.min(baseSize, Math.max(MIN_SLEEP_GLYPH_PX, scaled));
}

// ---- The 100 celebration (round 2, owner: "a total of 100 blobs, whether they
// blobs, robots, the triangles, the squares, if there's a total of 100, that's
// when we can play the thing"). It counts EVERY shape the window shows — round
// Claude blobs, Codex squares, Hermes triangles, robots, every role — not one
// session's lane. Phaser-free so the trigger is unit-testable.

export const MILESTONE_TOTAL = 100;
// Once played, the celebration re-arms only after the field has really
// thinned out, so a crowd hovering around 100 (99, 100, 99, 101 …) does not
// replay it on every poll.
export const MILESTONE_REARM_BELOW = 90;
// One key for the whole world (the old trigger kept one per session lane).
export const MILESTONE_STORAGE_KEY = "blobworld-100:total";

const OVERFLOW_ID = "blob-world-overflow";

/// Shapes on screen in a laid-out field. The "+N more" marker stands in for N
/// shapes that do not fit the body cap, so it counts as N, not as one.
export function totalShapeCount(layout) {
  let total = 0;
  for (const node of layout ?? []) {
    if (!node) continue;
    if (node.id === OVERFLOW_ID) total += Math.max(0, Number(node.overflowCount) || 0);
    else total += 1;
  }
  return total;
}

/// One step of the trigger. `celebrated` is true while the current crowd has
/// already been celebrated. Returns whether to play now and the next flag.
export function milestoneStep(total, celebrated) {
  const count = Math.max(0, Number(total) || 0);
  if (count >= MILESTONE_TOTAL && !celebrated) return { play: true, celebrated: true };
  if (count < MILESTONE_REARM_BELOW) return { play: false, celebrated: false };
  return { play: false, celebrated: Boolean(celebrated) };
}

/// Which sprite families are on screen, in a fixed order, for the overlay's
/// little parade (one of each family the crowd is made of).
export function shapeFamiliesIn(layout) {
  const order = ["round", "square", "triangle", "robot"];
  const present = new Set((layout ?? []).filter((node) => node && node.id !== OVERFLOW_ID)
    .map((node) => node.shape));
  return order.filter((shape) => present.has(shape));
}
