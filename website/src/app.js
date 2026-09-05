const screenshot = document.querySelector('#app-screenshot');
const picture = document.querySelector('#preview-picture');
const themeButtons = document.querySelectorAll('[data-theme]');
const systemTheme = window.matchMedia('(prefers-color-scheme: dark)');
let userSelected = false;

function showTheme(theme) {
  if (!screenshot || !picture) return;
  picture.querySelector('source')?.remove();
  screenshot.src = `/assets/menu-${theme}.png`;
  screenshot.alt = `QuotaPeek ${theme === 'dark' ? '深' : '浅'}色面板演示：Codex 和 MiniMax 剩余额度，以及 DeepSeek 人民币余额`;
  for (const button of themeButtons) button.setAttribute('aria-pressed', String(button.dataset.theme === theme));
}

showTheme(systemTheme.matches ? 'dark' : 'light');
for (const button of themeButtons) {
  button.addEventListener('click', () => {
    userSelected = true;
    showTheme(button.dataset.theme);
  });
}
systemTheme.addEventListener('change', event => {
  if (!userSelected) showTheme(event.matches ? 'dark' : 'light');
});
