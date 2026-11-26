#!/usr/bin/env node
// Guard: syntax-check EVERY inline <script> block in dashboard/index.html.
//
// Why this exists: the page's own contract test (test_index_formatting.mjs)
// extracts named functions out of the FIRST block, so a second block — the
// Blob World launcher / usage section — could ship with a syntax error and both
// `node --test` and the Python server tests would still pass while the page
// loads nothing at all. A block that does not parse must fail loudly here.
//
// External <script src="..."> tags are skipped: this checks inline source only.
import fs from "node:fs";
import vm from "node:vm";

// The page ships the dashboard script plus the section/embed script. If a
// future revision splits the page further, raise this number rather than
// deleting the guard.
const MINIMUM_INLINE_BLOCKS = 2;

const htmlUrl = new URL("../dashboard/index.html", import.meta.url);
const html = fs.readFileSync(htmlUrl, "utf8");
const blocks = [...html.matchAll(/<script(?![^>]*\ssrc=)[^>]*>([\s\S]*?)<\/script>/gi)];

if (blocks.length < MINIMUM_INLINE_BLOCKS) {
  console.error(
    `FAIL: dashboard/index.html has ${blocks.length} inline <script> block(s); ` +
      `expected at least ${MINIMUM_INLINE_BLOCKS}. ` +
      "A page edit removed a block — fix index.html rather than this guard.",
  );
  process.exit(1);
}

let checked = 0;
for (const [index, block] of blocks.entries()) {
  const code = block[1];
  if (code.trim() === "") {
    console.error(`FAIL: inline script ${index + 1} of ${blocks.length} is empty`);
    process.exit(1);
  }
  try {
    new vm.Script(code, { filename: `inline-script-${index + 1}.js` });
  } catch (error) {
    console.error(
      `FAIL: inline script ${index + 1} of ${blocks.length} does not parse: ${error.message}`,
    );
    process.exit(1);
  }
  checked += 1;
}

console.log(
  `OK: ${checked} inline script block(s) parse cleanly (${blocks
    .map((block) => block[1].length)
    .join(", ")} bytes)`,
);
