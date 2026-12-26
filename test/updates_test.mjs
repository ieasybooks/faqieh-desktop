import assert from 'node:assert/strict';
import test from 'node:test';
import {appUpdate} from '../public/chrome.js';

test('Windows update refusals explain the remedy and give feedback on every retry', t => {
  let notice;
  const messages = [];
  const options = {text:(_,en) => en, toast:message => messages.push(message)};
  globalThis.document = {
    querySelector:selector => selector === '#desktop-update' ? notice : null,
    body:{append:item => notice = item},
    createElement:() => ({
      dataset:{}, setAttribute(){}, remove(){ notice = null; }, append(button){ this.button = button; }
    })
  };
  t.after(() => delete globalThis.document);
  for (const [status, advice] of [
    ['installation_files', /Move any libraries or personal files/],
    ['inspection_failed', /Run Faqieh Setup again/]
  ]) {
    const update = {status, available:'0.0.2'};
    appUpdate(update, false, options);
    assert.match(notice.textContent, advice);
    assert.equal(notice.button.textContent, 'Retry installation');
    assert.equal(notice.button.dataset.installUpdate, '');
    appUpdate(update, false, options);
    assert.deepEqual(messages, []);
    appUpdate(update, false, {...options, retry:true});
    assert.match(messages.pop(), advice);
  }
  appUpdate({status:'ready', available:'0.0.2'}, true, options);
  assert.equal(notice.button.textContent, 'Restart and update');
  appUpdate({status:'installing'}, true, options);
  assert.equal(notice, null);
});
