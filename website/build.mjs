import { readFile, writeFile, mkdir, copyFile, rm } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import { resolveConfig, escapeHTML } from './config.mjs';

const directory = path.dirname(fileURLToPath(import.meta.url));
const root = path.dirname(directory);
const output = process.argv[2] ? path.resolve(process.argv[2]) : path.join(directory, 'dist');
if (output === path.parse(output).root || output === root || output === directory) {
  throw new Error(`不安全的输出目录：${output}`);
}
const config = resolveConfig(process.env, await readFile(path.join(root, 'Resources/Info.plist'), 'utf8'));
const externalLink = (url, label, className = '') => `<a class="${className}" href="${escapeHTML(url)}" target="_blank" rel="noopener noreferrer">${label}</a>`;
const tokens = {
  VERSION: config.version,
  SOURCE_NAV: config.repositoryURL ? externalLink(config.repositoryURL, 'GitHub ↗', 'source-link') : '',
  SOURCE_FOOTER: config.repositoryURL ? externalLink(config.repositoryURL, '源代码 ↗') : '<a href="#setup">使用指南</a>',
  DOWNLOAD_BUTTON: config.downloadURL
    ? externalLink(config.downloadURL, '下载 QuotaPeek <span aria-hidden="true">↓</span>', 'button primary')
    : config.releasesURL
      ? externalLink(config.releasesURL, '前往 GitHub 发布页 <span aria-hidden="true">↗</span>', 'button primary')
      : '<span class="release-pending">安装包准备中</span>',
  DOWNLOAD_NOTE: config.downloadURL ? '下载后打开 DMG，将 QuotaPeek 拖入“应用程序”。'
    : config.releasesURL ? '安装包以 GitHub Releases 实际发布的版本为准。' : '安装包发布后会在这里提供获取入口。你也可以从源码构建。',
};
await rm(output, { recursive: true, force: true });
await mkdir(path.join(output, 'assets'), { recursive: true });
for (const file of ['index.html', 'credits.html']) {
  const template = await readFile(path.join(directory, 'src', file), 'utf8');
  const rendered = template.replace(/\{\{([A-Z_]+)\}\}/g, (_, key) => {
    if (!(key in tokens)) throw new Error(`未定义的模板字段 ${key}`);
    return tokens[key];
  });
  await writeFile(path.join(output, file), rendered);
}
for (const file of ['style.css', 'app.js']) await copyFile(path.join(directory, 'src', file), path.join(output, file));
const assets = {
  'app-icon.png': 'Resources/AppIcon.png',
  'menu-light.png': 'website/assets/menu-light.png',
  'menu-dark.png': 'website/assets/menu-dark.png',
  'codex.svg': 'Sources/QuotaPeek/Resources/ProviderIcons/codex.svg',
  'minimax.svg': 'Sources/QuotaPeek/Resources/ProviderIcons/minimax.svg',
  'deepseek.svg': 'Sources/QuotaPeek/Resources/ProviderIcons/deepseek.svg',
  'antigravity.svg': 'Sources/QuotaPeek/Resources/ProviderIcons/antigravity.svg',
  'CodexBar-LICENSE.txt': 'Sources/QuotaPeek/Resources/CodexBar-LICENSE.txt',
};
for (const [name, source] of Object.entries(assets)) await copyFile(path.join(root, source), path.join(output, 'assets', name));
console.log(`QuotaPeek ${config.version} 产品站已构建：${output}`);
if (!config.repositoryURL) console.log('本地未配置仓库；Vercel Git 集成可自动填入，也可设置 QUOTAPEEK_REPOSITORY。');
