import './app-mock.css';
import { mountMove } from './account-move';
import { setMeter } from './meter';

const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');

export function mountAppMock(desk: HTMLElement) {
  const $ = <T extends Element = HTMLElement>(sel: string) => desk.querySelector<T & Element>(sel);
  const $$ = <T extends Element = HTMLElement>(sel: string) => [...desk.querySelectorAll(sel)] as Array<T>;

  const meters = $$('[data-pct]');
  const fill = () => meters.forEach(el => setMeter(el, el.hasAttribute('data-empty') ? 0 : Number(el.dataset.pct)));
  fill();

  const setActive = (id: string) => {
    // The account in use has no Use button, so the focus moves on before its button hides.
    if (document.activeElement === $(`[data-use="${id}"]`)) $<HTMLButtonElement>('.desk-status')?.focus({ preventScroll: true });
    $$('[data-account]').forEach(row => row.classList.toggle('active', row.dataset.account === id));
  };
  const move = mountMove(desk, setActive);
  const use = (id: string) => { move.stop(); setActive(id); };
  $$<HTMLButtonElement>('[data-use]').forEach(b => b.addEventListener('click', e => { e.stopPropagation(); use(b.dataset.use!); }));
  $$('.mm-row[data-account]').forEach(row => row.addEventListener('click', () => use(row.dataset.account!)));

  const limited = $<HTMLButtonElement>('.mm-limited');
  limited?.addEventListener('click', () => {
    const open = limited.getAttribute('aria-expanded') !== 'true';
    limited.setAttribute('aria-expanded', String(open));
    const rows = document.getElementById(limited.getAttribute('aria-controls') ?? '');
    if (rows) rows.hidden = !open;
  });
  const refresh = $<HTMLButtonElement>('[data-refresh]');
  refresh?.addEventListener('click', () => {
    refresh.classList.remove('spinning');
    void refresh.offsetWidth; // oxlint-disable-line typescript/no-meaningless-void-operator -- reading offsetWidth forces a reflow, so the animation restarts
    refresh.classList.add('spinning');
    meters.forEach(el => el.querySelector<HTMLElement>('.mini-bar i')?.style.setProperty('--p', '0'));
    window.setTimeout(fill, reducedMotion.matches ? 0 : 260);
  });

  mountEasterEggs(desk);
}

function mountEasterEggs(desk: HTMLElement) {
  const menu = desk.querySelector<HTMLElement>('.mm')!;
  const item = desk.querySelector<HTMLButtonElement>('.desk-status')!;
  const setMenu = (open: boolean) => {
    menu.classList.toggle('closed', !open);
    menu.inert = !open;
    item.setAttribute('aria-expanded', String(open));
  };
  item.addEventListener('click', () => { if (item.ariaDisabled !== 'true') setMenu(menu.classList.contains('closed')); });
  menu.addEventListener('keydown', e => { if (e.key === 'Escape') { setMenu(false); item.focus(); } });

  desk.querySelector('[data-quit-app]')?.addEventListener('click', () => {
    item.focus({ preventScroll: true });
    setMenu(false);
    item.classList.add('gone');
    item.ariaDisabled = 'true';
    window.setTimeout(() => { item.classList.remove('gone'); item.ariaDisabled = null; }, 1800);
  });

  const spin = desk.querySelector<HTMLButtonElement>('[data-spin]');
  const disc = spin?.querySelector<SVGElement>('svg');
  if (spin && disc) {
    let angle = 0, velocity = 0, last = 0, frame = 0;
    const tick = (now: number) => {
      const dt = Math.min(0.05, (now - last) / 1000);
      last = now;
      velocity *= Math.exp(-1.4 * dt);
      angle = (angle + velocity * dt) % 360;
      disc.style.transform = `rotate(${angle}deg)`;
      frame = velocity > 6 ? requestAnimationFrame(tick) : 0;
    };
    spin.addEventListener('click', () => {
      if (reducedMotion.matches) return;
      velocity = Math.min(velocity + 1000, 3000);
      if (!frame) { last = performance.now(); frame = requestAnimationFrame(tick); }
    });
  }
}
