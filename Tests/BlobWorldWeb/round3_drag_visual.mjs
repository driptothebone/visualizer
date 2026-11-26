#!/usr/bin/env node
// Round 3 visual pass for the Blob World "seizure" (owner: "I was able to
// reproduce it when you move them around"). Drives the REAL scene headless,
// fills it with a fixed crowd, drags one blob into the middle with the mouse,
// drops it, and saves: the field before the drag, right after the drop, and a
// motion-trail picture of the next 8 seconds (a wandering blob leaves a long
// trail; a seizing one leaves a dot). It also prints, per blob, how often it
// stood still for a whole second.
//
// No server: every request is answered from disk by request interception, so
// nothing binds a port. Uses an already installed Playwright (never installs).
//
// Run: PLAYWRIGHT_MODULE=/path/to/playwright/index.mjs \
//      CHROMIUM=/path/to/chrome-headless-shell \
//      node Tests/BlobWorldWeb/round3_drag_visual.mjs <web-root> <out-dir> <tag> [sessions]
import fs from "node:fs";
import path from "node:path";

const [webRootArg, outDir, tag, sessionArg] = process.argv.slice(2);
const webRoot = path.resolve(webRootArg ?? "");
if (!webRootArg || !outDir || !tag) throw new Error("usage: <web-root> <out-dir> <tag> [sessions]");
const { chromium } = await import(process.env.PLAYWRIGHT_MODULE);
fs.mkdirSync(outDir, { recursive: true });

// A synthetic fixture world, plus extra sessions for a crowd.
const FIXTURE_WORLD = [
  ["d0000", "claude", "available"], ["d00000000000001", "claude", "available"],
  ["d00000000000000002", "codex", "available"], ["d000000000000000003", "codex", "available"],
  ["d00000000000004", "codex", "available"], ["S01", "hermes", "working"],
  ["P01", "hermes", "available"], ["C001", "hermes", "available"], ["F00001", "hermes", "available"],
  ["B01", "hermes", "available"], ["J001", "hermes", "available"],
];
const total = Number(sessionArg ?? FIXTURE_WORLD.length);
const rows = [...FIXTURE_WORLD];
for (let i = 0; rows.length < total; i += 1) {
  rows.push([`session-${i}`, ["claude", "codex", "hermes"][i % 3], i % 4 ? "available" : "working"]);
}
const state = {
  sessions: rows.slice(0, total).map(([displayName, provider, status], index) => ({
    id: `session-id-${index}`, provider, displayName, status, contextFraction: 0.5,
    children: [], backgroundTasks: [],
  })),
};

const TYPES = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".ttf": "font/ttf", ".png": "image/png", ".json": "application/json" };
const browser = await chromium.launch({ executablePath: process.env.CHROMIUM });
const page = await browser.newPage({ viewport: { width: 488, height: 420 }, deviceScaleFactor: 2 });
// Capture the Phaser game the page creates so positions can be read.
await page.addInitScript(() => {
  let phaser;
  Object.defineProperty(window, "Phaser", {
    configurable: true,
    get: () => phaser,
    set(value) {
      const Game = value.Game;
      value.Game = function (config) { const game = new Game(config); window.__blobGame = game; return game; };
      value.Game.prototype = Game.prototype;
      phaser = value;
    },
  });
});
await page.route("http://blobworld.test/**", async (route) => {
  const url = new URL(route.request().url());
  if (url.pathname === "/state") return route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify(state) });
  // Model an ABSENT lane, not an invalid-JSON error caption that consumes
  // the crowd's motion area (the browser now correctly reveals mounted strips).
  if (url.pathname === "/api/fleet") return route.fulfill({ status: 404, contentType: "application/json", body: JSON.stringify({
    schemaVersion: 1, generator: "visualizer.fleet-hub-summary", state: "unavailable",
    stateLabel: "Unavailable", stateReason: "summary_not_present", localOnly: true, freshnessWindowSeconds: 300,
  }) });
  if (url.pathname.startsWith("/api/")) return route.fulfill({ status: 404, body: "" });
  const file = path.join(webRoot, decodeURIComponent(url.pathname === "/" ? "/index.html" : url.pathname));
  if (!file.startsWith(path.resolve(webRoot)) || !fs.existsSync(file)) return route.fulfill({ status: 404, body: "" });
  return route.fulfill({ status: 200, contentType: TYPES[path.extname(file)] ?? "application/octet-stream", body: fs.readFileSync(file) });
});
await page.goto("http://blobworld.test/?compact=1");
await page.waitForFunction(() => window.__blobGame?.scene?.scenes?.[0]?.nodes?.size > 0, null, { timeout: 15000 });

const positions = () => page.evaluate(() => [...window.__blobGame.scene.scenes[0].nodes.values()]
  .map((view) => ({ label: view.node.label, x: view.container.x, y: view.container.y })));

await page.waitForTimeout(6000); // let the field wander a while first
await page.screenshot({ path: path.join(outDir, `${tag}-1-crowd.png`) });

const s01 = (await positions()).find((blob) => blob.label === "S01");
await page.mouse.move(s01.x, s01.y);
await page.mouse.down();
const steps = 45;
for (let i = 1; i <= steps; i += 1) {
  await page.mouse.move(s01.x + (244 - s01.x) * i / steps, s01.y + (210 - s01.y) * i / steps);
  await page.waitForTimeout(33);
}
await page.waitForTimeout(1500); // hold it in the crowd
await page.mouse.up();
await page.waitForTimeout(300);
await page.screenshot({ path: path.join(outDir, `${tag}-2-after-drop.png`) });

// Trails: sample every 100 ms for 8 s after the drop.
const samples = [];
for (let i = 0; i < 80; i += 1) {
  samples.push(await positions());
  await page.waitForTimeout(100);
}
const report = samples[0].map((blob, index) => {
  const track = samples.map((frame) => frame[index]);
  let stuck = 0;
  let windows = 0;
  for (let start = 0; start + 10 < track.length; start += 2) {
    windows += 1;
    if (Math.hypot(track[start + 10].x - track[start].x, track[start + 10].y - track[start].y) < 3) stuck += 1;
  }
  return { label: blob.label, stuckShare: stuck / windows, track: track.map(({ x, y }) => [x, y]) };
});
await page.evaluate((tracks) => {
  const canvas = document.createElement("canvas");
  canvas.width = innerWidth * 2;
  canvas.height = innerHeight * 2;
  Object.assign(canvas.style, { position: "fixed", inset: "0", width: "100%", height: "100%", zIndex: 9999, pointerEvents: "none" });
  const context = canvas.getContext("2d");
  context.scale(2, 2);
  context.lineWidth = 2;
  for (const { track, stuckShare } of tracks) {
    context.strokeStyle = stuckShare > 0.25 ? "#ff3b3b" : "#ffe14d";
    context.beginPath();
    track.forEach(([x, y], i) => (i ? context.lineTo(x, y) : context.moveTo(x, y)));
    context.stroke();
    const [x, y] = track[track.length - 1];
    context.fillStyle = context.strokeStyle;
    context.fillRect(x - 3, y - 3, 6, 6);
  }
  document.body.appendChild(canvas);
}, report);
await page.screenshot({ path: path.join(outDir, `${tag}-3-trails-8s-after-drop.png`) });
await browser.close();

const stuckBlobs = report.filter((blob) => blob.stuckShare > 0.25);
console.log(`${tag}: ${report.length} blobs; stood still >25% of seconds after the drop: ${stuckBlobs.length}`);
for (const blob of report) console.log(`  ${blob.label.padEnd(22)} still ${Math.round(blob.stuckShare * 100)}% of seconds`);
