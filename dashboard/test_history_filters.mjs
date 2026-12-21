// #170: Analytics Tool, Profile and Project choices on the web page.
//
// Runs the page's REAL usage-history script (the contract block and the
// section's script) against a stub section: the document lists its choices,
// and a chosen project's history is read from its own route when chosen.
// Run: node --test dashboard/test_history_filters.mjs
import assert from "node:assert/strict";
import fs from "node:fs";
import test from "node:test";
import vm from "node:vm";

const html = fs.readFileSync(new URL("./index.html", import.meta.url), "utf8");
const contract = html.match(/\/\* history-contract:start \*\/([\s\S]*?)\/\* history-contract:end \*\//)[1];
const script = html.slice(html.indexOf("/* history-contract:end */") + "/* history-contract:end */".length, html.lastIndexOf("</script>"));
const metrics = ["tokens", "input", "cacheRead", "cacheWrite", "output", "calls", "estimatedAPIMicros",
  "subscriptionEquivalentMicros", "actualAPIMicros", "reportedUnknownMicros", "facts", "apiPriceMicros"];
const dayKey = back => new Date(Date.now() - back * 86_400_000).toISOString().slice(0, 10);
const day = (key, tokens) => ({day: key, total: [tokens, tokens, 0, 0, 0, 1, 0, tokens, 0, 0, 1, tokens],
  provider: [[0, tokens, tokens, 0, 0, 0, 1, 0, tokens, 0, 0, 1, tokens]]});
const projects = Array.from({length: 431}, (_, i) => ({key: `project-${String(i).padStart(12, "0")}`, label: `repo-${String(i).padStart(3, "0")}`}));
const history = {schemaVersion: 1, generator: "visualizer.usage-history", metrics, accountingZone: "UTC",
  firstDay: dayKey(273), lastDay: dayKey(0), generatedAt: new Date().toISOString(),
  dimensions: {provider: {series: [{key: "anthropic", label: "Anthropic", slot: 0}]}, tool: {series: []}, model: {series: []},
    billing: {series: []}, machine: {series: []}},
  days: [day(dayKey(2), 1000), day(dayKey(1), 500)], weeks: [], coverage: {state: "complete", reasons: []},
  filterChoices: {tool: [{key: "claudeCode", label: "Claude Code"}], hermes: [], project: projects}};
const chosen = {...history, filterChoices: undefined, days: [day(dayKey(1), 250)]};

function page(filterAnswer) {
  let section, poll;
  const asked = [];
  const make = () => ({hidden: true, clientWidth: 900, html: "", listeners: {},
    set innerHTML(value) { this.html = value; }, get innerHTML() { return this.html; },
    addEventListener(kind, handler) { this.listeners[kind] = handler; },
    querySelector() { const owner = this; return {insertAdjacentHTML(_, value) { owner.html = value + owner.html; }}; }});
  const context = {AbortSignal, Date, Math, JSON, Object, Array, Set, Number, String, Intl, Boolean, encodeURIComponent,
    COST_ESTIMATE_HELP: "help", setTimeout, clearTimeout, setInterval(callback) { poll = callback; },
    window: {addEventListener() {}},
    document: {getElementById: id => id === "usageHistory" ? (section = section || make()) : null, addEventListener() {}},
    fetch: async url => {
      asked.push(url);
      return url === "/api/usage-history" ? {ok: true, status: 200, json: async () => history} : filterAnswer(url);
    }};
  vm.createContext(context);
  vm.runInContext(`${contract}\n${script}`, context);
  return {asked, get section() { return section; }, refresh: () => poll(), choose(kind, value) {
    section.listeners.change({target: {id: `historyFilter-${kind}`, value}});
  }};
}
const settle = () => new Promise(resolve => setTimeout(resolve, 20));

test("every listed project is offered, and a chosen one is read from its own route", async () => {
  const view = page(async () => ({ok: true, status: 200, json: async () => chosen}));
  await settle();
  assert.equal((view.section.innerHTML.match(/<option value="project-/g) || []).length, 431, "past the old 128");
  assert.match(view.section.innerHTML, /<option value="">All projects<\/option>/);
  assert.match(view.section.innerHTML, /2 of 7 days with usage/);
  view.choose("project", "project-000000000430");
  assert.match(view.section.innerHTML, /Reading this choice’s history…/, "no zero while it is read");
  assert.doesNotMatch(view.section.innerHTML, /days with usage/);
  await settle();
  assert.equal(view.asked.at(-1), "/api/usage-history/filter/project/project-000000000430");
  assert.match(view.section.innerHTML, /<option value="project-000000000430" selected>repo-430<\/option>/);
  assert.match(view.section.innerHTML, /1 of 7 days with usage/, "the chosen project alone");
  view.choose("project", "");
  assert.match(view.section.innerHTML, /2 of 7 days with usage/);
  view.choose("project", "project-000000000430");
  await settle();
  assert.equal(view.asked.filter(url => url.includes("/filter/")).length, 1, "a choice read once is kept");
});

test("a choice that cannot be read says so and is not retried in a loop", async () => {
  const view = page(async () => ({ok: false, status: 503}));
  await settle();
  view.choose("tool", "claudeCode");
  await settle();
  assert.match(view.section.innerHTML, /This choice could not be shown\./);
  assert.match(view.section.innerHTML, /history-notice">This choice’s history could not be read \(HTTP 503\)/);
  const reads = view.asked.length;
  await settle();
  assert.equal(view.asked.length, reads);
  view.choose("tool", "");
  assert.doesNotMatch(view.section.innerHTML, /history-notice/);
  assert.match(view.section.innerHTML, /2 of 7 days with usage/);
});

test("a refresh keeps the chosen chart on screen until the choice is read again", async () => {
  let answer = async () => ({ok: true, status: 200, json: async () => chosen});
  const view = page(url => answer(url));
  await settle();
  view.choose("project", "project-000000000007");
  await settle();
  assert.match(view.section.innerHTML, /1 of 7 days with usage/);
  // The next read is slow: until it arrives the last answer stays, never
  // "Reading…" and never a blank chart.
  let release;
  const later = {...chosen, days: [day(dayKey(2), 10), day(dayKey(1), 20), day(dayKey(0), 30)]};
  answer = () => new Promise(resolve => { release = () => resolve({ok: true, status: 200, json: async () => later}); });
  await view.refresh();
  assert.doesNotMatch(view.section.innerHTML, /Reading this choice/);
  assert.match(view.section.innerHTML, /1 of 7 days with usage/, "the last answer, while the new one is read");
  assert.equal(view.asked.filter(url => url.includes("/filter/")).length, 2, "the choice is read again for the new history");
  release();
  await settle();
  assert.match(view.section.innerHTML, /3 of 7 days with usage/, "then the new answer");
});

test("a busy answer asks to try again and keeps the last copy", async () => {
  let answer = async () => ({ok: true, status: 200, json: async () => chosen});
  const view = page(url => answer(url));
  await settle();
  view.choose("project", "project-000000000007");
  await settle();
  answer = async () => ({ok: false, status: 503, json: async () => ({error: "filter detail busy"})});
  await view.refresh();
  await settle();
  assert.match(view.section.innerHTML, /history-notice">The app is reading another Analytics choice right now\. Choose this one again in a moment/);
  assert.match(view.section.innerHTML, /Its last copy is shown\./);
  assert.match(view.section.innerHTML, /1 of 7 days with usage/, "the last copy, not a blank chart");
  // A first choice that is busy says the same, with nothing to show yet.
  view.choose("project", "project-000000000008");
  await settle();
  assert.match(view.section.innerHTML, /This choice could not be shown\./);
  assert.match(view.section.innerHTML, /Choose this one again in a moment/);
});
