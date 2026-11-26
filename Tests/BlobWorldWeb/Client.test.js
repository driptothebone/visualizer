// Smoke tests for state/Client.js. Run with: node --test src/web/blob-world/tests/*.test.js
//
// Covers: toBlobWorld shape, optional helpers tier detection, dead filtering.

import { test } from "node:test";
import assert from "node:assert/strict";
import { MACHINES_MESSAGE_TYPE, StateClient, awakeOnlyWorld, isSleeping, machineCountIn, toBlobWorld, worldContentKey, worldNodeIds } from "../../visualizer/visualizer/BlobWorldWeb/state/Client.js";
import { buildFloatField, targetSpeedFor } from "../../visualizer/visualizer/BlobWorldWeb/scenes/motion.js";

// 1.4.2 changed presentation strings, not operational identity. Exercise the
// production adapter with the old hash-first and new readable label shapes.
test("readable session labels preserve activity, hierarchy, robots and motion identity", () => {
  const sessions = ["claude", "codex", "hermes", "opencode"].map((provider, i) => ({
    id: `session-${i}`, provider, displayName: `#abcd000${i} Example · investigate`,
    status: "working", operationalState: "agentsWorking", activeTools: ["Read"],
    children: [{ id: `child-${i}`, displayName: "helper", status: "working" },
      { id: `ended-${i}`, status: "dead" }],
    backgroundTasks: [{ id: `shell-${i}`, process: "running", cpuPercent: 12, kind: "shell" }],
  }));
  const before = toBlobWorld({ sessions });
  const after = toBlobWorld({ sessions: sessions.map((s, i) => ({ ...s,
    displayName: i ? `Example · investigate ${i + 1}` : "Example · investigate" })) });
  assert.deepEqual(worldNodeIds(after), worldNodeIds(before));
  const operational = world => world.projects.flatMap(p => [p.parent, ...p.looseWorkers])
    .map(({ id, status, tool, parentId, kind }) => ({ id, status, tool, parentId, kind,
      targetSpeed: targetSpeedFor(id, status) }));
  assert.deepEqual(operational(after), operational(before));
  assert.equal(operational(after).filter(n => n.status === "working").length, 12);
  assert.equal(operational(after).filter(n => n.kind === "robot").length, 4);
});

test("v2 reduced dashboard scene renders safe names, context and stable IDs without legacy prose", () => {
  const dto = {
    schemaVersion: 2, schemaTooNew: false, stale: false,
    generatedAt: "2026-09-29T10:00:00Z", machineName: "This Mac",
    sessions: [{
      id: "dashboard-a1b2c3", provider: "hermes", displayName: "Hermes session",
      status: "working", operationalState: "agentsWorking", contextFraction: 0.42,
      children: [{id: "dashboard-child", provider: "hermes", displayName: "Hermes session",
        status: "working", contextFraction: 0.15, children: []}],
    }],
  };
  const first = toBlobWorld(dto);
  const second = toBlobWorld(dto);
  assert.equal(first.projects.length, 1);
  assert.deepEqual(worldNodeIds(first), worldNodeIds(second));
  assert.equal(first.projects[0].parent.context, 0.42);
  assert.equal(first.projects[0].looseWorkers[0].context, 0.15);
  assert.equal(first.projects[0].parent.label, "Hermes session");
});

const flatState = {
  schemaVersion: 1,
  generatedAt: "2026-04-28T00:00:00Z",
  sessions: [
    {
      id: "lt-1",
      provider: "claude",
      displayName: "blob-world",
      status: "working",
      contextFraction: 0.184,
      children: [
        { id: "child-a", provider: "claude", displayName: "Agent A", status: "working", children: [] },
        { id: "child-b", provider: "claude", displayName: "Agent B", status: "dead", children: [] },
      ],
    },
  ],
};

const helperState = {
  schemaVersion: 1,
  generatedAt: "2026-04-28T00:00:00Z",
  sessions: [
    {
      id: "lt-1",
      provider: "claude",
      displayName: "blob-world",
      status: "working",
      children: [
        {
          id: "sgt-1",
          provider: "claude",
          displayName: "feat/x",
          status: "available",
          children: [
            { id: "worker-1", provider: "claude", displayName: "M1", status: "working", children: [] },
            { id: "worker-2", provider: "claude", displayName: "M2", status: "dead", children: [] },
          ],
        },
        { id: "loose-1", provider: "claude", displayName: "Agent loose", status: "working", children: [] },
      ],
    },
  ],
};

test("one session draws at most 100 combined live agents and robots", () => {
  const children = Array.from({ length: 60 }, (_, i) => ({ id: `agent-${i}`, status: "working" }));
  const backgroundTasks = Array.from({ length: 60 }, (_, i) => ({ id: `task-${i}`, kind: "shell", process: "running" }));
  const [project] = toBlobWorld({ sessions: [{ id: "root", provider: "claude", status: "working", children, backgroundTasks }] }).projects;
  assert.equal(project.liveCount, 100);
  assert.equal(project.looseWorkers.filter((node) => node.kind === "robot").length, 40);
  assert.equal(project.looseWorkers.filter((node) => node.kind !== "robot").length, 60);
});

test("nested live children consume the same budget before background tasks", () => {
  const children = [{ id: "helper", status: "working", children: Array.from({ length: 80 }, (_, i) => ({ id: `nested-${i}`, status: "working" })) }];
  const backgroundTasks = Array.from({ length: 40 }, (_, i) => ({ id: `robot-${i}`, process: "running" }));
  const [project] = toBlobWorld({ sessions: [{ id: "root", provider: "claude", status: "working", children, backgroundTasks }] }).projects;
  assert.equal(project.liveCount, 100);
  assert.equal(project.helpers[0].workers.length, 80);
  assert.equal(project.looseWorkers.length, 19);
});

test("toBlobWorld with flat children: no helpers, all live as looseWorkers", () => {
  const world = toBlobWorld(flatState);
  assert.equal(world.projects.length, 1);
  const p = world.projects[0];
  assert.equal(p.helpers.length, 0);
  assert.equal(p.looseWorkers.length, 1);
  assert.equal(p.looseWorkers[0].id, "child-a");
});

test("toBlobWorld filters dead children", () => {
  const world = toBlobWorld(flatState);
  const ids = world.projects[0].looseWorkers.map((s) => s.id);
  assert.ok(!ids.includes("child-b"));
});

test("toBlobWorld filters dead root sessions", () => {
  const world = toBlobWorld({
    sessions: [
      { id: "dead-root", provider: "claude", displayName: "old", status: "dead", children: [] },
      { id: "live-root", provider: "claude", displayName: "live", status: "working", children: [] },
    ],
  });
  assert.equal(world.projects.length, 1);
  assert.equal(world.projects[0].id, "live-root");
});

test("toBlobWorld with grandchildren: helpers tier kicks in", () => {
  const world = toBlobWorld(helperState);
  const p = world.projects[0];
  assert.equal(p.helpers.length, 1);
  assert.equal(p.parent.role, "parent");
  assert.equal(p.helpers[0].role, "helper");
  assert.equal(p.helpers[0].workers[0].role, "worker");
  assert.equal(p.looseWorkers[0].role, "worker");
  assert.equal(p.helpers[0].id, "sgt-1");
  assert.equal(p.helpers[0].workers.length, 1);
  assert.equal(p.helpers[0].workers[0].id, "worker-1");
  assert.equal(p.looseWorkers.length, 1);
  assert.equal(p.looseWorkers[0].id, "loose-1");
});

test("toBlobWorld carries projectName on every node", () => {
  const world = toBlobWorld(helperState);
  const p = world.projects[0];
  assert.equal(p.parent.projectName, "blob-world");
  assert.equal(p.helpers[0].projectName, "blob-world");
  assert.equal(p.helpers[0].workers[0].projectName, "blob-world");
  assert.equal(p.looseWorkers[0].projectName, "blob-world");
});

test("toBlobWorld qualifies generic child-agent labels with their owner", () => {
  const world = toBlobWorld({
    sessions: [{
      id: "m00000001",
      provider: "hermes",
      displayName: "M00000001",
      status: "working",
      children: [{
        id: "agent-3",
        provider: "hermes",
        displayName: "Agent 3",
        status: "working",
        children: [],
      }],
    }],
  });

  assert.equal(world.projects[0].looseWorkers[0].label, "M00000001 A3");
});

test("toBlobWorld maps healthPhase to body fill (critical = full, fresh = empty, missing = unfilled)", () => {
  const state = {
    schemaVersion: 1,
    generatedAt: "2026-05-04T00:00:00Z",
    sessions: [
      {
        id: "lt-fresh",
        provider: "claude",
        displayName: "fresh-proj",
        status: "working",
        healthPhase: "Fresh",
        children: [],
      },
      {
        id: "lt-warm",
        provider: "claude",
        displayName: "warm-proj",
        status: "working",
        healthPhase: "Warm",
        children: [],
      },
      {
        id: "lt-heavy",
        provider: "claude",
        displayName: "heavy-proj",
        status: "working",
        healthPhase: "heavy",
        children: [],
      },
      {
        id: "lt-critical",
        provider: "claude",
        displayName: "critical-proj",
        status: "working",
        healthPhase: "Critical",
        children: [
          { id: "kid", provider: "claude", displayName: "k", status: "working", children: [] },
        ],
      },
    ],
  };
  const world = toBlobWorld(state);
  assert.equal(world.projects[0].parent.context, 0);     // Fresh → empty
  assert.equal(world.projects[1].parent.context, 0.33);  // Warm → 1/3
  assert.equal(world.projects[2].parent.context, 0.66);  // heavy (lowercased) → 2/3
  assert.equal(world.projects[3].parent.context, 1);     // Critical → full
  // Unknown context is never drawn as full.
  assert.equal(world.projects[3].looseWorkers[0].context, 0);
});

test("toBlobWorld prefers the exported contextFraction over healthPhase bands", () => {
  const state = {
    sessions: [
      {
        id: "smooth",
        provider: "claude",
        displayName: "smooth-proj",
        status: "working",
        healthPhase: "Warm",       // band would say 0.33 …
        contextFraction: 0.52,     // … but the real fraction wins
        children: [],
      },
      {
        id: "null-fraction",
        provider: "claude",
        displayName: "null-proj",
        status: "working",
        healthPhase: "Heavy",
        contextFraction: null,     // JSON null must NOT read as 0 (empty blob)
        children: [],
      },
      {
        id: "clamped",
        provider: "claude",
        displayName: "clamped-proj",
        status: "working",
        contextFraction: 1.7,      // over-full clamps to 1, never overflows
        children: [],
      },
    ],
  };
  const world = toBlobWorld(state);
  assert.equal(world.projects[0].parent.context, 0.52);
  assert.equal(world.projects[1].parent.context, 0.66);
  assert.equal(world.projects[2].parent.context, 1);
});

test("awakeOnlyWorld hides every sleeping blob regardless of context, retaining working children and unknown authority", () => {
  const world = toBlobWorld({
    sessions: [
      { id: "busy-root", provider: "hermes", displayName: "c001", status: "working", children: [] },
      {
        id: "idle-root-busy-kid",
        provider: "claude",
        displayName: "visualizer",
        status: "available",
        contextFraction: 0,
        children: [
          { id: "kid", provider: "claude", displayName: "agent", status: "working", children: [] },
        ],
      },
      // A live parked conversation can hold context and still be asleep.
      { id: "parked", provider: "hermes", displayName: "p01", status: "available", contextFraction: 0.31, children: [] },
      { id: "empty-idler", provider: "hermes", displayName: "s00001", status: "available", contextFraction: 0, children: [] },
      { id: "fresh-idler", provider: "claude", displayName: "desk", status: "available", healthPhase: "Fresh", children: [] },
      // The round-10 no-op bug, pinned: an idle profile exporting NEITHER
      // contextFraction NOR healthPhase (a gateway with no live session — the
      // owner's J001/S01/B01 rows) renders as a FULL body via the display
      // fallback, but the filter reads raw evidence and must still hide it.
      { id: "no-data-idler", provider: "hermes", displayName: "j001", status: "available", children: [] },
      // Unknown STATUS still stays: unreported is not proven idle, and a
      // working session with broken telemetry must not vanish.
      { id: "mystery", provider: "hermes", displayName: "ghost", status: "unknown", children: [] },
    ],
  });
  const awake = awakeOnlyWorld(world);
  assert.deepEqual(awake.projects.map((p) => p.id),
    ["busy-root", "idle-root-busy-kid", "mystery"],
    "all sleeping parents hide, but a project with a working child stays");
  assert.equal(awake.projects[1].parent, null);
  assert.deepEqual(worldNodeIds(awake), ["busy-root", "kid", "mystery"]);
  assert.equal(isSleeping(world.projects.find(p => p.id === "parked").parent), true);
  assert.equal(isSleeping(awake.projects[0].parent), false);
  assert.equal(isSleeping(awake.projects[2].parent), false);
  // The display fill and the filter evidence are DIFFERENT values for the
  // no-data idler — full body when rendered, null evidence when filtered.
  const noData = world.projects.find((p) => p.id === "no-data-idler").parent;
  assert.equal(noData.context, 0, "missing telemetry never renders full context");
  assert.equal(noData.contextEvidence, null, "missing telemetry carries no evidence for the filter");
  // The unfiltered world is untouched — the toggle is a view, not a mutation.
  assert.equal(world.projects.length, 7);
});

test("awake-only filters sleepers at every tier without losing awake descendants", () => {
  const node = (id, status) => ({id, label: id, status, context: 0.8});
  const world = { projects: [{id: "root", name: "Fixture", parent: node("root", "available"),
    helpers: [
      {...node("asleep-helper", "available"), workers: [node("awake-grandchild", "working"), node("asleep-grandchild", "available")]},
      {...node("awake-helper", "working"), workers: [node("asleep-worker", "available"), node("awake-worker", "working")]},
    ], looseWorkers: [node("asleep-loose", "available"), node("awake-loose", "working")] }] };
  const before = JSON.stringify(world);
  const filtered = awakeOnlyWorld(world);
  const layout = buildFloatField(filtered, {width: 800, height: 500});
  assert.deepEqual(new Set(layout.map(n => n.id)), new Set(["awake-helper", "awake-grandchild", "awake-worker", "awake-loose"]));
  assert.ok(layout.every(n => !isSleeping(n)), "nothing drawn asleep survives the filter");
  assert.equal(JSON.stringify(world), before, "filtering never mutates the source world");
  assert.equal(awakeOnlyWorld({projects: [{parent: node("only", "available")}]}).projects.length, 0);
});

test("toBlobWorld tags peer-machine sessions and their children as remote", () => {
  const state = {
    sessions: [
      {
        id: "peer:office-root",
        provider: "hermes",
        displayName: "c001",
        status: "working",
        remote: true,
        machine: "Synthetic office Mac",
        children: [
          { id: "peer:office-kid", provider: "hermes", displayName: "kid", status: "working", children: [] },
        ],
      },
      { id: "local-root", provider: "claude", displayName: "visualizer", status: "working", children: [] },
    ],
  };
  const world = toBlobWorld(state);
  assert.equal(world.projects[0].parent.remote, true);
  assert.equal(world.projects[0].parent.machine, "Synthetic office Mac");
  // Children inherit the root's origin tag the same way they inherit provider.
  assert.equal(world.projects[0].looseWorkers[0].remote, true);
  assert.equal(world.projects[0].looseWorkers[0].machine, "Synthetic office Mac");
  assert.equal(world.projects[1].parent.remote, false);
  assert.equal(world.projects[1].parent.machine, null);
});

// #188: the web dashboard's Blob World gets the app's spliced document, so it
// holds this machine and several others, each under its own label.
test("toBlobWorld keeps every machine's label apart in a multi-machine state", () => {
  const state = {
    machineCount: 3,
    sessions: [
      { id: "local-a", provider: "claude", displayName: "local work", status: "working", remote: false, children: [] },
      { id: "linux-a", provider: "hermes", displayName: "linux one", status: "working", remote: true,
        machine: "linux-fixture", children: [{ id: "linux-a-kid", displayName: "helper", status: "working", children: [] }] },
      { id: "linux-b", provider: "codex", displayName: "linux two", status: "available", remote: true,
        machine: "linux-fixture", children: [] },
      { id: "laptop-a", provider: "claude", displayName: "laptop one", status: "working", remote: true,
        machine: "Fixture laptop", children: [] },
    ],
  };
  const world = toBlobWorld(state);
  const origin = world.projects.map(project => [project.parent.label ?? project.parent.id, project.parent.remote, project.parent.machine]);
  assert.deepEqual(origin.map(([, remote, machine]) => [remote, machine]),
    [[false, null], [true, "linux-fixture"], [true, "linux-fixture"], [true, "Fixture laptop"]]);
  assert.equal(world.projects[1].looseWorkers[0].machine, "linux-fixture", "a helper keeps its machine's label");
  assert.equal(machineCountIn(state), 3, "the app's count is used as sent");
  // A changed machine label is a changed world, so the scene redraws names.
  const relabelled = { ...state, sessions: state.sessions.map(s => s.id === "laptop-a" ? { ...s, machine: "Fixture desk" } : s) };
  assert.notEqual(worldContentKey(toBlobWorld(relabelled)), worldContentKey(world));
});

test("machineCountIn counts this machine plus each other machine", () => {
  assert.equal(machineCountIn({ machineCount: 2, sessions: [] }), 2);
  // Two machines that share a name still count twice when the app says so.
  assert.equal(machineCountIn({ machineCount: 3, sessions: [
    { remote: true, machine: "Other machine" }, { remote: true, machine: "Other machine" }] }), 3);
  // No count from the server (the Python dashboard): distinct remote labels.
  assert.equal(machineCountIn({ sessions: [] }), 1);
  assert.equal(machineCountIn({ sessions: [
    { remote: false }, { remote: true, machine: "linux-fixture" }, { remote: true, machine: "linux-fixture" },
    { remote: true, machine: "Fixture laptop" }, { remote: true }] }), 4);
  for (const bad of [0, -1, 1.5, "2", null, 5000]) {
    assert.equal(machineCountIn({ machineCount: bad, sessions: [] }), 1, `ignores machineCount ${bad}`);
  }
  assert.equal(machineCountIn(null), 1);
  assert.equal(MACHINES_MESSAGE_TYPE, "visualizer.blobWorld.machines");
});

test("toBlobWorld tracks claude, codex, hermes, and opencode without label prefixes", () => {
  // The codex-prefix label was dropped — the sprite shape (square = codex,
  // round = claude) carries provider info visually now. Labels stay clean.
  // opencode is tracked on purpose: it can run on one Mac while
  // the other Mac watches, so dropping it here silently emptied that lane.
  const mixed = {
    sessions: [
      { id: "claude-1", provider: "claude", displayName: "p", status: "working", children: [] },
      { id: "codex-1", provider: "codex", displayName: "blob-world", status: "working", children: [] },
      { id: "hermes-s01", provider: "hermes", displayName: "S01", status: "working", children: [] },
      { id: "opencode-1", provider: "opencode", displayName: "laptop thing", status: "working", children: [] },
      { id: "other-1", provider: "other", displayName: "p", status: "working", children: [] },
    ],
  };
  const world = toBlobWorld(mixed);
  assert.equal(world.projects.length, 4);
  assert.equal(world.projects[0].id, "claude-1");
  assert.equal(world.projects[0].provider, "claude");
  assert.equal(world.projects[1].id, "codex-1");
  assert.equal(world.projects[1].provider, "codex");
  assert.equal(world.projects[2].id, "hermes-s01");
  assert.equal(world.projects[2].provider, "hermes");
  assert.equal(world.projects[3].id, "opencode-1");
  assert.equal(world.projects[3].provider, "opencode");
  assert.equal(world.projects[3].parent.label, "laptop thing");
  assert.equal(world.projects[2].parent.label, "S01");
  assert.equal(world.projects[1].parent.label, "blob-world");
  assert.equal(world.projects[0].parent.label, "p");
  // An unrecognised provider still fails closed rather than borrowing a lane.
  assert.ok(!world.projects.some((project) => project.provider === "other"));
});

test("toBlobWorld: opencode sub-sessions inherit the root's provider", () => {
  // Peer-lane shape: the laptop publishes one opencode root plus its children,
  // and every child node must carry opencode so the canvas keeps the lane whole
  // instead of re-colouring it as some other provider.
  const state = {
    sessions: [
      {
        id: "opencode-root",
        provider: "opencode",
        displayName: "laptop thing",
        status: "working",
        remote: true,
        machine: "Laptop",
        children: [
          {
            id: "opencode-sgt",
            // No provider on this sub-session — common in the wild.
            displayName: "feature/x",
            status: "working",
            children: [
              { id: "opencode-sld-1", displayName: "task-a", status: "working", children: [] },
            ],
          },
          { id: "opencode-loose", displayName: "task-b", status: "working", children: [] },
        ],
      },
    ],
  };
  const world = toBlobWorld(state);
  const proj = world.projects[0];
  assert.equal(proj.provider, "opencode");
  assert.equal(proj.parent.provider, "opencode");
  assert.equal(proj.helpers[0].provider, "opencode");
  assert.equal(proj.helpers[0].workers[0].provider, "opencode");
  assert.equal(proj.looseWorkers[0].provider, "opencode");
});

test("toBlobWorld: codex sub-sessions inherit provider from root", () => {
  // Sub-sessions don't always have a provider field on the source record. The
  // shape is decided by the project root, so each child node carries the root's
  // provider — helpers, workers, and loose workers all alike.
  const state = {
    sessions: [
      {
        id: "codex-root",
        provider: "codex",
        displayName: "blob-world",
        status: "working",
        children: [
          {
            id: "codex-sgt",
            // No provider on this sub-session — common in the wild.
            displayName: "feature/x",
            status: "working",
            children: [
              { id: "codex-sld-1", displayName: "task-a", status: "working", children: [] },
            ],
          },
          { id: "codex-loose", displayName: "task-b", status: "working", children: [] },
        ],
      },
    ],
  };
  const world = toBlobWorld(state);
  const proj = world.projects[0];
  assert.equal(proj.parent.provider, "codex");
  assert.equal(proj.helpers[0].provider, "codex");
  assert.equal(proj.helpers[0].workers[0].provider, "codex");
  // Loose worker (in a project that has helpers) — also codex.
  // Note: this fixture has both a helper subtree AND a loose-worker sibling
  // under the same root, exercising the loose-worker branch with rootProvider.
  // (The other branch — flat tree, no helpers — is exercised by the existing
  // "loose workers" tests; rootProvider applies the same way there.)
});

test("toBlobWorld empty state returns empty projects array", () => {
  const world = toBlobWorld({ sessions: [] });
  assert.deepEqual(world.projects, []);
});

test("toBlobWorld preserves explicit and unrecognized authority states as 'unknown'", () => {
  const state = {
    sessions: [
      {
        id: "lt-1",
        provider: "hermes",
        displayName: "p",
        status: "unknown",
        children: [
          { id: "child-1", provider: "hermes", displayName: "c", status: "paused", children: [] },
        ],
      },
    ],
  };
  const world = toBlobWorld(state);
  assert.equal(world.projects.length, 1);
  assert.equal(world.projects[0].parent.status, "unknown");
  assert.equal(world.projects[0].looseWorkers[0].status, "unknown");
});

test("toBlobWorld preserves known status values without remapping", () => {
  const state = {
    sessions: [
      { id: "a", provider: "claude", displayName: "p", status: "working", children: [] },
      { id: "b", provider: "claude", displayName: "q", status: "available", children: [] },
    ],
  };
  const world = toBlobWorld(state);
  assert.equal(world.projects[0].parent.status, "working");
  assert.equal(world.projects[1].parent.status, "available");
});

test("toBlobWorld: child provider always inherits from the root, ignoring per-session provider", () => {
  // The shape of a blob is decided by the project family — a child's own
  // `provider` field (if any) is discarded so the visual stays consistent
  // within a project. This is a deliberate behavior change from earlier
  // releases that passed the child's provider through verbatim.
  const state = {
    sessions: [
      {
        id: "lt-1",
        provider: "claude",
        displayName: "p",
        status: "working",
        children: [
          { id: "child-1", provider: "future-engine", displayName: "x", status: "working", children: [] },
        ],
      },
    ],
  };
  const world = toBlobWorld(state);
  assert.equal(world.projects[0].looseWorkers[0].provider, "claude");
});

test("toBlobWorld threads parentId: parent=null, helper/looseWorker=root, worker-under-helper=helper", () => {
  const world = toBlobWorld(helperState);
  const p = world.projects[0];
  assert.equal(p.parent.parentId, null);
  assert.equal(p.helpers[0].parentId, "lt-1");
  assert.equal(p.helpers[0].workers[0].parentId, "sgt-1");
  assert.equal(p.looseWorkers[0].parentId, "lt-1");
});

test("toBlobWorld threads parentId in flat-tree fallback: all loose workers parent to parent", () => {
  const world = toBlobWorld(flatState);
  const p = world.projects[0];
  assert.equal(p.parent.parentId, null);
  assert.equal(p.looseWorkers[0].parentId, "lt-1");
});

test("toBlobWorld filters unknown providers at the root level", () => {
  const state = {
    sessions: [
      { id: "future-root", provider: "future-engine", displayName: "x", status: "working", children: [] },
      { id: "claude-root", provider: "claude", displayName: "y", status: "working", children: [] },
    ],
  };
  const world = toBlobWorld(state);
  assert.equal(world.projects.length, 1);
  assert.equal(world.projects[0].id, "claude-root");
});

test("StateClient restart keeps the replacement request exclusively in flight", async () => {
  const originalWindow = globalThis.window;
  const originalFetch = globalThis.fetch;
  const intervals = [];
  let fetchCount = 0;

  globalThis.window = {
    setInterval(callback) {
      intervals.push(callback);
      return intervals.length;
    },
    clearInterval() {},
  };
  globalThis.fetch = (_endpoint, { signal }) => {
    fetchCount += 1;
    return new Promise((_resolve, reject) => {
      signal.addEventListener("abort", () => {
        reject(Object.assign(new Error("aborted"), { name: "AbortError" }));
      }, { once: true });
    });
  };

  try {
    const client = new StateClient({ pollIntervalMs: 10 });
    client.start(() => {});
    client.start(() => {});
    await new Promise((resolve) => setImmediate(resolve));

    assert.equal(fetchCount, 2);
    assert.equal(client.inFlight, true);
    await intervals.at(-1)();
    assert.equal(fetchCount, 2, "the replacement interval must not overlap its active request");
    client.stop();
  } finally {
    globalThis.window = originalWindow;
    globalThis.fetch = originalFetch;
  }
});

test("toBlobWorld turns background tasks into robot workers beside their session", () => {
  const world = toBlobWorld({ sessions: [{
    id: "s1", provider: "claude", displayName: "visualizer", status: "available",
    children: [{ id: "a1", displayName: "Agent 1", status: "working" }],
    backgroundTasks: [
      { id: "t1", kind: "shell", label: "swift build", process: "running", cpuPercent: 180 },
      { id: "t2", kind: "monitor", label: "grep", process: "running", cpuPercent: 0.4 },
      { id: "t3", kind: "shell", label: "sleep", process: "unobserved" },
      { id: "t4", kind: "shell", label: "pytest", process: "exited", cpuPercent: 0 },
    ],
  }] });
  const workers = world.projects[0].looseWorkers;
  const robots = workers.filter((node) => node.kind === "robot");
  assert.deepEqual(robots.map((r) => r.id), ["bg:s1:t1", "bg:s1:t2", "bg:s1:t3"], "exited processes leave at once");
  const [busy, idle, unmetered] = robots;
  assert.equal(busy.status, "working");
  assert.equal(busy.context, 1, "a full core (or more) fills the robot");
  assert.equal(busy.parentId, "s1");
  assert.equal(busy.label, "swift build");
  assert.equal(idle.status, "available", "an idle process dozes");
  assert.equal(idle.tool, "monitor");
  assert.ok(idle.context > 0.1 && idle.context < 0.2, "a quiet robot keeps a visible floor");
  assert.equal(unmetered.status, "working", "no metering reads as running, never idle");
  assert.equal(unmetered.context, 1);
  assert.equal(world.projects.length, 1, "robots never become roots");
  const awake = awakeOnlyWorld(world);
  assert.equal(awake.projects[0].parent, null);
  assert.deepEqual(awake.projects[0].looseWorkers.map(n => n.id), ["a1", "bg:s1:t1", "bg:s1:t3"],
    "sleeping robots hide; working and unmetered processes and working agents stay");
});

test("toBlobWorld retains running robots and tolerates a malformed list", () => {
  const many = Array.from({ length: 20 }, (_, i) => ({ id: `t${i}`, kind: "shell", label: "x", process: "running" }));
  const world = toBlobWorld({ sessions: [
    { id: "s1", provider: "claude", status: "working", backgroundTasks: many },
    { id: "s2", provider: "claude", status: "working", backgroundTasks: "nope" },
  ] });
  assert.equal(world.projects[0].looseWorkers.length, 20);
  assert.equal(world.projects[1].looseWorkers.length, 0);
});

test("toBlobWorld gives generic child names a short ordinal suffix", () => {
  const world = toBlobWorld({ sessions: [{
    id: "s1", provider: "claude", displayName: "viz", status: "working",
    children: [
      { id: "w", displayName: "Workflow agent 3", status: "working" },
      { id: "h", displayName: "Headless agent 2", status: "available" },
      { id: "k", displayName: "SDK agent 1", status: "working" },
      { id: "r", displayName: "Rollout 4", status: "working" },
      { id: "n", displayName: "code-reviewer", status: "working" },
    ],
  }] });
  assert.deepEqual(world.projects[0].looseWorkers.map((n) => n.label),
    ["viz W3", "viz H2", "viz S1", "viz R4", "code-reviewer"]);
});

test("toBlobWorld keeps the first occurrence of a duplicated id", () => {
  const world = toBlobWorld({ sessions: [
    { id: "root", provider: "claude", status: "working", children: [{ id: "dup", displayName: "Agent 1", status: "working" }] },
    { id: "dup", provider: "claude", status: "working" },
  ] });
  assert.equal(world.projects.length, 1, "the second copy of an id must not become its own root");
  assert.deepEqual(worldNodeIds(world), ["root", "dup"]);
});

test("worldNodeIds lists only drawn nodes, robots included, dead excluded", () => {
  const world = toBlobWorld({ sessions: [{
    id: "s", provider: "claude", status: "working",
    children: [{ id: "gone", status: "dead" }, { id: "live", status: "working" }],
    backgroundTasks: [{ id: "t", kind: "shell", label: "make", process: "running" }],
  }] });
  assert.deepEqual(worldNodeIds(world), ["s", "live", "bg:s:t"]);
});

// #127: an unchanged Mac must not make the scene rebuild every blob view on
// every 1.5 s poll. Counted over one simulated minute (40 polls).
test("StateClient hands the scene only worlds that changed, not every poll (#127)", async () => {
  const originalWindow = globalThis.window;
  const originalFetch = globalThis.fetch;
  const intervals = [];
  globalThis.window = {
    setInterval(callback) { intervals.push(callback); return intervals.length; },
    clearInterval() {},
    setTimeout: (...args) => setTimeout(...args),
    clearTimeout: (handle) => clearTimeout(handle),
  };
  let poll = 0;
  let status = "available";
  globalThis.fetch = async () => {
    poll += 1;
    const body = {
      schemaVersion: 1, stale: false,
      // The export's own clock moves on every poll.
      generatedAt: new Date(Date.UTC(2026, 10, 13, 10, 0, poll)).toISOString(),
      sessions: [{ id: "s1", provider: "claude", displayName: "visualizer", status,
        contextFraction: 0.4, children: [{ id: "a1", displayName: "Agent 1", status: "working" }] }],
    };
    return { ok: true, status: 200, json: async () => body };
  };
  const renders = [];
  try {
    const client = new StateClient({ pollIntervalMs: 1500 });
    client.start((state, diff) => renders.push({ state, diff }));
    await new Promise((resolve) => setImmediate(resolve));
    for (let i = 1; i < 40; i += 1) await intervals.at(-1)();
    assert.equal(poll, 40, "the client still polls on its cadence");
    assert.equal(renders.length, 1, "an unchanged world is rendered once, not 40 times a minute");
    assert.equal(client.skippedUnchanged, 39);
    assert.deepEqual(renders[0].diff.added, ["s1", "a1"]);

    status = "working";
    await intervals.at(-1)();
    assert.equal(renders.length, 2, "a real change still reaches the scene on the next poll");
    assert.equal(renders[1].state.sessions[0].status, "working");
    assert.deepEqual(renders[1].diff, { added: [], removed: [] });

    // A restarted client (a reload) renders its first answer again.
    client.start((state, diff) => renders.push({ state, diff }));
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(renders.length, 3);
    client.stop();
  } finally {
    globalThis.window = originalWindow;
    globalThis.fetch = originalFetch;
  }
});

test("worldContentKey ignores only the export clock (#127)", () => {
  const state = { generatedAt: "2026-11-13T10:00:00Z", stale: false,
    sessions: [{ id: "s", provider: "codex", displayName: "x", status: "available", contextFraction: 0.2 }] };
  const later = { ...state, generatedAt: "2026-11-13T10:00:09Z" };
  assert.equal(worldContentKey(toBlobWorld(later)), worldContentKey(toBlobWorld(state)));
  for (const changed of [
    { ...state, stale: true },
    { ...state, sessions: [{ ...state.sessions[0], status: "working" }] },
    { ...state, sessions: [{ ...state.sessions[0], contextFraction: 0.5 }] },
    { ...state, sessions: [{ ...state.sessions[0], displayName: "y" }] },
  ]) {
    assert.notEqual(worldContentKey(toBlobWorld(changed)), worldContentKey(toBlobWorld(state)));
  }
});
