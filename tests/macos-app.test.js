const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.resolve(__dirname, '..');
const { outputPathFromArgs } = require('../scripts/deepseek_chrome_auth');

test('Chrome authorization can save a new account to an explicit path', () => {
  assert.equal(outputPathFromArgs(['--output', 'data/accounts/second.json']), path.join(ROOT, 'data/accounts/second.json'));
  assert.equal(outputPathFromArgs(['-o', '/tmp/deepseek-second.json']), '/tmp/deepseek-second.json');
  assert.throws(() => outputPathFromArgs(['--output']), /requires a file path/);
});

test('macOS menu-bar app is built as part of the DeepseekWebAPI repository', () => {
  const source = fs.readFileSync(path.join(ROOT, 'macos/DeepseekWebAPIApp/main.swift'), 'utf8');
  const build = fs.readFileSync(path.join(ROOT, 'scripts/build-macos-app.sh'), 'utf8');
  const install = fs.readFileSync(path.join(ROOT, 'scripts/install-macos-app.sh'), 'utf8');
  assert.match(source, /MenuBarExtra/);
  assert.match(source, /deepseek-reasoner/);
  assert.match(source, /scripts\/deepseek_chrome_auth\.js/);
  assert.match(source, /task\.arguments = \["scripts\/deepseek_chrome_auth\.js", "--output", destination\.path\]/);
  assert.match(source, /复用当前已打开的 Google Chrome/);
  assert.match(source, /guard hasValidAuthFile\(activeAccountPath\)/);
  assert.match(source, /需重新登录/);
  assert.match(source, /DeepSeek 网页版 Token \+ Cookie 凭据/);
  assert.match(source, /DEEPSEEK_AUTH_PATH/);
  assert.match(source, /hasValidAuthFile\(self\.pendingAccountPath\)/);
  assert.match(source, /authOutputBuffer\.contains\("When the page is ready, press Enter"\)/);
  assert.match(source, /func deleteSelectedAccount\(\)/);
  assert.match(source, /FileManager\.default\.removeItem\(at: target\)/);
  assert.match(source, /当前 API 由其他进程管理/);
  assert.match(source, /删除当前账号/);
  assert.match(source, /FREEDEEPSEEK_GUI_OWNER_TOKEN/);
  assert.match(source, /terminateOrphanedManagedServerIfNeeded\(\)/);
  assert.match(source, /shutdownManagedServerSynchronously\(\)/);
  assert.match(source, /process\.waitUntilExit\(\)/);
  assert.match(build, /DeepseekWebAPI\.app/);
  assert.match(install, /ditto/);
  assert.match(install, /refusing to replace it/i);
});

test('Chrome account authorization exits after saving and tells users to sign into the new account', () => {
  const source = fs.readFileSync(path.join(ROOT, 'scripts/deepseek_chrome_auth.js'), 'utf8');
  assert.match(source, /sign out first, then sign in to the new account/i);
  assert.match(source, /Reusing your already-open Google Chrome session/);
  assert.match(source, /No extension or separate browser is required/);
  assert.match(source, /An existing DeepSeek tab is reused/);
  assert.doesNotMatch(source, /puppeteer\.launch\(/);
  assert.match(source, /process\.stdout\.write\('', \(\) => process\.exit\(code\)\)/);
});
