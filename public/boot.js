(async () => {
  const local = () => location.replace('/_desktop/downloads');
  const state = await fetch('/_desktop/state').then(r => r.json());
  // Each launch may have a different loopback port and its own browser storage.
  try {
    if (state.theme === 'system') localStorage.removeItem('theme');
    else localStorage.setItem('theme', state.theme);
  } catch { /* The system appearance still works without browser storage. */ }
  if (state.manual || state.online === false) return local();
  let staying = false;
  const timer = setTimeout(() => {
    if (state.saved) {
      staying = true;
      local();
    } else {
      const status = document.createElement('p');
      status.setAttribute('role', 'status');
      status.lang = state.lang;
      status.dir = state.lang === 'ar' ? 'rtl' : 'ltr';
      status.textContent = state.lang === 'ar' ? 'جارٍ الاتصال بفقيه…' : 'Connecting to Faqieh…';
      document.body.append(status);
    }
  }, 5000);
  try {
    const response = await fetch('/_desktop/prepare', {headers:{Accept:'text/html'}});
    if (!response.ok) throw new Error();
    const {path} = await response.json();
    if (!staying) location.replace(path);
  } catch {
    if (!staying) local();
  } finally { clearTimeout(timer); }
})();
