import test from 'node:test';
import assert from 'node:assert/strict';
import { resolveConfig, escapeHTML } from '../config.mjs';

const plist = '<key>CFBundleShortVersionString</key>\n<string>0.1.0</string>';
test('本地未配置仓库时不生成虚构的下载地址', () => {
  assert.deepEqual(resolveConfig({}, plist), { version: '0.1.0', repositoryURL: '', releasesURL: '', downloadURL: '' });
});
test('从 Vercel Git 环境获得仓库，手动配置优先', () => {
  const env = { VERCEL_GIT_REPO_OWNER: 'fixture-owner', VERCEL_GIT_REPO_SLUG: 'quota-fixture' };
  assert.equal(resolveConfig(env, plist).releasesURL, 'https://github.com/fixture-owner/quota-fixture/releases');
  assert.equal(resolveConfig({ ...env, QUOTAPEEK_REPOSITORY: 'https://github.com/another/fixture.git/' }, plist).repositoryURL, 'https://github.com/another/fixture');
});
test('允许独立 HTTPS 安装包地址，拒绝可执行链接与内嵌凭据', () => {
  const url = 'https://example.com/QuotaPeek-0.1.0.dmg';
  assert.equal(resolveConfig({ QUOTAPEEK_DOWNLOAD_URL: url }, plist).downloadURL, url);
  for (const value of ['javascript:alert(1)', 'http://example.com/file', 'https://user:secret@example.com/file', 'not-a-url']) {
    assert.throws(() => resolveConfig({ QUOTAPEEK_DOWNLOAD_URL: value }, plist));
  }
});
test('无效仓库和版本不能进入生成页面', () => {
  for (const value of ['https://evil.example/a/b', 'owner/repo/more', 'owner/<script>', 'owner/repo?q=1']) {
    assert.throws(() => resolveConfig({ QUOTAPEEK_REPOSITORY: value }, plist));
  }
  assert.throws(() => resolveConfig({}, '<string>0.1.0</string>'));
  assert.throws(() => resolveConfig({}, plist.replace('0.1.0', '<script>')));
});
test('环境变量插入 HTML 时正确转义', () => {
  assert.equal(escapeHTML('https://example.com/?a="x"&b=\'y\'<z>'), 'https://example.com/?a=&quot;x&quot;&amp;b=&#39;y&#39;&lt;z&gt;');
});
