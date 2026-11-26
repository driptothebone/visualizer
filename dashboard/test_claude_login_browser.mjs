// Synthetic-only check of the 1.3.30 "Waiting for Claude login" state (owner):
// when the app's read-only usage probe finds no usable Claude Code sign-in and
// no Claude window has a fresh reading, the Provider limits card says so
// instead of the Claude rows silently vanishing. A fresh reading (this Mac's or
// a live peer's) still wins, and the state never draws an empty bar.
// PLAYWRIGHT_MODULE=/path/to/playwright/index.mjs node dashboard/test_claude_login_browser.mjs [page.html]
// LOGIN_STATE_SHOTS=/some/dir also writes one screenshot per theme and width.
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import {dashboardFixture} from './test_web_fixture.mjs';
const {chromium} = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const html = fs.readFileSync(process.argv[2] || new URL('./index.html', import.meta.url), 'utf8');
const shots = process.env.LOGIN_STATE_SHOTS || '';

// The first Mac is signed out with only a stale weekly window; the second (another
// account) has a fresh reading and also reports signedOut, which must not show.
function signedOutFixture() {
  const payload = dashboardFixture();
  const desk = payload.machines[0].state.rateLimits['claude'];
  desk.signedOut = true;
  desk.weekly = {isStale: true, observedAt: '2026-10-01T12:00:00Z', resetsAt: '2026-10-02T00:00:00Z'};
  const travel = payload.machines[1].state.rateLimits['claude'];
  travel.signedOut = true;
  travel.weekly.resetsAt = new Date(Date.now() + (2 * 24 + 5) * 3600 * 1000).toISOString();
  return payload;
}

const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_EXECUTABLE});
let cases = 0;
try {
  for (const [theme, scheme] of [['retro', 'dark'], ['standard', 'dark'], ['standard', 'light']]) for (const width of [393, 1280]) {
    const label = `${theme} ${scheme} ${width}px`;
    const page = await browser.newPage({viewport: {width, height: 1200}, reducedMotion: 'reduce', colorScheme: scheme});
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.addInitScript(theme => localStorage.setItem('visualizer.webTheme', theme), theme);
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.pathname === '/') return route.fulfill({contentType: 'text/html', body: html});
      if (url.pathname === '/api/dashboard-state') return route.fulfill({json: signedOutFixture()});
      return route.fulfill({status: 404, json: {error: 'Fixture: no published document'}});
    });
    await page.goto('http://visualizer.fixture/');
    await page.locator('#limitsOverview .limit-machine').first().waitFor({state: 'attached'});
    await page.evaluate(() => document.fonts.ready);
    const cards = await page.evaluate(() => [...document.querySelectorAll('#limitsOverview .limit-machine')].map(card => ({
      title: card.querySelector('.limit-machine-title')?.firstChild?.textContent || '',
      waiting: [...card.querySelectorAll('.quota-waiting')].map(row => ({
        text: row.textContent.replace(/\s+/g, ' ').trim(), tracks: row.querySelectorAll('.track').length,
      })),
      quotas: [...card.querySelectorAll('.quota:not(.quota-waiting) strong')].map(node => node.textContent),
    })));
    const desk = cards.find(card => card.title === 'Fixture Desk machine');
    const travel = cards.find(card => card.title === 'Fixture Travel machine');
    assert.ok(desk, `${label}: the signed-out Mac keeps its limits card`);
    assert.equal(desk.waiting.length, 1, `${label}: one waiting row on the signed-out Mac`);
    assert.match(desk.waiting[0].text, /claude · limits\s*Waiting for Claude login/i, `${label}: the waiting row names the state`);
    assert.equal(desk.waiting[0].tracks, 0, `${label}: the waiting row draws no empty bar`);
    assert.deepEqual(desk.quotas, [], `${label}: the stale window is still not shown as a bar`);
    assert.ok(travel && travel.waiting.length === 0, `${label}: a fresh reading wins over the signed-out flag`);
    assert.deepEqual(travel.quotas.map(text => text.toLowerCase()), ['claude · weekly'], `${label}: the fresh row still shows`);
    assert.deepEqual(errors, [], `${label}: page errors`);
    if (shots) {
      fs.mkdirSync(shots, {recursive: true});
      await page.locator('#limitsOverview').screenshot({path: path.join(shots, `web-claude-login-${theme}${theme === 'standard' ? `-${scheme}` : ''}-${width}.png`)});
    }
    cases++;
    await page.close();
  }
} finally {
  await browser.close();
}
console.log(`claude login state: ${cases} cases pass`);
