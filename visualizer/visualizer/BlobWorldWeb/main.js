import { NATIVE_CLOCK } from "./idle.js?v=16bit-blob-83";
import { BlobScene } from "./scenes/BlobScene.js?v=16bit-blob-83";
import { installMotionResumeLifecycle } from "./lifecycle.js?v=16bit-blob-83";

let game = null;
installMotionResumeLifecycle({ getGame: () => game });

const config = {
  parent: "game",
  backgroundColor: "#0a0612",
  pixelArt: true,
  antialias: false,
  roundPixels: true,
  fps: { smoothStep: false },
  scale: {
    mode: Phaser.Scale.RESIZE,
    width: "100%",
    height: "100%",
  },
  scene: [BlobScene],
};

function startGame() {
  // Keep WebKit's accelerated renderer where available. The browser surface
  // uses Canvas, avoiding software WebGL on headless or unaccelerated systems.
  const probe = globalThis[NATIVE_CLOCK] && document.createElement("canvas");
  const gl = probe ? probe.getContext("webgl", { failIfMajorPerformanceCaveat: true }) : null;
  gl?.getExtension?.("WEBGL_lose_context")?.loseContext();
  game = new Phaser.Game({
    ...config,
    type: gl ? Phaser.WEBGL : Phaser.CANVAS,
    clearBeforeRender: Boolean(gl), // In Canvas the opaque grid covers the view.
    failIfMajorPerformanceCaveat: Boolean(gl),
  });
  game.events.once("postrender", () => {
    document.getElementById("blob-loading")?.remove();
  });
}

// `document.fonts.ready` alone is NOT enough here: it only waits for fonts that
// are already loading, and nothing in the DOM uses "Press Start 2P" (the body
// font is -apple-system), so the @font-face was never requested and ready
// resolved with the pixel font still unloaded. The first blobs then rendered
// their labels + zzZ in the fallback monospace — bigger and bolder than every
// later-spawned blob — and Phaser text never re-renders when the font arrives.
// Request the face explicitly and start only once it is actually usable.
if (document.fonts && document.fonts.load) {
  Promise.all([
    document.fonts.load('12px "Press Start 2P"'),
    document.fonts.ready,
  ]).then(startGame, startGame);
} else {
  startGame();
}
