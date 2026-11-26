// #188: the web dashboard's Blob World overlay names how many machines the
// scene shows (it was "live scene · local machine" and showed only this one).
// Runs the page's real overlay script against a small fake DOM.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';

const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
assert.doesNotMatch(html, /local machine/, 'the overlay no longer claims to show only this machine');
assert.match(html, /<small id="blobWorldMachines">live scene<\/small>/, 'the subtitle starts without a count');

const block = html.match(/\/\* blob-overlay-contract:start \*\/([\s\S]*?)\/\* blob-overlay-contract:end \*\//)[1];
const contract = vm.runInNewContext(`(() => {${block}; return {blobWorldSubtitle, BLOB_MACHINES_MESSAGE};})()`);
assert.equal(contract.BLOB_MACHINES_MESSAGE, 'visualizer.blobWorld.machines', 'the scene and the page use one message type');
assert.equal(contract.blobWorldSubtitle(1), 'live scene · 1 machine');
assert.equal(contract.blobWorldSubtitle(2), 'live scene · 2 machines');
assert.equal(contract.blobWorldSubtitle(3), 'live scene · 3 machines');
for (const bad of [0, -2, 1.5, '2', null, undefined, Number.NaN, 5000]) {
  assert.equal(contract.blobWorldSubtitle(bad), 'live scene', `no invented count for ${String(bad)}`);
}

// The scene's message type is the one the page listens for.
const client = fs.readFileSync(new URL('../visualizer/visualizer/BlobWorldWeb/state/Client.js', import.meta.url), 'utf8');
assert.match(client, /export const MACHINES_MESSAGE_TYPE = "visualizer\.blobWorld\.machines";/);

// The real overlay script: the second inline script of the page.
const overlayScript = html.match(/<script>\s*(\(function \(\) \{\s*const overlay = document\.getElementById\("blobWorldOverlay"\);[\s\S]*?\}\)\(\);)\s*<\/script>/)[1];
function element(id) {
  return { id, hidden: true, textContent: '', attributes: {}, listeners: {},
    classList: { toggle() {} },
    getAttribute(name) { return this.attributes[name] ?? null; },
    setAttribute(name, value) { this.attributes[name] = String(value); },
    removeAttribute(name) { delete this.attributes[name]; },
    addEventListener(type, handler) { this.listeners[type] = handler; } };
}
const elements = Object.fromEntries(['blobWorldOverlay', 'blobWorldFrame', 'blobWorldOpen', 'blobWorldClose', 'blobWorldAwake',
  'blobWorldNames', 'blobWorldUnavailable', 'blobWorldLoading', 'blobWorldMachines'].map(id => [id, element(id)]));
elements.blobWorldMachines.textContent = 'live scene';
const frameWindow = {};
elements.blobWorldFrame.contentWindow = frameWindow;
const windowListeners = {};
const context = {
  document: { getElementById: id => elements[id] ?? null, addEventListener() {} },
  window: { location: { origin: 'http://127.0.0.1:8077' }, addEventListener: (type, handler) => { windowListeners[type] = handler; } },
  localStorage: { getItem: () => null, setItem() {} },
  fetch: () => { throw new Error('nothing is fetched until the overlay is opened'); },
};
vm.runInNewContext(overlayScript, context);
const deliver = (source, origin, data) => windowListeners.message({ source, origin, data });
const subtitle = () => elements.blobWorldMachines.textContent;

deliver(frameWindow, 'http://127.0.0.1:8077', { type: 'visualizer.blobWorld.machines', count: 2 });
assert.equal(subtitle(), 'live scene · 2 machines', 'the scene in the frame sets the count');
deliver({}, 'http://127.0.0.1:8077', { type: 'visualizer.blobWorld.machines', count: 9 });
assert.equal(subtitle(), 'live scene · 2 machines', 'another window cannot set it');
deliver(frameWindow, 'http://elsewhere.invalid', { type: 'visualizer.blobWorld.machines', count: 9 });
assert.equal(subtitle(), 'live scene · 2 machines', 'another origin cannot set it');
deliver(frameWindow, 'http://127.0.0.1:8077', { type: 'something-else', count: 9 });
deliver(frameWindow, 'http://127.0.0.1:8077', null);
assert.equal(subtitle(), 'live scene · 2 machines', 'other messages are ignored');
deliver(frameWindow, 'http://127.0.0.1:8077', { type: 'visualizer.blobWorld.machines', count: 1 });
assert.equal(subtitle(), 'live scene · 1 machine', 'one machine reads in the singular');
deliver(frameWindow, 'http://127.0.0.1:8077', { type: 'visualizer.blobWorld.machines', count: '<b>3</b>' });
assert.equal(subtitle(), 'live scene', 'a malformed count shows no number');
console.log('blob overlay machine count checks passed');
