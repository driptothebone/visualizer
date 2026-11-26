// Synthetic-only geometry regression for issue #75; no listener or live data.
// Optional BEFORE_HTML and SHOTS_DIR capture the unchanged page without assertions.
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import {dashboardFixture, drilldownFixture} from './test_web_fixture.mjs';
const {chromium} = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const before = process.env.BEFORE_HTML;
const html = fs.readFileSync(before || new URL('./index.html', import.meta.url), 'utf8');
const shots = process.env.SHOTS_DIR;
if (shots) fs.mkdirSync(shots, {recursive: true});
const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_EXECUTABLE});
let cases = 0;
try {
  for (const width of [320, 390, 1440]) for (const look of ['retro', 'standard-light', 'standard-dark']) {
    const page = await browser.newPage({viewport: {width, height: 844}, reducedMotion: 'reduce',
      colorScheme: look === 'standard-light' ? 'light' : 'dark'});
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.addInitScript(theme => localStorage.setItem('visualizer.webTheme', theme), look.startsWith('standard') ? 'standard' : 'retro');
    await page.clock.setFixedTime(new Date('2026-10-02T12:05:00Z'));
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      assert.equal(route.request().method(), 'GET');
      if (url.pathname === '/') return route.fulfill({contentType: 'text/html', body: html});
      if (url.pathname === '/api/dashboard-state') return route.fulfill({json: dashboardFixture()});
      if (url.pathname === '/api/usage') return route.fulfill({json: drilldownFixture()});
      if (url.pathname.startsWith('/blobworld/vendor/')) {
        const file = new URL('../visualizer/visualizer/BlobWorldWeb' + url.pathname.replace('/blobworld', ''), import.meta.url);
        if (fs.existsSync(file)) return route.fulfill({body: fs.readFileSync(file)});
      }
      return route.fulfill({status: 404, json: {error: 'Synthetic fixture only'}});
    });
    await page.goto('http://visualizer.fixture/');
    // Owner 2026-10-04: the web page shows no Usage reports block; mount one to
    // keep this geometry regression on the drill-down renderer.
    await page.evaluate(() => { if (!document.getElementById('usage')) { const s = document.createElement('section'); s.className = 'usage'; s.id = 'usage'; document.querySelector('main').append(s); } return fetchUsage(); });
    await page.locator('[data-block="drilldown"] .usage-row').first().waitFor();
    await page.evaluate(() => document.fonts.ready);
    if (shots && width !== 1440) {
      for (const block of ['drilldown', 'separate']) await page.locator(`[data-block="${block}"]`).screenshot({
        path: path.join(shots, `${before ? 'before' : 'after'}-${look}-${width}-${block}.png`), animations: 'disabled',
        // The sticky top bar would otherwise cover the cropped block.
        style: '.topbar { position: static !important; }'});
    }
    if (!before || process.env.CHECK_BEFORE) {
      if (width < 700) {
        const problems = await page.evaluate(() => {
          const issues = [];
          for (const block of document.querySelectorAll('[data-block="drilldown"], [data-block="separate"]')) {
            for (const el of [block, ...block.querySelectorAll('*')]) {
              const css = getComputedStyle(el), rect = el.getBoundingClientRect();
              if (rect.left < -1 || rect.right > innerWidth + 1) issues.push(`outside viewport: ${el.className}`);
              if (css.textOverflow !== 'ellipsis' && el.scrollWidth > el.clientWidth + 1) issues.push(`clipped content: ${el.className}`);
            }
            for (const row of block.querySelectorAll('.usage-row')) {
              const label = row.querySelector('.usage-row-label'), value = row.querySelector('.usage-row-value');
              const quality = row.querySelector('.usage-row-quality'), sources = row.querySelector('.usage-row-sources');
              const css = getComputedStyle(label);
              if (css.textOverflow !== 'ellipsis' || css.whiteSpace !== 'nowrap' || label.title !== label.textContent) issues.push('identifier must ellipsize with full title');
              if (quality.getBoundingClientRect().top < value.getBoundingClientRect().bottom - 1) issues.push('badge not below value');
              if (sources.getBoundingClientRect().top < quality.getBoundingClientRect().bottom - 1) issues.push('sources overlap badge');
              if (value.getBoundingClientRect().left < label.getBoundingClientRect().right - 1) issues.push('value overlaps label');
            }
          }
          if (document.documentElement.scrollWidth > innerWidth) issues.push('page overflow');
          return issues;
        });
        assert.deepEqual(problems, [], `${look} ${width}px`);
      }
      const drill = await page.locator('[data-block="drilldown"]').innerText();
      assert.doesNotMatch(drill, /over the parent total|−9.1M/);
      // Sessions now group by child_session, so a keyless row means no
      // session ID, not evidence about whether an ancestor existed.
      assert.match(drill, /No session ID recorded/i);
      assert.match(drill, /292.8M/);
    }
    assert.deepEqual(errors, []);
    await page.close();
    cases++;
    console.log(`ok ${look} ${width}px`);
  }
} finally { await browser.close(); }
console.log(`${cases} drill-down ${before ? 'before captures' : 'browser cases'} passed`);
