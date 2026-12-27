const pending = new WeakMap();
const listeners = new WeakMap();
const resumeWindow = 30000;
const seekTolerance = 0.05;

// Chromium (including WebView2) stops on a network error. The paused flag
// can change on either side of the error event. WebKit drains its buffer.
function networkPause(audio) {
  const error = audio.error;
  if (error?.code !== 2) return;
  const immediate = audio.paused || /Chrome\//.test(navigator.userAgent);
  return () => audio.error === error && (immediate || audio.ended);
}

export function clearPendingPlay(audio) {
  audio.faqiehPendingPlayback?.abort();
  delete audio.faqiehPendingPlayback;
  delete audio.faqiehInterruptedAt;
  delete audio.faqiehPendingPause;
  delete audio.faqiehPendingSeek;
}

function rememberInterruption(audio) {
  audio.faqiehInterruptedAt ??= performance.now();
  audio.faqiehPendingPause = networkPause(audio);
}

// A seeked event can precede a failed range. Remember the last good clock
// and the user's intent until the library poll installs Listening.
export function watchPendingPlay(audio, play = !audio.paused) {
  if (listeners.has(audio) || audio.faqiehPendingPlayback) return;
  const controller = new AbortController();
  audio.faqiehPendingPlayback = controller;
  const on = (name, fn) => audio.addEventListener(name, fn, {signal:controller.signal});
  for (const name of ['seeking','timeupdate']) on(name, () => {
    if (usableClock(audio) && (audio.currentTime > 0 || name === 'seeking')) audio.faqiehPendingSeek = audio.currentTime;
  });
  on('play', () => {
    play = true;
    delete audio.faqiehPendingPause;
    if (audio.error?.code === 2) audio.faqiehInterruptedAt = performance.now();
    else delete audio.faqiehInterruptedAt;
  });
  on('pause', () => {
    // A pause from the opening seek can arrive after playback resumed.
    if (!audio.paused && !audio.error) return;
    const automatic = audio.faqiehPendingPause?.();
    delete audio.faqiehPendingPause;
    if (automatic) return;
    play = false;
    delete audio.faqiehInterruptedAt;
  });
  on('error', () => {
    if (play && audio.error?.code === 2) rememberInterruption(audio);
  });
}

function usableClock(audio) {
  return audio && !audio.error && audio.networkState !== 3 && audio.readyState !== 0 &&
    !audio.ended && Number.isFinite(audio.currentTime) && !(audio.currentTime >= audio.duration);
}

function selectedSource(audio) {
  // Setting audio.src starts a new load immediately. WebKit can still
  // report the previous currentSrc until the new resource is selected.
  if (audio?.hasAttribute?.('src')) return audio.src;
  // Morphing a child <source> leaves the loaded recording and clock intact.
  return audio?.currentSrc || audio?.querySelector('source')?.src || audio?.src;
}

export function recordingVersion(audio) {
  const url = selectedSource(audio);
  return url ? new URL(url, globalThis.location?.href).searchParams.get('v') : null;
}

export function livePlayback(root = document.querySelector('[data-media-show]')) {
  return root && window.Stimulus?.getControllerForElementAndIdentifier(root, 'media-player')?.playback;
}

// A retained Video player owns its original timeline. An empty version is a
// video-only recording, even if a refresh has since supplied an audio track.
export function activeRecording(player, audio) {
  if (player?.activeSource === 'video' && player.options?.audioVersion !== undefined) {
    return player.options.audioVersion;
  }
  return recordingVersion(audio);
}

function audioPosition(audio, href) {
  const attached = listeners.get(audio);
  const source = selectedSource(audio);
  const version = source ? new URL(source, href).searchParams.get('v') : attached?.version ?? 'none';
  // A new resource can start loading before the next status poll. Its
  // first frame must not inherit the previous listener's buffered position.
  const listener = attached?.version === version ? attached : null;
  if (source && !version) return {version:'legacy'};
  const liveClock = !listener?.replacing && !listener?.stop && !listener?.expired && usableClock(audio);
  const position = liveClock ? audio.currentTime : audio?.faqiehPendingSeek ?? listener?.position;
  const rewound = position === 0 && (listener?.sought || audio?.faqiehPendingSeek === 0);
  const usable = (position > 0 || rewound) && Number.isFinite(position) && !(position >= audio?.duration);
  return {time:usable ? position : undefined, version};
}

// Both Video buttons and the guest study link need the same position. During
// a reload WebKit may report zero or the full duration instead of that time.
export function playbackURL(audio, href, video) {
  const url = new URL(href);
  url.searchParams.delete('desktop_recording');
  if (url.pathname.startsWith('/_desktop/')) {
    for (const key of [...url.searchParams.keys()]) {
      if (!['panel','language','list','t','v'].includes(key)) url.searchParams.delete(key);
    }
  }
  // The selected language changes before its passages finish loading.
  const language = globalThis.document?.querySelector('[data-transcript-target="languageInput"]')?.value ||
    globalThis.document?.querySelector('#transcript-segments [data-language]')?.dataset.language;
  const list = globalThis.document?.querySelector('#playlist-items')?.dataset.playlistRequestedId;
  if (language) url.searchParams.set('language', language);
  if (list) url.searchParams.set('list', list);
  const {time, version} = video ?? audioPosition(audio, href);
  if (version === 'legacy') {
    // A legacy download cannot supply a time to another recording.
    url.searchParams.delete('t');
  } else if (Number.isFinite(time) && time >= 0) {
    url.searchParams.set('t', time);
  } else if (url.searchParams.has('v') && url.searchParams.get('v') !== version) {
    // A stale deep link was rejected by the reader. Never relabel its time.
    return url;
  }
  // With no usable position, leave the original time or the account resume intact.
  url.searchParams.set('v', version);
  return url;
}

export function cancelSeek(audio) {
  pending.get(audio)?.controller.abort();
}

function waitForMedia(audio, {cancelOnPause = true, target, awaitingRewind = false} = {}) {
  return new Promise(resolve => {
    const controller = new AbortController();
    pending.set(audio, {controller, target});
    const {signal} = controller;
    signal.addEventListener('abort', () => {
      pending.delete(audio);
      resolve(false);
    }, {once:true});
    const complete = () => {
      resolve(true);
      controller.abort();
    };
    const cancel = () => controller.abort();
    audio.addEventListener('error', () => {
      // While paused at the end the seek itself owns the request to play.
      // Only a network failure before cancellation hands it to recovery.
      if (target != null && audio.error?.code === 2 && audio.isConnected !== false) {
        const listener = listeners.get(audio);
        // The visible clock can belong to an automatic rewind. The
        // selected time owns recovery until a real scrub cancels it.
        if (listener) {
          listener.position = target;
          listener.sought = true;
          listener.wantsPlay = true;
        } else {
          audio.faqiehPendingSeek = target;
          rememberInterruption(audio);
        }
      }
      cancel();
    }, {signal, capture:true});
    if (target == null) {
      if (cancelOnPause) audio.addEventListener('pause', cancel, {signal, capture:true});
      audio.addEventListener('loadedmetadata', complete, {signal});
      return;
    }

    const deadline = setTimeout(cancel, resumeWindow);
    signal.addEventListener('abort', () => clearTimeout(deadline), {once:true});
    for (const name of ['emptied','faqieh:audio-deactivate']) audio.addEventListener(name, cancel, {signal});
    // The opening seek can still have pause and play events queued when
    // the module arrives. Only a new action supersedes the passage.
    let paused = audio.paused;
    audio.addEventListener('pause', () => {
      if (!paused && audio.paused && !audio.ended) cancel();
    }, {signal, capture:true});
    audio.addEventListener('play', () => {
      if (paused) cancel();
    }, {signal});
    // A repeated end can start one more automatic rewind after the
    // controller has handed us the player. Consume only its first seek.
    audio.addEventListener('ended', () => {
      awaitingRewind = audio.ended || (!audio.paused && audio.currentTime < seekTolerance);
    }, {signal});
    audio.addEventListener('seeking', () => {
      const rewinding = awaitingRewind && !audio.paused && audio.currentTime < seekTolerance;
      awaitingRewind = false;
      if (rewinding) {
        paused = false;
        return;
      }
      if (Math.abs(audio.currentTime - target) > seekTolerance) cancel();
    }, {signal});
    let retried = false;
    audio.addEventListener('seeked', () => {
      if (audio.seeking) return;
      // WebKit can finish at the old end or its automatic rewind to zero
      // without another seeking event. A user scrub cancels above.
      const stale = audio.ended || (audio.currentTime < seekTolerance && target > audio.currentTime);
      if (stale && !retried && audio.isConnected !== false) {
        retried = true;
        paused = audio.paused;
        audio.currentTime = target;
        if (audio.seeking) return;
      }
      complete();
    }, {signal});
  });
}

export async function playAt(audio, position, {awaitingRewind = false} = {}) {
  if (!Number.isFinite(position) || position < 0) return;
  const listener = listeners.get(audio);
  if (listener?.seek(position, true)) return;
  if (!listener) {
    clearPendingPlay(audio);
    audio.faqiehPendingSeek = position;
  }
  const replacingSeek = audio.seeking && pending.has(audio);
  cancelSeek(audio);
  // WebKitGTK can defer metadata until Play. A local seek needs that metadata
  // before it can start playback at the selected passage.
  if (!audio.readyState && audio.preload === 'metadata' && audio.closest('[data-study]')) {
    audio.preload = 'auto';
    audio.load();
  }
  if (audio.readyState < 1 && !await waitForMedia(audio)) return;
  if (audio.isConnected === false) return;
  // Playing while WebKit is still seeking away from the end can replay
  // the old end event and rewind to zero instead of the selected passage.
  const rewound = !audio.paused && audio.currentTime < seekTolerance && position > audio.currentTime;
  const fromEnd = (awaitingRewind || audio.ended || rewound || replacingSeek) && position < audio.duration;
  watchPendingPlay(audio, !fromEnd || !audio.paused);
  audio.currentTime = position;
  if (fromEnd && audio.seeking) {
    if (!await waitForMedia(audio, {target:position, awaitingRewind})) return;
    if (audio.isConnected === false || audio.seeking || !audio.paused || audio.ended || Math.abs(audio.currentTime - position) > seekTolerance) return;
  }
  return audio.play();
}

// A range failure can hand the preview to recovery while the element is
// already paused. Stopping it must also withdraw the request to resume.
export function stopPreviewAt(audio, position) {
  const listener = listeners.get(audio);
  if (!listener?.replacing) cancelSeek(audio);
  if (!audio.paused) audio.pause();
  if (listener) {
    listener.wantsPlay = false;
    if (listener.seek(position, false)) return;
  } else {
    clearPendingPlay(audio);
    audio.faqiehPendingSeek = position;
    watchPendingPlay(audio, false);
  }
  if (audio.readyState >= 1) audio.currentTime = position;
}

export class Listening {
  constructor(player, id, {confirm,now = () => performance.now()}) {
    this.audio = player;
    listeners.set(player, this);
    player.faqiehListening = true;
    this.source = player.querySelector('source') || player.ownerDocument.createElement('source');
    this.version = recordingVersion(player);
    this.id = id;
    this.now = now;
    this.confirm = confirm;
    this.wantsPlay = !player.paused;
    this.retryAt = 0;
    // Both the live page and the saved reader can seek before the first
    // library status arrives. A failed range may never emit seeked.
    this.sought = player.faqiehPendingSeek != null;
    this.position = usableClock(player) ? player.currentTime : player.faqiehPendingSeek ?? 0;
    const interruptedAt = player.faqiehInterruptedAt;
    let pausedByError = player.faqiehPendingPause;
    clearPendingPlay(player);
    if (interruptedAt != null && player.error?.code === 2) {
      this.wantsPlay = true;
      this.automaticPause = player.paused;
      this.waitForPlayback(performance.now() - interruptedAt);
    }
    this.controller = new AbortController();
    const on = (name, fn) => player.addEventListener(name, fn, {signal:this.controller.signal});
    on('faqieh:audio-deactivate', () => {
      // A reloading audio element is already paused, so switching to Video
      // may not emit a pause event. Withdraw even an in-flight play intent.
      pausedByError = null;
      this.wantsPlay = false;
      this.clearStop();
    });
    on('faqieh:audio-seek', event => {
      const {time, play, initial} = event.detail;
      if (this.seek(time, play, initial)) event.preventDefault();
    });
    on('play', () => {
      // A failed range while already paused emits no automatic pause.
      // The next Play starts a new attempt whose Pause must be honored.
      pausedByError = null;
      this.wantsPlay = true;
      // A fresh Play after WebKit drains the failed range has its own
      // deadline. replace() clears this flag before it retries playback.
      if (this.automaticPause && this.stop) {
        this.clearStop();
        this.waitForPlayback();
      } else if (this.replacing && !this.stop) this.waitForPlayback();
      else if (this.expired || this.failed()) this.interrupted();
    });
    // WebKit can fail a <source> before metadata without setting audio.error.
    this.source.addEventListener('error', () => {
      this.lost = true;
      if (!this.wantsPlay) this.expired = true;
      this.interrupted();
    }, {signal:this.controller.signal});
    on('playing', () => {
      // A range request may fail again just after "playing". Keep both
      // the backoff and the original deadline until playback makes progress.
      if (!this.failed() && !this.retryAt) this.clearStop();
    });
    // A native scrub can fail before seeked or even waiting is delivered.
    for (const name of ['seeking','seeked']) on(name, () => {
      this.seeking = name === 'seeking';
      if (!usableClock(player) || this.replacing) return;
      this.sought = true;
      this.position = player.currentTime;
      if (this.stop) this.retryStart = this.position;
    });
    on('timeupdate', () => {
      if (!usableClock(player) || this.replacing || this.expired || player.seeking || this.seeking) return;
      // WebKit may resume after a seek without firing another playing event.
      if (this.stop && !player.paused && player.currentTime > this.position) {
        this.position = player.currentTime;
        if (!this.retryAt || (this.now() >= this.retryAt && player.currentTime - this.retryStart >= 1)) this.clearStop();
      }
      if (!this.stop) this.position = player.currentTime;
    });
    on('pause', () => {
      if (!player.paused && !player.error) return;
      // WebKit can leave ended set through a later manual Play and Pause.
      // Only the automatic pause from the original failure is exempt.
      const automatic = pausedByError?.();
      pausedByError = null;
      if (automatic) {
        this.automaticPause = true;
        return;
      }
      this.wantsPlay = false;
      this.clearStop();
      // Give the live player's pause listener the current clock for its
      // progress save before load() resets the element.
      if (!this.replacing && this.saved && !this.disk) setTimeout(() => {
        if (player.paused && !player.ended && this.saved && !this.disk && !this.wantsPlay) this.replace(false);
      }, 0);
    });
    on('ended', () => {
      // WebKit drains buffered audio after a network error, then jumps to duration.
      if (this.failed() || (!player.paused && !player.ended)) return;
      this.wantsPlay = false;
      this.clearStop();
    });
    on('waiting', () => this.interrupted());
    on('error', () => {
      pausedByError = this.wantsPlay ? networkPause(player) : null;
      this.interrupted();
    });
  }

  disconnect() {
    listeners.delete(this.audio);
    delete this.audio.faqiehListening;
    this.controller.abort();
    cancelSeek(this.audio);
    this.clearStop();
    this.wantsPlay = false;
  }

  failed() {
    return this.audio.error || this.audio.networkState === 3; // NETWORK_NO_SOURCE
  }

  needsReload() {
    // The child source can have failed while the element still reports
    // NETWORK_LOADING. Recheck only on a new seek or a connection change.
    return this.expired || this.failed() || (this.lost && this.audio.readyState === 0);
  }

  clearStop() {
    this.automaticPause = false;
    this.retryAt = 0;
    this.stop = null;
    clearTimeout(this.deadline);
  }

  // A failed element can silently ignore currentTime. Hand a passage to the
  // replacement source instead, even if it is already waiting for metadata.
  seek(time, play, initial = false) {
    delete this.audio.faqiehPendingSeek;
    this.position = time;
    this.sought = true;
    if (this.stop) this.retryStart = time;
    // Applying a deep link on loadedmetadata must not change a pending
    // manual Play or extend an existing retry window.
    if (initial && this.replacing) return true;
    // A new passage also renews the deadline while the old range is
    // waiting, before the browser knows whether it has failed.
    const reload = this.replacing || this.needsReload();
    if (!reload && (!this.stop || initial)) return false;
    this.wantsPlay = play;
    this.clearStop();
    if (play) this.waitForPlayback();
    else if (reload && (this.saved || (this.state?.online && !this.state.metered))) this.replace(false);
    return reload || this.replacing;
  }

  interrupted() {
    if (!this.wantsPlay || this.replacing || (this.audio.ended && !this.failed())) return;
    // A seek may have fired waiting before the range request failed.
    if (this.stop) return this.resume();
    if (!this.expired && usableClock(this.audio)) this.position = this.audio.currentTime;
    this.waitForPlayback();
  }

  waitForPlayback(elapsed = 0) {
    this.stop = {at:this.now() - elapsed};
    this.deadline = setTimeout(() => this.expire(), Math.max(0, resumeWindow + 1 - elapsed));
    this.resume();
  }

  overdue() {
    return this.stop && this.now() - this.stop.at > resumeWindow;
  }

  expire() {
    if (!this.stop) return;
    // A replacement already loading can still restore the position paused.
    if (!this.replacing) cancelSeek(this.audio);
    this.expired = true;
    this.wantsPlay = false;
    if (!this.audio.paused) this.audio.pause();
    this.clearStop();
  }

  update(next) {
    const reconnected = this.state?.online === false && next.online && !next.metered;
    const card = next.cards[this.id];
    // An empty version pins a legacy download. No source on a video-only
    // page must never match a previous recording of the same media.
    const saved = Boolean(card?.saved_at && this.version === (card.audio_version ?? ''));
    if (this.disk == null) this.disk = saved;
    const reattached = saved && !this.saved;
    this.lost ||= this.disk ? !saved : next.online === false;
    this.saved = saved;
    this.state = next;
    if (next.manual && !this.disk && !saved) {
      this.wantsPlay = false;
      this.clearStop();
      cancelSeek(this.audio);
      this.audio.pause();
      return;
    }
    if (this.overdue()) this.expire();
    if (this.stop) this.resume();
    else if (this.wantsPlay && (this.failed() || (this.lost && this.audio.readyState < 2 && !this.audio.paused))) this.interrupted();
    else if (this.audio.paused && !this.replacing && ((!this.disk && saved) || ((reattached || reconnected) && this.needsReload()))) {
      this.replace(false);
    }
  }

  async resume() {
    if (!this.stop || !this.state || !this.wantsPlay || this.confirming || this.replacing) return;
    if (this.overdue()) return this.expire();
    if ((!this.saved && !this.state.online) || this.now() < this.retryAt) return;
    if (this.disk && !this.saved && this.state.metered) {
      this.confirming = true;
      const accepted = await this.confirm(this.id).catch(() => false);
      this.confirming = false;
      if (!accepted) return this.expire();
      if (!this.wantsPlay || !this.stop || !this.state.online) return;
      if (this.overdue()) return this.expire();
    }
    if (this.failed() || this.disk !== this.saved || this.lost || this.expired) this.replace(true);
  }

  async replace(play) {
    if (this.replacing || this.controller.signal.aborted) return;
    const a = this.audio;
    // A newly available download can wait until the next real pause.
    // A passage leaving the end is paused only while it seeks.
    if (!play && pending.get(a)?.target != null) return;
    // During a paused scrub WebKit can briefly expose the previous clock.
    // Let the next poll switch to disk once the reader has corrected it.
    if (!play && a.faqiehPausedScrub && !this.needsReload()) return;
    const command = {seeking:false, play:false};
    if (!this.stop && !this.expired && usableClock(a)) this.position = a.currentTime;
    const rate = a.playbackRate;
    cancelSeek(a);
    this.replacing = true;
    this.automaticPause = false;
    this.seeking = false;
    this.disk = this.saved;
    this.lost = false;
    if (play) {
      this.retryAt = this.now() + 2000;
      this.retryStart = this.position;
    } else this.clearStop();
    try {
      a.dataset.desktopReload = '';
      a.defaultPlaybackRate = rate;
      const version = this.version != null ? '&v=' + encodeURIComponent(this.version) : '';
      // A failed direct src leaves WebKit rejecting Play without an event.
      // A child source keeps the controls usable even after a 503.
      this.source.src = '/_desktop/audio/' + this.id + '?source=' + (this.disk ? 'disk' : 'stream') + version;
      if (!this.source.parentNode) a.append(this.source);
      a.removeAttribute('src');
      a.load();
      // A pause or an expired Play can still restore the requested position.
      if (a.readyState < 1 && !await waitForMedia(a, {cancelOnPause:false})) {
        this.lost = true;
        return;
      }
      if (this.controller.signal.aborted || a.isConnected === false) return;
      if (this.overdue()) this.expire();
      // The live player may have applied a pending deep link on loadedmetadata.
      // Its progress recorder must also recognize the events from restoring
      // this clock, even if another account signed in while the file opened.
      a.faqiehPlaybackCommand = command;
      if (this.position > 0 || this.sought) {
        a.currentTime = this.position;
        command.seeking = a.seeking;
      } else if (usableClock(a)) this.position = a.currentTime;
      a.playbackRate = rate;
      this.expired = false;
    } catch {
      this.lost = true;
      return;
    } finally {
      delete a.dataset.desktopReload;
      this.replacing = false;
    }
    if (this.wantsPlay) {
      command.play = a.paused;
      a.play().catch(() => {
        command.play = false;
        this.interrupted();
      });
    }
  }
}

export function installPlayback({ask,send,text}) {
  let listening;
  async function confirm(id) {
    const accepted = await ask(text('الاتصال محدود. هل تريد متابعة الاستماع عبر الإنترنت؟','Metered connection. Continue listening online?'),text('متابعة','Continue'));
    if (accepted) await send('stream', {id});
    return accepted;
  }
  function detach() {
    if (!listening) cancelSeek(document.querySelector("audio"));
    listening?.disconnect();
    listening = null;
  }
  function currentPlayer() {
    const player = document.querySelector('[data-study] audio, [data-media-player-target="audioElement"]');
    const id = player?.closest?.('[data-media-show]')?.dataset?.mediaShow ?? location.pathname.match(/\/media\/(\d+)/)?.[1];
    const source = player?.querySelector('source');
    const url = selectedSource(player);
    if (listening) {
      const version = url && new URL(url, location.href).searchParams.get('v');
      if (listening.audio !== player || listening.id !== id || !url || version !== listening.version ||
          (source && source !== listening.source)) detach();
    }
    return {player, id, url};
  }
  function watchRestoredPlayer() {
    const {player, id, url} = currentPlayer();
    if (!listening && id && url) watchPendingPlay(player);
  }
  window.addEventListener('pagehide', detach);
  window.addEventListener('pageshow', event => {
    if (event.persisted) watchRestoredPlayer();
  });
  // A morph can leave the same Stimulus controller and audio element in
  // place. Keep listening across it, including while the next poll waits.
  document.addEventListener('turbo:before-render', event => {
    if (event.detail?.renderMethod !== 'morph') detach();
  });
  document.addEventListener('turbo:render', event => {
    if (event.detail?.renderMethod === 'morph') watchRestoredPlayer();
  });
  return next => {
    const {player, id, url} = currentPlayer();
    if (!player || !id) return;
    if (url) {
      listening ||= new Listening(player, id, {confirm});
      listening.update(next);
    }
    // A refresh can load a download into the hidden audio element while
    // Video is still on an older timeline. Only offer a matching handoff.
    const audioVersion = listening?.version;
    const saved = Boolean(listening?.saved && audioVersion && audioVersion === activeRecording(livePlayback(), player));
    // Video-only pages still need the manual offline pause.
    document.dispatchEvent(new CustomEvent('faqieh:playback', {detail:{
      online:next.online, manual:next.manual, saved, audioVersion, accountVersion:next.accountVersion
    }}));
  };
}
