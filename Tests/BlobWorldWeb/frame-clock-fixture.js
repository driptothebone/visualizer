export const CLOCK_MS = 1000 / 120;
const FRAME_MS = 1000 / 60;

// Browser scheduling without real delays. Only the governor decides which
// ticks render, and the Phaser stand-in receives their actual deltas.
export function installTestClock(field) {
  const callbacks = new Map();
  let nextId = 0;
  const schedule = (callback, delay) => {
    const id = ++nextId;
    callbacks.set(id, { callback, due: field.clock + delay });
    return id;
  };
  Object.assign(field.host, {
    requestAnimationFrame: (callback) => schedule(callback, FRAME_MS),
    cancelAnimationFrame: (id) => callbacks.delete(id),
    setTimeout: schedule,
    clearTimeout: (id) => callbacks.delete(id),
  });
  field.loop.lastTime = field.clock;
  field.loop.resetDelta = () => { field.loop.lastTime = field.clock; };
  field.loop.tick = () => {
    field.frame(field.clock - field.loop.lastTime);
    field.loop.lastTime = field.clock;
  };
  field.tickClock = () => {
    field.clock += CLOCK_MS;
    for (const [id, entry] of [...callbacks]) {
      if (entry.due <= field.clock + 1e-6 && callbacks.delete(id)) entry.callback();
    }
  };
}
