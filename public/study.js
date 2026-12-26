import {activeRecording, livePlayback} from './playback.mjs';

export function install({send, text, toast, warn, state}) {
  function recording(player) {
    const audio = document.querySelector('[data-study] audio, [data-media-player-target="audioElement"]');
    // Explicitly pin legacy exports too. An omitted version lets the server
    // choose the current recording even if the listener heard an older one.
    return activeRecording(player, audio) || '';
  }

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
    } catch (error) {
      if (error.error !== 'changed') throw error;
      toast(text('تغيّر التسجيل أو التفريغ. أعد فتح المادة وحاول مجددًا.','The recording or transcript changed. Reopen the media and try again.'));
    } finally { button.disabled = false; }
  }

  document.addEventListener('audio-clip:desktop-save', event => {
    const id = location.pathname.match(/\/media\/(\d+)/)?.[1];
    // Turbo changes the address before replacing the outgoing player.
    const owner = event.target?.closest('[data-media-show]')?.dataset.mediaShow;
    if (!id || (owner && owner !== id)) return;
    const {start, end, duration, audioVersion} = event.detail;
    const player = livePlayback();
    // Video may still preview an earlier recording after a refresh has
    // loaded a different file into the inactive audio element.
    const version = audioVersion ?? recording(player);
    if (!version && player?.activeSource === 'video') return;
    event.detail.result = send('export', {id, format:'mp3', start, end, duration, audio_version:version === 'legacy' ? '' : version});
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
    const language = data.get('language');
    const displayed = document.querySelector('#transcript-segments [data-text-version]')?.dataset;
    if (!displayed?.textVersion || displayed.language !== language) {
      feedback.textContent = text('أعد فتح التفريغ وحاول مجددًا.','Reopen the transcript and try again.');
      form.append(feedback);
      return;
    }
    save(event.submitter || form.querySelector('button[type=submit]'), {
      id, format, language, audio_version:recording(), text_version:displayed.textVersion
    }).catch(warn);
  }, true);
}
