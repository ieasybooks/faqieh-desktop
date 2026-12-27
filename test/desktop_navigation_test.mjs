import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import test from 'node:test';
import {runInNewContext} from 'node:vm';
import {navigation} from '../public/chrome.js';

// Run the deferred script with the separate controls modules stubbed out.
const source = readFileSync(new URL('../public/desktop.js', import.meta.url), 'utf8').replaceAll('import(', 'load(');
const media = 'http://localhost/en/media/1';
const home = 'http://localhost/en';

function start({type = 'reload', selected = media, retried = false} = {}) {
  const window = Object.assign(new EventTarget(), {navigation:new EventTarget()});
  window.top = window;
  const frame = {
    setAttribute() { this.disabled = true; },
    removeAttribute() { this.disabled = false; }
  };
  const dataset = {};
  const document = Object.assign(new EventTarget(), {
    documentElement:{dataset}, hidden:true,
    body:{dataset:{}, hasAttribute:() => false, querySelector:() => null},
    querySelector:() => null,
    querySelectorAll:selector => selector.startsWith('turbo-frame') && !frame.disabled ? [frame] : []
  });
  const reloads = [], requests = [];
  const location = new URL(selected);
  location.reload = () => reloads.push(location.href);
  const noop = () => {};
  runInNewContext(source, {
    window, document, location, URL, AbortController, setInterval:noop, requestAnimationFrame:noop,
    history:{replaceState(_state, _title, url) { location.href = url.href; }},
    performance:{getEntriesByType:() => [{type, name:media}]},
    sessionStorage:{getItem:() => retried, removeItem:noop, setItem:noop},
    load:async () => ({install:noop, installAccount:noop, installPlayback:noop, installPrivacy:noop}),
    fetch:async (url, {signal}) => { requests.push({url, signal}); return {ok:false}; }
  });
  function traverse(url) {
    location.href = url;
    window.dispatchEvent(new Event('popstate'));
  }
  return {window, document, frame, dataset, reloads, requests, traverse};
}

test('a failed Turbo script leaves Back protected even after DOMContentLoaded', () => {
  const page = start();
  page.document.dispatchEvent(new Event('DOMContentLoaded'));
  page.traverse(media + '?desktop_recording=none#segment-17');
  assert.deepEqual(page.reloads, []);
  page.traverse(home);
  assert.deepEqual(page.reloads, [home]);
  assert.equal(page.requests[0].signal.aborted, true);
  assert.equal(page.frame.disabled, true);
  assert.equal(page.dataset.desktopReloading, '');
});

test('provisional navigation permits the controls request but recovery can still cancel it', async t => {
  const header = {isConnected:true, querySelector:() => null, append:assert.fail};
  globalThis.document = {
    documentElement:{lang:'en'}, querySelector:() => header,
    createElement:() => ({content:{querySelector:assert.fail}})
  };
  t.after(() => delete globalThis.document);
  const controller = new AbortController();
  const response = Promise.withResolvers();
  t.mock.method(globalThis, 'fetch', (path, options) => {
    assert.equal(path, '/_desktop/chrome');
    assert.equal(options.keepalive, true);
    assert.equal(options.signal, controller.signal);
    return response.promise;
  });
  const pending = navigation({online:true}, controller.signal);
  controller.abort();
  response.resolve({ok:true, text:async () => ''});
  await pending;
});

test('a second traversal can supersede the corrective reload, even after a navigation abort', () => {
  const page = start({type:'back_forward', selected:home});
  assert.deepEqual(page.reloads, [home]);
  page.window.Turbo = {};
  page.document.dispatchEvent(new Event('turbo:load'));
  page.window.navigation.dispatchEvent(Object.assign(new Event('navigateerror'), {error:{name:'AbortError'}}));
  page.traverse(media);
  assert.deepEqual(page.reloads, [home, media]);
  assert.deepEqual(page.requests, []);
  page.window.dispatchEvent(Object.assign(new Event('pageshow'), {persisted:true}));
  assert.equal(page.frame.disabled, false);
  assert.equal(page.dataset.desktopReloading, undefined);
});

test('a corrective reload has a single retry and hands history back to Turbo', () => {
  const page = start({selected:home, retried:true});
  assert.deepEqual(page.reloads, []);
  page.window.Turbo = {};
  page.document.dispatchEvent(new Event('turbo:load'));
  page.traverse(home + '/privacy');
  assert.deepEqual(page.reloads, []);
});

test('an unnumbered document reloads a replacement without sending a stale confirmation', async () => {
  const page = start();
  const player = {dataset:{mediaShow:'1'}};
  const body = {hasAttribute:() => false, querySelector:() => player};
  assert.equal(await page.window.faqiehDesktop.preparePlayer(body, () => {}), false);
  assert.deepEqual(page.reloads, [media + '?desktop_recording=none']);
  assert.ok(page.requests.every(({url}) => !url.endsWith('/displayed')));
});
