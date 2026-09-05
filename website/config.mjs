export function resolveConfig(env, plist) {
  const version = plist.match(/<key>CFBundleShortVersionString<\/key>\s*<string>([^<]+)<\/string>/)?.[1];
  if (!version || !/^\d+(\.\d+){0,2}$/.test(version)) throw new Error('应用版本号缺失或无效');
  let repository = env.QUOTAPEEK_REPOSITORY || '';
  if (!repository && env.VERCEL_GIT_REPO_OWNER && env.VERCEL_GIT_REPO_SLUG) {
    repository = `${env.VERCEL_GIT_REPO_OWNER}/${env.VERCEL_GIT_REPO_SLUG}`;
  }
  repository = repository.replace(/^https:\/\/github\.com\//, '').replace(/\/$/, '').replace(/\.git$/, '');
  if (repository && !/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(repository)) {
    throw new Error('QUOTAPEEK_REPOSITORY 应为 owner/repo 或 GitHub 仓库 HTTPS 地址');
  }
  const repositoryURL = repository ? `https://github.com/${repository}` : '';
  let downloadURL = env.QUOTAPEEK_DOWNLOAD_URL || '';
  if (downloadURL) {
    const parsed = new URL(downloadURL);
    if (parsed.protocol !== 'https:' || parsed.username || parsed.password) throw new Error('安装包地址必须是无凭据的 HTTPS URL');
  }
  return { version, repositoryURL, downloadURL, releasesURL: repositoryURL ? `${repositoryURL}/releases` : '' };
}

export function escapeHTML(value) {
  return String(value).replace(/[&<>"']/g, character => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[character]);
}
