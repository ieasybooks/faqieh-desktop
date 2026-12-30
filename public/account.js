export function installAccount({send, text, toast, warn, showDialog, markLeaving, clearLeaving}) {
  const signout = /\/users\/sign_out$/;
  const provider = /^\/users\/auth\/(google_oauth2|apple)$/;

  // Hovering another form during sign-in must not change the return page.
  document.addEventListener('turbo:before-prefetch', event => {
    if (/\/users\/sign_(in|up)$/.test(event.target.pathname)) event.preventDefault();
  });

  function returnDestination() {
    const collection = document.querySelector('form[data-local-collection]');
    if (collection) {
      const params = new URLSearchParams(new FormData(collection));
      return new URL(collection.action, location.origin).pathname + '?' + params;
    }
    const page = document.querySelector('#search-page[data-global-search-url-value^="/_desktop/"]');
    if (page) {
      // Standalone search keeps unsaved tab, filters and query in its controls.
      const controller = window.Stimulus?.getControllerForElementAndIdentifier(page, 'global-search');
      if (controller) {
        const target = document.createElement('a');
        target.href = new URL('/_desktop/search', location.origin).href;
        controller.prepareLink({currentTarget:target});
        return target.pathname + target.search;
      }
    }
    const input = document.querySelector('form[data-turbo-frame="catalog-results"] [name=q]');
    if (input && location.pathname.startsWith('/_desktop/')) {
      const params = new URLSearchParams(location.search);
      const query = input.value.trim();
      if (query) params.set('q', query);
      else params.delete('q');
      return location.pathname + (params.size ? '?' + params : '');
    }
    const url = new URL(location.href);
    return url.pathname + url.search + url.hash;
  }

  let signingOut = false;
  async function leave() {
    if (signingOut) return;
    signingOut = true;
    markLeaving?.();
    // Live pages flush pending playback progress before clearing the session.
    const detail = {};
    document.dispatchEvent(new CustomEvent('faqieh:before-signout', {detail}));
    try {
      if (detail.pending) await detail.pending.catch(() => {});
      await send('signout');
      window.Turbo?.cache.clear();
      location.replace('/_desktop/home');
    } catch (error) {
      clearLeaving?.();
      throw error;
    } finally {
      signingOut = false;
    }
  }

  function follow(event) {
    const link = event.target.closest('a[href],[data-signout]');
    if (!link || (event.button > 1 && event.type !== 'contextmenu')) return;
    if (link.hasAttribute('data-signin') || link.hasAttribute('data-sign-in-return')) {
      const url = new URL(link.href, location.origin);
      url.searchParams.set('return_to', returnDestination());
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
        markLeaving?.();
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
          link.href = '/' + state.lang + '/users/sign_in?return_to=' + encodeURIComponent(returnDestination());
        }
      }
    }
  };
}
