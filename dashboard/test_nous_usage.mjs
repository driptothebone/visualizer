// Real page, synthetic responses only. All requests are fulfilled in memory.
import fs from 'node:fs';
import assert from 'node:assert/strict';
import test from 'node:test';
import {dashboardFixture, usageFixture} from './test_web_fixture.mjs';
const {chromium} = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');

for (const locale of ['en-US', 'fr-FR']) {
  for (const theme of ['standard', 'retro']) {
    for (const width of [390, 1440]) {
      test(`Nous usage windows ${locale} ${theme} ${width}`, async () => {
        const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_EXECUTABLE});
        try {
          const page = await browser.newPage({locale, viewport: {width, height: 1000}, reducedMotion: 'reduce'});
          const errors = [];
          page.on('pageerror', e => errors.push(e.message));
          const payload = dashboardFixture();
          const now = Date.now();
          const local = payload.machines[0].state;
          const peer = payload.machines[1].state;
          const window = () => ({observedAt: new Date(now - 2000).toISOString(), currentUnknown: false,
            pausedReason: 'payment_past_due', gauges: [
              {id: 'day', scope: 'all', label: 'Today', used_bp: 7612, resets_at_ms: now + 3600000},
              {id: 'top_tier', scope: 'top_tier', label: 'Large models', used_bp: 10000, resets_at_ms: null},
              {id: 'burst', scope: 'all', label: 'Custom window', used_bp: 0, resets_at_ms: now + 3600000},
            ]});
          local.nousUsageWindow = window();
          await page.route('**/*', route => {
            const url = new URL(route.request().url());
            assert.equal(route.request().method(), 'GET');
            if (url.pathname === '/') return route.fulfill({contentType: 'text/html', body: html});
            if (url.pathname === '/api/dashboard-state') return route.fulfill({json: payload});
            if (url.pathname === '/api/usage') return route.fulfill({json: usageFixture});
            if (url.pathname.startsWith('/blobworld/vendor/')) {
              const file = new URL('../visualizer/visualizer/BlobWorldWeb' + url.pathname.replace('/blobworld', ''), import.meta.url);
              if (fs.existsSync(file)) return route.fulfill({body: fs.readFileSync(file)});
            }
            return route.fulfill({status: 404, json: {error: 'fixture only'}});
          });
          await page.goto('http://visualizer.fixture/');
          await page.locator('.nous-gauge').first().waitFor();
          await page.locator('#themePicker').selectOption(theme);
          const french = locale.startsWith('fr');
          assert.equal(await page.locator('.nous-gauge').count(), 3);
          assert.match(await page.locator('.nous-gauge[data-gauge="day"]').innerText(), french ? /76,12% utilisé/ : /76\.12% used/);
          assert.match(await page.locator('.nous-gauge[data-gauge="top_tier"]').innerText(), french ? /Modèles haut de gamme/ : /Top-tier models/);
          assert.match(await page.locator('.nous-gauge[data-gauge="top_tier"]').innerText(), french ? /Réinitialisation inconnue/ : /Reset time unknown/);
          assert.match(await page.locator('.nous-paused').innerText(), french ? /paiement en retard/ : /payment past due/);
          const bar = await page.locator('[data-gauge="day"] .track > div').evaluate(el => ({width: el.getBoundingClientRect().width, height: el.getBoundingClientRect().height}));
          assert.ok(bar.width > 10 && bar.height > 0, 'a real used-percentage bar must render');
          const geometry = await page.locator('[data-gauge="day"] .quota-head').evaluate(el => {
            const a = el.querySelector('strong').getBoundingClientRect(), b = el.querySelector('span').getBoundingClientRect();
            return {labelRight: a.right, valueLeft: b.left};
          });
          assert.ok(geometry.labelRight <= geometry.valueLeft, 'label and percentage must not overlap');
          assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);

          local.rateLimitRows = {nousGauges: false};
          await page.evaluate(() => fetchPayload());
          assert.equal(await page.locator('.nous-gauge').count(), 1, 'only the current >=80% row overrides hidden');
          local.nousUsageWindow.currentUnknown = true;
          await page.evaluate(() => fetchPayload());
          assert.equal(await page.locator('.nous-limits').count(), 0, 'history never overrides hidden');
          local.rateLimitRows.nousGauges = true;
          local.nousUsageWindow.observedAt = new Date(now - 2 * 86400000).toISOString();
          await page.evaluate(() => fetchPayload());
          assert.equal(await page.locator('.nous-gauge.quota-history').count(), 3);
          assert.match(await page.locator('.nous-limits').innerText(), french ? /dernière valeur · valeur actuelle inconnue/ : /last known · current unknown/);
          assert.equal(await page.locator('.nous-gauge .fill').count(), 0);

          local.nousUsageWindow = window();
          local.nousUsageWindow.gauges[0].resets_at_ms = now - 1000;
          await page.evaluate(() => fetchPayload());
          assert.match(await page.locator('[data-gauge="day"]').innerText(), french ? /Réinitialisation passée/ : /Reset passed/);
          assert.equal(await page.locator('[data-gauge="day"].quota-history').count(), 1);

          // Bad entries and unknown pause messages cannot become displayed claims.
          local.nousUsageWindow = window();
          local.nousUsageWindow.pausedReason = 'PRIVATE-DETAIL';
          local.nousUsageWindow.gauges.push(
            {id: 'bad', scope: 'future', label: 'PRIVATE-DETAIL', used_bp: 100},
            {id: 'bool', scope: 'all', used_bp: true},
            {id: 'overflow', scope: 'all', used_bp: 10001},
            {id: 'day', scope: 'all', used_bp: 10000});
          await page.evaluate(() => fetchPayload());
          assert.equal(await page.locator('.nous-gauge').count(), 3);
          assert.doesNotMatch(await page.locator('.nous-limits').innerText(), /PRIVATE-DETAIL/);
          local.nousUsageWindow.gauges = [];
          local.nousUsageWindow.pausedReason = 'payment_past_due';
          await page.evaluate(() => fetchPayload());
          assert.equal(await page.locator('.nous-limits').count(), 0, 'empty success supersedes old rows');
          delete local.nousUsageWindow;
          await page.evaluate(() => fetchPayload());
          assert.equal(await page.locator('.nous-limits').count(), 0, 'stock/old Hermes adds nothing');

          peer.nousUsageWindow = window();
          local.rateLimitRows.nousGauges = false;
          await page.evaluate(() => {selectedMachine = '1'; return fetchPayload();});
          assert.equal(await page.locator('.nous-gauge').count(), 1, 'serving Mac preference applies to peer tab');
          payload.machines[1].status = 'stale';
          await page.evaluate(() => fetchPayload());
          assert.equal(await page.locator('.nous-gauge').count(), 0, 'stale machine cannot force hidden rows');
          local.rateLimitRows.nousGauges = true;
          await page.evaluate(() => fetchPayload());
          assert.equal(await page.locator('.nous-gauge.quota-history').count(), 3);
          assert.deepEqual(errors, []);
          await page.close();
        } finally { await browser.close(); }
      });
    }
  }
}
