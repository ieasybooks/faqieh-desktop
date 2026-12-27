import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import test from 'node:test';
import {runInNewContext} from 'node:vm';
import {navigation, showDialog} from '../public/chrome.js';

// Run the deferred script with the separate controls modules stubbed out.
const source = readFileSync(new URL('../public/desktop.js', import.meta.url), 'utf8').replaceAll('import(', 'load(');
const media = 'http://localhost/en/media/1';
const home = 'http://localhost/en';

function start({type = 'reload', selected = media, retried, key = 'entry', entry, state} = {}) {
  const window = Object.assign(new EventTarget(), {navigation:new EventTarget()});
  if (key) window.navigation.currentEntry = {key};
  else delete window.navigation;
  window.top = window;
  const frame = {
    setAttribute() { this.disabled = true; },
    removeAttribute() { this.disabled = false; }
  };
  const dataset = {};
  const document = Object.assign(new EventTarget(), {
    documentElement:{dataset}, hidden:true,
    body:{dataset:{}, hasAttribute:() => false, querySelector:() => null,
      append(element) { this.last = element; element.isConnected = true; }},
    createElement:() => ({
      append(button) { this.button = button; }, showModal() { this.open = true; },
      remove() { this.isConnected = false; }
    }),
    querySelector:() => null,
    querySelectorAll:selector => selector.startsWith('turbo-frame') && !frame.disabled ? [frame] : []
  });
  const reloads = [], requests = [], timers = new Map(), account = {};
  let next = 0;
  const location = new URL(selected);
  location.reload = () => reloads.push(location.href);
  const history = {state:entry, replaceState(value, _title, url) { this.state = value; if (url) location.href = url.href; }};
  const storage = new Map();
  const noop = () => {};
  runInNewContext(source, {
    window, document, location, URL, AbortController, setInterval:noop, requestAnimationFrame:noop,
    setTimeout(callback, ms) { timers.set(++next, {callback, ms}); return next; },
    clearTimeout(id) { timers.delete(id); },
    history, crypto,
    performance:{getEntriesByType:() => [{type, name:media}]},
    sessionStorage:{getItem:() => retried, removeItem:noop, setItem:(key, value) => storage.set(key,value)},
    load:async () => ({install:noop, installAccount:options => { Object.assign(account, options); return noop; }, installPlayback:noop, installPrivacy:noop}),
    fetch:async (url, {signal}) => { requests.push({url, signal}); return {ok:!!state, json:async () => state}; }
  });
  function traverse(url) {
    location.href = url;
    window.dispatchEvent(new Event('popstate'));
  }
  return {window, document, frame, dataset, reloads, requests, traverse, timers, account, history, storage};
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

test('local input cannot restart polling until the navigation is cancelled', () => {
  const page = start({type:'navigate', selected:'http://localhost/_desktop/settings'});
  page.document.body.hasAttribute = key => key === 'data-local';
  page.window.dispatchEvent(new Event('beforeunload'));
  assert.equal(page.requests[0].signal.aborted, true);
  page.document.dispatchEvent(new Event('keydown'));
  page.document.dispatchEvent(new Event('pointerdown'));
  page.window.dispatchEvent(new Event('pageshow'));
  assert.equal(page.requests.length, 1);
  page.window.navigation.dispatchEvent(new Event('navigateerror'));
  assert.equal(page.requests.length, 2);
  assert.equal(page.requests[1].signal.aborted, false);
  assert.equal(page.timers.size, 0);
});

test('a web view without a cancellation event eventually resumes local polls', () => {
  const page = start({type:'navigate', selected:'http://localhost/_desktop/downloads'});
  page.document.body.hasAttribute = key => key === 'data-local';
  page.window.dispatchEvent(new Event('beforeunload'));
  const [timer] = page.timers.values();
  assert.equal(timer.ms, 30000);
  timer.callback();
  assert.equal(page.requests.length, 2);
  assert.equal(page.requests[1].signal.aborted, false);
});

test('polling after the deadline cannot replace a pending departure without an explicit choice', async () => {
  const selected = 'http://localhost/_desktop/settings';
  const page = start({type:'navigate', selected, state:{accountVersion:2}});
  page.document.body.hasAttribute = key => key === 'data-local';
  page.document.body.dataset.accountVersion = '1';
  page.window.dispatchEvent(new Event('beforeunload'));
  const [timer] = page.timers.values();
  timer.callback();
  await new Promise(setImmediate);
  assert.deepEqual(page.reloads, []);
  assert.equal(page.document.body.dataset.accountVersion, '1');
  const stay = page.document.body.last;
  assert.equal(stay.id, 'desktop-stay');
  let stopped = false;
  page.window.stop = () => { stopped = true; };
  stay.onclick();
  await new Promise(setImmediate);
  assert.ok(stopped);
  assert.equal(stay.isConnected, false);
  assert.deepEqual(page.reloads, [selected]);
});

test('an account change reloads a local document even when its URL has a passage fragment', async () => {
  const selected = media + '?t=30#segment-17';
  const page = start({type:'navigate', selected, state:{accountVersion:2}});
  page.document.body.hasAttribute = key => key === 'data-local';
  page.document.body.dataset.accountVersion = '1';
  await new Promise(setImmediate);
  assert.deepEqual(page.reloads, [selected]);
});

test('signing out from a live search also pauses polling until cancellation', async () => {
  const page = start({type:'navigate', selected:'http://localhost/en/search'});
  await new Promise(resolve => setImmediate(resolve));
  page.document.dispatchEvent(new Event('turbo:load'));
  page.account.depart();
  assert.equal(page.requests[1].signal.aborted, true);
  page.document.dispatchEvent(new Event('turbo:load'));
  assert.equal(page.requests.length, 2);
  page.account.resumePolling();
  assert.equal(page.requests.length, 3);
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

test('a cancelled menu request leaves a concurrent confirmation and its cached markup usable', async t => {
  const header = {isConnected:true, querySelector:() => null};
  const heading = {focus() {}};
  const dialog = {querySelector:() => heading, addEventListener() {}, showModal() {}};
  const source = {querySelector:() => ({cloneNode:() => ({querySelector:() => dialog})})};
  globalThis.document = {
    documentElement:{lang:'ar'}, querySelector:() => header, getElementById:() => null,
    body:{append() {}}, createElement:() => ({content:source})
  };
  t.after(() => delete globalThis.document);
  let requests = 0;
  t.mock.method(globalThis, 'fetch', async (_path, {signal}) => {
    requests++;
    if (signal) return new Promise((_, reject) => signal.addEventListener('abort', () => reject(signal.reason)));
    return {ok:true, text:async () => ''};
  });
  const controller = new AbortController();
  const menu = navigation({online:true}, controller.signal);
  const confirmation = showDialog({title:'First'});
  controller.abort();
  await assert.rejects(menu, {name:'AbortError'});
  assert.equal(await confirmation, dialog);
  assert.equal(await showDialog({title:'Second'}), dialog);
  assert.equal(requests, 2);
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

test('a successful corrective reload hands history back to Turbo', () => {
  const page = start({selected:media, retried:'entry'});
  assert.deepEqual(page.reloads, []);
  page.window.Turbo = {};
  page.document.dispatchEvent(new Event('turbo:load'));
  page.traverse(home + '/privacy');
  assert.deepEqual(page.reloads, []);
});

test('an entry without Navigation API or Turbo state still stops a corrective reload loop', () => {
  const page = start({selected:home, key:null, entry:{other:1}});
  assert.deepEqual(page.reloads, [home]);
  page.window.dispatchEvent(new Event('pagehide'));
  const retried = page.storage.get('faqieh-startup-reload');
  assert.ok(retried);
  assert.equal(page.history.state.other, 1);
  const retry = start({selected:home, key:null, entry:page.history.state, retried});
  assert.deepEqual(retry.reloads, []);
  assert.equal(retry.document.body.last.open, true);
  retry.traverse(media);
  assert.deepEqual(retry.reloads, [media]);
});

test('a traversal before the corrective page starts gets its own retry', () => {
  const page = start({selected:home, retried:'previous'});
  assert.deepEqual(page.reloads, [home]);
  page.window.dispatchEvent(new Event('pagehide'));
  assert.equal(page.timers.size, 0);
});

test('a superseding passage change replaces the abort timer and reloads its own fragment', () => {
  const page = start({selected:home});
  page.window.navigation.dispatchEvent(Object.assign(new Event('navigateerror'), {error:{name:'AbortError'}}));
  page.traverse(home + '#segment-17');
  assert.deepEqual(page.reloads, [home, home + '#segment-17']);
  assert.deepEqual([...page.timers.values()].map(timer => timer.ms), [30000]);
});

for (const abort of [true, false]) {
  test(`a corrective reload ending in ${abort ? 'an abort' : 'no response event'} keeps the wrong page suspended`, () => {
    const page = start({selected:home});
    if (abort) page.window.navigation.dispatchEvent(Object.assign(new Event('navigateerror'), {error:{name:'AbortError'}}));
    const [timer] = page.timers.values();
    assert.equal(timer.ms, abort ? 500 : 30000);
    timer.callback();
    if (abort) {
      assert.deepEqual(page.reloads, [home, home]);
      page.window.navigation.dispatchEvent(new Event('navigateerror'));
      const [again] = page.timers.values();
      again.callback();
    }
    assert.equal(page.frame.disabled, true);
    assert.equal(page.dataset.desktopReloading, '');
    assert.equal(page.requests.length, 0);
    assert.equal(page.document.body.last.open, true);
    page.document.body.last.button.onclick();
    assert.deepEqual(page.reloads, abort ? [home, home, home] : [home, home]);
    page.traverse(media);
    const [back] = page.timers.values();
    back.callback();
    assert.equal(page.frame.disabled, false);
    assert.equal(page.dataset.desktopReloading, undefined);
    assert.equal(page.requests.length, 1);
  });
}

test('an unnumbered document reloads a replacement without sending a stale confirmation', async () => {
  const page = start();
  const player = {dataset:{mediaShow:'1'}};
  const body = {hasAttribute:() => false, querySelector:() => player};
  assert.equal(await page.window.faqiehDesktop.preparePlayer(body, () => {}), false);
  assert.deepEqual(page.reloads, [media + '?desktop_recording=none']);
  assert.ok(page.requests.every(({url}) => !url.endsWith('/displayed')));
});
