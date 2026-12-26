import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import { githubSlug, INITIAL_VISIBLE, parseChangelog } from '../src/changelog-core.mjs';
import { formatDate, formatInline, renderChangelogHTML } from '../src/changelog-render.mjs';

test('parseChangelog skips Unreleased and merges curated and standalone release notes', () => {
  const md = [
    '# Changelog',
    '',
    '## Unreleased',
    '',
    'Should never appear publicly.',
    '',
    '## 0.5.75 — 2026-12-19',
    '',
    'Detailed Mac change one.',
    'Side A Remote change two.',
    '',
    '## 0.2.1 (sidead) — 2026-12-19',
    '',
    '`sidead` on Linux and Windows (WSL 2) shares move validation.',
    '',
    '## 0.3.0 — 2026-09-06',
    '',
    'Initial Mac note.',
  ].join('\n');

  const releaseNotes = {
    'sidead-v0.2.0': '# sidead 0.2.0\n\n- **Hooks:** Allow and Deny from iPhone.\n',
    'v0.3.1': '<!-- date: 2026-09-07 -->\n# Side A 0.3.1\n\n- **Preview:** Initial signed build.\n',
    'v0.5.75': '- **Binary-delta updater:** Downloads `.delta` patches with `⌘B` support.\n- **Queue default:** Choose Queue while working.\n',
  };

  const releases = parseChangelog(md, releaseNotes);
  assert.deepEqual(releases.map((item) => item.id), ['v0.5.75', 'sidead-v0.2.1', 'sidead-v0.2.0', 'v0.3.1', 'v0.3.0']);
  assert.equal(releases[0]?.highlights[0]?.lead, 'Binary-delta updater');
  assert.equal(releases[0]?.details.length, 2);
  assert.deepEqual(releases[0]?.platforms, ['mac', 'iphone']);
  assert.deepEqual(releases.slice(1, 3).map((item) => item.title), ['Linux 0.2.1', 'Linux 0.2.0']);
  assert.deepEqual(releases.slice(1, 3).map((item) => item.tag), ['sidead-v0.2.1', 'sidead-v0.2.0']);
  assert.match(releases[1]?.releaseURL ?? '', /\/releases\/tag\/sidead-v0\.2\.1$/);
  assert.match(releases[0]?.sourceURL ?? '', /#0575--2026-12-19$/);
  assert.match(releases[1]?.sourceURL ?? '', /#021-sidead--2026-12-19$/);
  assert.match(releases[2]?.sourceURL ?? '', /\/releases\/sidead-v0\.2\.0\.md$/);
  assert.match(releases[3]?.sourceURL ?? '', /\/releases\/v0\.3\.1\.md$/);
  assert.deepEqual(releases.slice(2, 4).map((item) => item.date), ['', '2026-09-07'], 'the notes can carry their own date');
});

test('parseChangelog preserves wrapped Markdown paragraphs and group headings', () => {
  const md = [
    '## 0.3.0 — 2026-09-06',
    '',
    'Fixes:',
    '- Wrapped fix line one and',
    'continuation line two.',
    '',
    'Standalone wrapped paragraph line one and',
    'line two ending cleanly.',
  ].join('\n');

  const [entry] = parseChangelog(md);
  assert.equal(entry?.highlights.length, 3);
  assert.equal(entry?.highlights[0]?.kind, 'group');
  assert.equal(entry?.highlights[0]?.text, 'Fixes');
  assert.equal(entry?.highlights[1]?.text, 'Wrapped fix line one and continuation line two.');
  assert.equal(entry?.highlights[2]?.text, 'Standalone wrapped paragraph line one and line two ending cleanly.');
});

test('formatInline escapes HTML, distinguishes shortcuts, and matches GitHub heading slugs', () => {
  assert.equal(
    formatInline('Press `⌘B` to open `sidead` & **bold** <script>alert(1)</script>'),
    'Press <kbd>⌘B</kbd> to open <code>sidead</code> &amp; <strong>bold</strong> &lt;script&gt;alert(1)&lt;/script&gt;',
  );
  assert.equal(formatDate('2026-12-19'), 'Dec 19, 2026');
  assert.equal(githubSlug('0.5.75 — 2026-12-19'), '0575--2026-12-19');
  assert.equal(githubSlug('0.2.1 (sidead) — 2026-12-19'), '021-sidead--2026-12-19');
});

test('prepare-changelog keeps curated highlights, standalone releases, and single changelog details', async () => {
  execFileSync(process.execPath, [new URL('../scripts/prepare-changelog.mjs', import.meta.url).pathname]);
  const generated = JSON.parse(await readFile(new URL('../src/generated/changelog.json', import.meta.url), 'utf8'));
  assert.ok(Array.isArray(generated.releases) && generated.releases.length > INITIAL_VISIBLE);
  assert.equal(generated.releases.some((item) => /unreleased/i.test(item.title)), false);

  const ids = new Set(generated.releases.map((item) => item.id));
  assert.ok(ids.has('sidead-v0.1.0') && ids.has('sidead-v0.2.0') && ids.has('v0.3.1'));

  const r0575 = generated.releases.find((item) => item.id === 'v0.5.75');
  assert.ok(r0575?.highlights.some((item) => item.lead === 'Binary-delta updater with automatic rollback'));

  const r0574 = generated.releases.find((item) => item.id === 'v0.5.74');
  assert.equal(r0574?.details.length, 1);

  const linux = generated.releases.filter((item) => item.channel === 'sidead');
  assert.deepEqual(linux.map((item) => item.title), ['Linux 0.2.1', 'Linux 0.2.0', 'Linux 0.1.0']);

  const days = generated.releases.map((item) => item.date);
  assert.deepEqual(days, days.toSorted().toReversed(), 'the page reads newest to oldest');

  const html = renderChangelogHTML(generated.releases);
  assert.match(html, /<a class="cl-ver" href="#sidead-v0\.2\.1" data-permalink="sidead-v0\.2\.1">Linux 0\.2\.1<\/a>/);
  assert.match(html, /<span class="cl-chip cl-chip-linux">Linux &amp; WSL<\/span>/);
  assert.match(html, /href="https:\/\/github\.com\/arnenoori\/side-a-releases\/releases\/tag\/sidead-v0\.2\.1"/);
  assert.doesNotMatch(html, /class="cl-ver"[^>]*>[^<]*sidead/i, 'release titles never show the daemon name');
  const visuals = [...html.matchAll(/<div class="cl-visual[\s\S]*?\n<\/div>/g)].map((match) => match[0]);
  assert.ok(visuals.length >= 6);
  for (const visual of visuals) {
    assert.match(visual, /^<div class="cl-visual[^"]*" aria-hidden="true">/);
    assert.doesNotMatch(visual, /sidead|MoveTransfer|EventSubscriptions|LKG|\sstyle=|<img|<script/i);
  }
  assert.match(html, /Session handoffs &amp; live sync/);
  assert.match(html, /Automatic rollback ready/);
  assert.match(html, /Linux &amp; WSL · 0\.2\.1/);
  assert.match(html, /data-archive="true"/);
  assert.match(html, /sync to your iPhone/);
  assert.doesNotMatch(html, /class="cl-latest"/, 'Latest badge is derived from live published releases, not static markdown');
  assert.doesNotMatch(html, /Unreleased/);
});
