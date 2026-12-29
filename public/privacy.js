const panels = ['#panel-notes','#panel-bookmarks','#panel-notebook'];
const accountAreas = ['.side-menu-user','.side-menu-study','.side-menu-admin','[data-home-resume]'];
const personalPage = () => document.body.hasAttribute('data-private-page');
const select = (selector, root = document) => root.querySelector(selector);

function discard(doc) {
  if (!doc) return false;
  let dirty = false;
  for (const field of doc.querySelectorAll('[data-note-form] textarea')) {
    dirty ||= field.value !== field.defaultValue;
    field.value = field.defaultValue = '';
  }
  for (const form of doc.querySelectorAll('form[data-controller~="autosave"]')) {
    dirty ||= form.matches('.dirty,.saving');
    form.dataset.discardDraft = '';
  }
  return dirty;
}

function videoTime(player) {
  if (player?.activeSource !== 'video') return;
  try { return player.getCurrentTime(); }
  catch { return player.lastPlaybackTime; }
}

function restrictNetwork(livePlayback) {
  if (select('meta[data-offline-policy]') || document.body.hasAttribute('data-local')) return;
  const policy = document.createElement('meta');
  policy.httpEquiv = 'Content-Security-Policy';
  policy.dataset.offlinePolicy = '';
  // Removing a CSP meta tag does not remove its policy. A Turbo restoration
  // (Back or Forward) skips before-visit, so force a new document on a head
  // mismatch before the live player or analytics can be restored.
  policy.dataset.turboTrack = 'reload';
  policy.content = "default-src 'self'; frame-src 'none'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; media-src 'self' blob:; worker-src 'self' blob:";
  document.head.append(policy);
  // The iframe cannot acknowledge Pause after removal. Release it now so
  // the tabs reappear, and let later passages and source changes replace
  // the player's pending seek, just as they do before Video loads.
  const player = livePlayback();
  if (player) {
    const time = videoTime(player);
    try {
      player.destroyYouTubePlayer();
    } catch {
      // A broken widget must not prevent the rest of the offline cleanup.
      if (player.activeSource === 'video') select('[data-media-player-target="playerBlock"]')?.removeAttribute('data-media-playing');
    }
    if (Number.isFinite(time)) player.seekVideo(time, {play:false, load:false});
  }
  // The SDK can restore its mount point on destroy. This document can
  // only play Video again after navigation clears its offline policy.
  for (const frame of document.querySelectorAll('iframe,[data-media-player-target="videoPlayer"]')) frame.remove();
  select('.media-player-loading-indicator')?.remove();
  for (const video of document.querySelectorAll('video')) {
    video.pause();
    video.removeAttribute('src');
    video.load();
  }
}

export function installPrivacy({text, toast, refresh, playback}) {
  const {activeRecording, livePlayback, playAt, playbackURL, recordingVersion} = playback;
  let connection, previousBody, restore, version, confirmed = false, lockedOffline = false;
  const requires = () => text('هذه الميزة تتطلب اتصالًا بالإنترنت','An internet connection is required');
  const lost = () => text('انقطع الاتصال. لم يُحفظ النص.','Connection lost. Your text was not saved.');

  // A debounced or stale-frame retry can submit after connectivity returns.
  // Pin the query to saved passages until the reader edits it online.
  document.addEventListener('input', event => {
    const input = event.target;
    if (!input.matches('[data-transcript-search-form] [name=q]') || select('[data-study]')) return;
    if (connection === false && input.value.trim()) input.dataset.savedQuery = '';
    else delete input.dataset.savedQuery;
  }, true);
  document.addEventListener('formdata', event => {
    if (!event.target.matches('[data-transcript-search-form]')) return;
    const input = select('[name=q]', event.target);
    if (input?.value.trim() && (connection === false || input.hasAttribute('data-saved-query'))) {
      event.formData.set('desktop_saved', '1');
    }
  }, true);

  function hideAccountActions(hidden) {
    for (const item of document.querySelectorAll('[data-transcript-segment-menu-action="note"],[data-transcript-segment-menu-action="bookmark"]')) item.hidden = hidden;
  }

  document.addEventListener('turbo:frame-load', event => {
    if (event.target.id === 'transcript-segments' && !select('[data-study]')) {
      hideAccountActions(connection === false || document.documentElement.hasAttribute('data-privacy-lock') ||
        !!select('[data-saved-transcript]', event.target));
    }
  });

  function lock(offline = false) {
    restore?.abort();
    lockedOffline = offline;
    connection = false;
    confirmed = false;
    // A signed-out document can still be online. Keep its account areas
    // hidden until unlock() verifies and installs the new session's UI.
    document.documentElement.setAttribute('data-privacy-lock','');
    let dirty = discard(document);
    for (const frame of document.querySelectorAll('[data-private] iframe')) dirty = discard(frame.contentDocument) || dirty;
    const message = offline ? requires() : text('تسجيل الدخول','Sign in');
    if (dirty) toast(offline ? lost() : text('لم يُحفظ النص.','Your text was not saved.'));
    hideAccountActions(true);
    if (!select('[data-study]')) invalidateTranscript();
    for (const selector of panels) {
      const panel = select(selector);
      if (panel) panel.textContent = message;
    }
    select('#note-modal[open]')?.close();
    const modal = select('#segment-note-modal');
    if (modal) modal.replaceWith(Object.assign(document.createElement('div'), {id:modal.id}));
    if (!select('[data-study]')) select('#transcript-segment-actions-dialog[open]')?.close();
    for (const mark of document.querySelectorAll('[data-transcript-segment-bookmark-state]')) mark.remove();
    select('[data-media-watched-action]')?.replaceChildren();
    const player = select('[data-media-player-progress-url-value]');
    if (player) player.dataset.mediaPlayerProgressUrlValue = '';
    for (const area of document.querySelectorAll('[data-private]')) {
      area.textContent = message;
      delete area.dataset.current;
    }
    const main = personalPage() && select('main');
    if (main) {
      main.textContent = message;
      main.toggleAttribute('data-offline-placeholder', offline);
      document.title = message;
    }
  }

  // The destination can take longer than the next poll to arrive.
  document.addEventListener('faqieh:signed-out', () => lock());

  function wrongRecording() {
    toast(text('يخصّ هذا التوقيت تسجيلًا آخر. افتح المادة عبر الإنترنت.','This timestamp belongs to another recording. Open the media online.'));
  }

  // The player can outlive a lazy bookmark or note list across reconnects.
  window.addEventListener('transcript:seek', event => {
    const {audioVersion} = event.detail;
    if (audioVersion === undefined) return; // A passage in the reader's own transcript.
    const current = activeRecording(livePlayback(), select('[data-media-player-target="audioElement"]'));
    if (audioVersion !== (current || '')) {
      event.stopImmediatePropagation();
      wrongRecording();
    }
  }, true);

  function localTool(state) {
    const area = select('[data-private]:not([hidden])');
    if (!area || !confirmed) return;
    const name = area.dataset.private;
    if (name === area.dataset.current) return;
    area.dataset.current = name;
    const id = select('[data-study]').dataset.study;
    if (!state.signedIn) {
      const link = document.createElement('a');
      link.className = 'pill';
      const destination = () => {
        const url = playbackURL(select('[data-study] audio'), location.href);
        const params = new URLSearchParams({panel:name});
        for (const key of ['list','language','t','v']) {
          if (url.searchParams.has(key)) params.set(key, url.searchParams.get(key));
        }
        const passage = /^#segment-\d+$/.test(url.hash) ? url.hash : '';
        const path = '/' + state.lang + '/media/' + id + '?' + params + passage;
        link.href = '/' + state.lang + '/users/sign_in?return_to=' + encodeURIComponent(path);
      };
      destination();
      for (const type of ['click','auxclick','contextmenu']) link.addEventListener(type, destination);
      link.textContent = text('تسجيل الدخول','Sign in');
      area.replaceChildren(link);
      return;
    }
    const frame = document.createElement('iframe');
    frame.title = document.getElementById(area.getAttribute('aria-labelledby')).getAttribute('aria-label');
    frame.src = '/' + state.lang + '/desktop/study/' + id + '/' + name;
    frame.onload = () => {
      if (!frame.isConnected) return;
      // A cancelled load can leave WebKit's isolated error document here.
      // Let the next confirmed poll replace it when the site is reachable.
      const child = frame.contentDocument;
      if (!child) {
        delete area.dataset.current;
        return;
      }
      child.documentElement.classList.toggle('dark',document.documentElement.classList.contains('dark'));
      // A session can expire between loading the study tool and its lazy
      // list. The sign-in document belongs in the main window, not this frame.
      child.defaultView.addEventListener('turbo:frame-missing', event => {
        const response = event.detail.response;
        if (!response.redirected) return;
        const url = new URL(response.url);
        if (url.origin !== location.origin || !/^\/(ar|en)\/users\/sign_in$/.test(url.pathname)) return;
        event.preventDefault();
        refresh();
      });
      child.defaultView.addEventListener('transcript:seek', ({detail}) => {
        const audio = select('[data-study] audio');
        if (!detail.audioVersion || detail.audioVersion !== recordingVersion(audio)) return wrongRecording();
        playAt(audio, detail.time).catch(() => {});
      });
    };
    area.replaceChildren(frame);
  }

  function invalidateTranscript(reload = false, defer = false) {
    const panel = select('[data-controller=transcript]');
    panel?.dispatchEvent(new CustomEvent('desktop:reset-transcript', {detail:{reload, defer}}));
  }

  // The retained document still has the previous session's form token.
  // Validate both tags before enabling any writes for the confirmed account.
  function restoreFormTokens(source) {
    const tags = ['csrf-param','csrf-token'].map(name => {
      const selector = 'meta[name="' + name + '"]';
      return [select(selector,document.head),select(selector,source)];
    });
    if (tags.every(([current,fresh]) => !current && !fresh)) return;
    if (tags.some(([,fresh]) => !fresh?.content)) throw new Error('Missing form token');
    for (const [current,fresh] of tags) {
      if (current) current.content = fresh.content;
      else document.head.append(fresh);
    }
  }

  function restoreTools(source) {
    // Keep the navbar's search, theme and language controls in place.
    // Guest sign-in links may be absent from the current document.
    for (const area of document.querySelectorAll('[data-account-links]')) {
      const key = area.dataset.accountLinks;
      const fresh = select('[data-account-links="' + key + '"]', source);
      if (!fresh) continue;
      const action = ':scope > a:is([data-sign-in-return],[data-local-return],[href$="/users/sign_out"])';
      select(action, area)?.remove();
      const link = select(action, fresh);
      if (link) area.append(link);
    }
    for (const selector of [...panels, '#segment-note-modal','#transcript-segment-actions-dialog',
      '[data-media-watched-action]',...accountAreas]) {
      const previous = select(selector), fresh = select(selector, source);
      if (!previous) continue;
      if (!fresh) { previous.remove(); continue; }
      if (panels.includes(selector)) {
        fresh.hidden = previous.hidden;
        fresh.classList.toggle('hidden',previous.hidden);
      }
      previous.replaceWith(fresh);
    }
    for (const item of document.querySelectorAll('favorite-toggle')) {
      const current = source.getElementById(item.id);
      if (current) item.replaceWith(current);
      else item.remove();
    }
    const transcript = select('[data-transcript-search-form]');
    const frame = select('#transcript-segments');
    if (transcript && frame) {
      // The refreshed page already contains this account's bookmark markers.
      // Only request another frame for library IDs or a different language.
      let reload = !!select('[data-saved-transcript]', frame);
      if (!reload && select('[data-transcript-segment-bookmark-state]', source)) {
        for (const trigger of frame.querySelectorAll('[data-segment-id]')) {
          const mark = source.getElementById('bookmark-segment-' + trigger.dataset.segmentId);
          if (!mark) { reload = true; break; }
          trigger.before(mark);
        }
      }
      hideAccountActions(reload);
      // A saved search typed during an outage must stay local. Restore the
      // account panels now and let the reader choose the next live search.
      const input = select('[name=q]', transcript);
      if (reload && input?.value.trim()) input.dataset.savedQuery = '';
      invalidateTranscript(reload, !!input?.value.trim());
    }
    const player = select('[data-media-player-progress-url-value]');
    if (player) player.dataset.mediaPlayerProgressUrlValue = select('[data-media-player-progress-url-value]',source)?.dataset.mediaPlayerProgressUrlValue || '';
    if (personalPage() && select('main',source)) {
      document.title = select('title',source)?.textContent || 'Faqieh';
      select('main')?.replaceWith(select('main',source));
    }
  }

  async function restoreProgress(signal, accountVersion) {
    const pages = new Set();
    for (const item of document.querySelectorAll('[data-restore-progress]')) {
      const page = item.closest('[data-search-response-url]');
      if (page) pages.add(page);
    }
    for (const page of pages) {
      if (signal.aborted || !page.isConnected) return;
      const url = new URL(page.dataset.searchResponseUrl, location.href);
      if (url.origin !== location.origin || !/^\/(ar|en)\/search$/.test(url.pathname)) continue;
      const response = await fetch(url, {signal, cache:'no-store'});
      if (!response.ok || response.headers.get('X-Faqieh-Account-Version') !== String(accountVersion)) return;
      const template = document.createElement('template');
      template.innerHTML = await response.text();
      if (signal.aborted || !page.isConnected) return;
      for (const ring of template.content.querySelectorAll('[data-playlist-progress]')) {
        const id = ring.dataset.playlistProgress;
        select('[data-restore-progress="' + CSS.escape(id) + '"]',page)?.replaceWith(ring);
      }
    }
  }

  async function unlock(state) {
    restore?.abort();
    restore = new AbortController();
    const {signal} = restore;
    const body = document.body, url = location.href;
    const live = !body.hasAttribute('data-local');
    // The previous form can still be visible while Home loads. Once signed
    // in it can only redirect, so leave the next page to the navigation.
    if (live && state.signedIn && /\/users\/sign_(in|up)$/.test(location.pathname)) return;
    const headers = live ? {Accept:'text/html', 'X-Requested-With':'XMLHttpRequest'} : {};
    const response = await fetch(live ? url : '/desktop/v1/session', {signal, headers, cache:'no-store', redirect:'manual'});
    if (signal.aborted || body !== document.body) return;
    if (response.status !== 200 || response.redirected) throw new Error();
    if (response.headers.get('X-Faqieh-Account-Version') !== String(state.accountVersion)) {
      connection = false;
      return refresh();
    }
    const content = await response.text();
    if (signal.aborted || body !== document.body) return;
    if (live && location.href !== url) throw new Error();
    if (live) {
      const template = document.createElement('template');
      template.innerHTML = content;
      const source = template.content;
      if (!select('meta[name="faqieh-desktop"]',source) || (select('#panel-notes') && !select('#panel-notes',source))) throw new Error();
      restoreFormTokens(source);
      restoreTools(source);
      body.dataset.accountVersion = String(state.accountVersion);
      if (state.signedIn) restoreProgress(signal, state.accountVersion).catch(() => {});
    }
    confirmed = true;
    if (!live) localTool({...state, signedIn:JSON.parse(content).signed_in});
    document.documentElement.removeAttribute('data-privacy-lock');
  }

  document.addEventListener('tabs:active-changed', () => {
    if (select('[data-private]')) refresh();
  });

  document.addEventListener('turbo:before-cache', () => {
    const search = select('#search-page');
    if (!search) return;
    search.dataset.restoreSearch = '';
    for (const area of document.querySelectorAll(accountAreas.join(','))) area.replaceChildren();
    for (const item of document.querySelectorAll('favorite-toggle')) item.remove();
    for (const ring of search.querySelectorAll('[data-playlist-progress]')) {
      const placeholder = document.createElement('span');
      placeholder.dataset.restoreProgress = ring.dataset.playlistProgress;
      ring.replaceWith(placeholder);
    }
  });
  document.addEventListener('turbo:before-render', () => restore?.abort());

  document.addEventListener('turbo:before-visit', event => {
    if (select('meta[data-offline-policy]')) {
      event.preventDefault();
      location.assign(event.detail.url);
    }
  });
  document.addEventListener('click', event => {
    if (connection && select('meta[data-offline-policy]') &&
        event.target.closest('[data-source-tab=video],[data-media-player-target=facade],[data-media-api-retry],[data-media-api-reload]')) {
      event.stopImmediatePropagation();
      event.preventDefault();
      const audio = select('[data-media-player-target="audioElement"]');
      const player = livePlayback();
      const video = player?.activeSource === 'video' ? {
        time:videoTime(player), version:activeRecording(player, audio) || 'none'
      } : null;
      const url = playbackURL(audio, location.href, video);
      url.searchParams.set('source', 'video');
      // A fragment can keep us in the document that still blocks frames.
      url.hash = '';
      location.replace(url);
    }
  }, true);
  window.addEventListener('pagehide', () => {
    document.documentElement.setAttribute('data-privacy-lock','');
    document.documentElement.style.visibility = 'hidden';
    restore?.abort();
  });
  window.addEventListener('pageshow', event => {
    if (event.persisted) {
      lock(connection === false && lockedOffline);
      document.documentElement.style.visibility = '';
      refresh();
    }
  });
  // A network switch can raise "offline" while the site is still reachable.
  window.addEventListener('offline', () => refresh());
  document.addEventListener('turbo:before-stream-render', event => {
    if (connection === false) event.preventDefault();
  });

  return (state, {departing = false} = {}) => {

    const changed = previousBody !== document.body;
    const rendered = document.body.dataset?.accountVersion;
    const stale = changed && rendered != null && rendered !== String(state.accountVersion);
    if (stale || (version !== undefined && state.accountVersion !== version)) {
      window.Turbo?.cache.clear();
      if (stale || !changed) {
        lock(state.online === false);
        for (const item of document.querySelectorAll('[data-playlist-progress]')) item.remove();
      }
    }
    if (changed && select('[data-restore-search]')) {
      delete select('[data-restore-search]').dataset.restoreSearch;
      connection = false;
    }
    previousBody = document.body;
    version = state.accountVersion;
    if (state.online === null) return;
    if (!state.online) {
      if (connection !== false || changed || !lockedOffline) lock(true);
      if (state.manual) restrictNetwork(livePlayback);
      return;
    }
    // An abandoned navigation can leave a saved reader open. Its private
    // tabs can confirm the same account without re-fetching a live page.
    // A different account still needs a new document or an explicit Stay.
    if (departing && !(select('[data-study]') && document.body.dataset.accountVersion === String(version))) return;
    const returning = connection === false || document.documentElement.hasAttribute('data-privacy-lock');
    if (connection !== true || changed) {
      connection = true;
      if (returning || select('[data-private]')) {
        document.documentElement.setAttribute('data-privacy-lock','');
        unlock(state).catch(error => {
          if (error.name !== 'AbortError') connection = false;
        });
      }
    }
    localTool(state);
  };
}
