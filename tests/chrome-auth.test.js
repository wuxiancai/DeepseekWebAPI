const test = require('node:test');
const assert = require('node:assert/strict');

const { buildAuth, connectToExistingChrome } = require('../scripts/chrome_auth');
const { findOrOpenDeepSeekPage } = require('../scripts/deepseek_chrome_auth');

test('buildAuth preserves the original DeepSeek credential format', () => {
  const auth = buildAuth({
    pageState: {
      href: 'https://chat.deepseek.com/',
      localStorage: {
        userToken: JSON.stringify({ value: 'bearer-token' }),
        hif_dliq: 'dliq-value',
        hif_leim: 'leim-value',
      },
      sessionStorage: {},
      resources: ['https://fe-static.deepseek.com/chat/static/sha3_custom.wasm'],
    },
    cookies: [
      { domain: '.deepseek.com', name: 'ds_session_id', value: 'session-value' },
      { domain: 'chat.deepseek.com', name: 'smidV2', value: 'smid-value' },
      { domain: '.example.com', name: 'ignored', value: 'not-a-deepseek-cookie' },
    ],
    requestHeaders: [
      { 'X-Hif-Dliq': 'network-dliq', Authorization: 'Bearer fallback-token' },
      { 'x-hif-leim': 'network-leim' },
    ],
  });

  assert.deepEqual(auth, {
    token: 'bearer-token',
    cookie: 'ds_session_id=session-value; smidV2=smid-value',
    hif_dliq: 'dliq-value',
    hif_leim: 'leim-value',
    wasmUrl: 'https://fe-static.deepseek.com/chat/static/sha3_custom.wasm',
    baseUrl: 'https://chat.deepseek.com',
  });
});

test('buildAuth falls back to captured authorization headers and default wasm URL', () => {
  const auth = buildAuth({
    pageState: { localStorage: {}, sessionStorage: {}, resources: [] },
    cookies: [{ domain: '.deepseek.com', name: 'session', value: 'cookie-value' }],
    requestHeaders: [{ authorization: 'Bearer header-token' }],
  });
  assert.equal(auth.token, 'header-token');
  assert.equal(auth.cookie, 'session=cookie-value');
  assert.equal(auth.wasmUrl, 'https://fe-static.deepseek.com/chat/static/sha3_wasm_bg.7b9ca65ddd.wasm');
});

test('connectToExistingChrome attaches to the current stable Chrome without launching a profile', async () => {
  let received;
  const browser = { connected: true };
  const puppeteer = {
    async connect(options) {
      received = options;
      return browser;
    },
  };

  assert.equal(await connectToExistingChrome(puppeteer), browser);
  assert.deepEqual(received, {
    channel: 'chrome',
    defaultViewport: null,
    handleDevToolsAsPage: true,
  });
});

test('DeepSeek authorization reuses an existing DeepSeek tab in the current browser', async () => {
  const existingPage = { url: () => 'https://chat.deepseek.com/', broughtToFront: false,
    async bringToFront() { this.broughtToFront = true; } };
  const browser = { async pages() { return [existingPage]; },
    async newPage() { assert.fail('Should reuse the existing DeepSeek tab'); } };
  const page = await findOrOpenDeepSeekPage(browser);
  assert.equal(page, existingPage);
  assert.equal(page.broughtToFront, true);
});

test('DeepSeek authorization opens its site in the same browser when no DeepSeek tab exists', async () => {
  let created = false;
  const page = { navigatedTo: '', async goto(url) { this.navigatedTo = url; }, async bringToFront() {} };
  const browser = { async pages() { return []; }, async newPage() { created = true; return page; } };
  assert.equal(await findOrOpenDeepSeekPage(browser), page);
  assert.equal(created, true);
  assert.equal(page.navigatedTo, 'https://chat.deepseek.com/');
});
