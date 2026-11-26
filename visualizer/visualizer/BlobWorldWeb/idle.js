// #127: Blob World runs no frames while nothing changes.
//
// Phaser's loop used to tick (and the scene wrote every blob's position) 60
// times a second forever. The governor lets the field keep moving for a settle
// window after the last thing that changed it, then puts the loop to sleep
// completely (no requestAnimationFrame at all) until something changes again:
// a new world from the app, the pointer, the wheel, a resize, or the host
// saying the window is visible again. A hidden page never runs a frame.
// #135: the scene's isBusy() also holds frames open while any blob is
// working, so a working agent keeps its working animation; only an idle,
// settled field sleeps.

export const SETTLE_MS = 10_000;

// DOM events that mean a person is using the pane. Phaser only reads its own
// input queue from inside a frame, so these have to be heard on the page.
export const INTERACTION_EVENTS = [
  "pointerdown",
  "pointermove",
  "pointerup",
  "wheel",
  "touchstart",
  "touchmove",
  "touchend",
  "resize",
];

export class FrameGovernor {
  constructor({
    getLoop,
    host = globalThis,
    documentTarget = globalThis.document,
    now = () => globalThis.performance.now(),
    settleMs = SETTLE_MS,
    isBusy = () => false,
  }) {
    this.getLoop = getLoop;
    this.host = host;
    this.documentTarget = documentTarget;
    this.now = now;
    this.settleMs = settleMs;
    this.isBusy = isBusy;
    this.deadline = 0;
    this.paused = false;
    this.frames = 0;
    this.sleeps = 0;
    this.wakes = 0;
    this.disposers = [];
  }

  isHidden() {
    const doc = this.documentTarget;
    return doc?.hidden === true || doc?.visibilityState === "hidden";
  }

  isAsleep() {
    return this.getLoop()?.running === false;
  }

  /// Something changed. Keep frames running for `holdMs` from now (extending,
  /// never shortening, an earlier hold) and start them if the loop is asleep.
  /// A hidden or energy-saver-paused page ignores this.
  poke({ holdMs = this.settleMs } = {}) {
    if (this.isHidden() || this.paused) return false;
    this.deadline = Math.max(this.deadline, this.now() + holdMs);
    if (this.isAsleep()) this.wake();
    return true;
  }

  wake() {
    const loop = this.getLoop();
    if (!loop?.wake || loop.running !== false) return;
    // Reset stale deltas first so the first frame after a long sleep is a
    // normal one (the same pattern as the host resume in lifecycle.js).
    loop.focus?.();
    loop.wake();
    this.wakes += 1;
  }

  sleep() {
    const loop = this.getLoop();
    if (!loop?.sleep || loop.running === false) return;
    loop.sleep();
    this.sleeps += 1;
  }

  /// #194 Energy saver: paused, the field freezes where it is (no frame, no
  /// poke, whatever changes); unpaused, it holds frames open like any other
  /// change, so a resumed field finishes its movement and settles again.
  setPaused(paused) {
    const next = paused === true;
    if (next === this.paused) return;
    this.paused = next;
    if (next) this.sleep();
    else this.poke();
  }

  /// Called once per frame, after the scene has stepped. Sleeping from inside
  /// the frame is safe: Phaser's requestAnimationFrame wrapper only asks for
  /// the next frame while it is still running.
  tick() {
    this.frames += 1;
    if (this.isHidden() || this.paused) {
      this.sleep();
      return;
    }
    if (this.isBusy()) {
      this.deadline = Math.max(this.deadline, this.now() + this.settleMs);
      return;
    }
    if (this.now() >= this.deadline) this.sleep();
  }

  /// `events` is the game's emitter: lifecycle.js announces every resume
  /// (host signal, focus, pageshow, visible again) on it BEFORE it restarts
  /// the loop, so the hold is already in place when the first frame runs.
  install({ events, resumeEvent } = {}) {
    const listen = (target, name, handler, options) => {
      if (!target?.addEventListener) return;
      target.addEventListener(name, handler, options);
      this.disposers.push(() => target.removeEventListener(name, handler, options));
    };
    const interact = () => { this.poke(); };
    for (const name of INTERACTION_EVENTS) {
      listen(this.host, name, interact, { passive: true, capture: true });
    }
    if (events?.on && resumeEvent) {
      const onResume = () => { this.poke(); };
      events.on(resumeEvent, onResume);
      this.disposers.push(() => events.off?.(resumeEvent, onResume));
    }
    listen(this.documentTarget, "visibilitychange", () => {
      if (this.isHidden()) this.sleep();
      else this.poke();
    });
    return () => this.dispose();
  }

  dispose() {
    for (const dispose of this.disposers.splice(0)) dispose();
  }
}
