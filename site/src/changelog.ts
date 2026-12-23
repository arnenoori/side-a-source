import './style.css';
import './changelog.css';
import { compareSemver } from './changelog-core.mjs';
import { latestDownloadableRelease, latestSideadRelease, releaseAPI } from './release.mjs';

const entries = [...document.querySelectorAll<HTMLElement>('.cl-entry')];
const searchIndex = new Map(entries.map((entry) => [entry, (entry.textContent ?? '').toLowerCase()]));
const filterButtons = [...document.querySelectorAll<HTMLButtonElement>('.cl-pill[data-filter]')];
const searchInput = document.querySelector<HTMLInputElement>('#cl-search');
const statusEl = document.querySelector<HTMLElement>('#cl-status');
const emptyEl = document.querySelector<HTMLElement>('#cl-empty');
const archiveBar = document.querySelector<HTMLElement>('#cl-archive-bar');
const showAllButton = document.querySelector<HTMLButtonElement>('#cl-show-all');

let activePlatform = 'all';
let archiveExpanded = false;

function applyFilters() {
  const query = (searchInput?.value ?? '').trim().toLowerCase();
  const filtering = activePlatform !== 'all' || query.length > 0;
  let visibleCount = 0;

  for (const entry of entries) {
    const platforms = (entry.dataset.platforms ?? '').split(' ');
    const searchText = searchIndex.get(entry) ?? '';
    const isArchived = entry.dataset.archive === 'true';
    const matchesPlatform = activePlatform === 'all' || platforms.includes(activePlatform);
    const matchesQuery = !query || searchText.includes(query);
    const show = matchesPlatform && matchesQuery && (filtering || archiveExpanded || !isArchived);
    entry.hidden = !show;
    if (show) visibleCount += 1;
  }

  if (emptyEl) emptyEl.hidden = visibleCount > 0;
  if (archiveBar) archiveBar.hidden = filtering || archiveExpanded;
  if (statusEl) {
    if (filtering) {
      statusEl.hidden = false;
      statusEl.textContent = `${visibleCount} ${visibleCount === 1 ? 'release' : 'releases'} matching`;
    } else {
      statusEl.hidden = true;
      statusEl.textContent = '';
    }
  }
}

function revealTarget(hash: string) {
  const id = hash.replace(/^#/, '');
  if (!id) return;
  const target = document.getElementById(id);
  if (!target || !target.classList.contains('cl-entry')) return;
  if (target.dataset.archive === 'true') {
    archiveExpanded = true;
    applyFilters();
  }
  target.scrollIntoView({ behavior: 'auto', block: 'start' });
}

for (const button of filterButtons) {
  button.addEventListener('click', () => {
    activePlatform = button.dataset.filter ?? 'all';
    for (const candidate of filterButtons) {
      candidate.setAttribute('aria-pressed', String(candidate === button));
    }
    applyFilters();
  });
}

searchInput?.addEventListener('input', applyFilters);

showAllButton?.addEventListener('click', () => {
  archiveExpanded = true;
  applyFilters();
});

document.addEventListener('keydown', (event) => {
  if (event.key === '/' && !event.metaKey && !event.ctrlKey && !event.altKey) {
    const tag = document.activeElement?.tagName;
    if (tag === 'INPUT' || tag === 'TEXTAREA') return;
    event.preventDefault();
    searchInput?.focus();
  } else if (event.key === 'Escape' && document.activeElement === searchInput && searchInput) {
    searchInput.value = '';
    searchInput.blur();
    applyFilters();
  }
});

async function copyPermalink(link: HTMLAnchorElement, url: URL) {
  try {
    await navigator.clipboard.writeText(url.toString());
    link.classList.add('is-copied');
    window.setTimeout(() => link.classList.remove('is-copied'), 1400);
  } catch {
    // Clipboard permission denied; the address bar still holds the permalink hash.
  }
}

for (const link of document.querySelectorAll<HTMLAnchorElement>('.cl-ver[data-permalink]')) {
  link.addEventListener('click', (event) => {
    const id = link.dataset.permalink;
    if (!id || !navigator.clipboard?.writeText) return;
    event.preventDefault();
    const url = new URL(`#${id}`, window.location.href);
    window.history.replaceState(null, '', url);
    void copyPermalink(link, url);
  });
}

window.addEventListener('hashchange', () => revealTarget(window.location.hash));
if (window.location.hash) revealTarget(window.location.hash);

function reconcilePublishedState(macVersion: string | null, sideadVersion: string | null) {
  for (const entry of entries) {
    entry.classList.remove('is-latest');
    entry.querySelector('.cl-latest')?.remove();
    const channel = entry.dataset.channel;
    const version = entry.dataset.version;
    const publishedLatest = channel === 'mac' ? macVersion : channel === 'sidead' ? sideadVersion : null;
    if (version && publishedLatest) {
      const releaseLink = entry.querySelector<HTMLAnchorElement>('.cl-release-link');
      if (releaseLink) releaseLink.hidden = compareSemver(version, publishedLatest) > 0;
    }
  }
  for (const id of [macVersion && `v${macVersion}`, sideadVersion && `sidead-v${sideadVersion}`]) {
    const latestEntry = id ? document.getElementById(id) : null;
    const row = latestEntry?.querySelector('.cl-ver-row');
    if (!latestEntry || !row) continue;
    latestEntry.classList.add('is-latest');
    const pill = document.createElement('span');
    pill.className = 'cl-latest';
    pill.textContent = 'Latest';
    row.append(pill);
  }
}

async function syncPublicReleases() {
  try {
    const response = await fetch(releaseAPI, { headers: { Accept: 'application/vnd.github+json' } });
    if (!response.ok) return;
    const data: unknown = await response.json();
    const mac = latestDownloadableRelease(data);
    const sidead = latestSideadRelease(data);
    reconcilePublishedState(mac?.version ?? null, sidead?.version ?? null);
    const badge = document.querySelector<HTMLElement>('#cl-live-badge');
    const download = document.querySelector<HTMLAnchorElement>('#cl-download');
    if (badge && (mac || sidead)) {
      const parts: Array<string> = [];
      if (mac) parts.push(`Mac ${mac.version}`);
      if (sidead) parts.push(`Linux ${sidead.version}`);
      badge.textContent = `Latest: ${parts.join(' · ')}`;
      badge.classList.add('is-live');
    }
    if (download && mac) {
      download.href = mac.url;
      download.textContent = `Download ${mac.version}`;
    }
  } catch {
    // Keep pre-rendered release list cleanly offline or when rate-limited.
  }
}

void syncPublicReleases();
