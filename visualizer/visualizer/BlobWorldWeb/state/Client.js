const POLL_INTERVAL_MS = 1500;
// Embedded views receive a signal on each export and peer change. Retain
// a slower fallback there for missed events and expiring remote activity.
const NATIVE_POLL_INTERVAL_MS = 10_000;
// Antigravity (#11) has no sprite family of its own and rides the round shape,
// like OpenCode (motion.js shapeForNode).
const TRACKED_PROVIDERS = new Set(["claude", "codex", "hermes", "opencode", "antigravity"]);
const KNOWN_STATUSES = new Set(["working", "available", "dead", "unknown"]);

// Body fill level: how much of the blob's body renders in its identity color
// versus the dark "empty" ink. Prefers the exported contextFraction (smooth,
// 0..1) and falls back to the coarse healthPhase bands when the fraction is
// absent. Unknown context is unfilled, never fabricated as full.
const HEALTH_PHASE_FILL = {
  fresh: 0,
  warm: 0.33,
  heavy: 0.66,
  critical: 1,
};

function healthPhaseToFill(phase) {
  if (phase == null) return 0;
  const key = String(phase).toLowerCase();
  return HEALTH_PHASE_FILL[key] ?? 0;
}

function bodyFillFor(session) {
  // Guard on the raw field, not Number(...): Number(null) is 0, which would
  // silently invent a measured zero instead of falling back to known bands.
  if (session.contextFraction != null) {
    const fraction = Number(session.contextFraction);
    if (Number.isFinite(fraction)) return Math.min(1, Math.max(0, fraction));
  }
  return healthPhaseToFill(session.healthPhase);
}

// RAW context evidence, distinct from the DISPLAY fill above: null when the
// session reported neither a context fraction nor a health phase. The two must
// stay separate: an unfilled body is not evidence of measured empty context.
function contextEvidenceFor(session) {
  if (session.contextFraction != null) {
    const fraction = Number(session.contextFraction);
    if (Number.isFinite(fraction)) return Math.min(1, Math.max(0, fraction));
  }
  if (session.healthPhase != null) {
    const key = String(session.healthPhase).toLowerCase();
    if (key in HEALTH_PHASE_FILL) return HEALTH_PHASE_FILL[key];
  }
  return null;
}

function normalizedStatus(raw) {
  const normalized = String(raw ?? "unknown").toLowerCase();
  return KNOWN_STATUSES.has(normalized) ? normalized : "unknown";
}

export class StateClient {
  constructor({ endpoint = "/state", pollIntervalMs } = {}) {
    this.endpoint = endpoint;
    this.pollIntervalMs = pollIntervalMs ?? (globalThis.blobWorldNativeClock === true
      ? NATIVE_POLL_INTERVAL_MS : POLL_INTERVAL_MS);
    this.timer = null;
    this.inFlight = false;
    this.running = false;
    this.abortController = null;
    this.generation = 0;
    this.lastIds = new Set();
    this.lastWorldKey = null;
    this.skippedUnchanged = 0;
    this.pollOnce = null;
    this.pollAgain = false;
    this.paused = false;
  }

  /// #194 Energy saver: the app says nothing of visualizer is looked at. No
  /// timer and no fetch until it is again; the scene keeps the last world on
  /// screen. Resuming fetches at once and restarts the interval.
  setPaused(paused) {
    const next = paused === true;
    if (next === this.paused) return;
    this.paused = next;
    if (!this.running) return;
    if (next) {
      this.pollAgain = false;
      this.abortController?.abort();
      if (this.timer) {
        window.clearInterval(this.timer);
        this.timer = null;
      }
      return;
    }
    if (!this.timer && this.pollOnce) this.timer = window.setInterval(this.pollOnce, this.pollIntervalMs);
    this.pollNow();
  }

  /// #135: fetch now, without waiting for the interval (the host says the
  /// state changed). A request already in flight may have been answered
  /// before the change, so one more follows it instead of the call being
  /// dropped.
  pollNow() {
    if (!this.running || !this.pollOnce || this.paused) return;
    if (this.inFlight) {
      this.pollAgain = true;
      return;
    }
    this.pollOnce();
  }

  start(onState, onError) {
    this.stop();
    this.running = true;
    this.lastWorldKey = null;
    const generation = this.generation;

    const poll = async () => {
      if (!this.running || this.inFlight || this.paused) return;
      this.pollAgain = false;
      this.inFlight = true;
      const controller = new AbortController();
      this.abortController = controller;
      // Deadline: a request the server accepts but never answers (a wedged
      // local server) otherwise holds `inFlight` forever — every later tick
      // returns at the guard above and polling silently stops for good.
      // Host captured lexically: test harnesses stub a minimal `window` and
      // tear it down, and the browser rejects unbound clearTimeout calls.
      const timerHost = (typeof window !== "undefined" && window?.setTimeout) ? window : globalThis;
      const deadline = timerHost.setTimeout(() => controller.abort(), 5000);
      try {
        const response = await fetch(this.endpoint, {
          cache: "no-store",
          signal: controller.signal,
        });
        if (!response.ok) {
          throw new Error(`state request failed: ${response.status}`);
        }
        const state = await response.json();
        if (!this.running || this.paused || controller.signal.aborted || generation !== this.generation) return;
        // Diff the ids the scene will actually draw (live nodes, robots
        // included). Diffing raw export rows counted dead children as present,
        // so a child going dead → working again, and every robot, popped in
        // with no spawn animation or dispatch streak.
        const world = toBlobWorld(state);
        // #127: an unchanged world (the same blobs, statuses, fills and
        // labels; only `generatedAt` moved) is not handed to the scene again,
        // so a quiet Mac does not rebuild every blob view every 1.5 s.
        const key = worldContentKey(world);
        if (key === this.lastWorldKey) {
          this.skippedUnchanged += 1;
          return;
        }
        this.lastWorldKey = key;
        const ids = new Set(worldNodeIds(world));
        onState(state, diffIds(this.lastIds, ids));
        this.lastIds = ids;
      } catch (error) {
        if (error?.name === "AbortError") return;
        if (generation !== this.generation) return;
        onError?.(error);
      } finally {
        timerHost.clearTimeout(deadline);
        if (generation === this.generation && this.abortController === controller) {
          this.abortController = null;
          this.inFlight = false;
          if (this.pollAgain && this.running) poll();
        }
      }
    };

    this.pollOnce = poll;
    if (this.paused) return;
    poll();
    this.timer = window.setInterval(poll, this.pollIntervalMs);
  }

  stop() {
    this.generation += 1;
    this.running = false;
    this.pollOnce = null;
    this.pollAgain = false;
    this.abortController?.abort();
    this.abortController = null;
    if (this.timer) {
      window.clearInterval(this.timer);
      this.timer = null;
    }
    this.inFlight = false;
  }
}

/// #188: the message the scene sends the web dashboard's overlay (its
/// same-origin parent frame) with the number of machines it shows.
export const MACHINES_MESSAGE_TYPE = "visualizer.blobWorld.machines";

/// #188: how many machines a Blob World state shows: this one plus every
/// other machine whose rows the app spliced in. The app's document says so
/// (`machineCount`: one per fresh machine group, so two machines with the
/// same name still count twice); a server without it (the Python dashboard)
/// is counted from the distinct names on its remote rows.
export function machineCountIn(state) {
  const reported = state?.machineCount;
  if (Number.isInteger(reported) && reported >= 1 && reported <= 1000) return reported;
  const others = new Set();
  for (const session of Array.isArray(state?.sessions) ? state.sessions : []) {
    if (session?.remote !== true) continue;
    others.add(typeof session.machine === "string" && session.machine ? session.machine : "Other machine");
  }
  return 1 + others.size;
}

export function toBlobWorld(state) {
  const roots = (state?.sessions ?? []).filter((session) =>
    TRACKED_PROVIDERS.has(session.provider) && session.status !== "dead",
  );
  const projects = dedupeProjectIds(roots.map((root) => buildProject(root)));

  return {
    stale: Boolean(state?.stale),
    generatedAt: state?.generatedAt ?? null,
    projects,
  };
}

function buildProject(rawRoot) {
  // Apply the same 100-body budget to local and peer rows, including nested
  // children. This is a display backstop for older exporters.
  let remaining = 100;
  const keepChildren = (children = []) => (Array.isArray(children) ? children : []).flatMap((child) => {
    if (!child || child.status === "dead" || remaining === 0) return [];
    remaining -= 1;
    return [{ ...child, children: keepChildren(child.children) }];
  });
  const children = keepChildren(rawRoot.children);
  const backgroundTasks = (Array.isArray(rawRoot.backgroundTasks) ? rawRoot.backgroundTasks : [])
    .filter((task) => task && task.id != null && task.process !== "exited")
    .slice(0, remaining);
  const root = { ...rawRoot, children, backgroundTasks };
  const liveCount = 100 - remaining + backgroundTasks.length;
  const name = root.displayName ?? root.cwd ?? "project";
  const rootProvider = root.provider ?? null;
  // Sessions merged in from the peer Mac arrive tagged remote:true + machine —
  // children inherit the root's tag the same way they inherit its provider.
  const rootOrigin = { remote: Boolean(root.remote), machine: root.machine ?? null };
  const liveDirectChildren = (root.children ?? []).filter((c) => c.status !== "dead");

  const hasHelpers = liveDirectChildren.some((c) =>
    (c.children ?? []).some((gc) => gc.status !== "dead"),
  );

  if (hasHelpers) {
    const helpers = [];
    const looseWorkers = [];

    liveDirectChildren.forEach((child) => {
      const liveGrandchildren = flattenSessions(child.children ?? []).filter(
        (gc) => gc.status !== "dead",
      );
      if (liveGrandchildren.length > 0) {
        helpers.push({
          ...toNode(child, "helper", name, root.id, rootProvider, rootOrigin),
          workers: liveGrandchildren.map((gc) => toNode(gc, "worker", name, child.id, rootProvider, rootOrigin)),
        });
      } else {
        looseWorkers.push(toNode(child, "worker", name, root.id, rootProvider, rootOrigin));
      }
    });

    return {
      id: root.id,
      name,
      provider: rootProvider,
      liveCount,
      status: root.status,
      parent: toNode(root, "parent", name, null, rootProvider, rootOrigin),
      helpers,
      looseWorkers: [...looseWorkers, ...robotNodes(root, name, rootProvider, rootOrigin)],
    };
  }

  const allDescendants = flattenSessions(liveDirectChildren).filter(
    (c) => c.status !== "dead",
  );

  return {
    id: root.id,
    name,
    provider: rootProvider,
    liveCount,
    status: root.status,
    parent: toNode(root, "parent", name, null, rootProvider, rootOrigin),
    helpers: [],
    looseWorkers: [
      ...allDescendants.map((c) => toNode(c, "worker", name, root.id, rootProvider, rootOrigin)),
      ...robotNodes(root, name, rootProvider, rootOrigin),
    ],
  };
}

// Side-script robots (s125): an agent's background shells and monitors are
// exported per session as `backgroundTasks` — NOT as children, because they
// are processes, not agents. Each becomes a robot-shaped worker beside its
// session. Its body fills with the process tree's CPU load (the app meters the
// shell's whole subtree), and a robot whose process is idle (<2% CPU) dozes
// like any resting blob. A task the meter never located still renders awake
// and full: the transcript says it is running, and missing telemetry must not
// read as idle. `exited` rows (process gone, completion notification pending)
// are dropped so a finished script leaves as soon as its process does.
// Combined session budget is 100 live bodies, including agents and robots.
// buildProject spends agent slots first; this robot-only ceiling is a backstop.
const MAX_ROBOTS_PER_SESSION = 100;
const ROBOT_IDLE_CPU_PERCENT = 2;

function robotNodes(root, projectName, rootProvider, rootOrigin) {
  const tasks = Array.isArray(root.backgroundTasks) ? root.backgroundTasks : [];
  return tasks
    .filter((task) => task && task.id != null && task.process !== "exited")
    .slice(0, MAX_ROBOTS_PER_SESSION)
    .map((task) => {
      const cpu = Number(task.cpuPercent);
      const measured = task.cpuPercent != null && Number.isFinite(cpu);
      return {
        id: `bg:${root.id}:${task.id}`,
        label: String(task.label || task.kind || "script"),
        status: measured && cpu < ROBOT_IDLE_CPU_PERCENT ? "available" : "working",
        tool: task.kind === "monitor" ? "monitor" : "shell",
        // One full core fills the body; a floor keeps a quiet robot visible.
        context: measured ? 0.12 + 0.88 * Math.min(1, Math.max(0, cpu) / 100) : 1,
        // A running process is really THERE: never hidden by hide-sleepers.
        contextEvidence: 1,
        role: "worker",
        kind: "robot",
        cpuPercent: measured ? cpu : null,
        projectName,
        remote: Boolean(rootOrigin?.remote),
        machine: rootOrigin?.machine ?? null,
        parentId: root.id ?? null,
        provider: rootProvider ?? null,
      };
    });
}

// One blob per id, first occurrence wins. An id seen twice (e.g. an agent
// exported both as a child and as its own root) would otherwise flip between
// two roles every poll and rebuild its view each time.
function dedupeProjectIds(projects) {
  const seen = new Set();
  const keep = (node) => {
    if (!node || node.id == null || seen.has(node.id)) return false;
    seen.add(node.id);
    return true;
  };
  // One project at a time, in tree order, so "first" means first as drawn.
  const result = [];
  for (const project of projects) {
    if (!keep(project.parent)) continue;
    const helpers = [];
    for (const helper of project.helpers ?? []) {
      if (!keep(helper)) continue;
      helpers.push({ ...helper, workers: (helper.workers ?? []).filter(keep) });
    }
    result.push({ ...project, helpers, looseWorkers: (project.looseWorkers ?? []).filter(keep) });
  }
  return result;
}

// One predicate owns both the sleeping visual and Hide sleepers. Context
// fill is telemetry, not wakefulness; unknown authority is never proven asleep.
export function isSleeping(member) {
  return member?.status === "available";
}

export function awakeOnlyWorld(world) {
  const keep = member => member && !isSleeping(member);
  const projects = (world?.projects ?? []).flatMap(project => {
    const parent = keep(project.parent) ? project.parent : null;
    const helpers = [];
    const looseWorkers = (project.looseWorkers ?? []).filter(keep);
    for (const helper of project.helpers ?? []) {
      const workers = (helper.workers ?? []).filter(keep);
      if (keep(helper)) helpers.push({ ...helper, workers });
      else looseWorkers.push(...workers);
    }
    // An asleep root/helper can disappear without taking working children
    // with it. The float-field layout supports a project with no parent.
    return parent || helpers.length || looseWorkers.length
      ? [{ ...project, parent, helpers, looseWorkers }] : [];
  });
  return { ...world, projects };
}

function emptyWorld(state) {
  return {
    stale: Boolean(state?.stale),
    generatedAt: state?.generatedAt ?? null,
    projects: [],
  };
}

export function fallbackWorld() {
  return emptyWorld(null);
}

function toNode(session, role, projectName, parentId, rootProvider, rootOrigin) {
  const t3Title = role === "parent" && session.displayNameSource === "t3" ? session.displayName : null;
  return {
    id: session.id,
    label: (session.contextCapacitySource === "estimated" ? "Est. " : "") + (t3Title ?? labelFor(session, role, projectName)),
    tooltip: t3Title ?? session["hermesConversation"]?.title ?? null,
    contextCapacitySource: ["observed", "estimated", "unavailable"].includes(session.contextCapacitySource) ? session.contextCapacitySource : null,
    status: normalizedStatus(session.status),
    // Tool hint priority: explicit activeTool, then first activeTools[], then most-used tool from toolCounts.
    tool: session.activeTool
      ?? session.activeTools?.[0]
      ?? topToolFromCounts(session.toolCounts)
      ?? null,
    // Body fill: real context fraction when exported, healthPhase bands
    // otherwise. Empty pixels render in dark ink (see motion.js blobPixelColor),
    // never as transparent holes, so telemetry cannot look like corruption.
    context: bodyFillFor(session),
    // Raw evidence (null = session reported no context at all) — consumed by
    // the hide-sleepers filter, which must not read the display fill above.
    contextEvidence: contextEvidenceFor(session),
    role,
    projectName,
    // Peer-machine tagging (display-only): remote blobs render with a grey
    // name so the two Macs' sessions are tellable apart at a glance.
    remote: Boolean(rootOrigin?.remote || session.remote),
    machine: rootOrigin?.machine ?? session.machine ?? null,
    // parentId routes dispatch (added) and collect (removed) animations to the
    // right anchor blob. parent=null, helper/looseWorker=root, worker-under-helper=helper.
    parentId: parentId ?? null,
    // Provider is inherited from the project root, not read off the per-session
    // record — sub-sessions don't always carry a provider field, but they always
    // belong to a single root's provider family. Used by BlobScene to pick the
    // sprite shape (round = claude, square = codex, triangle = hermes). OpenCode
    // has no family of its own yet and rides the round shape like Claude — see
    // motion.js shapeForNode.
    provider: rootProvider ?? session.provider ?? null,
  };
}

function topToolFromCounts(counts) {
  if (!counts || typeof counts !== "object") return null;
  let topName = null;
  let topVal = -1;
  for (const [name, val] of Object.entries(counts)) {
    if (typeof val === "number" && val > topVal) {
      topName = name;
      topVal = val;
    }
  }
  return topName;
}

// Generic child names → "<project> <letter><N>". Worker labels are truncated
// hard (10-12 glyphs), so "Workflow agent 3" rendered "Workflow ..." for every
// workflow agent alike; a short suffix keeps them tellable apart, and
// BlobScene.shortLabel preserves that suffix when it truncates.
const GENERIC_CHILD_LABELS = [
  [/^Agent\s+(\d+)$/i, "A"],
  [/^Workflow agent\s+(\d+)$/i, "W"],
  [/^Headless agent\s+(\d+)$/i, "H"],
  [/^SDK agent\s+(\d+)$/i, "S"],
  [/^Rollout\s+(\d+)$/i, "R"],
];

function labelFor(session, role, projectName) {
  // Provider info is conveyed visually by sprite shape (round = claude, square =
  // codex), so the codex label prefix was dropped — the canvas reads cleaner.
  const displayName = session.displayName ?? role;
  if (role !== "parent") {
    for (const [pattern, letter] of GENERIC_CHILD_LABELS) {
      const match = pattern.exec(displayName);
      if (match) return projectName ? `${projectName} ${letter}${match[1]}` : `${letter}${match[1]}`;
    }
  }
  return displayName;
}

function flattenSessions(sessions = []) {
  return sessions.flatMap((session) => [session, ...flattenSessions(session.children ?? [])]);
}

export { flattenSessions };

export function worldNodeIds(world) {
  return (world?.projects ?? []).flatMap((project) => [
    project.parent?.id,
    ...(project.helpers ?? []).flatMap((helper) => [helper.id, ...(helper.workers ?? []).map((node) => node.id)]),
    ...(project.looseWorkers ?? []).map((node) => node.id),
  ]).filter((id) => id != null);
}

// Everything the scene draws from a world, without the export's own clock:
// two polls of an unchanged Mac differ only in `generatedAt`.
export function worldContentKey(world) {
  const { generatedAt: _generatedAt, ...content } = world ?? {};
  return JSON.stringify(content);
}

function diffIds(previous, next) {
  return {
    added: [...next].filter((id) => !previous.has(id)),
    removed: [...previous].filter((id) => !next.has(id)),
  };
}
