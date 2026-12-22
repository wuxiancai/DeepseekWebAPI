#!/usr/bin/env node
// Attach to the user's existing Chrome profile; never launch an isolated browser.
const path = require('node:path');
const { spawn } = require('node:child_process');
const readline = require('node:readline');
const puppeteer = require('puppeteer-core');
const { loadDotEnv } = require('../lib/env');
const { defaultAuthOutputPath, secureWriteJson } = require('./auth_import');
const { buildAuth, connectToExistingChrome } = require('./chrome_auth');

const ROOT = path.resolve(__dirname, '..');
const DEEPSEEK_URL = 'https://chat.deepseek.com/';
loadDotEnv(path.join(ROOT, '.env'));
function outputPathFromArgs(argv = process.argv.slice(2)) {
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--output' || argv[i] === '-o') {
      if (!argv[i + 1] || argv[i + 1].startsWith('-')) throw new Error(`${argv[i]} requires a file path`);
      return path.resolve(argv[i + 1]);
    }
    if (argv[i].startsWith('--output=')) return path.resolve(argv[i].slice('--output='.length));
  }
  return defaultAuthOutputPath(process.env, ROOT);
}
const OUT = outputPathFromArgs();

function ask(question) {
  const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
  return new Promise(resolve => {
    let answered = false;
    rl.question(question, answer => {
      answered = true;
      rl.close();
      resolve(answer);
    });
    rl.on('close', () => { if (!answered) resolve(''); });
  });
}

function openDefaultBrowser(url) {
  let command;
  let args;
  if (process.platform === 'darwin') [command, args] = ['open', ['-a', 'Google Chrome', url]];
  else if (process.platform === 'win32') [command, args] = ['cmd', ['/c', 'start', '', url]];
  else [command, args] = ['xdg-open', [url]];
  const child = spawn(command, args, { detached: true, stdio: 'ignore' });
  child.unref();
}

async function findOrOpenDeepSeekPage(browser) {
  const pages = await browser.pages();
  let page = pages.find(candidate => {
    try { return new URL(candidate.url()).hostname === 'chat.deepseek.com'; }
    catch { return false; }
  });
  if (!page) {
    page = await browser.newPage();
    await page.goto(DEEPSEEK_URL, { waitUntil: 'domcontentloaded', timeout: 60000 });
  }
  await page.bringToFront();
  return page;
}

async function readPageState(page) {
  return page.evaluate(() => {
    const collect = storage => {
      const values = {};
      for (let index = 0; index < storage.length; index++) {
        const key = storage.key(index);
        values[key] = storage.getItem(key);
      }
      return values;
    };
    return {
      href: location.href,
      localStorage: collect(localStorage),
      sessionStorage: collect(sessionStorage),
      resources: performance.getEntriesByType('resource')
        .map(resource => resource.name)
        .filter(name => /wasm|chat\/completion|pow|chat_session/i.test(name))
        .slice(-100),
    };
  });
}

async function main() {
  let browser;
  let cdp;
  try {
    console.log('[auth] Reusing your already-open Google Chrome session. No extension or separate browser is required.');
    console.log('[auth] Requesting permission to connect to the existing Chrome session…');
    try {
      browser = await connectToExistingChrome(puppeteer);
    } catch (initialError) {
      console.log(`[auth] Could not attach to the current Chrome session: ${String(initialError?.message || initialError).split('\n')[0]}`);
      console.log('[auth] Opening Chrome remote-debugging settings.');
      openDefaultBrowser('chrome://inspect/#remote-debugging');
      console.log('[auth] In the already-open Chrome, enable “Allow remote debugging for this browser instance” if it is off.');
      await ask('[auth] After enabling it, press Enter here. Chrome may then ask you to approve the connection: ');
      console.log('[auth] Retrying connection to the existing Chrome session…');
      browser = await connectToExistingChrome(puppeteer);
    }
    console.log('[auth] Connected to the existing Chrome session.');

    const page = await findOrOpenDeepSeekPage(browser);
    cdp = await page.createCDPSession();
    const requestHeaders = [];
    cdp.on('Network.requestWillBeSent', event => requestHeaders.push(event.request?.headers || {}));
    cdp.on('Network.requestWillBeSentExtraInfo', event => requestHeaders.push(event.headers || {}));
    await cdp.send('Network.enable');

    console.log('[auth] DeepSeek is open in your existing browser. An existing DeepSeek tab is reused; otherwise a tab is opened in this same browser.');
    console.log('[auth] IMPORTANT: use the NEW DeepSeek account for this account file. If this tab is still signed in to your first account, sign out first, then sign in to the new account. Send one short message (for example: ok) so DeepSeek initializes the session.');
    await ask('[auth] When the page is ready, press Enter here to capture the session: ');

    const pageState = await readPageState(page);
    const cookieResult = await cdp.send('Network.getAllCookies');
    const auth = buildAuth({
      pageState,
      cookies: cookieResult.cookies || [],
      requestHeaders,
    });
    if (!auth.token || !auth.cookie) {
      console.error(`[auth] NOT saved: token ${auth.token ? 'present' : 'missing'}, cookies ${auth.cookie ? 'present' : 'missing'}. Existing auth file was left unchanged.`);
      process.exitCode = 2;
      return;
    }

    secureWriteJson(OUT, auth);
    console.log(`[auth] Saved securely: ${OUT}`);
    console.log(`[auth] token: OK (${auth.token.length} chars)`);
    console.log(`[auth] cookies: OK (${auth.cookie.split(';').filter(Boolean).length})`);
    console.log(`[auth] hif headers: ${auth.hif_dliq || auth.hif_leim ? 'captured' : 'not captured/optional'}`);
  } finally {
    try { await cdp?.detach(); } catch {}
    // Disconnect only. Never close the user's Chrome or its tabs.
    try { browser?.disconnect(); } catch {}
  }
}

module.exports = { outputPathFromArgs, findOrOpenDeepSeekPage, readPageState };

if (require.main === module) {
  main().then(() => {
    // Puppeteer/Chrome can leave auxiliary handles alive after disconnecting.
    // The authorization result is already written at this point; do not leave
    // the menu-bar app waiting forever for a child process that has finished.
    const code = Number.isInteger(process.exitCode) ? process.exitCode : 0;
    process.stdout.write('', () => process.exit(code));
  }).catch(error => {
    const message = String(error?.message || error);
    if (/Could not find.*Chrome|Could not resolve.*Chrome|browser.*not found/i.test(message)) {
      console.error('[auth] Could not attach to Google Chrome. Confirm Chrome is installed and remote debugging is enabled at chrome://inspect/#remote-debugging.');
    } else {
      console.error('[auth] ERROR:', message);
    }
    process.exit(1);
  });
}
