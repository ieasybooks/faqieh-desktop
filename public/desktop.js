(() => {
  if (window.faqiehDesktop || window.top !== window) return;
  // Back can move to another entry before this deferred script or Turbo
  // starts, including a second Back during a full history traversal.
  const navigation = performance.getEntriesByType('navigation')[0];
  // Some web views never report cancellation after an empty response.
  // A slow redirect can also outlive this timer.
  const navigationTimeout = 30000;
  const text = (ar, en) => document.documentElement.lang === 'ar' ? ar : en;
  let restoring, checking;
  let departing, departureTimer, departureState, stay;
  // A corrective traversal can consume popstate before other listeners.
  function supersedeSignOut() {
    // A new selection takes ownership without restarting the deadline or
    // removing an existing Stay choice for a same-document fragment.
    if (departing) departing = {...departing, body:document.body};
  }
  window.addEventListener('popstate', supersedeSignOut);
  let controls = new AbortController();
  // Consume the marker on every arrival. A second traversal before this
  // script runs can already have selected a different entry.
  const storageKey = 'faqieh-startup-reload';
  const entryKey = () => window.navigation?.currentEntry?.key || history.state?.turbo?.restorationIdentifier || history.state?.faqiehEntry;
  let retried;
  try {
    retried = sessionStorage.getItem(storageKey);
    sessionStorage.removeItem(storageKey);
  } catch {}
  if (navigation?.type === 'reload' || navigation?.type === 'back_forward') {
    const address = href => {
      const url = new URL(href);
      url.searchParams.delete('desktop_recording');
      return url.pathname + url.search;
    };
    const loaded = address(navigation.name);
    const suspended = [];
    // The selected entry already owns the address. Keep the outgoing
    // document inert until the browser commits the replacement, including
    // while a manual retry is in flight. A modal still permits Back/Forward.
    let recoveryTimer, dialog, retry;
    function offerRetry() {
      clearTimeout(recoveryTimer);
      retry.disabled = false;
      retry.textContent = text('إعادة محاولة تحميل الصفحة','Retry loading this page');
    }
    function loading() {
      clearTimeout(recoveryTimer);
      retry.disabled = true;
      retry.textContent = text('جارٍ تحميل الصفحة…','Loading page…');
      recoveryTimer = setTimeout(offerRetry, navigationTimeout);
    }
    function reload() {
      loading();
      location.reload();
    }
    function suspend() {
      if (!dialog?.isConnected) {
        dialog = document.createElement('dialog');
        dialog.id = 'desktop-retry-page';
        dialog.ariaLive = 'polite';
        dialog.oncancel = event => event.preventDefault();
        retry = document.createElement('button');
        retry.type = 'button';
        retry.onclick = reload;
        dialog.append(retry);
        document.body.append(dialog);
      }
      if (!dialog.open) dialog.showModal();
    }
    const restore = event => {
      const selected = address(location.href);
      if (!restoring && (window.Turbo || selected === loaded)) return;
      // Forward can overtake a corrective Back reload. Even a return to the
      // original player needs to supersede that request with a fresh page.
      event?.stopImmediatePropagation();
      // A same-path traversal (even just another passage) can also cancel
      // the pending request. Reload the newly selected entry in that case.
      restoring = true;
      suspend();
      cancelPoll();
      controls.abort();
      document.documentElement.dataset.desktopReloading = '';
      // Prevent eager requests from the abandoned page during Turbo startup.
      for (const frame of document.querySelectorAll('turbo-frame[src]:not([disabled])')) {
        suspended.push(frame);
        frame.setAttribute('disabled', '');
      }
      // Older web views can have neither the Navigation API nor Turbo
      // state. Give only this entry a key without persisting its URL.
      if (!entryKey()) {
        const key = globalThis.crypto?.randomUUID?.() ?? Date.now() + '-' + Math.random();
        try { history.replaceState({...history.state, faqiehEntry:key}, ''); } catch {}
      }
      if (!event && navigation.type === 'reload' && retried && retried === entryKey()) return offerRetry();
      reload();
    };
    window.addEventListener('popstate', restore);
    window.addEventListener('pagehide', () => {
      clearTimeout(recoveryTimer);
      if (restoring && entryKey()) {
        try { sessionStorage.setItem(storageKey, entryKey()); } catch {}
      }
    });
    window.addEventListener('pageshow', event => {
      if (!event.persisted || !restoring) return;
      if (address(location.href) !== loaded || !window.Turbo) return offerRetry();
      dialog.remove();
      restoring = null;
      for (const frame of suspended.splice(0)) frame.removeAttribute('disabled');
      delete document.documentElement.dataset.desktopReloading;
    });
    // An abort may mean another link or cross-document Back is pending.
    // Only a new selection or the reader can request another reload.
    window.navigation?.addEventListener('navigateerror', () => {
      if (restoring) offerRetry();
    });
    window.navigation?.addEventListener('navigate', event => {
      if (restoring && !event.destination?.sameDocument) loading();
    });
    document.addEventListener('turbo:load', () => {
      if (!restoring) window.removeEventListener('popstate', restore);
    }, {once:true});
    restore();
  }
  const $ = (selector, root = document) => root.querySelector(selector);
  const all = selector => Array.from(document.querySelectorAll(selector));
  let state, monitorPlayer, account, privacy, switching = false, revision = 0;
  let changingLibrary = false, replacingPage = false;
  // WebKit remembers a cancelled import even when a 204 keeps the page.
  // Retry unfinished modules on the next state response. Installed modules
  // keep their listeners and share a single playback instance across retries.
  const interrupted = new Set();
  // WKWebView can cancel imports on a form POST without firing beforeunload.
  // Observe at window after Turbo and the in-page submit handlers have run.
  function submitsHere(event) {
    if (event.defaultPrevented) return false;
    const method = event.submitter?.getAttribute('formmethod') ?? event.target.method;
    const target = event.submitter?.getAttribute('formtarget') ?? event.target.target;
    return !/^dialog$/i.test(method) && (!target || /^_(self|parent|top)$/i.test(target));
  }
  // On the saved player WebKit can cancel its initial audio load and then
  // reject every module request if navigation started before pageshow.
  // The exported tabs start independently of the playback controller.
  const readerReady = document.body.hasAttribute('data-local') && $('[data-study]') &&
    document.readyState !== 'complete' && new Promise(resolve => {
      window.addEventListener('pageshow', resolve, {once:true});
      // An interrupted document load need not deliver pageshow.
      setTimeout(resolve, 1000);
    });
  function desktopModule(file, install, dependency) {
    let pending, attempt = 0;
    function interrupt(event) {
      if (!pending || (event.type === 'submit' && !submitsHere(event))) return;
      pending = null;
      attempt++;
      if (install) interrupted.add(load);
      else controls.abort();
    }
    function load() {
      if (pending) return pending;
      window.addEventListener('submit', interrupt);
      window.addEventListener('beforeunload', interrupt);
      const current = attempt;
      const url = '/_desktop/' + file + (attempt ? '?retry=' + attempt : '');
      const source = readerReady ? readerReady.then(() => current === attempt && import(url)) : import(url);
      pending = Promise.all([source, dependency?.()]).then(([module, shared]) => {
        if (current === attempt) {
          window.removeEventListener('submit', interrupt);
          window.removeEventListener('beforeunload', interrupt);
          install?.(module, shared);
        }
        return module;
      });
      if (install) pending.catch(error => { if (current === attempt) warn(error); });
      return pending;
    }
    if (install) load();
    return load;
  }
  const chrome = desktopModule('chrome.js');
  const showDialog = async options => (await chrome()).showDialog(options);
  const local = () => document.body.hasAttribute('data-local');
  // WebKit can drop even a keepalive POST at unload. The next document
  // can finish it for this account version only. No identity is stored.
  const signOutKey = 'faqieh-signout';
  let interruptedSignOut, unloading, leftDocument = false;
  function checkSignOut() {
    let version;
    try { version = sessionStorage.getItem(signOutKey); } catch {}
    interruptedSignOut = version && {version, failures:0, retryAt:0};
    if (version && version === document.body.dataset.accountVersion) {
      delete document.documentElement.dataset.offlineAccount;
      document.documentElement.dataset.privacyLock = '';
    }
  }
  checkSignOut();
  function forgetSignOut(version) {
    try {
      if (sessionStorage.getItem(signOutKey) === version) sessionStorage.removeItem(signOutKey);
    } catch {}
  }
  function rememberSignOut(version) {
    if (version == null) return;
    try { sessionStorage.setItem(signOutKey, version); } catch {}
  }
  // A keepalive can lose its reply even if a 204 leaves us on this page.
  // Bound both the first submission and recovery so an explicit retry
  // and the independent account check can still run.
  async function postSignOut(accountVersion) {
    const request = new AbortController();
    let timer;
    try {
      // WebKit can also leave an aborted keepalive promise unsettled.
      const timeout = new Promise((_, reject) => {
        timer = setTimeout(() => {
          reject(new Error('Sign-out response timed out'));
          request.abort();
        }, 4000);
      });
      return await Promise.race([send('signout', {accountVersion}, {}, request.signal), timeout]);
    } finally { clearTimeout(timer); }
  }
  async function signOut(accountVersion) {
    if (unloading) delete unloading.retry;
    rememberSignOut(accountVersion);
    try {
      await postSignOut(accountVersion);
      forgetSignOut(accountVersion);
    } catch (error) {
      // Back can still be loading when the transport fails. Keep this
      // attempt in memory until pagehide confirms the departure. A 204
      // followed by a separate reload must never replay a failed action.
      if (unloading && !error.status) unloading.retry = accountVersion;
      if (!leftDocument || error.status) forgetSignOut(accountVersion);
      throw error;
    }
  }
  // A state change can reload Settings or Downloads. Let an in-flight
  // document navigation finish first, including a slow redirect to Home.
  function depart() {
    stay?.remove();
    const departure = {body: document.body};
    departing = departure;
    cancelPoll();
    clearTimeout(departureTimer);
    departureTimer = setTimeout(pollDuringDeparture, navigationTimeout);
    return () => departing === departure;
  }
  function pollDuringDeparture() {
    if (!departing) return;
    // Neither an abort nor a timeout proves the user stayed. A slower
    // replacement can already be on its way when a request is cancelled.
    clearTimeout(departureTimer);
    departureTimer = null;
    refresh();
  }
  function pollAfterSignOut() {
    if (departing) return pollDuringDeparture();
    if (leftDocument) return;
    // A completed Turbo visit may have a pre-sign-out poll in flight.
    cancelPoll();
    refresh();
  }
  function endDeparture() {
    clearTimeout(departureTimer);
    departureTimer = null;
    departing = null;
    departureState = null;
    stay?.remove();
    stay = null;
  }
  function resumePolling() {
    if (!departing) return;
    endDeparture();
    refresh();
  }
  function deferReload(changedAccount) {
    if (!departing) return false;
    if (changedAccount) {
      // Protect the old sidebar even if the privacy module is still loading.
      document.documentElement.dataset.privacyLock = '';
      departureState = changedAccount;
      account?.(changedAccount);
      privacy?.(changedAccount, {departing:true});
      document.documentElement.toggleAttribute('data-disconnected', changedAccount.online === false);
    }
    if (!stay?.isConnected) {
      stay = document.createElement('button');
      stay.id = 'desktop-stay';
      stay.type = 'button';
      stay.textContent = text('البقاء في هذه الصفحة','Stay on this page');
      stay.onclick = () => {
        window.stop();
        resumePolling();
      };
      document.body.append(stay);
    }
    return true;
  }
  // A sign-out also pauses live searches pinned to Downloads. Ordinary
  // live form submissions can return 204 and must keep polling.
  window.addEventListener('beforeunload', () => {
    unloading = {};
    if (local() || departing) depart();
  });
  document.addEventListener('turbo:before-visit', supersedeSignOut);
  window.navigation?.addEventListener('navigateerror', () => {
    unloading = null;
    pollDuringDeparture();
  });
  const root = '/_desktop/';
  const saved = '<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M6 9l4 4 8-9M4 15v4a1 1 0 0 0 1 1h14a1 1 0 0 0 1-1v-4"/></svg>';

  // A live page can switch to the library without a navigation. Keep that
  // scope through reconnect until the reader explicitly opens full search.
  let recent = document.body.dataset.recentSearches || '[]';
  let savingRecent = 0;
  const searchStorage = {
    getItem: () => recent,
    setItem(_, value) {
      recent = value;
      const accountVersion = state?.accountVersion ?? document.body.dataset.accountVersion;
      savingRecent++;
      revision++;
      send('recent', {queries: JSON.parse(value), accountVersion}).catch(warn).finally(() => savingRecent--);
    },
    removeItem() { this.setItem(null, '[]'); }
  };
  const savedSearch = () => $('[data-global-search-url-value^="/_desktop/"]');
  let providePlayback, provideStudy;
  window.faqiehDesktop = {
    playback:new Promise(resolve => { providePlayback = resolve; }),
    studyReady:new Promise(resolve => { provideStudy = resolve; }),
    openExternal(url) { send('external', {url}).catch(warn); },
    preparePlayer,
    get searchStorage() {
      if (local() || state?.online === false || savedSearch()) return searchStorage;
    }
  };

  function searchDownloads(workspace) {
    if (!workspace || local() || workspace.dataset.globalSearchUrlValue.startsWith(root)) return;
    workspace.dataset.globalSearchUrlValue = root + 'search/results?from_live=1';
    for (const section of workspace.querySelectorAll('[data-filter-section-url-value]')) {
      section.dataset.filterSectionUrlValue = root + 'search/filters/' + section.dataset.filter;
      section.dispatchEvent(new CustomEvent('search-filters:stale'));
    }
    const expand = $('.global-search-expand', workspace);
    if (expand) {
      expand.href = root + 'search';
      expand.dataset.turbo = 'false';
      expand.dataset.action = 'global-search#prepareLink';
    }
  }

  // The collection search can fire after reconnect. Pin both typing and
  // Enter to the library before the controller starts its debounce.
  function searchCollection(form) {
    if (!form?.matches('[data-controller~="search-form"]') || local()) return;
    const url = new URL(form.action);
    const collection = url.pathname.match(/^\/(?:(?:ar|en)\/)?(speakers|channels|playlists)(?:\/(\d+))?\/?$/);
    if (url.origin !== location.origin || !collection) return;
    const [, section, id] = collection;
    form.action = root + section;
    // search-form uses the form action for frame visits, the live URL otherwise.
    form.dataset.turboFrame = '_top';
    form.dataset.localCollection = '';
    if (id) form.prepend(Object.assign(document.createElement('input'), {type:'hidden', name:'id', value:id}));
  }

  document.addEventListener('input', event => {
    if (state?.online !== false) return;
    searchDownloads(event.target.closest('[data-global-search-url-value]'));
    searchCollection(event.target.form);
  }, true);
  document.addEventListener('submit', event => {
    if (state?.online === false) searchCollection(event.target);
  }, true);
  // A delayed online response can morph the form while Turbo keeps the
  // focused draft. Protect its local destination even after Back restores it.
  document.addEventListener('turbo:before-morph-element', event => {
    if (event.target.matches('form[data-local-collection]')) event.preventDefault();
  });
  document.addEventListener('turbo:frame-load', event => {
    const workspace = event.target.closest('[data-global-search-url-value]');
    if ($('[data-saved-results]', event.target)) searchDownloads(workspace);
    if (!workspace || event.target.dataset.panel !== 'transcript') return;
    // A list opened during indexing keeps its filter options on the same index.
    const standard = !!$('[data-standard-search]', event.target);
    for (const section of workspace.querySelectorAll('[data-filter-section-url-value]')) {
      const path = section.dataset.filterSectionUrlValue;
      if (!path.startsWith(root + 'search/filters/')) continue;
      const url = new URL(path, location.origin);
      if (url.searchParams.has('_standard') === standard) continue;
      if (standard) url.searchParams.set('_standard', '1');
      else url.searchParams.delete('_standard');
      section.dataset.filterSectionUrlValue = url.pathname + url.search;
      section.dispatchEvent(new CustomEvent('search-filters:stale'));
    }
  });

  function toast(message) {
    if (window.toast) return window.toast(message);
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

  async function send(action, data = {}, headers = {}, signal) {
    const response = await fetch(root + action, {
      method: 'POST', signal, keepalive: action === 'recent' || action === 'signout',
      headers: {'Content-Type': 'application/json', ...headers}, body: JSON.stringify(data)
    });
    if (response.ok) return response.json();
    const body = await response.json().catch(() => null);
    throw Object.assign(new Error(body?.error), body, {status:response.status});
  }

  const countLabel = n => n.toLocaleString(text('ar-EG','en'), {useGrouping:false});
  const size = bytes => new Intl.NumberFormat(text('ar-EG','en'), {minimumFractionDigits:1, maximumFractionDigits:1, useGrouping:false}).format(
    bytes / (bytes >= 1e9 ? 1e9 : 1e6)) + (bytes >= 1e9 ? ' GB' : ' MB');

  async function ask(message, label, options = {}) {
    const title = text('اتصال محدود','Metered connection');
    const dialog = await showDialog({title, message, label, ...options});
    return new Promise(resolve => dialog.addEventListener('close', () => resolve(dialog.returnValue === 'accept'), {once:true}));
  }

  async function playlist(id) {
    let offer = await send('playlist', {id});
    while (!offer.accepted) {
      const skipped = offer.skipped ? text('بلا صوتيات فقيه','Without Faqieh audio') + ' (' + countLabel(offer.skipped) + ')' : '';
      const count = text('مواد متبقية','Remaining media') + ' (' + countLabel(offer.count) + text(' من ',' of ') + countLabel(offer.total) + ')';
      if (!offer.count && offer.total === offer.skipped) return toast(skipped || count);
      const title = text('تنزيل قائمة التشغيل','Download playlist');
      if (!await ask(skipped, text('تنزيل','Download'), {title, size:size(offer.bytes), sizeLabel:count})) return;
      offer = await send('playlist', {id, confirmation:offer.confirmation});
    }
    await refresh();
  }

  async function remove(data) {
    let offer = await send('remove', data);
    while (!offer.accepted) {
      const impact = offer.playlists.length ? text('ستفقد هذه القوائم الوصول إلى المادة دون اتصال','Offline access will be lost in these playlists') : '';
      const title = text('إزالة التنزيل','Remove download') + ' (' + countLabel(offer.count) + ')';
      const sizeLabel = text('المساحة المستردة','Space freed');
      if (!await ask(impact, text('إزالة التنزيل','Remove download'), {title, sizeLabel, size:size(offer.bytes), danger:true, items:offer.playlists})) return;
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


  function draw(next) {
    if (restoring || departureTimer) return;
    for (const load of interrupted) load();
    interrupted.clear();
    const rendered = document.body.dataset.accountVersion;
    const stale = rendered != null && rendered !== String(next.accountVersion);
    const switchedAccount = stale || (state && state.accountVersion !== next.accountVersion);
    document.documentElement.toggleAttribute('data-offline-account', next.online === false && !!next.signedIn && !stale);
    if (stale || next.online === false || (!next.signedIn && document.body.hasAttribute('data-private-page'))) {
      document.documentElement.dataset.privacyLock = '';
    }
    if (next.online !== null && 'accountPending' in document.body.dataset) {
      delete document.body.dataset.accountPending;
      if (!stale && next.online && next.signedIn) document.body.dispatchEvent(new Event('faqieh:account-confirmed'));
    }
    if (switchedAccount && deferReload(next)) return;
    if (next.online && !next.signedIn && document.body.hasAttribute('data-private-page')) {
      if (deferReload(next)) return;
      window.Turbo?.cache.clear();
      depart();
      const url = new URL(location.href);
      url.searchParams.delete('desktop_recording');
      location.replace('/' + next.lang + '/users/sign_in?return_to=' + encodeURIComponent(url.pathname + url.search + url.hash));
      return;
    }
    if (departing && !local() && next.online && 'privacyLock' in document.documentElement.dataset) deferReload();
    if (switchedAccount && !local() && savedSearch()) {
      const overlay = $('#global-search-overlay');
      if (!overlay) {
        window.Turbo?.cache.clear();
        location.replace(root + 'search');
        return;
      }
      overlay.close();
      const input = $('[data-global-search-target=input]', overlay);
      input.value = '';
      input.dispatchEvent(new Event('input', {bubbles:true}));
    }
    if (local() && document.body.dataset.accountVersion !== String(next.accountVersion)) {
      if (deferReload(next)) return;
      delete document.body.dataset.accountVersion;
      history.replaceState(null, '');
      if (document.body.dataset.local === 'search') location.replace(root + 'search');
      else location.reload(); // Replacing the same URL with a fragment only scrolls.
      return;
    }
    if (!changingLibrary && state && next.generation !== state.generation && local() && !$('[data-study]')) {
      if (!deferReload()) location.reload();
      return;
    }
    document.documentElement.toggleAttribute('data-readonly', next.readonly);
    for (const action of all('[data-move],[data-existing],[data-restore],[data-create-library]')) action.disabled = changingLibrary || !!next.moving;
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
    for (const index of all('[data-indexed]')) {
      if (!next.indexing) continue;
      const {done, total} = next.indexing;
      $('span', index).hidden = done === total;
      $('[data-progress]', index).textContent = countLabel(done) + text(' من ', ' of ') + countLabel(total);
      $('[data-refresh-results]', index).hidden = done <= Number(index.dataset.indexed);
    }
    const check = $('[data-check-feed]');
    if (check) {
      check.disabled = next.feed === 'checking';
      if (state?.feed === 'checking' && !check.disabled) {
        if (next.feed === 'error') toast(text('تعذّر التحقق من التحديثات','Could not check for changes'));
        else {
          if (deferReload()) return;
          location.reload();
        }
      }
    }
    const historyChanged = state && (next.online !== state.online || switchedAccount);
    if (!savingRecent || next.accountVersion !== state?.accountVersion) recent = JSON.stringify(next.recent);
    state = next;
    if (historyChanged) {
      for (const workspace of all('[data-global-search-url-value]')) {
        workspace.dispatchEvent(new CustomEvent('recent-searches:cleared'));
      }
    }
    monitorPlayer?.(next);
    account?.(next);
    privacy?.(next, {departing:!!departing});
    metered(next).catch(warn);
    const resume = $('[data-approve-metered]');
    if (resume) resume.hidden = !next.approval;
    if (local()) {
      const current = document.body.dataset.local;
      const active = all("#side-menu-drawer a").find(a => a.pathname === root + current);
      active?.setAttribute("aria-current", "page");
    }
    if (local()) $('[data-source-tab=video]')?.setAttribute('aria-disabled', String(!next.online));
    if (controls.signal.aborted) controls = new AbortController();
    const {signal} = controls;
    chrome().then(ui => {
      if (signal.aborted) return;
      const update = next.restart ? {...next.update, status:'restart', available:next.update.version} : next.update;
      ui.appUpdate(update, next.connected, {text, toast});
      return ui.navigation(next, signal);
    }).catch(error => { if (!signal.aborted) warn(error); });
    document.documentElement.toggleAttribute('data-disconnected', next.online === false);
    all('[data-manual]').forEach(el => el.checked = next.manual);
    all('[data-retry]').forEach(el => el.disabled = next.manual);
    const open = $('[data-open-home]');
    if (open) open.hidden = !next.online || next.loadingHome;
    const incompatible = $('[data-incompatible]');
    if (incompatible) incompatible.hidden = !next.incompatible;
    const hint = $('[data-manual-hint]');
    if (hint) hint.hidden = !next.manual;
    if (next.online !== null) searchScope(next).catch(warn);
    drawTransfers(next);
    if (next.saved && $('[data-empty-hint]')) {
      if (!deferReload()) location.replace(root + 'downloads');
      return;
    }
    if (next.count && $('[data-idle]') && !$('[data-transfer]') && !deferReload()) location.reload();
  }

  // Local progress can keep updating while sign-out recovery conceals
  // the outgoing account. Leave navigation and private tools to draw().
  let transferCards;
  function drawTransfers(next) {
    transferCards = next.cards;
    const entry = $('a[href="/_desktop/downloads"]');
    if (entry) {
      if (next.count) entry.dataset.count = countLabel(next.count);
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
      const tile = button.closest('[data-saved-card]');
      if (tile && local()) {
        $('[data-pending-text]', tile).hidden = card?.transcript_failed !== 2;
        $('[data-failed-text]', tile).hidden = card?.transcript_failed !== 1;
      }
      button.toggleAttribute('data-downloaded', !!card?.saved_at);
      button.title = card?.saved_at ? '' : label;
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
        const progress = $('progress', row);
        progress.value = card.bytes;
        const amount = $('[data-byte-progress]', row);
        const bytes = size(card.bytes) + ' / ' + size(progress.max);
        if (amount.textContent !== bytes) amount.textContent = bytes;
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
        const resume = $('[data-controls] [data-control]', list);
        resume.dataset.control = 'resume';
        resume.textContent = text('استئناف','Resume');
      }
      const failed = remaining.every(row => next.cards[row.dataset.transfer]?.state === 'failed');
      const summary = failed
        ? text('اكتمل تنزيل ' + done + ' من ' + countLabel(total), 'Downloaded ' + done + ' of ' + countLabel(total))
        : done + text(' من ', ' of ') + countLabel(total);
      $('progress', list).value = total - remaining.length;
      const coverage = $('[data-coverage]', list);
      if (coverage.textContent !== summary) coverage.textContent = summary;
    }
    const idle = $('[data-idle]');
    if (idle) {
      const pending = $('[data-queue-text]');
      pending.hidden = !next.pendingText;
      const label = $('bdi', pending);
      const count = countLabel(next.pendingText);
      if (label.textContent !== count) label.textContent = count;
      $('[data-queue-updates]').hidden = !next.catalogPending;
      idle.hidden = next.count > 0 || next.pendingText > 0 || next.catalogPending;
    }
  }

  // Navigation can cancel an outstanding poll in WebKit. Keep the last
  // complete snapshot until a later poll can replace it.
  async function readState(query, signal) {
    try {
      // WebKit can refuse an ordinary fetch during a provisional form
      // navigation. Keep polling the local server until pagehide aborts it.
      const res = await fetch(root + 'state?' + query, {signal, keepalive:true});
      return res.ok ? await res.json() : null;
    } catch { return null; }
  }

  async function finishSignOut(next, query, signal) {
    const attempt = interruptedSignOut;
    const {version} = attempt;
    const matches = state => state.signedIn && version === String(state.accountVersion);
    if (matches(next)) {
      document.documentElement.dataset.privacyLock = '';
      // Turbo can replace the poll while the same keepalive is in flight.
      if (attempt.sending || attempt.confirmed || Date.now() < attempt.retryAt) return next;
      attempt.sending = true;
      try {
        await postSignOut(version);
        // The proxy acknowledges only after checking the version and
        // committing the change. A stale snapshot needs a poll, not a POST.
        attempt.confirmed = true;
        forgetSignOut(version);
      } catch (error) {
        if (error.status) {
          // A refusal is final. Restore controls for an explicit retry.
          forgetSignOut(version);
          if (attempt === interruptedSignOut) interruptedSignOut = null;
          if (signal.aborted) return;
          warn(error);
          return readState(query, signal);
        }
        if (signal.aborted) return;
        // A transport failure leaves the result unknown. Recheck the
        // account every poll, but back off repeated attempts to clear it.
        if (++attempt.failures > 1) {
          attempt.retryAt = Date.now() + Math.min(30000, 1000 * 2 ** attempt.failures);
          if (attempt.failures === 2) toast(text('جارٍ إعادة محاولة تسجيل الخروج…','Retrying sign out…'));
        }
      } finally { attempt.sending = false; }
      if (signal.aborted) return;
      next = await readState(query, signal);
      if (!next || signal.aborted) return;
      if (matches(next)) return next;
    }
    forgetSignOut(version);
    if (attempt === interruptedSignOut) interruptedSignOut = null;
    return next;
  }

  async function refresh() {
    if (leftDocument || checking || switching || replacingPage || restoring || departureTimer) return;
    const current = revision;
    checking = new AbortController();
    const {signal} = checking;
    try {
      // Give a departing form or player a frame to leave before polling.
      // A 204 keeps the document, but a visible web view can still stop
      // painting. Don't let one missing frame block every subsequent poll.
      if (!document.hidden && /\/(?:users\/sign_(in|up)|media\/\d+)$/.test(location.pathname)) {
        await new Promise(resolve => {
          const frame = requestAnimationFrame(done);
          const timer = setTimeout(done, 1000);
          document.addEventListener('visibilitychange', done, {once:true});
          signal.addEventListener('abort', done, {once:true});
          function done() {
            cancelAnimationFrame(frame);
            clearTimeout(timer);
            document.removeEventListener('visibilitychange', done);
            signal.removeEventListener('abort', done);
            resolve();
          }
        });
        if (signal.aborted) return;
      }
      const ids = all('[data-desktop-download=media],[data-transfer]').map(e => e.dataset.id || e.dataset.transfer);
      for (const link of all('[data-search-result-kind] a[href*="/media/"]')) {
        const id = link.pathname.match(/\/media\/(\d+)/)?.[1];
        if (id) ids.push(id);
      }
      const reading = $('[data-media-show]')?.dataset.mediaShow || location.pathname.match(/\/media\/(\d+)/)?.[1] || '';
      if (reading) ids.unshift(reading);
      const pending = [...new Set(ids)];
      const query = 'reading=' + reading + '&ids=' + pending.splice(0, 200).join(',');
      let next = await readState(query, signal);
      if (next && interruptedSignOut && !signal.aborted) next = await finishSignOut(next, query, signal);
      if (!next) return;
      while (pending.length) {
        const extra = await readState('ids=' + pending.splice(0, 200).join(','), signal);
        if (!extra) return;
        Object.assign(next.cards, extra.cards);
      }
      if (signal.aborted || current !== revision) return;
      if (interruptedSignOut) drawTransfers(next);
      else draw(next);
    } finally { if (!signal.aborted) checking = null; }
  }

  function updateSelection() {
    const remove = $('[data-remove-many]');
    if (!remove) return;
    const selecting = !remove.hidden;
    all('.select-row').forEach(el => {
      el.hidden = !selecting;
      if (!selecting) $('input',el).checked = false;
    });
    all('[data-saved-card] [data-desktop-download]').forEach(el => el.hidden = selecting);
    const count = new Set(all('.select-row input:checked').map(input => input.value)).size;
    remove.disabled = !count;
    $('bdi',remove).textContent = '(' + countLabel(count) + ')';
  }
  document.addEventListener('change', event => {
    if (event.target.closest('.select-row')) updateSelection();
    if (event.target.matches('#download-sort input') && event.target.value !== (new URLSearchParams(location.search).get('sort') || 'newest')) {
      location.replace(root + 'downloads' + (event.target.value === 'size' ? '?sort=size' : ''));
    }
  });
  document.addEventListener('turbo:frame-load', updateSelection);

  async function changeQueue(button) {
    const queue = $('[data-queue]');
    if (queue.hasAttribute('aria-busy')) return;
    const transfer = button.closest('[data-transfer]');
    const batch = button.closest('[data-batch]')?.dataset.batch;
    const id = transfer?.dataset.transfer || batch;
    queue.setAttribute('aria-busy', 'true');
    try {
      await send('control', {id, list:!transfer, owner:transfer ? batch : undefined, action:button.dataset.control});
      const res = await fetch(root + 'queue?rows=1');
      if (!res.ok) throw new Error();
      const rows = await res.text();
      const expanded = all('[data-batch] details[open]').map(el => el.closest('[data-batch]').dataset.batch);
      revision++;
      queue.innerHTML = rows;
      for (const key of expanded) {
        const group = $('[data-batch="' + key + '"] details', queue);
        if (group) group.open = true;
      }
      const parent = batch ? $('[data-batch="' + batch + '"]', queue) : queue;
      const row = transfer ? parent?.querySelector(':scope > ' + (batch ? 'details > ' : '') + '[data-transfer="' + id + '"]') : parent;
      const target = row?.querySelector('[data-control]') || parent?.querySelector('summary') || $('[data-control]',queue) || $('[data-idle]');
      await refresh();
      target?.focus({preventScroll:true});
    } finally {
      queue.removeAttribute('aria-busy');
    }
  }

  async function click(event) {
    if (!event.target.closest('#connection')) $('#connection[open]')?.removeAttribute('open');
    const button = event.target.closest('button,a');
    if (!button) return;
    const data = button.dataset;
    if (state?.online === false && button.matches('.global-search-tab, .global-search-expand')) {
      searchDownloads(button.closest('[data-global-search-url-value]'));
    }
    if (button.matches('[data-update-check],[data-install-update],[data-show-installer],[data-show-preserved]')) {
      button.disabled = true;
      const show = button.hasAttribute('data-show-installer');
      const preserved = button.hasAttribute('data-show-preserved');
      try {
        const install = button.hasAttribute('data-install-update');
        if (button.hasAttribute('data-update-check') && state?.metered &&
            !await ask(text('قد يُنزّل فقيه تحديثًا بحجم يصل إلى ٥١٢ ميبي بايت على هذا الاتصال المحدود. هل تريد المتابعة؟',
              'Checking for updates may download up to 512 MiB on this metered connection. Continue?'), text('متابعة','Continue'))) return;
        const update = await send('update', {install, show, preserved});
        (await chrome()).appUpdate(update, state.connected, {text, toast, retry:install});
      } catch (error) {
        if ((!show && !preserved) || error.error !== 'update') throw error;
        toast(preserved
          ? text('تعذّر فتح مجلد التحديثات. أعد المحاولة.','Could not open the updates folder. Try again.')
          : text('تعذّر إظهار برنامج التثبيت. أعد المحاولة.','Could not show the installer. Try again.'));
      } finally { button.disabled = false; }
      return;
    }
    if (button.matches('[data-approve-metered]')) {
      await send('metered', {approval:state.approval, approved:true});
      return refresh();
    }
    if (button.matches('[data-history]')) return history[data.history]();
    if (button.matches('[data-language]')) {
      if (data.language !== document.documentElement.lang) {
        await send('language', {language:data.language});
        location.reload();
      } else {
        button.closest('[data-controller=language-selector]')?.querySelector('button').click();
      }
    } else if (button.matches('[data-retry]')) {
      // A web view without navigateerror can recover on explicit Retry.
      // Focus and pointer changes alone can occur during a pending visit.
      endDeparture();
      await send('retry');
      await refresh();
    } else if (button.matches('[data-existing],[data-move],[data-restore],[data-create-library]')) {
      if (changingLibrary || state?.moving) return;
      const action = button.hasAttribute('data-create-library') ? 'create' :
        button.hasAttribute('data-existing') ? 'open' : button.hasAttribute('data-move') ? 'move' : 'restore';
      changingLibrary = true;
      for (const item of all('[data-move],[data-existing],[data-restore],[data-create-library]')) item.disabled = true;
      try {
        let result = await send('library', {action});
        while (action === 'restore' && result.confirmation) {
          const message = text('يحتوي هذا المجلد على نسخة مختلفة من المكتبة، وقد تكون أقدم. هل تريد استعادتها واستخدامها بدلًا من النسخة الحالية؟',
            'This folder contains a different copy of your library. It may be older. Restore it and use it in place of your current copy?');
          const title = text('استعادة المكتبة','Restore library');
          if (!await ask(message + ' \u2066' + result.folder + '\u2069', text('استعادة هذه النسخة','Restore this copy'), {title})) return;
          result = await send('library', {action, confirmation:result.confirmation});
        }
        if (!result.canceled) location.replace(root + 'downloads');
      } catch (error) {
        if (error.error !== 'library' || error.message === 'library') throw error;
        toast(error.message);
      } finally {
        changingLibrary = false;
        await refresh();
      }
    } else if (button.matches('[data-search-export]')) {
      toast(text('تحميل النتائج متاح في بحث فقيه عبر الإنترنت','Export results from the online Faqieh search'));
    } else if (button.matches('[data-check-feed]')) {
      await send('check');
      state.feed = 'checking';
      button.disabled = true;
    } else if (button.matches('[data-select]')) {
      const select = $('[data-remove-many]').hidden;
      $('[data-remove-many]').hidden = !select;
      button.setAttribute('aria-pressed', String(select));
      updateSelection();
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
      try { await playlist(data.id); } finally { button.disabled = false; button.focus({preventScroll:true}); }
    } else if (button.matches('[data-desktop-download=media]')) {
      event.preventDefault();
      const id = data.id, card = transferCards?.[id];
      button.disabled = true;
      try {
        if (card?.saved_at) {
          return await remove({ids:[id]});
        } else if (card?.playlist_owned) {
          location.href = root + 'queue#media-' + id;
        } else if (card) await send('control', {action:'cancel', id});
        else await send('download', {id});
        await refresh();
      } finally {
        button.disabled = false;
        if (card?.saved_at) button.focus({preventScroll:true});
      }
    } else if (button.matches('[data-control]')) {
      await changeQueue(button);
    } else if (local() && button.matches('[data-source-tab=video]')) {
      if (!state?.online) return toast(text('هذه الميزة تتطلب اتصالًا بالإنترنت','Internet connection required'));
      const {playbackURL} = await playback();
      const url = playbackURL($('audio'), location.href);
      url.pathname = '/' + state.lang + '/media/' + $('[data-study]').dataset.study;
      url.searchParams.set('source', 'video');
      location.assign(url);
    } else if (button.matches('a')) {
      const link = new URL(button.href, location.href);
      if (link.origin !== location.origin) return;
      if (/^\/(ar|en)\/search\/export\.xlsx$/.test(link.pathname)) {
        event.preventDefault();
        event.stopImmediatePropagation();
        const offline = text('يتطلب تصدير نتائج البحث اتصالًا بالإنترنت.','Connect to the internet to export search results.');
        if (state?.online === false) return toast(offline);
        try {
          const result = await send('export', {format:'xlsx', path:link.pathname + link.search});
          if (result.saved) toast(text('تم حفظ الملف','File saved'));
        } catch (error) {
          if (error.error === 'offline') return toast(offline);
          throw error;
        }
        return;
      }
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
      if (state?.online === false && (section || /^\/(ar|en)$/.test(link.pathname))) {
        event.preventDefault();
        event.stopImmediatePropagation();
        if (section?.[1] === 'shorts') return toast(text('هذه الميزة تتطلب اتصالًا بالإنترنت','Internet connection required'));
        if (section?.[1] === 'media') {
          const id = section[2];
          const card = transferCards?.[id] || (await readState('ids=' + id))?.cards[id];
          if (!card?.saved_at) return toast(text('هذه المادة غير منزّلة','This media is not downloaded'));
          if (link.searchParams.has('t') && (!card.audio_version || link.searchParams.get('v') !== card.audio_version)) {
            return toast(text('هذا التوقيت يخصّ تسجيلًا آخر. افتح المادة من التنزيلات.','This timestamp belongs to another recording. Open the saved media from Downloads.'));
          }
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
    if (next.online && !savedSearch()) {
      for (const marker of all('[data-deferred-page]')) {
        const frame = marker.closest('turbo-frame');
        marker.remove();
        frame.reload();
      }
    }
    const panels = all('[data-search-response-url]').filter(panel => panel.getClientRects().length);
    let offer = $('[data-search-saved]');
    const saved = panels[0]?.parentElement.querySelector('[data-saved-results]');
    if (!panels.length || (next.online && !saved)) {
      offer?.remove();
      all('[data-unavailable]').forEach(row => row.removeAttribute('data-unavailable'));
      return;
    }
    if (saved && !next.online) { offer?.remove(); return; }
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
    params.delete('from_live');
    if (saved) {
      params.set('from_downloads','1');
      offer.textContent = text('البحث في فقيه','Search all of Faqieh');
      offer.href = '/' + next.lang + '/search/page?' + params;
      return;
    }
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

  const queued = location.hash.match(/^#media-(\d+)$/);
  if (queued) {
    const row = $('[data-batch] [data-transfer="' + queued[1] + '"]');
    if (row) {
      row.closest('details').open = true;
      row.scrollIntoView({block:'center'});
      $('button', row).focus({preventScroll:true});
    }
  }

  const warn = error => toast(error?.shortfall ? text('المساحة الإضافية المطلوبة ','Additional space needed ') + '\u2066' + size(error.shortfall) + '\u2069' : text('تعذّر إكمال العملية. أعد المحاولة.','Could not finish. Try again.'));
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
    if (event.key === 'Escape' && $('#connection[open]')) {
      $('#connection').open = false;
      $('#connection summary').focus();
    }
    if ((event.altKey && ['ArrowLeft','ArrowRight'].includes(event.key)) || (event.metaKey && ['[',']'].includes(event.key))) {
      event.preventDefault();
      history.go(['ArrowLeft','['].includes(event.key) ? -1 : 1);
    }
  });
  window.addEventListener('global-search:open', () => {
    if (state?.online === false) searchDownloads($('#global-search-overlay')?.closest('[data-global-search-url-value]'));
  }, true);
  // A prefetched visit or Back can install a player without a new document
  // request. Opening a download must leave the last live recording intact.
  // A page without a document number cannot confirm a Turbo replacement.
  // Use zero so the visit stays current and takes the full-load fallback.
  let display = {document:Number(document.documentElement.dataset.desktopDocument) || 0, sequence:0};
  const displayedPlayer = body => !body.hasAttribute('data-local') && $('[data-media-show][data-audio-version]', body);
  const replacements = new WeakMap();
  let outgoingBody;
  let visit = new AbortController();

  // Back and cached visits can take over without displaying another player.
  // Stop waiting for the old confirmation before Turbo renders the new visit.
  function leave() {
    visit.abort();
    visit = new AbortController();
    outgoingBody = null;
  }
  document.addEventListener('navigation:leave', () => {
    leave();
    delete document.documentElement.dataset.desktopReloading;
  });

  // Reload can beat the loopback POST. Keep an unconfirmed selection
  // separate from an intentional v= link and its timestamp. A full live
  // navigation has already recorded the new version at the proxy.
  function pendingRecording(id, version) {
    const url = new URL(location.href);
    if (!url.pathname.endsWith('/media/' + id)) return;
    const params = url.searchParams;
    if (version && !params.has('v') && !params.has('t')) params.set('desktop_recording', version);
    else if (params.has('desktop_recording')) params.delete('desktop_recording');
    else return;
    if (url.href !== location.href) history.replaceState(history.state, '', url);
  }
  const initialPlayer = displayedPlayer(document.body);
  if (initialPlayer) pendingRecording(initialPlayer.dataset.mediaShow);

  // The live site's navigation adapter can wait before capturing the old
  // page for animation. Keep its confirmation for Turbo's actual render.
  function preparePlayer(body, changeHistory) {
    const player = displayedPlayer(body);
    if (!player) return;
    changeHistory();
    outgoingBody = document.body;
    const ready = displayed(player, true);
    replacements.set(body, {ready, signal:visit.signal});
    return ready;
  }

  async function displayed(player, replacement = false, selected) {
    const {signal} = visit;
    const {mediaShow:id, audioVersion} = player.dataset;
    const report = {id, version:audioVersion || 'none', document:display.document, sequence:++display.sequence};
    const current = () => !signal.aborted && report.document === display.document && report.sequence === display.sequence;
    // A replacement has no controller yet. Its initial version comes from
    // the incoming page, even if the playback module is still loading.
    if (selected !== undefined) {
      report.version = selected || 'none';
    } else if (!replacement) {
      const {activeRecording, livePlayback} = await playback();
      const version = activeRecording(livePlayback(player), $('audio', player)) ?? audioVersion;
      report.version = version || 'none';
    }
    if (!current()) return false;
    pendingRecording(id, report.version);
    for (let attempt = 0; report.document > 0 && attempt < 2; attempt++) {
      if (!current()) return false;
      try {
        const timeout = AbortSignal.timeout(2000);
        const result = await send('displayed', report, {}, AbortSignal.any?.([signal, timeout]) ?? timeout);
        if (result.accepted && current()) {
          pendingRecording(id);
          return true;
        }
        break;
      } catch {
        // A lost acknowledgement can be retried with the same sequence.
      }
    }
    if (!current()) return false;
    // Don't install a replacement with the previous player's offline
    // fallback. A document navigation records its version at the proxy.
    if (replacement) {
      replacingPage = true;
      cancelPoll();
      // Turbo can finish before the reload commits. Only the document
      // that actually shows the destination should count a page view.
      document.documentElement.dataset.desktopReloading = '';
      if (location.pathname.endsWith('/media/' + id)) {
        // Replacing only a hash would stay in this document. Reload the
        // destination entry so the transcript fragment also survives.
        location.reload();
      } else {
        const url = new URL('/' + document.documentElement.lang + '/media/' + id, location.origin);
        url.searchParams.set('desktop_recording', report.version);
        location.replace(url);
      }
      requestAnimationFrame(() => { replacingPage = false; });
    }
    return false;
  }
  // After a morph the listener can explicitly switch to the new recording.
  document.addEventListener('media-player:source-changed', event => {
    if (document.body === outgoingBody || replacingPage) return;
    const player = displayedPlayer(document.body);
    if (player && event.target === player && location.pathname.endsWith('/media/' + player.dataset.mediaShow)) {
      displayed(player, false, event.detail?.audioVersion).catch(warn);
    }
  });
  document.addEventListener('turbo:before-render', event => {
    const {newBody, render} = event.detail;
    const player = displayedPlayer(newBody);
    if (!player) return;
    const prepared = replacements.get(newBody);
    const {signal} = prepared || visit;
    event.detail.render = async function(...args) {
      if (signal.aborted) return;
      if (event.detail.renderMethod !== 'morph') {
        // Turbo has already changed the URL. An event from the outgoing
        // player must not supersede the incoming player, even on Back.
        outgoingBody = document.body;
        try {
          const ready = await (prepared?.ready ?? displayed(player, true));
          if (ready && !signal.aborted) return await render.apply(this, args);
          return;
        } finally {
          if (!signal.aborted) outgoingBody = null;
        }
      }
      await render.apply(this, args);
      const retained = displayedPlayer(document.body);
      if (retained && !signal.aborted) displayed(retained).catch(warn);
    };
  });
  function cancelPoll() {
    checking?.abort();
    checking = null;
  }
  window.addEventListener('pagehide', () => {
    leftDocument = true;
    rememberSignOut(unloading?.retry);
    unloading = null;
    // Back can restore the document before privacy.js has ever loaded.
    if (!local()) document.body.dataset.accountPending = '';
    leave();
    endDeparture();
    cancelPoll();
    controls.abort();
    // Back/Forward can reactivate an older JavaScript heap. Carry the
    // latest document and last issued sequence across the transition.
    try { sessionStorage.setItem('faqieh-display', JSON.stringify(display)); } catch {}
    display.sequence++;
  });
  document.addEventListener('turbo:before-cache', () => {
    if (!local()) document.body.dataset.accountPending = '';
  });
  document.addEventListener('turbo:load', () => {
    unloading = null;
    if (departing && departing.body !== document.body) endDeparture();
    cancelPoll();
    refresh();
  });
  document.addEventListener('turbo:frame-load', refresh);
  window.addEventListener('pageshow', event => {
    unloading = null;
    leftDocument = false;
    replacingPage = false;
    if (!restoring) delete document.documentElement.dataset.desktopReloading;
    if (event.persisted) {
      endDeparture();
      checkSignOut();
      // If storage is unavailable the proxy will reject the old document
      // and the versioned reload fallback still protects this recording.
      try {
        const latest = JSON.parse(sessionStorage.getItem('faqieh-display'));
        if (latest?.document > 0) display = latest;
      } catch {}
    }
    const player = event.persisted && displayedPlayer(document.body);
    if (player) displayed(player).catch(warn);
    refresh();
  });
  window.addEventListener('online', () => {
    if (!state?.manual) send('retry').then(refresh).catch(refresh);
  });
  setInterval(refresh, 1500);
  refresh();
  window.addEventListener('theme:changed', () => {
    try {
      send('theme', {theme:localStorage.getItem('theme') || 'system'}).catch(warn);
    } catch { warn(); }
    for (const frame of all('[data-private] iframe')) frame.contentDocument?.documentElement.classList.toggle('dark',document.documentElement.classList.contains('dark'));
  });
  const playback = desktopModule('playback.mjs', module => {
    providePlayback(module);
    monitorPlayer = module.installPlayback({send,ask,text});
    if (state) monitorPlayer(state);
  });
  desktopModule('privacy.js', ({installPrivacy}, playback) => {
    privacy = installPrivacy({text, toast, refresh, playback});
    if (departureState || state) privacy(departureState || state, {departing:!!departing});
  }, playback);
  desktopModule('account.js', ({installAccount}) => {
    account = installAccount({send, text, toast, warn, showDialog, depart, resumePolling, signOut,
      pollDuringDeparture:pollAfterSignOut});
    if (departureState || state) account(departureState || state);
  });
  desktopModule('study.js', ({install}, playback) => {
    install({send, text, toast, warn, state:()=>state, playback});
    provideStudy();
  }, playback);
})();
