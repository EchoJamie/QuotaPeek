import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFile, stat, mkdtemp, rm } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const website = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
test('静态构建产出完整页面和本地资源，不依赖开发环境下载地址', async () => {
  const env = { ...process.env };
  for (const key of ['QUOTAPEEK_REPOSITORY', 'QUOTAPEEK_DOWNLOAD_URL', 'VERCEL_GIT_REPO_OWNER', 'VERCEL_GIT_REPO_SLUG']) delete env[key];
  const output = await mkdtemp(path.join(os.tmpdir(), 'quotapeek-website-'));
  try {
    execFileSync(process.execPath, ['build.mjs', output], { cwd: website, env });
    const index = await readFile(path.join(output, 'index.html'), 'utf8');
    assert.match(index, /安装包准备中/);
    assert.doesNotMatch(index, /https:\/\/github.com\/fixture/);
    for (const page of ['index.html', 'credits.html']) {
      const html = await readFile(path.join(output, page), 'utf8');
      assert.doesNotMatch(html, /\{\{[A-Z_]+\}\}/);
      assert.doesNotMatch(html, /href="\/[^"#\s]+\.html"/);
      for (const [, url] of html.matchAll(/(?:href|src|srcset)="(\/[^"\s]*)"/g)) {
        const candidate = url === '/' ? 'index.html' : url.slice(1);
        const file = path.extname(candidate) ? candidate : `${candidate}.html`;
        assert.ok((await stat(path.join(output, file))).size > 0, `${page}: ${url}`);
      }
      for (const [, anchor] of html.matchAll(/href="#([^"\s]+)"/g)) assert.ok(html.includes(`id="${anchor}"`), `${page}: #${anchor}`);
    }
    const license = await readFile(path.join(output, 'assets/CodexBar-LICENSE.txt'), 'utf8');
    assert.match(license, /MIT License/);
    const style = await readFile(path.join(output, 'style.css'), 'utf8');
    assert.ok(style.includes('.provider-strip{display:flex;flex-wrap:wrap;'));
    assert.ok(style.includes('.hero-copy{min-width:0}'));
    const deployment = JSON.parse(await readFile(path.join(website, '../vercel.json'), 'utf8'));
    assert.equal(deployment.outputDirectory, 'website/dist');
  } finally {
    await rm(output, { recursive: true, force: true });
  }
});
