#!/usr/bin/env node
// Issue #116: the dashboard's Retro backdrop is the shared native popover
// recipe, value for value. The values are read from the TicToolsTheme sources
// (CRTBackdropStyle.visualizer as the base shape, CRTBackdropStyle.derived,
// CRTBackdropView, CRTPalette, the Visualizer brand accent and backdrop gain),
// so a change on either side fails here instead of drifting.
// #122: since the owner's one-recipe change (2026-11-10, installed 1.5.18)
// every brand, Visualizer included, uses `.derived(accent:gain:)`; Visualizer
// has gain 1.15. derived's opacities come from a CIEDE2000 match, ported
// below from TicToolsTheme (StatusStyles.swift `ColorDistance`,
// TicToolsBrand.swift `matchedOpacity` / `tintContrast`).
// Standard is covered by the screenshot comparison; this checks only that the
// recipe stays scoped to Retro and the base body floor is plain.
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";

const read = path => fs.readFileSync(new URL(`../${path}`, import.meta.url), "utf8");
const html = read("dashboard/index.html");
const brand = read("Sources/TicToolsTheme/TicToolsBrand.swift");
const root = read("Sources/TicToolsTheme/ThemeRoot.swift");
const palette = read("Sources/TicToolsTheme/CRTPalette.swift");
const pixels = read("Sources/TicToolsTheme/RetroTitlePixels.swift");

const RETRO = 'html:not([data-theme="standard"])';
const num = text => Number(text);
const hex = value => [value >> 16 & 255, value >> 8 & 255, value & 255];
const close = (actual, expected, label) =>
  assert.ok(Math.abs(actual - expected) < 1e-9, `${label}: CSS ${actual}, native ${expected}`);

function match(source, pattern, label) {
  const found = source.match(pattern);
  assert.ok(found, `${label}: pattern not found (${pattern})`);
  return found;
}

function cssRule(selector) {
  const start = html.indexOf(`${selector} {`);
  assert.notEqual(start, -1, `no "${selector} {" rule in dashboard/index.html`);
  const open = html.indexOf("{", start);
  return html.slice(open + 1, html.indexOf("}", open));
}

// CSS writes the derived (CIEDE2000-matched) opacities to three decimals;
// a browser keeps alpha in 8 bits (1/255 ≈ 0.004) anyway.
const near = (actual, expected, label) =>
  assert.ok(Math.abs(actual - expected) < 1e-4, `${label}: CSS ${actual}, native ${expected}`);

// Port of TicToolsTheme's ColorDistance (CIELAB D65, CIEDE2000).
function lab(r, g, b) {
  const lin = c => { const v = c / 255; return v <= 0.04045 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); };
  [r, g, b] = [lin(r), lin(g), lin(b)];
  const x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047;
  const y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
  const z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883;
  const f = t => t > 0.008856 ? Math.pow(t, 1 / 3) : 7.787 * t + 16 / 116;
  return [116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z))];
}

function ciede2000([l1, a1, b1], [l2, a2, b2]) {
  const rad = d => d * Math.PI / 180, deg = r => r * 180 / Math.PI;
  const c1 = Math.sqrt(a1 * a1 + b1 * b1), c2 = Math.sqrt(a2 * a2 + b2 * b2);
  const cb = (c1 + c2) / 2;
  const g = 0.5 * (1 - Math.sqrt(Math.pow(cb, 7) / (Math.pow(cb, 7) + Math.pow(25, 7))));
  const a1p = a1 * (1 + g), a2p = a2 * (1 + g);
  const c1p = Math.sqrt(a1p * a1p + b1 * b1), c2p = Math.sqrt(a2p * a2p + b2 * b2);
  const hue = (b, a) => { const h = deg(Math.atan2(b, a)); return h < 0 ? h + 360 : h; };
  const h1p = hue(b1, a1p), h2p = hue(b2, a2p);
  const dL = l2 - l1, dC = c2p - c1p;
  let dh = h2p - h1p;
  if (c1p * c2p === 0) dh = 0; else if (dh > 180) dh -= 360; else if (dh < -180) dh += 360;
  const dH = 2 * Math.sqrt(c1p * c2p) * Math.sin(rad(dh / 2));
  const lb = (l1 + l2) / 2, cbp = (c1p + c2p) / 2;
  let hb;
  if (c1p * c2p === 0) hb = h1p + h2p;
  else if (Math.abs(h1p - h2p) <= 180) hb = (h1p + h2p) / 2;
  else if (h1p + h2p < 360) hb = (h1p + h2p + 360) / 2;
  else hb = (h1p + h2p - 360) / 2;
  const t = 1 - 0.17 * Math.cos(rad(hb - 30)) + 0.24 * Math.cos(rad(2 * hb)) + 0.32 * Math.cos(rad(3 * hb + 6))
    - 0.20 * Math.cos(rad(4 * hb - 63));
  const dTheta = 30 * Math.exp(-Math.pow((hb - 275) / 25, 2));
  const rc = 2 * Math.sqrt(Math.pow(cbp, 7) / (Math.pow(cbp, 7) + Math.pow(25, 7)));
  const sl = 1 + 0.015 * Math.pow(lb - 50, 2) / Math.sqrt(20 + Math.pow(lb - 50, 2));
  const sc = 1 + 0.045 * cbp, sh = 1 + 0.015 * cbp * t;
  const rt = -Math.sin(rad(2 * dTheta)) * rc;
  return Math.sqrt(Math.pow(dL / sl, 2) + Math.pow(dC / sc, 2) + Math.pow(dH / sh, 2) + rt * (dC / sc) * (dH / sh));
}

// Port of CRTBackdropStyle.tintContrast / matchedOpacity.
function tintContrast(floor, shade, opacity) {
  return ciede2000(lab(...floor), lab(...shade.map((c, i) => floor[i] + (c - floor[i]) * opacity)));
}

function matchedOpacity(floor, shade, reference, opacity) {
  const target = tintContrast(floor, reference, opacity);
  let low = 0, high = 3 * opacity;
  for (let i = 0; i < 50; i++) {
    const mid = (low + high) / 2;
    if (tintContrast(floor, shade, mid) < target) low = mid; else high = mid;
  }
  return (low + high) / 2;
}

// The native values: CRTBackdropStyle.visualizer is derived's base shape.
const style = match(brand, /static let visualizer = CRTBackdropStyle\(([\s\S]*?)\)\n/, "CRTBackdropStyle.visualizer")[1];
const visualizerBrand = match(brand, /static let visualizer = TicToolsBrand\(([\s\S]*?)\)\n/, "TicToolsBrand.visualizer")[1];
const gainMatch = visualizerBrand.match(/backdropGain: ([\d.]+)/);
const base = {
  washOpacity: num(match(style, /washOpacity: ([\d.]+)/, "washOpacity")[1]),
  grid: hex(parseInt(match(style, /grid: RetroTitlePixels\.Shade\(hex: 0x([0-9A-Fa-f]{6})\)/, "grid")[1], 16)),
  gridOpacity: num(match(style, /gridOpacity: ([\d.]+)/, "gridOpacity")[1]),
  referenceAccent: hex(parseInt(match(brand, /static let referenceAccent = RetroTitlePixels\.Shade\(hex: 0x([0-9A-Fa-f]{6})\)/, "referenceAccent")[1], 16)),
};
const accent = hex(parseInt(match(visualizerBrand, /accent: RetroTitlePixels\.Shade\(hex: 0x([0-9A-Fa-f]{6})\)/, "brand accent")[1], 16));
const gain = gainMatch ? num(gainMatch[1]) : 1;
const floorShade = hex(parseInt(match(pixels, /static let floor = Shade\(hex: 0x([0-9A-Fa-f]{6})\)/, "floor")[1], 16));
const native = {
  gain,
  washOpacity: matchedOpacity(floorShade, accent, base.referenceAccent, base.washOpacity) * gain,
  washCenter: match(style, /washCenter: UnitPoint\(x: ([\d.-]+), y: ([\d.-]+)\)/, "washCenter").slice(1).map(num),
  washRadius: num(match(style, /washRadius: ([\d.]+)/, "washRadius")[1]),
  coolWashOpacity: num(match(style, /coolWashOpacity: ([\d.]+)/, "coolWashOpacity")[1]),
  grid: accent,
  gridOpacity: matchedOpacity(floorShade, accent, base.grid, base.gridOpacity) * gain,
  vignetteOpacity: num(match(style, /vignetteOpacity: ([\d.]+)/, "vignetteOpacity")[1]),
  vignetteRadius: num(match(style, /vignetteRadius: ([\d.]+)/, "vignetteRadius")[1]),
  accent,
  floor: floorShade,
  teal: hex(parseInt(match(pixels, /static let teal = Shade\(hex: 0x([0-9A-Fa-f]{6})\)/, "teal")[1], 16)),
  coolCenter: match(root, /CRTPalette\.teal\.opacity\(style\.coolWashOpacity\)[\s\S]*?center: UnitPoint\(x: ([\d.]+), y: ([\d.]+)\), startRadius: 0, endRadius: (\d+) \* scale\)/, "cool wash").slice(1).map(num),
  // #118: below this size the native radii shrink; at or above it (the
  // desktop dashboard) they are the fixed values the CSS uses.
  radiusReference: match(root, /static let radiusReferenceSize = CGSize\(width: (\d+), height: (\d+)\)/, "radius reference size").slice(1).map(num),
  gridStep: num(match(root, /let step: CGFloat = (\d+)/, "grid step")[1]),
  panel: match(palette, /static let panel = Color\(red: (\d+) \/ 255, green: (\d+) \/ 255, blue: (\d+) \/ 255\)\.opacity\(([\d.]+)\)/, "CRTPalette.panel").slice(1).map(num),
};

test("the native recipe is still the shape this test reads", () => {
  // Vignette: clear, clear, black — evenly spaced stops, so clear to half the radius.
  match(root, /RadialGradient\(colors: \[\.clear, \.clear, Color\.black\.opacity\(style\.vignetteOpacity\)\],\s*center: \.center, startRadius: 0, endRadius: style\.vignetteRadius \* scale\)/, "vignette");
  match(root, /RadialGradient\(colors: \[brand\.accentColor\.opacity\(style\.washOpacity\), \.clear\],\s*center: style\.washCenter, startRadius: 0, endRadius: style\.washRadius \* scale\)/, "accent wash");
  // The radius factor is 1 at or above the reference size, so a desktop
  // dashboard window gets exactly the fixed radii this CSS reproduces.
  match(root, /return min\(1, min\(size\.width \/ radiusReferenceSize\.width, size\.height \/ radiusReferenceSize\.height\)\)/, "radius scale never above 1");
  match(root, /backdrop\(scale: Self\.radiusScale\(for: proxy\.size\)\)/, "the backdrop reads its own size");
  assert.deepEqual(native.radiusReference, [660, 330], "radius reference size");
  match(root, /grid\.addRect\(CGRect\(x: x, y: 0, width: 1, height: size\.height\)\)/, "1px grid lines");
  // #122: one recipe for all four apps (owner, 2026-11-10): every brand,
  // Visualizer included, gets CRTBackdropStyle.derived with its own gain.
  match(brand, /public var backdrop: CRTBackdropStyle \{\n(?:\s*\/\/.*\n)*\s*\.derived\(accent: accent, gain: backdropGain\)\n\s*\}/, "every brand uses the derived recipe");
  match(brand, /var style = CRTBackdropStyle\.visualizer\n\s*style\.washOpacity = matchedOpacity\(accent, like: TicToolsBrand\.referenceAccent, at: visualizer\.washOpacity\) \* gain\n\s*style\.grid = accent\n\s*style\.gridOpacity = matchedOpacity\(accent, like: visualizer\.grid, at: visualizer\.gridOpacity\) \* gain\n\s*return style\n/, "derived: Visualizer's shape, the accent's matched wash and grid");
  match(brand, /var \(low, high\) = \(0\.0, 3 \* opacity\)\n\s*for _ in 0\.\.<50 \{\n\s*let mid = \(low \+ high\) \/ 2\n\s*if tintContrast\(shade, opacity: mid\) < target \{ low = mid \} else \{ high = mid \}\n\s*\}\n\s*return \(low \+ high\) \/ 2/, "matchedOpacity bisection");
  match(brand, /func mix\(_ c: Int, _ f: Int\) -> Double \{ Double\(f\) \+ Double\(c - f\) \* opacity \}\n\s*return ColorDistance\.ciede2000\(lab: ColorDistance\.lab\(floor\),/, "tintContrast mixes over the floor");
  assert.equal(native.gain, 1.15, "Visualizer's backdrop gain (one recipe, 1.5.18)");
});

test("the CIEDE2000 port matches published reference pairs and the Swift result", () => {
  // Sharma, Wu & Dalal (2005), test data pairs 1, 7 and 17.
  close(Math.round(ciede2000([50, 2.6772, -79.7751], [50, 0, -82.7485]) * 1e4) / 1e4, 2.0425, "pair 1");
  close(Math.round(ciede2000([50, 0, 0], [50, -1, 2]) * 1e4) / 1e4, 2.3669, "pair 7");
  close(Math.round(ciede2000([50, 2.5, 0], [73, 25, -18]) * 1e4) / 1e4, 27.1492, "pair 17");
  // The same numbers TicToolsTheme's Swift source gives (StatusStyles.swift
  // ColorDistance + TicToolsBrand.swift matchedOpacity compiled with swiftc).
  near(native.washOpacity, 0.115, "Visualizer derived wash");
  near(native.gridOpacity, 0.0570428, "Visualizer derived grid");
});

test("Retro body backdrop reproduces CRTBackdropView with the Visualizer brand's derived style", () => {
  const rule = cssRule(`${RETRO} body`);
  const background = match(rule, /background:\s*([\s\S]*?);/, "background")[1];
  assert.match(rule, /background-attachment: fixed;/);

  const vignette = match(background, /radial-gradient\(circle (\d+)px at 50% 50%, transparent 0 (\d+)px, rgba\(0, 0, 0, ([\d.]+)\) (\d+)px\)/, "vignette layer");
  close(num(vignette[1]), native.vignetteRadius, "vignette radius");
  close(num(vignette[2]), native.vignetteRadius / 2, "vignette clear stop");
  close(num(vignette[3]), native.vignetteOpacity, "vignette opacity");
  close(num(vignette[4]), native.vignetteRadius, "vignette end stop");

  const grid = match(background, /conic-gradient\(from 90deg at 1px 1px, transparent 90deg, rgba\((\d+), (\d+), (\d+), ([\d.]+)\) 0\) 0 0 \/ (\d+)px (\d+)px/, "grid layer");
  assert.deepEqual(grid.slice(1, 4).map(num), native.grid, "grid colour");
  near(num(grid[4]), native.gridOpacity, "grid opacity");
  close(num(grid[5]), native.gridStep, "grid step x");
  close(num(grid[6]), native.gridStep, "grid step y");

  // The two washes, top-first: the cool wash over the accent wash.
  const washes = [...background.matchAll(/radial-gradient\(circle (\d+)px at ([\d.-]+)% ([\d.-]+)%, rgba\((\d+), (\d+), (\d+), ([\d.]+)\), transparent\)/g)];
  assert.equal(washes.length, 2, "two wash layers");
  const [cool, wash] = washes;
  close(num(cool[1]), native.coolCenter[2], "cool wash radius");
  close(num(cool[2]) / 100, native.coolCenter[0], "cool wash x");
  close(num(cool[3]) / 100, native.coolCenter[1], "cool wash y");
  assert.deepEqual(cool.slice(4, 7).map(num), native.teal, "cool wash colour");
  close(num(cool[7]), native.coolWashOpacity, "cool wash opacity");

  close(num(wash[1]), native.washRadius, "accent wash radius");
  close(num(wash[2]) / 100, native.washCenter[0], "accent wash x");
  close(num(wash[3]) / 100, native.washCenter[1], "accent wash y");
  assert.deepEqual(wash.slice(4, 7).map(num), native.accent, "accent wash colour");
  near(num(wash[7]), native.washOpacity, "accent wash opacity");

  // CSS lists layers top-first: the native ZStack (floor, wash, cool, grid,
  // vignette) in reverse, with the floor last.
  const order = [vignette.index, grid.index, cool.index, wash.index];
  assert.deepEqual([...order].sort((a, b) => a - b), order, `layer order ${order}`);
  assert.ok(background.trim().endsWith("var(--bg)"), "the floor is the last layer");
});

test("Retro floor and panels use CRTPalette", () => {
  const rootRule = cssRule(":root");
  const bg = match(rootRule, /--bg: #([0-9a-f]{6});/i, "--bg")[1];
  assert.deepEqual(hex(parseInt(bg, 16)), native.floor, "floor");
  const panel = match(cssRule(RETRO), /--panel: rgba\((\d+), (\d+), (\d+), ([\d.]+)\);/, "Retro --panel");
  assert.deepEqual(panel.slice(1, 4).map(num), native.panel.slice(0, 3), "panel colour");
  close(num(panel[4]), native.panel[3], "panel opacity");
});

test("the recipe is Retro-only and Standard keeps its plain floor", () => {
  const body = cssRule("body");
  assert.match(body, /background: var\(--bg\);/, "base body floor is plain");
  assert.doesNotMatch(body, /gradient/, "no gradient on the unscoped body rule");
  assert.match(cssRule('html[data-theme="standard"] body'), /background: var\(--bg\);/, "Standard body floor");
  const standardRoot = cssRule('html[data-theme="standard"]');
  assert.match(standardRoot, /--panel: #ffffff;/, "Standard light panel unchanged");
  const gradients = [...html.matchAll(/conic-gradient\(from 90deg at 1px 1px/g)];
  assert.equal(gradients.length, 1, "one grid layer, in the Retro rule");
});
