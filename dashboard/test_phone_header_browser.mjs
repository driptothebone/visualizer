// Synthetic-only geometry regression for the phone header (owner, 2026-10-04):
// at 393px LIVE sat touching the title's last letter. On a phone the header is
// two rows (glyph + title + status; theme picker + Blob World) and no part may
// touch another; above 700px it stays one row. No listener or live data.
// PLAYWRIGHT_MODULE=/path/to/playwright/index.mjs node dashboard/test_phone_header_browser.mjs
import fs from 'node:fs';
import assert from 'node:assert/strict';
import {dashboardFixture} from './test_web_fixture.mjs';
const {chromium} = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_EXECUTABLE});
let cases = 0;
try {
  for (const theme of ['retro', 'standard']) for (const width of [360, 375, 393, 430, 700, 701, 1024]) {
    const page = await browser.newPage({viewport: {width, height: 800}, reducedMotion: 'reduce', colorScheme: 'dark'});
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.addInitScript(value => localStorage.setItem('visualizer.webTheme', value), theme);
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.pathname === '/') return route.fulfill({contentType: 'text/html', body: html});
      if (url.pathname === '/api/dashboard-state') return route.fulfill({json: dashboardFixture()});
      if (url.pathname.startsWith('/blobworld/vendor/')) {
        const file = new URL('../visualizer/visualizer/BlobWorldWeb' + url.pathname.replace('/blobworld', ''), import.meta.url);
        if (fs.existsSync(file)) return route.fulfill({body: fs.readFileSync(file)});
      }
      return route.fulfill({status: 404, json: {error: 'Fixture: no published document'}});
    });
    await page.goto('http://visualizer.fixture/');
    await page.locator('.session').first().waitFor();
    await page.evaluate(() => document.fonts.ready);
    // Live, then the longest status word the page writes.
    for (const state of ['Live', 'Disconnected']) {
      if (state === 'Disconnected') await page.evaluate(() => setLive(false));
      const label = `${theme} ${width}px ${state}`;
      const g = await page.evaluate(() => {
        const box = selector => {
          const r = document.querySelector(selector).getBoundingClientRect();
          return {left: r.left, top: r.top, right: r.right, bottom: r.bottom, width: r.width};
        };
        const title = box('.brand h1');
        const h1 = getComputedStyle(document.querySelector('.brand h1'));
        return {
          // The Retro fade reaches 3px past the glyphs on each side.
          title: {...title, left: title.left - 3, right: title.right + 3},
          mark: box('.mark'), live: box('.live'), picker: box('#themePicker'), button: box('#blobWorldOpen'),
          liveText: document.getElementById('liveText').textContent, liveTextWidth: box('#liveText').width,
          titleFont: h1.fontSize, titleShadow: h1.textShadow,
          overflow: document.documentElement.scrollWidth - innerWidth,
        };
      });
      assert.equal(g.liveText, state, label);
      assert.ok(g.liveTextWidth > 0, `${label}: the status word is visible`);
      assert.ok(g.overflow <= 0, `${label}: no sideways scroll (${g.overflow}px)`);
      const parts = ['mark', 'title', 'live', 'picker', 'button'];
      for (const [i, a] of parts.entries()) for (const b of parts.slice(i + 1)) {
        const x = Math.min(g[a].right, g[b].right) - Math.max(g[a].left, g[b].left);
        const y = Math.min(g[a].bottom, g[b].bottom) - Math.max(g[a].top, g[b].top);
        assert.ok(x <= 0 || y <= 0, `${label}: ${a} and ${b} overlap`);
      }
      const sameRow = (a, b) => Math.min(a.bottom, b.bottom) > Math.max(a.top, b.top);
      if (width <= 700) {
        assert.ok(sameRow(g.title, g.live), `${label}: the status shares the title's row`);
        assert.ok(g.live.left - g.title.right >= 10, `${label}: status clears the title fade (${g.live.left - g.title.right}px)`);
        assert.ok(g.picker.top >= g.title.bottom && g.button.top >= g.live.bottom, `${label}: picker and Blob World on the second row`);
        assert.ok(sameRow(g.picker, g.button), `${label}: picker and Blob World share a row`);
      } else {
        // Wider screens keep the one-row header (the subtitle shows there and
        // may wrap, centring the status beside a taller brand block).
        assert.ok(sameRow(g.live, g.picker) && sameRow(g.live, g.button), `${label}: one-row header above 700px`);
      }
      if (theme === 'retro') {
        assert.equal(g.titleFont, '16px', `${label}: the title keeps its 16px size`);
        assert.match(g.titleShadow, /32, 187, 206.*182, 61, 206/, `${label}: the title keeps its teal/purple fade`);
      }
      cases++;
    }
    assert.deepEqual(errors, [], `${theme} ${width}px: page errors`);
    await page.close();
  }
} finally {
  await browser.close();
}
console.log(`phone header: ${cases} cases pass`);
