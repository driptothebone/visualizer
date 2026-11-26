// Round 2 (owner, 2026-10-01): the web dashboard lists providers in the order
// saved in the app (Settings › Display › Provider order). It arrives in the
// local Mac's own state as `providerOrder`; no new route.
//
// Runs the page's REAL provider and history contract blocks in a VM — no
// copied rules. Run: node dashboard/test_provider_order.mjs
import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";

const html = fs.readFileSync(new URL("./index.html", import.meta.url), "utf8");
const block = name => {
  const match = html.match(new RegExp(`/\\* ${name}:start \\*/([\\s\\S]*?)/\\* ${name}:end \\*/`));
  assert.ok(match, `${name} must stay delimited so it is directly executable`);
  return match[1];
};

const page = vm.runInThisContext(`(() => {
let payload = null;
${block("formatting-contract")}
${block("provider-contract")}
return { setPayload: value => { payload = value; }, savedProviderOrder, providerRank, providerRoster, quotaProviders,
  PROVIDER_ORDER, QUOTA_PROVIDERS, PROVIDER_ORDER_DEFAULT };
})()`);

const local = (state) => ({ name: "This Mac", origin: "local", status: "live", state });
const peer = (state) => ({ name: "Other Mac", origin: "peer", status: "live", state });
const roster = { sessions: [
  { id: "a", provider: "opencode" }, { id: "b", provider: "hermes" },
  { id: "c", provider: "codex" }, { id: "d", provider: "claude" },
] };

// 1. The default is today's order, untouched: no order, the default order and a
//    malformed order all give the old constants and ranks.
assert.deepEqual(page.PROVIDER_ORDER, ["claude", "codex", "hermes", "opencode"]);
assert.deepEqual(page.QUOTA_PROVIDERS, ["claude", "codex", "glm", "kimi"]);
assert.deepEqual(page.PROVIDER_ORDER_DEFAULT, ["claude", "codex", "otherPlans", "hermes", "opencode"],
  "the web default mirrors the app's ProviderOrder.standard");
for (const order of [undefined, ["claude", "codex", "otherPlans", "hermes", "opencode"],
  ["codex", "not-a-provider"], ["codex", "codex"], "codex,claude", []]) {
  page.setPayload({ machines: [local({ ...roster, providerOrder: order })] });
  assert.equal(page.savedProviderOrder(), null, `no custom order for ${JSON.stringify(order)}`);
  assert.deepEqual(page.providerRoster(local(roster)), ["claude", "codex", "hermes", "opencode"]);
  assert.deepEqual(page.quotaProviders(), ["claude", "codex", "glm", "kimi"]);
  assert.equal(page.providerRank("glm"), 4, "unchanged default rank");
}
page.setPayload(null);
assert.equal(page.savedProviderOrder(), null, "no payload yet");

// 2. A saved order moves every list: session lanes, the provider dropdown and
//    weekly rows (providerRank), and the limits (quotaProviders). GLM and Kimi
//    move together as "Other plans".
const custom = ["opencode", "hermes", "otherPlans", "codex", "claude"];
page.setPayload({ machines: [local({ ...roster, providerOrder: custom })] });
assert.deepEqual(page.savedProviderOrder(), custom);
assert.deepEqual(page.providerRoster(local(roster)), ["opencode", "hermes", "codex", "claude"]);
assert.deepEqual(page.quotaProviders(), ["glm", "kimi", "codex", "claude"]);
assert.ok(page.providerRank("codex") < page.providerRank("claude"), "Codex above Claude");

page.setPayload({ machines: [local({ ...roster, providerOrder: ["codex", "claude", "otherPlans", "hermes", "opencode"] })] });
assert.deepEqual(page.providerRoster(local(roster)), ["codex", "claude", "hermes", "opencode"],
  "the owner's example: Codex over Claude");
assert.deepEqual(page.quotaProviders(), ["codex", "claude", "glm", "kimi"]);

// 3. Only THIS Mac's order counts; a peer's export never reorders the page.
page.setPayload({ machines: [peer({ ...roster, providerOrder: custom }), local(roster)] });
assert.equal(page.savedProviderOrder(), null, "a peer's providerOrder is ignored");

// 4. The page wires the order into every provider list (source contract).
for (const needle of [
  "const listed = quotaProviders().filter(provider => provider in card.rateLimits);",
  "const above = savedProviderOrder() ? listed.filter(provider => providerRank(provider) < providerRank(\"glm\")) : listed;",
  "${above.map(quotaHTML).join(\"\")}${renderCapacity(object(card.capacity))}${renderNousUsageWindow(card.nousUsageWindow, card.nousStatus)}${below.map(quotaHTML).join(\"\")}",
  "for (const provider of quotaProviders())",
  "if (savedProviderOrder()) keys.sort(",
  "const order = typeof savedProviderOrder === \"function\" ? savedProviderOrder() : null;",
  "historyStacks(doc, built.buckets, state.dimension, state.metric, state.hidden, order)",
  "historySeries(doc, state.dimension, order)",
  'document.dispatchEvent(new CustomEvent("visualizer:provider-order"))',
  'document.addEventListener("visualizer:provider-order", () => { if (state.doc) render(); });',
]) assert.ok(html.includes(needle), `index.html wires the order: ${needle}`);
assert.ok(!/fetch\([^)]*provider-?order/i.test(html), "no new route: the order rides the existing state");

// 5. Usage history: Tool and Provider series follow the order; nothing else moves.
const history = vm.runInThisContext(`(() => {
${block("history-contract")}
return { historySeries, historyOrderedSeries };
})()`);
const doc = { dimensions: {
  provider: { series: [
    { key: "openai", label: "OpenAI", slot: 4 }, { key: "anthropic", label: "Anthropic", slot: 0 },
    { key: "local", label: "Local", slot: 6 }, { key: "zai", label: "Z.ai", slot: 3 },
  ] },
  tool: { series: [
    { key: "hermes", label: "Hermes", slot: 5 }, { key: "claudeCode", label: "Claude Code", slot: 0 },
    { key: "codexCLI", label: "Codex CLI", slot: 4 },
  ] },
  model: { series: [{ key: "gpt", label: "gpt", slot: 0 }, { key: "claude", label: "claude", slot: 1 }] },
} };
const keys = list => list.map(item => item.key);
assert.deepEqual(keys(history.historySeries(doc, "provider")), ["openai", "anthropic", "local", "zai"],
  "no order: the document's own order");
assert.deepEqual(keys(history.historySeries(doc, "provider", null)), ["openai", "anthropic", "local", "zai"]);
const claudeFirst = ["claude", "codex", "otherPlans", "hermes", "opencode"];
const codexFirst = ["codex", "claude", "otherPlans", "hermes", "opencode"];
const hermesFirst = ["hermes", "otherPlans", "claude", "codex", "opencode"];
assert.deepEqual(keys(history.historySeries(doc, "provider", claudeFirst)), ["anthropic", "openai", "zai", "local"]);
assert.deepEqual(keys(history.historySeries(doc, "provider", codexFirst)), ["openai", "anthropic", "zai", "local"]);
assert.deepEqual(keys(history.historySeries(doc, "tool", hermesFirst)), ["hermes", "claudeCode", "codexCLI"]);
assert.deepEqual(keys(history.historySeries(doc, "tool", codexFirst)), ["codexCLI", "claudeCode", "hermes"]);
assert.deepEqual(keys(history.historySeries(doc, "model", codexFirst)), ["gpt", "claude"], "models are not providers");
const reordered = history.historySeries(doc, "provider", codexFirst);
assert.equal(reordered.find(item => item.key === "anthropic").position, 1, "a series keeps its position, so its color");

console.log("dashboard provider order tests passed");
