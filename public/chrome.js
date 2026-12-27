let templatesCache, dialogNumber = 0;

function templates(signal) {
  const language = document.documentElement.lang;
  // A dialog must not share an unfinished request that a departing
  // navigation can cancel. Completed markup is reusable by either caller.
  if (templatesCache?.language !== language || (templatesCache.signal && templatesCache.signal !== signal)) {
    const entry = {language, signal};
    templatesCache = entry;
    // The module can finish loading during a provisional navigation.
    // As with state polls, let WebKit start the request until we abort it.
    entry.markup = fetch('/_desktop/chrome', {signal, keepalive:true}).then(async response => {
      if (!response.ok) throw new Error('Desktop controls unavailable');
      const content = document.createElement('template');
      content.innerHTML = await response.text();
      entry.signal = null;
      return content.content;
    }).catch(error => {
      if (templatesCache === entry) templatesCache = null;
      throw error;
    });
  }
  return templatesCache.markup;
}

export async function navigation(state, signal) {
  const header = document.querySelector('[data-desktop-navigation]');
  if (!header) return;
  let menu = header.querySelector('#connection');
  if (!menu) {
    const source = await templates(signal);
    if (signal?.aborted || !header.isConnected || header.querySelector('#connection')) return;
    menu = source.querySelector('#connection').cloneNode(true);
    header.append(menu);
  }
  if (state.online) menu.open = false;
  menu.querySelector('[data-outage]').hidden = state.manual;
  menu.querySelector('[data-retry]').hidden = state.manual;
  menu.querySelector('[data-manual]').checked = state.manual;
}

export async function showDialog({title, message, label, danger, items, size, sizeLabel}) {
  const source = await templates();
  const wrapper = source.querySelector('[data-confirmation]').cloneNode(true);
  const dialog = wrapper.querySelector('dialog');
  const heading = dialog.querySelector('h2');
  const summary = dialog.querySelector('#desktop-summary');
  if (document.getElementById(dialog.id)) {
    dialog.id += '-' + ++dialogNumber;
    heading.id = dialog.id + '-title';
    summary.id = dialog.id + '-summary';
    dialog.setAttribute('aria-labelledby', heading.id);
    dialog.setAttribute('aria-describedby', summary.id);
  }
  heading.textContent = title;
  if (size) {
    const info = document.createElement('div');
    info.dataset.confirmSize = '';
    const amount = document.createElement('bdi');
    amount.dir = 'ltr';
    amount.textContent = size;
    info.append(sizeLabel, amount);
    summary.append(info);
  }
  if (message) {
    const paragraph = document.createElement('p');
    paragraph.textContent = message;
    summary.append(paragraph);
  }
  if (items?.length) {
    const list = document.createElement('ul');
    for (const item of items) {
      const row = document.createElement('li');
      const title = document.createElement('bdi');
      title.textContent = item;
      row.append(title);
      list.append(row);
    }
    summary.append(list);
  }
  if (label) {
    const accept = dialog.querySelector(danger ? '[data-variant=danger]' : '[data-variant=primary]');
    accept.textContent = label;
    accept.hidden = false;
    accept.onclick = () => dialog.close('accept');
  }
  document.body.append(wrapper);
  dialog.addEventListener('close', () => wrapper.remove(), {once:true});
  dialog.showModal();
  heading.focus({preventScroll:true});
  return dialog;
}

export function appUpdate(update, online, {text, toast, retry = false}) {
  const $ = selector => document.querySelector(selector);
  const output = $('[data-update-status]');
  const advice = {
    verification_failed: text('تعذّر فحص ملفات التحديث. أعد المحاولة للتحقّق منها قبل التثبيت.','Could not read the update files. Retry to verify them before installation.'),
    install_failed: text('تعذّر تثبيت التحديث. لا يزال الإصدار السابق قيد التشغيل.','Update failed. The previous version is still running.'),
    install_space: text('حرّر مساحة على القرص ثم أعد محاولة تثبيت التحديث.','Free up disk space, then retry installation.'),
    installation_files: text('انقل أي مكتبات أو ملفات شخصية من مجلد تثبيت فقيه إلى مكان آخر، ثم أعد المحاولة.','Move any libraries or personal files out of the Faqieh installation folder, then retry.'),
    installation_backup: text('مجلد التثبيت رابط أو قائمة ملفاته مفقودة. أغلق فقيه وشغّل برنامج التثبيت للاحتفاظ بنسخة احتياطية وإعادة التثبيت.','The installation folder is a link or its file list is missing. Close Faqieh and run Setup to keep a backup and reinstall.'),
    inspection_failed: text('تعذّر فحص مجلد التثبيت. شغّل برنامج تثبيت فقيه مجددًا لإصلاح التطبيق.','Could not check the installation folder. Run Faqieh Setup again to repair the app.')
  }[update.status];
  const failure = advice && update.folder ? advice + ' \u2066' + update.folder + '\u2069' : advice;
  const failed = !!failure;
  const reopen = update.status === 'restart';
  const move = ['move_app','reinstall'].includes(update.status);
  const destination = update.status === 'reinstall'
    ? text('أعد تثبيت فقيه في المجلد الافتراضي لتلقّي التحديثات.','Reinstall Faqieh in its default folder to receive updates.')
    : text('انقل تطبيق فقيه إلى مجلد يمكنك الكتابة فيه، ثم افتحه مجددًا لتثبيت التحديث.','Move Faqieh to a writable folder and reopen it to install the update.');
  if (output) {
    const labels = {
      apt: text('يتولّى مدير تحديثات النظام تحديث فقيه.','Your system updater manages Faqieh updates.'),
      current: text('لديك أحدث إصدار.','Faqieh is up to date.'),
      checking: text('جارٍ التحقق من التحديثات…','Checking for updates…'),
      interrupted: text('توقّف التحقق من التحديثات. ستتم إعادة المحاولة عند عودة الاتصال.','Update check interrupted. Faqieh will retry when connected.'),
      deferred: text('سيُستأنف التحقق من التحديثات عند توفر اتصال غير محدود.','Updates will resume on an unmetered connection.'),
      space: text('حرّر مساحة على القرص ثم أعد التحقق من التحديثات.','Free up disk space, then check for updates again.'),
      development: text('نسخة تجريبية','Development build'),
      error: text('تعذّر إكمال التحديث. أعد المحاولة.','Update failed. Try again.'),
      installing: text('جارٍ تثبيت التحديث…','Installing update…')
    };
    const candidate = update.status === 'apt' && update.available ? ' · ' + update.available : '';
    output.textContent = failed || move || reopen || update.status === 'ready' ? update.version : update.version + ' · ' + labels[update.status] + candidate;
    if (update.preserved) {
      output.textContent += ' · ' + text('ملفات تحديث تعذّر التحقق منها محفوظة في','Unverified update files were kept in') +
        ' \u2066' + update.preserved + '\u2069';
    }
    const check = $('[data-update-check]');
    const preserved = $('[data-show-preserved]');
    if (preserved) preserved.hidden = !update.preserved;
    check.hidden = ['development','apt','ready','installing','restart'].includes(update.status);
    check.disabled = !online || update.status === 'checking';
  }
  const ready = $('#desktop-update');
  if (!failed && !move && !reopen && update.status !== 'ready') return ready?.remove();
  const available = update.available ?? '';
  if (ready?.dataset.status === update.status && ready.dataset.version === available) {
    if (retry && failure) toast(failure);
    return;
  }
  ready?.remove();
  const notice = document.createElement('aside');
  notice.id = 'desktop-update';
  notice.dataset.status = update.status;
  notice.dataset.version = available;
  notice.setAttribute('role','status');
  notice.textContent = reopen
    ? text('تم تحديث فقيه. أغلق التطبيق وافتحه مجددًا لاستخدام الإصدار الجديد.','Faqieh was updated. Quit and reopen it to use the new version.')
    : move ? destination : failed ? failure : text('تحديث فقيه جاهز','Faqieh update ready') + ' · ' + update.available;
  if (output) output.after(notice);
  else document.body.append(notice);
  if (update.status === 'installation_backup' || update.status === 'reinstall') {
    const show = document.createElement('button');
    show.dataset.showInstaller = '';
    show.textContent = text('عرض برنامج التثبيت في المجلد','Show Setup in folder');
    notice.append(show);
    return;
  }
  if (move || reopen) return;
  const restart = document.createElement('button');
  restart.dataset.installUpdate = '';
  restart.textContent = failed ? text('إعادة محاولة التثبيت','Retry installation') : text('إعادة التشغيل والتحديث','Restart and update');
  notice.append(restart);
}
