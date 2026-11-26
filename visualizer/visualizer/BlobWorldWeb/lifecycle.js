export const HOST_MOTION_RESUME_EVENT = "blob-world-resume";
// Announced on the game's own emitter whenever a resume is requested, before
// the loop is restarted, so the idle governor (idle.js) can hold frames open.
export const GAME_RESUME_EVENT = "blob-world-resume";
// #135: the native host dispatches this on the page whenever the app has
// published a changed Blob World state (BlobWorldRuntimePolicy
// .hostStateChangedEvent names the same string). The scene fetches /state at
// once instead of waiting for its 1.5 s poll timer, which WebKit throttles in
// an unfocused window whose app has stopped repainting.
export const HOST_STATE_CHANGED_EVENT = "blob-world-state";
// #194 Energy saver: the native host dispatches this (a CustomEvent whose
// detail.paused is true or false) and sets the global below whenever nothing
// of visualizer is looked at, or something is again
// (BlobWorldRuntimePolicy.hostEnergySaverEvent / hostEnergySaverGlobal).
// Paused, the page runs no frames and does not poll; it keeps the last world.
export const HOST_ENERGY_SAVER_EVENT = "blob-world-energy";
export const HOST_ENERGY_SAVER_GLOBAL = "blobWorldEnergyPaused";

/// The host's last energy-saver word: a later event, or the global it set
/// before this page listened. A browser tab has no host and is never paused.
export function hostEnergyPaused(event, host = globalThis) {
  if (event?.detail && typeof event.detail.paused === "boolean") return event.detail.paused;
  return host?.[HOST_ENERGY_SAVER_GLOBAL] === true;
}

/**
 * Restarts Phaser's existing requestAnimationFrame loop after the page or its
 * native host becomes visible again. Phaser's wake() is a no-op while
 * loop.running is true, so stop the possibly lost chain before waking it. This
 * only resets loop timing; the game, scene, and live node state stay intact.
 */
export function installMotionResumeLifecycle({
  getGame,
  host = globalThis,
  documentTarget = globalThis.document,
}) {
  const isHidden = () =>
    documentTarget?.hidden === true || documentTarget?.visibilityState === "hidden";
  // #194: neither does a page the energy saver paused. The scene resumes
  // itself when the host lifts the pause.
  let energyPaused = hostEnergyPaused(null, host);
  const onEnergy = (event) => { energyPaused = hostEnergyPaused(event, host); };
  const resume = () => {
    // #127: a hidden page runs no frames, whoever asks.
    if (isHidden() || energyPaused) return;
    const game = getGame();
    game?.events?.emit?.(GAME_RESUME_EVENT);
    const loop = game?.loop;
    if (!loop?.sleep || !loop?.wake) return;

    // focus() resets stale frame deltas before wake() immediately ticks once.
    loop.focus?.();
    loop.sleep();
    loop.wake();
  };
  const resumeWhenVisible = () => {
    if (!isHidden()) resume();
  };

  host.addEventListener(HOST_ENERGY_SAVER_EVENT, onEnergy);
  host.addEventListener(HOST_MOTION_RESUME_EVENT, resume);
  host.addEventListener("focus", resume);
  host.addEventListener("pageshow", resume);
  documentTarget?.addEventListener("visibilitychange", resumeWhenVisible);

  return () => {
    host.removeEventListener(HOST_ENERGY_SAVER_EVENT, onEnergy);
    host.removeEventListener(HOST_MOTION_RESUME_EVENT, resume);
    host.removeEventListener("focus", resume);
    host.removeEventListener("pageshow", resume);
    documentTarget?.removeEventListener("visibilitychange", resumeWhenVisible);
  };
}
