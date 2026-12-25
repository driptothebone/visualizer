// Synthetic-only #241: the published usage summary on the browser page.
// A level lists its largest rows and one row for all the others, every tool
// with usage is named, and a period with usage outside its total says so.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import test from 'node:test';

const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const elements = new Map();
const element = id => {
  if (!elements.has(id)) elements.set(id, {
    id, value: '', innerHTML: '', hidden: false, checked: false,
    addEventListener() {}, querySelector: () => ({dataset: {status: 'all'}}),
    querySelectorAll: () => [],
  });
  return elements.get(id);
};
const context = vm.createContext({
  document: {getElementById: element}, console, AbortSignal,
  setInterval: () => 0, fetch: () => new Promise(() => {}),
});
vm.runInContext(html.match(/<script>([\s\S]*?)<\/script>/)[1], context);
const api = vm.runInContext('({renderUsageDrilldown, renderUsageSeparate, renderUsageSessions, renderUsageUnknownBucket, renderUsageCoverage, renderUsagePeriod})', context);

const totals = (tokens, extra = {}) => ({totalTokens: tokens, factCount: 1, ...extra});
const row = (key, label, tokens) => ({key, label, totals: totals(tokens), measurementSources: ['fixture.source.v1']});
const labels = rendered => [...rendered.matchAll(/class="usage-row-label" title="[^"]*">([^<]*)</g)].map(match => match[1]);
const level = (rendered, dimension) => rendered.split('<div class="usage-level"').find(part => part.startsWith(` data-dimension="${dimension}"`)) || '';
const period = {grain: 'month', key: '2026-10', status: 'completed', startDayKey: '2026-10-01', lastDayKey: '2026-10-31', dayCount: 31};
const base = extra => ({period, filters: {billingScope: 'both', measurementAuthority: 'additive', measurementSources: ['fixture.source.v1']},
  completeness: 'complete', coverage: {completeness: 'complete', completenessLabel: 'Complete', labels: [], warnings: [], sourceVersions: {}},
  totals: totals(1000), sections: [], capacity: [], ...extra});

test('a level prints one row for the rows it does not list, and then adds up to the period', () => {
  const entry = base({sections: [{dimension: 'project', dimensionLabel: 'Project', truncated: true,
    rows: [row('orchard', 'orchard', 600), row('lantern', 'lantern', 250)],
    omitted: {rowCount: 12, isComplete: true, totals: totals(150), measurementSources: ['fixture.source.v1']}}]});
  const rendered = level(api.renderUsageDrilldown(entry), 'project');
  assert.deepEqual(labels(rendered), ['orchard', 'lantern', '12 smaller projects, not listed']);
  assert.match(rendered, /data-omitted-rows="true"/);
  assert.match(rendered, /class="usage-remainder" data-reconciles="true"/, 'listed rows plus the rest are the whole period');
  assert.doesNotMatch(rendered, /Rows limited by the publisher/, 'the rest row already says what was left out');
});

test('a publisher that did not add up the rest keeps the old note and the open remainder', () => {
  const entry = base({sections: [{dimension: 'project', dimensionLabel: 'Project', truncated: true,
    rows: [row('orchard', 'orchard', 600)]}]});
  const rendered = level(api.renderUsageDrilldown(entry), 'project');
  assert.deepEqual(labels(rendered), ['orchard']);
  assert.match(rendered, /Rows limited by the publisher/);
  assert.match(rendered, /class="usage-remainder" data-reconciles="false"/);
});

test('a rest whose count is a lower bound says at least', () => {
  const entry = base({sections: [{dimension: 'model', dimensionLabel: 'Model', truncated: true, rows: [row('m1', 'Model One', 900)],
    omitted: {rowCount: 40, isComplete: false, totals: totals(100), measurementSources: []}}]});
  const rendered = level(api.renderUsageDrilldown(entry), 'model');
  assert.deepEqual(labels(rendered), ['Model One', 'At least 40 smaller models, not listed']);
  assert.match(rendered, /Rows limited by the publisher/);
});

test('sessions are listed largest first, with the rest in one row', () => {
  const rows = [row('zz', 'Largest session', 500), row('mm', 'Middle session', 300), row('aa', 'Small helper', 50)];
  const entry = base({sessionParents: {aa: 'mm'}});
  const section = {dimension: 'child_session', dimensionLabel: 'Session', truncated: true, rows,
    omitted: {rowCount: 1200, isComplete: true, totals: totals(150), measurementSources: []}};
  const rendered = api.renderUsageSessions(entry, section);
  assert.deepEqual(labels(rendered), ['Largest session', 'Middle session', 'Small helper', '1200 smaller sessions, not listed']);
  assert.match(rendered, /class="usage-remainder" data-reconciles="true"/);
  assert.doesNotMatch(rendered, /Rows limited by publisher|No session ID recorded/);
});

test('every tool with usage is listed by name, also when its usage is outside the total', () => {
  const entry = base({sections: [{dimension: 'harness', dimensionLabel: 'Harness', truncated: false,
    rows: [row('claudeCode', 'claudeCode', 700), row('codexCLI', 'codexCLI', 300)]}],
    unknownBucket: totals(80, {factCount: 4, apiPriceMicroUSD: 2500000, apiPriceIsEstimate: true, apiUnpricedTokens: 10}),
    unknownBucketTools: [row('antigravity', 'antigravity', 80)]});
  const rendered = level(api.renderUsageSeparate(entry), 'harness');
  assert.deepEqual(labels(rendered), ['Claude Code', 'Codex CLI', 'Antigravity']);
  assert.match(rendered, /data-outside-total="true"[\s\S]*Antigravity[\s\S]*outside the total/);
  const bucket = api.renderUsageUnknownBucket(entry);
  assert.match(bucket, /Antigravity/);
  assert.match(bucket, /data-outside-price="true">est\. [^<]*2\.50[^<]*10 tokens unpriced · not in the money above/);
});

test('a period with usage outside its total is not shown as complete, and says why', () => {
  const partial = base({completeness: 'partial',
    coverage: {completeness: 'partial', completenessLabel: 'Partial', labels: [], warnings: [], sourceVersions: {}, reasons: ['usage_outside_total']},
    unknownBucket: totals(80, {factCount: 4})});
  const rendered = api.renderUsagePeriod(partial);
  assert.match(rendered, /data-completeness="partial">Completeness Partial · Some usage has no billing type yet and is outside this total/);
  assert.match(api.renderUsageCoverage(partial), /data-incomplete-reason="true"/);
  const complete = api.renderUsagePeriod(base({}));
  assert.match(complete, /data-completeness="complete">Completeness Complete</);
  assert.doesNotMatch(api.renderUsageCoverage(base({})), /data-incomplete-reason/);
});
