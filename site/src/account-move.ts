import './account-move.css';
import { setMeter } from './meter';

const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');

/** Personal's 5-hour limit climbing while its session works. The words under the name are the app's. */
const climb = [
  { percent: 94, caption: 'Limit in ~6m', clock: '3:41', elapsed: '1m 12s' },
  { percent: 95, caption: 'Limit in ~4m', clock: '3:43', elapsed: '3m 12s' },
  { percent: 96, caption: 'Limit in ~2m', clock: '3:45', elapsed: '5m 12s' },
  { percent: 97, caption: 'Back in 1h 40m', clock: '3:47', elapsed: '7m 12s' },
];

/**
 * The account move, played once when it scrolls into view. The page ships the finished state, so without scripts and
 * with Reduce Motion that is what shows. Any press on an account stops the story and hands the menu over.
 */
export function mountMove(desk: HTMLElement, setActive: (id: string) => void) {
  const $ = <T extends HTMLElement = HTMLElement>(sel: string) => {
    const found = desk.querySelector<T>(sel);
    if (!found) throw new Error(`The account move has no ${sel}`);
    return found;
  };
  const notch = $('.move-notch');
  const notice = $<HTMLButtonElement>('[data-notice]');
  const again = $<HTMLButtonElement>('[data-again]');
  const working = $('[data-working]');
  const meter = $('[data-climb]');
  const label = $('[data-climb] .mini-l');
  const lines = [...desk.querySelectorAll<HTMLElement>('[data-line]')];
  let timers: Array<number> = [];

  const fit = () => {
    const open = notch.classList.contains('large');
    const width = Math.min(380, desk.clientWidth - 24);
    notch.style.setProperty('--event-w', `${width}px`);
    notch.style.setProperty('--w', open ? `${width}px` : 'var(--notch-w)');
    notch.style.setProperty('--h', open ? `${notice.offsetHeight}px` : 'var(--notch-h)');
  };
  const tell = (open: boolean) => {
    notch.classList.toggle('large', open);
    notice.classList.toggle('on', open);
    notice.inert = !open;
    fit();
  };
  const print = (upTo: number) => lines.forEach(line => { line.hidden = Number(line.dataset.line) > upTo; });
  const reach = (step: number) => {
    const at = climb[step];
    if (!at) return;
    setMeter(meter, at.percent);
    label.textContent = `5h ${at.percent}%`;
    $('[data-caption]').textContent = at.caption;
    $('[data-clock]').textContent = `Mon ${at.clock} PM`;
    $('[data-elapsed]').textContent = `(${at.elapsed})`;
    print(Math.min(step, 2));
  };
  const cancel = () => { timers.forEach(clearTimeout); timers = []; };
  const finish = () => {
    reach(climb.length - 1);
    print(lines.length);
    working.hidden = true;
    again.hidden = reducedMotion.matches;
  };
  const stop = () => {
    cancel();
    finish();
    tell(false);
  };
  const rewind = () => {
    cancel();
    again.hidden = true;
    working.hidden = false;
    desk.classList.remove('telling');
    setActive('personal');
    tell(false);
    reach(0);
  };
  const play = () => {
    rewind();
    const story: Array<[number, () => void]> = [
      [900, () => reach(1)],
      [1600, () => reach(2)],
      [2300, () => reach(3)],
      [3100, () => { desk.classList.add('telling'); setActive('studio'); tell(true); }],
      [4900, () => { $('[data-elapsed]').textContent = '(7m 40s)'; print(3); }],
      [6000, finish],
    ];
    timers = story.map(([at, run]) => window.setTimeout(run, at));
  };

  notice.addEventListener('click', () => { stop(); $('.desk-status').focus({ preventScroll: true }); });
  again.addEventListener('click', () => { $('.desk-status').focus({ preventScroll: true }); play(); });
  new ResizeObserver(fit).observe(desk);

  if (!reducedMotion.matches) {
    rewind();
    new IntersectionObserver((entries, observer) => {
      // Most of the desk shows, or, in a window too short for that, the desk fills most of the window.
      if (!entries.some(entry => entry.intersectionRatio >= 0.6 || entry.intersectionRect.height >= innerHeight * 0.7)) return;
      observer.disconnect();
      play();
    }, { threshold: [0.2, 0.3, 0.4, 0.5, 0.6] }).observe(desk);
  }
  return { stop };
}
