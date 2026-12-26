/** Colours as in the app's menu: orange from 75%, red from 97%, where an account counts as limited. */
export const setMeter = (el: HTMLElement, percent: number) => {
  el.dataset.pct = String(percent);
  el.classList.toggle('warn', percent >= 75 && percent < 97);
  el.classList.toggle('full', percent >= 97);
  el.querySelector<HTMLElement>('.mini-bar i')?.style.setProperty('--p', String(percent));
};
