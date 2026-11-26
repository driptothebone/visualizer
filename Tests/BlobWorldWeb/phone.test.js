// s127 owner feedback: Blob World on a phone, and "hide idle" by default.
// Run with: node --test Tests/BlobWorldWeb/*.test.js

import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import {
  PHONE_COMPACT_MAX_SIDE,
  compactLayoutFor,
} from "../../visualizer/visualizer/BlobWorldWeb/scenes/layout.js";

const repo = (path) => fileURLToPath(new URL(`../../${path}`, import.meta.url));

test("a phone-sized touch viewport takes the compact metrics; a mouse window never does", () => {
  // Phone portrait and landscape: the short side is what bounds bounce room.
  assert.equal(compactLayoutFor(null, { width: 390, height: 700, coarsePointer: true }), true);
  assert.equal(compactLayoutFor(null, { width: 844, height: 390, coarsePointer: true }), true);
  // A tablet is roomy enough for the desktop sprites.
  assert.equal(compactLayoutFor(null, { width: 820, height: 1180, coarsePointer: true }), false);
  assert.equal(
    compactLayoutFor(null, { width: PHONE_COMPACT_MAX_SIDE, height: 900, coarsePointer: true }),
    false,
    "the breakpoint is exclusive",
  );
  // The Mac app's WKWebView (the full page lives in a ~520pt window) and any
  // desktop browser keep today's layout, however narrow.
  assert.equal(compactLayoutFor(null, { width: 480, height: 600, coarsePointer: false }), false);
  assert.equal(compactLayoutFor(null, { width: 390, height: 700 }), false);
  // An explicit query always wins.
  assert.equal(compactLayoutFor("1", { width: 1600, height: 1000, coarsePointer: false }), true);
  assert.equal(compactLayoutFor("0", { width: 390, height: 700, coarsePointer: true }), false);
  // Unknown geometry never guesses compact.
  assert.equal(compactLayoutFor(null, { width: 0, height: 0, coarsePointer: true }), false);
  assert.equal(compactLayoutFor(null, undefined), false);
});

test("the scene decides compact through compactLayoutFor with the real viewport and pointer", () => {
  const source = readFileSync(repo("visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js"), "utf8");
  assert.match(source, /this\.compact = compactLayoutFor\(params\.get\("compact"\), \{/);
  assert.match(source, /coarsePointer: Boolean\(window\.matchMedia\?\.\("\(pointer: coarse\)"\)\?\.matches\)/);
  assert.doesNotMatch(source, /this\.compact = params\.get\("compact"\) === "1"/,
    "the old query-only switch would leave phones on desktop-size sprites");
});

test("the web dashboard's Blob World overlay shows sleepers by default (#215)", () => {
  const html = readFileSync(repo("dashboard/index.html"), "utf8");
  const button = html.match(/<button[^>]*id="blobWorldAwake"[^>]*>/)?.[0] ?? "";
  assert.match(button, /aria-pressed="false"/, "the Hide sleepers control starts off");
  assert.match(button, /class="blob-toggle"/, "and looks off");
  assert.doesNotMatch(button, /active/, "never pressed at first open");
  // The scene URL follows the pressed state: ?awake=1 only once pressed.
  assert.match(html, /getAttribute\("aria-pressed"\) === "true"\s*\? "\/blobworld\/\?awake=1"/);
});
