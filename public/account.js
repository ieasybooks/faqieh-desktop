export function installAccount({send, text, toast, warn, showDialog, depart, resumePolling, pollDuringDeparture, signOut}) {
  const signout = /\/users\/sign_out$/;
  const provider = /^\/users\/auth\/(google_oauth2|apple)$/;

  // Hovering another form during sign-in must not change the return page.
  document.addEventListener('turbo:before-prefetch', event => {
    if (/\/users\/sign_(in|up)$/.test(event.target.pathname)) event.preventDefault();
  });

  // Keep the search and its filters in this window, out of the Rails return URL.
  const resume = '/_desktop/search?resume=1';
  const searchKey = 'faqieh-sign-in-search';
  const pendingCollection = () => document.querySelector('form[data-local-collection]');
  function localSearch() {
    return pendingCollection() || document.querySelector('#search-page[data-global-search-url-value^="/_desktop/"]') ||
      (location.pathname.startsWith('/_desktop/') || document.body.hasAttribute('data-local')) &&
      (location.pathname === '/_desktop/search' || new URLSearchParams(location.search).has('q') ||
        document.querySelector('form[data-turbo-frame="catalog-results"] [name=q]'));
  }

  function searchDestination() {
    const collection = pendingCollection();
    if (collection) {
      const params = new URLSearchParams(new FormData(collection));
      return new URL(collection.action).pathname + '?' + params;
    }
    const page = document.querySelector('#search-page');
    if (page) {
      // The standalone page keeps the current tab, filters and draft in its
      // controls. Use the same link builder as the search results.
      const controller = window.Stimulus?.getControllerForElementAndIdentifier(page, 'global-search');
      if (controller) {
        const target = document.createElement('a');
        target.href = new URL('/_desktop/search', location.origin).href;
        controller.prepareLink({currentTarget:target});
        return target.pathname + target.search;
      }
    }
    const params = new URLSearchParams(location.search);
    const input = document.querySelector('form[data-turbo-frame="catalog-results"] [name=q], #search-page [data-global-search-target=input]');
    if (input) params.set('q', input.value.trim());
    const path = location.pathname.startsWith('/_desktop/') ? location.pathname : '/_desktop/downloads';
    return (page ? '/_desktop/search' : path) + (params.size ? '?' + params : '');
  }

  function storedSearch(path) {
    try {
      const previous = sessionStorage.getItem(searchKey);
      sessionStorage.removeItem(searchKey);
      if (path) sessionStorage.setItem(searchKey, path);
      return previous;
    } catch {
      // In a restricted web view, return to an empty local search.
    }
  }

  function restoreSearch() {
    if (location.pathname + location.search !== resume) return;
    const path = storedSearch();
    if (!path || path === resume) return;
    const page = new URL(path, location.origin);
    if (page.origin === location.origin && page.pathname.startsWith('/_desktop/')) location.replace(page.pathname + page.search);
  }
  document.addEventListener('turbo:load', restoreSearch);
  restoreSearch();

  // A full-document Back can unload the player before the progress save
  // settles. Start the keepalive request synchronously on the way out.
  function signOutAfter(save, request) {
    if (!save) return request();
    return new Promise(resolve => {
      let sent = false;
      function submit() {
        if (sent) return;
        sent = true;
        window.removeEventListener('beforeunload', submit);
        window.removeEventListener('pagehide', submit);
        resolve(request());
      }
      window.addEventListener('beforeunload', submit);
      window.addEventListener('pagehide', submit);
      save.then(submit, submit);
    });
  }

  let signingOut = false, signedOutVersion;
  async function leave() {
    const body = document.body;
    const version = body?.dataset?.accountVersion;
    if (signingOut || (version != null && version === signedOutVersion)) return;
    signingOut = true;
    storedSearch();
    // Live pages pause and finish pending progress saves before we clear
    // the account. Downloads has no account progress to flush.
    const detail = {};
    document.dispatchEvent(new CustomEvent('faqieh:before-signout', {detail}));
    // A Back or link visit can supersede us during the save or POST. Finish
    // signing out, but never redirect or resume the outgoing page over it.
    const ownsDeparture = depart();
    try {
      await signOutAfter(detail.pending, () => signOut(version));
      signedOutVersion = version;
      window.Turbo?.cache.clear();
      // Turbo can finish a visit before the POST returns. Its new body
      // still belongs to the outgoing account if the version matches.
      const outgoing = version == null ? document.body === body : document.body.dataset.accountVersion === version;
      if (outgoing) {
        // The privacy module may still be loading when sign-out finishes.
        delete document.documentElement.dataset.offlineAccount;
        document.documentElement.dataset.privacyLock = '';
        document.dispatchEvent(new Event('faqieh:signed-out'));
      }
      if (ownsDeparture()) location.replace('/_desktop/home');
      else if (outgoing || document.body === body) pollDuringDeparture();
    } catch (error) {
      if (ownsDeparture()) resumePolling();
      // WebKit can cancel the response after the proxy received sign-out.
      else if (document.body === body) pollDuringDeparture();
      throw error;
    } finally {
      signingOut = false;
    }
  }

  function follow(event) {
    const link = event.target.closest('a[href],[data-signout]');
    if (!link || (event.button > 1 && event.type !== 'contextmenu')) return;
    if ((link.hasAttribute('data-signin') || link.hasAttribute('data-sign-in-return') ||
        link.hasAttribute('data-local-return')) && localSearch()) {
      storedSearch(searchDestination());
      const url = new URL(link.href, location.origin);
      url.searchParams.set('return_to', resume);
      link.removeAttribute('data-sign-in-return');
      link.setAttribute('data-local-return', '');
      link.href = url.href;
    }
    if (event.type === 'contextmenu') return;
    if (link.hasAttribute('data-signout') || (link.origin === location.origin && signout.test(link.pathname))) {
      event.preventDefault();
      event.stopImmediatePropagation();
      if (event.button === 0) leave().catch(warn);
    } else if (link.href === 'mailto:easybooksdev@gmail.com' || (link.origin !== location.origin && /^https?:$/.test(link.protocol))) {
      event.preventDefault();
      event.stopImmediatePropagation();
      send('external', {url:link.href}).catch(warn);
    }
  }

  async function authorize(name) {
    const csrf = document.querySelector('meta[name="csrf-token"]')?.content;
    if (!csrf) throw new Error('Missing form token');
    const {attempt} = await send('oauth/start', {provider:name === 'apple' ? name : 'google'});
    const dialog = await showDialog({
      title: text('تسجيل الدخول','Sign in'),
      message: text('أكمل تسجيل الدخول في المتصفح ثم عُد إلى فقيه.','Sign in using your browser, then return to Faqieh.')
    });
    const cancel = () => send('oauth/cancel', {attempt}).catch(warn);
    dialog.addEventListener('close', cancel, {once:true});
    try {
      while (dialog.open && dialog.isConnected) {
        await new Promise(resolve => setTimeout(resolve, 800));
        if (!dialog.open || !dialog.isConnected) return;
        const {status} = await send('oauth/status', {attempt});
        if (status === 'waiting') continue;
        if (!dialog.open || !dialog.isConnected) return;
        dialog.removeEventListener('close', cancel);
        dialog.close();
        const result = status === 'ready' ? await send('oauth/exchange', {attempt}, {'X-CSRF-Token':csrf}) : {failed:true};
        if (result.failed) return toast(text('تعذّر تسجيل الدخول. أعد المحاولة.','Sign-in failed. Try again.'));
        const page = new URL(result.location, location.origin);
        if (page.origin !== location.origin) throw new Error('Invalid destination');
        location.replace(page);
        return;
      }
    } finally {
      dialog.close();
    }
  }

  for (const type of ['click','auxclick','contextmenu']) document.addEventListener(type, follow, true);
  document.addEventListener('submit', event => {
    const url = new URL(event.target.action);
    if (url.origin !== location.origin) return;
    const match = url.pathname.match(provider);
    if (!match && !signout.test(url.pathname)) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    (match ? authorize(match[1]) : leave()).catch(warn);
  }, true);

  return state => {
    for (const [selector, show] of [['[data-manage]',state.online && state.signedIn],
      ['[data-signout]',state.signedIn], ['[data-signin]',state.online && !state.signedIn]]) {
      for (const link of document.querySelectorAll(selector)) {
        link.hidden = !show;
        if (show && link.hasAttribute('data-signin')) {
          link.removeAttribute('data-sign-in-return');
          const url = new URL(location.href);
          if (url.searchParams.has('desktop_recording')) url.searchParams.delete('desktop_recording');
          // The navbar returns to the current page, including ordinary
          // anchors. A study tool builds a new address for one passage
          // and only carries a numeric segment anchor across to it.
          const destination = localSearch() ? resume : url.pathname + url.search + url.hash;
          link.href = '/' + state.lang + '/users/sign_in?return_to=' + encodeURIComponent(destination);
        }
      }
    }
  };
}
