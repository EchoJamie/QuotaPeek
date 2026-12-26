const screenshot = document.querySelector('#app-screenshot');
const picture = document.querySelector('#preview-picture');
const themeButtons = document.querySelectorAll('[data-theme]');
const systemTheme = window.matchMedia('(prefers-color-scheme: dark)');
let userSelected = false;

function showTheme(theme) {
  if (!screenshot || !picture) return;
  picture.querySelector('source')?.remove();
  screenshot.src = `/assets/menu-${theme}.png`;
  screenshot.alt = `QuotaPeek · 量见 ${theme === 'dark' ? '深' : '浅'}色面板演示：Codex、MiniMax 和 Antigravity 剩余额度，以及 DeepSeek 人民币余额`;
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

const questions = [...document.querySelectorAll('.question-list details')];
const questionAnimations = new WeakMap();
const reducedMotion = window.matchMedia('(prefers-reduced-motion: reduce)');

function setQuestionExpanded(details, expanded) {
  const isCurrentlyExpanded = details.dataset.expanded === undefined ? details.open : details.dataset.expanded === 'true';
  if (isCurrentlyExpanded === expanded && (questionAnimations.has(details) || details.open === expanded)) return;
  const answer = details.querySelector('.question-answer');
  const previous = questionAnimations.get(details);
  const startHeight = answer.getBoundingClientRect().height;
  previous?.cancel();
  questionAnimations.delete(details);
  details.dataset.expanded = String(expanded);
  if (reducedMotion.matches) {
    details.open = expanded;
    return;
  }
  details.open = true;
  const animation = answer.animate(
    [{ height: `${startHeight}px` }, { height: `${expanded ? answer.scrollHeight : 0}px` }],
    { duration: 220, easing: 'cubic-bezier(.2,.7,.2,1)' },
  );
  questionAnimations.set(details, animation);
  animation.onfinish = () => {
    if (questionAnimations.get(details) !== animation) return;
    details.open = expanded;
    questionAnimations.delete(details);
  };
}

for (const details of questions) {
  details.addEventListener('toggle', () => {
    if (questionAnimations.has(details)) return;
    details.dataset.expanded = String(details.open);
  });
  details.querySelector('summary').addEventListener('click', event => {
    event.preventDefault();
    const expanded = details.dataset.expanded === undefined ? details.open : details.dataset.expanded === 'true';
    if (!expanded) {
      for (const other of questions) {
        if (other !== details && (other.dataset.expanded === 'true' || (other.open && other.dataset.expanded === undefined))) {
          setQuestionExpanded(other, false);
        }
      }
    }
    setQuestionExpanded(details, !expanded);
  });
}

function expandHashQuestion(hash = window.location.hash) {
  if (!hash || hash === '#') return;
  let target;
  try {
    target = document.getElementById(decodeURIComponent(hash.slice(1)));
  } catch {
    return;
  }
  if (!target || target.tagName !== 'DETAILS') return;
  for (const other of questions) {
    if (other !== target && (other.dataset.expanded === 'true' || (other.open && other.dataset.expanded === undefined))) {
      setQuestionExpanded(other, false);
    }
  }
  setQuestionExpanded(target, true);
}

expandHashQuestion();
window.addEventListener('hashchange', () => expandHashQuestion());
for (const link of document.querySelectorAll('a[href^="#"]')) {
  link.addEventListener('click', () => {
    const href = link.getAttribute('href');
    if (href) expandHashQuestion(href);
  });
}
