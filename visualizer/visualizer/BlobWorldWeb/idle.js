// Run the same Phaser step from a browser clock or the embedded window's
// native clock. The embedded host watches for throttled WebKit callbacks
// and supplies frames when the page's own scheduler falls behind.
export const IDLE_FPS = 8;
export const NATIVE_IDLE_FPS = 7.5;
export const FULL_FPS = 60;
export const SETTLE_MS = 1_000;
export const NATIVE_CLOCK = "blobWorldNativeClock";
export const NATIVE_FRAME = "blobWorldNativeFrame";
export const NATIVE_VISIBLE = "blobWorldNativeVisible";
export const NATIVE_VISIBILITY_EVENT = "blob-world-visibility";

const INTERACTION_EVENTS = [
  "pointerdown", "pointermove", "pointerup", "wheel",
  "touchstart", "touchmove", "touchend", "resize",
];

export class FrameGovernor {
  constructor({
    getLoop,
    host = globalThis,
    documentTarget = globalThis.document,
    now = () => globalThis.performance.now(),
    isBusy = () => false,
  }) {
    this.getLoop = getLoop;
    this.host = host;
    this.documentTarget = documentTarget;
    this.now = now;
    this.isBusy = isBusy;
    this.native = host[NATIVE_CLOCK] === true;
    this.nativeFallback = false;
    this.deadline = 0;
    this.lastFrame = 0;
    this.paused = false;
    this.disposers = [];
  }

  isHidden() {
    // Embedded visibility comes from AppKit's window and view geometry.
    if (this.native) return this.host[NATIVE_VISIBLE] !== true;
    return this.documentTarget?.hidden === true || this.documentTarget?.visibilityState === "hidden";
  }

  frameRate() {
    if (this.paused || this.isHidden()) return 0;
    if (this.now() < this.deadline || this.isBusy()) return FULL_FPS;
    return this.native ? NATIVE_IDLE_FPS : IDLE_FPS;
  }

  poke({ holdMs = SETTLE_MS } = {}) {
    if (this.paused || this.isHidden()) return;
    this.deadline = Math.max(this.deadline, this.now() + holdMs);
    this.schedule();
  }

  setPaused(paused) {
    if (this.paused === paused) return;
    this.paused = paused;
    if (paused) this.schedule();
    else this.poke();
  }

  step() {
    const fps = this.frameRate();
    if (!fps) return 0;
    const loop = this.getLoop();
    const now = this.now();
    // Do not simulate the time spent behind another window or asleep.
    if (now - this.lastFrame > 200) loop.resetDelta();
    this.lastFrame = now;
    loop.tick();
    return this.frameRate();
  }

  nativePulse() {
    const fps = this.frameRate();
    if (!fps) return 0;
    if (!this.nativeFallback && this.now() - this.lastFrame < 200) return 0;
    this.nativeFallback = true;
    this.schedule();
    return this.step();
  }

  schedule() {
    if (!this.installed) return;
    const fps = this.nativeFallback ? 0 : this.frameRate();
    if (fps === this.scheduledRate) return;
    this.cancelFrame?.();
    this.cancelFrame = null;
    this.scheduledRate = fps;
    if (!fps) return;
    const frame = () => {
      this.cancelFrame = null;
      this.scheduledRate = 0;
      this.step();
      this.schedule();
    };
    if (fps === FULL_FPS) {
      const id = this.host.requestAnimationFrame(frame);
      this.cancelFrame = () => this.host.cancelAnimationFrame(id);
    } else {
      const id = this.host.setTimeout(frame, 1000 / fps);
      this.cancelFrame = () => this.host.clearTimeout(id);
    }
  }

  install({ events, resumeEvent } = {}) {
    this.installed = true;
    // Phaser has booted and owns the usual input, update and render pipeline.
    // Cancel only its scheduler, retaining TimeStep.step for both clocks.
    this.getLoop().sleep();
    const listen = (target, name, handler, options) => {
      target?.addEventListener(name, handler, options);
      this.disposers.push(() => target?.removeEventListener(name, handler, options));
    };
    const interact = () => this.poke();
    for (const name of INTERACTION_EVENTS) {
      listen(this.host, name, interact, { passive: true, capture: true });
    }
    if (events?.on && resumeEvent) {
      events.on(resumeEvent, interact);
      this.disposers.push(() => events.off(resumeEvent, interact));
    }
    listen(this.documentTarget, "visibilitychange", () => this.schedule());
    if (this.native) {
      listen(this.host, NATIVE_VISIBILITY_EVENT, () => {
        this.nativeFallback = false;
        this.schedule();
      });
      this.host[NATIVE_FRAME] = () => this.nativePulse();
      this.disposers.push(() => { delete this.host[NATIVE_FRAME]; });
    }
    this.schedule();
  }

  dispose() {
    this.installed = false;
    this.cancelFrame?.();
    this.cancelFrame = null;
    for (const dispose of this.disposers.splice(0)) dispose();
  }
}
