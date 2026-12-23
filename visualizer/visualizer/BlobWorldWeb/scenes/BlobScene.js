import { MACHINES_MESSAGE_TYPE, StateClient, awakeOnlyWorld, fallbackWorld, isSleeping, machineCountIn, toBlobWorld } from "../state/Client.js?v=16bit-blob-82";
import { MILESTONE_STORAGE_KEY, compactLayoutFor, labelGapFor, milestoneStep, namesHiddenFor, shapeFamiliesIn, totalShapeCount, truncateLabel, viewportSize, workDecorationGeometryFor } from "./layout.js?v=16bit-blob-82";
import { allocateProcessPalettes, blobPixelColor, buildFloatField, clampedBodyPoint, identityKeyForProcess, inheritParentPalettes, retainLivePaletteAssignments, paletteParents, shapeForNode, stepFloatBodies, targetSpeedFor } from "./motion.js?v=16bit-blob-82";

import { FrameGovernor, FULL_FPS, IDLE_FPS, WORK_FPS } from "../idle.js?v=16bit-blob-82";
import { GAME_RESUME_EVENT, HOST_ENERGY_SAVER_EVENT, HOST_STATE_CHANGED_EVENT, hostEnergyPaused } from "../lifecycle.js?v=16bit-blob-82";

console.log("[BlobScene] v16bit-blob-82 loaded");

// How long a milestone celebration holds the loop open (it ends on its own
// tweens, with motionRate() keeping frames running until it finishes).
const MILESTONE_HOLD_MS = 15_000;

const STATUS_TINTS = {
  working: 0xffffff,
  available: 0xffffff,
  unknown: 0xffffff,
  dead: 0x6f7784,
};

// Names draw on their own layer above every shape (containers use depth 1-3)
// and below the CRT sweep (39) and scanlines (40). In a crowded field each
// name sits on a dark plate.
const NAME_LAYER_DEPTH = 30;
const NAME_PLATE_COLOR = "rgba(5, 3, 15, 0.72)";
const NAME_PLATE_PAD_X = 3;

// Names of blobs merged in from the peer Mac (display-only rows) — grey, so
// local (white-named) and remote sessions are tellable apart at a glance.
const REMOTE_LABEL_COLOR = "#9aa3ad";

// Dragged blobs get a small fling on release; capped so a fast mouse flick
// can't send a blob ricocheting around the field at silly speed.
const MAX_FLING_SPEED = 260;

// Sleeping blobs sit a notch dimmer than working ones so the active field
// catches the eye first (s111 owner ask). Gentle by design — identity colors
// and the context fill stay readable; dead blobs keep their grey tint at full
// alpha, and unknown blobs stay full so "unreported" never reads as "resting".
const SLEEP_BODY_ALPHA = 0.78;

// 4×4 ordered-dither matrix for the CRT vignette — the corner darkening is
// stippled on the same pixel grid as the blobs instead of a smooth gradient,
// so the backdrop keeps the field's pixel-art vibe.
const BAYER_4X4 = [
  [0, 8, 2, 10],
  [12, 4, 14, 6],
  [3, 11, 1, 9],
  [15, 7, 13, 5],
];

// Typography is role-aware so sub-agents (helpers + workers) read as smaller
// supporting characters next to their parent. Compact mode applies the same
// hierarchy at popover-friendly sizes. Overflow keeps a single size since it is a
// decoration, not a label. Idle state is carried by sleeping eyes + body pulse.
const TYPO = {
  desktop: {
    parentLabel: 12,
    helperLabel: 10,
    workerLabel: 8,
    // The zzZ is a decoration, not a label: layout.js never reads it, so it is
    // the one size that can grow without disturbing row height or truncation.
    // It shipped at label size, which made it read as a typo next to the name
    // rather than as the "this one is asleep" signal it is meant to be.
    sleep: 13,
    overflow: 10,
    guardianLabel: 10,
    guardianSleep: 13,
  },
  // Compact is the pane the owner actually reads all day, embedded in the
  // dashboard. Press Start 2P is a pixel face with no small-size hinting, so at
  // 6-7px the names were shapes rather than words. These sizes must stay in step
  // with layout.js, which reserves label height and derives truncation length
  // from them — raising one without the other overlaps rows or over-truncates.
  compact: {
    parentLabel: 10,
    helperLabel: 9,
    workerLabel: 8,
    sleep: 10,
    overflow: 7,
    guardianLabel: 7,
    guardianSleep: 10,
  },
};

function labelFontSizeFor(role, compact) {
  const t = compact ? TYPO.compact : TYPO.desktop;
  if (role === "helper") return t.helperLabel;
  if (role === "worker") return t.workerLabel;
  return t.parentLabel;
}

// A blob must remain on screen at least this long before it can be despawned —
// otherwise sub-second agent lifecycles (claude Task tool, codex sub-tasks) flicker
// in and out before the spawn animation has even finished. If the blob's id reappears
// in a later tick, the deferred despawn is cancelled and the blob continues normally.
const MIN_LIFETIME_MS = 800;

const DEFAULT_PALETTE = {
  parent: { body: "#9eff5a", highlight: "#dfffba", dark: "#3d7a1a" },
  helper:   { body: "#7ed03e", highlight: "#b6e896", dark: "#2c5814" },
  worker:    { body: "#5fa326", highlight: "#8eba6e", dark: "#1d3c0a" },
};

// v0.4: tool-categorized colors for the working blob's monitor badge.
// Categorisation is intentionally fuzzy — claude and codex both ship lots of tool name variants.
function toolBadgePalette(toolRaw) {
  const t = (toolRaw ?? "").toLowerCase();
  if (!t) return { screen: 0x140b21, accent: 0x68e388, text: 0x9bf2d8 };           // generic green
  if (/(bash|shell|terminal|sh|zsh)/.test(t))
    return { screen: 0x0c1f0c, accent: 0x68e388, text: 0x9bf2d8 };                  // green — shell
  if (/(read|view|cat|less|tail|head|search|grep|ls|find|glob)/.test(t))
    return { screen: 0x0a1830, accent: 0x6dc7ff, text: 0xb6e2ff };                  // blue — read/search
  if (/(edit|write|patch|apply|notebook|update)/.test(t))
    return { screen: 0x2a1f06, accent: 0xf5c64a, text: 0xffe49b };                  // amber — write
  if (/(web|fetch|http|curl|api)/.test(t))
    return { screen: 0x1a0a2e, accent: 0xc97df0, text: 0xe5b8ff };                  // purple — network
  if (/(task|agent|spawn)/.test(t))
    return { screen: 0x2e0a14, accent: 0xff6b8a, text: 0xffb1c0 };                  // pink — agent dispatch
  return { screen: 0x140b21, accent: 0x68e388, text: 0x9bf2d8 };                    // default
}

// contextBucket (0–16) bakes the context-fill level into the texture identity —
// 17 quantized fill steps per role/state, so a session climbing through its
// context window redraws its sprite as it "fills up" (restored from the
// original standalone Blob World, where the key always carried the bucket).
function textureKeyFor(projectName, role, contextBucket = 16, sleepState = "awake", shape = "round") {
  return `blob-${identityKeyForProcess(projectName)}-${shape}-${role}-${contextBucket}-${sleepState}`;
}

// Three sprite families: round (Claude), square (Codex CLI), and triangle
// (Hermes — apex UP △, eyes carried lower where the body is wide; see the
// triangle grids + SLEEP_EYE_LINES below). The shape is provider-derived in
// ensureProjectTexture so provider reads visually without a label prefix. All
// families share the D/L/B/E/W palette so drawBlobTexture works unchanged;
// per-shape eye rows live in SLEEP_EYE_LINES.
const SPRITE_GRIDS = {
  "blob-round-parent": [
    "......DDDD......",
    "....DDLLLLDD....",
    "..DDLLBBBBLLDD..",
    "..DLBBBBBBBBLD..",
    ".DLBBBBBBBBBBLD.",
    ".DLWEEEBBWEEEBD.",
    "DLBEEEEBBEEEEBLD",
    "DLBEEEEBBEEEEBBD",
    "DLBEEEEBBEEEEBBD",
    "DLBBBBBBBBBBBBBD",
    ".DBBBBBBBBBBBBD.",
    ".DBBBBBBBBBBBBD.",
    "..DBBBBBBBBBBD..",
    "..DDBBBBBBBBDD..",
    "....DDBBBBDD....",
    "......DDDD......",
  ],
  "blob-round-helper": [
    "................",
    ".....DDDDDD.....",
    "...DDLLLLLLDD...",
    "..DLLBBBBBBLLD..",
    ".DLBBBBBBBBBBLD.",
    ".DLWEEEBBWEEEBD.",
    "DLBEEEEBBEEEEBLD",
    "DLBEEEEBBEEEEBBD",
    "DLBEEEEBBEEEEBBD",
    "DLBBBBBBBBBBBBBD",
    ".DBBBBBBBBBBBBD.",
    ".DBBBBBBBBBBBBD.",
    "..DBBBBBBBBBBD..",
    "...DDBBBBBBDD...",
    ".....DDDDDD.....",
    "................",
  ],
  "blob-round-worker": [
    "................",
    "................",
    ".....DDDDDD.....",
    "....DLLLLLLD....",
    "...DLBBBBBBLD...",
    "..DLBBBBBBBBLD..",
    "..DLWEEBWEEBBD..",
    "..DLEEEBEEEBBD..",
    "..DLEEEBEEEBBD..",
    "..DLBBBBBBBBBD..",
    "..DBBBBBBBBBBD..",
    "...DBBBBBBBBD...",
    "....DBBBBBBD....",
    ".....DDDDDD.....",
    "................",
    "................",
  ],
  // Square variants — codex blobs. Same eye geometry as the round family so
  // sleep decoration and healthPhase fill code don't need to branch on shape.
  "blob-square-parent": [
    "DDDDDDDDDDDDDDDD",
    "DLLLLLLLLLLLLLLD",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DLBWEEEBBWEEEBBD",
    "DLBEEEEBBEEEEBBD",
    "DLBEEEEBBEEEEBBD",
    "DLBEEEEBBEEEEBBD",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DDDDDDDDDDDDDDDD",
  ],
  "blob-square-helper": [
    "................",
    "DDDDDDDDDDDDDDDD",
    "DLLLLLLLLLLLLLLD",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DLBWEEEBBWEEEBBD",
    "DLBEEEEBBEEEEBBD",
    "DLBEEEEBBEEEEBBD",
    "DLBEEEEBBEEEEBBD",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DDDDDDDDDDDDDDDD",
    "................",
  ],
  "blob-square-worker": [
    "................",
    "................",
    "..DDDDDDDDDDDD..",
    "..DLLLLLLLLLLD..",
    "..DLBBBBBBBBBD..",
    "..DLBWEEBWEEBD..",
    "..DLBEEEBEEEBD..",
    "..DLBEEEBEEEBD..",
    "..DLBBBBBBBBBD..",
    "..DLBBBBBBBBBD..",
    "..DLBBBBBBBBBD..",
    "..DLBBBBBBBBBD..",
    "..DLBBBBBBBBBD..",
    "..DDDDDDDDDDDD..",
    "................",
    "................",
  ],
  // Triangle variants — Hermes blobs. Apex UP (owner call: "one corner up,
  // two corners on the bottom" — the first cut shipped point-down and read as
  // a shield). SQUAT proportions (s111 round 9): the first apex-up cut grew
  // one pixel per side every two rows, so the body spanned the full 16-row
  // height and read as a thin arrowhead next to the chunky round/square
  // families; these grids reach the full 16-wide base in ~12 rows, which is
  // the "actual triangle" silhouette the owner asked for. The eyes still sit
  // LOWER than the other families (rows 8–11), where the apex-up body is wide
  // enough to hold them; SLEEP_EYE_LINES carries the matching closed-eye
  // geometry per shape.
  "blob-triangle-parent": [
    "................",
    "................",
    "......DDDD......",
    ".....DDLLDD.....",
    "....DLLBBBBD....",
    "....DLBBBBBD....",
    "...DLBBBBBBBD...",
    "...DLBBBBBBBD...",
    "..DLWEEBBWEEBD..",
    "..DLEEEBBEEEBD..",
    ".DLBEEEBBEEEBBD.",
    ".DLBEEEBBEEEBBD.",
    "DLBBBBBBBBBBBBBD",
    "DLBBBBBBBBBBBBBD",
    "DDDDDDDDDDDDDDDD",
    "................",
  ],
  "blob-triangle-helper": [
    "................",
    "................",
    "................",
    "......DDDD......",
    ".....DDLLDD.....",
    "....DLLBBBBD....",
    "....DLBBBBBD....",
    "...DLBBBBBBBD...",
    "..DLWEEBBWEEBD..",
    "..DLEEEBBEEEBD..",
    ".DLBEEEBBEEEBBD.",
    ".DLBEEEBBEEEBBD.",
    ".DLBBBBBBBBBBBD.",
    ".DLBBBBBBBBBBBD.",
    ".DDDDDDDDDDDDDD.",
    "................",
  ],
  "blob-triangle-worker": [
    "................",
    "................",
    "................",
    "................",
    "......DDDD......",
    ".....DDLLDD.....",
    "....DLLBBBBD....",
    "....DLBBBBBD....",
    "...DLBBBBBBBD...",
    "..DLWEEBBWEEBD..",
    "..DLEEEBBEEEBD..",
    "..DLEEEBBEEEBD..",
    "..DLBBBBBBBBBD..",
    "..DDDDDDDDDDDD..",
    "................",
    "................",
  ],
  // Robot — a side script (s125; simplified s126 at the owner's ask so it reads
  // as plainly as the blobs beside it): an antenna, one boxy body, a visor
  // with two eyes, two short legs. No ear bolts, no grille. It wears its
  // PARENT's color (inheritParentPalettes), which is what tells the owner whose
  // script it is. The antenna tip (cols 7-8, row 1) carries the blinking LED
  // drawn by drawActiveDecor; the eyes stay at row 6 so SLEEP_EYE_LINES.robot
  // still closes them. Only the worker size exists.
  "blob-robot-worker": [
    "................",
    ".......DD.......",
    ".......DD.......",
    "..DDDDDDDDDDDD..",
    "..DLLLLLLLLLLD..",
    "..DLEEEEEEEEBD..",
    "..DLEWWEEWWEBD..",
    "..DLEEEEEEEEBD..",
    "..DLBBBBBBBBBD..",
    "..DLBBBBBBBBBD..",
    "..DLBBBBBBBBBD..",
    "..DDDDDDDDDDDD..",
    "....DD....DD....",
    "....DD....DD....",
    "................",
    "................",
  ],
};

// Closed-eye lines drawn over a sleeping face. The round/square families share
// eye rows 5–8 (lines at 7–8); the apex-up triangle carries its eyes at rows
// 8–11 (lines at 10–11), because the pointed top has no room for them. The
// squat triangle's eyes sit at columns 4–6 / 9–11.
const SLEEP_EYE_LINES = {
  round: [[4, 7, 4, 1], [10, 7, 4, 1], [5, 8, 2, 1], [11, 8, 2, 1]],
  square: [[4, 7, 4, 1], [10, 7, 4, 1], [5, 8, 2, 1], [11, 8, 2, 1]],
  triangle: [[4, 10, 3, 1], [9, 10, 3, 1], [5, 11, 1, 1], [10, 11, 1, 1]],
  // A dozing robot's visor goes dark except two short lid lines.
  robot: [[5, 6, 2, 1], [9, 6, 2, 1]],
};

// Sprite family per node lives in motion.js shapeForNode (robot → provider).

export class BlobScene extends Phaser.Scene {
  constructor() {
    super("BlobScene");
    this.client = null;
    this.nodes = new Map();
    // id → Phaser DelayedCall handle. Tracks blobs scheduled for despawn but
    // still inside their MIN_LIFETIME_MS window. Cancelled if the id comes back.
    this.pendingDespawns = new Map();
    // id → { view, chain }. Views whose despawn fade has started but whose
    // onComplete hasn't fired. That completion runs on the render loop, which a
    // hidden WKWebView freezes while polling continues — so an entry can outlive
    // the tween's nominal duration (see destroyPendingDespawn).
    this.despawningViews = new Map();
    this.world = fallbackWorld();
    this.onResize = null;
    this.compact = false;
  }

  init() {
    // ?compact=1 enables the smaller layout/fonts targeted at the menu-bar popover
    // (480×360). Defaults to the desktop layout for the floating panel + browser
    // tab, except on a phone (touch-first, narrow), which gets the compact
    // metrics so the blobs have room to bounce (s127, see compactLayoutFor).
    // ?awake=1 hides sleeping/idle blobs (s111 owner toggle, see awakeOnlyWorld).
    // ?compact=auto (the detachable window) re-decides on every resize.
    // ?names=0 is "Hide names" (round 2, #24): no blob, robot or square name.
    const params = new URLSearchParams(window.location?.search ?? "");
    this.compactParam = params.get("compact");
    this.compact = compactLayoutFor(params.get("compact"), {
      width: window.innerWidth,
      height: window.innerHeight,
      coarsePointer: Boolean(window.matchMedia?.("(pointer: coarse)")?.matches),
    });
    this.awakeOnly = params.get("awake") === "1";
    this.hideNames = namesHiddenFor(params.get("names"));
    this.simulation = simulatedShapeCount(params.get("simulate"));
    // Read lazily from storage on the first live render (see checkMilestones).
    this.milestoneCelebrated = null;
  }

  /// Keep working and sleeping motion continuous, reserving full rate
  /// for short interactions, transitions and celebrations.
  motionRate() {
    if (this.celebrating || this.pendingDespawns?.size || this.despawningViews?.size) return FULL_FPS;
    let rate = IDLE_FPS;
    for (const view of this.nodes?.values() ?? []) {
      if (view.dragging) return FULL_FPS;
      if (view.node?.status === "working") rate = WORK_FPS;
    }
    return rate;
  }

  create() {
    this.idle?.dispose();
    const motion = globalThis.matchMedia?.("(prefers-reduced-motion: reduce)");
    this.reducedMotion = motion?.matches === true;
    // Rebuild once when the system preference changes. That also disposes
    // any half-finished spawn, despawn, or overlay before the still frame.
    const changeMotion = () => {
      this.scene.restart();
      this.idle?.poke();
    };
    motion?.addEventListener?.("change", changeMotion);
    this.removeMotionListener = () => motion?.removeEventListener?.("change", changeMotion);
    this.tweens.paused = this.reducedMotion;
    this.celebrating = false;
    this.backgroundLabelAlpha = null;
    this.sweepTween = null;
    this.events.once(Phaser.Scenes.Events.SHUTDOWN, this.stopRuntime, this);
    this.events.once(Phaser.Scenes.Events.DESTROY, this.stopRuntime, this);
    const governor = this.idle = new FrameGovernor({
      getLoop: () => this.game?.loop,
      sceneRate: () => this.motionRate(),
      onDemand: this.reducedMotion,
    });
    // The first scene can be created during Phaser's READY event, just
    // before its TimeStep starts. Hand over the clock after boot returns.
    queueMicrotask(() => {
      if (this.idle === governor) governor.install({ events: this.game.events, resumeEvent: GAME_RESUME_EVENT });
    });
    this.idle.poke();
    this.drawBackdrop();
    this.createGuardian();
    this.renderWorld(this.world, { added: [], removed: [] });

    // Hidden fixture: exercise the real scene without a live app or 100
    // processes. `?simulate=N` draws N shapes spread over several sessions of
    // every family (no one lane anywhere near 100), so `?simulate=100` proves
    // the TOTAL trigger and other counts show sparse and crowded fields.
    if (this.simulation > 0) {
      window.__blobSimulationScene = this;
      this.installResizeHandler();
      this.renderWorld(toBlobWorld(simulatedState(this.simulation)), { added: [] }, { live: true });
      return;
    }

    this.client = new StateClient();
    this.installEnergySaver();
    this.client.start(
      (state, diff) => {
        this.reportMachineCount(machineCountIn(state));
        this.renderWorld(toBlobWorld(state), diff, { live: true });
      },
      (error) => this.showConnectionError(error),
    );
    this.installStateWake();

    // Blob World is a picture only (owner 2026-10-05): no status strip, banner
    // or error text is ever drawn over it. Problems go to the console and the
    // app's own logs, never onto the world.

    // Blob dragging: pick one up, carry it, release it with a small fling.
    // While held, update() pins the body to the pointer (an infinite mass —
    // neighbors yield, the held blob does not); wandering resumes from wherever
    // it was dropped.
    this.input.on("dragstart", (pointer, gameObject) => {
      const view = this.nodes.get(gameObject.getData?.("blobId"));
      if (!view) return;
      view.dragging = true;
      view.flingVX = 0;
      view.flingVY = 0;
      view.dragTarget = this.clampedDragPoint(view, pointer.worldX, pointer.worldY);
      view.motion.vx = 0;
      view.motion.vy = 0;
    });
    this.input.on("drag", (pointer, gameObject) => {
      const view = this.nodes.get(gameObject.getData?.("blobId"));
      if (!view || !view.dragging) return;
      const next = this.clampedDragPoint(view, pointer.worldX, pointer.worldY);
      const previous = view.dragTarget ?? next;
      const dt = Math.max(1 / 120, this.game.loop.delta / 1000);
      // Smoothed pointer velocity so the release fling matches the gesture.
      view.flingVX = view.flingVX * 0.8 + ((next.x - previous.x) / dt) * 0.2;
      view.flingVY = view.flingVY * 0.8 + ((next.y - previous.y) / dt) * 0.2;
      view.dragTarget = next;
    });
    this.input.on("dragend", (pointer, gameObject) => {
      const view = this.nodes.get(gameObject.getData?.("blobId"));
      if (!view) return;
      view.dragging = false;
      view.dragTarget = null;
      const speed = Math.hypot(view.flingVX, view.flingVY);
      const clampFactor = speed > MAX_FLING_SPEED ? MAX_FLING_SPEED / speed : 1;
      view.motion.vx = view.flingVX * clampFactor;
      view.motion.vy = view.flingVY * clampFactor;
    });

    this.installResizeHandler();
  }

  /// #188: the web dashboard's overlay says how many machines the scene shows.
  /// There the scene runs in a same-origin frame, so it tells its parent, and
  /// only that origin; at the top level (the app's own window, a tab opened
  /// on /blobworld) there is nobody to tell. Sent only when the count moves.
  reportMachineCount(count, host = globalThis) {
    const parent = host?.parent;
    if (!parent || parent === host || count === this.reportedMachineCount) return;
    try {
      parent.postMessage({ type: MACHINES_MESSAGE_TYPE, count }, host.location.origin);
      this.reportedMachineCount = count;
    } catch (error) {
      console.warn("[BlobScene] machine count not reported", error);
    }
  }

  /// #135: fetch /state at once when the native host says the app published a
  /// change (HOST_STATE_CHANGED_EVENT) or the page is resumed (shown, focused,
  /// the host's resume signal). Polling stays as a fallback for missed
  /// signals and expiring remote data, but WebKit throttles it in an unfocused
  /// window, so on its own a change could wait for a click. A changed world
  /// reaches renderWorld(), which briefly raises the frame rate.
  installStateWake(host = globalThis) {
    this.removeStateWake?.();
    const fetchNow = () => { this.client?.pollNow(); };
    const events = this.game?.events;
    host?.addEventListener?.(HOST_STATE_CHANGED_EVENT, fetchNow);
    events?.on?.(GAME_RESUME_EVENT, fetchNow);
    this.removeStateWake = () => {
      host?.removeEventListener?.(HOST_STATE_CHANGED_EVENT, fetchNow);
      events?.off?.(GAME_RESUME_EVENT, fetchNow);
      this.removeStateWake = null;
    };
  }

  /// #194 Energy saver: while the native host says nothing of visualizer is
  /// looked at, the field freezes and the poll stops; the last world stays
  /// drawn. The next look fetches at once and lets the field move again. The
  /// host's global covers a pause sent before this scene started.
  installEnergySaver(host = globalThis, documentTarget = host.document) {
    this.removeEnergySaver?.();
    // A native window can stay visible while WebKit considers it hidden.
    // Its host already accounts for occlusion, minimisation and scroll.
    const updatePolling = () => {
      const hidden = host.blobWorldNativeClock !== true &&
        (documentTarget?.hidden === true || documentTarget?.visibilityState === "hidden");
      this.client?.setPaused(this.energyPaused || hidden);
    };
    const apply = (event) => {
      this.energyPaused = hostEnergyPaused(event, host);
      updatePolling();
      this.idle?.setPaused(this.energyPaused);
    };
    host?.addEventListener?.(HOST_ENERGY_SAVER_EVENT, apply);
    documentTarget?.addEventListener("visibilitychange", updatePolling);
    this.removeEnergySaver = () => {
      host?.removeEventListener?.(HOST_ENERGY_SAVER_EVENT, apply);
      documentTarget?.removeEventListener("visibilitychange", updatePolling);
      this.removeEnergySaver = null;
    };
    apply(null);
  }

  installResizeHandler() {
    if (this.onResize) return;
    let previousBounds = this.motionBounds();
    this.onResize = () => {
      const bounds = this.motionBounds();
      // Carry relative positions across detach/shrink. Clamping old desktop
      // coordinates alone sends most of the crowd to the bottom/right walls.
      for (const view of this.nodes.values()) {
        if (!view.motion || view.dragging) continue;
        view.motion.x *= bounds.width / previousBounds.width;
        view.motion.y *= bounds.height / previousBounds.height;
        view.container.setPosition(view.motion.x, view.motion.y);
      }
      previousBounds = bounds;
      // The detachable window asks for ?compact=auto: a small window takes the
      // compact metrics, a roomy one the desktop metrics, live as it resizes.
      if (this.compactParam === "auto") {
        const compact = compactLayoutFor("auto", { width: this.scale.width, height: this.scale.height });
        if (compact !== this.compact) {
          this.compact = compact;
          this.guardianContainer?.destroy();
          this.createGuardian();
        }
      }
      this.drawBackdrop();
      this.renderWorld(this.world, { added: [], removed: [] });
    };
    this.scale.on("resize", this.onResize);
  }

  motionBounds() {
    const bounds = viewportSize(this.scale);
    return bounds;
  }

  update(_time, deltaMs) {
    // Clear on privacy refresh/despawn even if the pointer has not moved.
    if (this.game?.canvas && this.hoveredBlobID != null) {
      this.game.canvas.title = this.hideNames ? "" : (this.nodes.get(this.hoveredBlobID)?.node.tooltip ?? "");
    }
    const views = [...this.nodes.values()].filter((view) => view.motion);
    const bodies = views.map((view) => {
      // A held blob never yields to a name's keep-out; the others do.
      view.motion.pinned = Boolean(view.dragging && view.dragTarget);
      if (view.dragging && view.dragTarget) {
        // A resize can invalidate the last pointer event's position.
        view.dragTarget = this.clampedDragPoint(view, view.dragTarget.x, view.dragTarget.y);
        view.motion.x = view.dragTarget.x;
        view.motion.y = view.dragTarget.y;
        view.motion.vx = 0;
        view.motion.vy = 0;
      } else {
        view.motion.x = view.container.x;
        view.motion.y = view.container.y;
      }
      return view.motion;
    });
    if (!this.reducedMotion) stepFloatBodies(bodies, this.motionBounds(), deltaMs / 1000);
    views.forEach((view) => {
      if (view.dragging && view.dragTarget) {
        // Re-pin after the physics step: collisions shoved the neighbors, and
        // the held blob snaps back to the cursor — infinite mass.
        view.motion.x = view.dragTarget.x;
        view.motion.y = view.dragTarget.y;
        view.motion.vx = 0;
        view.motion.vy = 0;
      }
      view.container.setPosition(view.motion.x, view.motion.y);
      this.syncNameTag(view);
      const badgeSide = view.motion.x > this.scale.width / 2 ? "left" : "right";
      if (view.node.status === "working" && badgeSide !== view.workBadgeSide) {
        view.node = { ...view.node, x: view.motion.x, y: view.motion.y };
        this.drawActiveDecor(view, view.node);
        view.workBadgeSide = badgeSide;
      }
    });
  }

  /// Keeps a name on the name layer under its body, following the body's bob,
  /// pulse, spawn scale and fade.
  syncNameTag(view) {
    const { container, body, label } = view;
    if (!label) return;
    const scale = container.scale;
    label.setPosition(container.x, container.y + (body.y + view.labelOffsetY * body.scaleY) * scale);
    label.setScale(scale * body.scaleX);
    label.setAlpha(container.alpha * (this.backgroundLabelAlpha ?? 1));
  }

  /// Keeps a dragged blob's center inside the same wall bounds its wandering
  /// respects, so it can't be parked with its label or badge clipped offscreen.
  clampedDragPoint(view, x, y) {
    return clampedBodyPoint(view.motion, this.motionBounds(), x, y);
  }

  shutdown() {
    this.stopRuntime();
  }

  stopRuntime() {
    this.removeStateWake?.();
    this.removeEnergySaver?.();
    this.removeMotionListener?.();
    this.removeMotionListener = null;
    this.events?.off?.(Phaser.Scenes.Events.DESTROY, this.stopRuntime, this);
    this.client?.stop();
    this.client = null;
    this.idle?.dispose();
    this.idle = null;
    if (this.onResize) {
      this.scale.off("resize", this.onResize);
      this.onResize = null;
    }
    for (const handle of this.pendingDespawns.values()) {
      handle.remove(false);
    }
    this.pendingDespawns.clear();
    // A restarted scene must never touch this runtime's GameObjects — Phaser
    // destroys them with the scene, so a surviving map entry would hand
    // updateNode a destroyed container. Mid-despawn views go the same hard way:
    // their tween onComplete may never fire once the loop stops.
    for (const view of this.nodes.values()) {
      this.stopViewTweens(view);
      this.destroyView(view);
    }
    this.nodes.clear();
    for (const pending of this.despawningViews.values()) {
      pending.chain.remove();
      this.destroyView(pending.view);
    }
    this.despawningViews.clear();
  }

  // ---- CRT ops-room backdrop (s111, owner pick over the cave) --------------
  //
  // The whole field reads as one big phosphor display: a faint violet grid on
  // the app's dark base, sparse teal "sensor" specks, scanlines over the whole
  // scene, a slow raster sweep, and a dithered pixel vignette pooling in the
  // corners. It deliberately ties into the little monitors the working blobs
  // carry — the room IS the screen they're drawn on.

  drawBackdrop() {
    const { width, height } = this.scale;
    this.generateGridTile();
    this.generateScanlineTile();
    this.generateSweepBand();

    // Base grid sits behind the blobs; scanlines wash over EVERYTHING (that is
    // what makes it a CRT rather than wallpaper) at a low enough alpha that
    // labels stay readable.
    const grid = this.ensureBackdropTile("backdrop", "crt-grid-tile", -10);
    grid.setSize(width, height);
    grid.setPosition(width / 2, height / 2);

    const scanlines = this.ensureBackdropTile("crt-scanlines", "crt-scanline-tile", 40);
    scanlines.setSize(width, height);
    scanlines.setPosition(width / 2, height / 2);
    scanlines.setAlpha(0.16);

    this.layoutSweep(width, height);
    this.drawVignette(width, height);
  }

  ensureBackdropTile(name, textureKey, depth) {
    const existing = this.children.getByName(name);
    if (existing) return existing;
    const tile = this.add.tileSprite(0, 0, 8, 8, textureKey);
    tile.setName(name);
    tile.setDepth(depth);
    return tile;
  }

  /// The slow raster sweep — a soft additive band drifting down the screen the
  /// way a phosphor refresh does. Pure decoration, so per the s111 rule its
  /// tween is ALWAYS-RUNNING; it never depends on state bookkeeping to be
  /// alive. Rebuilt on resize because the travel range depends on the height.
  layoutSweep(width, height) {
    if (this.reducedMotion) return;
    let sweep = this.children.getByName("crt-sweep");
    if (!sweep) {
      sweep = this.add.image(0, 0, "crt-sweep-band");
      sweep.setName("crt-sweep");
      sweep.setDepth(39);
      sweep.setBlendMode(Phaser.BlendModes.ADD);
      sweep.setAlpha(0.06);
    }
    sweep.setDisplaySize(width, 90);
    sweep.setPosition(width / 2, -60);
    this.sweepTween?.remove();
    this.sweepTween = this.tweens.add({
      targets: sweep,
      y: { from: -60, to: height + 60 },
      duration: 9000,
      repeat: -1,
      repeatDelay: 2600,
      ease: "Linear",
    });
  }

  /// Dithered corner vignette, regenerated per screen size (the Bayer stipple
  /// depends on the distance field, so it cannot be a tile). Stale sizes evict
  /// their texture so window resizes don't accumulate canvases. Sits BEHIND
  /// the blobs (above the grid only): the first cut drew it over the whole
  /// scene like the scanlines, and the stipple dots read as a weird texture
  /// crawling over any blob parked near an edge (owner report). The corner
  /// darkening is a backdrop treatment, not a screen-glass effect — only the
  /// uniform scanlines belong on top of the sprites.
  drawVignette(width, height) {
    const w = Math.max(8, Math.round(width));
    const h = Math.max(8, Math.round(height));
    const key = `crt-vignette-${w}x${h}`;
    if (!this.textures.exists(key)) {
      const tex = this.textures.createCanvas(key, w, h);
      const ctx = tex.getContext();
      ctx.imageSmoothingEnabled = false;
      ctx.fillStyle = "rgba(0, 0, 0, 0.28)";
      const block = this.compact ? 3 : 4;
      const cx = w / 2;
      const cy = h / 2;
      for (let by = 0; by * block < h; by += 1) {
        for (let bx = 0; bx * block < w; bx += 1) {
          const dx = (bx * block + block / 2 - cx) / cx;
          const dy = (by * block + block / 2 - cy) / cy;
          const darkness = Math.min(1, Math.max(0, (Math.hypot(dx, dy) - 0.7) / 0.7));
          const threshold = (BAYER_4X4[by % 4][bx % 4] + 0.5) / 16;
          if (darkness > threshold) ctx.fillRect(bx * block, by * block, block, block);
        }
      }
      tex.refresh();
    }
    let vignette = this.children.getByName("crt-vignette");
    if (vignette && vignette.texture?.key !== key) {
      const staleKey = vignette.texture.key;
      vignette.destroy();
      if (this.textures.exists(staleKey)) this.textures.remove(staleKey);
      vignette = null;
    }
    if (!vignette) {
      vignette = this.add.image(w / 2, h / 2, key);
      vignette.setName("crt-vignette");
      vignette.setDepth(-9);
    }
    vignette.setPosition(w / 2, h / 2);
  }

  generateGridTile() {
    const key = "crt-grid-tile";
    if (this.textures.exists(key)) return;
    const size = 48;
    const tex = this.textures.createCanvas(key, size, size);
    const ctx = tex.getContext();
    ctx.imageSmoothingEnabled = false;

    const base = "#08060f";      // near-black with the brand's violet cast
    const gridFine = "#0f0b1b";  // 16px sub-grid — barely there
    const gridMajor = "#161027"; // 48px major grid
    const tick = "#241a3e";      // "+" arms where major lines cross
    const speck = "#12302a";     // phosphor specks, same family as the monitor screens
    const speckCore = "#1d4a3a";

    ctx.fillStyle = base;
    ctx.fillRect(0, 0, size, size);

    ctx.fillStyle = gridFine;
    for (const line of [16, 32]) {
      ctx.fillRect(line, 0, 1, size);
      ctx.fillRect(0, line, size, 1);
    }
    ctx.fillStyle = gridMajor;
    ctx.fillRect(0, 0, 1, size);
    ctx.fillRect(0, 0, size, 1);

    // Small "+" arms around the major intersection; the far-edge halves wrap
    // when the tile repeats, completing each cross.
    ctx.fillStyle = tick;
    ctx.fillRect(1, 0, 2, 1);
    ctx.fillRect(size - 2, 0, 2, 1);
    ctx.fillRect(0, 1, 1, 2);
    ctx.fillRect(0, size - 2, 1, 2);

    // Sparse deterministic phosphor specks — dim sensor dots on the big screen.
    for (let y = 2; y < size; y += 2) {
      for (let x = 2; x < size; x += 2) {
        const hash = ((x * 73856093) ^ (y * 19349663)) >>> 0;
        if (hash % 97 === 3) {
          ctx.fillStyle = hash % 5 === 0 ? speckCore : speck;
          ctx.fillRect(x, y, 1, 1);
        }
      }
    }

    tex.refresh();
  }

  generateScanlineTile() {
    const key = "crt-scanline-tile";
    if (this.textures.exists(key)) return;
    const tex = this.textures.createCanvas(key, 4, 3);
    const ctx = tex.getContext();
    ctx.clearRect(0, 0, 4, 3);
    ctx.fillStyle = "rgba(0, 0, 0, 0.55)";
    ctx.fillRect(0, 2, 4, 1);
    tex.refresh();
  }

  generateSweepBand() {
    const key = "crt-sweep-band";
    if (this.textures.exists(key)) return;
    const bandH = 48;
    const tex = this.textures.createCanvas(key, 4, bandH);
    const ctx = tex.getContext();
    ctx.clearRect(0, 0, 4, bandH);
    for (let y = 0; y < bandH; y += 1) {
      const glow = Math.sin((Math.PI * y) / (bandH - 1));
      ctx.fillStyle = `rgba(126, 244, 210, ${(glow * 0.5).toFixed(3)})`;
      ctx.fillRect(0, y, 4, 1);
    }
    tex.refresh();
  }

  createGuardian() {
    const scale = this.compact ? 4 : 8;
    const palette = DEFAULT_PALETTE.parent;
    // Guardian uses the round (claude-family) parent; the empty-state
    // figure has no provider, so default shape applies. Drawn EMPTY (fill 0),
    // as in the original Blob World — an idle world's guardian carries no
    // context, and the hollow body reads as "nothing running" from across the
    // room.
    const key = textureKeyFor("__empty__", "parent", 0, "sleep", "round");
    if (!this.textures.exists(key)) {
      this.drawBlobTexture(key, palette, SPRITE_GRIDS["blob-round-parent"], 0, true);
    }
    const halfH = 8 * scale;
    const typo = this.compact ? TYPO.compact : TYPO.desktop;
    this.guardianContainer = this.add.container(this.scale.width / 2, this.scale.height / 2);
    const shadow = this.add.ellipse(0, halfH + 4, 12 * scale, 4, 0x000000, 0.4);
    const sprite = this.add.image(0, 0, key);
    sprite.setScale(scale);
    sprite.setTint(STATUS_TINTS.available);

    const text = this.add.text(0, halfH + (this.compact ? 14 : 24), "no active sessions", {
      color: "#8b949e",
      fontFamily: '"Press Start 2P", monospace',
      fontSize: `${typo.guardianLabel}px`,
      resolution: 2,
    }).setOrigin(0.5, 0);
    // The empty-world guardian is a sleeping blob too, so it carries the same
    // emanating z-z-Z stack; without it the one blob on screen in an idle
    // world looks awake.
    const guardianSleep = this.createSleepGlyphs(halfH * 0.72, -halfH * 0.85, typo.guardianSleep);
    this.guardianContainer.add([shadow, sprite, guardianSleep.container, text]);
    this.guardianContainer.setVisible(false);
  }

  updateGuardian(visible) {
    if (!this.guardianContainer) return;
    this.guardianContainer.setVisible(visible);
    if (visible) {
      this.guardianContainer.setPosition(this.scale.width / 2, this.scale.height / 2);
    }
  }

  renderWorld(rawWorld, diff, options = {}) {
    // A changed world gets full-rate frames while its layout settles.
    this.idle?.poke();
    const world = this.awakeOnly ? awakeOnlyWorld(rawWorld) : rawWorld;
    this.world = world;
    const layout = this.layoutFor(world);
    const liveIds = new Set(layout.map((node) => node.id));
    const parents = paletteParents(layout);
    // Retain only independent allocations. A node that starts borrowing frees
    // its slot; one whose parent disappears must not keep the borrowed color.
    const retainedIds = new Set([...liveIds, ...this.nodes.keys()].filter((id) => !parents.has(id)));
    const previous = retainLivePaletteAssignments(this.ownProcessPalettes, retainedIds);
    this.ownProcessPalettes = allocateProcessPalettes(
      layout.map((node) => node.id).filter((id) => !parents.has(id)),
      previous,
    );
    this.processPalettes = inheritParentPalettes(this.ownProcessPalettes, parents);

    // Snapshot live container positions before despawn deletes anything —
    // the collect animation (v0.4) needs a parent's last known coords even
    // when that parent is itself being removed in the same tick.
    const positionSnapshot = new Map();
    for (const [id, view] of this.nodes.entries()) {
      positionSnapshot.set(id, { x: view.container.x, y: view.container.y });
    }

    const now = performance.now();
    for (const [id, view] of this.nodes.entries()) {
      if (liveIds.has(id)) continue;
      // If this id is already pending despawn, leave the timer running.
      if (this.pendingDespawns.has(id)) continue;

      const parentId = view.node?.parentId ?? null;
      const parentPos = parentId ? positionSnapshot.get(parentId) ?? null : null;
      const lifetime = now - (view.spawnedAt ?? 0);
      if (!this.reducedMotion && lifetime < MIN_LIFETIME_MS) {
        const delay = MIN_LIFETIME_MS - lifetime;
        const handle = this.time.delayedCall(delay, () => {
          this.pendingDespawns.delete(id);
          // The view may have been replaced by a re-spawn under the same id
          // (rare, but possible). Only despawn if it's still the same view.
          const current = this.nodes.get(id);
          if (current === view) this.despawn(id, view, parentPos);
        });
        this.pendingDespawns.set(id, handle);
        continue;
      }
      this.despawn(id, view, parentPos);
    }

    const addedSet = new Set(diff.added ?? []);
    for (const node of layout) {
      // If a blob was about to despawn but reappeared, cancel the deferred call.
      const pending = this.pendingDespawns.get(node.id);
      if (pending) {
        pending.remove(false);
        this.pendingDespawns.delete(node.id);
      }
      const existing = this.nodes.get(node.id);
      if (existing && (existing.node.role !== node.role || existing.node.scale !== node.scale
        || existing.node.labelSize !== node.labelSize || existing.node.sleepSize !== node.sleepSize)) {
        // Role promotion (a worker spawning its own subagent becomes a
        // helper) changes scale, sprite grid, label size, and every offset
        // computed from them at spawn time. updateNode only swaps the texture,
        // so a promoted blob kept worker geometry for its whole life — a
        // helper-sized collision envelope around a worker-sized body, with
        // a worker-sized label (s111). Rebuild the view in place, keeping the
        // blob's current position and skipping the spawn animation. A crowd
        // step (round 2) lands here too: same role, new size — eased below.
        this.rebuildNodeInPlace(node.id, existing, node);
        continue;
      }
      if (existing) {
        this.updateNode(existing, node);
      } else {
        this.spawnNode(node, addedSet);
      }
    }

    // Header was removed (the blobs tell the story). Counts still go to the console
    // on every render so the same info is one DevTools tab away. /state and
    // /api/state expose the same data programmatically.
    const projects = world.projects ?? [];
    const visibleNodes = layout;
    const activeNodes = visibleNodes.filter((node) => node.status === "working").length;
    const availableNodes = visibleNodes.filter((node) => isSleeping(node)).length;
    const subAgents = [];
    projects.forEach((p) => {
      subAgents.push(
        ...(p.looseWorkers ?? []),
        ...((p.helpers ?? []).flatMap((s) => [s, ...(s.workers ?? [])])),
      );
    });
    const stalePrefix = world.stale ? "[STALE] " : "";
    console.log(
      `[BlobScene] ${stalePrefix}${projects.length} projects / ${activeNodes} active / ${availableNodes} idle / ${subAgents.length} agents`,
    );

    this.updateGuardian(projects.length === 0);
    // Only a real reading counts toward the celebration: the empty placeholder
    // world drawn before the first poll (and resize redraws) must neither play
    // it nor re-arm it.
    if (options.live) this.checkMilestones(layout);
  }

  /// The 100 celebration (round 2): the TOTAL of every shape in the window —
  /// blobs, squares, triangles, robots — reaching 100, never one session's
  /// lane. Played once per crowd; it re-arms after the field thins out
  /// (layout.js milestoneStep). The flag is kept in page storage so a reload
  /// (a Hide idle / Hide names switch reloads the scene) does not replay it.
  checkMilestones(layout) {
    if (this.milestoneCelebrated == null) this.milestoneCelebrated = this.readMilestoneFlag();
    const total = totalShapeCount(layout);
    const step = milestoneStep(total, this.milestoneCelebrated);
    if (step.celebrated !== this.milestoneCelebrated) {
      this.milestoneCelebrated = step.celebrated;
      this.writeMilestoneFlag(step.celebrated);
    }
    if (step.play && !this.celebrating && !this.reducedMotion) this.playMilestone(layout);
  }

  readMilestoneFlag() {
    if (this.simulation > 0) return false;
    try { return window.localStorage.getItem(MILESTONE_STORAGE_KEY) === "1"; }
    catch { return false; }
  }

  writeMilestoneFlag(celebrated) {
    if (this.simulation > 0) return;
    try {
      if (celebrated) window.localStorage.setItem(MILESTONE_STORAGE_KEY, "1");
      else window.localStorage.removeItem(MILESTONE_STORAGE_KEY);
    } catch (error) {
      console.warn("Achievement presentation state unavailable", error);
    }
  }

  playMilestone(layout) {
    this.celebrating = true;
    this.idle?.poke({ holdMs: MILESTONE_HOLD_MS });
    const w = this.scale.width;
    const h = this.scale.height;
    const overlay = this.add.container(w / 2, h / 2).setDepth(10000).setAlpha(0);
    const ink = this.add.graphics();
    ink.fillStyle(0x08060f, 0.78).fillRect(-w / 2, -h / 2, w, h);
    ink.lineStyle(3, 0xf5c64a).strokeRect(-Math.min(w * 0.44, 310), -Math.min(h * 0.43, 190),
      Math.min(w * 0.88, 620), Math.min(h * 0.86, 380));
    overlay.add(ink);
    // A little parade: one sprite of each family the crowd is made of
    // (round blob, square, triangle, robot), borrowed from live views.
    const families = shapeFamiliesIn(layout);
    const paradeScale = Math.max(2.6, Math.min(w / 130, 4.2));
    const paradeGap = 16 * paradeScale + 10;
    families.forEach((shape, index) => {
      const sample = [...this.nodes.values()].find((view) => view.node?.shape === shape);
      if (!sample) return;
      const x = (index - (families.length - 1) / 2) * paradeGap;
      overlay.add(this.add.image(x, -Math.min(h * 0.21, 85), sample.sprite.texture.key).setScale(paradeScale));
    });
    const style = (size, color) => ({ fontFamily: '"Press Start 2P", monospace',
      fontSize: `${size}px`, color, align: "center", resolution: 2 });
    const number = this.add.text(0, 8, "0", style(this.compact ? 28 : 42, "#f5c64a")).setOrigin(0.5);
    const title = this.add.text(0, 49, "BLOBS IN THE WORLD", style(this.compact ? 10 : 15, "#9eff5a"))
      .setOrigin(0.5).setAlpha(0);
    const greeting = this.add.text(0, 76, "CONGRATULATIONS!", style(this.compact ? 9 : 12, "#ff91aa"))
      .setOrigin(0.5).setStroke("#270c24", 3).setAlpha(0);
    const confetti = this.add.graphics();
    const palette = [0x9eff5a, 0xf5c64a, 0xff6b8a, 0x6dc7ff, 0xc97df0];
    for (let i = 0; i < 48; i++) {
      const x = ((i * 73) % Math.max(80, w * 0.75)) - Math.max(80, w * 0.75) / 2;
      const y = ((i * 113) % Math.max(80, h * 0.67)) - Math.max(80, h * 0.67) / 2;
      confetti.fillStyle(palette[i % palette.length]).fillRect(x, y, 4 + i % 3, 4 + i % 3);
    }
    confetti.setAlpha(0);
    overlay.add([number, title, greeting, confetti]);
    this.milestoneOverlay = overlay;
    const labelFade = { alpha: 1 };
    const syncLabels = () => {
      this.backgroundLabelAlpha = labelFade.alpha;
      for (const view of this.nodes.values()) {
        view.label.setAlpha(labelFade.alpha);
        view.overflowText.setAlpha(labelFade.alpha);
      }
    };
    this.tweens.add({ targets: labelFade, alpha: 0, duration: 320, onUpdate: syncLabels });
    this.tweens.add({ targets: overlay, alpha: 1, duration: 320 });
    const counter = { value: 0 };
    this.tweens.add({ targets: counter, value: 100, duration: 1450, ease: "Cubic.out",
      onUpdate: () => number.setText(String(Math.floor(counter.value))),
      onComplete: () => {
        number.setText("100");
        title.setAlpha(1);
        greeting.setAlpha(1);
        confetti.setAlpha(1);
        this.tweens.add({ targets: confetti, alpha: 0.35, duration: 240, yoyo: true, repeat: 3 });
      } });
    const holdForScreenshot = new URLSearchParams(window.location.search).get("simulateHold") === "1"
      && this.simulation > 0;
    this.time.delayedCall(holdForScreenshot ? 15000 : 3500, () => {
      this.tweens.add({ targets: labelFade, alpha: 1, duration: 450, onUpdate: syncLabels,
        onComplete: () => { syncLabels(); this.backgroundLabelAlpha = null; } });
      this.tweens.add({ targets: overlay, alpha: 0, duration: 450,
        onComplete: () => { overlay.destroy(); this.milestoneOverlay = null; this.celebrating = false; } });
    });
  }

  layoutFor(world) {
    return buildFloatField(
      world,
      this.motionBounds(),
      { compact: this.compact, hideNames: this.hideNames },
    );
  }

  spawnNode(node, addedSet) {
    // A despawned id can respawn while its fade-out is still frozen mid-tween
    // (see destroyPendingDespawn) — clear the half-dead view first.
    this.destroyPendingDespawn(node.id);
    const animate = !this.reducedMotion && addedSet.has(node.id);
    const container = this.add.container(node.x, node.y);
    const body = this.add.container(0, 0);
    const halfH = 8 * node.scale;
    // The monitor badge and its blinking cursor live in one group so the
    // work pulse tween moves them together — a cursor tweened separately
    // would drift off the screen during the pulse.
    const workBadge = this.add.graphics();
    const workCursor = this.add.graphics();
    const workGroup = this.add.container(0, 0, [workBadge, workCursor]);
    const shadow = this.add.ellipse(0, halfH + 4, 12 * node.scale, 4, 0x000000, 0.4);
    const textureKey = this.ensureProjectTexture(node.id, node.role, node.context, node.status, node.provider, node.kind);
    const sprite = this.add.image(0, 0, textureKey);
    const typo = this.compact ? TYPO.compact : TYPO.desktop;
    // A crowded field draws smaller names and zzZ (motion.js visualBoundsFor
    // returns the exact sizes its wall bounds were charged for).
    const labelSize = node.labelSize ?? labelFontSizeFor(node.role, this.compact);
    const sleep = this.createSleepGlyphs(halfH * 0.72, -halfH * 0.85, node.sleepSize ?? typo.sleep);

    const labelGap = labelGapFor(node.role, this.compact);
    // Peer-machine sessions (display-only rows merged from the other Mac) keep
    // their identity palette but wear a grey name — the one visual cue that a
    // blob lives on the other machine.
    // Names live on their own layer ABOVE every shape and monitor (round 2
    // review: in a crowd, neighbours and their monitors painted over names).
    // update() keeps each name under its body (syncNameTag). In a crowded
    // field the name also sits on a dark plate, so a shape drifting behind
    // it never breaks the letters.
    const crowded = (node.crowd ?? 1) < 1;
    const label = this.add.text(node.x, node.y + halfH + labelGap, this.shortLabel(node.label, node.role, node.labelMaxLength), {
      align: "center",
      color: node.remote ? REMOTE_LABEL_COLOR : "#f2f6fb",
      fontFamily: '"Press Start 2P", monospace',
      fontSize: `${labelSize}px`,
      resolution: 2,
      ...(crowded ? { backgroundColor: NAME_PLATE_COLOR, padding: { x: NAME_PLATE_PAD_X, y: 1 } } : {}),
    }).setOrigin(0.5, 0).setDepth(NAME_LAYER_DEPTH);
    // The field is a busy starfield and blobs drift over each other, so a name
    // sitting on the background alone loses its edges. An outline in the field's
    // own ink keeps every glyph readable wherever the blob wanders.
    label.setStroke("#05030f", Math.max(2, Math.round(labelSize / 3)));
    label.setAlpha(this.backgroundLabelAlpha ?? 1);
    // Hide names (round 2, #24): the name goes; badges, zzZ and monitors stay.
    // A crowded field also drops helper names (layout.js nameShownFor).
    label.setVisible(node.nameShown ?? !this.hideNames);
    const overflowBadge = node.overflowBadge ?? {
      x: halfH - 2,
      y: Math.max(0, halfH - typo.overflow - 1),
      originX: 1,
      originY: 0,
    };
    const overflowText = this.add.text(overflowBadge.x, overflowBadge.y, "", {
      color: "#f0b86e",
      fontFamily: '"Press Start 2P", monospace',
      fontSize: `${typo.overflow}px`,
      resolution: 2,
    }).setOrigin(overflowBadge.originX, overflowBadge.originY);
    overflowText.setAlpha(this.backgroundLabelAlpha ?? 1);

    sprite.setScale(node.scale);
    // Blobs are grabbable: the sprite is the hit area, and drag handlers are
    // scene-level (see create()). The web view forwards wheel events to the
    // dashboard, but mouse clicks still land here — the two don't conflict.
    sprite.setInteractive({ useHandCursor: true, draggable: true });
    sprite.setData("blobId", node.id);
    // Native canvas title follows the current view node (never a stale spawn).
    const showTitle = () => {
      this.hoveredBlobID = node.id;
      if (this.game?.canvas) this.game.canvas.title = this.hideNames ? "" : (this.nodes.get(node.id)?.node.tooltip ?? "");
    };
    const hideTitle = () => {
      this.hoveredBlobID = null;
      if (this.game?.canvas) this.game.canvas.title = "";
    };
    sprite.on("pointerover", showTitle).on("pointerout", hideTitle);
    label.setInteractive().on("pointerover", showTitle).on("pointerout", hideTitle);
    body.add([shadow, sprite, workGroup, sleep.container, overflowText]);
    container.add(body);
    container.setAlpha(animate ? 0 : 1);
    container.setScale(animate ? 0.82 : 1);
    // Parents draw above helpers, helpers above workers, so a session's
    // name and monitor are never painted over by a helper drifting past.
    container.setDepth(node.role === "parent" ? 3 : node.role === "helper" ? 2 : 1);

    const bobTween = this.tweens.add({
      targets: body,
      y: -8,
      duration: 950 + Math.random() * 500,
      yoyo: true,
      repeat: -1,
      ease: "Sine.inOut",
      paused: true,
    });
    const workTween = this.tweens.add({
      targets: workGroup,
      alpha: { from: 0.75, to: 1 },
      y: { from: 0, to: -3 },
      scaleX: { from: 1, to: 1.04 },
      scaleY: { from: 1, to: 1.04 },
      duration: 800,
      yoyo: true,
      repeat: -1,
      ease: "Sine.inOut",
      paused: true,
    });
    // Terminal-style cursor blink on the monitor screen — a hard on/off snap
    // (not a fade), matching the pixel aesthetic. Composes with the group
    // pulse because container alpha multiplies through to children.
    //
    // Deliberately ALWAYS-RUNNING (as is the zzZ tween below): these are pure
    // decorations whose rendering is already gated by visibility, so they get
    // no pause/resume choreography at all — the s111 first cut wired them
    // paused-then-resumed and the zzZ shipped visibly static, so decoration
    // tweens no longer depend on state-branch bookkeeping to be alive.
    const cursorBlinkTween = this.tweens.add({
      targets: workCursor,
      alpha: { from: 1, to: 0 },
      duration: 460,
      yoyo: true,
      repeat: -1,
      ease: (t) => (t < 0.5 ? 0 : 1),
    });

    // v0.4: gentle "breathing" pulse for sleeping blobs so they read as alive-but-resting,
    // not dead. Plays only when status === "available" (see updateNode).
    const sleepPulseTween = this.tweens.add({
      targets: body,
      scaleX: { from: 1, to: 1.04 },
      scaleY: { from: 1, to: 1.04 },
      duration: 2200,
      yoyo: true,
      repeat: -1,
      ease: "Sine.inOut",
      paused: true,
    });

    const view = {
      container,
      body,
      workBadge,
      workCursor,
      workGroup,
      sleepGroup: sleep.container,
      sleepTweens: sleep.tweens,
      sprite,
      label,
      labelOffsetY: halfH + labelGap,
      overflowText,
      node,
      dragging: false,
      dragTarget: null,
      flingVX: 0,
      flingVY: 0,
      motion: {
        id: node.id,
        x: node.x,
        y: node.y,
        vx: node.vx,
        vy: node.vy,
        radius: node.radius,
        boundX: node.boundX,
        boundY: node.boundY,
        targetSpeed: node.targetSpeed,
        ...nameClearanceOf(node),
      },
      workBadgeSide: node.x > this.scale.width / 2 ? "left" : "right",
      bobTween,
      workTween,
      cursorBlinkTween,
      sleepPulseTween,
      spawnedAt: performance.now(),
    };
    this.nodes.set(node.id, view);
    this.updateNode(view, node);
    this.syncNameTag(view);

    if (animate) {
      this.tweens.add({
        targets: container,
        alpha: 1,
        scale: 1,
        duration: 220,
        ease: "Back.out",
      });
      // v0.4: pixel puff burst at spawn position.
      this.spawnPuff(node.x, node.y, node.scale);
      // v0.4: dispatch streak from parent — only when parent already existed last
      // tick (otherwise the whole project just appeared and the streak adds noise).
      const parentIsNew = node.parentId ? addedSet.has(node.parentId) : false;
      if (node.parentId && !parentIsNew) {
        const parentView = this.nodes.get(node.parentId);
        if (parentView) {
          this.dispatchStreak(
            parentView.container.x,
            parentView.container.y,
            node.x,
            node.y,
          );
        }
      }
    }
  }

  // v0.4: a small glowing pixel that streaks from a parent blob (parent or
  // helper) to the freshly-spawned child position. Reads as "the parent
  // just dispatched a worker" without needing a sprite or particle system.
  dispatchStreak(x0, y0, x1, y1) {
    const dot = this.add.graphics();
    dot.fillStyle(0xffe49b, 1);
    dot.fillRect(-2, -2, 4, 4);
    dot.setPosition(x0, y0);
    dot.setDepth(6);
    this.tweens.add({
      targets: dot,
      x: x1,
      y: y1,
      alpha: { from: 1, to: 0 },
      duration: 320,
      ease: "Cubic.in",
      onComplete: () => dot.destroy(),
    });
  }

  // v0.4: simple expanding ring + fade for worker spawn. No particle system needed.
  spawnPuff(x, y, scale) {
    const ring = this.add.graphics();
    const radius = Math.max(4, scale * 1.5);
    ring.lineStyle(2, 0xffffff, 0.95);
    ring.strokeCircle(0, 0, radius);
    ring.setPosition(x, y);
    ring.setDepth(5);
    this.tweens.add({
      targets: ring,
      scale: { from: 0.4, to: 2.4 },
      alpha: { from: 0.95, to: 0 },
      duration: 380,
      ease: "Cubic.out",
      onComplete: () => ring.destroy(),
    });
  }

  /// Hard rebuild for geometry changes (role/scale). Tweens are stopped and
  /// the container destroyed synchronously — no despawn animation, and no
  /// releaseProcessResources: the palette and other textures stay live because
  /// the same id respawns immediately. Position and velocity carry over so the
  /// blob doesn't teleport.
  rebuildNodeInPlace(id, view, node) {
    const carried = {
      ...node,
      x: view.motion.x,
      y: view.motion.y,
      vx: view.motion.vx,
      vy: view.motion.vy,
    };
    this.stopViewTweens(view);
    this.destroyView(view);
    this.nodes.delete(id);
    this.spawnNode(carried, new Set());
    // Crowd sizing (round 2) changes a body's size in steps; ease from the old
    // size to the new one so the field shrinks and grows smoothly instead of
    // snapping.
    const rebuilt = this.nodes.get(id);
    const previousScale = Number(view.node?.scale);
    if (rebuilt && !this.reducedMotion && view.node?.role === node.role && previousScale > 0 && previousScale !== node.scale) {
      rebuilt.container.setScale(previousScale / node.scale);
      rebuilt.resizeTween = this.tweens.add({
        targets: rebuilt.container,
        scale: 1,
        duration: 420,
        ease: "Sine.inOut",
      });
    }
  }

  /// A view's name lives on the name layer, outside its container (round 2
  /// review), so the two are destroyed together.
  destroyView(view) {
    view.label?.destroy();
    view.container.destroy();
  }

  stopViewTweens(view) {
    view.resizeTween?.stop();
    view.bobTween?.stop();
    view.workTween?.stop();
    view.cursorBlinkTween?.stop();
    view.sleepTweens?.forEach((tween) => tween.stop());
    view.sleepPulseTween?.stop();
  }

  /// Hard-destroys a view whose despawn tween never finished: its onComplete
  /// runs on the render loop, which a hidden WKWebView freezes while polling
  /// continues. Called before a respawn of the same id — otherwise the old
  /// container briefly duplicates the blob, and ensureProjectTexture reuses
  /// textures baked with a palette the id may no longer own. Textures are
  /// evicted, the palette is NOT: the id is live again and renderWorld has
  /// already (re)allocated it.
  destroyPendingDespawn(id) {
    const pending = this.despawningViews.get(id);
    if (!pending) return;
    this.despawningViews.delete(id);
    pending.chain.remove();
    this.destroyView(pending.view);
    this.evictProcessTextures(id);
  }

  updateNode(view, node) {
    view.node = { ...node, x: view.container.x, y: view.container.y };
    view.motion.radius = node.radius;
    view.motion.boundX = node.boundX;
    view.motion.boundY = node.boundY;
    Object.assign(view.motion, nameClearanceOf(node));
    // Working blobs cruise; sleeping ones drift. Re-read every update so a blob
    // accelerates the moment its session starts a turn and eases back when it
    // finishes, rather than keeping whatever pace it was born with.
    view.motion.targetSpeed = targetSpeedFor(node.id, node.status);

    const textureKey = this.ensureProjectTexture(node.id, node.role, node.context, node.status, node.provider, node.kind);
    if (view.sprite.texture.key !== textureKey) {
      view.sprite.setTexture(textureKey);
    }
    view.sprite.setTint(STATUS_TINTS[node.status] ?? 0xffffff);
    view.sprite.setAlpha(isSleeping(node) ? SLEEP_BODY_ALPHA : 1);
    view.label.setText(this.shortLabel(node.label, node.role, node.labelMaxLength));
    view.label.setVisible(node.nameShown ?? !this.hideNames);
    if (view.overflowText) {
      const overflow = node.overflowCount ?? 0;
      view.overflowText.setText(overflow > 0 ? `+${overflow}` : "");
    }
    this.drawActiveDecor(view, view.node);
    this.drawSleepDecor(view.sleepGroup, view.node);

    if (node.status === "working") {
      if ((node.bobRange ?? 8) > 0) {
        if (view.bobTween && view.bobTween.isPaused()) view.bobTween.resume();
      } else if (view.bobTween && !view.bobTween.isPaused()) {
        view.bobTween.pause();
        view.body.y = 0;
      }
      // The monitor pulse would float a robot's antenna LED off its antenna.
      if (node.kind === "robot") this.pauseWorkTweens(view);
      else if (view.workTween && view.workTween.isPaused()) view.workTween.resume();
      this.pauseSleepDecorTweens(view);
    } else if (isSleeping(node)) {
      if (view.bobTween && !view.bobTween.isPaused()) {
        view.bobTween.pause();
        view.body.y = 0;
      }
      this.pauseWorkTweens(view);
      if (view.sleepPulseTween && view.sleepPulseTween.isPaused()) view.sleepPulseTween.resume();
    } else {
      if (view.bobTween && !view.bobTween.isPaused()) {
        view.bobTween.pause();
        view.body.y = 0;
      }
      this.pauseWorkTweens(view);
      this.pauseSleepDecorTweens(view);
    }
  }

  // The always-running decoration tweens (cursor blink, zzZ) are deliberately
  // absent here — their objects are simply hidden when out of state.
  pauseWorkTweens(view) {
    if (view.workTween && !view.workTween.isPaused()) view.workTween.pause();
    view.workGroup.setAlpha(1);
    view.workGroup.setPosition(0, 0);
    view.workGroup.setScale(1);
  }

  pauseSleepDecorTweens(view) {
    if (view.sleepPulseTween && !view.sleepPulseTween.isPaused()) {
      view.sleepPulseTween.pause();
      view.body.scaleX = 1;
      view.body.scaleY = 1;
    }
  }

  // v0.4: brief scale-up "pop" before fade so despawn reads as completion, not error.
  // If the parent is still on screen (or has a snapshot from this tick), we drift
  // the blob toward the parent first — the "collect/merge" gesture for sub-agents
  // returning to their parent/helper.
  despawn(id, view, parentPos) {
    this.nodes.delete(id);
    this.stopViewTweens(view);
    // The name lives on the name layer, outside the fading container.
    view.label.setVisible(false);
    // The destroy runs in the chain's onComplete, which cannot fire while the
    // render loop is stopped — the view is tracked in despawningViews until
    // then so a respawn of the same id can hard-destroy it (see spawnNode).
    const finish = () => {
      this.despawningViews.delete(id);
      this.destroyView(view);
      this.releaseProcessResources(id);
    };
    if (this.reducedMotion) return finish();
    if (parentPos) {
      this.despawningViews.set(id, {
        view,
        chain: this.tweens.chain({
          targets: view.container,
          tweens: [
            { x: parentPos.x, y: parentPos.y, scale: 0.5, alpha: 0.6, duration: 220, ease: "Quad.in" },
            { alpha: 0, scale: 0.15, duration: 120, ease: "Quad.in" },
          ],
          onComplete: finish,
        }),
      });
      return;
    }
    this.despawningViews.set(id, {
      view,
      chain: this.tweens.chain({
        targets: view.container,
        tweens: [
          { scale: 1.15, duration: 80, ease: "Quad.out" },
          { alpha: 0, scale: 0.7, duration: 180, ease: "Quad.in" },
        ],
        onComplete: finish,
      }),
    });
  }

  releaseProcessResources(id) {
    if (this.nodes.has(id)) return;
    this.ownProcessPalettes.delete(id);
    this.processPalettes.delete(id);
    this.evictProcessTextures(id);
  }

  evictProcessTextures(id) {
    const prefix = `blob-${identityKeyForProcess(id)}-`;
    for (const key of this.textures.getTextureKeys()) {
      if (key.startsWith(prefix)) this.textures.remove(key);
    }
  }

  showConnectionError(error) {
    // Header is gone; surface the error to the console for visibility.
    console.warn(`[BlobScene] state unavailable / ${error?.message ?? error}`);
  }

  shortLabel(label, role, maxLengthOverride) {
    if (!label) {
      return "session";
    }
    const defaultMaxLength = role === "worker" ? (this.compact ? 8 : 10) : 18;
    const maxLength = Number.isFinite(maxLengthOverride)
      ? Math.max(4, Math.floor(maxLengthOverride))
      : defaultMaxLength;
    return truncateLabel(label, maxLength);
  }


  /// The anime-style sleep glyphs (s111 owner ask): three z's — small, medium,
  /// large — stepping up and away from the head, each pulsing in and out of
  /// existence on a staggered phase, so sleep reads as EMANATING from the blob
  /// rather than as a static sticker. The single-Text `zzZ` this replaces has
  /// its own history: originally deleted (and the deletion locked in by a
  /// test), restored in s110, then found shipping static in s111.
  ///
  /// The tweens are ALWAYS-RUNNING per the decoration-tween rule at
  /// `cursorBlinkTween` — `drawSleepDecor` gates the whole group's visibility.
  createSleepGlyphs(x, y, fontSize) {
    const container = this.add.container(x, y);
    const tweens = [];
    const period = 2400;
    ["z", "z", "Z"].forEach((glyph, index) => {
      const size = Math.max(6, Math.round(fontSize * (0.6 + 0.28 * index)));
      const gx = index * fontSize * 0.62;
      const gy = -index * fontSize * 0.78;
      // One high-resolution glyph per size for the entire scene. Each
      // sleeper still has its own images, position, alpha and tween phase.
      const key = "sleep-glyph-" + glyph + "-" + size;
      if (!this.textures.exists(key)) {
        const source = this.make.text({
          x: 0, y: 0, text: glyph, add: false,
          style: { color: "#d7dee7", fontFamily: '"Press Start 2P", monospace', fontSize: size + "px", resolution: 2 },
        });
        const shared = this.textures.createCanvas(key, source.canvas.width, source.canvas.height);
        shared.getContext().drawImage(source.canvas, 0, 0);
        shared.refresh();
        source.destroy();
      }
      const text = this.add.image(gx, gy, key).setScale(0.5).setOrigin(0, 0.5).setAlpha(this.reducedMotion ? 1 : 0);
      container.add(text);
      tweens.push(this.tweens.add({
        targets: text,
        alpha: { from: 0, to: 1 },
        y: { from: gy + 3, to: gy - 3 },
        duration: period / 2,
        yoyo: true,
        repeat: -1,
        delay: (index * period) / 3,
        ease: "Sine.inOut",
      }));
    });
    return { container, tweens };
  }

  /// The sleeping counterpart to `drawActiveDecor`: shows the emanating z-z-Z
  /// stack for a resting blob and hides it otherwise.
  drawSleepDecor(sleepGroup, node) {
    sleepGroup.setVisible(isSleeping(node));
  }

  drawActiveDecor(view, node) {
    const workBadge = view.workBadge;
    const workCursor = view.workCursor;
    if (node.kind === "robot") {
      // A robot IS the machine, so no monitor: its antenna LED blinks while the
      // script is busy (red = shell, blue = monitor). The blink is the
      // always-running cursorBlinkTween on workCursor.
      workBadge.clear();
      workBadge.setVisible(false);
      workCursor.clear();
      const awake = node.status === "working";
      workCursor.setVisible(awake);
      if (!awake) return;
      const s = node.scale;
      workCursor.fillStyle(node.tool === "monitor" ? 0x6dc7ff : 0xff4d6d, 1);
      workCursor.fillRect(-s, -7 * s, 2 * s, s);
      return;
    }
    const working = node.status === "working";
    const geometry = workDecorationGeometryFor(node.scale, this.compact);
    const { unit: u, width: w, height: h, y } = geometry;

    workBadge.clear();
    workBadge.setVisible(working);
    workCursor.clear();
    workCursor.setVisible(working);

    if (!working) return;

    // Keep the working monitor on the inward-facing side of a moving body so it
    // remains visible while the process bounces along a screen edge.
    const x = node.x > this.scale.width / 2 ? -geometry.x - w : geometry.x;

    // v0.4: tool-categorized screen tint + accent color so the work badge hints at
    // what the session is actively doing.
    const palette = toolBadgePalette(node.tool);

    // shadow
    workBadge.fillStyle(0x050309, 0.5);
    workBadge.fillRect(x + u, y + u, w, h + 3 * u);

    // monitor frame
    workBadge.fillStyle(0xd7dee7, 1);
    workBadge.fillRect(x, y, w, h);
    // screen
    workBadge.fillStyle(palette.screen, 1);
    workBadge.fillRect(x + u, y + u, w - 2 * u, h - 2 * u);

    // accent glyph in top-left (chevron)
    workBadge.fillStyle(palette.accent, 1);
    workBadge.fillRect(x + 2 * u, y + 2 * u, u, u);
    workBadge.fillRect(x + 3 * u, y + 3 * u, u, u);
    workBadge.fillRect(x + 2 * u, y + 4 * u, u, u);
    // text lines (lighter accent)
    workBadge.fillStyle(palette.text, 1);
    workBadge.fillRect(x + 5 * u, y + 2 * u, 5 * u, u);
    workBadge.fillRect(x + 5 * u, y + 4 * u, 3 * u, u);
    workBadge.fillRect(x + 2 * u, y + 6 * u, 4 * u, u);
    // cursor — drawn on its own graphics so cursorBlinkTween can snap its
    // alpha without touching the rest of the screen.
    workCursor.fillStyle(0xffffff, 0.9);
    workCursor.fillRect(x + 7 * u, y + 6 * u, u, u);

    // stand
    workBadge.fillStyle(0xd7dee7, 1);
    workBadge.fillRect(x + 5 * u, y + h, 2 * u, u);
    // base
    workBadge.fillRect(x + 3 * u, y + h + u, 6 * u, u);
    // base edge
    workBadge.fillStyle(0x2f2445, 1);
    workBadge.fillRect(x + 3 * u, y + h + 2 * u, 6 * u, u);
  }

  ensureProjectTexture(processId, role, context, status, provider, kind = null) {
    const shape = shapeForNode({ provider, kind });
    // Robots only come in the worker size.
    const gridRole = shape === "robot" || role === "worker" ? "worker" : role === "helper" ? "helper" : "parent";
    const sleeping = isSleeping({ status });
    const visualState = status === "unknown" ? "unknown" : sleeping ? "sleep" : "awake";
    // Unknown blobs render full grey — an unreported session must not claim a
    // context level it never sent (blobPixelColor enforces the same rule).
    const contextBucket = status === "unknown"
      ? 16
      : Math.round(Math.min(1, Math.max(0, Number(context) || 0)) * 16);
    const palette = this.processPalettes.get(processId);
    if (!palette) throw new Error(`Missing live-set palette for ${processId}`);
    // Any node may switch between a borrowed and independent color as the
    // drawn hierarchy changes. Do not reuse its old palette's texture.
    const key = textureKeyFor(processId, gridRole, contextBucket, visualState, shape)
      + `-${palette.body.replace("#", "")}`;
    if (this.textures.exists(key)) return key;
    const grid = SPRITE_GRIDS[`blob-${shape}-${gridRole}`];
    this.drawBlobTexture(key, palette, grid, contextBucket / 16, sleeping, status, shape);
    return key;
  }

  drawBlobTexture(key, palette, grid, fillLevel = 1, sleeping = false, status = "available", shape = "round") {
    if (!grid) return;
    const size = 16;
    const tex = this.textures.createCanvas(key, size, size);
    const ctx = tex.getContext();
    ctx.imageSmoothingEnabled = false;
    // Context fill rises from the bottom: pixels above the fill line render in
    // the dark "empty" ink (motion.js EMPTY_BODY), never transparent, so the
    // blob keeps a full silhouette while visibly filling with context.
    const filledFromY = size - Math.round(Math.min(1, Math.max(0, fillLevel)) * size);
    for (let y = 0; y < size; y++) {
      const row = grid[y];
      for (let x = 0; x < size; x++) {
        const ch = row[x];
        if (ch === ".") continue;
        const color = blobPixelColor(ch, palette, status, y >= filledFromY, x, y, sleeping);
        if (!color) continue;
        ctx.fillStyle = color;
        ctx.fillRect(x, y, 1, 1);
      }
    }

    if (sleeping) {
      ctx.fillStyle = "#050309";
      for (const [x, y, w, h] of SLEEP_EYE_LINES[shape] ?? SLEEP_EYE_LINES.round) {
        ctx.fillRect(x, y, w, h);
      }
    }

    tex.refresh();
  }
}

// `?simulate=N` (1–400): the hidden stress fixture's shape count, 0 when off.
function simulatedShapeCount(param) {
  const count = Number.parseInt(param ?? "", 10);
  return Number.isFinite(count) && count > 0 ? Math.min(400, count) : 0;
}

// A synthetic /state document with `total` shapes spread across sessions of
// every family (round Claude, square Codex, triangle Hermes, OpenCode, robots),
// at most ~16 per session — so a simulated 100 can only come from the TOTAL.
function simulatedState(total) {
  const families = ["claude", "codex", "hermes", "claude", "codex", "opencode", "hermes", "claude"];
  const names = ["visualizer", "voice-hub", "Reviewer", "demo_app", "notes-app", "notes", "Builder", "dotfiles"];
  const roots = Math.max(1, Math.min(total, Math.ceil(total / 16)));
  const sessions = Array.from({ length: roots }, (_, i) => ({
    id: `sim-root-${i}`,
    provider: families[i % families.length],
    displayName: roots > names.length ? `${names[i % names.length]} ${i}` : names[i],
    status: i % 3 === 2 ? "available" : "working",
    contextFraction: 0.25 + ((i * 0.17) % 0.7),
    children: [],
    backgroundTasks: [],
  }));
  for (let n = 0; n < total - roots; n += 1) {
    const root = sessions[n % roots];
    if (n % 6 === 5) {
      root.backgroundTasks.push({ id: `sim-task-${n}`, kind: n % 12 === 11 ? "monitor" : "shell",
        label: "uv run", process: "running", cpuPercent: n % 4 === 1 ? 0.5 : 40 });
    } else {
      root.children.push({ id: `sim-agent-${n}`, displayName: `Agent ${n}`,
        status: n % 4 === 0 ? "available" : "working", contextFraction: 0.1 + ((n * 0.13) % 0.85) });
    }
  }
  return { sessions };
}

// The name keep-out boxes stepFloatBodies reads (motion.js resolveNameClearance).
function nameClearanceOf(node) {
  return {
    labelHalfWidth: node.labelHalfWidth ?? 0,
    labelTop: node.labelTop ?? 0,
    labelBottom: node.labelBottom ?? 0,
    inkHalfWidth: node.inkHalfWidth,
    inkTop: node.inkTop,
    inkBottom: node.inkBottom,
    nameKeepOut: node.nameKeepOut,
    namesApart: node.namesApart,
  };
}
