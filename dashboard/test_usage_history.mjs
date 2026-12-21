// s127: the web dashboard's "Usage history" chart contract.
//
// Runs the page's REAL history contract block (history-contract:start/end) in
// a VM — no copied rules — over a small document shaped exactly like the app's
// UsageHistoryDocument. Run: node dashboard/test_usage_history.mjs
import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";

const html = fs.readFileSync(new URL("./index.html", import.meta.url), "utf8");
const match = html.match(/\/\* history-contract:start \*\/([\s\S]*?)\/\* history-contract:end \*\//);
assert.ok(match, "the usage-history contract must stay delimited so it is directly executable");
const h = vm.runInThisContext(`(() => {
${match[1]}
return { HISTORY_API, HISTORY_DEFAULT_METRIC, HISTORY_PALETTE, HISTORY_OTHER_COLOR, HISTORY_METRICS, historyWeekKey, historyWeekStart,
  historyWeekMonth, historyBuckets, historySeries, historyStacks, historyMetricValue, historyRange,
  historyAutoGrain, historyNiceScale, historyFormat, historyCoverageText, historyAddDays,
  historyMetricEstimate, historyMetricAvailable, historyToday, historyIsSingleDay, historyBreakdown,
  HISTORY_RANGE_ORDER, HISTORY_RANGE_LABELS, HISTORY_DEFAULT_RANGE, historyMachineKey, historyForMachine, historyForFilters,
  historyFilterChoices, historyFilterPath, historyFilterPending,
  historyHourly, historyHourlyNote, historyHourTitle, historyHourLabel, HISTORY_UNPLACED_LABEL, historyWeekOnlyTotal };
})()`);

// Owner 2026-10-04: no methodology / data-quality text under the chart.
assert.doesNotMatch(html, /history-notes|excluded from priced totals|Estimated from local logs/,
  "the analytics panel shows chart, legend and table only — no notes text");

// --- 1. The route and the page wiring --------------------------------------
assert.equal(h.HISTORY_API, "/api/usage-history", "the chart reads only its own route");
assert.ok(html.includes('<section class="history" id="usageHistory" aria-label="Usage history" hidden></section>'));
assert.ok(!/cdn|https?:\/\//i.test(match[1]), "the chart loads nothing from another origin");

// --- 2. Calendar math (ISO weeks in UTC; day keys are already New York days) --
assert.equal(h.historyWeekKey("2026-09-24"), "2026-W39");
assert.equal(h.historyWeekKey("2026-01-01"), "2026-W01");
assert.equal(h.historyWeekKey("2026-12-31"), "2026-W53", "2026 has 53 ISO weeks");
assert.equal(h.historyWeekKey("2027-01-03"), "2026-W53");
assert.equal(h.historyWeekKey("2027-01-04"), "2027-W01");
assert.equal(h.historyWeekStart("2026-W39"), "2026-09-21");
assert.equal(h.historyWeekStart("2026-W01"), "2025-12-29");
assert.equal(h.historyWeekMonth("2026-W27"), "2026-07", "Jun 29 – Jul 5 belongs to its Thursday's month");
assert.equal(h.historyWeekMonth("2026-W22"), "2026-05", "May 25 – 31");
assert.equal(h.historyAddDays("2026-03-07", 2), "2026-03-09", "a DST weekend is still two days");

// --- 3. A document shaped like UsageHistoryDocument --------------------------
const metrics = ["tokens", "input", "cacheRead", "cacheWrite", "output", "calls",
  "estimatedAPIMicros", "subscriptionEquivalentMicros", "actualAPIMicros", "reportedUnknownMicros", "facts", "apiPriceMicros",
  "payPerUseMicros", "payPerUseEstimatedMicros"];
// apiPriceMicros is Core's per-fact best figure (actual, else estimated, else
// subscription equivalent); the fixture states it the way Core would.
// ppu / ppuEst are Core's pay-per-use columns: money on meteredAPI facts only
// (actual, else estimate) and the estimated share of it.
const vec = (tokens, { est = 0, sub = 0, actual = 0, reported = 0, calls = 0, price, ppu = 0, ppuEst = 0 } = {}) =>
  [tokens, 0, 0, 0, 0, calls, est, sub, actual, reported, 1, price ?? (actual || est || sub), ppu, ppuEst];
const doc = {
  schemaVersion: 1, generator: "visualizer.usage-history", metrics,
  firstDay: "2026-09-14", lastDay: "2026-09-24",
  dimensions: {
    provider: { series: [
      { key: "anthropic", label: "Anthropic", slot: 0 },
      { key: "openai", label: "OpenAI", slot: 4 },
      { key: "other", label: "Other", slot: -1 },
    ] },
    tool: { series: [{ key: "claudeCode", label: "Claude Code", slot: 0 }, { key: "codexCLI", label: "Codex CLI", slot: 4 }] },
  },
  days: [
    { day: "2026-09-14", total: vec(100, { sub: 2_000_000 }), provider: [[0, ...vec(100, { sub: 2_000_000 })]], tool: [[0, ...vec(100)]] },
    // One fact on this day carries BOTH an actual 250_000 and an estimate
    // 500_000: Core's per-fact figure counts the actual once, not both.
    // The 1_000_000 estimate is a pay-per-use route that recorded no bill
    // (Hermes' own estimate): it IS pay-per-use spend, labelled estimated.
    { day: "2026-09-22", total: vec(300, { est: 1_500_000, actual: 250_000, price: 1_250_000, ppu: 1_250_000, ppuEst: 1_000_000 }),
      provider: [[0, ...vec(200, { est: 1_000_000, ppu: 1_000_000, ppuEst: 1_000_000 })],
        [1, ...vec(90, { est: 500_000, actual: 250_000, price: 250_000, ppu: 250_000 })], [2, ...vec(10)]],
      tool: [[0, ...vec(200)], [1, ...vec(100)]] },
    { day: "2026-09-24", total: vec(50, { reported: 3_000_000 }), provider: [[1, ...vec(50, { reported: 3_000_000 })]], tool: [[1, ...vec(50)]] },
  ],
  weeks: [
    { week: "2026-W36", weekOnly: true, start: "2026-08-31", total: vec(7000, { sub: 9_000_000 }),
      provider: [[0, ...vec(7000, { sub: 9_000_000 })]], tool: [[0, ...vec(7000)]] },
  ],
  coverage: { state: "partial", reasons: ["some_weeks_exist_only_as_weekly_totals", "calls_not_recorded_by_every_source", "made_up_reason"] },
};

// The keyed filter documents keep machine identity even if a tool/profile
// exists on only one Mac. Marginal provider/tool totals are never intersected.
const localOnly = {...doc, days: [doc.days[0]], weeks: [], localMachineKey: "desk",
  dimensions: {...doc.dimensions, machine: {series: [{key: "desk", label: "This Mac"}]}},
  machines: {desk: {days: [doc.days[0]], weeks: []}}};
const filters = {...doc, filters: {tool: {hermes: {label: "Hermes", document: localOnly}},
  hermes: {"scope-example": {label: "Example", document: localOnly}}, project: {}}};
assert.equal(h.historyForFilters(filters, "hermes", null), localOnly);
assert.equal(h.historyForFilters(filters, "hermes", "scope-example"), localOnly);
assert.deepEqual(h.historyForFilters(filters, "claudeCode", "scope-example").days, []);
assert.deepEqual(h.historyForFilters(filters, null, "missing").days, []);
assert.deepEqual(h.historyForMachine(h.historyForFilters(filters, "hermes", "scope-example"), "peer").days, []);
assert.ok(html.includes('filterMenu("tool", "Tool"') && html.includes('filterMenu("profile", "Profile"'));

// #170: the document lists its choices; each choice's history is read from
// its own route when chosen, never embedded. Every listed choice is offered.
const listed = {...doc, filterChoices: {
  tool: [{key: "hermes", label: "Hermes"}, {key: "claudeCode", label: "Claude Code"}],
  hermes: [{key: "scope-example", label: "Example", archived: false}],
  project: Array.from({length: 431}, (_, i) => ({key: `project-${String(i).padStart(12, "0")}`, label: `repo-${String(i).padStart(3, "0")}`}))}};
assert.equal(h.historyFilterChoices(listed, "project").length, 431, "every listed project is a choice, past the old 128");
assert.deepEqual(h.historyFilterChoices(listed, "tool").map(item => item.label), ["Claude Code", "Hermes"], "by label");
assert.deepEqual(h.historyFilterChoices(listed, "profile").map(item => item.key), ["scope-example"], "profiles are the hermes list");
assert.deepEqual(h.historyFilterChoices(filters, "profile").map(item => item.label), ["Example"], "older embedded documents still list");
assert.equal(h.historyFilterPath(null, null, null), null);
assert.equal(h.historyFilterPath("claudeCode", "scope-example", null), null, "a profile with another tool is empty by rule");
assert.equal(h.historyFilterPath("hermes", "scope-example", "project-a"), "/api/usage-history/filter/tool/hermes/profile/scope-example/project/project-a");
const projectPath = h.historyFilterPath(null, null, "project-000000000430");
assert.equal(h.historyFilterPending(listed, null, null, "project-000000000430", {}), true, "unread: pending, not zero");
assert.deepEqual(h.historyForFilters(listed, null, null, "project-000000000430", {}).days, [], "never another choice's numbers");
assert.equal(h.historyFilterPending(listed, null, null, "project-000000000430", {[projectPath]: localOnly}), false);
assert.equal(h.historyForFilters(listed, null, null, "project-000000000430", {[projectPath]: localOnly}), localOnly);
assert.equal(h.historyFilterPending(listed, "claudeCode", "scope-example", null, {}), false, "empty by rule needs no read");
assert.deepEqual(h.historyForFilters(listed, "claudeCode", "scope-example", null, {}).days, []);
assert.equal(h.historyFilterPending(filters, "hermes", null, null, {}), false, "an older document never reads on demand");
assert.ok(html.includes('filterMenu("project", "Project"'), "the web page has a Project menu like the app");

// --- 4. Metrics read by NAME, money in dollars, kinds never silently merged --
assert.equal(h.historyMetricValue(doc, doc.days[1].total, "tokens"), 300);
assert.equal(h.HISTORY_DEFAULT_METRIC, "total", "Total at API prices is the default metric");
assert.equal(h.HISTORY_METRICS.total.label, "Total at API prices");
assert.deepEqual(h.HISTORY_METRICS.total.fields, ["apiPriceMicros"],
  "the total reads Core's per-fact figure and never re-adds the separate kind columns");
assert.equal(h.historyMetricValue(doc, doc.days[1].total, "total"), 1.25, "a fact with actual + estimate counts once");
assert.equal(h.historyMetricValue(doc, doc.days[0].total, "total"), 2, "a subscription-only fact counts its API equivalent");
// s127 (owner): "API spend" is pay-per-use — money on meteredAPI facts, the
// billed amount where recorded, else the estimate. It read "actual only"
// before and showed nothing for DeepSeek / Nous Portal, whose facts carry
// Hermes' estimate and never an actual.
assert.deepEqual(h.HISTORY_METRICS.spend.fields, ["payPerUseMicros"], "pay-per-use reads Core's per-fact metered column");
assert.equal(h.historyMetricValue(doc, doc.days[1].total, "spend"), 1.25, "actual 0.25 + an estimate-only metered 1.00");
assert.equal(h.historyMetricEstimate(doc, doc.days[1].total, "spend"), 1, "and states its estimated share");
assert.equal(h.historyMetricValue(doc, doc.days[1].provider[1].slice(1), "spend"), 0.25,
  "a metered fact with an actual counts its actual, never actual + estimate");
assert.equal(h.historyMetricValue(doc, doc.days[0].total, "spend"), 0, "a subscription equivalent is never pay-per-use spend");
assert.equal(h.historyMetricEstimate(doc, doc.days[1].total, "tokens"), 0, "a metric without an estimate column has none");
assert.ok(h.historyMetricAvailable(doc, "spend"));
assert.ok(!h.historyMetricAvailable({ ...doc, metrics: metrics.slice(0, 12) }, "spend"),
  "an older history file without the column is recognised, not read as zero spend");
assert.equal(h.historyMetricValue(doc, doc.days[2].total, "reported"), 3, "source-reported cost stays its own metric");
assert.equal(h.historyMetricValue(doc, doc.days[2].total, "total"), 0, "and is never counted at API prices");
assert.equal(h.HISTORY_METRICS.spend.label, "API spend (pay-per-use)");
assert.ok(!/actual only/i.test(JSON.stringify(h.HISTORY_METRICS)), "no metric claims to be actual-only any more");
const reordered = { ...doc, metrics: [...metrics].reverse() };
assert.equal(h.historyMetricValue(reordered, [...doc.days[1].total].reverse(), "tokens"), 300,
  "a producer that reorders its metric vector cannot mislabel a bar");

// --- 5. Ranges and buckets ----------------------------------------------------
assert.deepEqual(h.historyRange(doc, "all"), { start: "2026-08-31", end: "2026-09-24" },
  "All starts at the earliest week-only week, not only at the first day fact");
// s127 (owner): calendar presets, counted from TODAY's accounting day.
assert.deepEqual([...h.HISTORY_RANGE_ORDER], ["today", "yesterday", "7d", "30d", "90d", "month", "lastMonth", "3months", "all"]);
assert.deepEqual(h.HISTORY_RANGE_ORDER.map(key => h.HISTORY_RANGE_LABELS[key]),
  ["Today", "Yesterday", "7 days", "30 days", "90 days", "This month", "Last month", "Last 3 months", "All time"]);
// Owner 2026-10-04: both a rolling 90 days and three calendar months.
assert.deepEqual(h.historyRange(doc, "90d", "2026-10-04"), { start: "2026-07-07", end: "2026-10-04" });
assert.deepEqual(h.historyRange(doc, "3months", "2026-10-04"), { start: "2026-08-01", end: "2026-10-04" });
assert.deepEqual(h.historyRange(doc, "3months", "2026-03-31"), { start: "2026-01-01", end: "2026-03-31" });
assert.deepEqual(h.historyRange(doc, "3months", "2026-02-10"), { start: "2025-12-01", end: "2026-02-10" }, "across a year");
assert.equal(h.HISTORY_DEFAULT_RANGE, "7d", "a short window is the default, not the whole history");
assert.deepEqual(h.historyRange(doc, "today"), { start: "2026-09-24", end: "2026-09-24" }, "no today → the document's last day");
assert.deepEqual(h.historyRange(doc, "today", "2026-09-25"), { start: "2026-09-25", end: "2026-09-25" });
assert.deepEqual(h.historyRange(doc, "yesterday", "2026-09-24"), { start: "2026-09-23", end: "2026-09-23" });
assert.deepEqual(h.historyRange(doc, "7d", "2026-09-24"), { start: "2026-09-18", end: "2026-09-24" });
assert.deepEqual(h.historyRange(doc, "30d", "2026-09-24"), { start: "2026-08-26", end: "2026-09-24" });
assert.deepEqual(h.historyRange(doc, "month", "2026-09-24"), { start: "2026-09-01", end: "2026-09-24" });
assert.deepEqual(h.historyRange(doc, "lastMonth", "2026-09-24"), { start: "2026-08-01", end: "2026-08-31" });
assert.deepEqual(h.historyRange(doc, "lastMonth", "2026-03-10"), { start: "2026-02-01", end: "2026-02-28" });
assert.deepEqual(h.historyRange(doc, "lastMonth", "2027-01-05"), { start: "2026-12-01", end: "2026-12-31" }, "across a year");
assert.deepEqual(h.historyRange(doc, "yesterday", "2026-03-01"), { start: "2026-02-28", end: "2026-02-28" });
assert.deepEqual(h.historyRange(doc, "all", "2026-09-26"), { start: "2026-08-31", end: "2026-09-26" },
  "All time runs to today even when the document was written a day earlier");
assert.ok(h.historyIsSingleDay(h.historyRange(doc, "today")) && h.historyIsSingleDay(h.historyRange(doc, "yesterday")));
assert.ok(!h.historyIsSingleDay(h.historyRange(doc, "7d")));
// The same instant belongs to different days in a document's recorded zone
// and in the browser. Missing zones follow the browser, not a fixed default.
const midnightProbe = Date.UTC(2026, 8, 25, 2, 30);
const originalZone = process.env.TZ;
try {
  process.env.TZ = "UTC";
  assert.equal(h.historyToday({...doc, accountingZone: "America/New_York"}, midnightProbe), "2026-09-24");
  assert.equal(h.historyToday(doc, midnightProbe), "2026-09-25");
  assert.equal(h.historyToday({...doc, accountingZone: "Not/AZone"}, midnightProbe), "2026-09-24",
    "an unknown zone falls back to the document's last day");
  process.env.TZ = "America/Los_Angeles";
  assert.equal(h.historyToday(doc, midnightProbe), "2026-09-24", "legacy docs follow the browser's configured zone");
} finally {
  if (originalZone === undefined) delete process.env.TZ;
  else process.env.TZ = originalZone;
}

// A one-day range: one bucket (round 3: drawn hour by hour, see the end); its
// breakdown, largest first with shares, names the day's usage with no hour.
assert.equal(h.historyBuckets(doc, "yesterday", "day", "2026-09-23").buckets.length, 1);
const oneStack = h.historyStacks(doc, h.historyBuckets(doc, "today", "day", "2026-09-22").buckets, "provider", "spend", new Set())[0];
assert.equal(oneStack.total, 1.25);
assert.equal(oneStack.estimated, 1, "a stack carries its estimated share");
const breakdown = h.historyBreakdown(oneStack);
assert.deepEqual(breakdown.map(row => row.key), ["anthropic", "openai"], "largest first");
assert.deepEqual(breakdown.map(row => row.share), [0.8, 0.2]);
assert.deepEqual(breakdown.map(row => row.estimated), [1, 0], "each row knows whether it is estimated");
assert.deepEqual(h.historyBreakdown({ segments: [], total: 0 }), [], "an empty day has no rows");

const daily = h.historyBuckets(doc, "all", "day");
assert.equal(daily.buckets.length, 25, "every day in range is a column, including quiet ones");
assert.equal(daily.excludedWeeks, 1, "a week-only total is never spread across days");
assert.equal(daily.buckets.reduce((sum, b) => sum + (b.total ? b.total[0] : 0), 0), 450);
assert.ok(daily.buckets.every(b => !b.weekOnly));
// Owner 2026-10-04: Day read $25.8K while Week/Month read $54.2K. The Day
// headline adds the undrawn week-only totals, so all three grains agree.
{
  const sum = (grain) => h.historyStacks(doc, h.historyBuckets(doc, "all", grain).buckets, "provider", "total", new Set())
    .reduce((acc, stack) => acc + stack.total, 0);
  const extra = h.historyWeekOnlyTotal(doc, "all", undefined, "provider", "total", new Set());
  assert.equal(extra.total, 9, "the week-only total a Day view leaves out");
  assert.equal(sum("day") + extra.total, sum("week"), "Day headline (columns + week-only) equals Week");
  assert.equal(sum("week"), sum("month"), "and Month");
  assert.equal(h.historyWeekOnlyTotal(doc, "all", undefined, "provider", "total", new Set(["anthropic"])).total, 0,
    "a hidden series stays out of the headline too");
}

const weekly = h.historyBuckets(doc, "all", "week");
assert.deepEqual(weekly.buckets.map(b => b.key), ["2026-W36", "2026-W37", "2026-W38", "2026-W39"]);
assert.equal(weekly.excludedWeeks, 0);
assert.ok(weekly.buckets[0].weekOnly, "the week-only week is flagged");
assert.equal(weekly.buckets[0].total[0], 7000);
assert.equal(weekly.buckets[3].total[0], 350, "W39 sums its two day entries");

const monthly = h.historyBuckets(doc, "all", "month");
assert.deepEqual(monthly.buckets.map(b => b.key), ["2026-08", "2026-09"]);
assert.equal(monthly.buckets[1].total[0], 7450, "W36 (Thursday Sep 3) folds into September");

// --- 6. Series colors: by entity (slot), never by rank; Other is neutral ----
const series = h.historySeries(doc, "provider");
assert.deepEqual(series.map(s => s.color), [h.HISTORY_PALETTE[0], h.HISTORY_PALETTE[4], h.HISTORY_OTHER_COLOR]);
const stacks = h.historyStacks(doc, weekly.buckets, "provider", "tokens", new Set());
const hidden = h.historyStacks(doc, weekly.buckets, "provider", "tokens", new Set(["anthropic"]));
assert.equal(stacks[3].total, 350);
assert.equal(hidden[3].total, 150, "a hidden series leaves the stack and its total");
assert.equal(hidden[3].segments.find(s => s.key === "openai").color, h.HISTORY_PALETTE[4],
  "hiding a series never repaints the survivors");
assert.ok(stacks[0].segments.every(s => s.weekOnly), "week-only parts are their own (hatched) segments");
assert.ok(stacks[0].segments.every(s => !s.approximate), "a weekly total is not approximate unless Core says so");
// s127: Core names, per dimension, the series whose weekly part is an
// approximate (corrected) Claude Code archive total.
const roughDoc = { ...doc, weeks: [{ ...doc.weeks[0], approximate: { provider: [0] } }] };
const roughWeekly = h.historyBuckets(roughDoc, "all", "week");
const roughStacks = h.historyStacks(roughDoc, roughWeekly.buckets, "provider", "tokens", new Set());
assert.ok(roughStacks[0].segments.every(s => s.approximate), "the flagged series' weekly part is approximate");
assert.ok(roughStacks[3].segments.every(s => !s.approximate), "day parts never are");
assert.ok(h.historyCoverageText({ coverage: { state: "partial", reasons: ["some_weekly_totals_are_approximate"] } })
  .join(" ").includes("approximate"), "the coverage note names approximate weekly totals");

// --- 7. The palette never borrows a status hue or the fuchsia chrome --------
const rootBlock = html.match(/:root \{([\s\S]*?)\n\}/)[1];
const reserved = ["--blue", "--cyan", "--green", "--yellow", "--orange", "--red", "--gold", "--chrome"]
  .map(name => rootBlock.match(new RegExp(`${name}: (#[0-9a-f]{6})`, "i"))[1].toLowerCase());
assert.equal(reserved.length, 8);
const rgb = hex => [1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16));
const distance = (a, b) => Math.hypot(...rgb(a).map((v, i) => v - rgb(b)[i]));
for (const color of [...h.HISTORY_PALETTE, h.HISTORY_OTHER_COLOR]) {
  for (const status of reserved) {
    assert.ok(distance(color, status) > 60, `${color} must stay clear of the reserved hue ${status}`);
  }
}
assert.equal(new Set(h.HISTORY_PALETTE).size, 7, "seven distinct validated series hues");

// --- 8. Axis, formatting, coverage copy ---------------------------------------
assert.deepEqual(h.historyNiceScale(350), { max: 400, ticks: [0, 100, 200, 300, 400] });
assert.deepEqual(h.historyNiceScale(0).ticks, [0, 0.25, 0.5, 0.75, 1], "an empty view still draws an axis");
assert.equal(h.historyFormat("tokens", 1_250_000), "1.3M");
assert.equal(h.historyFormat("total", 12.5), "$12.50");
assert.equal(h.historyFormat("spend", 1500), "$1.5K");
assert.equal(h.historyFormat("spend", 0.004), "<$0.01", "a real sub-cent amount never reads as $0.00");
assert.equal(h.historyFormat("spend", 0), "$0.00");
assert.equal(h.historyAutoGrain(30), "day");
assert.equal(h.historyAutoGrain(200), "week");
assert.equal(h.historyAutoGrain(1000), "month");
assert.equal(h.historyCoverageText(doc).length, 2, "known reasons are explained; an unknown token is not echoed raw");

console.log("dashboard usage history tests passed");

// --- s131: the history follows the machine tab ------------------------------
{
  const doc = {
    lastDay: "2026-09-25",
    dimensions: {machine: {series: [{key: "m-peer", label: "Example Mac"}, {key: "m-local", label: "This Mac"}]}},
    days: [{day: "2026-09-24", total: [1]}, {day: "2026-09-25", total: [2]}],
    weeks: [{week: "2026-W30", total: [3]}],
    machines: {
      "m-local": {days: [{day: "2026-09-25", total: [2]}], weeks: []},
      "m-peer": {days: [{day: "2026-09-24", total: [1]}], weeks: [{week: "2026-W30", total: [3]}]},
    },
  };
  assert.equal(h.historyForMachine(doc, null), doc, "All machines shows the whole document");
  assert.equal(h.historyMachineKey(doc, {name: "Example office Mac", origin: "local"}), "m-local", "the local tab is This Mac");
  assert.equal(h.historyMachineKey(doc, {name: "Example Mac", origin: "peer"}), "m-peer", "a peer matches by name");
  assert.equal(h.historyMachineKey(doc, {name: "Renamed", origin: "peer"}), "m-peer", "or is the only other machine");
  const peer = h.historyForMachine(doc, {name: "Example Mac", origin: "peer"});
  assert.deepEqual(peer.days.map(d => d.day), ["2026-09-24"], "one Mac shows only its own days");
  assert.deepEqual(peer.weeks.map(w => w.week), ["2026-W30"], "and its own week-only totals");
  assert.equal(doc.days.length, 2, "the fetched document is never mutated");
  const old = {...doc, machines: undefined};
  assert.equal(h.historyForMachine(old, {name: "Example Mac", origin: "peer"}).days.length, 0,
    "without per-machine data a Mac shows nothing, never another Mac's numbers");
  const single = {...doc, dimensions: {machine: {series: [{key: "m-local", label: "This Mac"}]}}, machines: undefined};
  assert.equal(h.historyForMachine(single, {name: "Desk", origin: "local"}), single, "a one-machine document is that machine");
  console.log("usage history machine-tab tests passed");
}

// --- Round 3: Today and Yesterday keep the same chart, 24 hourly columns -----
{
  // Claude Code keeps one total per day; OpenCode (DeepSeek) records each
  // message's time: 120 tokens at 09:00 and 80 at 14:00 on Sep 22. The file
  // was written at 17:30 accounting time.
  const doc = {
    schemaVersion: 1, generator: "visualizer.usage-history", metrics, accountingZone: "America/New_York",
    generatedAt: "2026-09-22T21:30:00Z", firstDay: "2026-09-20", lastDay: "2026-09-22",
    dimensions: {
      provider: {series: [{key: "anthropic", label: "Anthropic", slot: 0}, {key: "deepseek", label: "DeepSeek", slot: 1}]},
      tool: {series: [{key: "claudeCode", label: "Claude Code", slot: 0}, {key: "opencode", label: "OpenCode", slot: 1}]},
    },
    days: [
      {day: "2026-09-21", total: vec(40), provider: [[0, ...vec(40)]], tool: [[0, ...vec(40)]]},
      {day: "2026-09-22", total: vec(500), provider: [[0, ...vec(300)], [1, ...vec(200)]], tool: [[0, ...vec(300)], [1, ...vec(200)]]},
    ],
    weeks: [],
    hours: {
      days: ["2026-09-21", "2026-09-22"],
      tools: [{key: "opencode", label: "OpenCode"}],
      entries: [
        {hour: "2026-09-22T09", total: vec(120), provider: [[1, ...vec(120)]], tool: [[1, ...vec(120)]]},
        {hour: "2026-09-22T14", total: vec(80), provider: [[1, ...vec(80)]], tool: [[1, ...vec(80)]]},
      ],
    },
  };
  const day = (key, d = doc) => h.historyBuckets(d, "today", "day", key).buckets[0];
  const hourly = h.historyHourly(doc, "2026-09-22", day("2026-09-22"), "provider", "tokens", new Set());
  assert.equal(hourly.stacks.length, 24, "the same chart: 24 hourly columns");
  assert.deepEqual(hourly.stacks.map(stack => stack.total).filter(total => total > 0), [120, 80]);
  assert.equal(hourly.stacks[9].bucket.label, "09:00");
  assert.equal(h.historyHourTitle(hourly.stacks[9].bucket.key), "Sep 22 · 09:00–10:00", "the tooltip names the hour");
  assert.equal(h.historyHourTitle("2026-09-22T23"), "Sep 22 · 23:00–00:00");
  assert.deepEqual(hourly.stacks[9].segments.map(segment => segment.key), ["deepseek"], "stacked by the grouping");
  assert.equal(hourly.stacks[17].bucket.pending, false, "17:00 was read (file written 17:30)");
  assert.equal(hourly.stacks[18].bucket.pending, true, "18:00 is not read yet — never a zero");
  assert.equal(hourly.detail.chartUnavailable, null);
  assert.equal(hourly.detail.unplaced.bucket.label, h.HISTORY_UNPLACED_LABEL);
  assert.deepEqual(hourly.detail.unplaced.segments.map(segment => [segment.key, segment.value]), [["anthropic", 300]],
    "what has no hour is day minus its hours, per series");
  assert.equal(hourly.stacks.reduce((sum, stack) => sum + stack.total, 0) + hourly.detail.unplaced.total, 500,
    "hours plus the unplaced row add up to the day");
  assert.deepEqual(hourly.detail.notByHour.map(row => [row.label, row.value]), [["Claude Code", 300]]);
  assert.equal(h.historyHourlyNote(hourly.detail, "tokens"),
    'Not by the hour: Claude Code 300. These tools keep one total per day, not the time of each call (only OpenCode records it); their usage is in the day\'s total and the table\'s "Hour not recorded" row.');

  const claudeOnly = h.historyHourly(doc, "2026-09-21", day("2026-09-21"), "provider", "tokens", new Set());
  assert.deepEqual(claudeOnly.stacks, [], "no empty hourly chart that reads as zero");
  assert.equal(claudeOnly.detail.chartUnavailable,
    "No hourly bars for Sep 21: all of this day's tokens comes from tools that keep one total per day, not the time of each call.");
  const quiet = h.historyHourly({...doc, days: []}, "2026-09-21", day("2026-09-21", {...doc, days: []}), "provider", "tokens", new Set());
  assert.equal(quiet.detail.chartUnavailable, "No tokens recorded on this day.");
  const uncovered = h.historyHourly(doc, "2026-09-20", day("2026-09-20"), "provider", "tokens", new Set());
  assert.equal(uncovered.detail.chartUnavailable,
    "Hourly detail for Sep 20 is unavailable: the history file has hours for Sep 21 and Sep 22 only. It catches up at Visualizer's next history rebuild.");
  const old = {...doc, hours: undefined};
  const predates = h.historyHourly(old, "2026-09-22", day("2026-09-22", old), "provider", "tokens", new Set());
  assert.equal(predates.detail.chartUnavailable,
    "Hourly detail is unavailable: this history file predates it. It fills in after Visualizer's next history rebuild.");
  assert.equal(predates.detail.unplaced.total, 500, "then the whole day is unplaced, never dropped");

  // One Mac's hours come from its own slice.
  const sliced = {...doc, dimensions: {...doc.dimensions, machine: {series: [{key: "m-local", label: "This Mac"}, {key: "m-peer", label: "Peer"}]}},
    machines: {"m-local": {days: doc.days, weeks: [], hours: doc.hours.entries}, "m-peer": {days: [], weeks: [], hours: []}}};
  assert.equal(h.historyForMachine(sliced, {name: "Peer", origin: "peer"}).hours.entries.length, 0);
  assert.equal(h.historyForMachine(sliced, {name: "Desk", origin: "local"}).hours.entries.length, 2);

  // The page draws the hourly columns for Today/Yesterday, says why when it
  // cannot, and keeps the table with the unplaced row.
  assert.match(html, /historyHourly\(doc, rangeWindow\.start, built\.buckets\[0\]/);
  assert.match(html, /hourly && hourly\.detail\.chartUnavailable/);
  assert.match(html, /tableStacks = hourly \? stacks\.concat\(\[hourly\.detail\.unplaced\]\) : stacks/);
  assert.doesNotMatch(html, /breakdownHTML/, "no separate one-day view any more");

  // Round 4: Claude Code / Codex CLI / Hermes are recorded by hour since a
  // known hour; the note and the "no bars" reason say since when.
  const recorded = {...doc, hours: {...doc.hours, recordedSince: "2026-09-21T19"}};
  const since = h.historyHourly(recorded, "2026-09-22", day("2026-09-22", recorded), "provider", "tokens", new Set());
  assert.equal(since.detail.recordedSince, "Sep 21, 19:00");
  assert.equal(h.historyHourlyNote(since.detail, "tokens"),
    'Not by the hour: Claude Code 300. Hours are recorded since Sep 21, 19:00; usage before that, and totals kept by day only, are in the day\'s total and the table\'s "Hour not recorded" row.');
  const before = h.historyHourly(recorded, "2026-09-21", day("2026-09-21", recorded), "provider", "tokens", new Set());
  assert.equal(before.detail.chartUnavailable,
    "No hourly bars for Sep 21: hours are recorded since Sep 21, 19:00, and none of this day's tokens has one.");
  console.log("usage history hourly tests passed");
}
