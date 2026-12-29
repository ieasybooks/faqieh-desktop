// Only the disposable installer test exposes a WebView2 automation port.
// Select each highlighted passage as a user would. Never press Play here.
const {chromium} = require('playwright-core');
const {setTimeout: wait} = require('node:timers/promises');

async function connect(port) {
  // The first document can load before WebView2 accepts automation input.
  const deadline = Date.now() + 5000;
  while (true) {
    try {
      return await chromium.connectOverCDP('http://127.0.0.1:' + port,
        {noDefaults:true, timeout:10000});
    } catch (error) {
      if (error.code !== 'ECONNREFUSED' || Date.now() >= deadline) throw error;
      await wait(250);
    }
  }
}

async function clickResults(port, origin) {
  const browser = await connect(port);
  try {
    const page = browser.contexts()[0].pages().find(p => p.url().startsWith(origin));
    if (!page) throw Error('Missing local Faqieh window');
    for (const hit of ['wav', 'webm-ar', 'webm-en']) {
      await page.locator('[data-window-hit="' + hit + '"] mark').first().click({timeout:10000});
      console.log('Selected ' + hit + ' in ' + browser.version());
    }
  } finally {
    await browser.close();
  }
}

clickResults(...process.argv.slice(2)).catch(error => {
  console.error(error);
  process.exitCode = 1;
});
