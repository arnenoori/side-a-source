import './style.css';
// The first screen shows the top of the demos, so their styles load with the page and not with their scripts.
import './how.css';
import './app-mock.css';
import './keep-awake.css';
import './remote.css';
import { analytics } from './analytics';
import { initLoveEggs } from './love-egg';
import builtDownload from './generated/download.json';
import { appcastRelease, newer, releaseStatus } from './release.mjs';
import { isHandheld, platformDownloads, visitorPlatform } from './platform.mjs';

analytics.capture('$pageview');
// oxlint-disable-next-line no-console -- the console greeting is the point.
console.log('%cSide A%c  Read the source: https://github.com/arnenoori/side-a-source  (and try the Konami code)', 'font-weight:600', 'color:#657069');
const analyticsToggle = document.querySelector<HTMLInputElement>('#analytics-enabled')!;
analyticsToggle.checked = analytics.isEnabled();
analyticsToggle.disabled = analytics.privacySignal();
analyticsToggle.addEventListener('change', () => analytics.setDisabled(!analyticsToggle.checked));

document.querySelectorAll<HTMLButtonElement>('[data-dialog]').forEach(button => {
  button.addEventListener('click', () => (document.getElementById(button.dataset.dialog!) as HTMLDialogElement).showModal());
});
document.querySelectorAll<HTMLDialogElement>('dialog').forEach(dialog => {
  dialog.querySelector('[data-close]')?.addEventListener('click', () => dialog.close());
  dialog.addEventListener('click', event => { if (event.target === dialog) { const r = dialog.getBoundingClientRect(); if (event.clientX < r.left || event.clientX > r.right || event.clientY < r.top || event.clientY > r.bottom) dialog.close(); } });
});

const siteURL = 'https://getsidea.com/';
const visitor = visitorPlatform(navigator);
const handheld = isHandheld(visitor);
const computer = visitor === 'ios' ? 'Mac' : 'computer';
const theirs = handheld ? { label: 'canShare' in navigator ? `Send to your ${computer}` : 'Copy the link', href: siteURL } : platformDownloads[visitor];
const labels = document.querySelectorAll('[data-download-label]');
const releaseLine = document.querySelector('#release-status')!;
document.querySelectorAll<HTMLElement | SVGElement>('[data-for]').forEach(item => item.toggleAttribute('hidden', !item.dataset.for!.split(' ').includes(visitor)));
if (theirs) {
  for (const link of document.querySelectorAll<HTMLAnchorElement>('#download, [data-download=cta]')) {
    link.removeAttribute('data-download');
    link.href = theirs.href;
    if (handheld) link.addEventListener('click', event => { event.preventDefault(); void sendToComputer(); });
  }
  labels.forEach(label => { label.textContent = theirs.label; });
  releaseLine.textContent = '';
}
// A phone can't run any of the downloads, so its button hands the address to a computer that can.
async function sendToComputer() {
  if ('canShare' in navigator) {
    try { await navigator.share({ url: siteURL }); return; } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
    }
  }
  const copied = await navigator.clipboard?.writeText(siteURL).then(() => true, () => false);
  labels.forEach(label => { label.textContent = copied ? 'Copied' : 'getsidea.com'; });
  releaseLine.textContent = copied ? 'Copied the link to getsidea.com' : `Open getsidea.com on your ${computer}`;
  if (copied) setTimeout(() => { labels.forEach(label => { label.textContent = 'Copy the link'; }); }, 2000);
}
const downloads = [...document.querySelectorAll<HTMLAnchorElement>('[data-download]')];
type Release = { version: string, url: string, size?: number };
let offered = builtDownload as Release | null;
function offer(release: Release) {
  offered = release;
  downloads.forEach(link => { link.href = release.url; });
  if (theirs) return;
  labels.forEach(label => { label.textContent = 'Download for Mac'; });
  releaseLine.textContent = releaseStatus(release);
}
downloads.forEach(link => link.addEventListener('click', () => {
  if (offered) analytics.capture('download_clicked', { version: offered.version, source: link.dataset.download || 'hero' });
  else analytics.capture('release_list_opened');
}));
// The site itself passes on the app's update feed, so a release that came out after this page was built is offered too.
async function checkForNewer() {
  try {
    const response = await fetch('./appcast.xml', { signal: AbortSignal.timeout(7000), credentials: 'omit' });
    if (!response.ok) throw new Error('Update feed unavailable');
    const release = appcastRelease(await response.text());
    if (release && (!offered || newer(release.version, offered.version))) offer(release);
  } catch { analytics.capture('release_lookup_failed'); }
}
void checkForNewer();
const fallback = document.querySelector<HTMLImageElement>('#fallback')!;
const connection = (navigator as Navigator & { connection?: { saveData?: boolean } }).connection;
const lightweight = matchMedia('(prefers-reduced-motion: reduce), (max-width: 600px), (pointer: coarse)').matches
  || connection?.saveData === true || (navigator.hardwareConcurrency || 8) <= 4;
const idle = () => new Promise<void>(resolve => ('requestIdleCallback' in window
  ? requestIdleCallback(() => resolve(), { timeout: 2000 }) : setTimeout(resolve, 200)));
if (lightweight) {
  document.querySelector<HTMLCanvasElement>('#player')!.hidden = true;
} else {
  void fallback.decode().catch(() => {}).then(idle).then(() => import('./player')).then(({ startPlayer }) => startPlayer()).catch(error => {
    analytics.capture('demo_load_failed');
    console.warn('Interactive preview unavailable; showing the product image.', error);
    document.querySelector<HTMLCanvasElement>('#player')!.hidden = true;
  });
}

// WebMCP is progressive enhancement: current draft uses document; early browsers use navigator.
// These tools only expose the same public information a visitor can read on the page.
import { createAgentTools } from './agent-tools.mjs';
type ModelContext = { registerTool: (tool: ReturnType<typeof createAgentTools>[number]) => void | Promise<void> };
const modelContext = (document as Document & { modelContext?: ModelContext }).modelContext
  ?? (navigator as Navigator & { modelContext?: ModelContext }).modelContext;
if (modelContext?.registerTool) {
  for (const tool of createAgentTools()) {
    try { void Promise.resolve(modelContext.registerTool(tool)).catch(() => {}); } catch { /* Early implementations may differ. */ }
  }
}

const mark = document.querySelector<HTMLElement>('.disc-mark');
let turns = 0, taps = 0, lastTap = 0;
mark?.addEventListener('click', event => {
  event.preventDefault();
  mark.style.transform = `rotate(${++turns * 180}deg)`;
  taps = performance.now() - lastTap < 600 ? taps + 1 : 1;
  lastTap = performance.now();
  if (taps === 5) { taps = 0; dispatchEvent(new Event('sidea:shuffle')); }
});

initLoveEggs();

const how = document.querySelector<HTMLElement>('#how');
if (how) {
  let started = false;
  const loadHow = () => {
    if (started) return;
    started = true;
    // oxlint-disable-next-line promise/always-return -- the callback ends the chain; the catch below is the handler.
    import('./how').then(({ mountHow }) => {
      mountHow(how);
      const target = location.hash.length > 1 ? document.getElementById(location.hash.slice(1)) : null;
      if (target && how.contains(target)) target.scrollIntoView();
    }).catch(error => console.warn('How it works demos unavailable.', error));
  };
  if (location.hash.length > 1) loadHow();
  for (const type of ['scroll', 'keydown', 'pointerdown', 'hashchange']) addEventListener(type, loadHow, { once: true, passive: true });
  addEventListener('load', () => ('requestIdleCallback' in window ? requestIdleCallback(loadHow, { timeout: 3000 }) : setTimeout(loadHow, 1500)));
}
