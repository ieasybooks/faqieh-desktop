(() => {
  if (window.faqiehDesktop || window.top !== window) return;
  window.faqiehDesktop = true;
  const $ = (selector, root = document) => root.querySelector(selector);
  const all = selector => Array.from(document.querySelectorAll(selector));
  const text = (ar, en) => document.documentElement.lang === 'ar' ? ar : en;
  let state, monitorPlayer, account, privacy, checking = false, switching = false, revision = 0;
  let changingLibrary = false;
  const playbackModule = import('/_desktop/playback.mjs');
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

  async function send(action, data = {}, headers = {}) {
    const response = await fetch(root + action, {
      method: 'POST', headers: {'Content-Type': 'application/json', ...headers}, body: JSON.stringify(data)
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
    if (prompted === next.approval || !next.prompt) return;
    prompted = next.approval;
    const approved = await ask(text('الاتصال محدود. هل تريد استئناف التنزيلات؟','Metered connection. Resume downloads?'),text('استئناف','Resume'));
    await send('metered', {approval:next.approval, approved});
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

  function appUpdate(update, online) {
    const output = $('[data-update-status]');
    if (output) {
      const labels = {
        apt: text('يتولّى مدير تحديثات النظام تحديث فقيه.','Your system updater manages Faqieh updates.'),
        current: text('لديك أحدث إصدار.','Faqieh is up to date.'),
        checking: text('جارٍ التحقق من التحديثات…','Checking for updates…'),
        development: text('نسخة تجريبية','Development build'),
        error: text('تعذّر إكمال التحديث. أعد المحاولة.','Update failed. Try again.'),
        ready: text('تحديث فقيه جاهز','Faqieh update ready'),
        installing: text('جارٍ تثبيت التحديث…','Installing update…')
      };
      const candidate = update.status === 'apt' && update.available ? ' · ' + update.available : '';
      output.textContent = update.status === 'ready' ? update.version : update.version + ' · ' + labels[update.status] + candidate;
      const check = $('[data-update-check]');
      check.hidden = ['development','apt','ready','installing'].includes(update.status);
      check.disabled = !online || update.status === 'checking';
    }
    const ready = $('#desktop-update');
    if (update.status !== 'ready') return ready?.remove();
    if (ready) return;
    const notice = document.createElement('aside');
    notice.id = 'desktop-update';
    notice.textContent = text('تحديث فقيه جاهز','Faqieh update ready') + ' · ' + update.available;
    const restart = document.createElement('button');
    restart.dataset.installUpdate = '';
    restart.textContent = text('إعادة التشغيل والتحديث','Restart and update');
    notice.append(restart);
    if (output) output.after(notice);
    else document.body.append(notice);
  }

  function draw(next) {
    if (!changingLibrary && state && next.generation !== state.generation && local() && !$('[data-study]')) {
      location.reload();
      return;
    }
    document.documentElement.toggleAttribute('data-readonly', next.readonly);
    for (const action of all('[data-move],[data-existing],[data-restore]')) action.disabled = changingLibrary || !!next.moving;
    const moving = $('[data-move-status]');
    if (moving) {
      moving.hidden = !next.moving;
      const phases = {
        copy: text('جارٍ نسخ المكتبة…','Copying library…'),
        verify: text('جارٍ التحقق من الملفات…','Verifying files…'),
        finish: text('جارٍ إكمال النقل…','Finishing the move…')
      };
      moving.textContent = phases[next.moving] || '';
    }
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
    monitorPlayer?.(next);
    account?.(next);
    privacy?.(next);
    metered(next).catch(warn);
    const resume = $('[data-approve-metered]');
    if (resume) resume.hidden = !next.approval;
    const section = location.pathname.split("/")[2];
    if (local()) {
      const current = ["media", "queue"].includes(section) ? "downloads" : section;
      const active = all("#side-menu-drawer a").find(a => a.pathname === root + current);
      active?.setAttribute("aria-current", "page");
    }
    navigation();
    appUpdate(next.update, next.connected);
    document.documentElement.toggleAttribute('data-disconnected', !next.online);
    all('[data-manual]').forEach(el => el.checked = next.manual);
    all('[data-retry]').forEach(el => el.disabled = next.manual);
    all('[data-outage]').forEach(el => el.hidden = next.manual);
    const open = $('[data-open-home]');
    if (open) open.hidden = !next.online || next.loadingHome;
    const incompatible = $('[data-incompatible]');
    if (incompatible) incompatible.hidden = !next.incompatible;
    const hint = $('[data-manual-hint]');
    if (hint) hint.hidden = !next.manual;
    searchScope(next).catch(warn);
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
        label = card.playlist_owned ? text('إدارة التنزيل','Manage download') : text('إلغاء التنزيل','Cancel download');
        content = Math.floor(100 * card.bytes / card.total) + '%';
      }
      const tile = button.closest('.media-card');
      if (tile && local()) {
        $('[data-pending-text]', tile).hidden = card?.transcript_failed !== 2;
        $('[data-failed-text]', tile).hidden = card?.transcript_failed !== 1;
      }
      button.title = label;
      button.setAttribute('aria-label', label);
      if (button.innerHTML !== content) button.innerHTML = content;
      button.disabled = next.readonly || (!card && !next.online);
    }
    if (next.spaceHeld) {
      for (const card of Object.values(next.cards)) if (card.state === 'queued') card.state = 'space';
    }
    for (const row of all('[data-transfer]')) {
      const card = next.cards[row.dataset.transfer];
      if (card?.saved_at) row.remove();
      else if (card) {
        $('progress', row).value = card.bytes;
        if (card.state === 'failed' || card.state === 'space') {
          const status = $('[data-failure]', row);
          status.hidden = card.state === 'space' && !!row.closest('[data-batch]');
          status.textContent = card.state === 'failed' ? text('تعذّر التنزيل','Download failed') : text('مساحة التخزين غير كافية','Not enough space');
          const retry = $('[data-control=pause],[data-control=resume]', row);
          retry.dataset.control = 'resume';
          retry.textContent = card.state === 'space' ? text('استئناف','Resume') : text('إعادة المحاولة','Retry');
        }
      }
    }
    for (const list of all('[data-batch]')) {
      const remaining = Array.from(list.querySelectorAll('[data-transfer]'));
      const total = Number(list.dataset.total);
      const done = countLabel(total - remaining.length);
      if (!remaining.length) {
        list.remove();
        continue;
      }
      if (remaining.some(row => next.cards[row.dataset.transfer]?.state === 'space')) {
        $('[data-batch-space]', list).hidden = false;
        const resume = $('.actions [data-control]', list);
        resume.dataset.control = 'resume';
        resume.textContent = text('استئناف','Resume');
      }
      const failed = remaining.every(row => next.cards[row.dataset.transfer]?.state === 'failed');
      const summary = failed
        ? text('اكتمل تنزيل ' + done + ' من ' + countLabel(total), 'Downloaded ' + done + ' of ' + countLabel(total))
        : done + ' / ' + countLabel(total);
      const coverage = $('[data-coverage]', list);
      if (coverage.textContent !== summary) coverage.textContent = summary;
    }
    const idle = $('[data-idle]');
    if (idle) {
      idle.hidden = next.count > 0;
      if (next.count && !$('[data-transfer]')) location.reload();
    }
  }

  async function refresh() {
    if (checking || switching) return;
    const current = revision;
    checking = true;
    try {
      const ids = all('[data-desktop-download=media],[data-transfer]').map(e => e.dataset.id || e.dataset.transfer);
      for (const link of all('[data-search-result-kind] a[href*="/media/"],[data-open-media]')) {
        const id = link.pathname.match(/\/media\/(\d+)/)?.[1];
        if (id) ids.push(id);
      }
      const reading = location.pathname.match(/\/media\/(\d+)/)?.[1] || '';
      if (reading) ids.unshift(reading);
      const pending = [...new Set(ids)];
      const res = await fetch(root + 'state?reading=' + reading + '&ids=' + pending.splice(0, 200).join(','));
      if (!res.ok) return;
      const next = await res.json();
      while (pending.length) {
        const extra = await fetch(root + 'state?ids=' + pending.splice(0,200).join(',')).then(r => r.json());
        Object.assign(next.cards, extra.cards);
      }
      if (current === revision) draw(next);
    } finally { checking = false; }
  }

  function toggleMenu(button) {
    const expanded = $('#side-menu-drawer').toggleAttribute('data-expanded');
    button.setAttribute('aria-expanded', expanded);
    button.setAttribute('aria-label', expanded ? button.dataset.collapseLabel : button.dataset.expandLabel);
  }

  async function click(event) {
    const expanded = $('[data-menu][aria-expanded=true]');
    if (expanded && !event.target.closest('#side-menu-drawer')) toggleMenu(expanded);
    const button = event.target.closest('button,a');
    if (!button) return;
    const data = button.dataset;
    if (button.matches('[data-update-check],[data-install-update]')) {
      button.disabled = true;
      try {
        const update = await send('update', {install:button.hasAttribute('data-install-update')});
        appUpdate(update, state.connected);
      } finally { button.disabled = false; }
      return;
    }
    if (button.matches('[data-approve-metered]')) {
      await send('metered', {approval:state.approval, approved:true});
      return refresh();
    }
    if (button.matches('[data-history]')) return history[data.history]();
    if (button.matches('[data-menu]')) {
      toggleMenu(button);
    } else if (button.matches('[data-theme]')) {
      const dark = document.documentElement.classList.toggle('dark');
      localStorage.setItem('theme', dark ? 'dark' : 'light');
    } else if (button.matches('[data-language]')) {
      await send('language');
      location.reload();
    } else if (button.matches('[data-retry]')) {
      await send('retry');
      await refresh();
    } else if (button.matches('[data-existing],[data-move],[data-restore]')) {
      if (changingLibrary || state?.moving) return;
      const action = button.hasAttribute('data-existing') ? 'open' : button.hasAttribute('data-move') ? 'move' : 'restore';
      changingLibrary = true;
      for (const item of all('[data-move],[data-existing],[data-restore]')) item.disabled = true;
      try {
        const result = await send('library', {action});
        if (!result.canceled) location.replace(root + 'downloads');
      } finally {
        changingLibrary = false;
        await refresh();
      }
    } else if (button.matches('[data-forget]')) {
      await send('forget');
      location.reload();
    } else if (button.matches('[data-global-search-trigger]') && state?.online === false) {
      event.stopImmediatePropagation();
      location.href = root + 'search';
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
      await refresh();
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
        } else if (card?.playlist_owned) {
          location.href = root + 'queue#media-' + id;
        } else if (card) await send('control', {action:'cancel', id});
        else await send('download', {id});
        await refresh();
      } finally { button.disabled = false; }
    } else if (button.matches('[data-control]')) {
      const transfer = button.closest('[data-transfer]');
      const id = transfer?.dataset.transfer || button.closest('[data-batch]').dataset.batch;
      const owner = transfer?.closest('[data-batch]')?.dataset.batch;
      await send('control', {id, list:!transfer, owner, action:data.control});
      location.reload();
    } else if (button.matches('[data-panel]')) {
      all('[data-panel]').forEach(el => el.removeAttribute('aria-current'));
      button.setAttribute('aria-current','page');
      $('[data-passages]').hidden = data.panel !== 'transcripts';
      $('[data-private]').hidden = data.panel === 'transcripts';
      if (state) privacy?.(state);
    } else if (button.closest('[data-start]') && local()) {
      const {playAt} = await playbackModule;
      await playAt($('audio'), Number(button.closest('[data-start]').dataset.start));
    } else if (button.matches('a')) {
      const link = new URL(button.href, location.href);
      if (link.origin !== location.origin) return;
      if (link.pathname === root + 'shorts' && !state?.online) {
        event.preventDefault();
        return toast(text('هذه الميزة تتطلب اتصالًا بالإنترنت','Internet connection required'));
      }
      if (state?.online && button.closest('#side-menu-drawer') && /^\/_desktop\/(speakers|channels|playlists)$/.test(link.pathname)) {
        event.preventDefault();
        location.href = '/' + state.lang + '/' + link.pathname.split('/').pop();
        return;
      }
      const section = link.pathname.match(/^\/(?:ar|en)\/(speakers|channels|playlists|shorts|search|media)(?:\/(\d+))?/);
      if (!state?.online && (section || /^\/(ar|en)$/.test(link.pathname))) {
        event.preventDefault();
        event.stopImmediatePropagation();
        if (section?.[1] === 'shorts') return toast(text('هذه الميزة تتطلب اتصالًا بالإنترنت','Internet connection required'));
        if (section?.[1] === 'media' && !state?.cards[section[2]]?.saved_at) {
          const result = await fetch(root + 'state?ids=' + section[2]).then(r => r.json());
          if (!result.cards[section[2]]?.saved_at) return toast(text('هذه المادة غير منزّلة','This media is not downloaded'));
        }
        if (section?.[2] && ['speakers','channels','playlists'].includes(section[1])) {
          const result = await fetch(root + 'available?kind=' + section[1] + '&ids=' + section[2]).then(r => r.json());
          if (!result.length) return toast(text('لا توجد مواد منزّلة هنا','No downloads here'));
        }
        let page = section?.[1] || 'downloads';
        if (section?.[2]) {
          if (page === 'media') page += '/' + section[2];
          else link.searchParams.set('id', section[2]);
        }
        location.href = root + page + link.search;
      }
    }
  }

  async function searchScope(next) {
    if (local()) return;
    const panels = all('[data-search-response-url]').filter(panel => panel.getClientRects().length);
    let offer = $('[data-search-saved]');
    if (!panels.length || next.online) {
      offer?.remove();
      all('[data-unavailable]').forEach(row => row.removeAttribute('data-unavailable'));
      return;
    }
    if (!offer) {
      offer = document.createElement('a');
      offer.dataset.searchSaved = '';
      offer.dataset.turbo = 'false';
      offer.textContent = text('البحث في التنزيلات','Search downloads');
      (panels[0].closest('dialog') || document.body).append(offer);
    }
    const params = new URL(panels[0].dataset.searchResponseUrl, location.href).searchParams;
    params.delete('_search_request');
    params.delete('page');
    offer.href = root + 'search?' + params;
    for (const kind of ['speakers','channels','playlists']) {
      const names = new Map();
      for (const row of all('[data-search-result-kind]')) {
        const link = $('a[href*="/' + kind + '/"]',row);
        if (!link || !row.dataset.searchResultKind.startsWith(kind.slice(0,-1))) continue;
        names.set(row, Number(link.pathname.split('/').pop()));
      }
      if (names.size) {
        const ids = [...new Set(names.values())], available = new Set();
        while (ids.length) {
          const url = root + 'available?kind=' + kind + '&ids=' + ids.splice(0,200).join(',');
          (await fetch(url).then(r=>r.json())).forEach(id => available.add(id));
        }
        if (state !== next) return;
        names.forEach((id,row) => row.toggleAttribute('data-unavailable', !available.has(id)));
      }
    }
    for (const row of all('[data-search-result-kind]')) {
      const id = $('a[href*="/media/"]', row)?.pathname.match(/\/media\/(\d+)/)?.[1];
      if (id) row.toggleAttribute('data-unavailable', !next.cards[id]?.saved_at);
    }
  }

  async function loadOptions(section, append = false) {
    const params = new URLSearchParams({key:section.dataset.choices, q:$('input',section).value});
    if (append) params.set('after', section.dataset.after);
    const request = section.request = fetch(root + 'choices?' + params);
    const rows = await (await request).json();
    if (request !== section.request) return;
    const select = $('select',section);
    if (!append) Array.from(select.options).filter(o => !o.selected).forEach(o => o.remove());
    const pinned = new Set(Array.from(select.options).map(o => o.value));
    for (const row of rows) {
      if (!pinned.has(String(row.id))) select.add(new Option(row.title, row.id));
    }
    section.dataset.after = rows.at(-1)?.id || 0;
    $('[data-more]',section).hidden = rows.length < 100;
  }

  for (const section of all('[data-choices]')) {
    section.closest('details').addEventListener('toggle', e => {
      if (e.target.open) loadOptions(section).catch(warn);
    });
    $('input', section).addEventListener('input', () => {
      clearTimeout(section.timer);
      section.timer = setTimeout(() => loadOptions(section).catch(warn), 200);
    });
    $('[data-more]', section).onclick = () => loadOptions(section, true).catch(warn);
  }

  document.addEventListener('submit', event => {
    const form = event.target;
    if (form.matches('[data-filter-form]')) {
      event.preventDefault();
      const params = new URLSearchParams(new FormData(form));
      for (const key of ['duration_min','duration_max']) {
        if (params.get(key)) params.set(key, 60 * Number(params.get(key)));
      }
      for (const [name,value] of [...params]) if (!value) params.delete(name);
      if ((params.has('duration_max') && Number(params.get('duration_min')) > Number(params.get('duration_max'))) ||
          (params.has('published_to') && params.has('published_from') && params.get('published_from') > params.get('published_to')))
        return toast(text('تحقق من ترتيب القيم','Check the range'));
      location.href = form.action + '?' + params;
    } else if (local() && form.closest('[data-desktop-navbar]') && location.pathname === root + 'search') {
      event.preventDefault();
      const params = new URLSearchParams(location.search);
      params.set('q', form.elements.q.value);
      params.delete('page');
      location.href = form.action + '?' + params;
    }
  });

  const queued = location.hash.match(/^#media-(\d+)$/);
  if (queued) {
    const row = $('[data-batch] [data-transfer="' + queued[1] + '"]');
    if (row) {
      row.closest('details').open = true;
      row.scrollIntoView({block:'center'});
      $('button', row).focus({preventScroll:true});
    }
  }

  function playback(playAt) {
    const player = $('[data-study] audio');
    if (!player || player.dataset.bound) return;
    player.dataset.bound = 'true';
    let rows = all('[data-start]');
    document.addEventListener('transcript-changed', () => { rows = all('[data-start]'); });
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
    if (query.has('t')) playAt(player, Number(query.get('t'))).catch(warn);
  }

  const warn = error => toast(error?.shortfall ? text('المساحة الإضافية المطلوبة ','Additional space needed ') + size(error.shortfall) : text('تعذّر إكمال العملية. أعد المحاولة.','Could not finish. Try again.'));
  document.addEventListener('click', event => click(event).catch(warn), true);
  document.addEventListener('change', async event => {
    if (event.target.matches('[data-manual]')) {
      const value = event.target.checked;
      switching = true;
      revision++;
      if (value && state) draw({...state, manual:true, online:false, approval:false});
      try { await send('offline', {value}); }
      catch (error) { warn(error); }
      finally { switching = false; }
      await refresh();
    }
  });
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape') {
      const expanded = $('[data-menu][aria-expanded=true]');
      if (expanded) {
        toggleMenu(expanded);
        expanded.focus();
      }
    }
    if ((event.altKey && ['ArrowLeft','ArrowRight'].includes(event.key)) || (event.metaKey && ['[',']'].includes(event.key))) {
      event.preventDefault();
      history.go(['ArrowLeft','['].includes(event.key) ? -1 : 1);
    }
    if (event.key === '/' && local() && event.target.tagName !== 'INPUT') {
      event.preventDefault();
      $('input[name=q]').focus();
    }
  });
  document.addEventListener('turbo:load', refresh);
  document.addEventListener('turbo:frame-load', refresh);
  window.addEventListener('pageshow', refresh);
  window.addEventListener('online', () => {
    if (!state?.manual) send('retry').then(refresh).catch(refresh);
  });
  setInterval(refresh, 1500);
  refresh();
  if (local()) document.documentElement.classList.toggle('dark', localStorage.getItem('theme') === 'dark');
  playbackModule.then(({installPlayback, playAt}) => {
    monitorPlayer = installPlayback({send,ask,text});
    playback(playAt);
    if (state) monitorPlayer(state);
  }).catch(warn);
  import('/_desktop/privacy.js').then(({installPrivacy}) => {
    privacy = installPrivacy({text, toast, refresh});
    if (state) privacy(state);
  }).catch(warn);
  import('/_desktop/account.js').then(({installAccount}) => {
    account = installAccount({send, text, toast, warn});
    if (state) account(state);
  }).catch(warn);
  import('/_desktop/study.js').then(({install}) => install({send, text, toast, warn, state:()=>state})).catch(warn);
})();
