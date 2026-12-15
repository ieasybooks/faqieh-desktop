const pending = new WeakMap();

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
      audio.addEventListener(name, () => controller.abort(), {signal});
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
    this.id = id;
    this.now = now;
    this.confirm = confirm;
    this.wantsPlay = !player.paused;
    this.retryAt = 0;
    this.position = player.currentTime;
    this.controller = new AbortController();
    const on = (name, fn) => player.addEventListener(name, fn, {signal:this.controller.signal});
    on('play', () => {
      this.wantsPlay = true;
      if (this.expired || player.error) {
        this.retryAt = 0;
        this.interrupted();
      }
    });
    on('playing', () => {
      this.retryAt = 0;
      this.clearStop();
    });
    on('timeupdate', () => {
      if (player.readyState && !this.replacing && !this.stop && !player.error) this.position = player.currentTime;
    });
    on('pause', () => {
      if (player.error) return;
      this.wantsPlay = false;
      this.clearStop();
      if (!this.replacing && this.saved && !this.disk && !player.ended) this.replace(false);
    });
    on('ended', () => {
      this.wantsPlay = false;
      this.clearStop();
    });
    for (const name of ['waiting','error']) on(name, () => this.interrupted());
  }

  disconnect() {
    this.controller.abort();
    cancelSeek(this.audio);
    this.clearStop();
    this.wantsPlay = false;
  }

  clearStop() {
    this.stop = null;
    clearTimeout(this.deadline);
  }

  interrupted() {
    if (!this.wantsPlay || this.replacing || this.stop || this.audio.ended) return;
    this.stop = {at:this.now(), position:this.expired ? this.position : this.audio.currentTime || this.position};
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
    const saved = Boolean(next.cards[this.id]?.saved_at);
    if (this.disk == null) this.disk = saved;
    this.lost ||= this.disk ? !saved : !next.online;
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
    else if (this.lost && this.wantsPlay && this.audio.readyState < 3 && !this.audio.paused) this.interrupted();
    else if (this.audio.paused && !this.replacing && ((!this.disk && saved) || (this.expired && (saved || next.online && !next.metered)))) {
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
    if (this.audio.error || this.disk !== this.saved || this.lost || this.expired) this.replace(true);
  }

  async replace(play) {
    if (this.replacing || this.controller.signal.aborted) return;
    const a = this.audio;
    const position = this.stop?.position ?? (this.expired ? this.position : a.currentTime);
    const rate = a.playbackRate;
    cancelSeek(a);
    this.replacing = true;
    this.position = position;
    this.disk = this.saved;
    this.expired = false;
    this.lost = false;
    if (play) this.retryAt = this.now() + 2000;
    else this.clearStop();
    try {
      a.defaultPlaybackRate = rate;
      a.src = '/_desktop/audio/' + this.id + '?source=' + (this.disk ? 'disk' : 'stream');
      if (a.readyState < 1 && !await metadata(a)) {
        this.lost = true;
        return;
      }
      if (this.controller.signal.aborted || a.isConnected === false) return;
      if (this.stop && this.now() - this.stop.at > 30000) return this.expire();
      a.currentTime = position;
      a.playbackRate = rate;
    } catch {
      this.lost = true;
      return;
    } finally {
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
    if (listening && (listening.audio !== player || listening.id !== id)) detach();
    if (!player || !id) return;
    listening ||= new Listening(player, id, {confirm});
    listening.update(next);
    document.dispatchEvent(new CustomEvent('faqieh:playback', {detail:{
      online:next.online, manual:next.manual, saved:listening.saved
    }}));
  };
}
