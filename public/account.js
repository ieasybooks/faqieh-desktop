export function installAccount({send, text, toast, warn}) {
  const signout = /\/users\/sign_out$/;
  const provider = /^\/users\/auth\/(google_oauth2|apple)$/;

  async function leave() {
    await send('signout');
    window.Turbo?.cache.clear();
    location.replace('/_desktop/home');
  }

  function follow(event) {
    const link = event.target.closest('a[href],[data-signout]');
    if (!link || event.button > 1) return;
    if (link.hasAttribute('data-signout') || (link.origin === location.origin && signout.test(link.pathname))) {
      event.preventDefault();
      event.stopImmediatePropagation();
      if (event.button === 0) leave().catch(warn);
    } else if (link.origin !== location.origin && /^https?:$/.test(link.protocol)) {
      event.preventDefault();
      event.stopImmediatePropagation();
      send('external', {url:link.href}).catch(warn);
    }
  }

  async function authorize(name) {
    const csrf = document.querySelector('meta[name="csrf-token"]')?.content;
    if (!csrf) throw new Error('Missing form token');
    const {attempt} = await send('oauth/start', {provider:name === 'apple' ? name : 'google'});
    const dialog = document.createElement('dialog');
    dialog.className = 'desktop-dialog';
    dialog.innerHTML = '<p></p><form method="dialog"><button></button></form>';
    dialog.querySelector('p').textContent = text('أكمل تسجيل الدخول في المتصفح ثم عُد إلى فقيه.','Sign in using your browser, then return to Faqieh.');
    dialog.querySelector('button').textContent = text('إلغاء','Cancel');
    document.body.append(dialog);
    dialog.showModal();
    const cancel = () => send('oauth/cancel', {attempt}).catch(warn);
    dialog.addEventListener('close', cancel, {once:true});
    try {
      while (dialog.open && dialog.isConnected) {
        await new Promise(resolve => setTimeout(resolve, 800));
        if (!dialog.open || !dialog.isConnected) return;
        const {status} = await send('oauth/status', {attempt});
        if (status === 'waiting') continue;
        if (!dialog.open || !dialog.isConnected) return;
        dialog.remove();
        const result = status === 'ready' ? await send('oauth/exchange', {attempt}, {'X-CSRF-Token':csrf}) : {failed:true};
        if (result.failed) return toast(text('تعذّر تسجيل الدخول. أعد المحاولة.','Sign-in failed. Try again.'));
        const page = new URL(result.location, location.origin);
        if (page.origin !== location.origin) throw new Error('Invalid destination');
        location.replace(page);
        return;
      }
    } finally {
      dialog.remove();
    }
  }

  document.addEventListener('click', follow, true);
  document.addEventListener('auxclick', follow, true);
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
          link.href = '/' + state.lang + '/users/sign_in?return_to=' + encodeURIComponent(location.pathname + location.search);
        }
      }
    }
  };
}
