import assert from 'node:assert/strict';
import test from 'node:test';
import {Listening, cancelSeek, playAt} from '../public/playback.mjs';

class Player extends EventTarget {
  paused = false;
  currentTime = 1450;
  playbackRate = 1.5;
  readyState = 4;
  plays = 0;
  set src(value) {
    this.source = value;
    if (!this.delay) return;
    this.readyState = 0;
    this.paused = true;
    this.playbackRate = 1;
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
  let now = 0;
  const listening = new Listening(audio, 5, {confirm, now:() => now});
  const update = (online, onDisk, options = {}) => {
    listening.update({online, cards:onDisk ? {5:{saved_at:1}} : {}, ...options});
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

test('switch a stream on pause, keep a downloaded player untouched offline', () => {
  const {audio,listening,update} = setup();
  update(true,true);
  assert.equal(audio.src, undefined);
  audio.pause();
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

test('source changes wait for metadata and restore the paused position and speed', async () => {
  const {audio,listening,update} = setup();
  audio.delay = true;
  update(true,true);
  audio.pause();
  assert.equal(audio.readyState, 0);
  audio.metadata();
  await Promise.resolve();
  assert.equal(audio.currentTime,1450);
  assert.equal(audio.playbackRate,1.5);
  assert.equal(audio.plays,0);
  listening.disconnect();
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
