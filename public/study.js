import {cancelSeek, playAt} from './playback.mjs';

const $ = (key, root = document) => root.querySelector(key);
const clock = time => [Math.floor(time / 3600), Math.floor(time / 60) % 60, Math.floor(time) % 60]
  .map(part => String(part).padStart(2, '0')).join(':');

function seconds(value) {
  const match = /^(\d+):([0-5]\d):([0-5]\d)$/.exec(value);
  return match ? Number(match[1])*3600 + Number(match[2])*60 + Number(match[3]) : NaN;
}

export function install({send, text, toast, warn, state}) {
  function modal(title, content) {
    const box = document.createElement('dialog');
    box.className = 'desktop-dialog study-dialog';
    box.innerHTML = '<header><h2></h2><button type="button" data-close>×</button></header>' + content;
    $('h2', box).textContent = title;
    $('[data-close]', box).setAttribute('aria-label',text('إغلاق','Close'));
    $('[data-close]', box).onclick = () => box.close();
    document.body.append(box);
    box.addEventListener('close', () => box.remove(), {once:true});
    box.showModal();
    return box;
  }

  async function save(button, data) {
    if (button.disabled) return;
    button.disabled = true;
    try {
      const result = await send('export', data);
      if (result.pending) toast(text('يجري تجهيز الملف. أعد المحاولة لاحقًا.','Preparing the PDF. Try again later.'));
      if (result.saved) {
        button.closest('.study-dialog')?.close();
        toast(text('تم حفظ الملف','File saved'));
      }
    } finally { button.disabled = false; }
  }

  function share(id, player) {
    const time = Math.floor(player.currentTime);
    const box = modal(text('مشاركة','Share'), '<input readonly dir="ltr"><label><input type="checkbox"> ' +
      text('البدء من الوقت الحالي','Start at current time') + ' <bdi></bdi></label><button value="accept"></button>');
    $('bdi',box).textContent = clock(time);
    const link = $('[readonly]',box);
    const active = $('[type=checkbox]',box);
    active.onchange = () => {
      link.value = 'https://faqieh.com/' + document.documentElement.lang + '/media/' + id + (active.checked ? '?t=' + time : '');
    };
    active.onchange();
    const button = $('[value=accept]',box);
    button.textContent = text('نسخ الرابط','Copy link');
    button.onclick = async () => {
      try { await navigator.clipboard.writeText(link.value); }
      catch {
        link.select();
        if (!document.execCommand('copy')) return;
      }
      box.close();
      toast(text('تم نسخ الرابط','Link copied'));
    };
  }

  function transcript(study) {
    const box = modal(text('تحميل التفريغ','Download transcript'), '<div class="actions"></div>');
    for (const format of ['txt','srt','pdf']) {
      const button = document.createElement('button');
      button.textContent = format.toUpperCase();
      if (format === 'pdf' && !state()?.online) {
        button.disabled = true;
        const notice = document.createElement('p');
        notice.textContent = text('يتطلب PDF اتصالًا بالإنترنت','PDF requires an internet connection');
        box.append(notice);
      }
      button.onclick = () => save(button, {format, id:study.dataset.study, language:study.dataset.languageCode}).catch(warn);
      $('.actions',box).append(button);
    }
  }

  function clip(study, player) {
    const duration = Math.round(player.duration || Number(study.dataset.duration));
    const box = modal(text('قص الصوت','Trim audio'),
      '<div class="clip-range"><label>' + text('البداية','Start') + '<input dir="ltr" data-from></label>' +
      '<label>' + text('النهاية','End') + '<input dir="ltr" data-to></label></div>' +
      '<p>' + text('الحد الأقصى ٣٠ دقيقة','Maximum length is 30 minutes') + '</p>' +
      '<div class="actions"><button data-preview></button><button value="accept"></button></div>');
    const start = $('[data-from]', box), end = $('[data-to]', box);
    start.value = clock(player.currentTime);
    end.value = clock(Math.min(duration, Math.floor(player.currentTime) + 30));
    const preview = $('[data-preview]',box), download = $('[value=accept]',box);
    preview.textContent = text('معاينة','Preview');
    download.textContent = text('تنزيل الاختيار','Save selection');
    let stop;
    const check = () => {
      if (stop && player.currentTime >= stop) { player.pause(); stop = null; }
    };
    player.addEventListener('timeupdate', check);
    box.addEventListener('close', () => {
      player.removeEventListener('timeupdate', check);
      if (stop) {
        cancelSeek(player);
        player.pause();
      }
    });
    box.addEventListener('click', e => {
      if (![preview,download].includes(e.target)) return;
      const a = seconds(start.value), b = seconds(end.value);
      if (!(a >= 0 && b <= duration && b > a && b-a <= 1800))
        return toast(text('تحقق من وقت البداية والنهاية','Check the start and end times'));
      if (e.target === preview) {
        stop = b;
        playAt(player, a).catch(warn);
      } else {
        save(download, {id:study.dataset.study, format:'mp3', start:a, end:b === duration ? player.duration || duration : b, duration:player.duration || duration}).catch(warn);
      }
    });
  }

  function changeLanguage(link, study) {
    fetch(link.href).then(r => r.text()).then(html => {
      const next = new DOMParser().parseFromString(html,'text/html');
      const panel = $('[data-passages]', next);
      if (!panel) throw new Error();
      $('[data-passages]',study).replaceWith(panel);
      study.dataset.languageCode = link.dataset.transcriptLanguage;
      history.replaceState(history.state, '', link.href);
      document.dispatchEvent(new Event('transcript-changed'));
    }).catch(warn);
  }

  document.addEventListener('click', event => {
    const button = event.target.closest('button,a');
    if (!button) return;
    const study = button.closest('[data-study]');
    if (study) {
      const player = $('audio', study);
      if (button.matches('[data-share]')) share(study.dataset.study, player);
      if (button.matches('[data-cut]')) clip(study, player);
      if (button.matches('[data-transcript-export]')) transcript(study);
      if (button.matches('[data-transcript-language]')) {
        event.preventDefault();
        changeLanguage(button, study);
      }
    }
  }, true);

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
    if (format === 'pdf' && !state()?.online) return toast(text('يتطلب PDF اتصالًا بالإنترنت','PDF requires an internet connection'));
    save(event.submitter || $('button[type=submit]',form), {id,format,language:data.get('language')}).catch(warn);
  }, true);
}
