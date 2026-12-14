(() => {
  if (window.faqiehDesktop || window.top !== window) return;
  window.faqiehDesktop = true;
  const $ = (selector, root = document) => root.querySelector(selector);
  const all = selector => Array.from(document.querySelectorAll(selector));
  const text = (ar, en) => document.documentElement.lang === 'ar' ? ar : en;
  let state, checking = false;
  const local = () => document.body.hasAttribute('data-local');
  const root = '/_desktop/';
  const saved = '<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M6 9l4 4 8-9M4 15v4a1 1 0 0 0 1 1h14a1 1 0 0 0 1-1v-4"/></svg>';

  function toast(message) {
    let notice = $('#desktop-notice');
    if (!notice) {
      notice = document.createElement('div');
      notice.id = 'desktop-notice';
      notice.setAttribute('role', 'status');
      document.body.append(notice);
    }
    notice.textContent = message;
    clearTimeout(notice.timer);
    notice.timer = setTimeout(() => notice.remove(), 5000);
  }

  async function send(action, data = {}) {
    const response = await fetch(root + action, {
      method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(data)
    });
    const body = await response.json();
    if (!response.ok) throw Object.assign(new Error(body.error), body);
    return body;
  }

  const countLabel = n => n.toLocaleString(text('ar-EG','en'));
  const size = bytes => new Intl.NumberFormat(text('ar-EG','en'), {maximumFractionDigits:1}).format(
    bytes / (bytes >= 1e9 ? 1e9 : 1e6)) + (bytes >= 1e9 ? ' GB' : ' MB');

  function ask(message, label) {
    return new Promise(resolve => {
      const dialog = document.createElement('dialog');
      dialog.className = 'desktop-dialog';
      const description = document.createElement('p');
      description.textContent = message;
      dialog.append(description);
      const form = document.createElement('form');
      form.method = 'dialog';
      for (const [key, value] of [['accept',label],['cancel',text('إلغاء','Cancel')]]) {
        const button = document.createElement('button');
        button.textContent = value;
        button.value = key;
        form.append(button);
      }
      dialog.append(form);
      document.body.append(dialog);
      dialog.onclose = () => { resolve(dialog.returnValue === 'accept'); dialog.remove(); };
      dialog.showModal();
    });
  }

  async function playlist(id) {
    let offer = await send('playlist', {id});
    while (!offer.accepted) {
      const skipped = offer.skipped ? text('بلا صوتيات فقيه','Without Faqieh audio') + ' · ' + countLabel(offer.skipped) : '';
      const count = text('مواد متبقية','Remaining media') + ' · ' + countLabel(offer.count) + text(' من ',' of ') + countLabel(offer.total);
      const description = [count, size(offer.bytes), skipped].filter(Boolean).join('\n');
      if (!offer.count && offer.total === offer.skipped) return toast(description);
      if (!await ask(description, text('تنزيل قائمة التشغيل','Download playlist'))) return;
      offer = await send('playlist', {id, confirmation:offer.confirmation});
    }
    await refresh();
  }

  async function remove(data) {
    let offer = await send('remove', data);
    while (!offer.accepted) {
      const impact = offer.playlists.length ? text('ستفقد هذه القوائم الوصول إلى المادة دون اتصال','Offline access will be lost in these playlists') : '';
      const message = [text('إزالة التنزيل','Remove download') + ' · ' + countLabel(offer.count), size(offer.bytes), impact, ...offer.playlists].filter(Boolean).join('\n');
      if (!await ask(message, text('إزالة التنزيل','Remove download'))) return;
      offer = await send('remove', {...data, confirmation:offer.confirmation});
    }
    if (local()) location.replace(root + 'downloads');
    else await refresh();
  }

  let prompted = false;
  async function metered(next) {
    if (!next.approval) { prompted = false; return; }
    if (prompted) return;
    prompted = true;
    if (await ask(text('الاتصال محدود. هل تريد استئناف التنزيلات؟','Metered connection. Resume downloads?'),text('استئناف','Resume'))) {
      await send('metered');
    }
  }


  function navigation() {
    const header = $('[data-desktop-navigation]');
    if (!header || $('#connection')) return;
    const menu = document.createElement('details');
    menu.id = 'connection';
    menu.innerHTML = '<summary>' + text('دون اتصال','Offline') + '</summary><div>' +
      '<p data-outage>' + text('تعذّر الاتصال بفقيه','Can’t connect to Faqieh') + '</p>' +
      '<label><input type="checkbox" data-manual> ' + text('العمل دون اتصال','Work offline') + '</label>' +
      '<button data-retry>' + text('إعادة المحاولة','Retry') + '</button></div>';
    header.append(menu);
  }

  function draw(next) {
    if (state && next.generation !== state.generation && local() && !$('[data-study]')) {
      location.reload();
      return;
    }
    document.documentElement.toggleAttribute('data-readonly', next.readonly);
    const index = $('[data-indexed]');
    if (index && next.indexing) {
      const {done, total} = next.indexing;
      $('span', index).hidden = done === total;
      $('[data-progress]', index).textContent = countLabel(done) + text(' من ', ' of ') + countLabel(total);
      $('a', index).hidden = done <= Number(index.dataset.indexed);
    }
    const check = $('[data-check]');
    if (check) {
      check.disabled = next.feed === 'checking';
      if (state?.feed === 'checking' && !check.disabled) {
        if (next.feed === 'error') toast(text('تعذّر التحقق من التحديثات','Could not check for changes'));
        else location.reload();
      }
    }
    state = next;
    metered(next);
    const section = location.pathname.split("/")[2];
    if (local()) {
      const current = ["media", "queue"].includes(section) ? "downloads" : section;
      const active = all("#side-menu-drawer a").find(a => a.pathname === root + current);
      active?.setAttribute("aria-current", "page");
    }
    navigation();
    document.documentElement.toggleAttribute('data-disconnected', !next.online);
    all('[data-manual]').forEach(el => el.checked = next.manual);
    all('[data-retry]').forEach(el => el.disabled = next.manual);
    all('[data-outage]').forEach(el => el.hidden = next.manual);
    const entry = $('a[href="/_desktop/downloads"]');
    if (entry) {
      if (next.count) entry.dataset.count = next.count.toLocaleString(text('ar-EG','en'));
      else delete entry.dataset.count;
    }
    for (const button of all('[data-desktop-download=media]')) {
      const card = next.cards[button.dataset.id];
      button.original ||= button.innerHTML;
      button.label ||= button.title;
      let label = button.label, content = button.original;
      if (card?.saved_at) {
        label = text('تم التنزيل','Downloaded');
        content = saved;
      } else if (card) {
        label = text('إلغاء التنزيل','Cancel download');
        content = Math.floor(100 * card.bytes / card.total) + '%';
      }
      button.title = label;
      button.setAttribute('aria-label', label);
      if (button.innerHTML !== content) button.innerHTML = content;
      button.disabled = next.readonly || (!card && !next.online);
    }
    for (const row of all('[data-transfer]')) {
      const card = next.cards[row.dataset.transfer];
      if (card?.saved_at) row.remove();
      else if (card) {
        $('progress', row).value = card.bytes;
        if (card.state === 'failed' || card.state === 'space') {
          $('[data-failure]', row).textContent = card.state === 'failed' ? text('تعذّر التنزيل','Download failed') : text('مساحة التخزين غير كافية','Not enough space');
          const retry = $('[data-control=pause],[data-control=resume]', row);
          retry.dataset.control = 'resume';
          retry.textContent = text('إعادة المحاولة','Retry');
        }
      }
    }
    for (const list of all('[data-batch]')) {
      const remaining = list.querySelectorAll('[data-transfer]').length;
      const total = Number($('[data-coverage]',list).textContent.split('/').pop());
      $('[data-coverage]',list).textContent = (total - remaining) + ' / ' + total;
      if (!remaining) list.remove();
    }
  }

  async function refresh() {
    if (checking) return;
    checking = true;
    try {
      const ids = all('[data-desktop-download=media],[data-transfer]').map(e => e.dataset.id || e.dataset.transfer);
      const reading = location.pathname.match(/\/media\/(\d+)/)?.[1] || '';
      const res = await fetch(root + 'state?reading=' + reading + '&ids=' + [...new Set(ids)].join(','));
      if (res.ok) draw(await res.json());
    } finally { checking = false; }
  }

  async function click(event) {
    const button = event.target.closest('button,a');
    if (!button) return;
    const data = button.dataset;
    if (button.matches('[data-history]')) return history[data.history]();
    if (button.matches('[data-menu]')) {
      const expanded = $('#side-menu-drawer').toggleAttribute('data-expanded');
      button.setAttribute('aria-expanded', expanded);
    } else if (button.matches('[data-theme]')) {
      document.documentElement.classList.toggle('dark');
    } else if (button.matches('[data-language]')) {
      await send('language');
      location.reload();
    } else if (button.matches('[data-retry]')) {
      await send('retry');
      await refresh();
    } else if (button.matches('[data-existing],[data-move],[data-restore]')) {
      const action = button.hasAttribute('data-existing') ? 'open' : button.hasAttribute('data-move') ? 'move' : 'restore';
      button.disabled = true;
      try {
        const result = await send('library', {action});
        if (!result.canceled) location.replace(root + 'downloads');
      } finally { button.disabled = false; }
    } else if (button.matches('[data-check]')) {
      await send('check');
      state.feed = 'checking';
      button.disabled = true;
    } else if (button.matches('[data-select]')) {
      const select = $('[data-remove-many]').hidden;
      $('[data-remove-many]').hidden = !select;
      all('.select-row').forEach(el => el.hidden = !select);
      all('.media-card [data-desktop-download]').forEach(el => el.hidden = select);
    } else if (button.matches('[data-remove-many]')) {
      const ids = all('.select-row input:checked').map(input => input.value);
      if (ids.length) await remove({ids});
    } else if (button.matches('[data-remove-list]')) {
      await remove({playlist:data.removeList});
    } else if (button.matches('[data-retry-text]')) {
      await send('control', {id:data.retryText,action:'retry_text'});
      button.closest('p').remove();
    } else if (button.matches('[data-desktop-download=playlist]')) {
      event.preventDefault();
      button.disabled = true;
      try { await playlist(data.id); } finally { button.disabled = false; }
    } else if (button.matches('[data-desktop-download=media]')) {
      event.preventDefault();
      const id = data.id, card = state?.cards[id];
      button.disabled = true;
      try {
        if (card?.saved_at) {
          return await remove({ids:[id]});
        } else if (card) await send('control', {action:'cancel', id});
        else await send('download', {id});
        await refresh();
      } finally { button.disabled = false; }
    } else if (button.matches('[data-control]')) {
      const transfer = button.closest('[data-transfer]');
      const id = transfer?.dataset.transfer || button.closest('[data-batch]').dataset.batch;
      if (state.approval && data.control === 'resume') await send('metered');
      const owner = transfer?.closest('[data-batch]')?.dataset.batch;
      await send('control', {id, list:!transfer, owner, action:data.control});
      location.reload();
    } else if (button.matches('[data-panel]')) {
      all('[data-panel]').forEach(el => el.removeAttribute('aria-current'));
      button.setAttribute('aria-current','page');
      $('[data-passages]').hidden = data.panel !== 'transcripts';
      $('[data-private]').hidden = data.panel === 'transcripts';
    } else if (button.closest('[data-start]') && local()) {
      const player = $('audio');
      player.currentTime = Number(button.closest('[data-start]').dataset.start);
      await player.play();
    } else if (button.matches('a')) {
      const link = new URL(button.href, location.href);
      if (link.origin !== location.origin) return;
      const section = link.pathname.match(/^\/(?:ar|en)\/(speakers|channels|playlists|shorts|search|media)(?:\/(\d+))?/);
      if (!state?.online && (section || /^\/(ar|en)$/.test(link.pathname))) {
        event.preventDefault();
        event.stopImmediatePropagation();
        if (section?.[1] === 'shorts') return toast(text('هذه الميزة تتطلب اتصالًا بالإنترنت','Internet connection required'));
        if (section?.[1] === 'media' && !state?.cards[section[2]]?.saved_at)
          return toast(text('هذه المادة غير منزّلة','This media is not downloaded'));
        location.href = root + (section ? section.slice(1).filter(Boolean).join('/') : 'downloads') + link.search;
      }
    }
  }

  function playback() {
    const player = $('[data-study] audio');
    if (!player || player.dataset.bound) return;
    player.dataset.bound = 'true';
    const rows = all('[data-start]');
    let current;
    player.addEventListener('timeupdate', () => {
      const row = rows.find(e => player.currentTime >= +e.dataset.start && player.currentTime < +e.dataset.end);
      if (current === row) return;
      current?.removeAttribute('data-current');
      current = row;
      row?.setAttribute('data-current','');
      if (row) row.scrollIntoView({block:'nearest'});
    });
    const query = new URLSearchParams(location.search);
    if (query.has('t')) {
      player.currentTime = Number(query.get('t'));
      player.play().catch(() => {});
    }
  }

  const warn = error => toast(error?.shortfall ? text('المساحة الإضافية المطلوبة ','Additional space needed ') + size(error.shortfall) : text('تعذّر إكمال العملية. أعد المحاولة.','Could not finish. Try again.'));
  document.addEventListener('click', event => click(event).catch(warn), true);
  document.addEventListener('change', async event => {
    if (event.target.matches('[data-manual]')) {
      await send('offline', {value:event.target.checked});
      await refresh();
    }
  });
  document.addEventListener('keydown', event => {
    if (event.altKey && ['ArrowLeft','ArrowRight'].includes(event.key)) {
      event.preventDefault();
      history.go(event.key === 'ArrowLeft' ? -1 : 1);
    }
    if (event.key === '/' && local() && event.target.tagName !== 'INPUT') {
      event.preventDefault();
      $('input[name=q]').focus();
    }
  });
  document.addEventListener('turbo:load', refresh);
  document.addEventListener('turbo:frame-load', refresh);
  window.addEventListener('pageshow', refresh);
  setInterval(refresh, 1500);
  refresh();
  playback();
})();
