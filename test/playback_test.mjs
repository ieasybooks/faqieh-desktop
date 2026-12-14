import assert from 'node:assert/strict';
import test from 'node:test';
import {Listening} from '../public/playback.mjs';

class Player extends EventTarget {
  paused = false;
  currentTime = 1450;
  playbackRate = 1.5;
  readyState = 4;
  plays = 0;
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
