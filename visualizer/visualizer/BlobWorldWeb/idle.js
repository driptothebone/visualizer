// Run the same Phaser step from a browser clock or the embedded window's
// native clock. The embedded host supplies frames because WKWebView can
// throttle both RAF and JS timers in an inactive app.
export const IDLE_FPS = 8;
export const WORK_FPS = 30;
export const FULL_FPS = 60;
export const SETTLE_MS = 1_000;
export const NATIVE_CLOCK = "blobWorldNativeClock";
export const NATIVE_FRAME = "blobWorldNativeFrame";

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
    sceneRate = () => IDLE_FPS,
    onDemand = false,
  }) {
    this.getLoop = getLoop;
    this.host = host;
    this.documentTarget = documentTarget;
    this.now = now;
    this.sceneRate = sceneRate;
    this.onDemand = onDemand;
    this.repaint = false;
    this.native = host[NATIVE_CLOCK] === true;
    this.deadline = 0;
    this.lastFrame = 0;
    this.paused = false;
    this.disposers = [];
  }

  isHidden() {
    // The native host uses window occlusion, independent of WebKit's
    // heuristics for document visibility in an inactive app.
    return !this.native && (this.documentTarget?.hidden === true ||
      this.documentTarget?.visibilityState === "hidden");
  }

  frameRate() {
    if (this.paused || this.isHidden()) return 0;
    if (this.onDemand) return this.repaint ? FULL_FPS : 0;
    return this.now() < this.deadline ? FULL_FPS : this.sceneRate();
  }

  poke({ holdMs = SETTLE_MS } = {}) {
    if (this.paused || this.isHidden()) return;
    this.repaint = true;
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
    this.repaint = false;
    const loop = this.getLoop();
    const now = this.now();
    // Do not simulate the time spent behind another window or asleep.
    if (now - this.lastFrame > 200) loop.resetDelta();
    this.lastFrame = now;
    loop.tick();
    return this.frameRate();
  }

  schedule() {
    // Reduced Motion still draws input and data changes promptly. The
    // native tick is a fallback when WebKit withholds browser callbacks.
    if (!this.installed || (this.native && !this.onDemand)) return;
    const fps = this.frameRate();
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
      // Charge the time spent drawing to this interval. A crowded field
      // should drift at the same speed as a quiet one.
      const elapsed = this.lastFrame ? this.now() - this.lastFrame : 0;
      const id = this.host.setTimeout(frame, Math.max(0, 1000 / fps - elapsed));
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
      this.host[NATIVE_FRAME] = () => this.step();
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
