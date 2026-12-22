const DEFAULT_WASM = 'https://fe-static.deepseek.com/chat/static/sha3_wasm_bg.7b9ca65ddd.wasm';

function normalizeToken(raw) {
  if (!raw) return '';
  try {
    const parsed = JSON.parse(raw);
    if (parsed && typeof parsed === 'object') {
      return String(parsed.value || parsed.token || parsed.access_token || parsed.accessToken || '').trim();
    }
    if (typeof parsed === 'string') return parsed.trim();
  } catch {}
  return String(raw).trim().replace(/^Bearer\s+/i, '');
}

function buildAuth({ pageState = {}, cookies = [], requestHeaders = [] } = {}) {
  const stores = [pageState.localStorage || {}, pageState.sessionStorage || {}];
  let token = '';
  for (const store of stores) {
    for (const key of ['userToken', 'token', 'auth_token', 'access_token', 'accessToken']) {
      token = normalizeToken(store[key]);
      if (token) break;
    }
    if (token) break;
  }
  if (!token) {
    for (const store of stores) {
      const entry = Object.entries(store).find(([key, value]) => /token/i.test(key) && value);
      if (entry) {
        token = normalizeToken(entry[1]);
        if (token) break;
      }
    }
  }

  const deepseekCookies = cookies.filter(cookie => /(^|\.)deepseek\.com$/i.test(String(cookie.domain || '')));
  const cookie = deepseekCookies.map(item => `${item.name}=${item.value}`).join('; ');
  let hif_dliq = '';
  let hif_leim = '';
  for (const headers of requestHeaders) {
    for (const [name, value] of Object.entries(headers || {})) {
      const key = name.toLowerCase();
      if (key === 'x-hif-dliq' && !hif_dliq) hif_dliq = String(value);
      if (key === 'x-hif-leim' && !hif_leim) hif_leim = String(value);
      if (key === 'authorization' && !token && /^Bearer\s+/i.test(String(value))) {
        token = String(value).replace(/^Bearer\s+/i, '').trim();
      }
    }
  }

  const resources = Array.isArray(pageState.resources) ? pageState.resources : [];
  const wasmUrl = resources.find(url => /sha3.*\.wasm/i.test(url)) || DEFAULT_WASM;
  return {
    token,
    cookie,
    hif_dliq: String(stores[0].hif_dliq || stores[1].hif_dliq || hif_dliq || ''),
    hif_leim: String(stores[0].hif_leim || stores[1].hif_leim || hif_leim || ''),
    wasmUrl,
    baseUrl: 'https://chat.deepseek.com',
  };
}

async function connectToExistingChrome(puppeteer) {
  return puppeteer.connect({
    channel: 'chrome',
    defaultViewport: null,
    handleDevToolsAsPage: true,
  });
}

module.exports = { DEFAULT_WASM, normalizeToken, buildAuth, connectToExistingChrome };
