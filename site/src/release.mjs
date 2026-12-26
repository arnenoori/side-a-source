export const releasesURL = 'https://github.com/arnenoori/side-a-releases/releases';
export const releaseAPI = 'https://api.github.com/repos/arnenoori/side-a-releases/releases?per_page=30';

/** The Mac app's update feed. A release enters it only once its files are published. */
export const feedURL = 'https://raw.githubusercontent.com/arnenoori/side-a-releases/main/appcast.xml';

/** The newest Mac release an update feed names. The disk image sits beside the update archive the feed links to.
 * @param {string} feed
 * @returns {{ version: string, url: string } | null} */
export function appcastRelease(feed) {
  const versions = [...feed.matchAll(/<enclosure url="([^"]+)"/g)].flatMap(([, url]) => {
    const version = url.match(/\/v(\d+\.\d+\.\d+)\/SideA-\1-macOS-universal\.tar\.xz$/)?.[1];
    return version && url.startsWith(`${releasesURL}/download/`) ? [version] : [];
  }).toSorted((a, b) => (newer(a, b) ? -1 : 1));
  return versions[0] ? { version: versions[0], url: `${releasesURL}/download/v${versions[0]}/SideA-${versions[0]}-macOS-universal.dmg` } : null;
}

/** Whether version a is newer than version b.
 * @param {string} a
 * @param {string} b */
export const newer = (a, b) => a.localeCompare(b, 'en', { numeric: true }) > 0;

/** @param {{ version: string, size?: number }} release */
export const releaseStatus = ({ version, size }) => `v${version}${size ? ` · ${(size / 1_048_576).toFixed(1)} MB` : ''} · Free public preview`;

/** The page with its download buttons filled in: a disk image, or the list of releases when none is known.
 * @param {string} page
 * @param {{ version: string, url: string, size?: number } | null} release */
export const fillDownload = (page, release) => page
  .replaceAll('<!-- download-url -->', release?.url ?? releasesURL)
  .replaceAll('<!-- download-label -->', release ? 'Download for Mac' : 'View downloads')
  .replaceAll('<!-- download-status -->', release ? releaseStatus(release) : '');

/** GitHub's release list, or null for its 404. Throws when the list can't be read, so each caller says so its own way. */
export async function fetchReleases() {
  const response = await fetch(releaseAPI, { signal: AbortSignal.timeout(7000), credentials: 'omit', headers: { Accept: 'application/vnd.github+json' } });
  if (response.status === 404) return null;
  if (!response.ok) throw new Error('Release lookup unavailable');
  return response.json();
}

export function downloadableRelease(value) {
  if (!value || value.draft || value.prerelease || !value.published_at || !/^v\d+\.\d+\.\d+$/.test(value.tag_name)) return null;
  const version = value.tag_name.slice(1);
  const name = `SideA-${version}-macOS-universal.dmg`;
  const prefix = `${releasesURL}/download/${value.tag_name}/`;
  const asset = value.assets?.find(item => item.name === name && item.state === 'uploaded' && item.browser_download_url === prefix + name && item.size > 0);
  const checksum = value.assets?.find(item => item.name === 'SHA256SUMS.txt' && item.state === 'uploaded' && item.browser_download_url === prefix + 'SHA256SUMS.txt');
  return asset && checksum ? { version, url: asset.browser_download_url, size: asset.size } : null;
}

export function latestDownloadableRelease(releases) {
  return Array.isArray(releases) ? releases.map(downloadableRelease).find(Boolean) ?? null : null;
}

// sidead, the Linux daemon, is its own release (sidead-vX.Y.Z) in the same repository as the Mac app, so a Mac release
// stays the repository's latest. Each package names its architecture; the page links the ones the release really has.
const sideadArchitectures = ['amd64', 'arm64'];

export function sideadRelease(value) {
  if (!value || value.draft || value.prerelease || !value.published_at || !/^sidead-v\d+\.\d+\.\d+$/.test(value.tag_name)) return null;
  const version = value.tag_name.slice('sidead-v'.length);
  const prefix = `${releasesURL}/download/${value.tag_name}/`;
  const find = name => value.assets?.find(item => item.name === name && item.state === 'uploaded' && item.browser_download_url === prefix + name && item.size > 0);
  if (!find('SHA256SUMS.txt')) return null;
  /** @type {Record<string, { tarball: string, deb: string, size: number }>} */
  const packages = {};
  for (const arch of sideadArchitectures) {
    const tarball = find(`side-a-daemon-${version}-linux-${arch}.tar.gz`);
    const deb = find(`side-a-daemon_${version}_${arch}.deb`);
    if (tarball && deb) packages[arch] = { tarball: tarball.browser_download_url, deb: deb.browser_download_url, size: tarball.size };
  }
  return Object.keys(packages).length === sideadArchitectures.length ? { version, packages, checksums: prefix + 'SHA256SUMS.txt' } : null;
}

export function latestSideadRelease(releases) {
  return Array.isArray(releases) ? releases.map(sideadRelease).find(Boolean) ?? null : null;
}
