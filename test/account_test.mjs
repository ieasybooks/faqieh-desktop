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

function navbarReturn(t, path, local) {
  const location = new URL(path, 'http://localhost');
  const link = {hasAttribute: key => key === 'data-signin', removeAttribute() {}};
  const document = Object.assign(new EventTarget(), {
    body:{hasAttribute: () => local},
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

test('saved media sign-in keeps the public passage and strips the pending recording', t => {
  assert.equal(navbarReturn(t, '/en/media/3?panel=transcript&desktop_recording=B&language=ar&t=32&v=A#segment-17', true),
    '/en/media/3?panel=transcript&language=ar&t=32&v=A#segment-17');
  assert.equal(location.searchParams.get('desktop_recording'), 'B');
});

test('the live navbar keeps ordinary anchors on sign-in', t => {
  assert.equal(navbarReturn(t, '/en/help#downloads', false), '/en/help#downloads');
});

test('sign-out waits for live progress and proceeds even if the save fails', async t => {
  const document = new EventTarget();
  document.documentElement = {dataset:{}};
  const location = new URL('http://localhost/en/media/1');
  document.action = new URL('/en/users/sign_out', location).href;
  const calls = [];
  document.addEventListener('faqieh:signed-out', () => {
    // No privacy listener has been installed in this document yet.
    calls.push('privacyLock' in document.documentElement.dataset ? 'locked' : 'exposed');
  });
  location.replace = path => calls.push(path);
  Object.assign(globalThis, {document, location, window:new EventTarget()});
  t.after(() => {
    for (const key of ['document', 'location', 'window']) delete globalThis[key];
  });
  installAccount({signOut:async () => calls.push('signout'), depart:() => { calls.push('depart'); return () => true; }, warn:assert.fail});
  for (const failure of [false, true]) {
    delete document.documentElement.dataset.privacyLock;
    const save = Promise.withResolvers();
    document.addEventListener('faqieh:before-signout', event => {
      calls.push('save');
      event.detail.pending = save.promise;
    }, {once:true});
    document.dispatchEvent(new Event('submit', {cancelable:true}));
    await new Promise(setImmediate);
    assert.deepEqual(calls, ['save', 'depart']);
    if (failure) save.reject(new Error('offline'));
    else save.resolve();
    await new Promise(setImmediate);
    assert.deepEqual(calls.splice(0), ['save', 'depart', 'signout', 'locked', '/_desktop/home']);
  }
});

for (const event of ['beforeunload', 'pagehide']) {
  test(event + ' sends sign-out once even if a progress save is still pending', async t => {
    const document = new EventTarget();
    document.documentElement = {dataset:{}};
    const location = new URL('http://localhost/en/media/1');
    document.action = new URL('/en/users/sign_out', location).href;
    location.replace = assert.fail;
    Object.assign(globalThis, {document, location, window:new EventTarget()});
    t.after(() => {
      for (const key of ['document','location','window']) delete globalThis[key];
    });
    const calls = [], save = Promise.withResolvers();
    document.body = {dataset:{accountVersion:'3'}};
    document.addEventListener('faqieh:before-signout', event => { event.detail.pending = save.promise; });
    let current = true;
    installAccount({signOut:async version => calls.push('signout:' + version), depart:() => () => current,
      pollDuringDeparture:() => calls.push('poll'), warn:assert.fail});
    document.dispatchEvent(new Event('submit', {cancelable:true}));
    document.dispatchEvent(new Event('submit', {cancelable:true}));
    assert.deepEqual(calls, []);
    document.body.dataset.accountVersion = '4';
    current = false;
    window.dispatchEvent(new Event(event));
    assert.deepEqual(calls, ['signout:3']);
    window.dispatchEvent(new Event('pagehide'));
    save.resolve();
    await new Promise(setImmediate);
    assert.deepEqual(calls, ['signout:3','poll']);
    assert.equal('privacyLock' in document.documentElement.dataset, false);
  });
}

test('a successful sign-out cannot restart the same departure or lock a newer account', async t => {
  const document = new EventTarget();
  const location = new URL('http://localhost/_desktop/settings');
  document.documentElement = {dataset:{}};
  document.action = new URL('/en/users/sign_out', location).href;
  document.body = {dataset:{accountVersion:'1'}};
  Object.assign(globalThis, {document, location, window:{}});
  t.after(() => {
    for (const key of ['document', 'location', 'window']) delete globalThis[key];
  });
  const calls = [];
  let current = true;
  location.replace = path => calls.push(path);
  installAccount({signOut:async version => calls.push(version), depart:() => () => current, warn:assert.fail});
  const submit = () => document.dispatchEvent(new Event('submit', {cancelable:true}));
  submit();
  await new Promise(setImmediate);
  submit();
  await new Promise(setImmediate);
  assert.deepEqual(calls, ['1', '/_desktop/home']);
  delete document.documentElement.dataset.privacyLock;
  current = false;
  document.body = {dataset:{accountVersion:'2'}};
  submit();
  document.body = {dataset:{accountVersion:'3'}};
  await new Promise(setImmediate);
  assert.deepEqual(calls, ['1', '/_desktop/home', '2']);
  assert.equal('privacyLock' in document.documentElement.dataset, false);
});

function signIn(t, path, {restricted = false, input, controls, collection, live = false, local = false, edit, menu = false} = {}) {
  const listeners = {};
  const store = new Map();
  const attributes = new Set([live ? 'data-sign-in-return' : 'data-signin']);
  const link = {
    href:'/en/users/sign_in?return_to=old',
    hasAttribute: key => attributes.has(key),
    removeAttribute: key => attributes.delete(key),
    setAttribute: key => attributes.add(key)
  };
  let restored;
  const location = new URL(path, 'http://localhost');
  location.replace = path => restored = path;
  const document = {
    body:{hasAttribute: key => local && key === 'data-local'},
    addEventListener: (name, fn) => listeners[name] = fn,
    createElement: () => new URL(location),
    querySelector: selector => selector === 'form[data-local-collection]' ? collection :
      selector.startsWith('#search-page') ? controls : input,
    querySelectorAll: selector => !live && selector === '[data-signin]' ? [link] : []
  };
  const window = {Stimulus:{getControllerForElementAndIdentifier: () => controls}};
  Object.assign(globalThis, {document, location, window, sessionStorage: {
    getItem(key) {
      if (restricted) throw new DOMException('Blocked', 'SecurityError');
      return store.get(key);
    },
    setItem: (key, value) => store.set(key, value),
    removeItem: key => store.delete(key)
  }});
  t.after(() => {
    for (const key of ['document', 'location', 'window', 'sessionStorage']) delete globalThis[key];
  });
  installAccount({})({online:true, signedIn:false, lang:'en'});
  if (menu) listeners.contextmenu({target:{closest:() => link}, button:2, type:'contextmenu'});
  else listeners.click({target:{closest:() => link}, button:0});
  if (edit) {
    edit();
    listeners.click({target:{closest:() => link}, button:0});
  }
  const next = new URL(link.href, location).searchParams.get('return_to');
  assert.equal(next, '/_desktop/search?resume=1');
  location.href = new URL(next, location).href;
  listeners['turbo:load']();
  assert.equal(store.size, 0);
  return restored;
}

for (const page of ['search', 'speakers', 'channels', 'playlists']) {
  test('sign-in from local ' + page + ' keeps queries and filters out of the return address', t => {
    const filters = page === 'search' ? 'speaker_ids%5B%5D=9' : 'id=9&tab=media';
    const pageURL = '/_desktop/' + page + '?' + filters + '&q=private+phrase';
    assert.equal(signIn(t, pageURL), pageURL);
  });
}

test('restore the search controls as they were at the click, before a debounced request', t => {
  const controls = {prepareLink({currentTarget}) {
    currentTarget.search = '?tab=media&q=current&speaker_ids%5B%5D=7';
  }};
  assert.equal(signIn(t, '/_desktop/search?q=old', {controls}), '/_desktop/search?tab=media&q=current&speaker_ids%5B%5D=7');
});

test('a freshly typed local catalog query survives sign-in', t => {
  const input = {value:'local draft'};
  assert.equal(signIn(t, '/_desktop/speakers?id=9', {input}), '/_desktop/speakers?id=9&q=local+draft');
});

test('a local draft on a live collection survives sign-in before its search runs', t => {
  const collection = {action:'http://localhost/_desktop/speakers'};
  t.mock.method(globalThis, 'FormData', function(form) {
    assert.equal(form, collection);
    return new URLSearchParams({id:'7', tab:'media', q:'typed offline'});
  });
  assert.equal(signIn(t, '/en/speakers/7?tab=media', {live:true, collection}),
    '/_desktop/speakers?id=7&tab=media&q=typed+offline');
});

test('sign-in after an in-place switch to Downloads keeps the active filters and draft', t => {
  const controls = {prepareLink({currentTarget}) {
    currentTarget.search = '?q=draft&tab=media&channel_ids%5B%5D=7';
  }};
  assert.equal(signIn(t, '/en/search/page?q=old', {controls, live:true}),
    '/_desktop/search?q=draft&tab=media&channel_ids%5B%5D=7');
});

test('blocked storage still keeps the query out of the return address', t => {
  assert.equal(signIn(t, '/_desktop/search?q=private', {restricted:true}), undefined);
});

test('a local fallback at a live address never sends a draft back to the site', t => {
  assert.equal(signIn(t, '/en/speakers/7?q=private', {local:true}), '/_desktop/downloads?q=private');
});

test('a second sign-in click after editing a local draft replaces the first one', t => {
  let draft = 'first';
  const controls = {prepareLink({currentTarget}) { currentTarget.search = '?q=' + draft; }};
  assert.equal(signIn(t, '/en/search/page', {controls, live:true, edit:() => draft = 'second'}),
    '/_desktop/search?q=second');
});

test('the sign-in context menu keeps a local draft out of the return address', t => {
  const controls = {prepareLink({currentTarget}) { currentTarget.search = '?q=private'; }};
  assert.equal(signIn(t, '/en/search/page?q=old', {controls, live:true, menu:true}), '/_desktop/search?q=private');
});

test('Back during a sign-out POST keeps the newer navigation on success and failure', async t => {
  const document = new EventTarget();
  document.documentElement = {dataset:{}};
  const location = new URL('http://localhost/en/search');
  document.action = new URL('/en/users/sign_out', location).href;
  location.replace = assert.fail;
  Object.assign(globalThis, {document, location, window:{}});
  t.after(() => {
    for (const key of ['document', 'location', 'window']) delete globalThis[key];
  });
  let post, current, warnings = 0, polls = 0;
  installAccount({signOut:() => post.promise, depart:() => () => current, resumePolling:assert.fail,
    pollDuringDeparture:() => polls++, warn:() => warnings++});
  for (const failed of [false, true]) {
    delete document.documentElement.dataset.privacyLock;
    current = true;
    post = Promise.withResolvers();
    document.dispatchEvent(new Event('submit', {cancelable:true}));
    await new Promise(setImmediate);
    current = false;
    if (failed) post.reject(new Error('offline'));
    else post.resolve();
    await new Promise(setImmediate);
    assert.equal('privacyLock' in document.documentElement.dataset, !failed);
  }
  assert.equal(warnings, 1);
  assert.equal(polls, 2);
});
