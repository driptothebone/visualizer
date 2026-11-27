#!/usr/bin/env node
// Web dashboard screenshot comparison (issue #43). Renders the REAL
// dashboard/index.html with the committed synthetic fixtures — no listener, no
// installed app, no real usage data, no secrets: Playwright answers the page's
// GET requests in memory — in both themes (Retro CRT, Standard light and dark)
// at desktop and phone width, and compares each capture with the committed
// baseline under Tests/Fixtures/dashboard-screenshots/.
//
// Run it through scripts/dashboard_screenshots.sh, which pins the browser and
// fonts in the official Playwright container so local and GitHub captures are
// rendered by the same build. Direct use:
//   PLAYWRIGHT_MODULE=/path/to/playwright/index.mjs node scripts/dashboard_screenshots.mjs [--update]
// --update rewrites the baselines instead of comparing.
// On a mismatch the baseline, the new capture and a diff image land in
// .build/dashboard-screenshots/ and the script exits 1.
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {dashboardFixture, usageFixture, drilldownFixture, historyFixture} from '../dashboard/test_web_fixture.mjs';

const {chromium} = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const baselines = path.join(repo, 'Tests/Fixtures/dashboard-screenshots');
const out = path.join(repo, '.build/dashboard-screenshots');
const update = process.argv.includes('--update');
const html = fs.readFileSync(path.join(repo, 'dashboard/index.html'), 'utf8');

// Fixed clock: "just now", reset countdowns and the footer time never move.
const NOW = '2026-10-02T12:05:00Z';
// Tolerance: a pixel counts as changed when a colour channel moves by more
// than PIXEL_THRESHOLD (anti-aliasing noise stays under it); a capture fails
// when more than MAX_CHANGED_RATIO of its pixels changed, or its size changed.
// Two runs in the same container on the same CPU type are pixel-identical; at
// 0.2% a changed Standard accent colour (0.12% of the desktop page) slipped
// through, so the limit sits well below that.
const PIXEL_THRESHOLD = 40;
const MAX_CHANGED_RATIO = 0.0005;

const WIDTHS = [
  {name: 'desktop', width: 1440, height: 1000}, {name: 'phone', width: 390, height: 844},
  ...['drilldown', 'separate'].map(block => ({name: `phone-${block}`, width: 390, height: 844, block})),
];
const THEMES = [
  {name: 'retro', theme: 'retro', colorScheme: 'dark'},
  {name: 'standard-light', theme: 'standard', colorScheme: 'light'},
  {name: 'standard-dark', theme: 'standard', colorScheme: 'dark'},
];

function payload() {
  const fixture = dashboardFixture();
  // The shared fixture's far-future reset (year 2999) keeps unit tests from
  // expiring, but on screen it reads "resets in 355383d". The README shows
  // these captures, so give the weekly limit a realistic reset relative to NOW.
  const resetsAt = new Date(Date.parse(NOW) + (3 * 24 + 5) * 3600 * 1000).toISOString();
  for (const machine of fixture.machines) {
    machine.state.generatedAt = NOW;
    for (const limits of Object.values(machine.state.rateLimits || {})) {
      for (const window of Object.values(limits || {})) {
        if (window && typeof window === 'object' && window.resetsAt) window.resetsAt = resetsAt;
      }
    }
  }
  return fixture;
}

// The README shows the full-page captures, so the Usage history chart gets a
// synthetic 90-day history ending on NOW's day (the shared fixture ends on the
// real today) instead of the "no usage history yet" empty state.
function history() {
  const fixture = historyFixture(90);
  const end = new Date(NOW);
  const key = offset => new Date(Date.UTC(end.getUTCFullYear(), end.getUTCMonth(), end.getUTCDate() - offset)).toISOString().slice(0, 10);
  fixture.days.forEach((row, index) => { row.day = key(fixture.days.length - 1 - index); });
  fixture.firstDay = fixture.days[0].day;
  fixture.lastDay = fixture.days[fixture.days.length - 1].day;
  fixture.generatedAt = NOW;
  return fixture;
}

async function capture(browser, size, look) {
  const context = await browser.newContext({
    viewport: {width: size.width, height: size.height}, deviceScaleFactor: 1,
    colorScheme: look.colorScheme, reducedMotion: 'reduce', locale: 'en-US', timezoneId: 'UTC',
  });
  const page = await context.newPage();
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  await page.clock.setFixedTime(new Date(NOW));
  await page.addInitScript(theme => localStorage.setItem('visualizer.webTheme', theme), look.theme);
  await page.route('**/*', async route => {
    const url = new URL(route.request().url());
    if (route.request().method() !== 'GET') return route.abort();
    if (url.pathname === '/') return route.fulfill({contentType: 'text/html', body: html});
    if (url.pathname === '/api/dashboard-state') return route.fulfill({json: payload()});
    if (url.pathname === '/api/usage') return route.fulfill({json: size.block ? drilldownFixture() : usageFixture});
    if (url.pathname === '/api/usage-history') return route.fulfill({json: history()});
    if (url.pathname.startsWith('/blobworld/vendor/')) {
      const file = path.join(repo, 'visualizer/visualizer/BlobWorldWeb', url.pathname.replace('/blobworld', ''));
      if (fs.existsSync(file)) return route.fulfill({body: fs.readFileSync(file)});
    }
    return route.fulfill({status: 404, json: {error: 'Fixture: no published document'}});
  });
  await page.goto('http://visualizer.fixture/');
  await page.locator('.session').first().waitFor();
  await page.locator('#historyChart svg').waitFor();
  if (size.block) {
    // The web page no longer ships a Usage reports section (owner 2026-10-04), so
    // mount one for the cropped usage blocks only, as dashboard/test_drilldown_browser.mjs
    // does. Full-page captures (shown in the README) stay what the page really shows.
    await page.evaluate(() => { if (!document.getElementById('usage')) { const s = document.createElement('section'); s.className = 'usage'; s.id = 'usage'; document.querySelector('main').append(s); } return fetchUsage(); });
    await page.locator('#usage .usage-block').first().waitFor();
  }
  await page.evaluate(() => document.fonts.ready);
  const theme = await page.evaluate(() => document.documentElement.dataset.theme || 'retro');
  if (theme !== look.theme) throw new Error(`${look.name}: the page wore ${theme}`);
  const png = size.block
    ? await page.locator(`[data-block="${size.block}"]`).screenshot({animations: 'disabled', caret: 'hide',
            // The sticky top bar would otherwise cover the cropped block.
            style: '.topbar { position: static !important; }'})
    : await page.screenshot({fullPage: true, animations: 'disabled', caret: 'hide'});
  await context.close();
  if (errors.length) throw new Error(`${look.name} ${size.name}: page errors: ${errors.join('; ')}`);
  return png;
}

// Pixel comparison inside the same Chromium: no image library needed.
async function compare(page, baseline, actual) {
  return page.evaluate(async ({baseline, actual, threshold}) => {
    const load = async data => {
      const image = new Image();
      image.src = `data:image/png;base64,${data}`;
      await image.decode();
      const canvas = new OffscreenCanvas(image.width, image.height);
      const context = canvas.getContext('2d');
      context.drawImage(image, 0, 0);
      return {width: image.width, height: image.height, data: context.getImageData(0, 0, image.width, image.height).data};
    };
    const [a, b] = await Promise.all([load(baseline), load(actual)]);
    const width = Math.max(a.width, b.width), height = Math.max(a.height, b.height);
    const diff = new OffscreenCanvas(width, height);
    const context = diff.getContext('2d');
    const pixels = context.createImageData(width, height);
    let changed = 0;
    for (let y = 0; y < height; y++) {
      for (let x = 0; x < width; x++) {
        const o = (y * width + x) * 4;
        const inA = x < a.width && y < a.height, inB = x < b.width && y < b.height;
        const ia = (y * a.width + x) * 4, ib = (y * b.width + x) * 4;
        let delta = 255;
        if (inA && inB) delta = Math.max(...[0, 1, 2, 3].map(c => Math.abs(a.data[ia + c] - b.data[ib + c])));
        if (delta > threshold) {
          changed++;
          pixels.data.set([255, 0, 64, 255], o);
        } else {
          // Faded baseline as context under the red changes.
          const grey = inA ? (a.data[ia] + a.data[ia + 1] + a.data[ia + 2]) / 3 : 0;
          pixels.data.set([grey, grey, grey, 60], o);
        }
      }
    }
    context.putImageData(pixels, 0, 0);
    const blob = await diff.convertToBlob({type: 'image/png'});
    const bytes = new Uint8Array(await blob.arrayBuffer());
    let binary = '';
    for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
    return {sameSize: a.width === b.width && a.height === b.height,
      baselineSize: `${a.width}x${a.height}`, actualSize: `${b.width}x${b.height}`,
      changed, total: width * height, diff: btoa(binary)};
  }, {baseline: baseline.toString('base64'), actual: actual.toString('base64'), threshold: PIXEL_THRESHOLD});
}

const browser = await chromium.launch({headless: true});
let failures = 0;
try {
  fs.rmSync(out, {recursive: true, force: true});
  if (update) fs.mkdirSync(baselines, {recursive: true});
  const scratch = await browser.newPage();
  for (const size of WIDTHS) {
    for (const look of THEMES) {
      const name = `${look.name}-${size.name}.png`;
      const actual = await capture(browser, size, look);
      const baselinePath = path.join(baselines, name);
      if (update) {
        fs.writeFileSync(baselinePath, actual);
        console.log(`baseline written: ${name}`);
        continue;
      }
      if (!fs.existsSync(baselinePath)) {
        failures++;
        fs.mkdirSync(out, {recursive: true});
        fs.writeFileSync(path.join(out, `actual-${name}`), actual);
        console.log(`FAIL ${name}: no committed baseline (run with --update and review it)`);
        continue;
      }
      const baseline = fs.readFileSync(baselinePath);
      const result = await compare(scratch, baseline, actual);
      const ratio = result.changed / result.total;
      const ok = result.sameSize && ratio <= MAX_CHANGED_RATIO;
      const detail = `${result.changed} of ${result.total} pixels changed (${(ratio * 100).toFixed(3)}%, limit ${(MAX_CHANGED_RATIO * 100).toFixed(2)}%)` +
        (result.sameSize ? '' : `; size ${result.baselineSize} became ${result.actualSize}`);
      console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}: ${detail}`);
      if (!ok) {
        failures++;
        fs.mkdirSync(out, {recursive: true});
        fs.writeFileSync(path.join(out, `baseline-${name}`), baseline);
        fs.writeFileSync(path.join(out, `actual-${name}`), actual);
        fs.writeFileSync(path.join(out, `diff-${name}`), Buffer.from(result.diff, 'base64'));
      }
    }
  }
} finally {
  await browser.close();
}
if (failures) {
  console.log(`${failures} screenshot(s) differ from the baselines; see ${path.relative(repo, out)}/`);
  process.exit(1);
}
console.log(update ? 'dashboard screenshot baselines updated' : 'dashboard screenshots match the baselines');
