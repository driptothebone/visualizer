// Synthetic mobile Chromium regression: mobile layout-viewport expansion can
// hide overlay controls even when ordinary desktop viewport tests pass.
// Uses only routed repository resources; no listener, installed app or network.
// PLAYWRIGHT_MODULE=/path/to/playwright/index.mjs node dashboard/test_blob_phone_browser.mjs [shots-dir]
// DASHBOARD_SOURCE_REF optionally renders an older Git revision for RED/baseline evidence.
import fs from 'node:fs';
import path from 'node:path';
import {execFileSync} from 'node:child_process';
import assert from 'node:assert/strict';
import {dashboardFixture, historyFixture} from './test_web_fixture.mjs';
const {chromium} = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const root = new URL('../', import.meta.url);
const ref = process.env.DASHBOARD_SOURCE_REF;
const read = file => ref ? execFileSync('git', ['show', `${ref}:${file}`], {cwd: root, maxBuffer: 4 * 1024 * 1024}) : fs.readFileSync(new URL(file, root));
const html = read('dashboard/index.html');
// The context-tier provenance is published by real producers but absent from
// the older browser fixture. Its sentence must wrap; it is not a value/unit.
const history = historyFixture(210);
history.metrics.push('pricingEstimate_contextTierUnknown');
for (const day of history.days) {
  day.total.push(8);
  for (const dimension of Object.keys(history.dimensions)) for (const vector of day[dimension]) vector.push(2);
}
const shots = process.argv[2];
if (shots) fs.mkdirSync(shots, {recursive: true});
const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_EXECUTABLE});
const results = [], failures = [];
try {
  for (const theme of ['retro', 'standard']) for (const viewport of [{width: 390, height: 844}, {width: 360, height: 780}]) {
    const context = await browser.newContext({viewport, isMobile: true, hasTouch: true, deviceScaleFactor: 3,
      reducedMotion: 'reduce', colorScheme: 'dark'});
    await context.addInitScript(value => {
      localStorage.setItem('visualizer.webTheme', value);
      // Seed the actual scene's procedural layout, not a replacement canvas.
      let seed = 17;
      Math.random = () => ((seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) / 4294967296);
    }, theme);
    const page = await context.newPage(), errors = [];
    page.on('pageerror', error => errors.push(error.message));
    const fixture = dashboardFixture();
    const state = {...fixture.machines[0].state, sessions: Array.from({length: 8}, (_, i) => ({
      ...fixture.machines[0].state.sessions[0], id: `fixture-blob-${i}`, displayName: `Build ${i + 1}`,
    }))};
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      assert.equal(url.hostname, 'visualizer.fixture', 'all resources stay fixture-only');
      if (url.pathname === '/') return route.fulfill({contentType: 'text/html', body: html});
      if (url.pathname === '/api/dashboard-state') return route.fulfill({json: fixture});
      if (url.pathname === '/api/usage-history') return route.fulfill({json: history});
      if (url.pathname === '/state') return route.fulfill({json: state});
      if (url.pathname.startsWith('/blobworld/')) {
        const relative = url.pathname.slice('/blobworld/'.length) || 'index.html';
        const file = `visualizer/visualizer/BlobWorldWeb/${relative}`;
        if (fs.existsSync(new URL(file, root))) {
          let body = read(file);
          if (relative === 'main.js') body = Buffer.from(body.toString().replace('game = new Phaser.Game(config);',
            'game = new Phaser.Game(config); globalThis.fixtureGame = game;'));
          const contentType = relative.endsWith('.html') ? 'text/html' : relative.endsWith('.js') ? 'text/javascript' : 'application/octet-stream';
          return route.fulfill({contentType, body});
        }
      }
      return route.fulfill({status: 404, json: {error: 'Fixture: no published document'}});
    });
    await page.goto('http://visualizer.fixture/');
    await page.locator('.session').first().waitFor();
    await page.locator('#historyChart svg').waitFor();
    await page.evaluate(() => document.fonts.ready);
    const main = await page.evaluate(() => ({width: innerWidth, scrollWidth: document.documentElement.scrollWidth,
      visualWidth: visualViewport.width, scale: visualViewport.scale,
      overflowing: [...document.querySelectorAll('body *')].filter(el => el.getBoundingClientRect().right > screen.width + 1)
        .map(el => ({tag: el.tagName, class: el.className, width: el.getBoundingClientRect().width})).slice(0, 20)}));
    const label = `${ref || 'after'}-${theme}-${viewport.width}`;
    if (shots) await page.screenshot({path: path.join(shots, `${label}-dashboard.png`)});
    await page.locator('#blobWorldOpen').click();
    await page.locator('#blobWorldOverlay').waitFor();
    const frame = page.frameLocator('#blobWorldFrame');
    await frame.locator('canvas').waitFor();
    const sceneFrame = page.frames().find(item => item.url().includes('/blobworld/'));
    await sceneFrame.waitForFunction(() => globalThis.fixtureGame?.scene.scenes[0]?.nodes?.size === 8);
    await sceneFrame.waitForFunction(() => !document.getElementById('blob-loading'));
    const overlay = await page.evaluate(() => {
      const box = selector => {
        const r = document.querySelector(selector).getBoundingClientRect();
        return {left: r.left, right: r.right, top: r.top, bottom: r.bottom, width: r.width, height: r.height};
      };
      return {width: innerWidth, height: innerHeight, scrollWidth: document.documentElement.scrollWidth,
        overlay: box('#blobWorldOverlay'), bar: box('.blob-overlay-bar'), frame: box('#blobWorldFrame'),
        buttons: ['#blobWorldAwake', '#blobWorldNames', '#blobWorldClose'].map(box)};
    });
    const scene = await sceneFrame.evaluate(() => {
      const game = globalThis.fixtureGame, scene = game.scene.scenes[0], rect = game.canvas.getBoundingClientRect();
      game.loop.sleep();
      return {width: innerWidth, height: innerHeight, scrollWidth: document.documentElement.scrollWidth,
        canvas: {width: rect.width, height: rect.height}, game: {width: game.scale.width, height: game.scale.height},
        blobs: [...scene.nodes.values()].map(view => ({x: view.container.x, y: view.container.y}))};
    });
    if (shots) await page.screenshot({path: path.join(shots, `${label}-overlay.png`)});
    results.push({label, viewport, main, overlay, scene, errors});
    try {
      assert.equal(main.scrollWidth, viewport.width, `${label}: main page must not overflow`);
      assert.equal(main.width, viewport.width, `${label}: mobile layout viewport must not expand`);
      assert.equal(overlay.scrollWidth, viewport.width, `${label}: overlay must not overflow`);
      assert.equal(overlay.width, viewport.width, `${label}: overlay layout viewport must not expand`);
      for (const button of overlay.buttons) {
        assert.ok(button.left >= 0 && button.right <= viewport.width && button.top >= 0 && button.bottom <= viewport.height,
          `${label}: every overlay button is fully visible: ${JSON.stringify(button)}`);
      }
      assert.equal(overlay.frame.width, viewport.width, `${label}: iframe fills visible width`);
      assert.ok(Math.abs(overlay.frame.top - overlay.bar.bottom) < 1, `${label}: iframe starts below bar`);
      assert.ok(Math.abs(overlay.frame.bottom - viewport.height) < 1, `${label}: iframe fills remaining height`);
      assert.equal(scene.scrollWidth, viewport.width, `${label}: scene must not overflow`);
      assert.equal(scene.canvas.width, overlay.frame.width, `${label}: real canvas fills iframe width`);
      assert.ok(Math.abs(scene.canvas.height - overlay.frame.height) < 1, `${label}: real canvas fills iframe height`);
      assert.equal(scene.game.width, viewport.width, `${label}: scene uses visible coordinates`);
      assert.equal(scene.blobs.length, 8, `${label}: all fixture blobs render`);
      for (const blob of scene.blobs) assert.ok(blob.x >= 0 && blob.x <= viewport.width && blob.y >= 0 && blob.y <= scene.height,
        `${label}: blobs stay within the visible field`);
      const xs = scene.blobs.map(blob => blob.x), ys = scene.blobs.map(blob => blob.y);
      assert.ok(Math.max(...xs) - Math.min(...xs) > viewport.width * .4, `${label}: blobs spread horizontally`);
      assert.ok(Math.max(...ys) - Math.min(...ys) > scene.height * .4, `${label}: blobs spread vertically`);
      assert.deepEqual(errors, [], `${label}: no page errors`);
    } catch (error) { failures.push(error.message); }
    await context.close();
  }
} finally { await browser.close(); }
if (shots) fs.writeFileSync(path.join(shots, `${ref || 'after'}-metrics.json`), JSON.stringify(results, null, 2) + '\n');
console.log(JSON.stringify(results));
assert.deepEqual(failures, [], 'mobile Blob World geometry');
console.log('Blob World phone: 4 mobile cases pass (390×844 + 360×780, Retro + Standard, DPR 3)');
