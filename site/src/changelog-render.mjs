import { INITIAL_VISIBLE } from './changelog-core.mjs';
import { releaseVisualHTML } from './changelog-visuals.mjs';

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const SHORTCUT_RE = /^[⌘⌥⇧⌃↩⌫⇥⎋]+[\w0-9↩⌫⇥⎋]*$|^[⌘⌥⇧⌃].{1,12}$/;
const PLATFORM_LABELS = new Map([
  ['iphone', 'iPhone'],
  ['linux', 'Linux & WSL'],
  ['mac', 'Mac'],
]);

/** @param {string} value */
export function escapeHTML(value) {
  return value.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;').replaceAll("'", '&#39;');
}

/** @param {string} iso */
export function formatDate(iso) {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(iso);
  if (!match) return iso;
  const month = MONTHS[Number(match[2]) - 1];
  return month ? `${month} ${Number(match[3])}, ${match[1] ?? ''}` : iso;
}

/** @param {string} text */
export function formatInline(text) {
  return text.split(/(`[^`]+`)/g).map((segment) => {
    if (segment.startsWith('`') && segment.endsWith('`') && segment.length >= 2) {
      const inner = segment.slice(1, -1);
      const tag = SHORTCUT_RE.test(inner) ? 'kbd' : 'code';
      return `<${tag}>${escapeHTML(inner)}</${tag}>`;
    }
    return escapeHTML(segment).replaceAll(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');
  }).join('');
}

/** @param {{ kind?: string, lead: string, text: string }} item */
function renderBullet(item) {
  if (item.kind === 'group') {
    return `<li class="cl-group-label">${formatInline(item.text)}</li>`;
  }
  if (item.lead) {
    return `<li class="cl-has-lead"><strong class="cl-lead">${formatInline(item.lead)}</strong><span class="cl-text">${formatInline(item.text)}</span></li>`;
  }
  return `<li>${formatInline(item.text)}</li>`;
}

/**
 * Pre-renders parsed releases as static semantic HTML for instant paint and SEO.
 * Live release availability and the Latest marker are reconciled client-side from GitHub Releases.
 * @param {ReturnType<import('./changelog-core.mjs').parseChangelog>} releases
 */
export function renderChangelogHTML(releases) {
  return releases.map((release, index) => {
    const archived = index >= INITIAL_VISIBLE ? ' hidden data-archive="true"' : '';
    const visual = releaseVisualHTML(release.id);
    const badges = release.platforms
      .map((platform) => `<span class="cl-chip cl-chip-${platform}">${escapeHTML(PLATFORM_LABELS.get(platform) ?? platform)}</span>`)
      .join('');
    const dateHTML = release.date ? `<time datetime="${escapeHTML(release.date)}">${escapeHTML(formatDate(release.date))}</time>` : '';
    const highlightsHTML = release.highlights.map(renderBullet).join('');
    const noteCount = release.details.filter((item) => item.kind !== 'group').length;
    const detailsHTML = noteCount > 0
      ? `<details class="cl-more"><summary><span class="cl-more-chev" aria-hidden="true"></span>Full release notes<span class="cl-more-count">${noteCount} ${noteCount === 1 ? 'change' : 'changes'}</span></summary><ul class="cl-detail-list">${release.details.map(renderBullet).join('')}</ul></details>`
      : '';
    return `<article class="cl-entry" id="${escapeHTML(release.id)}" data-channel="${escapeHTML(release.channel)}" data-version="${escapeHTML(release.version)}" data-platforms="${escapeHTML(release.platforms.join(' '))}"${archived}>
  <aside class="cl-rail">
    <div class="cl-rail-inner">
      <div class="cl-ver-row">
        <a class="cl-ver" href="#${escapeHTML(release.id)}" data-permalink="${escapeHTML(release.id)}">${escapeHTML(release.title)}</a>
      </div>
      ${dateHTML}
      <div class="cl-chips">${badges}</div>
      <div class="cl-links">
        <a class="cl-release-link" href="${escapeHTML(release.releaseURL)}" target="_blank" rel="noopener">Release ↗</a>
        <a href="${escapeHTML(release.sourceURL)}" target="_blank" rel="noopener">Markdown</a>
      </div>
    </div>
  </aside>
  <div class="cl-body">
    ${visual}
    <ul class="cl-highlights">${highlightsHTML}</ul>
    ${detailsHTML}
  </div>
</article>`;
  }).join('\n');
}
