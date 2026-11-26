// Synthetic-only geometry regression for collapsed session rows (owner,
// 2026-10-04): at 393px a collapsed row was the toggle and the name with most
// of the line empty, and the state badge and run timer wrapped onto a line of
// their own. A collapsed row now carries model · effort (then cost and tokens
// while they fit) under the name, and the badge stays beside the name at every
// width. Both themes, collapsed and expanded, working, free and child rows.
// PLAYWRIGHT_MODULE=/path/to/playwright/index.mjs node dashboard/test_session_rows_browser.mjs [before.html]
// SESSION_ROWS_SHOTS=/some/dir also writes one screenshot per case there.
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import {dashboardFixture} from './test_web_fixture.mjs';
const {chromium} = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const html = fs.readFileSync(process.argv[2] || new URL('./index.html', import.meta.url), 'utf8');
const shots = process.env.SESSION_ROWS_SHOTS || '';

function rowsFixture() {
  const payload = dashboardFixture();
  const startedAt = new Date(Date.now() - 754000).toISOString();
  const base = {provider: 'claude', isAlive: true, contextUsed: 390000, contextLimit: 1000000, contextFraction: .39, children: []};
  payload.machines[0].state.sessions = [
    {...base, id: 'rows-working', displayName: 'Build dashboard', status: 'working', model: 'claude-opus-5-5[1m]',
      reasoningEffort: 'high', timestamps: {currentTaskStartedAt: startedAt}, tokens: {total: 4200000}, costs: {totalUSD: 12.34},
      activeSeconds: 4000, toolCallCount: 88, shellCount: 1, activeTools: ['Read', 'Edit']},
    {...base, id: 'rows-parent', displayName: 'Orchestrate a deliberately long session name for the phone', status: 'agentsWorking',
      goalActive: true, model: 'claude-fable-5-1', reasoningEffort: 'xhigh', timestamps: {currentTaskStartedAt: startedAt},
      tokens: {total: 900000}, costs: {totalUSD: 3.5}, activeSeconds: 900, toolCallCount: 12,
      children: [
        {...base, id: 'rows-child', displayName: 'Explore sources', role: 'explore', status: 'working', model: 'claude-sonnet-5-5',
          timestamps: {currentTaskStartedAt: startedAt}, tokens: {total: 120000}, costs: {totalUSD: .42}, toolCallCount: 7},
      ]},
    {...base, id: 'rows-free', displayName: 'Review notes', status: 'free', model: 'claude-haiku-4-5',
      reasoningEffort: 'medium', tokens: {total: 30000}, costs: {totalUSD: 0}, toolCallCount: 2},
  ];
  payload.machines[1].state.sessions = [
    {...base, id: 'rows-codex', provider: 'codex', displayName: 'Refactor importer', status: 'free', model: 'gpt-6.1-sol',
      reasoningEffort: 'medium', tokens: {total: 640000}, costs: {totalUSD: 1.2}, toolCallCount: 31},
  ];
  return payload;
}

const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_EXECUTABLE});
let cases = 0;
try {
  for (const theme of ['retro', 'standard']) for (const width of [360, 393, 430, 768, 1280]) for (const expanded of [false, true]) {
    const label = `${theme} ${width}px ${expanded ? 'expanded' : 'collapsed'}`;
    const page = await browser.newPage({viewport: {width, height: 1400}, reducedMotion: 'reduce', colorScheme: 'dark'});
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.addInitScript(({theme, expanded}) => {
      localStorage.setItem('visualizer.webTheme', theme);
      localStorage.setItem('visualizer.hideIdle', 'false');
      const rows = {};
      for (const machine of ['Fixture Desk machine', 'Fixture Travel machine']) for (const [provider, id] of
        [['claude', 'rows-working'], ['claude', 'rows-parent'], ['claude', 'rows-free'], ['codex', 'rows-codex']]) {
        rows[JSON.stringify([machine, provider, id])] = expanded;
      }
      // The child stays collapsed, so an open parent shows a collapsed child row.
      rows[JSON.stringify(['Fixture Desk machine', 'claude', 'rows-child'])] = false;
      // Parent expansion no longer implicitly opens the independent Agents section.
      rows[JSON.stringify(['Fixture Desk machine', 'claude', 'rows-parent']) + ':agents'] = expanded;
      localStorage.setItem('visualizer.sessionRows.v1', JSON.stringify(rows));
    }, {theme, expanded});
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.pathname === '/') return route.fulfill({contentType: 'text/html', body: html});
      if (url.pathname === '/api/dashboard-state') return route.fulfill({json: rowsFixture()});
      if (url.pathname.startsWith('/blobworld/vendor/')) {
        const file = new URL('../visualizer/visualizer/BlobWorldWeb' + url.pathname.replace('/blobworld', ''), import.meta.url);
        if (fs.existsSync(file)) return route.fulfill({body: fs.readFileSync(file)});
      }
      return route.fulfill({status: 404, json: {error: 'Fixture: no published document'}});
    });
    await page.goto('http://visualizer.fixture/');
    await page.locator('.session.child').first().waitFor({state: 'attached'});
    await page.evaluate(() => document.fonts.ready);
    const g = await page.evaluate(() => {
      const box = node => {
        const r = node.getBoundingClientRect();
        return {left: r.left, top: r.top, right: r.right, bottom: r.bottom, width: r.width, height: r.height};
      };
      const rows = [...document.querySelectorAll('#machines .session')].map(row => {
        const head = row.querySelector(':scope > .session-head');
        const pick = selector => head.querySelector(selector);
        const model = head.querySelector('.session-summary [data-part="model"]');
        const signals = [...head.querySelectorAll('.state, .run-chip, .goal-chip')];
        return {
          name: pick('.session-name').textContent, child: row.classList.contains('child'),
          detailsHidden: row.querySelector(':scope > .session-details').hidden,
          toggle: box(pick('.session-toggle')), nameBox: box(pick('.session-name')),
          nameLines: Math.round(pick('.session-name').getBoundingClientRect().height / parseFloat(getComputedStyle(pick('.session-name')).lineHeight || '16')),
          summary: pick('.session-summary') ? box(pick('.session-summary')) : null,
          model: model ? {text: model.textContent, box: box(model), clipped: model.scrollWidth > model.clientWidth + 1} : null,
          signals: signals.map(node => ({cls: node.className, box: box(node)})),
          metaModel: !!row.querySelector(':scope > .session-details .meta [data-label="model"]'),
          metaLabels: [...row.querySelectorAll(':scope > .session-details > .meta span')].map(span => span.dataset.label),
          role: head.querySelector('.session-name .role')?.textContent || null,
          visible: row.offsetParent !== null,
        };
      });
      return {rows, overflow: document.documentElement.scrollWidth - innerWidth};
    });
    assert.ok(g.overflow <= 0, `${label}: no sideways scroll (${g.overflow}px)`);
    const shown = g.rows.filter(row => row.visible);
    assert.ok(shown.length >= (expanded ? 5 : 4), `${label}: the fixture rows render (${shown.length})`);
    if (!expanded) assert.ok(!shown.some(row => row.child), `${label}: children hide with a collapsed parent`);
    for (const row of shown) {
      const where = `${label} "${row.name}"`;
      assert.equal(row.detailsHidden, row.child || !expanded, `${where}: details follow the stored choice`);
      assert.ok(row.toggle.width >= 44 && row.toggle.height >= 44, `${where}: the toggle stays a 44px touch target`);
      assert.ok(row.summary && row.model, `${where}: the row shows a model summary`);
      assert.match(row.model.text, /opus 5\.5\[1m\] · high|fable 5\.1 · xhigh|sonnet 5\.5|haiku 4\.5 · medium|gpt-6\.1-sol · medium/, where);
      assert.ok(row.model.box.width >= 40, `${where}: the model text is visible (${row.model.box.width}px)`);
      // Goal + timer + badge once squeezed a name to "Orchest…"; the name keeps
      // a readable column and wraps to a second line instead.
      assert.ok(row.nameBox.width >= 90, `${where}: the name keeps a readable width (${row.nameBox.width}px)`);
      assert.ok(row.nameLines <= 2, `${where}: the name wraps to at most two lines (${row.nameLines})`);
      assert.ok(!row.metaModel, `${where}: the expanded meta does not repeat the model`);
      if (row.child) assert.equal(row.role, 'explore', `${where}: a child keeps its role tag`);
      const sameRow = (a, b) => Math.min(a.bottom, b.bottom) > Math.max(a.top, b.top);
      const badge = row.signals.find(signal => /\bstate\b/.test(signal.cls));
      assert.ok(badge, `${where}: a state badge`);
      assert.ok(sameRow(badge.box, row.nameBox), `${where}: the badge shares the name's line`);
      const timer = row.signals.find(signal => /run-chip/.test(signal.cls));
      // Goal + timer + "agents working" is wider than a phone row leaves beside
      // a readable name; only then may the signals stack in their own column.
      const goal = row.signals.some(signal => /goal-chip/.test(signal.cls));
      if (timer && (!goal || width >= 430)) assert.ok(sameRow(timer.box, row.nameBox), `${where}: the run timer shares the name's line`);
      for (const signal of row.signals) assert.ok(signal.box.right <= row.summary.right + 0.5, `${where}: ${signal.cls} stays in the row`);
      assert.ok(row.summary.top >= row.nameBox.bottom - 1, `${where}: the summary sits under the name`);
      const parts = [['toggle', row.toggle], ['name', row.nameBox], ['summary', row.summary],
        ...row.signals.map(signal => [signal.cls, signal.box])];
      for (const [i, [a, boxA]] of parts.entries()) for (const [b, boxB] of parts.slice(i + 1)) {
        const x = Math.min(boxA.right, boxB.right) - Math.max(boxA.left, boxB.left);
        const y = Math.min(boxA.bottom, boxB.bottom) - Math.max(boxA.top, boxB.top);
        assert.ok(x <= 0.5 || y <= 0.5, `${where}: ${a} and ${b} overlap (${x.toFixed(1)}×${y.toFixed(1)})`);
      }
      if (!row.detailsHidden) {
        for (const kept of ['tokens', 'tools']) assert.ok(row.metaLabels.includes(kept), `${where}: expanded keeps ${kept}`);
      }
    }
    // The wide working row has room for the whole summary, untruncated.
    if (width >= 768) {
      const working = shown.find(row => row.name === 'Build dashboard');
      assert.ok(!working.model.clipped, `${label}: the model line is not clipped on a wide screen`);
    }
    assert.deepEqual(errors, [], `${label}: page errors`);
    if (shots) {
      fs.mkdirSync(shots, {recursive: true});
      await page.locator('#machines').screenshot({path: path.join(shots, `rows-${theme}-${width}-${expanded ? 'expanded' : 'collapsed'}.png`)});
    }
    cases++;
    await page.close();
  }
} finally {
  await browser.close();
}
console.log(`session rows: ${cases} cases pass`);
