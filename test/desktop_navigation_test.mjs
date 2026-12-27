import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import test from 'node:test';
import {runInNewContext} from 'node:vm';
import {navigation, showDialog} from '../public/chrome.js';

// Run the deferred script with the separate controls modules stubbed out.
const source = readFileSync(new URL('../public/desktop.js', import.meta.url), 'utf8').replaceAll('import(', 'importModule(');
const media = 'http://localhost/en/media/1';
const home = 'http://localhost/en';

function start({type = 'reload', selected = media, retried, key = 'entry', entry, state, uuid = true, loadControls, loadModule, post, update, interrupted} = {}) {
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
    documentElement:{dataset, toggleAttribute() {}}, hidden:true,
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
  let next = 0, poll;
  const location = new URL(selected);
  location.reload = () => reloads.push(location.href);
  const history = {state:entry, replaceState(value, _title, url) { this.state = value; if (url) location.href = url.href; }};
  const storage = new Map();
  if (interrupted) storage.set('faqieh-signout', interrupted);
  const noop = () => {};
  runInNewContext(source, {
    window, document, location, URL, AbortController, setInterval(callback) { poll = callback; }, requestAnimationFrame:noop,
    setTimeout(callback, ms) { timers.set(++next, {callback, ms}); return next; },
    clearTimeout(id) { timers.delete(id); },
    history, crypto:uuid ? crypto : {},
    performance:{getEntriesByType:() => [{type, name:media}]},
    sessionStorage:{getItem:key => key === 'faqieh-startup-reload' ? retried : storage.get(key),
      removeItem:key => storage.delete(key), setItem:(key, value) => storage.set(key,value)},
    importModule:async path => {
      if (loadControls && path.startsWith('/_desktop/chrome.js')) return loadControls(path);
      if (loadModule) return loadModule(path);
      return {install:noop, installAccount:options => { Object.assign(account, options); return noop; }, installPlayback:() => noop, installPrivacy:() => noop};
    },
    fetch:async (url, {signal, keepalive, body}) => {
      requests.push({url, signal, keepalive, body});
      if (post && url.endsWith('/signout')) return post();
      if (update && url.endsWith('/update')) return update();
      return {ok:!!state || url.endsWith('/signout'), json:async () => state};
    }
  });
  function traverse(url) {
    location.href = url;
    window.dispatchEvent(new Event('popstate'));
  }
  return {window, document, frame, dataset, reloads, requests, traverse, timers, account, history, storage, poll};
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
  assert.equal(page.dataset.privacyLock, '');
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

for (const uuid of [true, false]) test(`keyless web view stops a corrective reload loop (randomUUID: ${uuid})`, () => {
  const page = start({selected:home, key:null, entry:{other:1}, uuid});
  assert.deepEqual(page.reloads, [home]);
  page.window.dispatchEvent(new Event('pagehide'));
  const retried = page.storage.get('faqieh-startup-reload');
  assert.ok(retried);
  assert.equal(page.history.state.other, 1);
  const retry = start({selected:home, key:null, entry:page.history.state, retried, uuid});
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
    const dialog = page.document.body.last;
    if (!abort) {
      const [timer] = page.timers.values();
      assert.equal(timer.ms, 30000);
      assert.equal(dialog.button.disabled, true);
      timer.callback();
    }
    assert.deepEqual(page.reloads, [home]);
    assert.equal(page.frame.disabled, true);
    assert.equal(page.dataset.desktopReloading, '');
    assert.equal(page.requests.length, 0);
    assert.equal(dialog.open, true);
    assert.equal(dialog.button.disabled, false);
    dialog.button.onclick();
    assert.equal(dialog.isConnected, true);
    assert.equal(dialog.button.disabled, true);
    assert.deepEqual(page.reloads, [home, home]);
    page.traverse(media);
    const [back] = page.timers.values();
    back.callback();
    // The URL matches again, but the failed application never started.
    assert.equal(page.frame.disabled, true);
    assert.equal(dialog.button.disabled, false);
    assert.equal(page.requests.length, 0);
    dialog.button.onclick();
    assert.deepEqual(page.reloads, [home, home, media, media]);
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

test('a replacement link after abort never reissues a stale Back request', () => {
  const page = start({selected:home});
  page.window.navigation.dispatchEvent(new Event('navigateerror'));
  page.window.navigation.dispatchEvent(new Event('navigate'));
  const dialog = page.document.body.last;
  assert.equal(dialog.button.disabled, true);
  for (const timer of page.timers.values()) timer.callback();
  assert.equal(dialog.button.disabled, false);
  assert.deepEqual(page.reloads, [home]);
});

test('Turbo replacing history state cannot disable a retry after cancellation', () => {
  const page = start({selected:home});
  page.window.navigation.dispatchEvent(new Event('navigateerror'));
  page.window.navigation.dispatchEvent(Object.assign(new Event('navigate'), {destination:{sameDocument:true}}));
  assert.equal(page.document.body.last.button.disabled, false);
  assert.deepEqual(page.reloads, [home]);
});

test('Back supersedes sign-out before a corrective traversal consumes popstate', async () => {
  const page = start();
  await new Promise(setImmediate);
  const owns = page.account.depart();
  page.traverse(home);
  assert.deepEqual(page.reloads, [home]);
  assert.equal(owns(), false);
  const sending = page.account.send('signout');
  assert.equal(page.requests.at(-1).keepalive, true);
  await sending;
});

test('a live sign-out loses redirect ownership when Back replaces the pending request', async () => {
  const page = start({type:'navigate', selected:'http://localhost/en/search'});
  await new Promise(setImmediate);
  const owns = page.account.depart();
  assert.ok(owns());
  page.window.dispatchEvent(new Event('beforeunload'));
  assert.equal(owns(), false);
  page.window.navigation.dispatchEvent(new Event('navigateerror'));
  assert.equal(page.requests.length, 2);
});

for (const status of [0,409]) {
  test('a retained document forgets a failed sign-out after beforeunload, status ' + status, async () => {
    const state = {online:true, signedIn:true, accountVersion:1};
    const page = start({type:'navigate', selected:home, state, loadControls:() => ({appUpdate() {}, navigation() {}}),
      post:async () => {
        if (!status) throw new TypeError('interrupted');
        return {status, ok:false, json:async () => ({error:'library'})};
      }});
    await new Promise(setImmediate);
    page.account.depart();
    page.window.dispatchEvent(new Event('beforeunload'));
    await assert.rejects(page.account.signOut('1'));
    // A reload is possible before any recovery poll completes.
    assert.equal(page.storage.has('faqieh-signout'), false);
    page.window.navigation.dispatchEvent(new Event('navigateerror'));
    await new Promise(setImmediate);
    assert.equal(page.storage.has('faqieh-signout'), false);
    page.window.dispatchEvent(new Event('pagehide'));
    assert.equal(page.storage.has('faqieh-signout'), false);
  });
}

for (const reload of [false, true]) {
  test('transport failure during Back survives polling only for the same departure, reload ' + reload, async () => {
    const draws = [];
    const state = {online:true, signedIn:true, accountVersion:1};
    const page = start({type:'navigate', selected:home, state, key:null,
      loadControls:() => ({appUpdate() {}, navigation() { draws.push('draw'); }}),
      post:async () => { throw new TypeError('interrupted'); }});
    await new Promise(setImmediate);
    page.account.depart();
    page.window.dispatchEvent(new Event('beforeunload'));
    await assert.rejects(page.account.signOut('1'));
    page.account.pollDuringDeparture();
    await new Promise(setImmediate);
    assert.equal(draws.length, 2);
    assert.equal(page.storage.has('faqieh-signout'), false);
    if (reload) page.window.dispatchEvent(new Event('beforeunload'));
    page.window.dispatchEvent(new Event('pagehide'));
    assert.equal(page.storage.get('faqieh-signout'), reload ? undefined : '1');
    assert.equal(page.document.body.dataset.accountPending, '');
  });
}

test('a transport failure following pagehide leaves the interrupted action for the destination', async () => {
  const page = start({type:'navigate', post:async () => { throw new TypeError('interrupted'); }});
  await new Promise(setImmediate);
  page.window.dispatchEvent(new Event('pagehide'));
  await assert.rejects(page.account.signOut('1'));
  assert.equal(page.storage.get('faqieh-signout'), '1');
});

test('a keepalive that ignores abort cannot block a second explicit sign-out', async () => {
  let posts = 0;
  const page = start({type:'navigate',
    post:() => ++posts === 1 ? new Promise(() => {}) : {ok:true, json:async () => ({})}});
  await new Promise(setImmediate);
  const first = page.account.signOut('1');
  assert.equal(page.storage.get('faqieh-signout'), '1');
  const [timer] = page.timers.values();
  assert.equal(timer.ms, 4000);
  timer.callback();
  await assert.rejects(first, /timed out/);
  assert.equal(page.requests.at(-1).signal.aborted, true);
  assert.equal(page.storage.has('faqieh-signout'), false);
  await page.account.signOut('1');
  assert.equal(posts, 2);
  assert.equal(page.timers.size, 0);
});

test('Turbo replacing a poll during sign-out cannot send another copy of the same request', async () => {
  const state = {online:true, signedIn:true, accountVersion:1};
  const reply = Promise.withResolvers();
  const page = start({type:'navigate', state, interrupted:'1', post:() => reply.promise,
    loadControls:() => ({appUpdate() {}, navigation() {}})});
  await new Promise(setImmediate);
  const posts = () => page.requests.filter(r => r.url.endsWith('/signout')).length;
  assert.equal(posts(), 1);
  page.document.dispatchEvent(new Event('turbo:load'));
  await new Promise(setImmediate);
  assert.equal(posts(), 1);
  assert.equal(page.dataset.privacyLock, '');
  assert.equal(page.storage.get('faqieh-signout'), '1');
  state.signedIn = false;
  state.accountVersion = 2;
  page.document.dispatchEvent(new Event('turbo:load'));
  await new Promise(setImmediate);
  assert.equal(page.storage.has('faqieh-signout'), false);
  reply.reject(new TypeError('lost reply'));
  await new Promise(setImmediate);
  assert.equal(posts(), 1);
  assert.equal(page.timers.size, 0);
});

test('a stale state read after confirmed recovery polls without repeating sign-out', async () => {
  const state = {online:true, signedIn:true, accountVersion:1};
  const draws = [];
  const page = start({type:'navigate', state, interrupted:'1',
    loadControls:() => ({appUpdate() {}, navigation() { draws.push('draw'); }})});
  page.document.closest = () => null;
  await new Promise(setImmediate);
  page.document.dispatchEvent(new Event('turbo:frame-load'));
  await new Promise(setImmediate);
  assert.equal(page.dataset.privacyLock, '');
  assert.deepEqual(draws, []);
  assert.equal(page.storage.has('faqieh-signout'), false);
  state.signedIn = false;
  state.accountVersion = 2;
  page.document.dispatchEvent(new Event('turbo:frame-load'));
  await new Promise(setImmediate);
  assert.equal(page.requests.filter(r => r.url.endsWith('/signout')).length, 1);
  assert.deepEqual(draws, ['draw']);
});

test('repeated transport failures slow down sign-out without revealing or clearing the wrong account', async () => {
  const state = {online:true, signedIn:true, accountVersion:1};
  const notices = [];
  let posts = 0;
  const page = start({type:'navigate', state,
    loadControls:() => ({appUpdate() {}, navigation() {}}),
    post:async () => { posts++; throw new TypeError('interrupted'); }});
  await new Promise(setImmediate);
  page.window.toast = message => notices.push(message);
  page.document.closest = () => null;
  const downloads = {dataset:{}};
  page.document.querySelector = selector => selector === 'a[href="/_desktop/downloads"]' ? downloads : null;
  page.storage.set('faqieh-signout', '1');
  page.window.dispatchEvent(Object.assign(new Event('pageshow'), {persisted:true}));
  await new Promise(setImmediate);
  for (let index = 0; index < 3; index++) {
    state.count = index + 1;
    page.document.dispatchEvent(new Event('turbo:frame-load'));
    await new Promise(setImmediate);
    assert.equal(downloads.dataset.count, String(index + 1));
    assert.equal(page.dataset.privacyLock, '');
    assert.equal(page.storage.get('faqieh-signout'), '1');
  }
  assert.equal(posts, 2);
  assert.equal(notices.length, 1);
  state.accountVersion = 2;
  page.document.dispatchEvent(new Event('turbo:frame-load'));
  await new Promise(setImmediate);
  assert.equal(posts, 2);
  assert.equal(page.storage.has('faqieh-signout'), false);
});

test('recovery keeps transfer clicks and queue completion in sync without drawing the account', async () => {
  const state = {online:true, signedIn:true, accountVersion:1, count:1, pendingText:0, catalogPending:false, accepted:true,
    cards:{7:{bytes:10,total:100}}};
  const page = start({type:'navigate', state, interrupted:'1',
    post:async () => { throw new TypeError('interrupted'); }});
  page.window.toast = () => {};
  page.document.closest = () => null;
  const button = {dataset:{id:'7'}, matches:key => key === '[data-desktop-download=media]',
    setAttribute(key,value) { this[key] = value; }, toggleAttribute() {}, focus() {},
    closest:key => key === 'button,a' ? button : null};
  const label = {}, idle = {}, updates = {}, pending = {querySelector:() => label};
  page.document.querySelector = key => ({'[data-idle]':idle, '[data-queue-updates]':updates, '[data-queue-text]':pending})[key];
  page.document.querySelectorAll = key => key === '[data-desktop-download=media]' ? [button] : [];
  const click = async () => {
    const event = new Event('click');
    Object.defineProperty(event, 'target', {value:button});
    page.document.dispatchEvent(event);
    await new Promise(setImmediate);
  };
  await new Promise(setImmediate);
  assert.equal(button['aria-label'], 'Cancel download');
  assert.ok(idle.hidden);
  await click();
  assert.deepEqual(JSON.parse(page.requests.find(r => r.url.endsWith('/control')).body), {action:'cancel', id:'7'});
  state.cards = {7:{saved_at:1}};
  state.count = 0;
  state.pendingText = 1;
  page.document.dispatchEvent(new Event('turbo:frame-load'));
  await new Promise(setImmediate);
  assert.equal(label.textContent, '1');
  assert.equal(pending.hidden, false);
  assert.equal(button['aria-label'], 'Downloaded');
  state.pendingText = 0;
  await click();
  assert.deepEqual(JSON.parse(page.requests.find(r => r.url.endsWith('/remove')).body), {ids:['7']});
  assert.ok(!page.requests.some(r => r.url.endsWith('/download')));
  assert.equal(idle.hidden, false);
  assert.equal(page.dataset.privacyLock, '');
  assert.equal(page.storage.get('faqieh-signout'), '1');
  assert.deepEqual(page.reloads, []);
});

test('checking on a metered connection explains the download before sending the request', async () => {
  let dialog;
  const page = start({type:'navigate', state:{online:true, connected:true, metered:true},
    loadControls:() => ({appUpdate() {}, navigation() {}, showDialog({message}) {
      dialog = Object.assign(new EventTarget(), {message});
      return dialog;
    }})});
  await new Promise(setImmediate);
  const button = {dataset:{}, matches:selector => selector.includes('[data-update-check]'),
    hasAttribute:key => key === 'data-update-check'};
  for (const value of ['cancel','accept']) {
    const event = new Event('click');
    Object.defineProperty(event, 'target', {value:{closest:key => key === 'button,a' ? button : null}});
    page.document.dispatchEvent(event);
    await new Promise(setImmediate);
    assert.match(dialog.message, /512 MiB/);
    assert.ok(button.disabled);
    assert.equal(page.requests.length, 1);
    dialog.returnValue = value;
    dialog.dispatchEvent(new Event('close'));
    await new Promise(setImmediate);
    assert.equal(button.disabled, false);
  }
  assert.equal(page.requests.length, 2);
  assert.equal(page.requests.at(-1).url, '/_desktop/update');
});

test('update actions distinguish a failed reveal from a failed proxy request', async () => {
  let error;
  const messages = [];
  const page = start({type:'navigate', state:{online:true, connected:true},
    loadControls:() => ({appUpdate() {}, navigation() {}}),
    update:() => ({ok:false, status:422, json:async () => ({error})})});
  await new Promise(setImmediate);
  page.window.toast = message => messages.push(message);
  for (const [action, failure, expected] of [
    ['preserved', 'update', /open the updates folder/],
    ['installer', 'update', /show the installer/],
    ['preserved', 'library', /Could not finish/]
  ]) {
    error = failure;
    const key = 'data-show-' + action;
    const button = {dataset:{}, matches:selector => selector.includes(key), hasAttribute:name => name === key};
    const event = new Event('click');
    Object.defineProperty(event, 'target', {value:{closest:key => key === 'button,a' ? button : null}});
    page.document.dispatchEvent(event);
    await new Promise(setImmediate);
    assert.equal(button.disabled, false);
    assert.match(messages.shift(), expected);
  }
});

test('a locked live page offers Stay after a failed sign-out and a reconnect', async () => {
  const state = {online:true, signedIn:true, accountVersion:1};
  const page = start({type:'navigate', selected:home, state, loadControls:() => ({appUpdate() {}, navigation() {}})});
  await new Promise(setImmediate);
  page.account.depart();
  page.traverse(home + '#main-content');
  page.dataset.privacyLock = '';
  page.account.pollDuringDeparture();
  await new Promise(setImmediate);
  const stay = page.document.body.last;
  assert.equal(stay.id, 'desktop-stay');
  page.traverse(home + '#another');
  assert.equal(stay.isConnected, true);
  assert.equal(page.timers.size, 0);
});

test('pagehide without beforeunload also retires the sign-out redirect', async () => {
  const page = start({type:'navigate'});
  await new Promise(setImmediate);
  const owns = page.account.depart();
  page.window.dispatchEvent(new Event('pagehide'));
  assert.equal(owns(), false);
  page.account.pollDuringDeparture();
  assert.equal(page.requests.length, 1);
  assert.equal(page.timers.size, 0);
});

function submit(page, {method = 'post', target = '', prevented = false, overrides = {}} = {}) {
  const event = new Event('submit', {cancelable:true});
  Object.defineProperty(event, 'target', {value:{method, target}});
  event.submitter = {getAttribute:key => overrides[key] ?? null};
  if (prevented) event.preventDefault();
  page.window.dispatchEvent(event);
}

test('a native sign-in left on screen without beforeunload recovers controls on the next poll', async () => {
  const first = Promise.withResolvers();
  const calls = [], draws = [];
  const page = start({type:'navigate', selected:'http://localhost/en/users/sign_in', state:{online:true},
    loadControls(path) {
      calls.push(path);
      return calls.length === 1 ? first.promise : {appUpdate() {}, navigation() { draws.push('current'); }};
    }
  });
  await new Promise(setImmediate);
  submit(page);
  await page.poll();
  await new Promise(setImmediate);
  assert.deepEqual(calls, ['/_desktop/chrome.js', '/_desktop/chrome.js?retry=1']);
  assert.deepEqual(draws, ['current']);
  first.resolve({appUpdate() {}, navigation() { draws.push('stale'); }});
  submit(page);
  await page.poll();
  await new Promise(setImmediate);
  assert.equal(calls.length, 2);
  assert.deepEqual(draws, ['current', 'current']);
});

test('prevented submissions, dialogs and other targets leave an unfinished import alone', async () => {
  const first = Promise.withResolvers();
  const calls = [];
  const page = start({type:'navigate', state:{online:true}, loadControls(path) {
    calls.push(path);
    return first.promise;
  }});
  await new Promise(setImmediate);
  submit(page, {prevented:true});
  submit(page, {method:'dialog'});
  submit(page, {target:'export'});
  submit(page, {overrides:{formtarget:'_blank'}});
  submit(page, {overrides:{formmethod:'dialog'}});
  await page.poll();
  assert.deepEqual(calls, ['/_desktop/chrome.js']);
  first.resolve({appUpdate() {}, navigation() {}});
  await new Promise(setImmediate);
});

test('a cold controls import interrupted by submission uses a fresh URL only until it loads', async () => {
  const pending = Promise.withResolvers();
  const calls = [], draws = [];
  const ui = {appUpdate() {}, navigation() { draws.push('current'); }};
  const page = start({type:'navigate', selected:'http://localhost/en/users/sign_in', state:{online:true},
    loadControls(path) {
      calls.push(path);
      return calls.length === 1 ? pending.promise : ui;
    }
  });
  await new Promise(setImmediate);
  submit(page);
  page.window.dispatchEvent(new Event('beforeunload'));
  page.document.dispatchEvent(new Event('turbo:load'));
  await new Promise(setImmediate);
  pending.resolve({appUpdate() { draws.push('stale'); }, navigation() { draws.push('stale'); }});
  await new Promise(setImmediate);
  page.window.dispatchEvent(new Event('beforeunload'));
  page.document.dispatchEvent(new Event('turbo:load'));
  await new Promise(setImmediate);
  assert.deepEqual(calls, ['/_desktop/chrome.js', '/_desktop/chrome.js?retry=1']);
  assert.deepEqual(draws, ['current', 'current']);
});

for (const cold of ['account.js','privacy.js','study.js','playback.mjs']) {
  test('an interrupted ' + cold + ' recovers with one installation and shared playback', async () => {
    const pending = Promise.withResolvers();
    const installs = [], loads = [], shared = [];
    const playback = {installPlayback() { installs.push('playback'); return () => {}; }};
    const modules = {
      'account.js':{installAccount() { installs.push('account'); return () => {}; }},
      'privacy.js':{installPrivacy(options) { installs.push('privacy'); shared.push(options.playback); return () => {}; }},
      'study.js':{install(options) { installs.push('study'); shared.push(options.playback); }},
      'playback.mjs':playback
    };
    const page = start({type:'navigate', state:{online:true},
      loadControls:() => ({appUpdate() {}, navigation() {}}),
      loadModule(path) {
        const file = path.split('/').pop();
        loads.push(file);
        return file === cold ? pending.promise : modules[file.split('?')[0]];
      }
    });
    await new Promise(setImmediate);
    page.window.dispatchEvent(new Event('beforeunload'));
    page.document.dispatchEvent(new Event('turbo:load'));
    await new Promise(setImmediate);
    if (cold === 'playback.mjs') pending.reject(new Error('cancelled'));
    else pending.resolve(modules[cold]);
    page.window.dispatchEvent(new Event('beforeunload'));
    page.document.dispatchEvent(new Event('turbo:load'));
    await new Promise(setImmediate);
    assert.deepEqual(installs.sort(), ['account','playback','privacy','study']);
    assert.deepEqual(shared, [playback, playback]);
    assert.equal(await page.window.faqiehDesktop.playback, playback);
    assert.ok(loads.includes(cold + '?retry=1'));
    assert.ok(!loads.some(path => path.includes('retry=2')));
  });
}
