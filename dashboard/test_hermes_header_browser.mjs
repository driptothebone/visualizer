// In-memory routes only: never reads the installed app or opens a listener.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
const {chromium} = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const state = JSON.parse(fs.readFileSync(new URL('../Tests/Fixtures/golden/hermes-header-counts.json', import.meta.url)));
const payload = {machines: [{name: 'Fixture Mac', origin: 'local', status: 'live', state}],
  local: {status: 'live'}, peer: {enabled: false}};
const baseline = process.env.VISUALIZER_HEADER_BASELINE_HTML;

for (const theme of ['standard', 'retro']) {
  test(`${theme}: Hermes header agrees with visible top-level rows at phone and desktop widths`, async () => {
    const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_EXECUTABLE});
    try {
      for (const width of [390, 1440]) {
        async function load(source) {
          const page = await browser.newPage({viewport: {width, height: 1000}, reducedMotion: 'reduce'});
          await page.addInitScript(theme => localStorage.setItem('visualizer.webTheme', theme), theme);
          await page.route('**/*', route => {
            const url = new URL(route.request().url());
            if (url.pathname === '/') return route.fulfill({contentType: 'text/html', body: source});
            if (url.pathname === '/api/dashboard-state') return route.fulfill({json: payload});
            if (url.pathname.startsWith('/blobworld/vendor/')) {
              const font = new URL('../visualizer/visualizer/BlobWorldWeb' + url.pathname.replace('/blobworld', ''), import.meta.url);
              if (fs.existsSync(font)) return route.fulfill({body: fs.readFileSync(font)});
            }
            return route.fulfill({status: 404, json: {error: 'Fixture only'}});
          });
          await page.goto('http://visualizer.fixture/');
          await page.locator('.provider-header').waitFor();
          await page.evaluate(() => document.fonts.ready);
          return page;
        }
        const page = await load(html);
        const header = page.locator('.provider-header');
        const topRows = page.locator('.provider-body > .session');
        assert.match(await header.innerText(), /8 sessions/i);
        assert.equal(await topRows.count(), 8);
        for (const row of await topRows.all()) assert.equal(await row.isVisible(), true);
        assert.equal(await topRows.locator(':scope > .session-head .state.working').count(), 4);
        assert.equal((await topRows.locator(':scope > .session-head .state').allTextContents())
          .filter(label => /^available/i.test(label)).length, 4);
        // An aggregate exposes conversation detail without changing provider row counts.
        await page.locator('.session[data-profile-id] > .session-head .session-toggle').click();
        assert.match(await header.innerText(), /8 sessions/i);
        assert.equal(await topRows.count(), 8);
        await page.locator('.session[data-profile-id] > .session-head .session-toggle').click();
        if (baseline) {
          const before = await load(fs.readFileSync(baseline, 'utf8'));
          const after = await load(html);
          assert.match(await before.locator('.provider-header').innerText(), /9 sessions/i);
          // Compare fresh pages, not pointer/focus/scroll state left by disclosure clicks.
          // Normalizing only the changed counter must leave identical rendered pixels.
          for (const candidate of [before, after]) {
            await candidate.locator('.provider-header > span').first().evaluate(node => { node.textContent = '8 sessions'; });
            await candidate.mouse.move(0, 0);
            await candidate.evaluate(() => document.activeElement?.blur());
          }
          const afterPixels = await after.locator('#machines').screenshot({animations: 'disabled'});
          const beforePixels = await before.locator('#machines').screenshot({animations: 'disabled'});
          assert.ok(afterPixels.equals(beforePixels),
            `${theme} ${width}px: no pixels changed outside the count text`);
          await before.close();
          await after.close();
        }
        await page.close();
      }
    } finally { await browser.close(); }
  });
}
