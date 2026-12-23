import { mkdir, readdir, readFile, writeFile } from 'node:fs/promises';
import { parseChangelog } from '../src/changelog-core.mjs';

const repoRoot = new URL('../../', import.meta.url);
const outputFile = new URL('../src/generated/changelog.json', import.meta.url);

const changelogMarkdown = await readFile(new URL('CHANGELOG.md', repoRoot), 'utf8');

/** @type {Record<string, string>} */
const releaseNotesByTag = {};
const releaseFiles = (await readdir(new URL('releases/', repoRoot))).filter((name) => name.endsWith('.md')).toSorted();
if (releaseFiles.length === 0) {
  throw new Error('Expected curated release Markdown files in releases/');
}
for (const name of releaseFiles) {
  const tag = name.slice(0, -'.md'.length);
  releaseNotesByTag[tag] = await readFile(new URL(`releases/${name}`, repoRoot), 'utf8');
}

const releases = parseChangelog(changelogMarkdown, releaseNotesByTag);
await mkdir(new URL('.', outputFile), { recursive: true });
await writeFile(outputFile, JSON.stringify({ releases }, null, 2) + '\n');
console.log(`Prepared changelog: ${releases.length} releases (${releaseFiles.length} curated notes)`);
