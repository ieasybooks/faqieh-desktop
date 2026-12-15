export function install({send, text, toast, warn, state}) {
  async function save(button, data) {
    if (button.disabled) return;
    button.disabled = true;
    try {
      const result = await send('export', data);
      if (result.pending) toast(text('يجري تجهيز الملف. أعد المحاولة لاحقًا.','Preparing the PDF. Try again later.'));
      if (result.saved) {
        button.closest('dialog')?.close();
        toast(text('تم حفظ الملف','File saved'));
      }
    } finally { button.disabled = false; }
  }

  document.addEventListener('audio-clip:desktop-save', event => {
    const id = location.pathname.match(/\/media\/(\d+)/)?.[1];
    if (!id) return;
    const {start, end, duration} = event.detail;
    event.detail.result = send('export', {id, format:'mp3', start, end, duration});
  });

  document.addEventListener('submit', event => {
    const form = event.target;
    const id = form.action?.match(/\/media\/(\d+)\/transcript_download/)?.[1];
    if (!id) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    const data = new FormData(form);
    const format = data.get('format_type');
    const feedback = form.querySelector('[role=status]') || document.createElement('p');
    feedback.setAttribute('role','status');
    feedback.textContent = '';
    if (format === 'pdf' && !state()?.online) {
      feedback.textContent = text('يتطلب PDF اتصالًا بالإنترنت','PDF requires an internet connection');
      form.append(feedback);
      return;
    }
    save(event.submitter || form.querySelector('button[type=submit]'), {id,format,language:data.get('language')}).catch(warn);
  }, true);
}
