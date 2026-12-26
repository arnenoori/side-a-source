import './live-mock.css';
import { formatMemory } from './demo-core.mjs';

const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');
const WORKING_MB = 5735;
const IDLE_MB = 7270;

/** The Sessions list's own clean-up: the idle sessions fold into one row that can quit them. */
export function mountLiveMock(desk: HTMLElement) {
  const $ = <T extends HTMLElement = HTMLElement>(sel: string) => desk.querySelector<T>(sel)!;
  const fold = $('[data-fold]');
  const toggle = $<HTMLButtonElement>('[data-idle-toggle]');
  const quit = $<HTMLButtonElement>('[data-quit-idle]');
  const ask = $<HTMLDialogElement>('.lv-ask');
  const again = $<HTMLButtonElement>('[data-lv-again]');
  const total = $('[data-total]');
  const idle = [...desk.querySelectorAll<HTMLElement>('[data-idle]')];

  const unfold = (open: boolean) => {
    toggle.setAttribute('aria-expanded', String(open));
    idle.forEach(row => { row.hidden = !open; });
  };
  const set = (gone: boolean) => {
    unfold(!gone);
    fold.hidden = gone;
    again.hidden = !gone;
    fold.classList.remove('going');
    fold.inert = false;
    total.textContent = formatMemory(gone ? WORKING_MB : WORKING_MB + IDLE_MB);
  };

  toggle.addEventListener('click', () => unfold(toggle.getAttribute('aria-expanded') !== 'true'));
  quit.addEventListener('click', () => ask.show());
  desk.addEventListener('pointerdown', e => { if (ask.open && !e.composedPath().includes(ask)) ask.close(); });
  $('[data-quit-no]').addEventListener('click', () => { ask.close(); quit.focus({ preventScroll: true }); });
  desk.addEventListener('keydown', e => { if (e.key === 'Escape' && ask.open) { ask.close(); quit.focus({ preventScroll: true }); } });
  $('[data-quit-yes]').addEventListener('click', () => {
    ask.close();
    unfold(false);
    fold.classList.add('going');
    fold.inert = true;
    window.setTimeout(() => {
      set(true);
      $('[data-lv-status]').textContent = `Quit 2 sessions. ${formatMemory(IDLE_MB)} freed.`;
      again.focus({ preventScroll: true });
    }, reducedMotion.matches ? 0 : 260);
  });
  again.addEventListener('click', () => { set(false); $('[data-lv-status]').textContent = ''; quit.focus({ preventScroll: true }); });
}
