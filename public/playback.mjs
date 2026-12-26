const pending = new WeakMap();
const listeners = new WeakMap();

function usableClock(audio) {
  return audio && !audio.error && audio.networkState !== 3 && audio.readyState !== 0 &&
    !audio.ended && Number.isFinite(audio.currentTime) && !(audio.currentTime >= audio.duration);
}

// Both Video buttons and the guest study link need the same position. During
// a reload WebKit may report zero or the full duration instead of that time.
export function playbackURL(audio, href) {
  const url = new URL(href);
  const listener = listeners.get(audio);
  const source = audio?.querySelector('source')?.src || audio?.src;
  const version = listener?.version ?? (source && new URL(source).searchParams.get('v')) ?? '';
  const position = !listener?.replacing && usableClock(audio)
    ? audio.currentTime : listener?.stop?.position ?? listener?.position;
  if (position > 0 && Number.isFinite(position) && !(position >= audio.duration)) {
    url.searchParams.set('t', position);
  } else if (url.searchParams.has('v') && url.searchParams.get('v') !== version) {
    // A stale deep link was rejected by the reader. Never relabel its time.
    return url;
  }
  // With no usable position, leave the original time or the account resume intact.
  url.searchParams.set('v', version);
  return url;
}

export function cancelSeek(audio) {
  pending.get(audio)?.abort();
}

function metadata(audio) {
  return new Promise(resolve => {
    const controller = new AbortController();
    pending.set(audio, controller);
    const {signal} = controller;
    signal.addEventListener('abort', () => {
      pending.delete(audio);
      resolve(false);
    }, {once:true});
    audio.addEventListener('loadedmetadata', () => {
      resolve(true);
      controller.abort();
    }, {signal});
    for (const name of ['error', 'pause']) {
      audio.addEventListener(name, () => controller.abort(), {signal, capture:true});
    }
  });
}

export async function playAt(audio, position) {
  if (!Number.isFinite(position) || position < 0) return;
  cancelSeek(audio);
  // WebKitGTK can defer metadata until Play. A local seek needs that metadata
  // before it can start playback at the selected passage.
  if (!audio.readyState && audio.preload === 'metadata' && audio.closest('[data-study]')) {
    audio.preload = 'auto';
    audio.load();
  }
  if (audio.readyState < 1 && !await metadata(audio)) return;
  if (audio.isConnected === false) return;
  audio.currentTime = position;
  return audio.play();
}

export class Listening {
  constructor(player, id, {confirm,now = () => performance.now()}) {
    this.audio = player;
    listeners.set(player, this);
    this.source = player.querySelector('source') || player.ownerDocument.createElement('source');
    const url = this.source.src || player.src;
    this.version = url ? new URL(url).searchParams.get('v') : null;
    this.id = id;
    this.now = now;
    this.confirm = confirm;
    this.wantsPlay = !player.paused;
    this.retryAt = 0;
    this.position = usableClock(player) ? player.currentTime : 0;
    this.controller = new AbortController();
    const on = (name, fn) => player.addEventListener(name, fn, {signal:this.controller.signal});
    on('play', () => {
      this.wantsPlay = true;
      if (this.expired || this.failed()) this.interrupted();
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
    on('seeking', () => { this.seeking = true; });
    on('seeked', () => {
      this.seeking = false;
      if (this.stop && !this.failed()) this.stop.position = this.retryStart = player.currentTime;
    });
    on('timeupdate', () => {
      if (!usableClock(player) || this.replacing || player.seeking || this.seeking) return;
      // WebKit may resume after a seek without firing another playing event.
      if (this.stop && !player.paused && player.currentTime > this.stop.position) {
        this.stop.position = player.currentTime;
        if (!this.retryAt || (this.now() >= this.retryAt && player.currentTime - this.retryStart >= 1)) this.clearStop();
      }
      if (!this.stop) this.position = player.currentTime;
    });
    on('pause', () => {
      if (this.failed() && player.ended) return;
      this.wantsPlay = false;
      this.clearStop();
      if (!this.replacing && this.saved && !this.disk && !player.ended) this.replace(false);
    });
    on('ended', () => {
      // WebKit drains buffered audio after a network error, then jumps to duration.
      if (this.failed()) return;
      this.wantsPlay = false;
      this.clearStop();
    });
    for (const name of ['waiting','error']) on(name, () => this.interrupted());
  }

  disconnect() {
    listeners.delete(this.audio);
    this.controller.abort();
    cancelSeek(this.audio);
    this.clearStop();
    this.wantsPlay = false;
  }

  failed() {
    return this.audio.error || this.audio.networkState === 3; // NETWORK_NO_SOURCE
  }

  clearStop() {
    this.retryAt = 0;
    this.stop = null;
    clearTimeout(this.deadline);
  }

  interrupted() {
    if (!this.wantsPlay || this.replacing || (this.audio.ended && !this.failed())) return;
    // A seek may have fired waiting before the range request failed.
    if (this.stop) return this.resume();
    const position = this.expired || this.audio.ended ? this.position : this.audio.currentTime || this.position;
    this.stop = {at:this.now(), position};
    this.deadline = setTimeout(() => this.expire(), 30001);
    this.resume();
  }

  expire() {
    if (!this.stop) return;
    this.position = this.stop.position;
    cancelSeek(this.audio);
    this.expired = true;
    this.wantsPlay = false;
    this.audio.pause();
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
    if (this.stop) this.resume();
    else if (this.wantsPlay && (this.failed() || (this.lost && this.audio.readyState < 2 && !this.audio.paused))) this.interrupted();
    else if (this.audio.paused && !this.replacing && ((!this.disk && saved) || (this.expired && (reattached || reconnected)))) {
      this.replace(false);
    }
  }

  async resume() {
    if (!this.stop || !this.state || !this.wantsPlay || this.confirming || this.replacing) return;
    if (this.now() - this.stop.at > 30000) return this.expire();
    if ((!this.saved && !this.state.online) || this.now() < this.retryAt) return;
    if (this.disk && !this.saved && this.state.metered) {
      this.confirming = true;
      const accepted = await this.confirm(this.id).catch(() => false);
      this.confirming = false;
      if (!accepted) return this.expire();
      if (!this.wantsPlay || !this.stop || !this.state.online) return;
      if (this.now() - this.stop.at > 30000) return this.expire();
    }
    if (this.failed() || this.disk !== this.saved || this.lost || this.expired) this.replace(true);
  }

  async replace(play) {
    if (this.replacing || this.controller.signal.aborted) return;
    const a = this.audio;
    const position = this.stop?.position ?? (this.expired || !usableClock(a) ? this.position : a.currentTime);
    const rate = a.playbackRate;
    cancelSeek(a);
    this.replacing = true;
    this.seeking = false;
    this.position = position;
    this.disk = this.saved;
    this.lost = false;
    if (play) {
      this.retryAt = this.now() + 2000;
      this.retryStart = position;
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
      if (a.readyState < 1 && !await metadata(a)) {
        this.lost = true;
        return;
      }
      if (this.controller.signal.aborted || a.isConnected === false) return;
      if (this.stop && this.now() - this.stop.at > 30000) return this.expire();
      // The live player may have applied a pending deep link on loadedmetadata.
      if (position > 0) a.currentTime = position;
      this.position = a.currentTime;
      a.playbackRate = rate;
      this.expired = false;
    } catch {
      this.lost = true;
      return;
    } finally {
      delete a.dataset.desktopReload;
      this.replacing = false;
    }
    if (play && this.wantsPlay) a.play().catch(() => this.interrupted());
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
  window.addEventListener('pagehide', detach);
  document.addEventListener('turbo:before-render', detach);
  return next => {
    const player = document.querySelector('[data-study] audio, [data-media-player-target="audioElement"]');
    const id = location.pathname.match(/\/media\/(\d+)/)?.[1];
    const hasSource = player?.src || player?.querySelector('source')?.src;
    if (listening && (listening.audio !== player || listening.id !== id || !hasSource)) detach();
    if (!player || !id) return;
    if (hasSource) {
      listening ||= new Listening(player, id, {confirm});
      listening.update(next);
    }
    // Video-only pages still need the manual offline pause.
    document.dispatchEvent(new CustomEvent('faqieh:playback', {detail:{
      online:next.online, manual:next.manual, saved:listening?.saved ?? false
    }}));
  };
}
