// Served only by the packaged-runtime test, after the app's own desktop.js.
async function testWindow(nativeClicks, stream) {
  const report = step => fetch('/window-test?' + new URLSearchParams({step}));
  const hits = [
    {id:1, q:'حفظ قرآن', time:164.134, language:'ar', name:'wav'},
    {id:2, q:'الثانية', time:4, language:'ar', name:'webm-ar'},
    {id:2, q:'third', time:9, language:'en', name:'webm-en'}
  ];
  function matches(hit, url) {
    return url.pathname === '/_desktop/media/' + hit.id &&
      Number(url.searchParams.get('t')) === hit.time && url.searchParams.get('language') === hit.language;
  }
  function search(hit) {
    const query = new URLSearchParams({q:hit.q, tab:'transcript'});
    location.assign('/_desktop/search?' + query);
  }
  async function selectResult(hit) {
    for (let i = 0; i < 100; ++i) {
      const link = [...document.querySelectorAll('[data-search-result-kind=transcript] p a[href]')]
        .find(a => matches(hit, new URL(a.href)));
      if (link?.querySelector('mark')) {
        if (nativeClicks) link.dataset.windowHit = hit.name;
        else link.click();
        return;
      }
      await new Promise(resolve => setTimeout(resolve, 100));
    }
    throw Error('Missing highlighted result for ' + hit.q);
  }
  try {
    if (!document.querySelector('[data-local]')) throw Error('Expected a local page');
    if (location.pathname === '/_desktop/downloads') {
      await report('downloads');
      if (nativeClicks) { await testSignIn(); await report('sign-in'); }
      testCollectionMorph();
      await testPrefetchedPlayer();
      if (stream) { await testStreaming(); await report('stream'); }
      for (const [font, text] of [
        ['400 16px Gilroy', 'Test'], ['700 16px Gilroy', 'Bold'],
        ['500 16px "Thmanyah Serif Display"', 'فقيه'],
        ['400 16px NotoNaskhArabicUI', 'فقيه'], ['400 16px Kitab', 'قرآن']
      ]) {
        if (!(await document.fonts.load(font, text)).length) throw Error('Missing ' + font);
      }
      await report('fonts');
      search(hits[0]);
      return;
    }
    if (location.pathname === '/_desktop/search') {
      const query = new URL(location.href).searchParams.get('q');
      await selectResult(hits.find(hit => hit.q === query));
      return;
    }
    const index = hits.findIndex(hit => matches(hit, new URL(location.href)));
    if (index < 0) throw Error('Unexpected page ' + location.pathname);
    const hit = hits[index];
    const audio = document.querySelector('[data-study] audio');
    if (!audio) throw Error('Missing player');
    // The controller handles rejections by focusing the player. Observe its
    // original promise so the test can distinguish rejection from a stall.
    let playback = 'not requested';
    const play = audio.play.bind(audio);
    audio.play = (...args) => {
      playback = 'pending';
      const result = play(...args);
      result.then(() => { playback = 'started'; }, error => { playback = String(error); });
      return result;
    };
    if (index === 0) await report('search');
    else audio.muted = true;
    // Let the production controller do the seek and start playback.
    for (let i = 0; i < 100; ++i) {
      if (audio.error) throw Error(hit.name + ' playback error ' + audio.error.code);
      if (!audio.paused && audio.currentTime > hit.time + 0.25 && audio.currentTime < hit.time + 4) {
        if (index === 0 && !nativeClicks) {
          const start = performance.now();
          let previous = audio.currentTime;
          while (performance.now() - start < 35000) {
            await new Promise(resolve => setTimeout(resolve, 250));
            if (audio.paused || audio.error || audio.currentTime < previous) throw Error('Interrupted after seek');
            previous = audio.currentTime;
          }
          if (previous - hit.time < 30) throw Error('Playback stalled after seek');
        }
        audio.pause();
        if (!hits[index + 1]) await testAccountPolling();
        await report(hit.name);
        if (hits[index + 1]) search(hits[index + 1]);
        return;
      }
      await new Promise(resolve => setTimeout(resolve, 100));
    }
    throw Error(hit.name + ' playback stopped at ' + audio.currentTime +
      ', play=' + playback + ', paused=' + audio.paused + ', readyState=' + audio.readyState +
      ', seeking=' + audio.seeking + ', visibility=' + document.visibilityState);
  } catch (error) {
    await report(String(error));
  }
}

// A superseded navigation leaves the original form on screen. Its navigation
// signal can stay active even though the server already returned 204.
async function testAccountPolling() {
  const page = location.href;
  const original = window.fetch;
  let polled = false;
  try {
    history.replaceState(history.state, '', '/en/users/sign_in');
    location.assign('/window-no-content');
    window.fetch = async (url, options) => {
      const response = await original(url, options);
      if (String(url).startsWith('/_desktop/state?') && response.ok) polled = true;
      return response;
    };
    for (let i = 0; i < 60; ++i) {
      if (polled) return;
      await new Promise(resolve => setTimeout(resolve, 100));
    }
    throw Error('Status polling stopped after a 204 on the sign-in form');
  } finally {
    window.fetch = original;
    history.replaceState(history.state, '', page);
  }
}

// Exercise a real form redirect while the old page refreshes in parallel.
// Keep the disposable account separate from the offline playback fixture.
async function testSignIn() {
  const frame = document.createElement('iframe');
  frame.hidden = true;
  frame.name = 'sign-in-test';
  const form = document.createElement('form');
  form.target = frame.name;
  form.method = 'post';
  form.action = '/test-account/users/sign_in';
  document.body.append(frame, form);
  try {
    form.submit();
    const poll = await fetch(form.action, {redirect:'manual'});
    if (poll.type !== 'opaqueredirect') throw Error('Expected the old form to redirect');
    for (let i = 0; i < 60; ++i) {
      if (frame.contentDocument?.body?.textContent.trim() === 'Home') return;
      await new Promise(resolve => setTimeout(resolve, 50));
    }
    throw Error('Sign-in did not reach Home');
  } finally {
    form.remove();
    frame.remove();
  }
}

// Simulate the online response arriving after a collection search has
// switched to Downloads. The debounce and Enter both read the live form.
function testCollectionMorph() {
  const form = document.createElement('form');
  form.action = '/_desktop/speakers';
  form.dataset.localCollection = '';
  form.dataset.turboFrame = '_top';
  form.innerHTML = '<input type="hidden" name="id" value="7"><input name="q" value="offline">';
  document.body.append(form);
  try {
    const online = document.createElement('form');
    online.action = '/en/speakers/7';
    online.innerHTML = '<input name="q" value="earlier">';
    Turbo.morphElements(form, online);
    const query = new URLSearchParams(new FormData(form));
    if (!form.isConnected || new URL(form.action).pathname !== '/_desktop/speakers' ||
        form.dataset.turboFrame !== '_top' || query.get('id') !== '7' || query.get('q') !== 'offline') {
      throw Error('An online response replaced the offline collection search');
    }
  } finally {
    form.remove();
  }
}

// A cached Turbo visit must identify the player before the new body appears,
// even when the previous page's status request is still in flight.
async function testPrefetchedPlayer() {
  const original = window.fetch;
  let displayed, first;
  window.fetch = async (url, options) => {
    if (url === '/_desktop/displayed' && !first) {
      first = options.body;
      throw new TypeError('Dropped display report');
    }
    const response = await original(url, options);
    if (url === '/_desktop/displayed' && response.ok) displayed = JSON.parse(options.body);
    return response;
  };
  try {
    for (const [version, local] of [['', false], ['a'.repeat(64), false], ['b'.repeat(64), true]]) {
      displayed = undefined;
      const newBody = document.createElement('body');
      if (local) newBody.dataset.local = 'media';
      newBody.innerHTML = '<div data-media-show="987" data-audio-version="' + version + '"></div>';
      const detail = {newBody, render() {
        if (local) {
          if (displayed) throw Error('A download replaced the last live recording');
        } else if (displayed?.id !== '987' || displayed.version !== (version || 'none')) {
          throw Error('Prefetched media rendered before recording the displayed source');
        } else if (!version && JSON.stringify(displayed) !== first) {
          throw Error('Retried a different display report');
        }
      }};
      document.dispatchEvent(new CustomEvent('turbo:before-render', {detail}));
      await detail.render(document.body, newBody);
      if (!local && !displayed) throw Error('Replacement skipped after a dropped report');
    }
    const stale = await original('/_desktop/displayed', {method:'POST', body:first});
    if (!stale.ok || (await stale.json()).accepted !== false) throw Error('Accepted an older display report');
  } finally {
    window.fetch = original;
  }
}

async function testStreaming() {
  const {Listening} = await import('/_desktop/playback.mjs');
  let interrupted;
  const audio = document.createElement('audio');
  audio.muted = true;
  document.body.append(audio);
  async function until(predicate, operation, media = audio) {
    for (let attempt = 0; attempt < 120; attempt++) {
      if (predicate()) return;
      if (media.error && media === audio) throw Error(operation + ' error ' + media.error.code);
      await new Promise(resolve => setTimeout(resolve, 100));
    }
    throw Error(operation + ' timed out at ' + media.currentTime);
  }
  try {
    audio.src = '/test-stream';
    audio.play().catch(() => {});
    await until(() => audio.currentTime > 0.1, 'Stream startup');
    if (!Number.isFinite(audio.duration) || audio.duration < 170) throw Error('Invalid stream duration');
    audio.currentTime = 135;
    await until(() => !audio.seeking && audio.currentTime > 135.1, 'Forward seek');
    audio.currentTime = 2;
    await until(() => !audio.seeking && audio.currentTime > 2.1 && audio.currentTime < 5, 'Backward seek');
    audio.src = '/test-stream?interrupt=armed&v=test-version';
    interrupted = new Listening(audio, '99001', {});
    interrupted.update({cards:{}, online:true});
    audio.play().catch(() => {});
    await until(() => audio.readyState >= 2 && audio.currentTime > 0.1, 'Startup before interruption');
    interrupted.update({cards:{}, online:false});
    if (!(await fetch('/test-stream-cut')).ok) throw Error('No active stream to interrupt');
    await until(() => audio.error, 'Truncated stream');
    if (audio.error.code !== MediaError.MEDIA_ERR_NETWORK) throw Error('Expected a network interruption');
    // Let WebKit drain the buffer and potentially emit a spurious ended event.
    await new Promise(resolve => setTimeout(resolve, 8000));
    interrupted.update({cards:{}, online:true});
    await until(() => audio.currentSrc.includes('source=stream&v=test-version') &&
      !audio.paused && audio.currentTime > 0.5 && audio.currentTime < 20, 'Resume after interruption');
  } finally {
    interrupted?.disconnect();
    audio.pause();
    audio.remove();
  }

  // Failed <source> loads can leave WebKit without an audio.error.
  const player = document.createElement('audio');
  player.muted = true;
  player.preload = 'metadata';
  const source = document.createElement('source');
  source.type = 'audio/webm';
  source.src = '/_desktop/audio/99001?v=test-version';
  let failed = false;
  source.addEventListener('error', () => { failed = true; });
  player.append(source);
  const listening = new Listening(player, '99001', {});
  const update = () => listening.update({cards:{}, online:true});
  document.body.append(player);
  update();
  const poll = setInterval(update, 250);
  try {
    player.play().catch(() => {});
    await until(() => failed && !player.paused && player.currentTime > 0.1, 'Child source recovery', player);
    if (!player.currentSrc.includes('source=stream&v=test-version')) throw Error('Wrong recovery source');

    // A failed paused reload used to leave Play permanently disabled on WebKit.
    clearInterval(poll);
    player.pause();
    player.currentTime = 3;
    await until(() => !player.seeking && player.currentTime >= 2.9, 'Pause before reload', player);
    await fetch('/test-stream-availability?offline=1');
    failed = false;
    await listening.replace(false);
    await until(() => failed && player.paused, 'Paused 503', player);
    await fetch('/test-stream-availability?offline=0');
    let resumedAt;
    player.addEventListener('playing', () => { resumedAt = player.currentTime; }, {once:true});
    player.play().catch(() => {});
    await until(() => resumedAt != null && !player.paused && player.currentTime > 3.1, 'Manual Play after 503', player);
    if (resumedAt < 2.9) throw Error('Lost position after 503');
  } finally {
    clearInterval(poll);
    listening.disconnect();
    player.pause();
    player.remove();
  }
}
