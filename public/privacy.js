const select = (selector, root = document) => root.querySelector(selector);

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
  let connection;
  const requires = () => text('هذه الميزة تتطلب اتصالًا بالإنترنت','An internet connection is required');

  function hideAccountActions(hidden) {
    for (const item of document.querySelectorAll('[data-transcript-segment-menu-action="note"],[data-transcript-segment-menu-action="bookmark"]')) item.hidden = hidden;
  }

  document.addEventListener('turbo:frame-load', event => {
    if (event.target.id === 'transcript-segments' && !select('[data-study]')) {
      hideAccountActions(connection === false || !!select('[data-saved-transcript]', event.target));
    }
  });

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
    if (!area || !state.online) return;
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
      // An expired session returns an empty 401 and WebKit cancellations
      // leave an isolated error document. Refresh state and retry when ready.
      const child = frame.contentDocument;
      if (!child) {
        delete area.dataset.current;
        return;
      }
      if (!child.body?.children.length) {
        refresh();
        return;
      }
      child.documentElement.classList.toggle('dark', document.documentElement.classList.contains('dark'));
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

  function reconnectLive() {
    // Lazy study frames opened offline received 204 and stay incomplete.
    const show = select('[data-media-show]');
    const controller = show && window.Stimulus?.getControllerForElementAndIdentifier(show, 'media-mode');
    controller?.loads?.clear();
    for (const frame of document.querySelectorAll('turbo-frame[src]:not([complete])')) {
      if (!frame.closest('[hidden]') && (!frame.getClientRects || frame.getClientRects().length)) frame.reload?.();
      else if (frame.loading !== 'lazy') frame.loading = 'lazy';
    }
    const transcript = select('#transcript-segments');
    const saved = !!(transcript && select('[data-saved-transcript]', transcript));
    if (transcript && !select('[data-study]') && saved) {
      const query = select('[data-transcript-search-form] [name=q]')?.value.trim();
      select('[data-controller=transcript]')?.dispatchEvent(
        new CustomEvent('desktop:reset-transcript', {detail:{reload:true, defer:!!query}})
      );
    }
    hideAccountActions(saved);
  }

  document.addEventListener('tabs:active-changed', () => {
    if (select('[data-private]')) refresh();
  });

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
  // A network switch can raise "offline" while the site is still reachable.
  window.addEventListener('offline', () => refresh());

  return state => {
    if (state.online === null) return;
    if (!state.online) {
      connection = false;
      hideAccountActions(true);
      for (const area of document.querySelectorAll('[data-private]')) {
        if (state.manual || !select('iframe', area)) {
          area.textContent = requires();
          delete area.dataset.current;
        }
      }
      if (state.manual) restrictNetwork(livePlayback);
      return;
    }
    const reconnected = connection === false;
    connection = true;
    if (reconnected && !document.body.hasAttribute('data-local')) reconnectLive();
    localTool(state);
  };
}
