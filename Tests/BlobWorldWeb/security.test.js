import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createHash } from "node:crypto";

const webRoot = new URL("../../visualizer/visualizer/BlobWorldWeb/", import.meta.url);

test("Blob World executes only local scripts under a restrictive content policy", async () => {
  const html = await readFile(new URL("index.html", webRoot), "utf8");

  assert.match(
    html,
    /<meta\s+http-equiv="Content-Security-Policy"\s+content="[^"]*default-src 'self'[^"]*script-src 'self'[^"]*connect-src 'self'[^"]*object-src 'none'[^"]*"\s*\/?>/,
    "index declares a restrictive self-only executable/network policy",
  );
  assert.doesNotMatch(html, /<script[^>]+src="https?:\/\//i, "scripts are not loaded remotely");
  assert.doesNotMatch(html, /<link[^>]+href="https?:\/\//i, "styles and fonts are not loaded remotely");
  assert.match(html, /<script src="\.\/vendor\/phaser-3\.80\.1\.min\.js"><\/script>/);

  const phaser = await readFile(new URL("vendor/phaser-3.80.1.min.js", webRoot));
  assert.equal(
    createHash("sha256").update(phaser).digest("hex"),
    "62081f6a1b51d040473f919ffedef9009953c20833518e146da5a8d1c9405ea8",
    "vendored Phaser remains byte-exact to the pinned 3.80.1 distribution",
  );

  const font = await readFile(new URL("vendor/PressStart2P-Regular.ttf", webRoot));
  assert.equal(
    createHash("sha256").update(font).digest("hex"),
    "7b939b816f8ce185dd8c2c59e85fb05d3dcd5cde0c0b0de4a1651cb5af9c2c2b",
    "vendored font remains byte-exact to the previously loaded Google Fonts v16 face",
  );
});

test("the pixel font is explicitly requested before the game starts", async () => {
  const main = await readFile(new URL("main.js", webRoot), "utf8");
  // `document.fonts.ready` alone resolves immediately because no DOM text uses
  // "Press Start 2P" — the face must be loaded explicitly or first-tick blobs
  // render their labels and zzZ in the fallback monospace forever (s111).
  assert.match(
    main,
    /document\.fonts\.load\([^)]*Press Start 2P/,
    "main.js must call document.fonts.load for Press Start 2P before startGame",
  );
});

test("browser module cache versions stay synchronized", async () => {
  const html = await readFile(new URL("index.html", webRoot), "utf8");
  const main = await readFile(new URL("main.js", webRoot), "utf8");
  const scene = await readFile(new URL("scenes/BlobScene.js", webRoot), "utf8");
  // Derived, never pinned. This test exists to catch a module left on a STALE
  // version, so hardcoding the current one just means it fails on every routine
  // cache-buster bump and says nothing about synchronization.
  const found = html.match(/main\.js\?v=([\w.-]+)/);
  assert.ok(found, "index.html must load main.js with an explicit cache-buster");
  const expectedVersion = found[1];

  assert.match(html, new RegExp(`main\\.js\\?v=${expectedVersion}`));
  assert.match(main, new RegExp(`BlobScene\\.js\\?v=${expectedVersion}`));
  assert.match(main, new RegExp(`lifecycle\\.js\\?v=${expectedVersion}`));
  assert.match(scene, new RegExp(`Client\\.js\\?v=${expectedVersion}`));
  assert.match(scene, new RegExp(`layout\\.js\\?v=${expectedVersion}`));
  assert.match(scene, new RegExp(`motion\\.js\\?v=${expectedVersion}`));
});

test("Blob World is a picture only: no status strip or banner over the world", async () => {
  // Owner 2026-10-05: problems never show on the Blob World screen.
  const html = await readFile(new URL("index.html", webRoot), "utf8");
  const scene = await readFile(new URL("scenes/BlobScene.js", webRoot), "utf8");
  // Reviewed 1.4.7: a transient loading status is allowed, never a fleet banner.
  const withoutLoading = html.replace(/<div id="blob-loading" role="status">Loading Blob World…<\/div>/, "");
  assert.doesNotMatch(withoutLoading, /fleet|role="status"|role="alert"|aria-live/i,
    "the page declares no persistent status region");
  assert.doesNotMatch(scene, /Fleet|\/api\/fleet/, "the scene polls nothing but the session state");
  const body = html.slice(html.indexOf("<body>"), html.indexOf("</body>"));
  const withoutDecoration = body.replace('<div id="blob-sweep" aria-hidden="true"></div>', "");
  assert.equal((withoutDecoration.match(/<div\b/g) ?? []).length, 2,
    "only the canvas host, a hidden-from-accessibility sweep, and the transient loading indicator are present");
});
