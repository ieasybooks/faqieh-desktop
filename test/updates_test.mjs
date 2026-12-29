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
  const folder = 'C:\\Users\\عمر\\AppData\\Local\\Programs\\Faqieh';
  for (const [status, advice] of [
    ['installation_files', /Move any libraries or personal files/],
    ['installation_backup', /keep a backup and reinstall/],
    ['install_space', /Free up disk space/],
    ['inspection_failed', /Run Faqieh Setup again/]
  ]) {
    const update = {status, available:'0.0.2', folder};
    appUpdate(update, false, options);
    assert.match(notice.textContent, advice);
    assert.ok(notice.textContent.includes('\u2066' + folder + '\u2069'));
    if (status === 'installation_backup') {
      assert.equal(notice.button.textContent, 'Show Setup in folder');
      assert.equal(notice.button.dataset.showInstaller, '');
      assert.equal(notice.button.dataset.installUpdate, undefined);
    } else {
      assert.equal(notice.button.textContent, 'Retry installation');
      assert.equal(notice.button.dataset.installUpdate, '');
    }
    appUpdate(update, false, options);
    assert.deepEqual(messages, []);
    appUpdate(update, false, {...options, retry:true});
    const message = messages.pop();
    assert.match(message, advice);
    assert.ok(message.includes(folder));
    notice.remove();
    appUpdate(update, false, {...options, text:ar => ar});
    assert.match(notice.textContent, status === 'install_space' ? /مساحة/ : /مجلد/);
    assert.ok(notice.textContent.includes('\u2066' + folder + '\u2069'));
  }
  appUpdate({status:'ready', available:'0.0.2'}, true, options);
  assert.equal(notice.button.textContent, 'Restart and update');
  assert.ok(!notice.textContent.includes(folder));
  appUpdate({status:'installing'}, true, options);
  assert.equal(notice, null);
  appUpdate({status:'verification_failed', available:null}, false, options);
  assert.match(notice.textContent, /Retry to verify/);
  assert.equal(notice.button.dataset.installUpdate, '');
  const retry = notice.button;
  appUpdate({status:'verification_failed', available:null}, false, options);
  assert.equal(notice.button, retry);
  appUpdate({status:'reinstall', available:'0.0.2'}, false, options);
  assert.match(notice.textContent, /default folder/);
  assert.equal(notice.button.dataset.showInstaller, '');
  assert.equal(notice.button.dataset.installUpdate, undefined);
});

test('a manual check is available online after a read failure', t => {
  const check = {}, preserved = {}, output = {after() {}};
  globalThis.document = {
    querySelector:selector => ({'[data-update-status]':output, '[data-update-check]':check, '[data-show-preserved]':preserved})[selector],
    createElement:() => ({dataset:{}, setAttribute(){}, append(){}})
  };
  t.after(() => delete globalThis.document);
  for (const online of [false, true]) {
    appUpdate({status:'verification_failed', version:'0.0.1'}, online, {text:(_, en) => en});
    assert.equal(check.hidden, false);
    assert.equal(check.disabled, !online);
  }
  appUpdate({status:'current', version:'0.0.1', preserved:'/profile/updates'}, true, {text:(_, en) => en});
  assert.match(output.textContent, /Unverified update files were kept in .*\/profile\/updates/);
  assert.equal(preserved.hidden, false);
  appUpdate({status:'current', version:'0.0.1'}, true, {text:(_, en) => en});
  assert.equal(preserved.hidden, true);
  assert.ok(!output.textContent.includes('/profile/updates'));
  for (const [status, en, ar] of [
    ['space', /Free up disk space/, /مساحة/],
    ['deferred', /unmetered/, /غير محدود/],
    ['interrupted', /retry when connected/, /عودة الاتصال/]
  ]) {
    appUpdate({status, version:'0.0.1'}, true, {text:(_, english) => english});
    assert.match(output.textContent, en);
    assert.equal(check.hidden, false);
    assert.equal(check.disabled, false);
    appUpdate({status, version:'0.0.1'}, true, {text:arabic => arabic});
    assert.match(output.textContent, ar);
  }
});
