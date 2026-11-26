// #115: a subscription limit belongs to the account, not to a machine. The web
// dashboard's same-account card must not pick a machine by which one polled
// last; another account keeps its own Mac's card. Runs the real limits rule.
import assert from "node:assert/strict";
import fs from "node:fs";
import test from "node:test";
import vm from "node:vm";

const html = fs.readFileSync(new URL("./index.html", import.meta.url), "utf8");
const match = html.match(/\/\* limits-contract:start \*\/([\s\S]*?)\/\* limits-contract:end \*\//);
assert.ok(match, "the limits card rule must remain directly executable in tests");
const {limitCards} = vm.runInNewContext(`${match[1]}; ({ limitCards })`);

const win = (percent, observedAt) => ({usagePercent: percent, observedAt, isStale: false, resetsAt: "2026-11-16T00:00:00Z"});
const machine = (name, claudeAccount, codexAccount, at) => ({name, status: "live", state: {rateLimits: {
  claude: {weeklyAccountCorrelator: claudeAccount, weekly: win(30, at)},
  codex: {weeklyAccountCorrelator: codexAccount, weekly: win(35, at)},
}}});

test("same-account limits show once, unattributed, whichever Mac is newer", () => {
  for (const [miniAt, laptopAt] of [["2026-11-12T16:31:12Z", "2026-11-12T16:31:19Z"], ["2026-11-12T16:31:19Z", "2026-11-12T16:31:12Z"]]) {
    const mini = machine("Office Mac", "acct-claude", "acct-codex", miniAt);
    const laptop = machine("MacBook", "acct-claude", "acct-codex", laptopAt);
    const cards = limitCards([mini, laptop]);
    assert.equal(cards.length, 1, "one account, one card");
    assert.equal(cards[0].shared, true);
    assert.equal(cards[0].title, "Office Mac + MacBook", "the title does not follow the newer reading");
    assert.deepEqual(Object.keys(cards[0].rateLimits).sort(), ["claude", "codex"]);
    const newest = miniAt > laptopAt ? miniAt : laptopAt;
    assert.equal(cards[0].rateLimits["claude"].weekly.observedAt, newest, "the newest reading still wins");
    assert.equal(cards[0].rateLimits.codex.weekly.observedAt, newest);
  }
});

test("another account keeps its own machine's card", () => {
  const mini = machine("Office Mac", "acct-claude", "acct-codex", "2026-11-12T16:31:12Z");
  const laptop = machine("MacBook", "acct-claude", "acct-codex-2", "2026-11-12T16:31:19Z");
  const cards = limitCards([mini, laptop]);
  const shared = cards.find(card => card.shared);
  assert.deepEqual(Object.keys(shared.rateLimits), ["claude"], "only the proven shared account merges");
  const own = cards.filter(card => !card.shared);
  // JSON: the rule runs in its own vm realm, whose arrays fail strict equality.
  assert.deepEqual(JSON.parse(JSON.stringify(own.map(card => [card.title, Object.keys(card.rateLimits)]))),
    [["Office Mac", ["codex"]], ["MacBook", ["codex"]]], "a second Codex account is never merged into this Mac's");
});
