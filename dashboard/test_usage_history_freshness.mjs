import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import test from 'node:test';
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const fn = html.match(/  async function fetchHistory\(\) \{[\s\S]*?\n  \}\n  let resizeTimer/)[0].replace(/\n  let resizeTimer$/, '');
async function fetchDocument(response) {
  const state = {doc: {days: [], dimensions: {}}, notice: '', tool: 'hermes', profile: 'builder'};
  const context = {state, fetch: async () => response, HISTORY_API: '/api/usage-history', AbortSignal,
    render() {}};
  vm.createContext(context);
  await vm.runInContext(`${fn}; fetchHistory()`, context);
  return state;
}
test('stale projection stays visibly stale, never a current zero', async () => {
  const state = await fetchDocument({ok: true, json: async () => ({days: [], dimensions: {}, freshness: 'stale'})});
  assert.match(state.notice, /stale.*not current/);
  assert.equal(state.doc.freshness, 'stale');
  assert.ok(html.includes('state.doc.freshness === "stale" ? "STALE · "'));
});
test('failed freshness read cannot retain a current-looking cached zero', async () => {
  const state = await fetchDocument({ok: false, status: 503});
  assert.equal(state.doc, null);
  assert.match(state.notice, /stale or unavailable; totals unknown/);
});
test('filter-size fallback discloses omitted details while totals survive', async () => {
  const state = await fetchDocument({ok: true, json: async () => ({days: [{day: '2026-11-14'}], dimensions: {}, detailNotice: 'Filter detail exceeds the history size limit; totals include all usage.'})});
  assert.equal(state.doc.days[0].day, '2026-11-14');
  assert.match(state.notice, /totals include all usage/);
  assert.equal(state.tool, null); assert.equal(state.profile, null);
});
