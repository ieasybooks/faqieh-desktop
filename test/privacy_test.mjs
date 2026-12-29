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
    querySelectorAll: () => actions,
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

test('clearing an offline transcript draft releases only the empty search', t => {
  const {events, update} = setup(t);
  document.documentElement.setAttribute = () => {};
  document.querySelectorAll = () => [];
  update({online:false});
  const input = {matches:() => true, dataset:{}, value:'private'};
  events.input({target:input});
  assert.equal(input.dataset.savedQuery, '');
  input.value = '  ';
  events.input({target:input});
  assert.equal(input.dataset.savedQuery, undefined);
});

test('saved frames hide live account actions even before a reconnection', t => {
  const {events, actions} = setup(t);
  const target = {id:'transcript-segments', querySelector:() => ({})};
  events['turbo:frame-load']({target});
  assert.equal(actions[0].hidden, true);
  target.querySelector = () => null;
  events['turbo:frame-load']({target});
  assert.equal(actions[0].hidden, false);
});

test('the old form leaves the sign-in redirect to the full navigation', async t => {
  const {location, update} = setup(t);
  location.pathname = '/en/users/sign_in';
  location.href = 'http://localhost' + location.pathname;
  document.querySelectorAll = () => [];
  document.documentElement.setAttribute = () => {};
  const requests = [];
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    requests.push([url, options.redirect]);
    return {status:0, type:'opaqueredirect'};
  });
  update({online:true, accountVersion:1, signedIn:false});
  update({online:true, accountVersion:2, signedIn:true});
  await new Promise(setImmediate);
  update({online:true, accountVersion:2, signedIn:true});
  assert.deepEqual(requests, []);
  // A still-guest refresh can race with sign-in. Never follow it to Home.
  update({online:true, accountVersion:3, signedIn:false});
  await new Promise(setImmediate);
  assert.deepEqual(requests, [[location.href, 'manual']]);
});

test('sign-out locks the old account immediately and waits for Stay to verify the guest', async t => {
  const {events, update} = setup(t);
  const flags = new Set();
  document.documentElement = {
    hasAttribute:key => flags.has(key), setAttribute:key => flags.add(key), removeAttribute:key => flags.delete(key)
  };
  document.querySelectorAll = () => [];
  document.head = {querySelector:() => null};
  document.createElement = () => ({content:{querySelector:key => key === 'meta[name="faqieh-desktop"]' ? {} : null}});
  const requests = [];
  t.mock.method(globalThis, 'fetch', async url => {
    requests.push(url);
    return new Response('guest', {headers:{'X-Faqieh-Account-Version':'2'}});
  });
  update({online:true, accountVersion:1, signedIn:true});
  events['faqieh:signed-out']();
  assert.deepEqual([...flags], ['data-privacy-lock']);
  const guest = {online:true, accountVersion:2, signedIn:false};
  update(guest, {departing:true});
  assert.deepEqual([...flags], ['data-privacy-lock']);
  assert.deepEqual(requests, []);
  update(guest);
  await new Promise(setImmediate);
  assert.equal(requests.length, 1);
  assert.equal(document.body.dataset.accountVersion, '2');
  assert.equal(flags.size, 0);
});

for (const event of ['pageshow','faqieh:signed-out']) {
  test('an offline poll after ' + event + ' corrects the locked page and panel labels', t => {
    const {events, update} = setup(t);
    const main = {toggleAttribute(name, value) { this[name] = value; }}, panel = {};
    document.documentElement = {style:{}, setAttribute() {}};
    document.querySelectorAll = () => [];
    document.querySelector = key => ({main, '#panel-notebook':panel})[key];
    document.body.hasAttribute = key => key === 'data-private-page';
    events[event]({persisted:true});
    assert.equal(main.textContent, 'Sign in');
    assert.equal(main['data-offline-placeholder'], false);
    update({online:false}, {departing:true});
    assert.equal(main.textContent, 'An internet connection is required');
    assert.equal(document.title, main.textContent);
    assert.equal(panel.textContent, main.textContent);
    events.pageshow({persisted:true});
    assert.equal(main.textContent, 'An internet connection is required');
    assert.equal(main['data-offline-placeholder'], true);
    assert.equal(panel.textContent, main.textContent);
  });
}

test('online sign-out clears personal text without reporting a connection failure', t => {
  const {events, toasts} = setup(t);
  const main = {textContent:'personal note', toggleAttribute() {}};
  const draft = {value:'draft', defaultValue:''};
  document.body.hasAttribute = key => key === 'data-private-page';
  document.documentElement.setAttribute = () => {};
  document.querySelector = key => key === 'main' ? main : null;
  document.querySelectorAll = key => key === '[data-note-form] textarea' ? [draft] : [];
  events['faqieh:signed-out']();
  assert.equal(main.textContent, 'Sign in');
  assert.equal(document.title, 'Sign in');
  assert.deepEqual(toasts, ['Your text was not saved.']);
  assert.equal(draft.value, '');
});

for (const result of ['current', 'superseded', 'aborted', 'incomplete']) {
  test('restoring an account updates form tokens before enabling progress: ' + result, async t => {
    const {events, update} = setup(t);
    const param = 'meta[name="csrf-param"]', token = 'meta[name="csrf-token"]';
    const player = '[data-media-player-progress-url-value]';
    const tags = {[param]:{content:'old name'}, [token]:{content:'old token'}};
    const enabled = [];
    const retained = {dataset:{
      set mediaPlayerProgressUrlValue(url) {
        if (url) enabled.push([url,tags[param].content,tags[token].content]);
      }
    }};
    const fresh = {
      'meta[name="faqieh-desktop"]':{},
      [param]:{content:'new name'}, [token]:result === 'incomplete' ? null : {content:'new token'},
      [player]:{dataset:{mediaPlayerProgressUrlValue:'/progress'}}
    };
    const locks = new Set();
    Object.assign(document, {
      documentElement:{
        hasAttribute:key => locks.has(key), setAttribute:key => locks.add(key), removeAttribute:key => locks.delete(key)
      },
      head:{querySelector:key => tags[key]},
      querySelector:key => key === player ? retained : tags[key],
      querySelectorAll:() => [],
      createElement:() => ({content:{querySelector:key => fresh[key]}})
    });
    t.mock.method(globalThis, 'fetch', async () => new Response('live', {
      headers:{'X-Faqieh-Account-Version':result === 'superseded' ? '1' : '2'}
    }));
    update({online:true,accountVersion:1});
    update({online:true,accountVersion:2,signedIn:true});
    if (result === 'aborted') events['turbo:before-render']();
    await new Promise(resolve => setImmediate(resolve));
    const restored = result === 'current';
    assert.equal(locks.has('data-privacy-lock'), !restored);
    assert.deepEqual(enabled, restored ? [['/progress','new name','new token']] : []);
    assert.equal(tags[token].content, restored ? 'new token' : 'old token');
    assert.equal(tags[param].content, restored ? 'new name' : 'old name');
  });
}

for (const embedded of [false, true]) {
  test('disconnect warns once before discarding the ' + (embedded ? 'embedded' : 'live') + ' notebook', t => {
    const form = {dataset:{},matches:selector => selector === '.dirty,.saving'};
    const forms = selector => selector === 'form[data-controller~="autosave"]' ? [form] : [];
    const frame = {contentDocument:{querySelectorAll:forms}};
    const panel = {dataset:{}, textContent:'private draft'};
    const document = {
      body:{hasAttribute:()=>false}, documentElement:{setAttribute(){}}, addEventListener(){},
      querySelector:selector => !embedded && selector === '#panel-notebook' ? panel : null,
      querySelectorAll:selector => {
        if (!embedded) return forms(selector);
        if (selector === '[data-private] iframe') return [frame];
        return selector === '[data-private]' ? [panel] : [];
      }
    };
    Object.assign(globalThis,{window:document,document});
    t.after(() => {
      delete globalThis.document;
      delete globalThis.window;
    });
    const warnings = [];
    const update = installPrivacy({playback, text:(_,en)=>en,toast:message=>warnings.push(message)});
    update({online:false});
    update({online:false});
    assert.deepEqual(warnings, ['Connection lost. Your text was not saved.']);
    assert.equal(form.dataset.discardDraft, '');
    assert.equal(panel.textContent, 'An internet connection is required');
  });
}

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
      querySelectorAll:selector => selector.includes('iframe') && !selector.includes('[data-private]') ?
        [{remove() { removed = true; }}] : [],
      querySelector:selector => {
        if (selector === 'meta[data-offline-policy]') return policy;
        if (selector === '[data-media-show]') return {};
        if (selector === '[data-media-player-target="playerBlock"]') return {
          removeAttribute(name) { if (name === 'data-media-playing') playing = false; }
        };
        return original(selector);
      }
    });
    t.mock.method(globalThis, 'fetch', async () => { throw new DOMException('Page replaced', 'AbortError'); });
    update({online:false,manual:true});
    assert.equal(removed, true);
    assert.equal(policy.dataset.turboTrack, "reload");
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

test('a saved reader checks the version on the actual bookmark in its study frame', async t => {
  const events = {}, toasts = [];
  const area = {dataset:{private:'bookmarks'}, getAttribute:() => 'bookmarks', replaceChildren(frame) { this.frame = frame; }};
  const source = Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/1?v=A'});
  const audio = Object.assign(new EventTarget(), {
    readyState:1, currentTime:12, play() {}, querySelector:() => source
  });
  const frame = {
    isConnected:true,
    contentDocument:{defaultView:{addEventListener:(event, handler) => events[event] = handler},
      documentElement:{classList:{toggle() {}}}, body:{dataset:{audioVersion:'A'}}}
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
  installPrivacy({playback, text:(_,en) => en, toast:message => toasts.push(message)})({online:true,accountVersion:1,lang:'en'});
  await new Promise(resolve => setImmediate(resolve));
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
  area.frame.contentDocument = null;
  area.frame.onload();
  assert.equal(area.dataset.current, undefined);
});

test('a departing saved reader never reopens study tools for a different session', async t => {
  const {update} = setup(t);
  const flags = new Set();
  document.body = {dataset:{accountVersion:'1'}, hasAttribute:key => key === 'data-local'};
  document.documentElement = {
    hasAttribute:key => flags.has(key), setAttribute:key => flags.add(key), removeAttribute:key => flags.delete(key)
  };
  document.querySelector = key => ['[data-private]', '[data-study]'].includes(key) ? {} : null;
  document.querySelectorAll = () => [];
  const requests = [];
  t.mock.method(globalThis, 'fetch', async url => {
    requests.push(url);
    return new Response('{"signed_in":true}', {headers:{'X-Faqieh-Account-Version':'1'}});
  });
  update({online:true, accountVersion:1, signedIn:true}, {departing:true});
  await new Promise(setImmediate);
  assert.deepEqual(requests, ['/desktop/v1/session']);
  assert.equal(flags.size, 0);
  update({online:true, accountVersion:2, signedIn:false}, {departing:true});
  await new Promise(setImmediate);
  assert.equal(requests.length, 1);
  assert.ok(flags.has('data-privacy-lock'));
});

test('guest study sign-in keeps only media context and the current language and position', async t => {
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
  const original = globalThis.fetch;
  const location = new URL('http://localhost/_desktop/media/1?language=ar&q=private&desktop_recording=B#segment-956569699');
  Object.assign(globalThis,{document,window:document,location,
    fetch:async()=>new Response('{"signed_in":false}',{headers:{'X-Faqieh-Account-Version':'1'}})});
  t.after(()=>{
    for(const key of ['document','window','location']) delete globalThis[key];
    globalThis.fetch=original;
  });
  installPrivacy({playback, text:(_,en)=>en})({online:true,accountVersion:1,lang:'ar'});
  await new Promise(resolve=>setImmediate(resolve));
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
