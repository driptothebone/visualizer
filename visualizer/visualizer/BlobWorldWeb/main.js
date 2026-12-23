import { BlobScene } from "./scenes/BlobScene.js?v=16bit-blob-85";
import { installMotionResumeLifecycle } from "./lifecycle.js?v=16bit-blob-85";

let game = null;
installMotionResumeLifecycle({ getGame: () => game });

const config = {
  // The Mac's WebKit GPU process can composite this field more cheaply
  // with WebGL. AUTO retains its Canvas fallback. A standalone browser
  // may only have software WebGL, so keep the 2D renderer there.
  type: globalThis.blobWorldNativeClock ? Phaser.AUTO : Phaser.CANVAS,
  // The scene is silent. A pointer event would otherwise start Web Audio.
  audio: { noAudio: true },
  parent: "game",
  backgroundColor: "#0a0612",
  pixelArt: true,
  antialias: false,
  clearBeforeRender: false, // The opaque grid covers the entire canvas.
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
  game = new Phaser.Game(config);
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
