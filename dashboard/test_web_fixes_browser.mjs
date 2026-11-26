// Fixture-only headless render of the owner-reported web dashboard fixes: the
// real app icon in the header, readable machine tabs with three Macs, the usage
// history chart, collapsible provider lanes, and the usage blocks that read
// empty (billing scope, money labels, coverage). No listener or live service:
// Playwright fulfils the real page and its GET requests in memory.
// PLAYWRIGHT_MODULE=/path/to/playwright/index.mjs node dashboard/test_web_fixes_browser.mjs [shots-dir]
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import {threeMachineFixture, billingUsageFixture, historyFixture} from './test_web_fixture.mjs';
const {chromium} = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const shots = process.argv[2];
if (shots) fs.mkdirSync(shots, {recursive: true});
const themes = [
  {name: 'retro', stored: null, scheme: 'dark'},
  {name: 'standard-light', stored: 'standard', scheme: 'light'},
  {name: 'standard-dark', stored: 'standard', scheme: 'dark'},
];
const history = historyFixture(210);

const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_EXECUTABLE});
try {
  for (const theme of themes) {
    for (const width of [390, 520, 1440]) {
      const context = await browser.newContext({viewport: {width, height: 900}, reducedMotion: 'reduce', colorScheme: theme.scheme});
      if (theme.stored) await context.addInitScript(value => localStorage.setItem('visualizer.webTheme', value), theme.stored);
      const page = await context.newPage();
      const errors = [];
      page.on('pageerror', error => errors.push(error.message));
      await page.route('**/*', async route => {
        const url = new URL(route.request().url());
        assert.equal(route.request().method(), 'GET');
        if (url.pathname === '/') return route.fulfill({contentType: 'text/html', body: html});
        if (url.pathname === '/api/dashboard-state') {
          const fixture = threeMachineFixture();
          for (const machine of fixture.machines) Object.assign(machine.state.weekly["claude"], {
            tokens: 3200000000 / fixture.machines.length,
            activeSeconds: 475200 / fixture.machines.length,
            costUSD: 1163.34 / fixture.machines.length,
          });
          return route.fulfill({json: fixture});
        }
        if (url.pathname === '/api/usage') return route.fulfill({json: billingUsageFixture()});
        if (url.pathname === '/api/usage-history') return route.fulfill({json: history});
        if (url.pathname.startsWith('/blobworld/vendor/')) {
          const font = new URL('../visualizer/visualizer/BlobWorldWeb' + url.pathname.replace('/blobworld', ''), import.meta.url);
          if (fs.existsSync(font)) return route.fulfill({body: fs.readFileSync(font)});
        }
        return route.fulfill({status: 404, json: {error: 'Fixture: no published document'}});
      });
      await page.goto('http://visualizer.fixture/');
      await page.locator('.session').first().waitFor();
      await page.locator('#historyChart svg').waitFor();
      await page.evaluate(() => document.fonts.ready);
      const label = `${theme.name} ${width}px`;
      assert.equal(await page.evaluate(() => document.documentElement.dataset.theme || 'retro'), theme.stored || 'retro', label);

      // 1.4.7: real layout, including the owner's 520px Retro case. Each value
      // keeps its unit and trailing separator; only the gaps between items wrap.
      const summaryItems = await page.locator('.weekly-values, .history-cost-summary').evaluateAll(lines => lines.flatMap(line => {
        const walker = document.createTreeWalker(line, NodeFilter.SHOW_TEXT);
        const nodes = []; while (walker.nextNode()) nodes.push(walker.currentNode);
        const text = line.textContent;
        let offset = 0;
        return text.split(' ').map(item => {
          const start = offset; offset += item.length + 1;
          const range = document.createRange();
          let position = 0;
          for (const node of nodes) {
            if (start >= position && start < position + node.length) range.setStart(node, start - position);
            if (start + item.length > position && start + item.length <= position + node.length) range.setEnd(node, start + item.length - position);
            position += node.length;
          }
          const rects = [...range.getClientRects()];
          return {text: item, tops: rects.map(rect => rect.top), width: range.getBoundingClientRect().width};
        }).filter(item => item.text);
      }));
      assert.ok(summaryItems.length >= 5, `${label}: provider and history summaries are rendered`);
      for (const item of summaryItems) {
        assert.ok(Math.max(...item.tops) - Math.min(...item.tops) < 4, `${label}: ${item.text} stays on one line`);
        assert.ok(!item.text.startsWith('·'), `${label}: a wrapped item cannot start with a separator`);
        assert.ok(item.width <= width, `${label}: each complete item fits the viewport`);
      }
      const weeklyText = await page.locator('.weekly-values').first().innerText();
      assert.match(weeklyText, /3\.2B\s+tok\s+·.*5d\s+12h\s+·.*\$1163\.34/s, `${label}: the reported values stay readable`);

      // #4: the header shows the blob glyph, decoded from the inlined PNG.
      const mark = await page.evaluate(() => {
        const image = document.querySelector('.brand img.mark');
        const box = image.getBoundingClientRect();
        return {complete: image.complete, natural: image.naturalWidth, width: box.width, alt: image.alt,
          placeholder: document.querySelector('.brand .mark').textContent.trim()};
      });
      assert.equal(mark.complete, true, `${label}: the icon loads`);
      assert.equal(mark.natural, 36, `${label}: the 36 px blob glyph decodes from the data URI`);
      assert.ok(mark.width >= 18 && mark.width <= 22, `${label}: the glyph matches the 16px title (${mark.width})`);
      assert.equal(mark.placeholder, '', `${label}: no placeholder letter`);

      // #5: every machine tab is readable in full. Wide screens wrap the row;
      // a phone keeps one scrolling row and cues the side that has more tabs.
      const readTabs = () => page.evaluate(() => {
        const frame = document.getElementById('machineTabsFrame');
        // A cue is drawn only when it has content and is not faded out.
        const cue = side => getComputedStyle(frame, side).content === 'none' ? '0' : getComputedStyle(frame, side).opacity;
        return {
          moreLeft: frame.dataset.moreLeft, moreRight: frame.dataset.moreRight, before: cue('::before'), after: cue('::after'),
          tabs: [...document.querySelectorAll('#machineTabs .tab')].map(tab => {
            const box = tab.getBoundingClientRect();
            return {text: tab.textContent, left: box.left, right: box.right, clipped: tab.scrollWidth > tab.clientWidth + 1};
          }),
        };
      });
      let row = await readTabs();
      assert.equal(row.tabs.length, 4, `${label}: All machines + three Macs`);
      for (const tab of row.tabs) assert.equal(tab.clipped, false, `${label}: tab "${tab.text}" is not truncated`);
      if (width >= 1000) {
        for (const tab of row.tabs) {
          assert.ok(tab.left >= 0 && tab.right <= width + .5, `${label}: tab "${tab.text}" is inside the viewport`);
        }
        assert.equal(row.moreRight, 'false', `${label}: no cue when nothing is hidden`);
        assert.equal(row.after, '0');
      } else {
        assert.ok(row.tabs.at(-1).right > width, `${label}: the fixture overflows the phone row`);
        assert.equal(row.moreRight, 'true', `${label}: the row says more tabs are to the right`);
        assert.equal(row.after, '1', `${label}: the right cue is drawn`);
        assert.equal(row.before, '0', `${label}: no left cue at the start`);
        if (shots) await page.screenshot({path: path.join(shots, `${theme.name}-${width}-tabs-start.png`), clip: {x: 0, y: 0, width, height: 140}});
        await page.locator('#machineTabs .tab').last().scrollIntoViewIfNeeded();
        await page.waitForFunction(() => document.getElementById('machineTabsFrame').dataset.moreRight === 'false');
        row = await readTabs();
        assert.ok(row.tabs.at(-1).left >= 0 && row.tabs.at(-1).right <= width + .5, `${label}: the last Mac's tab scrolls fully into view`);
        assert.equal(row.moreLeft, 'true', `${label}: scrolled, the row cues the tabs to the left`);
        if (shots) await page.screenshot({path: path.join(shots, `${theme.name}-${width}-tabs-end.png`), clip: {x: 0, y: 0, width, height: 140}});
        await page.locator('#machineTabs').evaluate(nav => { nav.scrollLeft = 0; });
      }
      assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true, `${label}: no horizontal overflow`);

      // #1/#2: the history chart draws, and the usage blocks carry their figures.
      const chart = await page.locator('#historyChart').boundingBox();
      assert.ok(chart && chart.height > 120, `${label}: the history chart is visible`);
      assert.match(await page.locator('#usageHistory').textContent(), /210 days of history/i, `${label}: the whole history is read`);
      assert.equal(await page.locator('#usage').count(), 0, `${label}: no Usage reports block`);

      const base = `${theme.name}-${width}`;
      if (shots) {
        await page.screenshot({path: path.join(shots, `${base}-header.png`), clip: {x: 0, y: 0, width, height: width < 600 ? 190 : 150}});
        await page.screenshot({path: path.join(shots, `${base}-expanded.png`), fullPage: true});
      }

      // #3: provider lanes collapse from their whole header, per provider, and
      // the choice survives a reload.
      const claude = page.locator('.provider-block[data-provider="claude"]');
      const claudeLanes = await claude.count();
      assert.equal(claudeLanes, 3, `${label}: each Mac has a Claude lane (two running, one quiet with quota)`);
      await claude.first().locator('.provider-header').click({position: {x: 120, y: 10}});
      for (let index = 0; index < claudeLanes; index += 1) {
        assert.equal(await claude.nth(index).locator('.provider-body').isHidden(), true, `${label}: every Claude lane collapses`);
        assert.equal(await claude.nth(index).locator('.provider-header').getAttribute('aria-expanded'), 'false');
      }
      assert.equal(await page.locator('.provider-block[data-provider="codex"] .provider-body').isVisible(), true, `${label}: Codex stays open`);
      assert.match(await claude.first().locator('.provider-header').innerText(), /1 session/i, `${label}: a collapsed lane still counts`);
      assert.equal(await page.evaluate(() => localStorage.getItem('visualizer.providerCollapsed.v1')), '{"claude":true}');
      await page.reload();
      await page.locator('.provider-block').first().waitFor();
      assert.equal(await claude.first().locator('.provider-body').isHidden(), true, `${label}: reload keeps the lane collapsed`);
      if (shots) {
        await page.evaluate(() => document.fonts.ready);
        const machines = await page.locator('#machines').boundingBox();
        await page.screenshot({path: path.join(shots, `${base}-collapsed.png`),
          clip: {x: 0, y: 0, width, height: Math.ceil(machines.y + machines.height + 12)}});
      }
      await claude.first().locator('.provider-header').press('Enter');
      assert.equal(await claude.first().locator('.provider-body').isVisible(), true, `${label}: the keyboard reopens the lane`);
      assert.deepEqual(errors, [], label);
      await context.close();
    }
  }
  console.log('dashboard web fixes browser checks passed (Retro, Standard light/dark × 390 + 520 + 1440px)');
} finally { await browser.close(); }
