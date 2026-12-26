// Looks up the newest Mac release while the site is built, so the page ships with its link. If that can't be read, the
// page links to the list of releases instead.
import { mkdir, writeFile } from 'node:fs/promises';
import { appcastRelease, feedURL } from '../src/release.mjs';

const output = new URL('../src/generated/download.json', import.meta.url);

async function newest() {
  const response = await fetch(feedURL, { signal: AbortSignal.timeout(10_000) });
  if (!response.ok) throw new Error(`the update feed answered ${response.status}`);
  const release = appcastRelease(await response.text());
  if (!release) throw new Error('the update feed names no Mac release');
  const file = await fetch(release.url, { method: 'HEAD', signal: AbortSignal.timeout(10_000) });
  if (!file.ok) throw new Error(`${release.url} answered ${file.status}`);
  return { ...release, size: Number(file.headers.get('content-length')) || 0 };
}

const release = await newest().catch(error => {
  console.warn(`No download link in this build: ${error.message}`);
  return null;
});
await mkdir(new URL('.', output), { recursive: true });
await writeFile(output, JSON.stringify(release, null, 2) + '\n');
console.log(release ? `Prepared download: ${release.version}` : 'Prepared download: the list of releases');
