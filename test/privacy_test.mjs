import assert from 'node:assert/strict';
import test from 'node:test';
import {installPrivacy} from '../public/privacy.js';

function setup(t) {
  const events = {}, actions = [{}], toasts = [];
  const source = {src:'http://localhost/_desktop/audio/1?v=A'};
  const audio = {currentTime:42, querySelector:() => source};
  const body = {hasAttribute:() => false};
  const document = {
    body, documentElement:{hasAttribute:() => false},
    querySelector: selector => {
      if (selector === 'meta[data-offline-policy]') return {};
      if (selector.includes('audio')) return audio;
      return null;
    },
    querySelectorAll: () => actions,
    addEventListener: (key, fn) => events[key] = fn
  };
  const location = {href:'http://localhost/en/media/1', replace(url) { this.next = url; }};
  Object.assign(globalThis, {window:document, document, location});
  t.after(() => {
    for (const key of ['document', 'location', 'window']) delete globalThis[key];
  });
  installPrivacy({text:(_,en) => en, toast:message => toasts.push(message)})({online:true});
  return {events, actions, toasts, location, audio};
}

test('saved frames hide live account actions even before a reconnection', t => {
  const {events, actions} = setup(t);
  const target = {id:'transcript-segments', querySelector:() => ({})};
  events['turbo:frame-load']({target});
  assert.equal(actions[0].hidden, true);
  target.querySelector = () => null;
  events['turbo:frame-load']({target});
  assert.equal(actions[0].hidden, false);
});

test('video navigation carries the recording that supplied the timestamp', t => {
  const {events, location} = setup(t);
  events.click({target:{closest:() => true}, stopImmediatePropagation(){}, preventDefault(){}});
  assert.equal(location.next.searchParams.get('t'), '42');
  assert.equal(location.next.searchParams.get('v'), 'A');
});

test('a failed player cannot pass its original unpinned timestamp to another recording', t => {
  const {events, location, audio} = setup(t);
  location.href += '?list=7&t=42';
  audio.error = {code:2};
  audio.currentTime = 180;
  events.click({target:{closest:() => true}, stopImmediatePropagation(){}, preventDefault(){}});
  assert.equal(location.next.searchParams.get('list'), '7');
  assert.equal(location.next.searchParams.has('t'), false);
});

test('untouched audio leaves the saved video position or original timestamp intact', t => {
  const {events, location, audio} = setup(t);
  audio.currentTime = 0;
  const click = () => events.click({target:{closest:() => true}, stopImmediatePropagation(){}, preventDefault(){}});
  click();
  assert.equal(location.next.searchParams.has('t'), false);
  location.href += '?t=2400';
  click();
  assert.equal(location.next.searchParams.get('t'), '2400');
  assert.equal(location.next.searchParams.get('v'), 'A');
});

test('a reconnected bookmark frame cannot seek a different recording', t => {
  const {events, toasts} = setup(t);
  const blocked = [];
  for (const audioVersion of ['A', 'B', '']) {
    const detail = {audioVersion, time:92};
    events['transcript:seek']({detail, stopImmediatePropagation:() => blocked.push(audioVersion)});
  }
  events['transcript:seek']({detail:{time:10}, stopImmediatePropagation:() => blocked.push('transcript')});
  assert.deepEqual(blocked, ['B','']);
  assert.equal(toasts.length, 2);
});

test('a saved reader checks the version on the actual bookmark in its study frame', async t => {
  const events = {}, toasts = [];
  const area = {dataset:{private:'bookmarks'}, getAttribute:() => 'bookmarks', replaceChildren(frame) { this.frame = frame; }};
  const audio = {readyState:1, currentTime:12, play() {}, querySelector:() => ({src:'http://localhost/_desktop/audio/1?v=A'})};
  const frame = {
    isConnected:true,
    contentWindow:{addEventListener:(event, handler) => events[event] = handler},
    contentDocument:{documentElement:{classList:{toggle() {}}}, body:{dataset:{audioVersion:'A'}}}
  };
  const document = {
    body:{hasAttribute:key => key === 'data-local'},
    documentElement:{hasAttribute:() => false, setAttribute() {}, removeAttribute() {}, classList:{contains:() => false}},
    createElement:() => frame, getElementById:() => ({getAttribute:() => 'Bookmarks'}),
    querySelector: selector => ({
      '[data-private]':area, '[data-private]:not([hidden])':area, '[data-study]':{dataset:{study:'1'}}, '[data-study] audio':audio
    })[selector], addEventListener() {}
  };
  const original = globalThis.fetch;
  Object.assign(globalThis, {window:document, document, location:{href:'http://localhost/_desktop/media/1'},
    fetch:async () => new Response('{"signed_in":true}', {headers:{'X-Faqieh-Account-Version':'1'}})});
  t.after(() => {
    for (const key of ['document', 'location', 'window']) delete globalThis[key];
    globalThis.fetch = original;
  });
  installPrivacy({text:(_,en) => en, toast:message => toasts.push(message)})({online:true,accountVersion:1,lang:'en'});
  await new Promise(resolve => setImmediate(resolve));
  area.frame.onload();
  events['transcript:seek']({detail:{audioVersion:'B', time:92}});
  assert.equal(toasts.length, 1);
  assert.equal(audio.currentTime, 12);
  events['transcript:seek']({detail:{audioVersion:'A', time:15}});
  assert.equal(audio.currentTime, 15);
});
