// Fixture-only headless render. No listener or live service: Playwright fulfills
// the real page and its GET requests in memory. No production dependency added.
// PLAYWRIGHT_MODULE=/path/to/playwright/index.mjs node dashboard/test_web_browser.mjs [before.html] [shots-dir]
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import {dashboardFixture, usageFixture} from './test_web_fixture.mjs';
const {chromium} = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const before = process.argv[2] && process.argv[2] !== '-';
const html = fs.readFileSync(before ? process.argv[2] : new URL('./index.html', import.meta.url), 'utf8');
const shots = process.argv[3];
if (shots) fs.mkdirSync(shots, {recursive: true});
const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_EXECUTABLE});
try {
  for (const width of [1440, 390]) {
    const page = await browser.newPage({viewport: {width, height: 1000}, reducedMotion: 'reduce'});
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    let payload = dashboardFixture();
    let documentsAvailable = true;
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      assert.equal(route.request().method(), 'GET');
      if (url.pathname === '/') return route.fulfill({contentType: 'text/html', body: html});
      if (url.pathname === '/api/dashboard-state') return route.fulfill({json: payload});
      if (documentsAvailable && url.pathname === '/api/usage') return route.fulfill({json: usageFixture});
      if (url.pathname.startsWith('/blobworld/vendor/')) {
        const font = new URL('../visualizer/visualizer/BlobWorldWeb' + url.pathname.replace('/blobworld', ''), import.meta.url);
        if (fs.existsSync(font)) return route.fulfill({body: fs.readFileSync(font)});
      }
      return route.fulfill({status: 404, json: {error: 'Fixture: no published document'}});
    });
    await page.goto('http://visualizer.fixture/');
    await page.locator('.session').first().waitFor();
    await page.evaluate(() => document.fonts.ready);
    if (shots) await page.screenshot({path: path.join(shots, `${before ? 'before' : 'after'}-${width}.png`), fullPage: true});
    if (!before) {
      // Owner 2026-10-04: no Usage reports block under the analytics.
      assert.equal(await page.locator('#usage').count(), 0);
      assert.equal(await page.locator('#weeklyCombined').isVisible(), true);
      assert.equal(await page.locator('.limit-machine').count(), 2);
      assert.match(await page.locator('.context').first().innerText(), /39% · 390k \/ 1M/i);
      await page.locator('.session-name').first().click();
      assert.equal(await page.locator('.session-details').first().isVisible(), true);
      payload.machines[0].state.sessions[0].toolCallCount = 9;
      await page.evaluate(() => fetchPayload());
      assert.equal(await page.locator('.session-details').first().isVisible(), true);
      assert.match(await page.locator('.session-details').first().innerText(), /9/);
      if (shots) await page.screenshot({path: path.join(shots, `after-detail-${width}.png`), fullPage: true});
      for (const legacy of [false, true]) {
        payload = dashboardFixture({sameAccount: true, legacy});
        await page.evaluate(() => fetchPayload());
        assert.equal(await page.locator('.limit-machine').count(), 1);
        assert.match(await page.locator('#limitsOverview').innerText(), /same account/i);
        payload = dashboardFixture({sameAccount: false, legacy});
        await page.evaluate(() => fetchPayload());
        assert.equal(await page.locator('.limit-machine').count(), 2);
      }
      assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true, 'no horizontal page overflow');
      // Issue #28: Retro is the default; Standard is picked, applied at once,
      // and survives a reload in both light and dark.
      documentsAvailable = true;
      payload = dashboardFixture();
      assert.equal(await page.evaluate(() => document.documentElement.dataset.theme || 'retro'), 'retro');
      assert.equal(await page.locator('#themePicker').inputValue(), 'retro');
      await page.locator('#themePicker').selectOption('standard');
      assert.equal(await page.evaluate(() => document.documentElement.dataset.theme), 'standard');
      assert.equal(await page.evaluate(() => localStorage.getItem('visualizer.webTheme')), 'standard');
      for (const scheme of ['light', 'dark']) {
        await page.emulateMedia({colorScheme: scheme});
        await page.reload();
        await page.locator('.session').first().waitFor();
        assert.equal(await page.evaluate(() => document.documentElement.dataset.theme), 'standard', 'the choice persists');
        assert.equal(await page.locator('#themePicker').inputValue(), 'standard');
        const look = await page.evaluate(() => {
          const css = getComputedStyle(document.body);
          return {font: css.fontFamily, bg: css.backgroundColor, scanlines: getComputedStyle(document.body, '::after').content,
            meta: document.querySelector('meta[name="theme-color"]').content};
        });
        assert.doesNotMatch(look.font, /Press Start|SF Mono/, 'Standard uses the system font');
        assert.equal(look.scanlines, 'none', 'no CRT scanlines in Standard');
        assert.equal(look.bg, scheme === 'light' ? 'rgb(245, 245, 247)' : 'rgb(30, 30, 30)', `Standard follows ${scheme} mode`);
        assert.equal(look.meta, scheme === 'light' ? '#f5f5f7' : '#1e1e1e');
        assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true, 'no horizontal page overflow');
        if (shots) await page.screenshot({path: path.join(shots, `after-standard-${scheme}-${width}.png`), fullPage: true});
      }
      await page.locator('#themePicker').selectOption('retro');
      await page.reload();
      await page.locator('.session').first().waitFor();
      assert.equal(await page.evaluate(() => document.documentElement.hasAttribute('data-theme')), false, 'Retro comes back');
      await page.emulateMedia({colorScheme: 'dark'});
      if (shots) await page.screenshot({path: path.join(shots, `after-retro-${width}.png`), fullPage: true});
    }
    if (!before) {
      for (const theme of ['standard', 'retro']) {
        await page.locator('#themePicker').selectOption(theme);
        payload = dashboardFixture({sameAccount: true});
        const local = payload.machines[0].state;
        local.rateLimitRows = {claudeFiveHour: false, claudeWeekly: true, claudeFable: false,
          codexFiveHour: false, codexWeekly: true};
        const window = percent => ({usagePercent: percent, reportedPercent: percent, isStale: false,
          observedAt: new Date().toISOString(), resetsAt: new Date(Date.now() + 3600000).toISOString()});
        local.rateLimits.claude = {...local.rateLimits.claude, fiveHour: window(3), weekly: window(78), fableWeekly: window(0)};
        const peer = payload.machines[1].state;
        peer.rateLimits.claude = {weeklyAccountCorrelator: local.rateLimits.claude.weeklyAccountCorrelator,
          readHealth: {failureCode: 'expired', attemptedAt: new Date().toISOString()}};
        peer.quotaHistory = [{provider: 'claude', limitID: 'fiveHour', percentage: 3, currentUnknown: true,
          ownershipVerified: true, observedAt: new Date(Date.now() - 259200000).toISOString()}];
        await page.evaluate(() => { selectedMachine = 'all'; });
        await page.evaluate(() => fetchPayload());
        assert.match(await page.locator('#limitsOverview').innerText(), /78%/);
        assert.doesNotMatch(await page.locator('#limitsOverview').innerText(), /Fable · weekly|credential expired|3%/);
        local.rateLimits.claude.fiveHour = window(80);
        await page.evaluate(() => fetchPayload());
        assert.match(await page.locator('#limitsOverview').innerText(), /80%/);
        await page.evaluate(() => { selectedMachine = '1'; render(); });
        assert.doesNotMatch(await page.locator('#limitsOverview').innerText(), /credential expired|3%/);
        peer.rateLimits.claude.weeklyAccountCorrelator = 'different-account';
        await page.evaluate(() => fetchPayload());
        assert.match(await page.locator('#limitsOverview').innerText(), /credential expired/);
        await page.evaluate(() => { selectedMachine = 'all'; render(); });
      }
    }
    assert.deepEqual(errors, []);
    await page.close();
  }
  console.log(`dashboard browser ${before ? 'before captures' : 'checks'} passed (1440 + 390px)`);
} finally { await browser.close(); }
