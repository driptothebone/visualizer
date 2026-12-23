import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";
import {drilldownFixture} from './test_web_fixture.mjs';

const html = fs.readFileSync(new URL("./index.html", import.meta.url), "utf8");
assert.ok(!html.includes("session.goalObjective"), "goal tooltip must not render raw task prose");
const match = html.match(/\/\* formatting-contract:start \*\/([\s\S]*?)\/\* formatting-contract:end \*\//);
assert.ok(match, "dashboard formatting contract must remain directly executable in tests");
const helpers = vm.runInNewContext(`${match[1]}; ({ numeric, integer, clamp, formatTokens, formatCost, formatDuration, formatInteger, sumKnown, providerCostLabel, routeLabel })`);

for (const absent of [undefined, null, "", "not-a-number", Number.NaN]) {
  assert.equal(helpers.numeric(absent), null);
  assert.equal(helpers.integer(absent), null);
  assert.equal(helpers.clamp(absent), null);
  assert.equal(helpers.formatTokens(absent), "—");
  assert.equal(helpers.formatCost(absent), "—");
  assert.equal(helpers.formatDuration(absent), "—");
  assert.equal(helpers.formatInteger(absent), "—");
}
assert.equal(helpers.formatTokens(0), "0", "an authoritative zero remains distinguishable from unknown");
assert.equal(helpers.integer(0), 0);
assert.equal(helpers.clamp(0), 0);
assert.equal(helpers.formatCost(0), "$0.00");
assert.equal(helpers.formatInteger(0), "0");
assert.equal(helpers.sumKnown([null, undefined]), null, "an all-unknown aggregate remains unavailable");
assert.equal(helpers.sumKnown([null, 4, 6]), 10, "known values aggregate without treating unknown as zero");

/* Money labels. OpenCode's `cost` is the PROVIDER'S own report whose billing
   semantics are unknown, so its label must say "reported": "est. cost" would
   claim a Visualizer calculation this lane never made, and a bare amount would
   read as spend the ledger cannot prove. */
assert.equal(helpers.providerCostLabel("opencode"), "reported cost");
assert.equal(helpers.providerCostLabel("OpenCode"), "reported cost", "the lane key is matched case-insensitively");
assert.equal(helpers.providerCostLabel("opencode", true), "reported");
assert.equal(helpers.providerCostLabel("claude"), "cost");
assert.equal(helpers.providerCostLabel("claude", true), "cost");
assert.equal(helpers.providerCostLabel("codex"), "est. cost");
assert.equal(helpers.providerCostLabel("codex", true), "est. cost");
assert.equal(helpers.providerCostLabel(null), "est. cost", "an unknown lane never claims a proven amount");
/* Hermes primary vs fallback (s129): a fallback names itself, the served route
   and model; the primary shows its plain route; a drifted block degrades. */
assert.equal(helpers.routeLabel({ route: "DeepSeek API", routing: { onFallback: true, servedRoute: "DeepSeek API", servedModel: "deepseek-flash" } }),
  "Fallback · DeepSeek API · deepseek-flash");
assert.equal(helpers.routeLabel({ route: "ChatGPT Codex (subscription)", routing: { onFallback: false } }), "ChatGPT Codex (subscription)");
assert.equal(helpers.routeLabel({ route: "Kimi", routing: "yes" }), "Kimi", "a malformed routing block falls back to the route");
assert.equal(helpers.routeLabel({ routing: { onFallback: "true" } }), "", "only a real boolean claims a fallback");
assert.equal(helpers.routeLabel({}), "");
assert.equal(helpers.routeLabel(null), "");
console.log("dashboard formatting tests passed");

/* ---------------------------------------------------------------------------
   Provider lanes — `opencode` is a first-class fourth provider, and the roster
   stays evidence-driven (F-098). Everything below runs the page's REAL source
   in a VM: the provider contract block directly, and the render functions over
   a stub DOM. No copied rules, so the tests cannot drift from the page.
   --------------------------------------------------------------------------- */

const providerMatch = html.match(/\/\* provider-contract:start \*\/([\s\S]*?)\/\* provider-contract:end \*\//);
assert.ok(providerMatch, "dashboard provider contract must remain directly executable in tests");
// Compiled in THIS realm (not a fresh VM context) so the arrays and objects the
// page's rules return compare structurally with the expected literals below.
const provider = vm.runInThisContext(`(() => {
${match[1]}
${providerMatch[1]}
return { providerRoster, providerEvidence, providerLanes, providerLabel, providerMark, providerAccent, providerRank, sessionMatchesFilters,
  compareSessionRows, sessionOrderTier };
})()`);

const filters = (overrides = {}) => ({ query: "", provider: "all", status: "all", ...overrides });
assert.equal(provider.sessionMatchesFilters({displayName: "Safe", cwd: "/Users/private/canary", provider: "claude"}, filters({query: "canary"})), false,
  "search must not consult private cwd even for legacy peer snapshots");
assert.equal(provider.sessionMatchesFilters({displayName: "Safe", model: "model-name", provider: "claude"}, filters({query: "model-name"})), true);
const machine = state => ({ name: "Office Mac", origin: "local", status: "live", state });
const session = (id, sessionProvider, overrides = {}) => ({
  id,
  provider: sessionProvider,
  displayName: id,
  status: "working",
  children: [],
  activeTools: [],
  ...overrides,
});
const opencodeSession = session("oc-1", "opencode", {displayName: "opencode: refactor", status: "working"});

// --- Identity: display name, mark letter, accent class ----------------------
assert.equal(provider.providerLabel("opencode"), "OpenCode", "the fourth provider carries its own capitalisation");
assert.equal(provider.providerMark("opencode"), "O");
assert.equal(provider.providerAccent("opencode"), "opencode");
assert.equal(provider.providerLabel("claude"), "Claude");
assert.equal(provider.providerMark("claude"), "C");
assert.equal(provider.providerLabel("codex"), "Codex");
assert.equal(provider.providerLabel("hermes"), "Hermes");
assert.ok(provider.providerRank("opencode") > provider.providerRank("hermes"), "display order ends with opencode");
// An unmapped provider key still renders (title-cased label, neutral mark).
assert.equal(provider.providerLabel("gemini"), "Gemini");
assert.equal(provider.providerMark("gemini"), "?");
assert.equal(provider.providerAccent("gemini"), "");

// --- Row-only payload: an opencode session row makes the provider live ------
const rowOnly = machine({
  sessions: [opencodeSession, session("cl-1", "claude")],
});
assert.deepEqual(provider.providerRoster(rowOnly), ["claude", "opencode"]);
const rowLanes = provider.providerLanes(rowOnly, filters());
assert.deepEqual(rowLanes.map(lane => lane.provider), ["claude", "opencode"]);
const rowLane = rowLanes.find(lane => lane.provider === "opencode");
assert.equal(rowLane.label, "OpenCode");
assert.equal(rowLane.quiet, false, "a row-backed lane is never the quiet lane");
assert.equal(rowLane.rows.length, 1);
assert.equal(rowLane.rows[0].id, "oc-1");
assert.equal(rowLane.active, 1, "counts fall back to rows when the export is silent");
assert.equal(rowLane.total, 1);
assert.deepEqual(rowLane.quotaWindows, [], "opencode publishes no rate-limit windows");
// Provider dropdown filter: opencode alone keeps its row…
assert.deepEqual(provider.providerLanes(rowOnly, filters({provider: "opencode"})).map(lane => lane.provider), ["opencode"]);
assert.equal(provider.providerLanes(rowOnly, filters({provider: "opencode"}))[0].rows.length, 1);
// …another provider drops it.
assert.deepEqual(provider.providerLanes(rowOnly, filters({provider: "claude"})).map(lane => lane.provider), ["claude"]);
// Status segments: the working segment keeps an opencode row, `available` has none.
assert.deepEqual(provider.providerLanes(rowOnly, filters({status: "working"})).map(lane => lane.provider), ["claude", "opencode"]);
assert.deepEqual(provider.providerLanes(rowOnly, filters({status: "available"})), []);
// Text search reads the provider key like every other row field.
assert.deepEqual(provider.providerLanes(rowOnly, filters({query: "opencode"})).map(lane => lane.provider), ["opencode"]);
assert.deepEqual(provider.providerLanes(rowOnly, filters({query: "codex"})), []);

// --- s127 (owner): row ORDER follows the app, in every lane -----------------
// P01 — a working Hermes profile — sat at the BOTTOM of its lane because the
// page kept the export's order. Active work first, then rows still in use
// (alive, not ended, holding context), each most recently active on top; the
// idle roster alphabetical after them; dead rows last.
const at = iso => ({lastActiveAt: iso, startedAt: "2026-09-20T08:00:00Z"});
const hermesRow = (name, overrides = {}) => session(`hermes-${name.toLowerCase()}`, "hermes", {
  displayName: name, status: "available", operationalState: "free", timestamps: at("2026-09-24T09:00:00Z"), ...overrides,
});
const hermesLane = machine({sessions: [
  hermesRow("A01"),
  hermesRow("F00001", {contextUsed: 45_000, timestamps: at("2026-09-24T10:48:00Z")}),
  hermesRow("C001", {contextUsed: 9_000, timestamps: {...at("2026-09-24T12:00:00Z"), endedAt: "2026-09-24T12:00:00Z"}}),
  hermesRow("S01", {contextUsed: 47_000, timestamps: at("2026-09-24T11:30:00Z")}),
  hermesRow("B01", {status: "dead", operationalState: "dead", contextUsed: 10_000, timestamps: at("2026-09-24T13:00:00Z")}),
  hermesRow("P01", {status: "working", operationalState: "working", timestamps: at("2026-09-24T08:00:00Z")}),
  hermesRow("J001", {operationalState: "agentsWorking", timestamps: at("2026-09-24T07:00:00Z")}),
  hermesRow("M001", {timestamps: {...at("2026-09-24T06:00:00Z"), currentTaskStartedAt: "2026-09-24T05:00:00Z"}}),
]});
const hermesOrder = provider.providerLanes(hermesLane, filters())[0].rows.map(row => row.displayName);
assert.deepEqual(hermesOrder, ["P01", "A01", "C001", "F00001", "J001", "M001", "S01", "B01"],
  "owner 1.5: Working then Available, stable A→Z in each state, legacy dead rows last");
// s128 (owner): "Hide idle" — like Blob World's "Hide sleepers" — keeps active
// work and rows in use, hides the idle roster and dead rows, and says so.
const hiddenLane = provider.providerLanes(hermesLane, filters({hideIdle: true}))[0];
assert.deepEqual(hiddenLane.rows.map(row => row.displayName), ["P01", "F00001", "J001", "S01"],
  "hide idle keeps active and in-use rows in their order");
assert.equal(hiddenLane.hiddenIdle, 4, "A01, C001 (ended), M001 (obsolete timer only) and B01 (dead) are counted as hidden");
assert.equal(provider.providerLanes(hermesLane, filters())[0].hiddenIdle, 0, "the switch off hides nothing");
const allIdle = machine({sessions: [hermesRow("A01"), hermesRow("B01")]});
const allIdleLanes = provider.providerLanes(allIdle, filters({hideIdle: true}));
assert.equal(allIdleLanes.length, 1, "a lane whose every row is idle still renders");
assert.equal(allIdleLanes[0].rows.length, 0);
assert.equal(allIdleLanes[0].hiddenIdle, 2, "and says how many it hides");
assert.equal(provider.sessionOrderTier(hermesRow("X", {operationalState: "agentsWorking"})), 0, "agents working is active work");
assert.equal(provider.sessionOrderTier(hermesRow("X", {contextUsed: 0})), 2, "no context is the idle roster");
// The same rule in the Claude and Codex lanes; the export's own order never wins.
const mixed = machine({sessions: [
  session("cl-old", "claude", {displayName: "alpha", status: "available", operationalState: "free", contextUsed: 900_000, timestamps: at("2026-09-24T08:00:00Z")}),
  session("cl-new", "claude", {displayName: "zulu", status: "available", operationalState: "free", contextUsed: 10_000, timestamps: at("2026-09-24T12:00:00Z")}),
  session("cl-run", "claude", {displayName: "mike", status: "working", operationalState: "working", contextUsed: 5_000, timestamps: at("2026-09-24T07:00:00Z")}),
  session("cx-1", "codex", {displayName: "b", status: "available", operationalState: "free", timestamps: {}}),
  session("cx-2", "codex", {displayName: "a", status: "available", operationalState: "free", timestamps: {}}),
]});
const mixedLanes = provider.providerLanes(mixed, filters());
assert.deepEqual(mixedLanes.find(lane => lane.provider === "claude").rows.map(row => row.id), ["cl-run", "cl-old", "cl-new"]);
assert.deepEqual(mixedLanes.find(lane => lane.provider === "codex").rows.map(row => row.id), ["cx-2", "cx-1"],
  "rows without timestamps or context fall back to the name");
assert.deepEqual(mixed.state.sessions.map(row => row.id), ["cl-old", "cl-new", "cl-run", "cx-1", "cx-2"],
  "sorting never reorders the payload itself");

// --- Count-only payload: providerCounts alone still earns a quiet lane ------
const countOnly = machine({
  sessions: [],
  providerCounts: {opencode: {active: 0, total: 3}},
  rateLimits: {},
});
assert.deepEqual(provider.providerRoster(countOnly), ["opencode"]);
assert.equal(provider.providerEvidence(countOnly)[0].total, 3, "exported counts are trusted when no rows exist");
const countLanes = provider.providerLanes(countOnly, filters());
assert.equal(countLanes.length, 1);
assert.equal(countLanes[0].label, "OpenCode");
assert.equal(countLanes[0].quiet, true, "a provider with no live sessions keeps a quiet lane");
assert.deepEqual(countLanes[0].rows, []);
assert.deepEqual(countLanes[0].sessions, []);
assert.match(countLanes[0].emptyNote, /no live session rows and no quota windows/);
assert.doesNotMatch(countLanes[0].emptyNote, /quota still tracked/, "no quota is claimed for a provider that has none");
// Selecting the quiet provider keeps its lane…
assert.equal(provider.providerLanes(countOnly, filters({provider: "opencode"}))[0].quiet, true);
// …another provider, a status segment, or an unrelated search suppresses it.
assert.deepEqual(provider.providerLanes(countOnly, filters({provider: "codex"})), []);
assert.deepEqual(provider.providerLanes(countOnly, filters({status: "working"})), []);
assert.deepEqual(provider.providerLanes(countOnly, filters({query: "visualizer"})), []);
assert.equal(provider.providerLanes(countOnly, filters({query: "open"})).length, 1);

// --- s113 rule intact: every lane comes from evidence, never from the list --
const quotaOnly = machine({
  sessions: [session("h-1", "hermes", {status: "available"})],
  providerCounts: {codex: {active: 0, total: 0}},
  rateLimits: {claude: {fiveHour: {usagePercent: 12, resetsAt: "2026-09-18T12:00:00Z"}}},
});
assert.deepEqual(provider.providerRoster(quotaOnly), ["claude", "codex", "hermes"]);
const quotaLanes = provider.providerLanes(quotaOnly, filters());
assert.deepEqual(quotaLanes.map(lane => lane.provider), ["claude", "codex", "hermes"]);
assert.equal(quotaLanes[0].quiet, true, "a quota-only provider keeps its quiet lane");
assert.deepEqual(quotaLanes[0].quotaWindows, ["fiveHour"]);
assert.match(quotaLanes[0].emptyNote, /quota still tracked under Provider limits/);
assert.equal(quotaLanes[1].quiet, true);
assert.match(quotaLanes[1].emptyNote, /no live session rows and no quota windows/);
assert.ok(!quotaLanes.some(lane => lane.provider === "opencode"), "no opencode lane without opencode evidence");
// A provider the Rate limits panel cannot draw never gets the quota promise,
// even if a future exporter publishes a window for it (opencode has none today).
const strayWindows = machine({
  sessions: [],
  rateLimits: {opencode: {fiveHour: {usagePercent: 5, resetsAt: "2026-09-18T12:00:00Z"}}},
});
const strayLane = provider.providerLanes(strayWindows, filters())[0];
assert.equal(strayLane.provider, "opencode", "a published window is evidence and earns the provider a lane");
assert.deepEqual(strayLane.quotaWindows, ["fiveHour"]);
assert.match(strayLane.emptyNote, /no live session rows and no quota windows/);
assert.doesNotMatch(strayLane.emptyNote, /quota still tracked/);
// A provider missing from the display-order list still sorts in by name.
const unmapped = machine({sessions: [session("x-1", "gemini"), session("oc-1", "opencode")]});
assert.deepEqual(provider.providerRoster(unmapped), ["opencode", "gemini"]);

// --- Rendered output: the page's own render functions over a stub DOM -------
// The page is a single self-contained script, so it is executed with a minimal
// document stub; the assertions below are made on the HTML it actually builds.
function loadDashboard(options = {}) {
  const script = html.match(/<script>([\s\S]*?)<\/script>/)[1];
  const state = {status: "all"};
  const elements = new Map();
  const element = id => ({
    id,
    value: "",
    innerHTML: "",
    textContent: "",
    checked: false,
    dataset: {},
    classList: {add() {}, remove() {}, toggle() {}, contains: () => false},
    addEventListener() {},
    querySelector: () => ({dataset: {status: state.status}}),
    querySelectorAll: () => [],
  });
  const document = {
    getElementById(id) {
      if (!elements.has(id)) elements.set(id, element(id));
      return elements.get(id);
    },
  };
  const context = vm.createContext({
    document,
    console,
    setInterval: () => 0,
    clearInterval: () => {},
    fetch: options.fetch ?? (() => Promise.reject(new Error("dashboard tests never fetch"))),
    AbortSignal,
  });
  const api = vm.runInContext(
    `${script}\n;({
      setPayload: value => { payload = value; render(); },
      renderMachines,
      renderWeeklyCombined,
      renderUsage,
      fetchUsage,
      setUsage: value => { usagePayload = value; usageNotice = ""; usageKey = null; renderUsage(); },
      setUsageView: (grain, scope) => {
        if (USAGE_GRAINS.includes(grain)) usageGrain = grain;
        if (USAGE_BILLING_SCOPES[scope]) usageBillingScope = scope;
        usageKey = null;
        renderUsage();
      },
      setUsageNotice: value => { usageNotice = String(value || ""); renderUsage(); },
      stepUsagePeriod,
      usageKey: () => usageKey,
      usageGrain: () => usageGrain,
      usageScope: () => usageBillingScope,
    })`,
    context,
  );
  return {
    ...api,
    state,
    html: id => document.getElementById(id).innerHTML,
    select: (id, value) => { document.getElementById(id).value = value; },
    setStatus: value => { state.status = value; },
  };
}

const renderMachine = machineState => ({generatedAt: "2026-09-18T09:00:00Z", ...machineState});

// Row-only: the opencode lane, its provider-block header and the dropdown.
const rowDash = loadDashboard();
rowDash.setPayload({generatedAt: "g", machines: [machine(renderMachine({
  sessions: [opencodeSession, session("cl-1", "claude")],
  counts: {active: 2},
}))]});
const rowHTML = rowDash.html("machines");
assert.match(rowHTML, /<i class="provider-mark opencode">O<\/i><strong>OpenCode<\/strong><span>1 session<\/span>/, "the opencode lane renders with its own mark, name and row count");
assert.match(rowHTML, /opencode: refactor/, "the opencode session row renders inside its lane");
assert.match(rowDash.html("providerFilter"), /<option value="opencode">OpenCode<\/option>/, "the dropdown offers OpenCode");
assert.match(rowDash.html("providerFilter"), /<option value="claude">Claude<\/option>/);
// Selecting claude drops the opencode lane and vice versa.
rowDash.select("providerFilter", "claude");
rowDash.renderMachines();
assert.doesNotMatch(rowDash.html("machines"), /<strong>OpenCode<\/strong>/, "a provider filter removes the other provider's lane");
assert.match(rowDash.html("machines"), /<strong>Claude<\/strong><span>1 session<\/span>/);
rowDash.select("providerFilter", "opencode");
rowDash.renderMachines();
assert.match(rowDash.html("machines"), /<strong>OpenCode<\/strong><span>1 session<\/span>/);
assert.doesNotMatch(rowDash.html("machines"), /<strong>Claude<\/strong>/, "the claude lane is gone while opencode is selected");

// Count-only: the quiet lane renders, with an honest note and no quota claim.
const countDash = loadDashboard();
countDash.setPayload({generatedAt: "g", machines: [machine(renderMachine({
  sessions: [],
  counts: {active: 0},
  providerCounts: {opencode: {active: 0, total: 3}},
  rateLimits: {},
}))]});
const countHTML = countDash.html("machines");
assert.match(countHTML, /<i class="provider-mark opencode">O<\/i><strong>OpenCode<\/strong><span>no live sessions<\/span>/, "the count-only opencode lane renders quietly");
assert.match(countHTML, /class="lane-empty">Nothing running on this machine — no live session rows and no quota windows\.<\/div>/);
assert.doesNotMatch(countHTML, /quota still tracked under Provider limits/);
assert.match(countDash.html("providerFilter"), /<option value="opencode">OpenCode<\/option>/, "a count-only provider still reaches the dropdown");
// Filters through the page's own DOM path: another provider / a status segment
// suppress the quiet lane; selecting opencode brings it back.
countDash.select("providerFilter", "codex");
countDash.renderMachines();
assert.doesNotMatch(countDash.html("machines"), /provider-block/, "a filter that excludes the quiet lane leaves no empty shell");
assert.match(countDash.html("machines"), /No sessions match these filters\./);
countDash.select("providerFilter", "opencode");
countDash.renderMachines();
assert.match(countDash.html("machines"), /<strong>OpenCode<\/strong><span>no live sessions<\/span>/, "selecting the quiet provider shows its quiet lane");
countDash.select("providerFilter", "all");
countDash.setStatus("working");
countDash.renderMachines();
assert.doesNotMatch(countDash.html("machines"), /provider-block/, "the working segment cannot be satisfied by a count-only provider");
countDash.setStatus("all");
countDash.select("search", "nope");
countDash.renderMachines();
assert.doesNotMatch(countDash.html("machines"), /provider-block/);
countDash.select("search", "opencode");
countDash.renderMachines();
assert.match(countDash.html("machines"), /<strong>OpenCode<\/strong>/);

// --- Rendered money labels: the lane that reported the amount names it -------
const moneyDash = loadDashboard();
moneyDash.setPayload({generatedAt: "g", machines: [machine(renderMachine({
  sessions: [
    session("oc-money", "opencode", {costs: {totalUSD: 0.42}}),
    session("cl-money", "claude", {costs: {totalUSD: 1.5}}),
  ],
  counts: {active: 2},
}))]});
const moneyHTML = moneyDash.html("machines");
assert.match(moneyHTML, /data-label="reported"[^>]*>\$0\.42<\/span>/, "an OpenCode amount is labelled reported on the row");
assert.match(moneyHTML, /data-label="cost"[^>]*>\$1\.50<\/span>/, "the Claude row keeps the plain cost label");
assert.doesNotMatch(moneyHTML, /est\. cost/, "no source-reported amount is presented as a Visualizer estimate");
const summaryHTML = moneyDash.html("summary");
assert.match(summaryHTML, /2<\/strong> working/, "the compact status strip reports live work without another card grid");
assert.doesNotMatch(summaryHTML, /Observed tokens|Observed cost|source-reported/,
  "session metrics stay on their rows instead of becoming duplicate summary cards");

console.log("dashboard provider lane tests passed");

/* ---------------------------------------------------------------------------
   Capacity-connector rows. The app decides `rendersPercent`; this page may only
   DISPLAY that answer. These run the real page over a real payload because a
   renderer that is defined but never interpolated would pass every "contains
   renderCapacity" style check while showing the owner nothing — which is exactly
   the defect this section exists to prevent.
   --------------------------------------------------------------------------- */

const capacityPayload = capacity => ({
  sessions: [],
  counts: {active: 0},
  rateLimits: {},
  capacity,
});

const glmCapacity = overrides => ({
  provider: "glm",
  state: "fresh",
  sourceQuality: "experimental_internal",
  disclosure: "internal Z.ai source (undocumented)",
  experimental: true,
  planType: "pro",
  observedAt: "2026-09-19T22:48:25Z",
  sourceVersion: "visualizer-glm-probe/1",
  schemaDiscriminator: "zai.credit-limit.v1",
  accountIdentified: true,
  windows: [
    {limitID: "glm", limitName: "5-hour credits", durationMinutes: 300, usedPercent: 88, units: "credits", resetsAt: "2026-09-20T01:41:11Z", observedAt: "2026-09-19T22:48:25Z", isStale: false, rendersPercent: true, creditTotal: 1000, creditUsed: 880, creditRemaining: 120},
    {limitID: "glm", limitName: "weekly credits", durationMinutes: 10080, usedPercent: 67, units: "credits", resetsAt: "2026-09-25T13:27:44Z", observedAt: "2026-09-19T22:48:25Z", isStale: false, rendersPercent: true, creditTotal: null, creditUsed: null, creditRemaining: null},
  ],
  ...overrides,
});

const capacityDash = loadDashboard();
capacityDash.setPayload({generatedAt: "g", machines: [machine(renderMachine(
  capacityPayload({glm: glmCapacity()}),
))]});
const capacityHTML = capacityDash.html("limitsOverview");
assert.match(capacityHTML, /Provider limits/,
  "provider limits render in the page's top working surface");
assert.match(capacityHTML, /<strong>GLM · weekly credits<\/strong><span>67% · /,
  "the weekly window renders with its independently valid percentage");
assert.match(capacityHTML, /<strong>GLM · 5-hour credits<\/strong><span>120 credits left · 88% · /,
  "a detailed window prints the useful remaining-credit number without backend internals");
assert.ok(capacityHTML.indexOf("5-hour credits") < capacityHTML.indexOf("weekly credits"),
  "5-hour limits sit above weekly limits");
assert.match(capacityHTML, /<div class="fill high" style="width:88%"><\/div>/,
  "88% paints the high-severity fill (the page's 80–90 band)");
assert.doesNotMatch(capacityHTML, /null\/null|NaN|undefined/,
  "a withheld (null) credit triple or percentage must never be rendered as a number");
assert.doesNotMatch(capacityHTML, /experimental|undocumented|sourceVersion|schema|visualizer-glm-probe|zai\.credit-limit/i,
  "implementation diagnostics stay out of the everyday limits surface");

// A withheld percentage stays withheld: typed state, no bar, and never a 0%.
const withheldDash = loadDashboard();
withheldDash.setPayload({generatedAt: "g", machines: [machine(renderMachine(capacityPayload({
  glm: glmCapacity({
    state: "stale",
    windows: [
      {limitID: "glm", limitName: "weekly credits", durationMinutes: 10080, usedPercent: 0, units: "credits", resetsAt: "2026-09-19T22:48:25Z", observedAt: "2026-09-19T22:48:25Z", isStale: true, rendersPercent: false, creditTotal: null, creditUsed: null, creditRemaining: null},
    ],
  }),
})))]});
const withheldHTML = withheldDash.html("limitsOverview");
assert.match(withheldHTML, /No fresh provider limits yet\./,
  "stale or withheld connector diagnostics do not become a customer-facing quota row");
assert.doesNotMatch(withheldHTML, /GLM|weekly credits|stale|no percentage/,
  "the primary surface stays quiet when there is no trustworthy percentage");
assert.doesNotMatch(withheldHTML, /style="width:0%"/,
  "the page must never derive a 0% fill the producer withheld");
assert.doesNotMatch(withheldHTML, /<span>0% · /,
  "the page must never derive a 0% label the producer withheld");

// Capacity is account-scoped and NEVER folded into this machine's execution
// usage: the session lane keeps its own reported amount, and no credit figure
// is relabelled as money or tokens.
const separateDash = loadDashboard();
separateDash.setPayload({generatedAt: "g", machines: [machine(renderMachine({
  sessions: [session("oc-cap", "opencode", {costs: {totalUSD: 0.42}})],
  counts: {active: 1},
  rateLimits: {},
  capacity: {glm: glmCapacity()},
}))]});
const separateHTML = separateDash.html("machines");
assert.match(separateHTML, /data-label="reported"[^>]*>\$0\.42<\/span>/,
  "the execution lane's source-reported amount is untouched by the capacity block");
assert.doesNotMatch(separateHTML, /data-label="reported">[^<]*credits/,
  "a credit figure is never folded into an execution-usage label");
assert.doesNotMatch(separateHTML, /\$[0-9.]*\/[0-9.]* credits|credits · \$/,
  "credits are never converted into money");

// The empty-account placeholder must survive the change: an untouched install
// still says it has no quota snapshot instead of rendering an empty panel.
const emptyQuotaDash = loadDashboard();
emptyQuotaDash.setPayload({generatedAt: "g", machines: [machine(renderMachine(
  capacityPayload({}),
))]});
assert.match(emptyQuotaDash.html("limitsOverview"), /No fresh provider limits yet\./,
  "the top surface clearly says when no trustworthy quota reading is available");

console.log("dashboard capacity row tests passed");

/* ---------------------------------------------------------------------------
   The six visual states Plan 6 names — disabled/off, the one-time disclosure,
   fresh, stale, unavailable at the six-hour ceiling, and schema drift — rendered
   by the REAL page from the SAME vector RegressionTests drives through the real
   Core rules (Tests/RegressionTests/Fixtures/GLMVisualState/glm-six-states.json).
   A literal GUI capture is not part of this artifact, so this is the deterministic
   render proof: every state's exported block goes through `renderMachine` and the
   resulting HTML is asserted. No credential, provider response or network call.
   --------------------------------------------------------------------------- */

const vectorURL = new URL("../Tests/RegressionTests/Fixtures/GLMVisualState/glm-six-states.json", import.meta.url);
const vector = JSON.parse(fs.readFileSync(vectorURL, "utf8"));
assert.equal(vector.contract, "visualizer-glm-visual-states/1");
assert.equal(vector.states.length, 6, "the shared vector must carry the six required states");

// The vector is pinned to a fixed synthetic instant so the Swift half can compare
// it against the fixture clock. Shift its timestamps into the present when
// rendering, so the page's own relative reset labels are exercised for real. The
// producer's DECIDED flags (isStale, rendersPercent) are precomputed and travel
// unchanged, which is the whole point: the page may only display them.
const shiftClock = ms => value => {
  if (Array.isArray(value)) return value.map(shiftClock(ms));
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, shiftClock(ms)(item)]));
  }
  if (typeof value === "string" && /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/.test(value)) {
    return new Date(Date.parse(value) + ms).toISOString().replace(/\.\d{3}Z$/, "Z");
  }
  return value;
};
const toPresent = shiftClock(Date.now() - vector.now_ms);

for (const state of vector.states) {
  const capacity = state.export === null ? {} : {glm: toPresent(state.export)};
  const dash = loadDashboard();
  dash.setPayload({generatedAt: "g", machines: [machine(renderMachine({
    sessions: [], counts: {active: 0}, rateLimits: {}, capacity,
  }))]});
  const html = dash.html("limitsOverview");
  const want = state.expected.dashboard;

  if (!want.hasCapacityPanel) {
    // Disabled / undisclosed: the app publishes no block, so the page shows no
    // provider claim at all — and certainly no percentage.
    assert.doesNotMatch(html, /GLM/, `${state.name}: no capacity row without an active lane`);
    assert.doesNotMatch(html, /credits/, `${state.name}: no credit claim without a reading`);
    assert.match(html, /No fresh provider limits yet\./, `${state.name}: the empty limits surface still says so`);
    continue;
  }

  const bars = html.match(/<div class="fill /g) ?? [];
  if (want.hasBar) {
    assert.equal(bars.length, 2, `${state.name}: both windows may draw a bar`);
    assert.match(html, /<div class="fill " style="width:43%"><\/div>/,
      `${state.name}: the five-hour window draws its real 43% (the <60 band)`);
    assert.match(html, /<div class="fill mid" style="width:71%"><\/div>/,
      `${state.name}: the weekly window draws its real 71% (the 60–80 band)`);
    assert.match(html, /<span>575 credits left · 43% · resets in /,
      `${state.name}: the useful remaining amount is printed beside the percentage`);
    assert.match(html, /<span>580 credits left · 71% · resets in /,
      `${state.name}: the weekly window carries its own remaining amount`);
    assert.ok(html.indexOf("5-hour credits") < html.indexOf("weekly credits"),
      `${state.name}: 5-hour sits above weekly`);
  } else {
    assert.equal(bars.length, 0, `${state.name}: no window may draw a bar`);
    assert.match(html, /No fresh provider limits yet\./,
      `${state.name}: withheld technical state stays out of the primary surface`);
    assert.doesNotMatch(html, /GLM|credits|stale|unavailable|schema drift|no percentage/i,
      `${state.name}: no diagnostic wall leaks into the limits overview`);
    assert.doesNotMatch(html, /style="width:0%"/,
      `${state.name}: a withheld window never becomes a 0% fill`);
    assert.doesNotMatch(html, />0% · /,
      `${state.name}: a withheld window never becomes a 0% label`);
    // The real reading is retained in the data, never invented as a zero.
    assert.doesNotMatch(html, /null\/null|NaN|undefined/,
      `${state.name}: a withheld value is never rendered as a number`);
  }
}
console.log("dashboard six-state visual contract passed");

/* ---------------------------------------------------------------------------
   Plan 8 — the dashboard PAGE half: the usage section fed by `/api/usage`, the
   gated cross-machine weekly aggregation, and the lazy Blob World overlay.

   Everything below executes the page's OWN source. The contract blocks are
   compiled out of index.html and the renderers run over the stub DOM, so no rule
   is re-declared here and the assertions cannot drift from what the owner sees.
   --------------------------------------------------------------------------- */

const weeklyMatch = html.match(/\/\* weekly-aggregation-contract:start \*\/([\s\S]*?)\/\* weekly-aggregation-contract:end \*\//);
assert.ok(weeklyMatch, "the weekly aggregation contract must remain directly executable in tests");
const usageMatch = html.match(/\/\* usage-contract:start \*\/([\s\S]*?)\/\* usage-contract:end \*\//);
assert.ok(usageMatch, "the usage contract must remain directly executable in tests");

const usage = vm.runInThisContext(`(() => {
${match[1]}
${providerMatch[1]}
${weeklyMatch[1]}
${usageMatch[1]}
return {
  weeklyRecord, weeklyMachineSummary,
  usageShiftKey, usagePeriodDayKeys, usageLedgerGrain, usageKeyForDay, usageScopedTokens,
  usageBillingRows, usageUnknownRows, usageRemainder, usageRemainderText, usageMoneyLabel,
  usagePriceParts,
  usageMoneyValue, usageQualityLabel, usageWorstQuality, usageDefaultKey, usagePeriodFor,
  usageBillingClasses: usageScopedClasses, usageTotalTokens, usageSection, usageRowsOf,
  USAGE_MONEY_LABELS, USAGE_QUALITY_LABELS, USAGE_MONEY_ORDER, USAGE_QUALITY_ORDER,
  USAGE_BILLING_SCOPES, USAGE_DRILLDOWN, USAGE_SEPARATE_DIMENSIONS, USAGE_EXPERIMENTAL_TITLE,
  USAGE_REMAINDER_LABEL, USAGE_UNAVAILABLE_COPY,
};
})()`);

const settle = async () => { for (let i = 0; i < 6; i += 1) await new Promise(resolve => setImmediate(resolve)); };

/* --- 1. The gated cross-machine weekly aggregation ---------------------------- */

const weekStart = "2026-09-14T00:00:00Z";
const weekMachine = (name, weekly, status = "live") => ({name, status, state: {weekly: {codex: weekly}}});
const narrowSummary = loadDashboard();
narrowSummary.setPayload({generatedAt: "g", machines: [weekMachine("Fixture", {
  weekId: "2026-W38", weekStart, tokens: 3200000000, activeSeconds: 475200, costUSD: 1163.34,
})]});
const narrowSummaryHTML = narrowSummary.html("weeklyCombined");
assert.match(narrowSummaryHTML, /3\.2B&nbsp;tok&nbsp;· 5d&nbsp;12h&nbsp;· \$1163\.34/,
  "tokens, duration, cost and their trailing separators form unbreakable items");
assert.match(html, /class="history-cost-summary"><strong>.*<\/strong>&nbsp;/,
  "usage-history money and label share one nonbreaking item");
assert.doesNotMatch(html, /<\/strong> ·|<\/strong> \$\{escape\(estimatedMark/,
  "no ordinary break detaches the history value from its unit");

const miniWeek = weekMachine("Office Mac", {weekId: "2026-W38", weekStart, tokens: 100, costUSD: 1.25, activeSeconds: 60});
const laptopWeek = weekMachine("Laptop", {weekId: "2026-W38", weekStart, tokens: 200, costUSD: 2.75, activeSeconds: 120});

assert.deepEqual(usage.weeklyRecord(miniWeek, "codex"),
  {weekId: "2026-W38", weekStart, tokens: 100, costUSD: 1.25, activeSeconds: 60},
  "a live machine's weekly record is read with its calendar boundary");
assert.equal(usage.weeklyRecord(weekMachine("Laptop", {weekId: "2026-W38", weekStart}, "stale"), "codex"), null,
  "a non-live machine never yields a weekly record");
assert.equal(usage.weeklyRecord(weekMachine("Laptop", {weekId: "2026-W38", weekStart: "not-a-date"}), "codex"), null,
  "a record without a parseable calendar boundary is not a record");

const aligned = usage.weeklyMachineSummary([miniWeek, laptopWeek], "codex");
assert.equal(aligned.total.weekId, "2026-W38");
assert.equal(aligned.total.weekStart, weekStart);
assert.equal(aligned.total.tokens, 300, "aligned boundaries combine");
assert.equal(aligned.total.costUSD, 4);
assert.equal(aligned.total.activeSeconds, 180);
assert.equal(aligned.total.machines, 2, "the participating machine count travels with the total");
assert.equal(aligned.total.tokensLowerBound, false);
assert.equal(usage.weeklyMachineSummary([], "codex").total, null, "no machine is not a total of zero");

// (a) a machine that is not live refuses the combination and states why.
const notLive = usage.weeklyMachineSummary([miniWeek, weekMachine("Laptop", {weekId: "2026-W38", weekStart, tokens: 200, costUSD: 2.75, activeSeconds: 120}, "stale")], "codex");
assert.equal(notLive.total, null, "a stale machine refuses the combination");
assert.match(notLive.reason, /partial coverage — not combined/);
assert.equal(notLive.reported.length, 1);

// (b) a live machine with no weekly record refuses it and names the machine.
const missing = usage.weeklyMachineSummary([miniWeek, weekMachine("Laptop", {})], "codex");
assert.equal(missing.total, null, "a missing weekly export is never treated as zero");
assert.equal(missing.reason, "missing: Laptop");
assert.deepEqual(missing.missing, ["Laptop"]);

// (c) two valid but DIFFERENT calendar windows refuse it.
const differStart = usage.weeklyMachineSummary([miniWeek, weekMachine("Laptop", {weekId: "2026-W38", weekStart: "2026-09-14T01:00:00Z", tokens: 200, costUSD: 2.75, activeSeconds: 120})], "codex");
assert.equal(differStart.total, null, "the same week id with a different boundary must not combine");
assert.match(differStart.reason, /calendar windows differ — not combined/);
const differId = usage.weeklyMachineSummary([miniWeek, weekMachine("Laptop", {weekId: "2026-W37", weekStart: "2026-09-07T00:00:00Z", tokens: 200, costUSD: 2.75, activeSeconds: 120})], "codex");
assert.equal(differId.total, null, "two different week ids must not combine");
assert.match(differId.reason, /calendar windows differ — not combined/);

// A LOWER BOUND week still aligns on its boundary but never claims a full total.
const lowerBound = usage.weeklyMachineSummary([miniWeek, weekMachine("Laptop", {weekId: "2026-W38", weekStart, tokens: null, costUSD: null, activeSeconds: null})], "codex");
assert.equal(lowerBound.total.tokens, 100, "the known part of a lower-bound week is still summed");
assert.equal(lowerBound.total.tokensLowerBound, true, "and the sum says it is a lower bound");
assert.equal(lowerBound.total.costLowerBound, true);

// Calendar-week usage has its own mounted section, separate from quotas.
const weeklyDashMachine = (name, status, weekly) => ({
  name,
  origin: "local",
  status,
  state: renderMachine({sessions: [], counts: {active: 0}, rateLimits: {}, providerCounts: {codex: {active: 0, total: 0}}, weekly}),
});
const alignedDash = loadDashboard();
alignedDash.setPayload({generatedAt: "g", machines: [
  weeklyDashMachine("Office Mac", "live", {codex: {weekId: "2026-W38", weekStart, tokens: 100, costUSD: 1.25, activeSeconds: 60}}),
  weeklyDashMachine("Laptop", "live", {codex: {weekId: "2026-W38", weekStart, tokens: 200, costUSD: 2.75, activeSeconds: 120}}),
]});
const alignedHTML = alignedDash.html("weeklyCombined");
assert.match(alignedHTML, /Calendar-week usage/);
assert.match(alignedHTML, /data-machines="2"/);
assert.doesNotMatch(alignedDash.html("limitsOverview"), /Calendar-week usage/, "weekly usage stays separate from quota");
console.log("dashboard weekly aggregation separation tests passed");

/* --- 2. Period keys and `<` / `>` navigation --------------------------------- */

for (const [grain, key] of [["day", "2026-09-20"], ["week", "2026-W38"], ["month", "2026-09"]]) {
  assert.equal(usage.usageShiftKey(usage.usageShiftKey(key, grain, 1), grain, -1), key,
    `${grain}: < then > returns to the identical period key`);
  assert.equal(usage.usageShiftKey(usage.usageShiftKey(key, grain, -1), grain, 1), key,
    `${grain}: > then < returns to the identical period key`);
}
assert.equal(usage.usageShiftKey("2026-09-20", "day", 1), "2026-09-21");
assert.equal(usage.usageShiftKey("2026-09-20", "day", -1), "2026-09-19");
assert.equal(usage.usageShiftKey("2026-W38", "week", 1), "2026-W39");
assert.equal(usage.usageShiftKey("2026-W38", "week", -1), "2026-W37");
assert.equal(usage.usageShiftKey("2026-09", "month", 1), "2026-10");
assert.equal(usage.usageShiftKey("2026-12", "month", 1), "2027-01", "a month step crosses the year boundary");
assert.equal(usage.usageShiftKey("not-a-key", "week", 1), null, "garbage never becomes a period");

// A month is a CALENDAR month; it must never borrow a 7-day bucket.
assert.equal(usage.usagePeriodDayKeys("2026-09", "month").length, 30);
assert.equal(usage.usagePeriodDayKeys("2026-02", "month").length, 28);
assert.equal(usage.usagePeriodDayKeys("2028-02", "month").length, 29, "a leap February is counted, not assumed");
assert.notEqual(usage.usagePeriodDayKeys("2026-09", "month").length, 7, "a month key never yields a 7-day bucket");
assert.deepEqual(usage.usagePeriodDayKeys("2026-W38", "week"), ["2026-09-14", "2026-09-15", "2026-09-16", "2026-09-17", "2026-09-18", "2026-09-19", "2026-09-20"],
  "a week is exactly Monday..Sunday");
assert.deepEqual(usage.usagePeriodDayKeys("2026-09-20", "day"), ["2026-09-20"]);
assert.equal(usage.usageLedgerGrain("month"), "day", "a calendar month is queried at day grain");
assert.equal(usage.usageLedgerGrain("week"), "week");
assert.equal(usage.usageLedgerGrain("day"), "day");
assert.equal(usage.usageKeyForDay("2026-09-20", "week"), "2026-W38");
assert.equal(usage.usageKeyForDay("2026-09-20", "month"), "2026-09");

/* --- The usage payload. Field names and nesting mirror UsagePeriodDocument --- */

const moneyRow = (kind, usd, flags = {}) => ({kind, label: "PAYLOAD LABEL", microUSD: Math.round(Number(usd) * 1e6), usd, isCharge: false, isEquivalent: false, ...flags});
const usageTotals = (totalTokens, overrides = {}) => ({
  totalTokens,
  inputTokens: totalTokens,
  outputTokens: 0,
  cacheReadTokens: 0,
  cacheWriteTokens: 0,
  reasoningTokens: 0,
  apiCalls: 1,
  toolCalls: 1,
  activeMilliseconds: 60000,
  factCount: 2,
  money: [
    moneyRow("actualAPI", "3.500000", {isCharge: true}),
    moneyRow("estimatedAPI", "0.120000", {label: "Estimate (API)"}),
    moneyRow("subscriptionAPIEquivalent", "9.000000", {isEquivalent: true}),
    moneyRow("sourceReportedUnknown", "1.250000"),
    moneyRow("combinedAPIEquivalent", "12.620000", {isEquivalent: true}),
  ],
  quality: [
    {quality: "exactSourceRecorded", label: "Exact", factCount: 1},
    {quality: "reconstructed", label: "Reconstructed", factCount: 0},
    {quality: "estimated", label: "Estimated", factCount: 1},
    {quality: "lowerBound", label: "Lower bound", factCount: 0},
    {quality: "unavailable", label: "Unavailable", factCount: 0},
  ],
  counterCoverage: {},
  ...overrides,
});
const usageRow = (key, label, totalTokens, sources = []) => ({
  key,
  label,
  totals: {totalTokens, factCount: 1, money: [], quality: [{quality: "exactSourceRecorded", label: "Exact", factCount: 1}]},
  measurementSources: sources,
});
const usageSections = () => [
  {dimension: "billing_class", dimensionLabel: "Billing class", truncated: false, rows: [
    usageRow("meteredAPI", "Metered API", 10, ["claude"]),
    usageRow("localSelfHosted", "Local self-hosted", 5, ["ollama"]),
    usageRow("subscriptionIncluded", "Subscription included", 7, ["codex"]),
    usageRow("unknown", "Unknown", 99, []),
  ]},
  {dimension: "profile", dimensionLabel: "Profile", truncated: false, rows: [usageRow("p1", "Profile A", 100, ["claude"])]},
  {dimension: "project", dimensionLabel: "Projects", truncated: false, rows: [usageRow("gamma", "gamma", 100, ["claude"])]},
  {dimension: "parent_session", dimensionLabel: "Parent session", truncated: false, rows: [
    usageRow("s1", "Session one", 60, ["claude"]), usageRow("s2", "Session two", 30, ["claude"]),
  ]},
  {dimension: "child_session", dimensionLabel: "Delegated child", truncated: false, rows: [
    usageRow("c1", "Delegated child one", 40, ["claude"]), usageRow("c2", "Delegated child two", 50, ["claude"]),
  ]},
  {dimension: "provider", dimensionLabel: "Provider", truncated: false, rows: [
    usageRow("claude", "Claude", 80, ["claude"]), usageRow("codex", "Codex", 20, ["codex"]),
  ]},
  {dimension: "model", dimensionLabel: "Model", truncated: false, rows: [usageRow("sonnet", "sonnet", 100, ["claude"])]},
  {dimension: "harness", dimensionLabel: "Harness", truncated: false, rows: [usageRow("claude-code", "Claude Code", 100, ["claude"])]},
  {dimension: "machine", dimensionLabel: "Machine", truncated: false, rows: [usageRow("office-mac", "Office Mac", 100, ["claude"])]},
];
const usagePeriodDoc = (overrides = {}) => ({
  period: {grain: "day", key: "2026-09-20", status: "live", startDayKey: "2026-09-20", lastDayKey: "2026-09-20", dayCount: 1, isComplete: false},
  filters: {billingScope: "both", billingClasses: [], includesUnknownBucket: true, measurementAuthority: "account/usage/read", measurementSources: ["claude", "codex"]},
  completeness: "livePeriod",
  totals: usageTotals(100),
  unknownBucket: usageTotals(99),
  sections: usageSections(),
  reconciliation: {
    label: "Additive primary source minus fallback source",
    additiveSource: "claude",
    fallbackSource: "codex",
    additiveTotalTokens: 100,
    fallbackTotalTokens: 41,
    unreconciledDifferenceTokens: 59,
    isSummed: false,
  },
  capacity: [],
  coverage: {completeness: "livePeriod", completenessLabel: "Live period", labels: ["exact source-recorded"], warnings: [], sourceVersions: {claude: 3}},
  ...overrides,
});
const usageDocument = periods => ({
  schemaVersion: 1,
  generator: "visualizer.usage-report.summary",
  generatedAt: "2026-09-20T09:00:00Z",
  accountingZone: "America/New_York",
  digest: "0000000000000000000000000000000000000000000000000000000000000000",
  periods,
});
const dayDoc = (key, status) => usagePeriodDoc({period: {grain: "day", key, status, startDayKey: key, lastDayKey: key, dayCount: 1, isComplete: status === "completed"}});
const weekDoc = (key, status) => usagePeriodDoc({period: {grain: "week", key, status, startDayKey: "2026-09-14", lastDayKey: "2026-09-20", dayCount: 7, isComplete: status === "completed"}});
const monthDoc = (key, status, dayCount) => usagePeriodDoc({period: {grain: "month", key, status, startDayKey: `${key}-01`, lastDayKey: `${key}-${String(dayCount).padStart(2, "0")}`, dayCount, isComplete: status === "completed"}});
const fullDocument = () => usageDocument([
  dayDoc("2026-09-19", "completed"), dayDoc("2026-09-20", "live"),
  weekDoc("2026-W37", "completed"), weekDoc("2026-W38", "live"),
  monthDoc("2026-09", "live", 30), monthDoc("2026-02", "completed", 28),
]);

// The route is its own: the section fetches `/api/usage` and never `/api/state`.
const routeCalls = [];
const routeDash = loadDashboard({fetch: url => {
  routeCalls.push(String(url));
  return Promise.resolve({
    ok: true,
    status: 200,
    json: () => Promise.resolve(String(url).includes("/api/usage") ? fullDocument() : {generatedAt: "g", machines: []}),
  });
}});
await routeDash.fetchUsage();
await settle();
assert.ok(routeCalls.includes("/api/usage"), "the usage section fetches its own route");
assert.equal(routeCalls.filter(url => url === "/api/usage").length, 1, "and fetches it exactly once per poll");
assert.ok(!routeCalls.includes("/api/state"), "the usage section never reads the session route");
assert.ok(html.includes("data-public-state") && html.includes("data-renders-percent"),
  "the capacity triad attributes are part of the page's own source");

const usageHTML = routeDash.html("usage");
assert.match(usageHTML, /<strong>Usage reports<\/strong>/);
// The default period is the LIVE one for the grain, and its status is explicit.
assert.equal(routeDash.usageKey(), "2026-09-20");
assert.match(usageHTML, /data-status="live"/);
assert.match(usageHTML, /live period — still filling, not final/);
assert.match(usageHTML, /<span class="usage-period-key">2026-09-20<\/span>/, "the current key is printed beside the grain label");
assert.match(usageHTML, /<strong>Day 2026-09-20<\/strong>/);

// `<` then `>` returns to the identical period key, in the page's own state.
routeDash.stepUsagePeriod(-1);
assert.equal(routeDash.usageKey(), "2026-09-19", "one step back is exactly one day");
assert.match(routeDash.html("usage"), /data-status="completed"/, "the completed period says so");
assert.match(routeDash.html("usage"), /completed period/);
routeDash.stepUsagePeriod(1);
assert.equal(routeDash.usageKey(), "2026-09-20", "< then > returns to the identical day key");
assert.match(routeDash.html("usage"), /<span class="usage-period-key">2026-09-20<\/span>/);

// The grain picker re-anchors on the same accounting day.
routeDash.setUsageView("week", "both");
assert.equal(routeDash.usageKey(), "2026-W38", "a day period re-anchors to its containing ISO week");
assert.match(routeDash.html("usage"), /<span class="usage-period-key">2026-W38<\/span>/);
routeDash.stepUsagePeriod(-1);
assert.equal(routeDash.usageKey(), "2026-W37");
routeDash.stepUsagePeriod(1);
assert.equal(routeDash.usageKey(), "2026-W38", "< then > returns to the identical week key");
routeDash.setUsageView("month", "both");
assert.equal(routeDash.usageKey(), "2026-09", "a week period re-anchors to its calendar month");
routeDash.stepUsagePeriod(-1);
assert.equal(routeDash.usageKey(), "2026-08");
routeDash.stepUsagePeriod(1);
assert.equal(routeDash.usageKey(), "2026-09", "< then > returns to the identical month key");
const monthHTML = routeDash.html("usage");
assert.match(monthHTML, /30 accounting days/, "a month period reports its own calendar length");
assert.match(monthHTML, /day ledger grain/, "a month is never queried as a week bucket");
console.log("dashboard usage period navigation tests passed");

/* --- 3. Billing scope selects ROWS, never labels ----------------------------- */

const billingEntry = usagePeriodDoc();
for (const scope of ["api", "subscription", "both"]) {
  assert.deepEqual(usage.usageBillingClasses(scope), usage.USAGE_BILLING_SCOPES[scope]);
  assert.ok(!usage.usageBillingClasses(scope).includes("unknown"),
    `${scope}: the unclassifiable bucket is never one of the scope's included rows`);
  assert.deepEqual(usage.usageBillingRows(billingEntry, scope).map(row => row.key).filter(key => key === "unknown"), [],
    `${scope}: the unknown row never enters the scope's selected rows`);
}
assert.deepEqual(usage.usageBillingRows(billingEntry, "api").map(row => row.key), ["meteredAPI"]);
assert.deepEqual(usage.usageBillingRows(billingEntry, "subscription").map(row => row.key), ["subscriptionIncluded"]);
assert.deepEqual(usage.usageBillingRows(billingEntry, "both").map(row => row.key), ["meteredAPI", "localSelfHosted", "subscriptionIncluded"]);
assert.equal(usage.usageScopedTokens(billingEntry, "api"), 10, "the API total is the pay-per-use rows only (local is not API spend)");
assert.equal(usage.usageScopedTokens(billingEntry, "subscription"), 7);
assert.equal(usage.usageScopedTokens(billingEntry, "both"), 22);
assert.deepEqual(usage.usageUnknownRows(billingEntry).map(row => row.totals.totalTokens), [99],
  "the unclassifiable measurement keeps its own labelled bucket");

for (const [scope, total, excluded] of [["api", 10, [5, 7, 99]], ["subscription", 7, [10, 5, 99]], ["both", 22, [99]]]) {
  const dash = loadDashboard();
  const scoped = fullDocument();
  scoped.periods = scoped.periods.map(entry => ({...entry, filters: {...entry.filters, billingScope: scope}}));
  dash.setUsage(scoped);
  dash.setUsageView("day", scope);
  const section = dash.html("usage");
  assert.match(section, new RegExp(`data-billing-scope="${scope}"`), `${scope}: the picker selects rows for this scope`);
  assert.match(section, new RegExp(`Scoped total ${total} · `), `${scope}: the scoped total is the selected rows`);
  for (const value of excluded) {
    assert.doesNotMatch(section, new RegExp(`Scoped total [^<]*${value}`),
      `${scope}: ${value} tokens from another class are never folded into this scope's total`);
  }
  assert.match(section, /data-billing-class="unknown"/, `${scope}: the unknown row is still shown, in its own bucket`);
}
const apiScopeHTML = (() => {
  const dash = loadDashboard();
  const scoped = fullDocument();
  scoped.periods = scoped.periods.map(entry => ({...entry, filters: {...entry.filters, billingScope: "api"}}));
  dash.setUsage(scoped); dash.setUsageView("day", "api"); return dash.html("usage");
})();
assert.doesNotMatch(apiScopeHTML, /Scoped total 114|Scoped total 121|Scoped total 22[0-9]/,
  "the unknown bucket is never added to a scoped total behind the owner's back");
// The app publishes `unknown` only in its own bucket, never as a class row: the
// unknown line reads the bucket instead of printing "—".
{
  const dash = loadDashboard();
  const bucketOnly = fullDocument();
  bucketOnly.periods = bucketOnly.periods.map(entry => ({
    ...entry,
    unknownBucket: {totalTokens: 3000, factCount: 2},
    sections: entry.sections.map(section => section.dimension !== "billing_class" ? section
      : {...section, rows: section.rows.filter(row => row.key !== "unknown")}),
  }));
  dash.setUsage(bucketOnly); dash.setUsageView("day", "both");
  assert.match(dash.html("usage"), /data-billing-class="unknown"><span>unknown<\/span><span>3K · excluded from this scope/,
    "the unknown line reads the separately labelled bucket");
  assert.match(dash.html("usage"), /Scoped total 22 · /, "the bucket still never enters the scoped total");
}
// The owner's live payload (1.3.26) carried no billing_class section, so every
// class printed "—". Without the rows the block says why, once.
{
  const dash = loadDashboard();
  const noRows = fullDocument();
  noRows.periods = noRows.periods.map(entry => ({...entry, unknownBucket: {totalTokens: 3000, factCount: 2},
    sections: entry.sections.filter(section => section.dimension !== "billing_class")}));
  dash.setUsage(noRows); dash.setUsageView("day", "both");
  const section = dash.html("usage");
  assert.match(section, /data-billing-rows="absent">This period was published without per-billing-class rows/);
  assert.doesNotMatch(section, /data-billing-class="meteredAPI"/, "no column of dashes stands in for missing rows");
  assert.match(section, /data-billing-class="unknown"><span>unknown<\/span><span>3K/);
  assert.match(section, /data-warnings="none">No quality warnings for this period\./, "an empty warnings list says so");
  assert.match(section, /data-capacity="absent">This usage summary carries no provider capacity\. Current 5-hour, weekly and plan limits are under Provider limits/,
    "absent capacity points at where the limits are shown");
}
console.log("dashboard usage billing-scope tests passed");

/* --- 4. Drill-down: each independent breakdown uses the full period total --- */

// #75: separately capped profile/parent/child queries are NOT nested children.
// The previous renderer incorrectly subtracted 586.5M from the preceding
// profile rows' 577.4M, fabricating a −9.1M parent over-count.
const cappedDash = loadDashboard();
cappedDash.setUsage(drilldownFixture());
cappedDash.setUsageView('day', 'both');
const cappedHTML = cappedDash.html('usage');
assert.doesNotMatch(cappedHTML, /−9.1M|over the parent total/);
assert.equal((cappedHTML.match(/period total 1.6B/g) || []).length, 4,
  'all five independently capped dimensions reconcile to the same period total');
assert.doesNotMatch(cappedHTML, /No parent session recorded|including top-level sessions/);
assert.match(cappedHTML, /<strong>Sessions<\/strong>/);
assert.match(cappedHTML, /Page 1 of 1/);
assert.match(cappedHTML, /Rows limited by the publisher/);
assert.match(cappedHTML, /<span class="usage-source">claude-code.transcript_usage.v1<\/span>/,
  'each source schema name is its own unsplittable span');


assert.equal(usage.usageRemainder(100, [{totals: {totalTokens: 60}}, {totals: {totalTokens: 30}}]), 10);
assert.equal(usage.usageRemainder(90, [{totals: {totalTokens: 80}}, {totals: {totalTokens: 20}}]), -10,
  "an over-count keeps its sign instead of collapsing to zero");
assert.equal(usage.usageRemainderText(10), "10");
assert.equal(usage.usageRemainderText(0), "0");
assert.equal(usage.usageRemainderText(-10), "Shown rows exceed period total by 10");
assert.equal(usage.usageRemainderText(null), "—");
assert.equal(usage.usageRemainder(100, [{totals: {}}]), null, "unknown children leave the remainder unknown");
assert.equal(usage.usageRemainder(null, [{totals: {totalTokens: 60}}]), null, "an unknown parent leaves it unknown");

// Every dimension reconciles independently: shown + remainder === period.
const parentTotal = 100;
for (const dimension of usage.USAGE_DRILLDOWN) {
  const rows = usage.usageRowsOf(usage.usageSection(billingEntry, dimension));
  if (!rows.length) continue;
  const remainder = usage.usageRemainder(parentTotal, rows);
  const children = usage.usageTotalTokens(rows.reduce((sum, row) => ({totalTokens: (sum.totalTokens ?? 0) + row.totals.totalTokens}), {}));
  assert.equal(children + remainder, parentTotal, `${dimension}: children + remainder === the parent total`);
}

const drillHTML = usageHTML.slice(usageHTML.indexOf('data-block="drilldown"'), usageHTML.indexOf('data-block="separate"'));
assert.ok(drillHTML.length > 0, "the drill-down block is rendered");
for (const dimension of usage.USAGE_DRILLDOWN) {
  assert.match(drillHTML, new RegExp(`data-dimension="${dimension}"`), `${dimension}: the drill-down path renders this level`);
}
assert.match(drillHTML, /Not shown \(period total minus shown rows\)/);
assert.match(drillHTML, /<div class="usage-remainder" data-reconciles="false"><span>Not shown \(period total minus shown rows\)<\/span><span>10<\/span><\/div>/,
  "the labelled remainder is printed with its real value");
assert.match(drillHTML, /data-reconciles="true"/, "a level whose children add up exactly says so");
assert.doesNotMatch(drillHTML, /data-dimension="harness"|data-dimension="machine"/,
  "harness and machine are separate dimensions, never levels of the drill-down path");
const separateDimHTML = usageHTML.slice(usageHTML.indexOf('data-block="separate"'), usageHTML.indexOf('data-block="reconciliation"'));
assert.ok(separateDimHTML.length > 0, "the separate-dimensions block is rendered");
for (const dimension of usage.USAGE_SEPARATE_DIMENSIONS) {
  assert.match(separateDimHTML, new RegExp(`data-dimension="${dimension}" data-separate="true"`),
    `${dimension} renders as a separate dimension`);
}

// One additive measurement authority per query: the difference is its own row and
// is never added to any total on this page.
assert.match(usageHTML, /data-block="reconciliation" data-is-summed="false"/);
assert.match(usageHTML, /the two measurement sources are never summed/);
assert.match(usageHTML, /Additive primary source minus fallback source<\/span><span>59 tokens/);
assert.doesNotMatch(usageHTML, /141/, "the two measurement sources are never summed into one number");
console.log("dashboard usage drill-down tests passed");

/* --- 5. The money and quality vocabularies ------------------------------------ */

assert.deepEqual(usage.USAGE_MONEY_ORDER.map(kind => usage.USAGE_MONEY_LABELS[kind]), [
  "Actual API spend",
  "Estimated API spend",
  "Subscription API-price equivalent",
  "Source-reported amount (billing semantics unknown)",
  "Combined API equivalent",
]);
assert.deepEqual(usage.USAGE_QUALITY_ORDER.map(quality => usage.USAGE_QUALITY_LABELS[quality]), [
  "Exact", "Reconstructed", "Estimated", "Lower bound", "Unavailable",
]);
assert.deepEqual(usage.USAGE_DRILLDOWN, ["profile", "project", "child_session", "provider", "model"]);
assert.deepEqual(usage.USAGE_SEPARATE_DIMENSIONS, ["harness", "machine"]);
assert.equal(usage.USAGE_EXPERIMENTAL_TITLE, "Experimental GLM subscription limits — internal Z.ai source");
assert.equal(usage.usageQualityLabel("somethingUnrecognised"), "Unavailable",
  "an unrecognised quality is never upgraded to a stronger claim");
assert.equal(usage.usageWorstQuality({quality: [{quality: "estimated", factCount: 1}, {quality: "exactSourceRecorded", factCount: 9}]}), "estimated",
  "a block is only as good as its weakest contributing fact");
assert.equal(usage.usageWorstQuality({quality: []}), "unavailable", "a block with no facts is Unavailable");
assert.equal(usage.usageMoneyValue(moneyRow("estimatedAPI", "0.120000")), "0.120000 · billing semantics unknown · not a charge");
assert.equal(usage.usageMoneyValue(moneyRow("actualAPI", "3.500000", {isCharge: true})), "$3.500000");

for (const label of usage.USAGE_MONEY_ORDER.map(kind => usage.USAGE_MONEY_LABELS[kind])) {
  assert.ok(usageHTML.includes(label), `the page prints the exact money label: ${label}`);
}
for (const label of usage.USAGE_QUALITY_ORDER.map(quality => usage.USAGE_QUALITY_LABELS[quality])) {
  assert.ok(usageHTML.includes(label), `the page prints the exact quality label: ${label}`);
}
assert.doesNotMatch(usageHTML, /Estimate \(API\)/,
  "the page prints its own money vocabulary, not whatever a producer labelled the row");
const estimatedRow = usageHTML.slice(usageHTML.indexOf('data-kind="estimatedAPI"'), usageHTML.indexOf('data-kind="subscriptionAPIEquivalent"'));
assert.match(estimatedRow, /data-charge="false"/, "an estimate is not a charge");
assert.match(estimatedRow, /<span class="usage-money-label">Estimated API spend<\/span><span class="usage-money-value">0\.120000 · billing semantics unknown · not a charge<\/span>/,
  "an estimated API amount never renders with a $ sign or as spend");
assert.doesNotMatch(estimatedRow, /\$/, "no estimated amount is drawn as a charge");
const actualRow = usageHTML.slice(usageHTML.indexOf('data-kind="actualAPI"'), usageHTML.indexOf('data-kind="estimatedAPI"'));
assert.match(actualRow, /<span class="usage-money-label">Actual API spend<\/span><span class="usage-money-value">\$3\.500000<\/span>/, "a producer-confirmed charge keeps its $ sign");
assert.match(actualRow, /data-charge="true"/);
console.log("dashboard usage money and quality vocabulary tests passed");

/* --- 5b. Issue #63: mixed price sources come from each row's facts --- */

const mixedMoney = [
  moneyRow("estimatedAPI", "0.523000", {parts: [
    {basis: "toolReported", microUSD: 20000},
    {basis: "visualizerEstimate", microUSD: 500000},
    {basis: "unattributedEstimate", microUSD: 3000},
  ]}),
  moneyRow("subscriptionAPIEquivalent", "9.040000", {isEquivalent: true, parts: [
    {basis: "visualizerListPrice", microUSD: 40000},
    {basis: "otherEquivalent", microUSD: 9000000},
  ]}),
];
assert.doesNotMatch(usageHTML, /usage-money-basis/, "older documents keep general labels");
for (const invalid of [{isCharge: true}, {microUSD: 1}, {kind: "actualAPI"}, {parts: []},
  {parts: [{basis: "visualizerListPrice", microUSD: 523000}]},
  {parts: [{basis: "toolReported", microUSD: 20000}]}]) {
  assert.deepEqual(usage.usagePriceParts({...mixedMoney[0], ...invalid}), []);
}
const mixedSections = usageSections().map(section => {
  if (section.dimension === "provider") {
    const redirected = usageRow("gemini", "Gemini", 10);
    redirected.totals.money = [moneyRow("estimatedAPI", "8.000000")];
    return {...section, truncated: true, rows: [redirected]};
  }
  if (["profile", "model", "child_session", "harness"].includes(section.dimension)) {
    section.rows[0].totals.money = mixedMoney;
  }
  return section;
});
const geminiDash = loadDashboard({fetch: url => Promise.resolve({
  ok: true,
  status: 200,
  json: () => Promise.resolve(String(url).includes("/api/usage")
    ? usageDocument([usagePeriodDoc({totals: usageTotals(100, {money: mixedMoney}), sections: mixedSections})])
    : {generatedAt: "g", machines: []}),
})});
await geminiDash.fetchUsage();
await settle();
const geminiHTML = geminiDash.html("usage");
assert.match(geminiHTML, /data-basis="toolReported" data-charge="false".*?0\.020000 · not a charge/);
assert.match(geminiHTML, /data-basis="visualizerEstimate" data-charge="false".*?0\.500000 · not a charge/);
assert.match(geminiHTML, /Estimate \(price source unknown\).*?0\.003000 · not a charge/);
assert.match(geminiHTML, /data-basis="visualizerListPrice" data-charge="false".*?0\.040000 · not a charge/);
assert.doesNotMatch(geminiHTML, /8\.000000|Gemini API key|Subscription API-price equivalent/);
for (const dimension of ["profile", "model", "child_session", "harness"]) {
  const level = geminiHTML.split(`data-dimension="${dimension}"`)[1].split('class="usage-remainder"')[0];
  assert.match(level, /Reported by the tool \(its own rates\) · 0\.020000 USD/);
  assert.match(level, /Estimated by visualizer · 0\.500000 USD/);
  assert.match(level, /Other API-price equivalent · 9\.000000 USD<\/span> · not a charge/);
}
console.log("dashboard mixed price source tests passed");

/* --- 6. The shared capacity vector, driven through the real renderer ---------- */

const usageVector = JSON.parse(fs.readFileSync(new URL("../Tests/RegressionTests/Fixtures/UsageReport/usage-report-visual-states.json", import.meta.url), "utf8"));
assert.equal(usageVector.capacity_states.length, 9, "the shared vector carries the nine typed capacity states (eight Plan 5 states plus the GLM partial correction)");

// The vector's own money/quality labels are asserted against the page's tables.
for (const label of usageVector.money_labels) {
  assert.ok(Object.values(usage.USAGE_MONEY_LABELS).includes(label), `the vector's money label is the page's: ${label}`);
}
for (const label of usageVector.quality_labels) {
  assert.ok(Object.values(usage.USAGE_QUALITY_LABELS).includes(label), `the vector's quality label is the page's: ${label}`);
}

const capacityRowFromVector = (state, overrides = {}) => ({
  provider: "codex",
  providerLabel: "app-server",
  experimental: false,
  typedState: state.typed_state,
  publicState: state.public_state,
  rendersPercentage: state.renders_percent,
  detail: state.detail,
  windows: [{
    limitID: "primary",
    durationMinutes: 300,
    windowLabel: "5-hour window",
    units: "percent",
    usedPercent: 88,
    isStale: state.typed_state === "stale",
    rendersPercentage: state.renders_percent,
    resetsAt: "2026-09-20T12:00:00Z",
    observedAt: "2026-09-20T08:00:00Z",
  }],
  ...overrides,
});

for (const state of usageVector.capacity_states) {
  const dash = loadDashboard();
  dash.setUsage(usageDocument([usagePeriodDoc({capacity: [capacityRowFromVector(state)]})]));
  const section = dash.html("usage");
  assert.match(section, new RegExp(`data-typed-state="${state.typed_state}"`), `${state.name}: the typed state is on the row`);
  assert.match(section, new RegExp(`data-public-state="${state.public_state}"`), `${state.name}: the vector's public triad value is printed verbatim`);
  assert.match(section, new RegExp(`data-renders-percent="${state.renders_percent}"`), `${state.name}: the producer's rendersPercentage flag is displayed, not re-derived`);
  if (state.renders_percent) {
    assert.match(section, /<span>88% · resets in /, `${state.name}: a renderable window prints its real percentage`);
    assert.match(section, /<div class="fill high" style="width:88%"><\/div>/, `${state.name}: and its real fill`);
    assert.doesNotMatch(section, /no percentage/, `${state.name}: nothing is withheld here`);
  } else {
    assert.match(section, /<span>[\w-]+ · no percentage<\/span>/, `${state.name}: a withheld window prints its typed state instead`);
    assert.match(section, /data-used-percent="88"/, `${state.name}: the real reading is still carried in the data, never erased`);
    assert.doesNotMatch(section, /\d+%/, `${state.name}: a withheld row prints no percentage at all`);
    assert.doesNotMatch(section, /width:\s*0%/, `${state.name}: and never a 0% fill the page derived itself`);
    assert.doesNotMatch(section, /<div class="fill/, `${state.name}: a withheld window draws no bar`);
  }
}

// Kimi subscription limits: the connector is NOT connected, and the page must say so
// truthfully — present, typed, never hidden, never a fabricated 0%, and never a
// claim that Kimi, Kimi Code or its CLI is unsupported. The title, typed state,
// public state, render decision and detail all come from the shared vector, so
// the Swift producer and this layer cannot drift.
const kimiDash = loadDashboard();
kimiDash.setUsage(usageDocument([usagePeriodDoc({capacity: [{
  provider: "kimi",
  providerLabel: usageVector.kimi.title,
  experimental: false,
  typedState: usageVector.kimi.typed_state,
  publicState: usageVector.kimi.public_state,
  rendersPercentage: usageVector.kimi.renders_percent,
  detail: usageVector.kimi.detail,
  windows: usageVector.kimi.windows,
}]})]));
const kimiHTML = kimiDash.html("usage");
assert.equal(usageVector.kimi.title, "Kimi",
  "the shared vector pins the Kimi capacity title");
assert.equal(usageVector.kimi.typed_state, "disabled",
  "the shared vector pins unobserved Kimi capacity as off-by-default");
assert.notEqual(usageVector.kimi.typed_state, "unsupported",
  "unobserved Kimi capacity is never pinned as unsupported");
assert.match(kimiHTML, /<div class="usage-capacity" data-provider="kimi" data-typed-state="disabled" data-public-state="unavailable" data-renders-percent="false">/,
  "Kimi subscription limits renders with the vector's typed and public state and no percentage");
assert.match(kimiHTML, /<strong>Kimi<\/strong>/,
  "the page prints the producer's own Kimi capacity title, not a substitute");
assert.match(kimiHTML, /<span>disabled<\/span>/, "the typed state is printed on the Kimi row");
assert.doesNotMatch(kimiHTML, /\d+%|width:\s*0%/, "Kimi capacity is never drawn as a fabricated 0%");
assert.doesNotMatch(kimiHTML, /<div[^>]*data-provider="kimi"[^>]*\shidden(\s|=|>)/, "Kimi capacity's row is never hidden");
assert.match(kimiHTML, /Kimi subscription-limit reading is off; nothing is read\. Kimi execution is tracked through OpenCode\/Hermes\./,
  "the producer's own explanation still travels with the row");
assert.doesNotMatch(kimiHTML, /data-provider="kimi"[^>]*data-typed-state="unsupported"/,
  "the Kimi capacity row is never labelled unsupported");
assert.doesNotMatch(kimiHTML, /Kimi K3 capacity/,
  "no surface may print the retired unsupported-Kimi title");
assert.match(kimiHTML, /OpenCode\/Hermes/,
  "the row names the hosts that DO track Kimi execution");
assert.deepEqual(usageVector.kimi.windows, [],
  "the shared vector invents no Kimi capacity window");

// The experimental GLM row keeps its owner-mandated title even when the payload
// labels it differently.
const glmDash = loadDashboard();
glmDash.setUsage(usageDocument([usagePeriodDoc({capacity: [capacityRowFromVector(usageVector.capacity_states[2], {
  provider: "glm",
  providerLabel: "GLM Coding Plan",
  experimental: true,
})]})]));
const glmHTML = glmDash.html("usage");
assert.match(glmHTML, /Experimental GLM subscription limits — internal Z\.ai source/,
  "the experimental GLM row carries its owner-mandated title");
assert.doesNotMatch(glmHTML, /<strong>GLM Coding Plan<\/strong>/, "the mandated title is not abbreviated away");
assert.match(glmHTML, /class="usage-experimental">experimental</, "and is still marked experimental");
assert.match(glmHTML, /data-provider="glm"/);
console.log("dashboard usage capacity-vector tests passed");

/* --- 7. Honest degradation: 404, 503 and a dead route ------------------------ */

const noUsage = async fetchImpl => {
  const dash = loadDashboard({fetch: fetchImpl});
  await dash.fetchUsage();
  await settle();
  return dash.html("usage");
};
for (const [name, fetchImpl] of [
  ["a 404 from a service without the route", () => Promise.resolve({ok: false, status: 404, json: () => Promise.reject(new Error("no body"))})],
  ["a 503 from a service that cannot build the payload", () => Promise.resolve({ok: false, status: 503, json: () => Promise.reject(new Error("no body"))})],
  ["a network failure", () => Promise.reject(new Error("offline"))],
]) {
  const section = await noUsage(fetchImpl);
  assert.match(section, /no usage payload/i, `${name}: an explicit no-payload message is rendered`);
  assert.doesNotMatch(section, /data-block="money"|data-block="capacity"/, `${name}: no zeroed panel is drawn`);
  assert.doesNotMatch(section, /\$0\.00|width:\s*0%|0%/, `${name}: no figure is invented`);
  assert.match(section, /No period, money, quality or capacity figure is shown rather than a zeroed panel\./,
    `${name}: the copy says what is missing and why nothing is shown`);
}
assert.match(await noUsage(() => Promise.resolve({ok: false, status: 503, json: () => Promise.reject(new Error("no"))})), /HTTP 503/);
assert.match(await noUsage(() => Promise.resolve({ok: true, status: 200, json: () => Promise.resolve({generator: "not-a-summary"})})), /no usage payload/i,
  "a payload without periods is refused rather than half-rendered");
// A failed refresh keeps the last VERIFIED payload on screen and says so.
const keepState = {failing: false};
const keepDash = loadDashboard({fetch: url => Promise.resolve({
  ok: String(url).includes("/api/usage") ? !keepState.failing : true,
  status: keepState.failing ? 503 : 200,
  json: () => Promise.resolve(fullDocument()),
})});
await keepDash.fetchUsage();
await settle();
assert.match(keepDash.html("usage"), /data-block="money"/, "a served payload renders");
keepState.failing = true;
await keepDash.fetchUsage();
assert.match(keepDash.html("usage"), /data-block="money"/, "a failed refresh does not erase the last verified payload");
assert.match(keepDash.html("usage"), /last verified payload remains on screen/);
assert.doesNotMatch(keepDash.html("usage"), /no usage payload/i, "and it is not mislabelled as having no payload at all");
console.log("dashboard usage degradation tests passed");

/* --- 8. Blob World: the overlay that must stay lazy --------------------------- */

const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(block => block[1]);
assert.equal(scripts.length, 3, "the page carries exactly three inline scripts: main, Blob World, usage history");
assert.ok(scripts[2].includes("/api/usage-history"), "the usage-history script is the third block and reads only its own route");
assert.ok(scripts[0].includes("/api/dashboard-state") && scripts[0].includes("/api/usage"),
  "the MAIN page script stays the first inline script block");
assert.ok(html.includes('id="blobWorldOpen"') && html.includes('id="blobWorldOverlay"'));
assert.ok(html.includes("Blob World isn't available on this dashboard service."));
assert.match(scripts[1], /fetch\("\/blobworld\/", \{method: "HEAD"/, "the overlay probes with HEAD before loading anything");

function loadBlobWorld(options = {}) {
  const listeners = new Map();
  const elements = new Map();
  const element = id => ({
    id,
    hidden: false,
    src: undefined,
    attributes: {},
    getAttribute(name) { return name === "src" ? this.src ?? null : this.attributes[name] ?? null; },
    setAttribute(name, value) { this.attributes[name] = String(value); },
    removeAttribute(name) { delete this.attributes[name]; if (name === "src") this.src = undefined; },
    addEventListener(type, handler) { listeners.set(`${id}:${type}`, handler); },
    classList: {toggle() {}},
  });
  const document = {
    getElementById(id) {
      if (!elements.has(id)) elements.set(id, element(id));
      return elements.get(id);
    },
    addEventListener(type, handler) { listeners.set(`document:${type}`, handler); },
  };
  const calls = [];
  const context = vm.createContext({
    document,
    console,
    fetch: (url, init) => {
      calls.push({url: String(url), method: init?.method});
      return options.fetch ? options.fetch(url, init) : Promise.reject(new Error("offline"));
    },
  });
  vm.runInContext(scripts[1], context);
  return {
    element: id => elements.get(id),
    calls,
    click: id => listeners.get(`${id}:click`)({}),
    load: () => listeners.get("blobWorldFrame:load")({}),
    key: key => listeners.get("document:keydown")({key}),
  };
}

// Without assets: a friendly message, and the vendor bundle is never requested.
const deadWorld = loadBlobWorld();
assert.equal(deadWorld.element("blobWorldFrame").src, undefined, "no iframe src exists before the owner opens the view");
assert.deepEqual(deadWorld.calls, [], "and nothing is requested before then");
deadWorld.click("blobWorldOpen");
await settle();
assert.equal(deadWorld.calls.length, 1, "opening probes once");
assert.equal(deadWorld.calls[0].method, "HEAD", "the probe is a HEAD, so no scene payload is downloaded");
assert.equal(deadWorld.calls[0].url, "/blobworld/");
assert.equal(deadWorld.element("blobWorldFrame").src, undefined, "a failed probe never sets the iframe src");
assert.equal(deadWorld.element("blobWorldUnavailable").hidden, false, "the owner is told Blob World is unavailable");
assert.equal(deadWorld.element("blobWorldOverlay").hidden, false);
assert.equal(deadWorld.element("blobWorldLoading").hidden, true, "unavailable assets cannot leave a loading indicator");

// With assets: the frame loads on demand, awake toggles, Escape closes.
const liveWorld = loadBlobWorld({fetch: () => Promise.resolve({ok: true, status: 200})});
liveWorld.click("blobWorldOpen");
await settle();
assert.equal(liveWorld.element("blobWorldFrame").src, "/blobworld/", "a successful probe finally sets the iframe src");
assert.equal(liveWorld.element("blobWorldUnavailable").hidden, true);
assert.equal(liveWorld.element("blobWorldOverlay").hidden, false);
assert.equal(liveWorld.element("blobWorldLoading").hidden, false, "loading text covers the initial blank embed");
liveWorld.load();
assert.equal(liveWorld.element("blobWorldLoading").hidden, true, "iframe load removes the indicator");
liveWorld.click("blobWorldAwake");
assert.equal(liveWorld.element("blobWorldAwake").getAttribute("aria-pressed"), "true");
assert.equal(liveWorld.element("blobWorldFrame").src, "/blobworld/?awake=1", "the awake control re-points the live frame");
assert.equal(liveWorld.element("blobWorldLoading").hidden, false, "changing the filter shows loading again");
liveWorld.key("Escape");
assert.equal(liveWorld.element("blobWorldLoading").hidden, true, "closing clears loading");
assert.equal(liveWorld.element("blobWorldOverlay").hidden, true, "Escape closes the overlay");
assert.equal(liveWorld.element("blobWorldFrame").src, undefined, "closing tears the frame down so the bundle is not left loaded");
liveWorld.click("blobWorldOpen");
await settle();
assert.equal(liveWorld.element("blobWorldFrame").src, "/blobworld/?awake=1", "re-opening restores the owner's awake choice");
liveWorld.click("blobWorldClose");
assert.equal(liveWorld.element("blobWorldOverlay").hidden, true, "the close control closes the overlay");
console.log("dashboard Blob World lazy overlay tests passed");

/* --- 9. The usage section stays a display surface ----------------------------- */

for (const forbidden of ["usage-reports", "usage-ledger"]) {
  assert.ok(!html.includes(forbidden), `the page must not name ${forbidden}`);
}
assert.doesNotMatch(html, /\/Users\/|\.claude\/visualizer/, "no report or ledger file path reaches the page");
assert.ok((html.match(/usage-contract/g) ?? []).length >= 2, "the usage contract marker pair is present");
assert.ok(html.includes("Experimental GLM subscription limits — internal Z.ai source"));
console.log("dashboard usage surface purity tests passed");

/* s131 (owner): one subscription on two Macs is one account. "All machines"
   shows its limits once — but ONLY when both Macs prove the same account
   fingerprint; a missing or different fingerprint (a second subscription)
   keeps its own card. Capacity has no account proof and stays per Mac. */
{
  const limitsMatch = html.match(/\/\* limits-contract:start \*\/([\s\S]*?)\/\* limits-contract:end \*\//);
  assert.ok(limitsMatch, "the limits card rule must remain directly executable in tests");
  const { limitCards } = vm.runInNewContext(`${limitsMatch[1]}; ({ limitCards })`);
  const win = (percent, observedAt) => ({ usagePercent: percent, observedAt, isStale: false, resetsAt: "2026-09-26T00:00:00Z" });
  const mini = { name: "Office Mac", status: "live", state: {
    rateLimits: {
      claude: { weeklyAccountCorrelator: "acct1", weekly: win(17, "2026-09-25T12:00:00Z") },
      codex: { weeklyAccountCorrelator: "cdx1", weekly: win(100, "2026-09-25T12:00:00Z") },
    },
    capacity: { glm: { windows: [] } },
  } };
  const laptop = { name: "Laptop", status: "live", state: {
    rateLimits: { claude: { weeklyAccountCorrelator: "acct1", weekly: win(18, "2026-09-25T12:05:00Z") } },
  } };
  const cards = limitCards([mini, laptop]);
  assert.equal(cards.length, 2, "one shared card plus the first Mac's own card");
  assert.equal(cards[0].title, "Office Mac + Laptop");
  assert.equal(cards[0].shared, true);
  assert.deepEqual(Object.keys(cards[0].rateLimits), ["claude"], "the shared Claude account shows once");
  assert.equal(cards[0].rateLimits.claude.weekly.usagePercent, 18, "the most recently observed reading wins");
  assert.deepEqual(Object.keys(cards[1].rateLimits), ["codex"], "a one-Mac account stays on that Mac's card");
  assert.ok(cards[1].capacity.glm, "capacity stays on its own Mac");

  const second = { name: "Laptop", status: "live", state: {
    rateLimits: { claude: { weeklyAccountCorrelator: "acct2", weekly: win(40, "2026-09-25T12:05:00Z") } },
  } };
  const split = limitCards([mini, second]);
  assert.equal(split.length, 2, "a second subscription is never merged");
  assert.ok(split.every(card => !card.shared));

  const unproven = { name: "Laptop", status: "live", state: {
    rateLimits: { claude: { weekly: win(17, "2026-09-25T12:05:00Z") } },
  } };
  assert.ok(limitCards([mini, unproven]).some(card => card.shared), "missing proof follows one known account");
  assert.equal(limitCards([mini]).length, 1, "one Mac keeps one card");
  console.log("dashboard shared-account limit tests passed");
}
