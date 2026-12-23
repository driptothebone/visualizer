export const HOST_MOTION_RESUME_EVENT = "blob-world-resume";
// Announced on the game's emitter to refresh state and raise the frame rate
// when a view becomes visible again.
export const GAME_RESUME_EVENT = "blob-world-resume";
// #135: the native host dispatches this on the page whenever the app has
// published a changed Blob World state (BlobWorldRuntimePolicy
// .hostStateChangedEvent names the same string). The scene fetches /state at
// once instead of waiting for its fallback timer, which WebKit throttles in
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

export function installMotionResumeLifecycle({
  getGame,
  host = globalThis,
  documentTarget = globalThis.document,
}) {
  const isHidden = () => host.blobWorldNativeClock !== true &&
    (documentTarget?.hidden === true || documentTarget?.visibilityState === "hidden");
  let energyPaused = hostEnergyPaused(null, host);
  const onEnergy = (event) => { energyPaused = hostEnergyPaused(event, host); };
  const resume = () => {
    if (isHidden() || energyPaused) return;
    getGame()?.events?.emit(GAME_RESUME_EVENT);
  };
  const onVisibility = () => {
    // WebKit can report a visible second screen as hidden on focus loss.
    // The native view already sends the actual visibility transitions.
    if (host.blobWorldNativeClock !== true) resume();
  };

  host.addEventListener(HOST_ENERGY_SAVER_EVENT, onEnergy);
  host.addEventListener(HOST_MOTION_RESUME_EVENT, resume);
  host.addEventListener("focus", resume);
  host.addEventListener("pageshow", resume);
  documentTarget?.addEventListener("visibilitychange", onVisibility);

  return () => {
    host.removeEventListener(HOST_ENERGY_SAVER_EVENT, onEnergy);
    host.removeEventListener(HOST_MOTION_RESUME_EVENT, resume);
    host.removeEventListener("focus", resume);
    host.removeEventListener("pageshow", resume);
    documentTarget?.removeEventListener("visibilitychange", onVisibility);
  };
}
