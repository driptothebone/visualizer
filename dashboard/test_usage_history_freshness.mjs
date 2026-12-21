import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import test from 'node:test';
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const fn = html.match(/  async function fetchHistory\(\) \{[\s\S]*?\n  \}\n  let resizeTimer/)[0].replace(/\n  let resizeTimer$/, '');
const loadFilterFn = html.match(/  const HISTORY_FILTER_QUICK_RETRIES[\s\S]*?\n  async function loadFilter\(path\) \{[\s\S]*?\n  \}\n/)[0];
const contract = html.match(/\/\* history-contract:start \*\/([\s\S]*?)\/\* history-contract:end \*\//)[1];
async function fetchDocument(response, state = {doc: {days: [], dimensions: {}}, notice: '', tool: 'hermes', profile: 'builder', project: null, chosen: {}}) {
  const context = {state, fetch: async () => response, AbortSignal, render() {}};
  vm.createContext(context);
  await vm.runInContext(`${contract}; ${fn}; fetchHistory()`, context);
  return state;
}
async function loadChoice(path, response, state) {
  const asked = [];
  state.last = state.last || {};
  const context = {state, fetch: async url => { asked.push(url); return response; }, AbortSignal, AbortController, setTimeout, clearTimeout, render() {}};
  vm.createContext(context);
  await vm.runInContext(`${contract}; ${loadFilterFn}; loadFilter(${JSON.stringify(path)})`, context);
  return asked;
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
test('a cut list discloses what it omits while totals and listed choices survive', async () => {
  const lists = {tool: [{key: 'hermes', label: 'Hermes'}], hermes: [{key: 'scope-a', label: 'builder'}], project: [{key: 'project-a', label: 'repo-a'}]};
  const state = await fetchDocument({ok: true, json: async () => ({days: [{day: '2026-11-14'}], dimensions: {}, filterChoices: lists,
    detailNotice: 'The Project list shows the 1,000 busiest. Not listed: 37 projects; totals include them.'})},
    {doc: null, notice: '', tool: 'hermes', profile: 'gone', project: 'project-a', chosen: {old: {}}, failed: '/x', filterNotice: 'old'});
  assert.equal(state.doc.days[0].day, '2026-11-14');
  assert.match(state.notice, /Not listed: 37 projects; totals include them/);
  assert.equal(state.tool, 'hermes', 'a listed choice survives a notice (#170)');
  assert.equal(state.project, 'project-a');
  assert.equal(state.profile, null, 'a choice that left the lists reads as all');
  assert.deepEqual(Object.keys(state.chosen), [], 'chosen histories are read again with the new document');
  assert.equal(state.failed, null); assert.equal(state.filterNotice, '');
});
test('#170: a chosen project is read from its own route and kept', async () => {
  const state = {doc: {days: [], dimensions: {}, filterChoices: {}}, tool: null, profile: null, project: 'project-a', chosen: {}, loading: null, failed: null, filterNotice: ''};
  const chosen = {days: [{day: '2026-11-14'}], dimensions: {}};
  const asked = await loadChoice('/api/usage-history/filter/project/project-a', {ok: true, json: async () => chosen}, state);
  assert.deepEqual(asked, ['/api/usage-history/filter/project/project-a']);
  assert.deepEqual(state.chosen['/api/usage-history/filter/project/project-a'], chosen);
  assert.equal(state.loading, null); assert.equal(state.failed, null); assert.equal(state.filterNotice, '');
});
test('#170: a choice that cannot be read says so, in plain words, and is not retried in a loop', async () => {
  for (const [status, words] of [[404, /not in the usage history any more.*cannot read one choice at a time/], [503, /could not be read \(HTTP 503\).*next refresh/]]) {
    const state = {doc: {days: [], dimensions: {}, filterChoices: {}}, tool: null, profile: null, project: 'project-a', chosen: {}, loading: null, failed: null, filterNotice: ''};
    await loadChoice('/api/usage-history/filter/project/project-a', {ok: false, status}, state);
    assert.equal(state.failed, '/api/usage-history/filter/project/project-a');
    assert.match(state.filterNotice, words);
    assert.match(state.filterNotice, /Totals for all usage are not affected|totals for all usage are not affected/);
    assert.deepEqual(state.chosen, {});
  }
});
