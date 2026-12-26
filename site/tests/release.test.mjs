import { test } from 'node:test';
import assert from 'node:assert/strict';
import { appcastRelease, downloadableRelease, fetchReleases, fillDownload, latestDownloadableRelease, latestSideadRelease, newer, releasesURL, sideadRelease } from '../src/release.mjs';
function fixture() {
  return { tag_name: 'v0.3.1', published_at: '2026-09-06', assets: ['SideA-0.3.1-macOS-universal.dmg', 'SHA256SUMS.txt'].map(name => ({ name, state: 'uploaded', size: 12_345, browser_download_url: `${releasesURL}/download/v0.3.1/${name}` })) };
}
test('only a published release with DMG and checksum enables the download', () => { assert.equal(downloadableRelease(fixture()).version, '0.3.1'); });
test('drafts, previews, and incomplete uploads stay unavailable', () => {
  for (const patch of [{ draft: true }, { prerelease: true }, { published_at: null }, { assets: [] }]) assert.equal(downloadableRelease({ ...fixture(), ...patch }), null);
  const partial = fixture(); partial.assets[0].state = 'new'; assert.equal(downloadableRelease(partial), null);
});
test('another host or repository cannot become the download URL', () => {
  const release = fixture(); release.assets[0].browser_download_url = 'https://example.com/SideA.dmg'; assert.equal(downloadableRelease(release), null);
});
test('a missing checksum or mismatched version fails closed', () => {
  const release = fixture(); release.assets.pop(); assert.equal(downloadableRelease(release), null);
  assert.equal(downloadableRelease({ ...fixture(), tag_name: 'v1.0.0' }), null);
});
test('the release request sends no cookies, reads a 404 as nothing published, and throws on any other failure', async t => {
  let asked;
  const answer = response => t.mock.method(globalThis, 'fetch', async (url, options) => { asked = { url, ...options }; return response; });
  answer({ ok: true, status: 200, json: async () => [fixture()] });
  assert.equal(latestDownloadableRelease(await fetchReleases()).version, '0.3.1');
  assert.match(asked.url, /^https:\/\/api\.github\.com\/repos\/arnenoori\/side-a-releases\/releases\?/);
  assert.equal(asked.credentials, 'omit');
  assert.equal(asked.signal.aborted, false);
  answer({ ok: false, status: 404 });
  assert.equal(latestDownloadableRelease(await fetchReleases()), null);
  answer({ ok: false, status: 403 });
  await assert.rejects(fetchReleases(), /unavailable/);
});
test('the release list cannot turn drafts, incomplete data, or malformed responses into downloads', () => {
  assert.equal(latestDownloadableRelease(null), null);
  assert.equal(latestDownloadableRelease({ assets: [] }), null);
  assert.equal(latestDownloadableRelease([{ draft: true }, { tag_name: 'v1.0.0' }]), null);
});

function sideadFixture(version = '0.1.0') {
  const names = ['SHA256SUMS.txt', ...['amd64', 'arm64'].flatMap(arch => [`side-a-daemon-${version}-linux-${arch}.tar.gz`, `side-a-daemon_${version}_${arch}.deb`])];
  return { tag_name: `sidead-v${version}`, published_at: '2026-11-25', assets: names.map(name => ({ name, state: 'uploaded', size: 29_380_445, browser_download_url: `${releasesURL}/download/sidead-v${version}/${name}` })) };
}
test('a published sidead release with both architectures and sums enables the Linux download', () => {
  const release = sideadRelease(sideadFixture());
  assert.equal(release.version, '0.1.0');
  assert.equal(release.packages.arm64.deb, `${releasesURL}/download/sidead-v0.1.0/side-a-daemon_0.1.0_arm64.deb`);
  assert.equal(release.checksums, `${releasesURL}/download/sidead-v0.1.0/SHA256SUMS.txt`);
});
test('sidead drafts, missing packages, missing sums and look-alike hosts stay unavailable', () => {
  for (const patch of [{ draft: true }, { prerelease: true }, { published_at: null }, { assets: [] }, { tag_name: 'sidead-v0.1.0-rc1' }, { tag_name: 'v0.1.0' }]) assert.equal(sideadRelease({ ...sideadFixture(), ...patch }), null);
  const noSums = sideadFixture(); noSums.assets.shift(); assert.equal(sideadRelease(noSums), null);
  const noArm = sideadFixture(); noArm.assets = noArm.assets.filter(item => !item.name.includes('arm64')); assert.equal(sideadRelease(noArm), null);
  const elsewhere = sideadFixture(); elsewhere.assets[1].browser_download_url = 'https://example.com/x.tar.gz'; assert.equal(sideadRelease(elsewhere), null);
});
test('a Mac release and a sidead release do not stand in for each other', () => {
  assert.equal(downloadableRelease(sideadFixture()), null);
  assert.equal(sideadRelease(fixture()), null);
  const list = [fixture(), sideadFixture('0.2.0'), sideadFixture('0.1.0')];
  assert.equal(latestSideadRelease(list).version, '0.2.0');
  assert.equal(latestDownloadableRelease(list).version, '0.3.1');
  assert.equal(latestSideadRelease([fixture()]), null);
  assert.equal(latestSideadRelease(null), null);
});

import { readFileSync } from 'node:fs';
const read = path => readFileSync(new URL(path, import.meta.url), 'utf8');
test('the Linux and Windows pages offer the one-liner the site really serves, and Windows says it is a preview', () => {
  for (const name of ['linux', 'windows']) {
    const page = read(`../${name}/index.html`);
    assert.match(page, /<code id="install-command">curl -fsSL https:\/\/getsidea\.com\/install\.sh \| sh<\/code>/);
    assert.match(page, /id="packages" hidden/, 'the package links wait for a release');
    // Until GitHub answers, or without JavaScript, the page links to the downloads; it never says they aren't out.
    assert.match(page, /id="release-status" role="status"><a href="https:\/\/github\.com\/arnenoori\/side-a-releases\/releases">View downloads<\/a>/);
    assert.doesNotMatch(page, /Coming soon/);
    assert.match(page, /connect-src 'self' https:\/\/api\.github\.com;/);
    assert.match(page, new RegExp(`og:image" content="https://getsidea\\.com/social-${name}\\.jpg"`));
    assert.ok(readFileSync(new URL(`../public/social-${name}.jpg`, import.meta.url)).length > 20_000, 'the share image exists');
  }
  const windows = read('../windows/index.html');
  assert.match(windows, /Not yet tried on a Windows PC/);
  assert.match(read('../public/install.sh'), /^#!\/bin\/sh\n/);
  assert.doesNotMatch(read('../src/landing.ts'), /analytics|cookie|localStorage/);
  const vercel = JSON.parse(read('../../vercel.json'));
  assert.equal(vercel.headers.find(rule => rule.source === '/install.sh').headers.find(h => h.key === 'Content-Type').value, 'text/plain; charset=utf-8');
});

import { isHandheld, platformDownloads, visitorPlatform } from '../src/platform.mjs';
test('the home page offers a visitor the Side A their computer runs, and never a Mac disk image to a phone or tablet', () => {
  const visitors = {
    mac: [{ userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Version/26.0 Safari/605.1.15', maxTouchPoints: 0 }, {}],
    windows: [
      { userAgent: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:140.0) Gecko/20100101 Firefox/140.0', maxTouchPoints: 10 },
      { userAgent: '', userAgentData: { platform: 'Windows', mobile: false } },
    ],
    linux: [
      { userAgent: 'Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0' },
      { userAgent: 'Mozilla/5.0 (X11; CrOS x86_64 14541.0.0) Chrome/140', maxTouchPoints: 10 },
    ],
    ios: [
      { userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) Mobile/15E148', maxTouchPoints: 5 },
      { userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Version/26.0 Safari/605.1.15', maxTouchPoints: 5 },
    ],
    android: [
      { userAgent: 'Mozilla/5.0 (Linux; Android 16; Pixel 10) Chrome/140 Mobile Safari/537.36' },
      { userAgent: 'Mozilla/5.0 (X11; Linux x86_64) Chrome/140', userAgentData: { platform: 'Android', mobile: false } },
    ],
  };
  for (const [platform, navigators] of Object.entries(visitors)) {
    for (const navigator of navigators) assert.equal(visitorPlatform(navigator), platform, navigator.userAgent);
  }
  assert.deepEqual(Object.keys(visitors).filter(isHandheld), ['ios', 'android']);
  assert.equal(platformDownloads.windows.href, './windows/');
  // Every line for one kind of visitor waits for the script, and the ones a phone gets hold no disk image.
  const home = read('../index.html');
  const lines = [...home.matchAll(/<p class="also" data-for="([\w ]+)" hidden>(.*)<\/p>/g)];
  assert.deepEqual([...new Set(lines.flatMap(line => line[1].split(' ')))].toSorted(), ['android', 'ios', 'linux', 'windows']);
  for (const [, platform, line] of lines) if (isHandheld(platform)) assert.doesNotMatch(line, /download-url/);
  // The daemon doesn't move sessions between accounts, so its visitors read another headline and are told so.
  assert.match(home, /<span data-for="mac ios android">When one Claude account runs low/);
  assert.match(home, /<p class="also" data-for="windows linux" hidden>Moving sessions between accounts needs a Mac\.</);
});

const feed = (...versions) => versions.map(v => `<enclosure url="${releasesURL}/download/v${v}/SideA-${v}-macOS-universal.tar.xz" length="1"/><enclosure url="${releasesURL}/download/v${v}/SideA84-83.delta"/>`).join('\n');
test('the update feed gives the disk image of its newest release, and nothing from another address', () => {
  assert.deepEqual(appcastRelease(feed('0.5.9', '0.5.76', '0.5.8')), { version: '0.5.76', url: `${releasesURL}/download/v0.5.76/SideA-0.5.76-macOS-universal.dmg` });
  assert.equal(appcastRelease(feed('0.5.76').replaceAll('github.com', 'example.com')), null);
  assert.equal(appcastRelease('<html>Sign in to the Wi-Fi</html>'), null);
  assert.equal(newer('0.5.10', '0.5.9'), true);
  assert.equal(newer('0.5.76', '0.5.76'), false);
});
test('the page is served with a working download, or with the list of releases when the build found none', () => {
  const release = { ...appcastRelease(feed('0.5.76')), size: 50_051_579 };
  const buttons = page => [...page.matchAll(/data-download(?:="\w+")? href="([^"]*)"/g)].map(match => match[1]);
  const page = fillDownload(read('../index.html'), release);
  assert.deepEqual([...new Set(buttons(page))], [release.url]);
  assert.match(page, /v0\.5\.76 · 47\.7 MB · Free public preview/);
  const without = fillDownload(read('../index.html'), null);
  assert.deepEqual([...new Set(buttons(without))], [releasesURL]);
  assert.match(without, /View downloads/);
  for (const filled of [page, without]) assert.doesNotMatch(filled, /<!-- download/);
});
