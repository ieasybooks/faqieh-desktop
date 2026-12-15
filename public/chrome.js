let language, markup, dialogNumber = 0;

function templates() {
  if (language !== document.documentElement.lang || !markup) {
    language = document.documentElement.lang;
    markup = fetch('/_desktop/chrome').then(async response => {
      if (!response.ok) throw new Error('Desktop controls unavailable');
      const content = document.createElement('template');
      content.innerHTML = await response.text();
      return content.content;
    }).catch(error => {
      markup = null;
      throw error;
    });
  }
  return markup;
}

export async function navigation(state) {
  const header = document.querySelector('[data-desktop-navigation]');
  if (!header) return;
  let menu = header.querySelector('#connection');
  if (!menu) {
    const source = await templates();
    if (!header.isConnected || header.querySelector('#connection')) return;
    menu = source.querySelector('#connection').cloneNode(true);
    header.append(menu);
  }
  if (state.online) menu.open = false;
  menu.querySelector('[data-outage]').hidden = state.manual;
  menu.querySelector('[data-retry]').hidden = state.manual;
  menu.querySelector('[data-manual]').checked = state.manual;
}

export async function showDialog({title, message, label, danger, items, size, sizeLabel}) {
  const source = await templates();
  const wrapper = source.querySelector('[data-confirmation]').cloneNode(true);
  const dialog = wrapper.querySelector('dialog');
  const heading = dialog.querySelector('h2');
  const summary = dialog.querySelector('#desktop-summary');
  if (document.getElementById(dialog.id)) {
    dialog.id += '-' + ++dialogNumber;
    heading.id = dialog.id + '-title';
    summary.id = dialog.id + '-summary';
    dialog.setAttribute('aria-labelledby', heading.id);
    dialog.setAttribute('aria-describedby', summary.id);
  }
  heading.textContent = title;
  if (size) {
    const info = document.createElement('div');
    info.dataset.confirmSize = '';
    const amount = document.createElement('bdi');
    amount.dir = 'ltr';
    amount.textContent = size;
    info.append(sizeLabel, amount);
    summary.append(info);
  }
  if (message) {
    const paragraph = document.createElement('p');
    paragraph.textContent = message;
    summary.append(paragraph);
  }
  if (items?.length) {
    const list = document.createElement('ul');
    for (const item of items) {
      const row = document.createElement('li');
      const title = document.createElement('bdi');
      title.textContent = item;
      row.append(title);
      list.append(row);
    }
    summary.append(list);
  }
  if (label) {
    const accept = dialog.querySelector(danger ? '[data-variant=danger]' : '[data-variant=primary]');
    accept.textContent = label;
    accept.hidden = false;
    accept.onclick = () => dialog.close('accept');
  }
  document.body.append(wrapper);
  dialog.addEventListener('close', () => wrapper.remove(), {once:true});
  dialog.showModal();
  heading.focus({preventScroll:true});
  return dialog;
}
