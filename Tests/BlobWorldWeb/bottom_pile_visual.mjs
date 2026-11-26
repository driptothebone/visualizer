#!/usr/bin/env node
// Fixture-only real Phaser render of the deterministic bottom-pile simulation.
// No listener, downloads or installed app. Optional Git ref serves that revision's
// web sources directly from git show (no second checkout / copied vendor tree).
// PLAYWRIGHT_MODULE=.../playwright/index.mjs CHROMIUM=.../chrome-headless-shell \
// node Tests/BlobWorldWeb/bottom_pile_visual.mjs <out-dir> <tag> [git-ref]
import fs from "node:fs";
import path from "node:path";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
const [outDir, tag, ref] = process.argv.slice(2);
if (!outDir || !tag) throw new Error("usage: <out-dir> <tag> [git-ref]");
const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const webPath = "visualizer/visualizer/BlobWorldWeb";
const { chromium } = await import(process.env.PLAYWRIGHT_MODULE);
const browser = await chromium.launch({ executablePath: process.env.CHROMIUM });
fs.mkdirSync(outDir, { recursive: true });
const types = { ".html": "text/html", ".js": "text/javascript", ".ttf": "font/ttf", ".png": "image/png" };
const page = await browser.newPage({ viewport: { width: 488, height: 420 }, deviceScaleFactor: 2 });
const errors = [];
page.on("pageerror", e => errors.push(e.message));
await page.addInitScript(() => {
  let phaser;
  Object.defineProperty(window, "Phaser", { configurable: true, get: () => phaser, set(value) {
    const Game = value.Game;
    value.Game = function(config) { const game = new Game(config); window.__blobGame = game; return game; };
    value.Game.prototype = Game.prototype;
    phaser = value;
  } });
});
const cache = new Map();
await page.route("http://blobworld.test/**", async route => {
  const url = new URL(route.request().url());
  if (url.pathname === "/state") return route.fulfill({ contentType: "application/json", body: JSON.stringify({ sessions: [] }) });
  if (url.pathname.startsWith("/api/")) return route.fulfill({ status: 404, body: "" });
  const relative = url.pathname === "/" ? "index.html" : decodeURIComponent(url.pathname.slice(1));
  const full = path.resolve(repo, webPath, relative);
  if (!full.startsWith(path.join(repo, webPath) + path.sep)) return route.fulfill({ status: 404, body: "" });
  try {
    if (!cache.has(relative)) cache.set(relative, ref
      ? execFileSync("git", ["show", `${ref}:${webPath}/${relative}`], { cwd: repo, maxBuffer: 5 * 1024 * 1024 })
      : fs.readFileSync(full));
    return route.fulfill({ contentType: types[path.extname(relative)] ?? "application/octet-stream", body: cache.get(relative) });
  } catch { return route.fulfill({ status: 404, body: "" }); }
});
try {
  await page.goto("http://blobworld.test/?compact=auto");
  await page.waitForFunction(() => window.__blobGame?.scene?.scenes?.[0]?.client);
  const stats = await page.evaluate(async () => {
    const scene = window.__blobGame.scene.scenes[0];
    scene.client.stop();
    scene.update = () => {}; // freeze only simulation; Phaser still renders
    // Convert wire-shaped fixtures with this revision's client, so optional
    // baseline refs work across internal role/schema renames too.
    const { toBlobWorld } = await import("/state/Client.js");
    const world = toBlobWorld({ sessions: Array.from({ length: 9 }, (_, i) => ({
      id: `root-${i}`, displayName: i < 4 ? "Hermes session" : "Claude session",
      provider: i < 4 ? "hermes" : "claude", status: i < 3 ? "working" : "available",
      children: [{ id: `child-${i}`, displayName: "helper", status: "working" }],
    })) });
    scene.renderWorld(world, { added: [], removed: [] });
    const { buildFloatField, stepFloatBodies } = await import("/scenes/motion.js");
    const bounds = { width: 488, height: 420 };
    const field = buildFloatField(world, bounds, { compact: true });
    if (field.length !== 18 || scene.nodes.size !== 18) throw new Error("expected nine sessions and nine helpers");
    const roots = field.filter(b => b.parentId == null);
    let mean = 0, bottom = 0, samples = 0;
    const thirds = [0, 0, 0];
    for (let frame = 0; frame < 600 * 60; frame++) {
      stepFloatBodies(field, bounds, 1 / 60);
      if (frame <= 120 * 60 || frame % 60) continue;
      for (const body of roots) { mean += body.y / 420; bottom += body.y > 315; thirds[Math.min(2, Math.floor(body.y / 140))]++; samples++; }
    }
    for (const body of field) {
      const view = scene.nodes.get(body.id);
      Object.assign(view.motion, body);
      view.container.setPosition(body.x, body.y).setAlpha(1).setScale(1);
      scene.syncNameTag(view);
    }
    return { meanY: mean / samples, bottomShare: bottom / samples, thirds: thirds.map(n => n / samples),
      positions: field.map(b => ({ id: b.id, x: b.x, y: b.y })) };
  });
  await page.waitForTimeout(100);
  await page.screenshot({ path: path.join(outDir, `${tag}-600s.png`) });
  // Exercise actual Phaser resizes, then freeze after 2 simulated seconds.
  // The shipping scene is picture-only: no retired fleet client or strip.
  if (!ref) {
    for (const [name, width, height] of [["phone", 390, 640], ["detached", 1000, 700]]) {
      await page.setViewportSize({ width, height });
      await page.waitForTimeout(150);
      const evidence = await page.evaluate(async () => {
        const scene = window.__blobGame.scene.scenes[0];
        const { stepFloatBodies } = await import("/scenes/motion.js");
        const bounds = scene.motionBounds();
        const views = [...scene.nodes.values()];
        for (let frame = 0; frame < 120; frame++) stepFloatBodies(views.map(v => v.motion), bounds, 1 / 60);
        for (const view of views) { view.container.setPosition(view.motion.x, view.motion.y); scene.syncNameTag(view); }
        return { bounds, finite: views.every(v => Number.isFinite(v.motion.x + v.motion.y)),
          clear: views.every(v => v.motion.y + v.motion.boundY <= bounds.height + 0.001) };
      });
      assert.ok(evidence.finite && evidence.clear, JSON.stringify(evidence));
      await page.waitForTimeout(100);
      await page.screenshot({ path: path.join(outDir, `${tag}-${name}.png`) });
      stats[name] = evidence;
    }
    await page.setViewportSize({ width: 1000, height: 700 });
    await page.goto("http://blobworld.test/?compact=auto&simulate=48");
    await page.waitForFunction(() => window.__blobSimulationScene?.nodes.size === 48);
    await page.waitForTimeout(1000);
    stats.simulate = await page.evaluate(() => {
      const scene = window.__blobSimulationScene;
      return { count: scene.nodes.size, roles: [...new Set([...scene.nodes.values()].map(v => v.node.role))] };
    });
    assert.equal(stats.simulate.count, 48);
    await page.screenshot({ path: path.join(outDir, `${tag}-simulate-48.png`) });
    // The built-in simulation is flat. Supplement it with genuine nested
    // wire ancestry to exercise all three role tiers and robot distinction.
    stats.ancestry = await page.evaluate(async () => {
      const scene = window.__blobSimulationScene;
      const { toBlobWorld } = await import("/state/Client.js");
      const world = toBlobWorld({ sessions: ["claude", "codex", "hermes", "opencode"].map(provider => ({
        id: provider, provider, displayName: `${provider} parent`, status: "working",
        children: [{ id: `${provider}-helper`, displayName: "helper", status: "working",
          children: [{ id: `${provider}-worker`, displayName: "worker", status: "working" }] },
          { id: `${provider}-loose`, displayName: "loose worker", status: "available", contextFraction: 0.4 }],
        backgroundTasks: [{ id: `${provider}-robot`, kind: "shell", process: "running", cpuPercent: 40 }],
      })) });
      scene.renderWorld(world, { added: [], removed: [] });
      return { count: scene.nodes.size, roles: [...new Set([...scene.nodes.values()].map(v => v.node.role))].sort(),
        robots: [...scene.nodes.values()].filter(v => v.node.kind === "robot").length };
    });
    assert.equal(stats.ancestry.count, 20);
    assert.deepEqual(stats.ancestry.roles, ["helper", "parent", "worker"]);
    assert.equal(stats.ancestry.robots, 4);
    await page.waitForTimeout(1000);
    await page.screenshot({ path: path.join(outDir, `${tag}-parent-helper-worker.png`) });
  }
  assert.deepEqual(errors, []);
  fs.writeFileSync(path.join(outDir, `${tag}-metrics.json`), JSON.stringify(stats, null, 2));
  console.log(tag, JSON.stringify(stats));
} finally { await browser.close(); }
