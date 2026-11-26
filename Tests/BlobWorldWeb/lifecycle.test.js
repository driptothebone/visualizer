import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import vm from "node:vm";
import {
  HOST_MOTION_RESUME_EVENT,
  installMotionResumeLifecycle,
} from "../../visualizer/visualizer/BlobWorldWeb/lifecycle.js";

test("loading text remains through font loading and is removed at the first render", async () => {
  const root = new URL("../../visualizer/visualizer/BlobWorldWeb/", import.meta.url);
  const html = await readFile(new URL("index.html", root), "utf8");
  assert.match(html, /id="blob-loading" role="status">Loading Blob World…/);
  let source = await readFile(new URL("main.js", root), "utf8");
  source = source.replace(/^import .*;$/gm, "");
  let finishFonts, firstRender, removed = false, constructed = false;
  const fonts = new Promise(resolve => { finishFonts = resolve; });
  vm.runInNewContext(source, {
    BlobScene: class {}, installMotionResumeLifecycle() {},
    document: {fonts: {load: () => fonts}, getElementById(id) {
      assert.equal(id, "blob-loading"); return {remove() { removed = true; }};
    }},
    Phaser: {CANVAS: 1, Scale: {RESIZE: 1, CENTER_BOTH: 2}, Game: class {
      constructor() { constructed = true; this.events = {once(event, callback) {
        assert.equal(event, "postrender"); firstRender = callback;
      }}; }
    }},
  });
  assert.equal(constructed, false, "font wait leaves loading visible");
  assert.equal(removed, false);
  finishFonts();
  await fonts; await new Promise(resolve => setImmediate(resolve));
  assert.equal(constructed, true);
  assert.equal(removed, false, "constructing a game is not a rendered scene");
  firstRender();
  assert.equal(removed, true);
});

function makePhaserLoop({ running }) {
  const calls = { rafStart: 0, rafStop: 0 };
  const loop = {
    running,
    inFocus: false,
    raf: {
      isRunning: running,
      start() {
        if (this.isRunning) return;
        this.isRunning = true;
        calls.rafStart += 1;
      },
      stop() {
        this.isRunning = false;
        calls.rafStop += 1;
      },
    },
    focus() {
      this.inFocus = true;
    },
    sleep() {
      if (!this.running) return;
      this.raf.stop();
      this.running = false;
    },
    wake() {
      if (this.running) return;
      this.raf.start();
      this.running = true;
    },
  };

  return { loop, calls };
}

test("host resume signal restarts a lost running Phaser RAF chain without rebuilding scene state", () => {
  const host = new EventTarget();
  const documentTarget = new EventTarget();
  documentTarget.visibilityState = "visible";
  const positions = [{ id: "blob-a", x: 81, y: 144 }];
  const { loop, calls } = makePhaserLoop({ running: true });
  const game = { loop, positions };

  const uninstall = installMotionResumeLifecycle({
    getGame: () => game,
    host,
    documentTarget,
  });

  host.dispatchEvent(new Event(HOST_MOTION_RESUME_EVENT));

  assert.equal(calls.rafStop, 1,
    "the stale running flag is cleared by stopping the lost RAF chain");
  assert.equal(calls.rafStart, 1,
    "the embedded host handshake starts a fresh RAF chain");
  assert.equal(loop.running, true);
  assert.equal(loop.inFocus, true,
    "the resumed loop accepts frame deltas after WebKit focus returns");
  assert.strictEqual(game.positions, positions,
    "resuming motion must preserve the live node state object");
  assert.deepEqual(positions, [{ id: "blob-a", x: 81, y: 144 }],
    "resuming motion must not reset live node positions");

  uninstall();
  host.dispatchEvent(new Event(HOST_MOTION_RESUME_EVENT));
  host.dispatchEvent(new Event("focus"));
  host.dispatchEvent(new Event("pageshow"));
  documentTarget.dispatchEvent(new Event("visibilitychange"));
  assert.equal(calls.rafStop, 1, "all lifecycle listeners are removed rather than accumulating");
  assert.equal(calls.rafStart, 1, "removed listeners cannot create another RAF chain");
});

test("host resume signal starts an already-sleeping Phaser loop", () => {
  const host = new EventTarget();
  const documentTarget = new EventTarget();
  documentTarget.visibilityState = "visible";
  const positions = [{ id: "blob-b", x: 233, y: 55 }];
  const { loop, calls } = makePhaserLoop({ running: false });
  const game = { loop, positions };

  const uninstall = installMotionResumeLifecycle({
    getGame: () => game,
    host,
    documentTarget,
  });
  host.dispatchEvent(new Event(HOST_MOTION_RESUME_EVENT));

  assert.equal(calls.rafStop, 0, "sleeping loops do not need a stale RAF cancellation");
  assert.equal(calls.rafStart, 1, "sleeping loops still wake normally");
  assert.equal(loop.running, true);
  assert.equal(loop.inFocus, true);
  assert.strictEqual(game.positions, positions);
  assert.deepEqual(positions, [{ id: "blob-b", x: 233, y: 55 }]);

  uninstall();
});

test("scene lifecycle survives a frozen render loop and a scene restart", async () => {
  const source = await readFile(new URL(
    "../../visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js",
    import.meta.url,
  ), "utf8");

  // F-094(a): despawn's destroy runs in a tween onComplete, which cannot fire
  // while a hidden WKWebView freezes Phaser's loop — polling continues, so the
  // same id can respawn against a half-dead view. The spawn must hard-destroy
  // it first, or the field briefly shows two copies and ensureProjectTexture
  // reuses textures baked with a palette the id may no longer own.
  assert.match(source, /this\.despawningViews\.set\(id,/,
    "despawn must track its view until the fade's onComplete actually fires");
  const spawnHead = source.match(/spawnNode\(node, addedSet\) \{([\s\S]*?)const animate/)?.[1] ?? "";
  assert.ok(spawnHead, "spawnNode remains inspectable");
  assert.match(spawnHead, /this\.destroyPendingDespawn\(node\.id\)/,
    "spawnNode must hard-destroy a view still mid-despawn under the same id");
  const hardDestroy = source.match(/destroyPendingDespawn\(id\) \{([\s\S]*?)\n  \}/)?.[1] ?? "";
  assert.ok(hardDestroy, "destroyPendingDespawn remains inspectable");
  assert.match(hardDestroy, /evictProcessTextures\(id\)/,
    "the stale-palette textures are evicted so the respawn redraws them");
  assert.doesNotMatch(hardDestroy, /releaseProcessResources/,
    "the palette must survive the hard destroy — the id is live again and renderWorld reallocated it");

  // F-094(b): stopRuntime must not leave views behind — a restarted scene
  // would call updateNode on GameObjects Phaser destroyed with the old scene.
  const stopBlock = source.match(/stopRuntime\(\) \{([\s\S]*?)\n  \}/)?.[1] ?? "";
  assert.ok(stopBlock, "stopRuntime remains inspectable");
  assert.match(stopBlock, /this\.nodes\.clear\(\)/,
    "stopRuntime must clear the node views of the runtime that built them");
  assert.match(stopBlock, /this\.despawningViews\.clear\(\)/,
    "stopRuntime must also clear views frozen mid-despawn");
});

test("embedded WKWebView forwards native visibility lifecycle without reloading", async () => {
  const source = await readFile(new URL(
    "../../visualizer/visualizer/ClaudeVisualizer/Views/BlobWorldView.swift",
    import.meta.url,
  ), "utf8");

  assert.match(source, /viewDidMoveToWindow\(\)[\s\S]*requestMotionResume\?\(\)/,
    "moving the embedded view into a visible window requests motion resume");
  assert.match(source, /viewDidUnhide\(\)[\s\S]*requestMotionResume\?\(\)/,
    "revealing an existing embedded view requests motion resume");
  assert.match(source, /NSApplication\.didBecomeActiveNotification/,
    "reactivating Visualizer requests motion resume");
  assert.match(source, /NSWindow\.didBecomeKeyNotification/,
    "making the Blob World window key requests motion resume");
  assert.match(source, /NSWindow\.didDeminiaturizeNotification/,
    "restoring the Blob World window requests motion resume");
  assert.match(source, /didFinish navigation[\s\S]*signalMotionResume/,
    "the handshake is repeated after WebKit finishes navigation");
  assert.match(source, /window\.dispatchEvent\(new Event\('blob-world-resume'\)\)/,
    "the native event name matches the tested page helper");
  assert.match(source, /guard self\.webView !== webView else \{ return \}/,
    "native lifecycle observers are installed at most once per web view");

  const signalBody = source.match(/func signalMotionResume\(\) \{([\s\S]*?)\n        \}/)?.[1] ?? "";
  assert.ok(signalBody, "native resume bridge remains inspectable");
  assert.doesNotMatch(signalBody, /\.load\(/,
    "resuming animation must never reload the page");
});
