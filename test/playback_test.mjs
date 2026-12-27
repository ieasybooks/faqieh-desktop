import assert from 'node:assert/strict';
import test from 'node:test';
import {Listening, cancelSeek, installPlayback, playAt, playbackURL, stopPreviewAt, watchPendingPlay} from '../public/playback.mjs';

class Player extends EventTarget {
  dataset = {};
  paused = false;
  currentTime = 1450;
  playbackRate = 1.5;
  readyState = 4;
  plays = 0;
  ownerDocument = {createElement: () => new EventTarget()};
  querySelector() { return this.child; }
  append(child) {
    this.child = child;
    child.parentNode = this;
  }
  removeAttribute(name) { if (name === 'src') this.source = undefined; }
  load() { this.src = this.child.src; }
  set src(value) {
    this.source = value;
    if (!this.delay) return;
    this.readyState = 0;
    this.paused = true;
    this.playbackRate = this.defaultPlaybackRate || 1;
    this.error = null;
    let time = 0;
    Object.defineProperty(this, 'currentTime', {
      configurable: true,
      get: () => time,
      set: value => {
        if (!this.readyState) throw new DOMException('No metadata', 'InvalidStateError');
        time = value;
      }
    });
  }
  get src() { return this.source; }
  metadata() {
    this.readyState = 1;
    this.dispatchEvent(new Event('loadedmetadata'));
  }
  pause() {
    this.paused = true;
    this.dispatchEvent(new Event('pause'));
  }
  async play() {
    this.plays++;
    this.paused = false;
    this.dispatchEvent(new Event('play'));
  }
}

function setup({saved = false, confirm = async () => true} = {}) {
  const audio = new Player();
  audio.append(Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/5?v=one'}));
  let now = 0;
  const listening = new Listening(audio, 5, {confirm, now:() => now});
  const update = (online, onDisk, options = {}) => {
    listening.update({online, cards:onDisk ? {5:{saved_at:1, audio_version:"one"}} : {}, ...options});
  };
  update(true, saved);
  const tick = seconds => now += seconds*1000;
  const stop = () => audio.dispatchEvent(new Event('waiting'));
  return {audio, listening, tick, update, stop};
}

for (const saved of [true, false]) {
  for (const seconds of [25, 31]) {
    test('resume after ' + seconds + 's without ' + (saved ? 'drive' : 'network'), () => {
      const {audio,listening,update,tick,stop} = setup({saved});
      if (saved) update(false, true);
      update(false, false);
      tick(10);
      assert.equal(audio.paused,false);
      stop();
      tick(seconds);
      update(!saved, saved);
      assert.equal(audio.plays, seconds === 25 ? 1 : 0);
      assert.equal(audio.currentTime, 1450);
      assert.equal(audio.playbackRate, 1.5);
      assert.equal(audio.paused, seconds === 31);
      listening.disconnect();
    });
  }
}

test('WebKit playback advancing after a seek cancels the stall timeout without a second playing event', () => {
  const {audio,listening,tick,update,stop} = setup({saved:true});
  audio.dispatchEvent(new Event('playing'));
  audio.readyState = 2;
  audio.seeking = true;
  stop();
  audio.currentTime = 150;
  audio.dispatchEvent(new Event('timeupdate'));
  audio.seeking = false;
  audio.dispatchEvent(new Event('seeked'));
  for (let i = 1; i <= 35; i++) {
    tick(1);
    audio.currentTime++;
    audio.dispatchEvent(new Event('timeupdate'));
    update(false, true);
    assert.equal(audio.paused, false);
    assert.equal(audio.currentTime, 150 + i);
  }
  assert.equal(audio.src, undefined);
  listening.disconnect();
});

test('a completed seek without playback progress still times out', () => {
  const {audio,listening,tick,update,stop} = setup({saved:true});
  stop();
  audio.dispatchEvent(new Event('seeking'));
  audio.currentTime += 30;
  audio.dispatchEvent(new Event('timeupdate'));
  audio.dispatchEvent(new Event('seeked'));
  audio.dispatchEvent(new Event('timeupdate'));
  tick(31);
  update(false, true);
  assert.equal(audio.paused, true);
  listening.disconnect();
});

test('a failed range request keeps the new passage through a stall, expiry and reconnect', async () => {
  for (const local of [true, false]) {
    for (const expire of [true, false]) {
      const {audio, listening, tick, update, stop} = setup({saved:local});
      try {
        audio.currentTime = 42;
        update(false, false);
        stop();
        if (local) await playAt(audio, 90);
        else {
          const seek = new CustomEvent('faqieh:audio-seek', {cancelable:true, detail:{time:90, play:true}});
          if (audio.dispatchEvent(seek)) audio.currentTime = 90;
        }
        audio.dispatchEvent(new Event('seeking'));
        audio.error = {code:2};
        audio.dispatchEvent(new Event('error'));
        const urlTime = () => playbackURL(audio, 'http://localhost/en/media/5').searchParams.get('t');
        assert.equal(urlTime(), '90');
        if (expire) {
          tick(31);
          update(false, false);
          assert.equal(urlTime(), '90');
        }
        audio.delay = true;
        update(!local, local);
        audio.metadata();
        await Promise.resolve();
        assert.equal(audio.currentTime, 90);
        assert.equal(audio.paused, expire);
      } finally {
        listening.disconnect();
      }
    }
  }
});

test('a fresh seek during metadata recovery has its own thirty-second deadline', async () => {
  for (const seconds of [25,35]) {
    const {audio, listening, update, tick, stop} = setup();
    try {
      audio.delay = true;
      update(false,false);
      stop();
      tick(20);
      update(true,false);
      await playAt(audio,90);
      tick(seconds);
      audio.metadata();
      await Promise.resolve();
      assert.equal(audio.paused, seconds > 30);
      assert.equal(playbackURL(audio, 'http://localhost/en/media/5').searchParams.get('t'), '90');
    } finally {
      listening.disconnect();
    }
  }
});

test('expiry during a pending reload still restores the passage paused when metadata arrives', async () => {
  const {audio, listening, update, stop} = setup();
  try {
    audio.delay = true;
    update(false,false);
    stop();
    update(true,false);
    await playAt(audio,90);
    listening.expire();
    audio.metadata();
    await Promise.resolve();
    assert.equal(audio.currentTime, 90);
    assert.equal(audio.paused, true);
    assert.equal(audio.plays, 0);
  } finally {
    listening.disconnect();
  }
});

test('a deferred timeout at reconnect restores metadata without autoplay', async () => {
  const {audio, listening, update, tick, stop} = setup();
  try {
    audio.delay = true;
    update(false,false);
    stop();
    audio.error = {code:2};
    tick(35);
    update(true,false);
    assert.equal(listening.replacing, true);
    audio.metadata();
    await Promise.resolve();
    assert.equal(audio.paused, true);
    assert.equal(audio.currentTime, 1450);
  } finally {
    listening.disconnect();
  }
});

test('WebKit playing buffered audio at HAVE_CURRENT_DATA survives an outage', () => {
  const {audio,listening,update} = setup();
  audio.readyState = 2;
  update(false,false);
  update(true,false);
  assert.equal(audio.src, undefined);
  assert.equal(audio.plays, 0);
  listening.disconnect();
});

test('a replacement stream never switches to a different saved recording on pause', () => {
  const audio = new Player();
  audio.append(Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/5?v=new'}));
  const listening = new Listening(audio, 5, {});
  listening.update({online:true, cards:{5:{saved_at:1, audio_version:'old'}}});
  audio.pause();
  assert.equal(audio.src, undefined);
  listening.update({online:true, cards:{5:{saved_at:1, audio_version:'new'}}});
  assert.match(audio.src, /source=disk&v=new/);
  listening.disconnect();
});

test('an unversioned saved recording cannot retry with the current online source', async () => {
  const audio = new Player();
  audio.append(Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/5?v='}));
  const listening = new Listening(audio, 5, {});
  listening.update({online:true, cards:{5:{saved_at:1}}});
  assert.equal(listening.saved, true);
  listening.update({online:true, cards:{5:{saved_at:1, audio_version:'new'}}});
  assert.equal(listening.saved, false);
  await listening.replace(true);
  assert.match(audio.src, /source=stream&v=$/);
  listening.disconnect();
});

test('user pause and leaving the page both cancel automatic resume', () => {
  for (const leave of [false,true]) {
    const {audio,listening,update,tick,stop} = setup();
    update(false, false);
    stop();
    tick(3);
    if (leave) listening.disconnect();
    else audio.pause();
    update(true, false);
    assert.equal(audio.plays, 0);
    listening.disconnect();
  }
});

test('switch a stream after the pause save, keep a downloaded player untouched offline', async () => {
  const {audio,listening,update} = setup();
  update(true,true);
  assert.equal(audio.src, undefined);
  let savedAt;
  audio.addEventListener('pause', () => { if (!audio.src) savedAt = audio.currentTime; });
  audio.pause();
  await new Promise(resolve => setTimeout(resolve, 0));
  assert.equal(savedAt,1450);
  assert.match(audio.src, /source=disk/);
  assert.equal(audio.paused,true);
  assert.equal(audio.currentTime,1450);
  update(false,true);
  assert.equal(audio.plays, 0);
  listening.disconnect();
});

test('metered drive fallback waits for permission and honors a refusal', async () => {
  let decide;
  const {audio,listening,update,stop} = setup({saved:true,confirm:() => new Promise(r => decide=r)});
  update(true,false,{metered:true});
  stop();
  assert.equal(audio.src,undefined);
  decide(false);
  await new Promise(resolve=>setImmediate(resolve));
  update(true,false,{metered:true});
  assert.equal(audio.src,undefined);
  assert.equal(audio.paused,true);
  listening.disconnect();
});

test('a failed child source is retried on play even when WebKit sets no audio error', () => {
  for (const before of [true, false]) {
    const audio = new Player();
    const source = Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/5?v=one'});
    audio.append(source);
    audio.paused = true;
    audio.networkState = before ? 3 : 2;
    const listening = new Listening(audio, 5, {});
    listening.update({online:true, cards:{}});
    assert.equal(audio.src, undefined);
    audio.play();
    if (!before) source.dispatchEvent(new Event('error'));
    assert.match(audio.src, /source=stream&v=one/);
    assert.equal(audio.plays, 2);
    listening.disconnect();
  }
});

test('brief playing events after a truncated range preserve retry delay and deadline', () => {
  const {audio,listening,update,tick,stop} = setup();
  audio.error = {code:2};
  stop();
  for (let i=0;i<61;i++) {
    audio.error = null;
    audio.dispatchEvent(new Event('playing'));
    audio.currentTime += 0.1;
    audio.dispatchEvent(new Event('timeupdate'));
    audio.error = {code:2};
    tick(0.5);
    audio.dispatchEvent(new Event('error'));
    update(true,false);
  }
  assert.ok(audio.plays <= 16, audio.plays);
  assert.equal(audio.paused, true);
  listening.disconnect();
});

test('slow range retries making only a fraction of a second of progress still expire', () => {
  const {audio,listening,update,tick,stop} = setup();
  audio.error = {code:2};
  stop();
  for (let i=0;i<11;i++) {
    tick(3);
    audio.error = null;
    audio.dispatchEvent(new Event('playing'));
    audio.currentTime += 0.1;
    audio.dispatchEvent(new Event('timeupdate'));
    audio.error = {code:2};
    audio.dispatchEvent(new Event('error'));
    update(true,false);
  }
  assert.equal(audio.paused, true);
  listening.disconnect();
});

test('repeated media errors cannot extend the original deadline', () => {
  const {audio,listening,update,tick,stop} = setup();
  audio.error = {code:2};
  stop();
  for (let i=0;i<6;i++) {
    tick(5.5);
    audio.dispatchEvent(new Event('error'));
    update(true,false);
  }
  assert.equal(audio.paused,true);
  assert.equal(audio.plays,6);
  listening.disconnect();
});

test('the most recent transcript jump wins while the file is opening', async () => {
  const audio = new Player();
  audio.delay = true;
  audio.src = 'new';
  const first = playAt(audio, 56);
  const second = playAt(audio, 130);
  assert.equal(audio.plays, 0);
  audio.metadata();
  await Promise.all([first, second]);
  assert.equal(audio.currentTime, 130);
  assert.equal(audio.plays, 1);
});

function endedPlayer() {
  const audio = Object.assign(new Player(), {paused:true, duration:44.978, currentTime:44.978});
  audio.append(Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/5?v=one'}));
  let time = audio.currentTime;
  Object.defineProperties(audio, {
    ended: {get: () => time === audio.duration},
    currentTime: {configurable:true, get: () => time, set: value => { time = value; audio.seeking = true; }}
  });
  return audio;
}

function listenOffline(audio) {
  const listening = new Listening(audio, 5, {});
  listening.update({online:false, cards:{}});
  return listening;
}

test('a passage selected at the end of a recording starts only after its own seek finishes', async () => {
  const audio = endedPlayer();
  const pending = playAt(audio, 9);
  assert.equal(audio.currentTime, 9);
  assert.equal(audio.plays, 0);
  audio.dispatchEvent(new Event('seeked')); // still seeking, from the opening timestamp
  await Promise.resolve();
  assert.equal(audio.plays, 0);
  audio.seeking = false;
  audio.dispatchEvent(new Event('seeked'));
  await pending;
  assert.equal(audio.plays, 1);
  assert.equal(audio.currentTime, 9);
});

test('WebKit completing the new seek at the old end gets one retry within the same deadline', async t => {
  t.mock.timers.enable({apis:['setTimeout']});
  for (const result of ['success','stale','timeout']) {
    const audio = endedPlayer();
    const pending = playAt(audio, 9);
    audio.dispatchEvent(new Event('seeking'));
    t.mock.timers.tick(20000);
    audio.currentTime = audio.duration;
    audio.seeking = false;
    audio.dispatchEvent(new Event('seeked'));
    await Promise.resolve();
    assert.equal(audio.currentTime, 9);
    assert.equal(audio.plays, 0);
    if (result === 'stale') audio.currentTime = audio.duration;
    if (result === 'timeout') t.mock.timers.tick(10001);
    audio.seeking = false;
    audio.dispatchEvent(new Event('seeked'));
    await pending;
    assert.equal(audio.plays, result === 'success' ? 1 : 0, result);
  }
});

test('a passage can replace an automatic rewind that is already playing at zero', async () => {
  for (const [scrub, time] of [[false,0], [false,0.01], [true,0], [true,0.01]]) {
    const audio = endedPlayer();
    Object.assign(audio, {paused:false, currentTime:0, seeking:false});
    const pending = playAt(audio, 9);
    audio.dispatchEvent(new Event('seeking'));
    audio.currentTime = time;
    if (scrub) audio.dispatchEvent(new Event('seeking'));
    audio.seeking = false;
    audio.dispatchEvent(new Event('seeked'));
    assert.equal(audio.currentTime, scrub ? time : 9);
    audio.seeking = false;
    audio.dispatchEvent(new Event('seeked'));
    await pending;
    assert.equal(audio.plays, 0);
    assert.equal(audio.paused, false);
  }
});

test('the end pause queued before a passage is selected cannot cancel its play request', async () => {
  const audio = endedPlayer();
  const pending = playAt(audio, 9);
  audio.dispatchEvent(new Event('pause'));
  audio.seeking = false;
  audio.dispatchEvent(new Event('seeked'));
  await pending;
  assert.equal(audio.plays, 1);
  assert.equal(audio.currentTime, 9);
});

test('a passage taking over mid-rewind survives a stale pause, play and seek completion', async () => {
  for (const pauseAtEnd of [true, false]) {
    const audio = endedPlayer();
    Object.assign(audio, {paused:false, currentTime:0, seeking:true});
    const pending = playAt(audio, 9);
    audio.dispatchEvent(new Event('pause')); // already unpaused
    audio.dispatchEvent(new Event('ended'));
    audio.dispatchEvent(new Event('seeking'));
    audio.dispatchEvent(new Event('play'));
    Object.assign(audio, {currentTime:audio.duration, paused:pauseAtEnd, seeking:false});
    if (pauseAtEnd) audio.dispatchEvent(new Event('pause'));
    audio.dispatchEvent(new Event('seeked'));
    assert.equal(audio.currentTime, 9);
    audio.seeking = false;
    audio.dispatchEvent(new Event('seeked'));
    await pending;
    assert.equal(audio.plays, pauseAtEnd ? 1 : 0);
    assert.equal(audio.paused, false);
  }
});

test('only the automatic seek after the repeated end can rewind an in-flight passage', async () => {
  for (const override of ['none','scrub','pause','later scrub']) {
    const audio = endedPlayer();
    Object.assign(audio, {paused:false, currentTime:0, seeking:true});
    const pending = playAt(audio, 9);
    audio.dispatchEvent(new Event('seeking'));
    Object.assign(audio, {currentTime:audio.duration, paused:true, seeking:false});
    audio.dispatchEvent(new Event('pause'));
    audio.dispatchEvent(new Event('ended'));
    Object.assign(audio, {currentTime:0.01, paused:false, seeking:true});
    audio.dispatchEvent(new Event('seeking'));
    audio.dispatchEvent(new Event('play'));
    if (override === 'scrub') {
      audio.currentTime = 0;
      audio.dispatchEvent(new Event('seeking'));
    }
    if (override === 'pause') audio.pause();
    audio.seeking = false;
    audio.dispatchEvent(new Event('seeked'));
    if (override === 'later scrub') {
      audio.currentTime = 0;
      audio.dispatchEvent(new Event('seeking'));
    }
    audio.seeking = false;
    audio.dispatchEvent(new Event('seeked'));
    await pending;
    assert.equal(audio.currentTime, override === 'none' ? 9 : override === 'pause' ? 0.01 : 0, override);
    assert.equal(audio.paused, override === 'pause');
    assert.equal(audio.plays, 0);
  }
});

test('a late ended event at the chosen passage cannot hide a new manual scrub to zero', async () => {
  const audio = endedPlayer();
  Object.assign(audio, {paused:false, currentTime:0, seeking:true});
  const pending = playAt(audio, 9);
  audio.dispatchEvent(new Event('seeking'));
  audio.dispatchEvent(new Event('ended'));
  audio.currentTime = 0;
  audio.dispatchEvent(new Event('seeking'));
  audio.seeking = false;
  audio.dispatchEvent(new Event('seeked'));
  audio.seeking = false;
  audio.dispatchEvent(new Event('seeked'));
  await pending;
  assert.equal(audio.currentTime, 0);
});

test('a repeated end just before the module arrives carries one automatic rewind into the passage', async () => {
  for (const override of ['none', 'pause', 'scrub', 'other seek']) {
    const audio = endedPlayer();
    const pending = playAt(audio, 9, {awaitingRewind:true});
    Object.assign(audio, {currentTime:override === 'other seek' ? 4 : 0.01, paused:false, seeking:true});
    audio.dispatchEvent(new Event('seeking'));
    audio.dispatchEvent(new Event('play'));
    if (override === 'pause') audio.pause();
    if (override === 'scrub') {
      audio.currentTime = 0;
      audio.dispatchEvent(new Event('seeking'));
    }
    const chosen = override === 'none' ? 9 : audio.currentTime;
    audio.seeking = false;
    audio.dispatchEvent(new Event('seeked'));
    audio.seeking = false;
    audio.dispatchEvent(new Event('seeked'));
    await pending;
    assert.equal(audio.currentTime, chosen, override);
    assert.equal(audio.plays, 0);
    assert.equal(audio.paused, override === 'pause');
  }
});

test('a failed range during the automatic rewind still resumes at the selected passage', async () => {
  for (const attached of [true, false]) {
    const audio = endedPlayer();
    Object.assign(audio, {paused:false, currentTime:0.01, seeking:true});
    let listening = attached ? listenOffline(audio) : null;
    try {
      const pending = playAt(audio, 9);
      audio.dispatchEvent(new Event('seeking'));
      Object.assign(audio, {currentTime:audio.duration, paused:true, seeking:false});
      audio.dispatchEvent(new Event('pause'));
      audio.dispatchEvent(new Event('ended'));
      Object.assign(audio, {currentTime:0, paused:false, seeking:true});
      audio.dispatchEvent(new Event('seeking'));
      Object.assign(audio, {error:{code:2}, delay:true, paused:true, seeking:false});
      audio.dispatchEvent(new Event('error'));
      await pending;
      listening ??= listenOffline(audio);
      listening.update({online:true, cards:{}});
      audio.metadata();
      await Promise.resolve();
      assert.equal(audio.paused, false);
      assert.equal(audio.currentTime, 9);
    } finally {
      listening?.disconnect();
    }
  }
});

test('a download completing during a passage seek cannot replace its source while paused', async () => {
  const audio = endedPlayer();
  const listening = new Listening(audio, 5, {});
  try {
    listening.update({online:true, cards:{}});
    const pending = playAt(audio, 9);
    listening.update({online:true, cards:{5:{saved_at:1, audio_version:'one'}}});
    audio.seeking = false;
    audio.dispatchEvent(new Event('seeked'));
    await pending;
    assert.equal(audio.plays, 1);
    assert.equal(audio.currentTime, 9);
    assert.equal(audio.src, undefined);
    audio.pause();
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.match(audio.src, /source=disk/);
  } finally {
    listening.disconnect();
  }
});

test('a finished download waits for a paused native scrub to settle before saving its clock', async () => {
  for (const beforePause of [true, false]) {
    const {audio,listening,update} = setup();
    try {
      if (beforePause) update(true, true);
      audio.faqiehPausedScrub = {retry:true};
      audio.currentTime = 4;
      audio.pause();
      // WebKit can briefly restore the old clock before it sends seeked.
      audio.currentTime = 26.053;
      if (!beforePause) update(true, true);
      await new Promise(resolve => setTimeout(resolve, 0));
      assert.equal(audio.src, undefined);
      audio.currentTime = 4;
      delete audio.faqiehPausedScrub;
      audio.dispatchEvent(new Event('seeked'));
      update(true, true);
      assert.match(audio.src, /source=disk/);
      assert.equal(audio.currentTime, 4);
      assert.equal(audio.paused, true);
      assert.equal(audio.plays, 0);
    } finally {
      listening.disconnect();
    }
  }
});

test('a stale end during an active seek does not suppress later network recovery', async () => {
  for (const attached of [true,false]) {
    const audio = endedPlayer();
    Object.assign(audio, {paused:false, currentTime:0, seeking:true});
    let listening = attached ? listenOffline(audio) : null;
    try {
      const pending = playAt(audio, 9);
      audio.dispatchEvent(new Event('pause'));
      audio.dispatchEvent(new Event('ended'));
      audio.seeking = false;
      audio.dispatchEvent(new Event('seeked'));
      await pending;
      Object.assign(audio, {error:{code:2}, delay:true, paused:true});
      audio.dispatchEvent(new Event('error'));
      listening ??= listenOffline(audio);
      listening.update({online:true, cards:{}});
      audio.metadata();
      await Promise.resolve();
      assert.equal(audio.paused, false);
      assert.equal(audio.currentTime, 9);
    } finally {
      listening?.disconnect();
    }
  }
});

for (const attach of ['before the passage', 'during the seek', 'after the error']) {
  test('reconnection honors a canceled preview when the library attaches ' + attach, async () => {
    for (const cancel of ['before error', 'after error', 'after attach', null]) {
      const audio = endedPlayer();
      let listening;
      try {
        if (attach === 'before the passage') listening = listenOffline(audio);
        const pending = playAt(audio, 9);
        audio.dispatchEvent(new Event('seeking'));
        if (attach === 'during the seek') listening = listenOffline(audio);
        // A stopped preview cannot emit pause when the player is already paused.
        if (cancel === 'before error') stopPreviewAt(audio, 9);
        Object.assign(audio, {error:{code:2}, delay:true, seeking:false});
        audio.dispatchEvent(new Event('error'));
        await pending;
        if (cancel === 'after error') stopPreviewAt(audio, 9);
        if (attach === 'after the error') listening = listenOffline(audio);
        if (cancel === 'after attach') stopPreviewAt(audio, 9);
        listening.update({online:true, cards:{}});
        audio.metadata();
        await Promise.resolve();
        assert.equal(audio.paused, Boolean(cancel), String(cancel));
        assert.equal(audio.plays, cancel ? 0 : 1);
        assert.equal(audio.currentTime, 9);
      } finally {
        listening?.disconnect();
      }
    }
  });
}

test('stopping a preview during source replacement restores the clip start paused', async () => {
  const {audio, listening, update} = setup();
  try {
    audio.delay = true;
    update(false, false);
    audio.error = {code:2};
    audio.dispatchEvent(new Event('error'));
    update(true, false);
    assert.equal(listening.replacing, true);
    stopPreviewAt(audio, 9);
    audio.metadata();
    await Promise.resolve();
    assert.equal(audio.currentTime, 9);
    assert.equal(audio.paused, true);
    assert.equal(audio.plays, 0);
    assert.equal(listening.stop, null);
  } finally {
    listening.disconnect();
  }
});

test('a late seek from the end cannot override another action or restart a closed player', async () => {
  for (const action of ['pause','play','error','emptied','faqieh:audio-deactivate','scrub','end','cancel','disconnect','passage']) {
    const audio = endedPlayer();
    if (action === 'pause') Object.assign(audio, {paused:false, currentTime:0, seeking:true});
    const first = playAt(audio, 9);
    let next;
    if (action === 'pause') audio.pause();
    else if (action === 'scrub' || action === 'end') {
      audio.currentTime = action === 'end' ? audio.duration : 4;
      audio.dispatchEvent(new Event('seeking'));
    } else if (action === 'cancel') cancelSeek(audio);
    else if (action === 'disconnect') audio.isConnected = false;
    else if (action === 'passage') {
      next = playAt(audio, 13);
      assert.equal(audio.plays, 0);
    } else audio.dispatchEvent(new Event(action));
    audio.seeking = false;
    audio.dispatchEvent(new Event('seeked'));
    await Promise.all([first, next]);
    assert.equal(audio.plays, action === 'passage' ? 1 : 0, action);
    if (action === 'end') assert.equal(audio.currentTime, audio.duration);
    if (action === 'passage') assert.equal(audio.currentTime, 13);
  }
});

test('source changes wait for metadata and restore the paused position and speed', async () => {
  const {audio,listening,update} = setup();
  audio.delay = true;
  update(true,true);
  audio.pause();
  await new Promise(resolve => setTimeout(resolve, 0));
  assert.equal(audio.readyState, 0);
  audio.metadata();
  await Promise.resolve();
  assert.equal(audio.currentTime,1450);
  assert.equal(audio.playbackRate,1.5);
  assert.equal(audio.plays,0);
  listening.disconnect();
});

test('disk recovery identifies its own seek and play events to the live progress recorder', async () => {
  for (const play of [false, true]) {
    const {audio,listening} = setup();
    audio.delay = true;
    if (!play) audio.pause();
    const replaced = listening.replace(play);
    audio.seeking = true;
    audio.metadata();
    await replaced;
    assert.deepEqual(audio.faqiehPlaybackCommand, {seeking:true, play});
    listening.disconnect();
  }
});

test('late metadata cannot resume after pause, departure, expiry or source error', async () => {
  for (const action of ['resume','pause','disconnect','expire','error']) {
    const {audio,listening,update,tick,stop} = setup();
    audio.delay = true;
    update(false, false);
    stop();
    tick(25);
    update(true, false);
    assert.equal(audio.plays,0);
    if (action === 'pause') audio.pause();
    if (action === 'disconnect') listening.disconnect();
    if (action === 'expire') tick(6);
    if (action === 'error') audio.dispatchEvent(new Event('error'));
    audio.metadata();
    await Promise.resolve();
    assert.equal(audio.plays,action === 'resume' ? 1 : 0, action);
    if (action === 'resume') {
      assert.equal(audio.currentTime,1450);
      assert.equal(audio.playbackRate,1.5);
    }
    if (action === 'error') {
      tick(3);
      update(true, false);
      audio.metadata();
      await Promise.resolve();
      assert.equal(audio.plays,1);
      assert.equal(audio.currentTime,1450);
    }
    listening.disconnect();
  }
});

test('closing a preview before metadata loads never starts the audio', async () => {
  const audio = new Player();
  audio.delay = true;
  audio.src = 'preview';
  const result = playAt(audio, 60);
  cancelSeek(audio);
  audio.metadata();
  await result;
  assert.equal(audio.plays, 0);
});

test('late outage detection does not move the start of the thirty second window', () => {
  const {audio,listening,update,tick,stop} = setup();
  audio.readyState = 2;
  stop();
  tick(5);
  update(false, false);
  tick(26);
  update(true, false);
  assert.equal(audio.paused,true);
  assert.equal(audio.plays,0);
  listening.disconnect();
});

test('a saved search match starts loading before WebKit has provided metadata', async () => {
  const audio = new Player();
  audio.preload = 'metadata';
  audio.delay = true;
  audio.src = '/_desktop/audio/5';
  audio.closest = selector => selector === '[data-study]' ? {} : null;
  let loads = 0;
  audio.load = () => loads++;
  const first = playAt(audio, 162);
  const last = playAt(audio, 164);
  assert.equal(audio.preload, 'auto');
  assert.equal(loads, 1);
  assert.equal(audio.plays, 0);
  audio.metadata();
  await Promise.all([first, last]);
  assert.equal(audio.currentTime, 164);
  assert.equal(audio.plays, 1);
});

test('WebKit draining a failed stream to its end preserves the last position and play intent', () => {
  const {audio, listening, update, tick} = setup();
  try {
    update(false, false);
    audio.currentTime = 42;
    audio.dispatchEvent(new Event('timeupdate'));
    audio.error = {code:2};
    audio.dispatchEvent(new Event('error'));
    tick(3);
    audio.currentTime = audio.duration = 180;
    audio.ended = true;
    for (const event of ['timeupdate','pause','ended']) audio.dispatchEvent(new Event(event));
    tick(5);
    update(true, false);
    assert.equal(audio.plays, 1);
    assert.equal(audio.currentTime, 42);
  } finally {
    listening.disconnect();
  }
});

test('manual play after a failed end retries at the last good position', () => {
  const {audio, listening} = setup();
  try {
    audio.pause();
    audio.error = {code:2};
    audio.ended = true;
    audio.currentTime = 1800;
    audio.play();
    assert.match(audio.src, /source=stream/);
    assert.equal(audio.currentTime, 1450);
  } finally {
    listening.disconnect();
  }
});

test('Play after a WebKit error pause gets a fresh deadline on either source', async () => {
  for (const saved of [false, true]) {
    for (const elapsed of [5, 31]) {
      const {audio, listening, update, tick} = setup({saved});
      try {
        update(false, false);
        audio.currentTime = 90;
        audio.dispatchEvent(new Event('timeupdate'));
        audio.error = {code:2};
        audio.dispatchEvent(new Event('error'));
        audio.currentTime = audio.duration = 180;
        audio.ended = true;
        audio.pause();
        audio.dispatchEvent(new Event('ended'));
        tick(26);
        await audio.play();
        tick(elapsed);
        update(!saved, saved);
        assert.equal(audio.paused, elapsed > 30);
        assert.equal(audio.plays, elapsed > 30 ? 1 : 2);
        assert.equal(audio.currentTime, 90);
      } finally {
        listening.disconnect();
      }
    }
  }
});

test('a failed seek after waiting retries immediately and resets the pending seek', () => {
  const {audio, listening, stop, tick} = setup();
  try {
    audio.currentTime = 40;
    audio.dispatchEvent(new Event('seeking'));
    stop();
    audio.error = {code:2};
    audio.dispatchEvent(new Event('error'));
    assert.equal(audio.plays, 1);
    assert.equal(audio.currentTime, 40);
    audio.error = null;
    tick(3);
    audio.currentTime = 43;
    audio.dispatchEvent(new Event('timeupdate'));
    assert.equal(listening.stop, null);
  } finally {
    listening.disconnect();
  }
});

test('a user pause while WebKit drains a failed stream cancels automatic resume', () => {
  const {audio, listening, update} = setup();
  try {
    update(false, false);
    audio.error = {code:2};
    audio.dispatchEvent(new Event('error'));
    audio.pause();
    update(true, false);
    assert.equal(audio.plays, 0);
    assert.equal(listening.stop, null);
    assert.equal(listening.wantsPlay, false);
  } finally {
    listening.disconnect();
  }
});

test('a network error while paused cannot swallow a later manual pause offline', async () => {
  const {audio, listening, update} = setup();
  try {
    audio.pause();
    update(false, false);
    audio.error = {code:2};
    audio.dispatchEvent(new Event('error'));
    await audio.play();
    assert.ok(listening.stop);
    audio.pause();
    audio.delay = true;
    update(true, false);
    audio.metadata();
    await Promise.resolve();
    assert.equal(audio.paused, true);
    assert.equal(audio.plays, 1);
    assert.equal(listening.stop, null);
    assert.equal(audio.currentTime, 1450);
  } finally {
    listening.disconnect();
  }
});

test('the pause Chromium sends after a network error keeps offline and backed-off retries armed', async () => {
  for (const online of [false, true]) {
    const {audio, listening, update, tick} = setup();
    try {
      audio.delay = true;
      update(online, false);
      const fail = () => {
        Object.assign(audio, {paused:true, error:{code:2}});
        audio.dispatchEvent(new Event('error'));
        if (audio.error) audio.dispatchEvent(new Event('pause'));
      };
      if (online) {
        fail();
        audio.metadata();
        await Promise.resolve();
      }
      fail();
      assert.equal(listening.wantsPlay, true);
      assert.ok(listening.stop);
      tick(3);
      update(true, false);
      audio.metadata();
      await Promise.resolve();
      assert.equal(audio.currentTime, 1450);
      assert.equal(audio.paused, false);
    } finally {
      listening.disconnect();
    }
  }
});

test('WebView2 can set paused only after it dispatches the network error', t => {
  t.mock.getter(globalThis, 'navigator', () => ({userAgent:'Chrome/150.0.0.0 Safari/537.36 Edg/150.0.0.0'}));
  const {audio, listening, update} = setup();
  try {
    update(false, false);
    audio.error = {code:2};
    audio.dispatchEvent(new Event('error'));
    audio.pause();
    update(true, false);
    assert.equal(audio.plays, 1);
  } finally {
    listening.disconnect();
  }
});

test('a native seek is remembered even if the range fails before seeked', async () => {
  for (const stalled of [true, false]) {
    const {audio, listening, update, stop} = setup();
    try {
      audio.currentTime = 42;
      audio.dispatchEvent(new Event('timeupdate'));
      update(false, false);
      if (stalled) stop();
      audio.currentTime = 90;
      audio.dispatchEvent(new Event('seeking'));
      Object.assign(audio, {currentTime:0, error:{code:2}, delay:true});
      audio.dispatchEvent(new Event('error'));
      assert.equal(playbackURL(audio, 'http://localhost/en/media/5').searchParams.get('t'), '90');
      update(true, false);
      audio.metadata();
      await Promise.resolve();
      assert.equal(audio.currentTime, 90);
    } finally {
      listening.disconnect();
    }
  }
});

test('a passage chosen while waiting starts a fresh deadline before a network error arrives', async () => {
  const {audio, listening, update, tick, stop} = setup();
  try {
    update(false, false);
    stop();
    tick(25);
    await playAt(audio, 90);
    tick(6);
    audio.delay = true;
    update(true, false);
    audio.metadata();
    await Promise.resolve();
    assert.equal(audio.currentTime, 90);
    assert.equal(audio.paused, false);
  } finally {
    listening.disconnect();
  }
});

test('manual Play while metadata is pending has a deadline, even after the first attempt expired', async () => {
  for (const idle of [false, true]) {
    for (const seconds of [2, 31]) {
      const {audio, listening, update, tick, stop} = setup();
      try {
        audio.delay = true;
        if (idle) {
          audio.pause();
          listening.replace(false);
        } else {
          update(false, false);
          stop();
          update(true, false);
          listening.expire();
        }
        await audio.play();
        tick(seconds);
        audio.metadata();
        await Promise.resolve();
        assert.equal(audio.paused, seconds > 30);
      } finally {
        listening.disconnect();
      }
    }
  }
});

test('a failed source stays idle after expiry and a later Play restores its position', async () => {
  for (const reconnect of [false, true]) {
    const {audio, listening, update, tick} = setup();
    try {
      audio.delay = true;
      let loads = 0;
      audio.load = () => {
        loads++;
        Player.prototype.load.call(audio);
      };
      if (reconnect) update(false, false);
      audio.error = {code:2};
      audio.dispatchEvent(new Event('error'));
      const fail = async () => {
        audio.networkState = 3;
        audio.child.dispatchEvent(new Event('error'));
        // EventTarget has no DOM capture phase for child events.
        cancelSeek(audio);
        await Promise.resolve();
      };
      if (!reconnect) await fail();
      tick(31);
      update(!reconnect, false);
      update(true, false);
      if (reconnect) await fail();
      for (let i = 0; i < 5; i++) {
        tick(2);
        update(true, false);
      }
      assert.equal(loads, 1);
      assert.equal(audio.error, null);
      assert.equal(audio.paused, true);
      assert.equal(listening.replacing, false);
      assert.equal(audio.plays, 0);
      await audio.play();
      assert.equal(loads, 2);
      audio.networkState = 2;
      audio.metadata();
      await Promise.resolve();
      assert.equal(audio.paused, false);
      assert.equal(audio.currentTime, 1450);
      assert.equal(audio.playbackRate, 1.5);
    } finally {
      listening.disconnect();
    }
  }
});

test('a video-only page never loads an older recording after reattaching the library', () => {
  const audio = new Player();
  audio.paused = true;
  audio.currentTime = 0;
  const listening = new Listening(audio, 5, {});
  listening.update({online:true, cards:{}});
  listening.update({online:true, cards:{5:{saved_at:1, audio_version:'old'}}});
  assert.equal(listening.saved, false);
  assert.equal(audio.src, undefined);
  listening.disconnect();
});

test('manual offline mode can still pause a video-only page without fetching audio', t => {
  const audio = new Player(), events = [];
  audio.paused = true;
  const document = {addEventListener(){},querySelector:()=>audio,dispatchEvent:event=>events.push(event.detail)};
  Object.assign(globalThis, {document, window:document, location:{pathname:'/en/media/5'}});
  t.after(() => {
    for (const key of ['document','window','location']) delete globalThis[key];
  });
  const update = installPlayback({});
  update({online:true, cards:{}});
  update({online:false, manual:true, accountVersion:2, cards:{5:{saved_at:1, audio_version:'old'}}});
  assert.deepEqual(events.at(-1), {online:false,manual:true,saved:false,audioVersion:undefined,accountVersion:2});
  assert.equal(audio.src, undefined);
});

test('a saved recording is only offered for outage recovery on the same Video timeline', t => {
  const audio = Object.assign(new Player(), {paused:true, currentSrc:'http://localhost/_desktop/audio/5?v=B'});
  const playback = {activeSource:'video', options:{audioVersion:''}};
  const document = Object.assign(new EventTarget(), {querySelector:() => audio,
    Stimulus:{getControllerForElementAndIdentifier:() => ({playback})}});
  Object.assign(globalThis, {document, window:document, location:new URL('http://localhost/en/media/5')});
  t.after(() => {
    document.dispatchEvent(new Event('pagehide'));
    for (const key of ['document','window','location']) delete globalThis[key];
  });
  const events = [];
  document.addEventListener('faqieh:playback', event => events.push(event.detail));
  const update = installPlayback({});
  for (const version of ['', 'A', 'B']) {
    playback.options.audioVersion = version;
    update({online:false, cards:{5:{saved_at:1, audio_version:'B'}}});
    assert.equal(events.at(-1).audioVersion, 'B');
    assert.equal(events.at(-1).saved, version === 'B');
  }
});

test('a direct src assignment starts a new load before WebKit updates currentSrc', () => {
  const audio = Object.assign(new Player(), {
    currentSrc:'http://localhost/test-stream?v=previous',
    src:'http://localhost/test-stream?interrupt=armed&v=next',
    hasAttribute:name => name === 'src',
    readyState:0, currentTime:0, paused:true
  });
  const listening = new Listening(audio, '99001', {});
  try {
    assert.equal(listening.version, 'next');
    assert.equal(playbackURL(audio, 'http://localhost/en/media/99001').searchParams.get('v'), 'next');
    listening.update({online:true, cards:{99001:{saved_at:1, audio_version:'previous'}}});
    assert.equal(listening.saved, false);
  } finally {
    listening.disconnect();
  }
});

test('a morphed source cannot relabel the loaded recording on a Video or guest link', t => {
  const audio = Object.assign(new Player(), {paused:true, currentTime:24.5, duration:180,
    currentSrc:'http://localhost/_desktop/audio/5?v=one'});
  audio.append(Object.assign(new EventTarget(), {src:audio.currentSrc}));
  const document = Object.assign(new EventTarget(), {querySelector:() => audio});
  Object.assign(globalThis, {document, window:document, location:new URL('http://localhost/en/media/5')});
  t.after(() => {
    document.dispatchEvent(new Event('pagehide'));
    for (const key of ['document','window','location']) delete globalThis[key];
  });
  const update = installPlayback({});
  const check = () => {
    const params = playbackURL(audio, location.href).searchParams;
    assert.equal(params.get('t'), '24.5');
    assert.equal(params.get('v'), 'one');
  };
  audio.child.src = 'http://localhost/_desktop/audio/5?v=two';
  check();
  update({online:true, cards:{}});
  document.dispatchEvent(new CustomEvent('turbo:render', {detail:{renderMethod:'morph'}}));
  for (const online of [false,true]) {
    update({online, cards:{5:{saved_at:1, audio_version:'two'}}});
    check();
  }
  audio.currentSrc = audio.child.src;
  audio.readyState = 0;
  assert.equal(playbackURL(audio, location.href).searchParams.has('t'), false);
  audio.readyState = 4;
  audio.currentTime = 12;
  update({online:true, cards:{}});
  assert.equal(playbackURL(audio, location.href).searchParams.get('v'), 'two');
});

test('a Turbo morph keeps the retained recording covered while the next poll is delayed', async t => {
  const audio = Object.assign(new Player(), {paused:true, currentTime:0, duration:180});
  audio.append(Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/5?v=one'}));
  const document = Object.assign(new EventTarget(), {querySelector:() => audio});
  Object.assign(globalThis, {document, window:document, location:new URL('http://localhost/en/media/5')});
  t.after(() => {
    document.dispatchEvent(new Event('pagehide'));
    for (const key of ['document','window','location']) delete globalThis[key];
  });
  const update = installPlayback({});
  update({online:false, cards:{}});
  const render = type => document.dispatchEvent(new CustomEvent(type, {detail:{renderMethod:'morph'}}));
  render('turbo:before-render');
  render('turbo:render');
  await audio.play();
  audio.currentTime = 90;
  for (const name of ['seeking','seeked']) audio.dispatchEvent(new Event(name));
  audio.error = {code:2};
  audio.paused = true;
  audio.dispatchEvent(new Event('error'));
  audio.dispatchEvent(new Event('pause'));
  assert.equal(playbackURL(audio, location.href).searchParams.get('t'), '90');
  update({online:false, cards:{5:{saved_at:1, audio_version:'one'}}});
  assert.equal(audio.currentTime, 90);
  assert.equal(audio.paused, false);
  assert.match(audio.src, /source=disk/);
  audio.error = null;
  audio.dispatchEvent(new Event('playing'));

  render('turbo:before-render');
  audio.child.src = 'http://localhost/_desktop/audio/5?v=two';
  render('turbo:render');
  assert.equal(audio.faqiehListening, undefined);
  assert.ok(audio.faqiehPendingPlayback);
  update({online:true, cards:{}});
  assert.equal(audio.faqiehPendingPlayback, undefined);
  document.dispatchEvent(new Event('pagehide'));
  document.dispatchEvent(Object.assign(new Event('pageshow'), {persisted:true}));
  assert.ok(audio.faqiehPendingPlayback);
  update({online:true, cards:{}});
  document.dispatchEvent(new CustomEvent('turbo:before-render', {detail:{renderMethod:'replace'}}));
  assert.equal(audio.faqiehListening, undefined);
});

test('the pending player seek wins over an empty clock on manual Play or an idle reload', async () => {
  for (const manualPlay of [true,false]) {
    const audio = new Player();
    audio.append(Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/5?v=one'}));
    Object.assign(audio, {delay:true, currentTime:0, readyState:0, networkState:3, paused:true});
    const listening = new Listening(audio, 5, {});
    try {
      listening.update({online:manualPlay, cards:{}});
      audio.child.dispatchEvent(new Event('error'));
      audio.addEventListener('loadedmetadata', () => {
        const play = audio.dataset.desktopReload === undefined;
        const seek = new CustomEvent('faqieh:audio-seek', {cancelable:true, detail:{time:42, play, initial:true}});
        if (audio.dispatchEvent(seek)) {
          audio.currentTime = 42;
          if (play) audio.play();
        }
      });
      if (manualPlay) await audio.play();
      else listening.update({online:true, cards:{}});
      audio.networkState = 2;
      audio.metadata();
      await Promise.resolve();
      assert.equal(audio.currentTime, 42);
      assert.equal(audio.paused, !manualPlay);
      assert.equal(audio.dataset.desktopReload, undefined);
    } finally {
      listening.disconnect();
    }
  }
});

test('Video keeps the requested or account position until the saved clock is trustworthy', () => {
  const base = 'http://localhost/_desktop/media/5?list=7';
  const {audio,listening} = setup({saved:true});
  try {
    audio.currentTime = 0;
    audio.readyState = 0;
    const initial = new Player();
    initial.append(audio.child);
    Object.assign(initial,{currentTime:0,readyState:0});
    const bare = playbackURL(initial, base + '&q=private');
    assert.equal(bare.search, '?list=7&v=one');
    const live = playbackURL(initial, 'http://localhost/en/media/5?list=7&desktop_recording=pending');
    assert.equal(live.search, '?list=7&v=one');
    const link = base + '&t=42.5&v=one';
    assert.equal(playbackURL(initial, link).searchParams.get('t'),'42.5');
    Object.assign(initial, {currentTime:180,duration:180,error:{code:2}});
    assert.equal(playbackURL(initial, link).searchParams.get('t'),'42.5');
    Object.assign(audio, {currentTime:43,readyState:4});
    audio.dispatchEvent(new Event('timeupdate'));
    Object.assign(audio, {currentTime:180,duration:180,error:{code:2}});
    assert.equal(playbackURL(audio, link).searchParams.get('t'),'43');
    Object.assign(audio, {currentTime:0,readyState:0,networkState:3,error:null});
    assert.equal(playbackURL(audio, link).searchParams.get('t'),'43');
  } finally {
    listening.disconnect();
  }
});

test('a deliberate seek to zero overrides the original passage and account resume', async () => {
  const early = new Player();
  early.src = 'http://localhost/_desktop/audio/5?v=one';
  await playAt(early, 0);
  assert.equal(playbackURL(early, 'http://localhost/en/media/5?t=42').searchParams.get('t'), '0');
  const {audio, listening} = setup();
  try {
    audio.currentTime = 0;
    for (const event of ['seeking', 'seeked', 'timeupdate']) audio.dispatchEvent(new Event(event));
    for (const query of ['', '?t=42&v=one']) {
      assert.equal(playbackURL(audio, 'http://localhost/en/media/5' + query).searchParams.get('t'), '0');
    }
  } finally {
    listening.disconnect();
  }
});

test('a legacy download cannot supply a timestamp to a live video-only page', () => {
  const audio = new Player();
  audio.src = 'http://localhost/_desktop/audio/5?v=';
  const url = playbackURL(audio, 'http://localhost/_desktop/media/5?t=42&v=');
  assert.ok(url.searchParams.get('v'));
  assert.equal(url.searchParams.has('t'), false);
});

test('the first failed clock at duration cannot become the recovered position', async () => {
  const {audio, listening} = setup();
  try {
    audio.currentTime = 42;
    audio.dispatchEvent(new Event('timeupdate'));
    Object.assign(audio, {delay:true, duration:180, currentTime:180, ended:false, error:{code:2}});
    audio.dispatchEvent(new Event('error'));
    const link = playbackURL(audio, 'http://localhost/en/media/5');
    assert.equal(link.searchParams.get('t'), '42');
    audio.metadata();
    await Promise.resolve();
    assert.equal(audio.currentTime, 42);
  } finally {
    listening.disconnect();
  }
});

test('a late audio reload cannot play underneath Video even if pause emits no event', async () => {
  const {audio, listening, update, stop} = setup();
  try {
    audio.delay = true;
    update(false, false);
    stop();
    update(true, false);
    assert.equal(audio.paused, true);
    audio.dispatchEvent(new Event('faqieh:audio-deactivate'));
    audio.metadata();
    await Promise.resolve();
    assert.equal(audio.plays, 0);
    assert.equal(listening.stop, null);
  } finally {
    listening.disconnect();
  }
});

test('idle reconnect recovers missed child errors and paused stream failures just once', async () => {
  for (const state of ['loading', 'failed', 'paused']) {
    const audio = new Player();
    audio.append(Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/5?v=one'}));
    const position = state === 'paused' ? 20.5 : 0;
    Object.assign(audio, {paused:true, delay:true, currentTime:position, readyState:position ? 4 : 0, networkState:state === 'failed' ? 3 : 2});
    const listening = new Listening(audio, 5, {});
    try {
      listening.update({online:false, cards:{}});
      if (state === 'paused') {
        audio.error = {code:2};
        audio.dispatchEvent(new Event('error'));
      }
      listening.update({online:true, cards:{}});
      assert.match(audio.src, /source=stream/);
      audio.networkState = 2;
      audio.metadata();
      await Promise.resolve();
      listening.update({online:true, cards:{}});
      assert.equal(audio.currentTime, position);
      assert.equal(audio.paused, true);
      assert.equal(listening.replacing, false);
    } finally {
      listening.disconnect();
    }
  }
});

test('a passage chosen after expiry or during a reload replaces the pending position', async () => {
  for (const expired of [true,false]) {
    const {audio, listening, update, tick, stop} = setup();
    try {
      audio.delay = true;
      update(false, false);
      stop();
      if (expired) {
        tick(31);
        update(false, false);
        listening.state.online = true;
      } else update(true, false);
      const choose = time => audio.dispatchEvent(new CustomEvent('faqieh:audio-seek', {cancelable:true,detail:{time,play:true}}));
      assert.equal(choose(80), false);
      assert.equal(choose(90), false);
      audio.metadata();
      await Promise.resolve();
      assert.equal(audio.currentTime, 90);
      assert.equal(audio.plays, 1);
    } finally {
      listening.disconnect();
    }
  }
});

test('a failed range before Desktop attaches retains the requested position and play intent', async () => {
  for (const intent of ['paused', 'playing', 'local', 'expired']) {
    const audio = new Player();
    audio.append(Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/5?v=one'}));
    const local = intent === 'local';
    if (local) await playAt(audio, 42);
    else {
      audio.faqiehPendingSeek = 42;
      if (intent === 'playing') audio.faqiehInterruptedAt = performance.now();
      if (intent === 'expired') audio.faqiehInterruptedAt = performance.now() - 31000;
    }
    Object.assign(audio, {delay:true, currentTime:0, paused:true, error:{code:2}});
    audio.dispatchEvent(new Event('error'));
    audio.dispatchEvent(new Event('pause'));
    const time = () => playbackURL(audio, 'http://localhost/en/media/5').searchParams.get('t');
    assert.equal(time(), '42');
    const listening = new Listening(audio, 5, {});
    try {
      listening.update({online:false, cards:{}});
      assert.equal(time(), '42');
      listening.update({online:true, cards:local ? {5:{saved_at:1, audio_version:'one'}} : {}});
      audio.metadata();
      await Promise.resolve();
      assert.equal(audio.currentTime, 42);
      assert.equal(audio.paused, intent === 'paused' || intent === 'expired');
      assert.equal(audio.faqiehPendingSeek, undefined);
      assert.equal(audio.faqiehInterruptedAt, undefined);
    } finally {
      listening.disconnect();
    }
  }
});

test('an early seeked event keeps the last good clock through a network failure before the first poll', async () => {
  for (const action of ['seeked', 'advanced', 'pause before poll', 'pause after poll']) {
    const audio = new Player();
    audio.append(Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/5?v=one'}));
    await playAt(audio, 42);
    audio.dispatchEvent(new Event('seeked'));
    if (action === 'advanced') {
      audio.currentTime = 43.5;
      audio.dispatchEvent(new Event('timeupdate'));
    }
    const expected = audio.currentTime;
    Object.assign(audio, {delay:true, paused:true, currentTime:0, error:{code:2}});
    for (const name of ['error','pause','timeupdate']) audio.dispatchEvent(new Event(name));
    if (action === 'pause before poll') {
      await audio.play();
      audio.pause();
    }
    assert.equal(playbackURL(audio, 'http://localhost/en/media/5').searchParams.get('t'), String(expected));
    const listening = new Listening(audio, 5, {});
    try {
      listening.update({online:false, cards:{}});
      if (action === 'pause after poll') {
        await audio.play();
        audio.pause();
      }
      listening.update({online:true, cards:{}});
      audio.metadata();
      await Promise.resolve();
      assert.equal(audio.currentTime, expected, action);
      assert.equal(audio.paused, action.startsWith('pause'), action);
      audio.dispatchEvent(new Event('timeupdate'));
      assert.equal(audio.faqiehPendingSeek, undefined);
      assert.equal(audio.faqiehInterruptedAt, undefined);
    } finally {
      listening.disconnect();
    }
  }
});

test('saved deep link survives an initial disk error and reattaches paused', async () => {
  const audio = new Player();
  audio.append(Object.assign(new EventTarget(), {src:'http://localhost/_desktop/audio/5?v=one'}));
  Object.assign(audio,{delay:true, readyState:0, currentTime:0, paused:true});
  const seek = playAt(audio, 42);
  audio.networkState = 3;
  audio.dispatchEvent(new Event('error'));
  await seek;
  const listening = new Listening(audio, 5, {});
  try {
    listening.update({online:false, manual:true, cards:{}});
    listening.update({online:false, manual:true, cards:{5:{saved_at:1, audio_version:'one'}}});
    audio.networkState = 2;
    audio.metadata();
    await Promise.resolve();
    assert.equal(audio.currentTime, 42);
    assert.equal(audio.paused, true);
  } finally {
    listening.disconnect();
  }
});

test('a native scrub from zero before the first poll keeps its position and original WebKit deadline', async () => {
  for (const action of ['drain', 'pause', 'expired', 'attach during drain']) {
    const audio = Object.assign(new Player(), {paused:true,currentTime:0,duration:180});
    watchPendingPlay(audio);
    await audio.play();
    audio.currentTime = 90;
    audio.dispatchEvent(new Event('seeking'));
    audio.dispatchEvent(new Event('seeked'));
    audio.error = {code:2};
    audio.dispatchEvent(new Event('error'));
    assert.ok(Number.isFinite(audio.faqiehInterruptedAt));
    if (action === 'expired') audio.faqiehInterruptedAt -= 31000;
    const finish = () => {
      audio.ended = true;
      audio.currentTime = 180;
      audio.pause();
      audio.dispatchEvent(new Event('ended'));
    };
    if (action === 'drain') finish();
    if (action === 'pause') audio.pause();
    assert.equal(playbackURL(audio, 'http://localhost/').searchParams.get('t'), '90');
    const listening = new Listening(audio, 5, {});
    try {
      listening.update({online:false, cards:{}});
      if (action === 'attach during drain') finish();
      assert.equal(listening.position, 90);
      assert.equal(listening.wantsPlay, action === 'drain' || action === 'attach during drain');
      assert.equal(audio.faqiehPendingPlayback, undefined);
      assert.equal(audio.faqiehPendingPause, undefined);
      if (action === 'expired') assert.ok(listening.expired);
    } finally {
      listening.disconnect();
    }
  }
});

test('a new Play then Pause after a false end stays paused even when WebKit still reports ended', async () => {
  for (const expired of [false,true]) {
    const {audio,listening,update,tick} = setup();
    try {
      update(false,false);
      audio.error = {code:2};
      audio.dispatchEvent(new Event('error'));
      audio.ended = true;
      audio.pause();
      audio.dispatchEvent(new Event('ended'));
      assert.ok(listening.wantsPlay);
      if (expired) {
        tick(31);
        update(false,false);
        assert.ok(listening.expired);
      }
      await audio.play();
      audio.pause();
      update(true,false);
      assert.equal(listening.wantsPlay, false);
      assert.equal(listening.stop, null);
      assert.equal(audio.plays, 1);
      assert.equal(audio.paused, true);
    } finally {
      listening.disconnect();
    }
  }
});
