import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import test from 'node:test';
import {runInNewContext} from 'node:vm';
import {navigation, showDialog} from '../public/chrome.js';

// Run the deferred script with the separate controls modules stubbed out.
const source = readFileSync(new URL('../public/desktop.js', import.meta.url), 'utf8').replaceAll('import(', 'importModule(');
const media = 'http://localhost/en/media/1';
const home = 'http://localhost/en';

function start({type = 'reload', selected = media, state, lang = 'en', loadControls, loadModule, update} = {}) {
  const window = Object.assign(new EventTarget(), {navigation:new EventTarget()});
  window.top = window;
  const dataset = {};
  const document = Object.assign(new EventTarget(), {
    documentElement:{dataset, lang, toggleAttribute() {}}, hidden:true,
    body:{dataset:{}, hasAttribute:() => false, querySelector:() => null,
      append(element) { this.last = element; element.isConnected = true; }},
    createElement:() => ({
      append(button) { this.button = button; }, showModal() { this.open = true; },
      remove() { this.isConnected = false; }
    }),
    querySelector:() => null,
    querySelectorAll:() => []
  });
  const reloads = [], requests = [], account = {};
  let poll;
  const location = new URL(selected);
  location.reload = () => reloads.push(location.href);
  location.replace = url => reloads.push(String(url));
  const noop = () => {};
  runInNewContext(source, {
    window, document, location, URL, AbortController, setInterval(callback) { poll = callback; },
    setTimeout, clearTimeout,
    performance:{getEntriesByType:() => [{type, name:media}]},
    importModule:async path => {
      if (loadControls && path.startsWith('/_desktop/chrome.js')) return loadControls(path);
      if (loadModule) return loadModule(path);
      return {install:noop, installAccount:options => { Object.assign(account, options); return noop; }, installPlayback:() => noop, installPrivacy:() => noop};
    },
    fetch:async (url, {signal, keepalive, body} = {}) => {
      requests.push({url, signal, keepalive, body});
      if (update && url.endsWith('/update')) return update();
      return {ok:!!state || url.endsWith('/language') || url.endsWith('/prepare'), json:async () => state || {}};
    }
  });
  function traverse(url) {
    location.href = url;
    window.dispatchEvent(new Event('popstate'));
  }
  return {window, document, dataset, reloads, requests, traverse, account, poll};
}

test('pre-Turbo Back traversal reloads when the URL no longer matches', () => {
  const page = start();
  page.traverse(media + '#segment-17');
  assert.deepEqual(page.reloads, []);
  page.traverse(home);
  assert.deepEqual(page.reloads, [home]);
});

test('a completed Turbo startup hands history back to Turbo', () => {
  const page = start({selected:media});
  assert.deepEqual(page.reloads, []);
  page.window.Turbo = {};
  page.document.dispatchEvent(new Event('turbo:load'));
  page.traverse(home + '/privacy');
  assert.deepEqual(page.reloads, []);
});

test('beforeunload pauses reloads during a slow navigation and pageshow resumes polling', async () => {
  const selected = 'http://localhost/_desktop/settings';
  const page = start({type:'navigate', selected, state:{online:true, accountVersion:2}});
  page.document.body.hasAttribute = key => key === 'data-local';
  page.document.body.dataset.accountVersion = '1';
  page.window.dispatchEvent(new Event('beforeunload'));
  await page.poll();
  await new Promise(setImmediate);
  assert.deepEqual(page.reloads, []);
  page.window.dispatchEvent(new Event('pageshow'));
  await new Promise(setImmediate);
  assert.deepEqual(page.reloads, [selected]);
});

test('account change reloads stale documents but skips /users/ forms and fresh matching Turbo bodies', async () => {
  // Fresh matching body does not reload even if previous JS state had an older accountVersion.
  const state = {online:true, accountVersion:1};
  const page = start({type:'navigate', selected:home, state, loadControls:() => ({appUpdate() {}, navigation() {}})});
  page.document.body.dataset.accountVersion = '1';
  await new Promise(setImmediate);
  assert.deepEqual(page.reloads, []);
  state.accountVersion = 2;
  page.document.body.dataset.accountVersion = '2';
  page.document.dispatchEvent(new Event('turbo:load'));
  await new Promise(setImmediate);
  assert.deepEqual(page.reloads, []);

  // Auth form skips account-change reload even if accountVersion bumped during submission.
  const form = start({type:'navigate', selected:'http://localhost/en/users/sign_in', state:{online:true, accountVersion:2},
    loadControls:() => ({appUpdate() {}, navigation() {}})});
  form.document.body.dataset.accountVersion = '1';
  await new Promise(setImmediate);
  assert.deepEqual(form.reloads, []);

  // Stale non-auth page reloads cleanly (even with a passage fragment).
  const selected = media + '?t=30#segment-17';
  const stale = start({type:'navigate', selected, state:{online:true, accountVersion:2}});
  stale.document.body.hasAttribute = key => key === 'data-local';
  stale.document.body.dataset.accountVersion = '1';
  await new Promise(setImmediate);
  assert.deepEqual(stale.reloads, [selected]);
});

test('switching language on Settings warms /_desktop/prepare before reloading while online', async () => {
  const page = start({type:'navigate', selected:'http://localhost/_desktop/settings', lang:'ar',
    state:{online:true, accountVersion:1}, loadControls:() => ({appUpdate() {}, navigation() {}})});
  await new Promise(setImmediate);
  const button = {dataset:{language:'en'}, matches:selector => selector === '[data-language]', hasAttribute:() => false};
  const event = new Event('click');
  Object.defineProperty(event, 'target', {value:{closest:key => key === 'button,a' ? button : null}});
  page.document.dispatchEvent(event);
  await new Promise(setImmediate);
  assert.ok(page.requests.some(r => r.url === '/_desktop/language'));
  assert.ok(page.requests.some(r => r.url === '/_desktop/prepare'));
  assert.deepEqual(page.reloads, ['http://localhost/_desktop/settings']);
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

for (const lang of ['en', 'ar']) {
  test(`checking on a metered connection uses Latin 512 MiB digits in ${lang}`, async () => {
    let dialog;
    const page = start({type:'navigate', lang, state:{online:true, connected:true, metered:true},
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
      assert.match(dialog.message, /512/);
      assert.doesNotMatch(dialog.message, /[٠-٩]/);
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
}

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
    assert.ok(loads.includes(cold + '?retry=1'));
  });
}

test('Downloads search overlay clears stale offline offer and shows live recovery link after reconnect', async () => {
  let state = {online:false, lang:'en', accountVersion:1, cards:{}};
  const page = start({type:'navigate', selected:'http://localhost/_desktop/downloads', lang:'en', state,
    loadControls:() => ({appUpdate() {}, navigation() {}})});
  page.document.body.hasAttribute = key => key === 'data-local';
  const dialog = {
    offer: null,
    append(el) { this.offer = el; el.isConnected = true; }
  };
  let savedResults = null;
  const panel = {
    dataset:{searchResponseUrl:'/en/search?q=quran'},
    getClientRects:() => [{}],
    closest:selector => selector === 'dialog' ? dialog : null,
    parentElement:{querySelector:selector => selector === '[data-saved-results]' ? savedResults : null}
  };
  const workspace = {
    dataset:{globalSearchUrlValue:'/en/search'},
    querySelector:() => null,
    querySelectorAll:() => []
  };
  page.document.createElement = () => ({
    dataset:{},
    remove() { dialog.offer = null; this.isConnected = false; }
  });
  page.document.querySelector = selector => {
    if (selector === '[data-global-search-url-value]') return workspace;
    if (selector === '[data-search-saved]') return dialog.offer;
    return null;
  };
  page.document.querySelectorAll = selector => selector === '[data-search-response-url]' ? [panel] : [];

  // Offline with live results shows "Search downloads".
  await page.poll();
  await new Promise(setImmediate);
  assert.equal(dialog.offer?.href, '/_desktop/search?q=quran');

  // Typing offline switches workspace to saved results (?from_live=1) and removes stale offer.
  const inputEvent = new Event('input');
  Object.defineProperty(inputEvent, 'target', {value:{closest:sel => sel === '[data-global-search-url-value]' ? workspace : null}});
  page.document.dispatchEvent(inputEvent);
  assert.equal(workspace.dataset.globalSearchUrlValue, '/_desktop/search/results?from_live=1');
  panel.dataset.searchResponseUrl = '/_desktop/search/results?from_live=1&q=hadith';
  savedResults = {};
  await page.poll();
  await new Promise(setImmediate);
  assert.equal(dialog.offer, null);

  // Reconnecting offers "Search all of Faqieh" with the current query instead of staying stuck.
  state.online = true;
  await page.poll();
  await new Promise(setImmediate);
  assert.equal(dialog.offer?.href, '/en/search/page?q=hadith&from_downloads=1');
  assert.equal(dialog.offer?.textContent, 'Search all of Faqieh');
});

test('dedicated offline search page never offers Search downloads on itself', async () => {
  const state = {online:false, lang:'en', accountVersion:1, cards:{}};
  const page = start({type:'navigate', selected:'http://localhost/_desktop/search', lang:'en', state,
    loadControls:() => ({appUpdate() {}, navigation() {}})});
  page.document.body.hasAttribute = key => key === 'data-local';
  const dialog = {offer:null, append(el) { this.offer = el; }};
  const panel = {
    dataset:{searchResponseUrl:'/_desktop/search/results?q=quran'},
    getClientRects:() => [{}],
    closest:() => dialog,
    parentElement:{querySelector:() => null}
  };
  const workspace = {dataset:{globalSearchUrlValue:'/_desktop/search/results'}, querySelectorAll:() => []};
  page.document.querySelector = selector => selector === '[data-global-search-url-value]' ? workspace : null;
  page.document.querySelectorAll = selector => selector === '[data-search-response-url]' ? [panel] : [];
  await page.poll();
  await new Promise(setImmediate);
  assert.equal(dialog.offer, null);
});

test('deferred search pagination frame survives turbo:frame-load until the next online poll', async () => {
  const state = {online:true, lang:'en', accountVersion:1, cards:{}};
  const page = start({type:'navigate', selected:'http://localhost/en/search/page?q=quran', lang:'en', state,
    loadControls:() => ({appUpdate() {}, navigation() {}})});
  await new Promise(setImmediate);
  let removed = false, reloaded = 0;
  const frame = {reload() { reloaded++; }};
  const marker = {
    closest:selector => selector === 'turbo-frame' ? frame : null,
    remove() { removed = true; }
  };
  const workspace = {dataset:{globalSearchUrlValue:'/en/search'}, querySelectorAll:() => []};
  page.document.querySelector = selector => selector === '[data-global-search-url-value]' ? workspace : null;
  page.document.querySelectorAll = selector => selector === '[data-deferred-page]' && !removed ? [marker] : [];

  // turbo:frame-load with transiently stale online state must not synchronously consume [data-deferred-page]
  // while Turbo is still finishing the frame load, and an offline poll preserves the marker.
  state.online = false;
  const frameLoad = new Event('turbo:frame-load');
  Object.defineProperty(frameLoad, 'target', {value:{
    dataset:{panel:'media'},
    closest:selector => selector === '[data-global-search-url-value]' ? workspace : null,
    querySelector:() => null
  }});
  page.document.dispatchEvent(frameLoad);
  assert.equal(removed, false);
  assert.equal(reloaded, 0);
  await new Promise(setImmediate);
  assert.equal(removed, false);
  assert.equal(reloaded, 0);

  // Once settled and back online, the poll reloads the deferred pagination frame.
  state.online = true;
  await page.poll();
  await new Promise(setImmediate);
  assert.equal(removed, true);
  assert.equal(reloaded, 1);
});
