// The packaged-runtime test installs the sign-in observer before desktop.js
// can issue its first poll, even in a hidden window.
if (location.pathname === '/en/users/sign_in') testAccountPolling();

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
      await testDisplayedSelection();
      await testSupersededPlayer();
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
        await report(hit.name);
        if (hits[index + 1]) search(hits[index + 1]);
        else location.assign('/en/users/sign_in');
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
// signal can stay active even though the server already returned 204 or 205.
async function testAccountPolling() {
  const original = window.fetch;
  const frame = window.requestAnimationFrame;
  const shown = new Promise(resolve => window.addEventListener('pageshow', resolve, {once:true}));
  let ready, resumed, expected, polls, timer, suspended;
  const first = new Promise(resolve => { ready = resolve; });
  function deadline(promise, message) {
    return Promise.race([promise, new Promise((_, reject) => {
      timer = setTimeout(() => reject(Error(message() + ', visibility=' + document.visibilityState)), 10000);
    })]).finally(() => clearTimeout(timer));
  }
  try {
    const form = document.forms[0], email = form.elements.email;
    if (form.hasAttribute('data-retry')) {
      // The validation page must be displayable and able to navigate again.
      await shown;
      form.requestSubmit();
      return;
    }
    window.fetch = async (url, options) => {
      // The first state response starts importing chrome.js. WebKit can wait
      // for that import before pageshow, while the server holds it for the POST.
      const state = String(url).startsWith('/_desktop/state?');
      if (state) await shown;
      const response = await original(url, options);
      if (state && response.ok) {
        await response.clone().json();
        ready();
        // Ignore polls that began before the current response set its cookie.
        if (response.headers.get('X-Window-After-Empty') === expected) {
          // Check ordinary recovery first, then suspend painting for one poll.
          if (++polls === 1) window.requestAnimationFrame = () => { suspended = true; return 0; };
          else resumed();
        }
      }
      return response;
    };
    // Finish loading the form and prove polling works before submitting it.
    await deadline(first, () => 'No state poll on the sign-in form before submission');
    const controls = new Promise(resolve => {
      const observer = new MutationObserver(check);
      observer.observe(document.querySelector('[data-desktop-navigation]'), {childList:true});
      function check() {
        const menu = document.querySelector('#connection');
        if (!menu) return;
        observer.disconnect();
        resolve(menu);
      }
      check();
    });
    const pending = await deadline(original('/window-controls'), () => 'Controls request did not start');
    if (!pending.ok || await pending.text() !== 'pending' || window.finishControls || document.querySelector('#connection')) {
      throw Error('Expected the first controls response to be pending');
    }
    email.value = 'reader@example.test';
    for (const code of ['204', '205']) {
      polls = 0;
      suspended = false;
      expected = code;
      const recovery = new Promise(resolve => { resumed = resolve; });
      form.requestSubmit();
      await deadline(recovery, () => 'Expected two state polls after sign-in ' + code + ', got ' + polls);
      window.requestAnimationFrame = frame;
      if (!form.isConnected || form.elements.email !== email || email.value !== 'reader@example.test') {
        throw Error('Sign-in ' + code + ' replaced the original form or its input');
      }
      if (code === '204') {
        if (!window.finishControls) {
          await deadline(new Promise(resolve => window.addEventListener('loading-controls', resolve, {once:true})),
            () => 'Controls module did not load after submission');
        }
        window.finishControls();
      }
      const menu = await deadline(controls, () => 'Desktop controls did not load after ' + code);
      menu.querySelector('summary').click();
      if (!menu.isConnected || !menu.open || !menu.querySelector('[data-manual]').checked) {
        throw Error('Desktop controls unavailable after ' + code);
      }
      menu.querySelector('summary').click();
      // A keepalive-only connection would leave ordinary controls unusable.
      const query = new URLSearchParams({step:'account-polling-' + code, visibility:document.visibilityState, suspended});
      const response = await deadline(original('/window-test?' + query), () => 'Ordinary request stalled after ' + code);
      if (!response.ok || await response.text() !== 'ok') throw Error('Ordinary request failed after ' + code);
    }
    form.requestSubmit();
  } catch (error) {
    await original('/window-test?' + new URLSearchParams({step:String(error)}), {keepalive:true});
  } finally {
    window.fetch = original;
    window.requestAnimationFrame = frame;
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

// Back can return to a page with no player while the confirmation is
// outstanding. Neither its response nor a retry may revive the old visit.
async function testSupersededPlayer() {
  const original = window.fetch;
  try {
    for (const accepted of [false, true]) {
      let reports = 0, rendered = false;
      window.fetch = async (url, options) => {
        if (url !== '/_desktop/displayed') return original(url, options);
        if (++reports === 1) {
          document.dispatchEvent(new Event('navigation:leave'));
          if (!accepted) throw new TypeError('Lost confirmation');
        }
        return new Response(JSON.stringify({accepted:true}));
      };
      const newBody = document.createElement('body');
      newBody.innerHTML = '<div data-media-show="987" data-audio-version=""></div>';
      const detail = {newBody, renderMethod:'replace', render() { rendered = true; }};
      document.dispatchEvent(new CustomEvent('turbo:before-render', {detail}));
      await detail.render(document.body, newBody);
      if (reports !== 1 || rendered) throw Error('Superseded player interrupted Back');
    }
  } finally {
    window.fetch = original;
  }
}

// Turbo has changed the address but the previous player can still receive
// input while Desktop confirms the destination, including on Back.
async function testDisplayedSelection() {
  const original = window.fetch, href = location.href, local = document.body.dataset.local;
  const path = '/en/media/988?panel=transcript#segment-17';
  const version = 'c'.repeat(64);
  const player = document.createElement('div');
  player.dataset.mediaShow = '988';
  player.dataset.audioVersion = version;
  const select = audioVersion => player.dispatchEvent(new CustomEvent('media-player:source-changed',
    {bubbles:true, detail:{audioVersion}}));
  let outgoing = true, dropped = 0, rendered = false, reports = 0;
  window.fetch = async (url, options) => {
    if (url === '/_desktop/displayed') {
      reports++;
      if (outgoing) {
        outgoing = false;
        select('');
      } else if (JSON.parse(options.body).version === 'none') {
        dropped++;
        throw new TypeError('Dropped source selection');
      }
    }
    return original(url, options);
  };
  try {
    delete document.body.dataset.local;
    document.body.append(player);
    const newBody = document.createElement('body');
    newBody.append(player.cloneNode());
    const ready = window.faqiehDesktop.preparePlayer(newBody, () => history.replaceState(history.state, '', path));
    if (!await ready) throw Error('Could not confirm the incoming player before animation');
    const detail = {newBody, renderMethod:'replace', render() { rendered = true; }};
    document.dispatchEvent(new CustomEvent('turbo:before-render', {detail}));
    await detail.render(document.body, newBody);
    if (!rendered || outgoing || dropped || reports !== 1) throw Error('Expected one report for the incoming player');
    select('');
    const pending = () => new URL(location.href).searchParams.get('desktop_recording');
    if (pending() !== 'none') throw Error('Immediate reload could open a different recording');
    await new Promise(resolve => setTimeout(resolve, 0));
    if (dropped !== 2 || pending() !== 'none') throw Error('Lost the unconfirmed recording');
    select(version);
    if (pending() !== version) throw Error('New selection kept a stale fallback');
    for (let i = 0; i < 60 && pending(); ++i) await new Promise(resolve => setTimeout(resolve, 50));
    if (location.href !== location.origin + path) throw Error('Confirmed selection changed the destination');
  } finally {
    window.fetch = original;
    player.remove();
    document.body.dataset.local = local;
    history.replaceState(history.state, '', href);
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
    const position = interrupted.position;
    interrupted.update({cards:{}, online:true});
    let restored;
    await until(() => {
      if (interrupted.replacing || audio.seeking || audio.paused || audio.readyState < 2 ||
          !audio.currentSrc.includes('source=stream&v=test-version')) return false;
      restored ??= audio.currentTime;
      return restored >= position - 0.1 && audio.currentTime > Math.max(0.5, restored + 0.1, position + 0.1) &&
        audio.currentTime < 20;
    }, 'Resume after interruption');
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
  player.append(source);
  const listening = new Listening(player, '99001', {});
  const update = () => listening.update({cards:{}, online:true});
  document.body.append(player);
  update();
  const poll = setInterval(update, 250);
  try {
    player.play().catch(() => {});
    await until(() => !player.paused && !player.seeking && player.currentTime > 0.1, 'Child source recovery', player);
    if (!player.currentSrc.includes('source=stream&v=test-version')) throw Error('Wrong recovery source');

    // A failed paused reload used to leave Play permanently disabled on WebKit.
    clearInterval(poll);
    player.pause();
    player.currentTime = 3;
    await until(() => !player.seeking && player.currentTime >= 2.9, 'Pause before reload', player);
    if (!(await fetch('/test-stream-availability?offline=1')).ok) throw Error('Missing initial 503');
    await listening.replace(false);
    if (!player.paused || !(await fetch('/test-stream-availability?offline=0')).ok) throw Error('Missing paused 503');
    let resumedAt;
    player.addEventListener('playing', () => { resumedAt = player.currentTime; }, {once:true});
    player.play().catch(() => {});
    await until(() => resumedAt != null && !player.paused && !player.seeking &&
      player.currentTime > Math.max(3.1, resumedAt + 0.1), 'Manual Play after 503', player);
    if (resumedAt < 2.9) throw Error('Lost position after 503');
  } finally {
    clearInterval(poll);
    listening.disconnect();
    player.pause();
    player.remove();
  }
}
