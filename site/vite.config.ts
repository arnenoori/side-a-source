import { defineConfig } from 'vite';
import { existsSync, readFileSync } from 'node:fs';
import { INITIAL_VISIBLE } from './src/changelog-core.mjs';
import { renderChangelogHTML } from './src/changelog-render.mjs';
import { fillDownload } from './src/release.mjs';
import { BADGE, appStoreURL, availabilityHTML, remoteLine } from './src/remote-availability.mjs';
const remoteAvailability = {
  name: 'remote-availability',
  transformIndexHtml(html: string, ctx: { path: string }) {
    if (!html.includes('<!-- remote-availability -->')) return html;
    const config = JSON.parse(readFileSync(new URL('./src/remote.json', import.meta.url), 'utf8'));
    if (appStoreURL(config) && !existsSync(new URL(`./public/${BADGE}`, import.meta.url))) {
      throw new Error(`Add Apple's official badge at public/${BADGE} before setting appStoreURL`);
    }
    const root = '../'.repeat(ctx.path.split('/').length - 2) || './';
    return html.replaceAll('<!-- remote-availability -->', availabilityHTML(config, root)).replaceAll('<!-- remote-line -->', remoteLine(config));
  },
};
const changelogPreRender = {
  name: 'changelog-prerender',
  transformIndexHtml(html: string) {
    if (!html.includes('<!-- changelog-entries -->')) return html;
    const data = JSON.parse(readFileSync(new URL('./src/generated/changelog.json', import.meta.url), 'utf8'));
    const releases = Array.isArray(data.releases) ? data.releases : [];
    const latestText = `${releases.length} releases`;
    const archivedCount = Math.max(0, releases.length - INITIAL_VISIBLE);
    const archiveButton = archivedCount > 0
      ? `<button type="button" class="cl-show-all" id="cl-show-all">Show all ${archivedCount} earlier releases</button>`
      : '';
    return html
      .replaceAll('<!-- changelog-latest -->', latestText)
      .replaceAll('<!-- changelog-entries -->', renderChangelogHTML(releases))
      .replaceAll('<!-- changelog-archive-button -->', archiveButton);
  },
};
// The newest Mac release goes into the page when it is built, so the button works before any script or request does.
const downloadLink = {
  name: 'download-link',
  transformIndexHtml(html: string) {
    if (!html.includes('<!-- download-url -->')) return html;
    return fillDownload(html, JSON.parse(readFileSync(new URL('./src/generated/download.json', import.meta.url), 'utf8')));
  },
};
export default defineConfig({
  base: './',
  // Several pages, so an unknown path is a 404 rather than the home page (/pair must never load the home page's scripts).
  appType: 'mpa',
  plugins: [remoteAvailability, changelogPreRender, downloadLink],
  build: {
    modulePreload: { polyfill: false },
    rollupOptions: {
      input: {
        main: 'index.html',
        'how-redirect': 'how/index.html',
        privacy: 'privacy/index.html',
        remote: 'remote/index.html',
        pair: 'pair/index.html',
        linux: 'linux/index.html',
        windows: 'windows/index.html',
        changelog: 'changelog/index.html',
        'not-found': '404.html',
      },
    },
  },
});
