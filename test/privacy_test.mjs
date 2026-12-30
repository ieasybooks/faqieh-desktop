import assert from 'node:assert/strict';
import test from 'node:test';
import * as playback from '../public/playback.mjs';
import {installPrivacy} from '../public/privacy.js';
import {install as installStudy} from '../public/study.js';

function setup(t) {
  const events = {}, actions = [{}], toasts = [];
  const source = {src:'http://localhost/_desktop/audio/1?v=A'};
  const audio = {currentTime:42, querySelector:() => source};
  const body = {dataset:{}, hasAttribute:() => false};
  const document = {
    body, documentElement:{hasAttribute:() => false},
    querySelector: selector => {
      if (selector === 'meta[data-offline-policy]') return {};
      if (selector.includes('audio')) return audio;
      return null;
    },
    querySelectorAll: selector => selector.includes('transcript-segment-menu-action') ? actions : [],
    addEventListener: (key, fn) => events[key] = fn
  };
  const location = {href:'http://localhost/en/media/1', replace(url) { this.next = url; }};
  Object.assign(globalThis, {window:document, document, location});
  t.after(() => {
    for (const key of ['document', 'location', 'window']) delete globalThis[key];
  });
  const update = installPrivacy({playback, text:(_,en) => en, toast:message => toasts.push(message), refresh:() => {}});
  update({online:true});
  return {events, actions, toasts, location, audio, update};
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

test('reconnect reloads visible incomplete frames, clears preload cache and resets saved transcripts', t => {
  const {update, actions} = setup(t);
  const loads = new Map([['notes', Promise.resolve()]]);
  let reloaded = 0, reset;
  const visibleFrame = {closest:() => null, getClientRects:() => [{}], reload() { reloaded++; }};
  const hiddenFrame = {closest:() => ({}), loading:'eager', reload() { assert.fail('hidden frame reloaded'); }};
  const transcriptPanel = {dispatchEvent(event) { reset = event.detail; }};
  const transcript = {querySelector:selector => selector === '[data-saved-transcript]' ? {} : null};
  document.Stimulus = {getControllerForElementAndIdentifier:() => ({loads})};
  document.querySelector = selector => ({
    '[data-media-show]':{},
    '#transcript-segments':transcript,
    '[data-controller=transcript]':transcriptPanel,
    '[data-transcript-search-form] [name=q]':{value:'query'}
  })[selector] || null;
  document.querySelectorAll = selector => {
    if (selector.includes('turbo-frame')) return [visibleFrame, hiddenFrame];
    if (selector.includes('transcript-segment-menu-action')) return actions;
    return [];
  };
  update({online:false});
  assert.equal(actions[0].hidden, true);
  update({online:true});
  assert.equal(loads.size, 0);
  assert.equal(reloaded, 1);
  assert.equal(hiddenFrame.loading, 'lazy');
  assert.deepEqual(reset, {reload:true, defer:true});
  assert.equal(actions[0].hidden, true);
});

test('transient offline keeps a loaded study iframe while Work offline tears it down', t => {
  const {update} = setup(t);
  const iframe = {};
  const mounted = {dataset:{private:'notes', current:'notes'}, querySelector:selector => selector === 'iframe' ? iframe : null};
  const empty = {dataset:{private:'bookmarks', current:'bookmarks'}, querySelector:() => null};
  document.querySelectorAll = selector => selector === '[data-private]' ? [mounted, empty] : [];
  update({online:false, manual:false});
  assert.equal(mounted.dataset.current, 'notes');
  assert.equal(mounted.textContent, undefined);
  assert.equal(empty.dataset.current, undefined);
  assert.equal(empty.textContent, 'An internet connection is required');
  update({online:false, manual:true});
  assert.equal(mounted.dataset.current, undefined);
  assert.equal(mounted.textContent, 'An internet connection is required');
});

test('video navigation carries the recording that supplied the timestamp', t => {
  const {events, location} = setup(t);
  events.click({target:{closest:() => true}, stopImmediatePropagation(){}, preventDefault(){}});
  assert.equal(location.next.searchParams.get('t'), '42');
  assert.equal(location.next.searchParams.get('v'), 'A');
  assert.equal(location.next.searchParams.get('source'), 'video');
});

test('manual Video reload uses the active video clock and current reader context', t => {
  const {events, location, audio} = setup(t);
  audio.currentTime = 17;
  location.href += '?language=ar';
  const playback = {activeSource:'video',getCurrentTime:()=>96};
  document.Stimulus = {getControllerForElementAndIdentifier:()=>({playback})};
  const select = document.querySelector;
  document.querySelector = selector => ({
    '[data-media-show]':{},
    '#playlist-items':{dataset:{playlistRequestedId:'7'}},
    '[data-transcript-target="languageInput"]':{value:'en'},
    '#transcript-segments [data-language]':{dataset:{language:'ar'}}
  })[selector] || select(selector);
  events.click({target:{closest:()=>true},stopImmediatePropagation(){},preventDefault(){}});
  assert.deepEqual(Object.fromEntries(location.next.searchParams), {language:'en',list:'7',t:'96',v:'A',source:'video'});
});

for (const action of ['resume', 'passage', 'audio', 'audio then video', 'widget failure']) {
  test('Work offline releases the playing iframe and preserves the latest time for ' + action, t => {
    const {events, location, audio, update} = setup(t);
    let policy, destroyed = false, playing = true, removed = false, pending;
    const player = {
      activeSource:'video',
      lastPlaybackTime:1500,
      getCurrentTime() {
        if (destroyed) return pending;
        if (action === 'widget failure') throw new Error('Video clock unavailable');
        return 1500;
      },
      destroyYouTubePlayer() {
        destroyed = true;
        if (action === 'widget failure') throw new Error('Widget disconnected');
        playing = false;
      },
      seekVideo(time, options) {
        if (pending == null) assert.deepEqual(options, {play:false,load:false});
        pending = time;
      }
    };
    const original = document.querySelector;
    Object.assign(document, {
      Stimulus:{getControllerForElementAndIdentifier:() => ({playback:player})},
      head:{append:meta => { policy = meta; }},
      createElement:() => ({dataset:{}}),
      documentElement:{setAttribute(){}, hasAttribute:()=>false},
      querySelectorAll:selector => selector.includes('iframe') ? [{remove() { removed = true; }}] : [],
      querySelector:selector => {
        if (selector === 'meta[data-offline-policy]') return policy;
        if (selector === '[data-media-show]') return {};
        if (selector === '[data-media-player-target="playerBlock"]') return {
          removeAttribute(name) { if (name === 'data-media-playing') playing = false; }
        };
        return original(selector);
      }
    });
    update({online:false,manual:true});
    assert.equal(removed, true);
    assert.equal(policy.dataset.turboTrack, 'reload');
    assert.equal(playing, false);
    assert.equal(player.getCurrentTime(), 1500);
    if (action.startsWith('audio')) {
      player.activeSource = 'audio';
      audio.currentTime = 1741;
      if (action === 'audio then video') {
        player.activeSource = 'video';
        player.seekVideo(audio.currentTime);
      }
    }
    update({online:true});
    if (action === 'passage') player.seekVideo(2400);
    events.click({target:{closest:()=>true},stopImmediatePropagation(){},preventDefault(){}});
    const time = action === 'passage' ? 2400 : action.startsWith('audio') ? 1741 : 1500;
    assert.equal(location.next.searchParams.get('t'), String(time));
  });
}

for (const pinned of ['', 'A']) {
  test('retained Video keeps ' + (pinned || 'no recording') + ' after a morph adds B to the inactive audio', t => {
    const {events, location, toasts, audio} = setup(t);
    const playback = {activeSource:'video', options:{audioVersion:pinned}, getCurrentTime:() => 25};
    const root = {dataset:{audioVersion:'B'}};
    const select = document.querySelector;
    document.querySelector = selector => selector === '[data-media-show]' ? root : select(selector);
    document.Stimulus = {getControllerForElementAndIdentifier:() => ({playback})};
    audio.currentSrc = audio.querySelector('source').src = 'http://localhost/_desktop/audio/1?v=B';
    const click = () => events.click({target:{closest:()=>true},stopImmediatePropagation(){},preventDefault(){}});
    const blocked = [];
    const bookmark = audioVersion => events['transcript:seek']({
      detail:{time:72, audioVersion}, stopImmediatePropagation:() => blocked.push(audioVersion)
    });

    click();
    assert.deepEqual(Object.fromEntries(location.next.searchParams), {t:'25',v:pinned || 'none',source:'video'});
    bookmark(pinned);
    bookmark('B');
    assert.deepEqual(blocked, ['B']);
    assert.equal(toasts.length, 1);
    assert.match(toasts[0], /another recording/);

    // Without a usable Video clock, do not borrow the inactive audio's 42s.
    playback.getCurrentTime = () => NaN;
    click();
    assert.deepEqual(Object.fromEntries(location.next.searchParams), {v:pinned || 'none',source:'video'});

    playback.activeSource = 'audio';
    click();
    assert.deepEqual(Object.fromEntries(location.next.searchParams), {t:'42',v:'B',source:'video'});
    bookmark('B');
    bookmark(pinned);
    assert.deepEqual(blocked, ['B',pinned]);
    assert.equal(toasts.length, 2);
  });
}

test('a video-only reload distinguishes the live video from a legacy audio link', t => {
  const {events, location, audio} = setup(t);
  audio.querySelector = () => null;
  audio.currentTime = 0;
  location.href += '?t=42';
  events.click({target:{closest:()=>true},stopImmediatePropagation(){},preventDefault(){}});
  assert.deepEqual(Object.fromEntries(location.next.searchParams), {t:'42',v:'none',source:'video'});
});

test('a failed player pins its original timestamp to the recording that supplied it', t => {
  const {events, location, audio} = setup(t);
  location.href += '?list=7&t=42';
  audio.error = {code:2};
  audio.currentTime = 180;
  events.click({target:{closest:() => true}, stopImmediatePropagation(){}, preventDefault(){}});
  assert.equal(location.next.searchParams.get('list'), '7');
  assert.equal(location.next.searchParams.get('t'), '42');
  assert.equal(location.next.searchParams.get('v'), 'A');
  location.href += '&v=A';
  events.click({target:{closest:() => true}, stopImmediatePropagation(){}, preventDefault(){}});
  assert.equal(location.next.searchParams.get('t'), '42');
  assert.equal(location.next.searchParams.get('v'), 'A');
});

test('untouched audio leaves the saved video position or original timestamp intact', t => {
  const {events, location, audio} = setup(t);
  audio.currentTime = 0;
  const click = () => events.click({target:{closest:() => true}, stopImmediatePropagation(){}, preventDefault(){}});
  click();
  assert.equal(location.next.searchParams.has('t'), false);
  assert.equal(location.next.searchParams.get('v'), 'A');
  location.href += '?t=2400';
  click();
  assert.equal(location.next.searchParams.get('t'), '2400');
  assert.equal(location.next.searchParams.get('v'), 'A');
});

test('a reconnected bookmark frame uses the playing recording after a child source morph', t => {
  const {events, toasts, audio} = setup(t);
  audio.currentSrc = audio.querySelector('source').src;
  audio.querySelector('source').src = 'http://localhost/_desktop/audio/1?v=B';
  const blocked = [];
  for (const audioVersion of ['A', 'B', '']) {
    const detail = {audioVersion, time:92};
    events['transcript:seek']({detail, stopImmediatePropagation:() => blocked.push(audioVersion)});
  }
  events['transcript:seek']({detail:{time:10}, stopImmediatePropagation:() => blocked.push('transcript')});
  assert.deepEqual(blocked, ['B','']);
  assert.equal(toasts.length, 2);
});

test('clip export uses the active Video recording and never borrows newly published audio', async t => {
  const {audio, events, location} = setup(t);
  location.pathname = '/en/media/1';
  const player = {activeSource:'video', options:{audioVersion:''}};
  const select = document.querySelector;
  document.querySelector = selector => selector === '[data-media-show]' ? {} : select(selector);
  document.Stimulus = {getControllerForElementAndIdentifier:() => ({playback:player})};
  audio.currentSrc = audio.querySelector('source').src = 'http://localhost/_desktop/audio/1?v=B';
  const versions = [];
  installStudy({playback, send:async (_, data) => versions.push(data.audio_version)});
  const save = audioVersion => {
    const detail = {start:32, end:36, duration:90, audioVersion};
    events['audio-clip:desktop-save']({detail});
    return detail.result;
  };
  await save();
  assert.deepEqual(versions, []);
  player.options.audioVersion = 'A';
  await save();
  player.activeSource = 'audio';
  await save('A');
  await save();
  assert.deepEqual(versions, ['A','A','B']);
});

test('clip export follows the selected audio through a morph, a direct load and disk recovery', async t => {
  const {audio, events, location} = setup(t);
  location.pathname = '/en/media/1';
  const source = audio.querySelector('source');
  audio.currentSrc = source.src;
  source.src = 'http://localhost/_desktop/audio/1?v=B';
  const requests = [];
  installStudy({playback, send:async (action, data) => requests.push([action,data])});
  const save = () => {
    const detail = {start:40,end:45,duration:90};
    events['audio-clip:desktop-save']({detail});
    return detail.result;
  };
  const first = save();
  audio.src = 'http://localhost/_desktop/audio/1?v=C';
  audio.hasAttribute = name => name === 'src' && !!audio.src;
  await first;
  await save();
  audio.src = '';
  audio.currentSrc = source.src = 'http://localhost/_desktop/audio/1?source=disk&v=A';
  location.pathname = '/_desktop/media/1';
  await save();
  audio.currentSrc = 'http://localhost/_desktop/audio/1?source=disk';
  await save();
  assert.deepEqual(requests, ['A','C','A',''].map(audio_version => [
    'export', {id:'1',format:'mp3',start:40,end:45,duration:90,audio_version}
  ]));
});

test('an outgoing player cannot export a clip under the incoming media ID', t => {
  const {events, location} = setup(t);
  location.pathname = '/en/media/2';
  installStudy({playback, send:() => assert.fail('mixed the old player with the destination')});
  const target = {closest:() => ({dataset:{mediaShow:'1'}})};
  const detail = {start:6,end:12,duration:90,audioVersion:'A'};
  events['audio-clip:desktop-save']({target, detail});
  assert.equal(detail.result, undefined);
});

test('a saved reader checks the version on bookmarks and refreshes on an empty 401 frame', t => {
  const events = {}, toasts = [];
  let refreshed = 0;
  const area = {dataset:{private:'bookmarks'}, getAttribute:() => 'bookmarks', replaceChildren(frame) { this.frame = frame; }};
  const source = Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/1?v=A'});
  const audio = Object.assign(new EventTarget(), {
    readyState:1, currentTime:12, play() {}, querySelector:() => source
  });
  const frame = {
    isConnected:true,
    contentDocument:{defaultView:{addEventListener:(event, handler) => events[event] = handler},
      documentElement:{classList:{toggle() {}}}, body:{children:[{}], dataset:{audioVersion:'A'}}}
  };
  const document = {
    body:{hasAttribute:key => key === 'data-local'},
    documentElement:{hasAttribute:() => false, setAttribute() {}, removeAttribute() {}, classList:{contains:() => false}},
    createElement:() => frame, getElementById:() => ({getAttribute:() => 'Bookmarks'}),
    querySelector: selector => ({
      '[data-private]':area, '[data-private]:not([hidden])':area, '[data-study]':{dataset:{study:'1'}}, '[data-study] audio':audio
    })[selector], addEventListener() {}
  };
  Object.assign(globalThis, {window:document, document, location:{href:'http://localhost/_desktop/media/1'}});
  t.after(() => {
    for (const key of ['document', 'location', 'window']) delete globalThis[key];
  });
  installPrivacy({playback, text:(_,en) => en, toast:message => toasts.push(message), refresh:() => refreshed++})({
    online:true, signedIn:true, accountVersion:1, lang:'en'
  });
  area.frame.onload();
  events['transcript:seek']({detail:{audioVersion:'B', time:92}});
  assert.equal(toasts.length, 1);
  assert.equal(audio.currentTime, 12);
  events['transcript:seek']({detail:{audioVersion:'A', time:15}});
  assert.equal(audio.currentTime, 15);
  audio.dispatchEvent(new Event('seeked'));
  assert.equal(audio.faqiehPendingSeek, 15);
  const listening = new playback.Listening(audio, 1, {});
  t.after(() => listening.disconnect());
  assert.equal(listening.position, 15);
  assert.equal(audio.faqiehPendingSeek, undefined);
  // Empty 401 document refreshes state without clearing dataset.current into an iframe loop.
  area.frame.contentDocument = {body:{children:[]}};
  area.frame.onload();
  assert.equal(refreshed, 1);
  assert.equal(area.dataset.current, 'bookmarks');
  // Null contentDocument (cancelled WebKit load) allows remounting.
  area.frame.contentDocument = null;
  area.frame.onload();
  assert.equal(area.dataset.current, undefined);
});

test('guest study sign-in keeps only media context and the current language and position', t => {
  const area = {dataset:{private:'notes'},replaceChildren(link) { this.link = link; }};
  const audio = {readyState:1, currentTime:42, querySelector:()=>({src:'http://localhost/_desktop/audio/1?v=A'})};
  const handlers = {};
  const document = {
    body:{hasAttribute:key=>key==='data-local'},
    documentElement:{hasAttribute:()=>false,setAttribute(){},removeAttribute(){}},
    createElement:()=>({addEventListener:(type,fn)=>handlers[type]=fn}),
    querySelector:selector=>({
      '[data-private]':area,'[data-private]:not([hidden])':area,'[data-study]':{dataset:{study:'1'}},
      '[data-study] audio':audio,'#transcript-segments [data-language]':{dataset:{language:'en'}},
      '#playlist-items':{dataset:{playlistRequestedId:'7'}}
    })[selector], addEventListener(){}
  };
  const location = new URL('http://localhost/_desktop/media/1?language=ar&q=private#segment-956569699');
  Object.assign(globalThis,{document,window:document,location});
  t.after(()=>{
    for(const key of ['document','window','location']) delete globalThis[key];
  });
  installPrivacy({playback, text:(_,en)=>en})({online:true,signedIn:false,accountVersion:1,lang:'ar'});
  audio.currentTime=47;
  handlers.click?.();
  const path = new URL(area.link.href,location).searchParams.get('return_to');
  const url = new URL(path,location);
  assert.equal(url.pathname,'/ar/media/1');
  assert.deepEqual(Object.fromEntries(url.searchParams),{panel:'notes',list:'7',language:'en',t:'47',v:'A'});
  assert.equal(url.hash,'#segment-956569699');
  location.hash = '#segment-12-private';
  handlers.contextmenu();
  assert.equal(new URL(area.link.href,location).searchParams.get('return_to'),url.pathname + url.search);
});

test('Video recovery leaves the offline policy document even after Skip to content', t => {
  const {events,location} = setup(t);
  const video = location.href + '?t=42&v=A&source=video';
  location.href = video + '#main-content';
  for (const button of ['[data-source-tab=video]','[data-media-player-target=facade]','[data-media-api-retry]','[data-media-api-reload]']) {
    location.next = null;
    events.click({target:{closest:selectors => selectors.split(',').includes(button)},stopImmediatePropagation(){},preventDefault(){}});
    assert.equal(location.next.href, video);
  }
});
