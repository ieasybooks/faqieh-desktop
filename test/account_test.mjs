import assert from 'node:assert/strict';
import test from 'node:test';
import {installAccount} from '../public/account.js';

test('hovering an account form does not prefetch it during a submission', t => {
  const document = new EventTarget();
  Object.assign(globalThis, {document, location:new URL('http://localhost/en/users/sign_in'), window:{}});
  t.after(() => {
    for (const key of ['document','location','window']) delete globalThis[key];
  });
  installAccount({});
  for (const pathname of ['/en/users/sign_up','/ar/users/sign_in','/en/media/5']) {
    document.pathname = pathname;
    const event = new Event('turbo:before-prefetch', {cancelable:true});
    document.dispatchEvent(event);
    assert.equal(event.defaultPrevented, pathname.includes('users'));
  }
});

function navbarReturn(t, path) {
  const location = new URL(path, 'http://localhost');
  const link = {hasAttribute: key => key === 'data-signin', removeAttribute() {}};
  const document = Object.assign(new EventTarget(), {
    querySelector: () => null,
    querySelectorAll: selector => selector === '[data-signin]' ? [link] : []
  });
  Object.assign(globalThis, {document, location, window:{}});
  t.after(() => {
    for (const key of ['document','location','window']) delete globalThis[key];
  });
  const update = installAccount({});
  update({online:true, signedIn:false, lang:'en'});
  return new URL(link.href, location).searchParams.get('return_to');
}

test('the navbar keeps ordinary paths, query parameters and anchors on sign-in', t => {
  assert.equal(navbarReturn(t, '/en/help#downloads'), '/en/help#downloads');
  assert.equal(navbarReturn(t, '/_desktop/search?q=tafsir&speaker_ids%5B%5D=9'), '/_desktop/search?q=tafsir&speaker_ids%5B%5D=9');
});

test('sign-out waits for live progress and proceeds even if the save fails', async t => {
  const document = new EventTarget();
  const location = new URL('http://localhost/en/media/1');
  document.action = new URL('/en/users/sign_out', location).href;
  const calls = [];
  location.replace = path => calls.push(path);
  Object.assign(globalThis, {document, location, window:new EventTarget()});
  t.after(() => {
    for (const key of ['document', 'location', 'window']) delete globalThis[key];
  });
  installAccount({
    send:async action => calls.push(action),
    markLeaving:() => calls.push('leaving'),
    clearLeaving:() => calls.push('clear'),
    warn:assert.fail
  });
  for (const failure of [false, true]) {
    const save = Promise.withResolvers();
    document.addEventListener('faqieh:before-signout', event => {
      calls.push('save');
      event.detail.pending = save.promise;
    }, {once:true});
    document.dispatchEvent(new Event('submit', {cancelable:true}));
    await new Promise(setImmediate);
    assert.deepEqual(calls, ['leaving', 'save']);
    if (failure) save.reject(new Error('offline'));
    else save.resolve();
    await new Promise(setImmediate);
    assert.deepEqual(calls.splice(0), ['leaving', 'save', 'signout', '/_desktop/home']);
  }
});

test('a failed sign-out POST clears the leaving guard and warns', async t => {
  const document = new EventTarget();
  const location = new URL('http://localhost/_desktop/settings');
  document.action = new URL('/en/users/sign_out', location).href;
  location.replace = assert.fail;
  const calls = [];
  Object.assign(globalThis, {document, location, window:{}});
  t.after(() => {
    for (const key of ['document', 'location', 'window']) delete globalThis[key];
  });
  installAccount({
    send:async () => { throw new Error('offline'); },
    markLeaving:() => calls.push('leaving'),
    clearLeaving:() => calls.push('clear'),
    warn:() => calls.push('warn')
  });
  document.dispatchEvent(new Event('submit', {cancelable:true}));
  await new Promise(setImmediate);
  assert.deepEqual(calls, ['leaving', 'clear', 'warn']);
});

function signInReturn(t, path, {input, controls, collection, live = false, menu = false} = {}) {
  const listeners = {};
  const link = {
    href:'/en/users/sign_in?return_to=old',
    hasAttribute: key => key === (live ? 'data-sign-in-return' : 'data-signin'),
    removeAttribute() {}
  };
  const location = new URL(path, 'http://localhost');
  const document = {
    addEventListener: (name, fn) => listeners[name] = fn,
    createElement: () => new URL(location),
    querySelector: selector => selector === 'form[data-local-collection]' ? collection :
      selector.startsWith('#search-page') ? controls : input,
    querySelectorAll: selector => !live && selector === '[data-signin]' ? [link] : []
  };
  const window = {Stimulus:{getControllerForElementAndIdentifier: () => controls}};
  Object.assign(globalThis, {document, location, window});
  t.after(() => {
    for (const key of ['document', 'location', 'window']) delete globalThis[key];
  });
  installAccount({})({online:true, signedIn:false, lang:'en'});
  const event = {target:{closest:() => link}, button:menu ? 2 : 0, type:menu ? 'contextmenu' : 'click'};
  listeners[event.type](event);
  return new URL(link.href, location).searchParams.get('return_to');
}

test('sign-in preserves unsaved standalone search controls directly in return_to', t => {
  const controls = {prepareLink({currentTarget}) {
    currentTarget.search = '?tab=media&q=current&speaker_ids%5B%5D=7';
  }};
  assert.equal(signInReturn(t, '/_desktop/search?q=old', {controls}), '/_desktop/search?tab=media&q=current&speaker_ids%5B%5D=7');
  assert.equal(signInReturn(t, '/_desktop/search?q=old', {controls, menu:true}), '/_desktop/search?tab=media&q=current&speaker_ids%5B%5D=7');
});

test('a freshly typed local catalog query survives sign-in', t => {
  const input = {value:'local draft'};
  assert.equal(signInReturn(t, '/_desktop/speakers?id=9', {input}), '/_desktop/speakers?id=9&q=local+draft');
});

test('a local draft on a live collection survives sign-in before its search runs', t => {
  const collection = {action:'http://localhost/_desktop/speakers'};
  t.mock.method(globalThis, 'FormData', function(form) {
    assert.equal(form, collection);
    return new URLSearchParams({id:'7', tab:'media', q:'typed offline'});
  });
  assert.equal(signInReturn(t, '/en/speakers/7?tab=media', {live:true, collection}),
    '/_desktop/speakers?id=7&tab=media&q=typed+offline');
});
