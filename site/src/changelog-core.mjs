export const INITIAL_VISIBLE = 8;
export const RELEASES_TAG_BASE = 'https://github.com/arnenoori/side-a-releases/releases/tag/';
export const SOURCE_CHANGELOG_URL = 'https://github.com/arnenoori/side-a-source/blob/main/CHANGELOG.md';
export const SOURCE_RELEASES_BASE = 'https://github.com/arnenoori/side-a-source/blob/main/releases/';

/** @param {string} a @param {string} b */
export function compareSemver(a, b) {
  const pa = a.split('.').map(Number);
  const pb = b.split('.').map(Number);
  for (let i = 0; i < 3; i += 1) {
    const diff = (pa[i] ?? 0) - (pb[i] ?? 0);
    if (diff !== 0) return diff;
  }
  return 0;
}

/** @param {string} raw */
export function splitLead(raw) {
  const trimmed = raw.trim().replace(/^[-*]\s+/, '');
  const innerColon = /^\*\*([^*]+?):\*\*\s+(.+)$/.exec(trimmed);
  if (innerColon?.[1] && innerColon[2]) return { kind: 'item', lead: innerColon[1].trim(), text: innerColon[2].trim() };
  const outerSep = /^\*\*([^*]+?)\*\*(?::|\s+[—–-])\s*(.+)$/.exec(trimmed);
  if (outerSep?.[1] && outerSep[2]) return { kind: 'item', lead: outerSep[1].trim(), text: outerSep[2].trim() };
  return { kind: 'item', lead: '', text: trimmed };
}

/** @param {string} markdown */
export function parseReleaseNotes(markdown) {
  const items = [];
  for (const rawLine of markdown.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith('#') || /^macOS \d+/i.test(line)) continue;
    if (line.startsWith('- ') || line.startsWith('* ')) items.push(splitLead(line));
  }
  return items;
}

/** @param {string} heading */
export function parseHeading(heading) {
  const trimmed = heading.trim();
  if (/^unreleased\b/i.test(trimmed)) return null;
  const sidead = /^(\d+\.\d+\.\d+)\s*\(sidead\)(?:\s*[—–-]+\s*(\d{4}-\d{2}-\d{2}))?$/i.exec(trimmed);
  if (sidead?.[1]) {
    const version = sidead[1];
    return { channel: 'sidead', date: sidead[2] ?? '', heading: trimmed, id: `sidead-v${version}`, tag: `sidead-v${version}`, title: `Linux ${version}`, version };
  }
  const mac = /^(\d+\.\d+\.\d+)(?:\s*[—–-]+\s*(\d{4}-\d{2}-\d{2}))?$/.exec(trimmed);
  if (mac?.[1]) {
    const version = mac[1];
    return { channel: 'mac', date: mac[2] ?? '', heading: trimmed, id: `v${version}`, tag: `v${version}`, title: version, version };
  }
  return null;
}

/** @param {string} tag */
function parseReleaseTag(tag) {
  const sidead = /^sidead-v(\d+\.\d+\.\d+)$/.exec(tag);
  if (sidead?.[1]) {
    const version = sidead[1];
    return { channel: 'sidead', date: '', heading: '', id: tag, tag, title: `Linux ${version}`, version };
  }
  const mac = /^v(\d+\.\d+\.\d+)$/.exec(tag);
  if (mac?.[1]) {
    const version = mac[1];
    return { channel: 'mac', date: '', heading: '', id: tag, tag, title: version, version };
  }
  return null;
}

/** Matches GitHub's heading anchor slug rules (strips punctuation, preserves double hyphens from removed em dashes). @param {string} heading */
export function githubSlug(heading) {
  return heading.toLowerCase().trim().replaceAll(/[^\w\s-]/g, '').replaceAll(' ', '-');
}

/** @param {Array<string>} rawLines */
function parseChangelogBody(rawLines) {
  /** @type {Array<{ kind: 'item' | 'group', lead: string, text: string }>} */
  const items = [];
  let buffer = '';
  const flush = () => {
    const text = buffer.trim();
    buffer = '';
    if (!text) return;
    if (text.endsWith(':') && text.length <= 72 && !text.includes('. ')) {
      items.push({ kind: 'group', lead: '', text: text.slice(0, -1).trim() });
      return;
    }
    items.push(splitLead(text));
  };
  for (const rawLine of rawLines) {
    const trimmed = rawLine.trim();
    if (!trimmed) {
      flush();
    } else if (trimmed.startsWith('- ') || trimmed.startsWith('* ')) {
      flush();
      buffer = trimmed;
    } else if (buffer && (/[.!?)]$/.test(buffer) || buffer.endsWith(':'))) {
      flush();
      buffer = trimmed;
    } else {
      buffer = buffer ? `${buffer} ${trimmed}` : trimmed;
    }
  }
  flush();
  return items;
}

/** @param {'mac' | 'sidead'} channel @param {string} corpus */
function detectPlatforms(channel, corpus) {
  if (channel === 'sidead') return ['linux'];
  const tags = ['mac'];
  if (/\b(?:Side A Remote|iPhone|iOS|Live Activity|Lock Screen)\b/i.test(corpus)) tags.push('iphone');
  if (/\b(?:sidead|Linux|WSL)\b/i.test(corpus)) tags.push('linux');
  return tags;
}

/** @param {string} value */
function normalizeText(value) {
  return value.toLowerCase().replaceAll(/\s+/g, ' ').trim();
}

/** @param {string} changelogMarkdown @param {Record<string, string>} releaseNotesByTag */
export function parseChangelog(changelogMarkdown, releaseNotesByTag = {}) {
  /** @type {Array<{ meta: NonNullable<ReturnType<typeof parseHeading>>, rawLines: Array<string> }>} */
  const sections = [];
  /** @type {{ meta: NonNullable<ReturnType<typeof parseHeading>>, rawLines: Array<string> } | null} */
  let current = null;
  for (const rawLine of changelogMarkdown.split(/\r?\n/)) {
    const headingMatch = /^##\s+(.+)$/.exec(rawLine);
    if (headingMatch?.[1]) {
      const meta = parseHeading(headingMatch[1]);
      current = meta ? { meta, rawLines: [] } : null;
      if (current) sections.push(current);
      continue;
    }
    if (current) current.rawLines.push(rawLine);
  }
  const seenTags = new Set(sections.map((section) => section.meta.tag));
  const entries = sections.map(({ meta, rawLines }) => {
    const rawNotes = releaseNotesByTag[meta.tag];
    const curated = rawNotes ? parseReleaseNotes(rawNotes) : [];
    const changelogItems = parseChangelogBody(rawLines);
    const hasCurated = curated.length > 0;
    const highlights = hasCurated ? curated : changelogItems;
    const highlightSet = new Set(highlights.map((item) => normalizeText(`${item.lead} ${item.text}`)));
    const details = hasCurated ? changelogItems.filter((item) => item.kind === 'group' || !highlightSet.has(normalizeText(`${item.lead} ${item.text}`))) : [];
    const corpus = [...highlights, ...details].map((item) => `${item.lead} ${item.text}`).join(' ');
    return { ...meta, details, highlights, platforms: detectPlatforms(meta.channel, corpus), releaseURL: `${RELEASES_TAG_BASE}${meta.tag}`, sourceURL: `${SOURCE_CHANGELOG_URL}#${githubSlug(meta.heading)}` };
  });
  const standalone = Object.entries(releaseNotesByTag)
    .filter(([tag]) => !seenTags.has(tag))
    .map(([tag, markdown]) => ({ markdown, meta: parseReleaseTag(tag) }))
    .filter((item) => item.meta !== null)
    .toSorted((a, b) => compareSemver(b.meta.version, a.meta.version));
  for (const { markdown, meta } of standalone) {
    const highlights = parseReleaseNotes(markdown);
    if (highlights.length === 0) continue;
    const corpus = highlights.map((item) => `${item.lead} ${item.text}`).join(' ');
    // A release with no CHANGELOG.md heading can say its day in its own notes: `<!-- date: YYYY-MM-DD -->`.
    const date = /^<!-- date: (\d{4}-\d{2}-\d{2}) -->$/m.exec(markdown)?.[1] ?? '';
    const entry = { ...meta, date, details: [], highlights, platforms: detectPlatforms(meta.channel, corpus), releaseURL: `${RELEASES_TAG_BASE}${meta.tag}`, sourceURL: `${SOURCE_RELEASES_BASE}${meta.tag}.md` };
    const beforeIndex = entries.findIndex((existing) => (existing.channel === meta.channel && compareSemver(existing.version, meta.version) < 0) || (date && existing.date && existing.date < date));
    if (beforeIndex >= 0) {
      entries.splice(beforeIndex, 0, entry);
    } else {
      const lastSameChannel = entries.findLastIndex((existing) => existing.channel === meta.channel);
      entries.splice(lastSameChannel >= 0 ? lastSameChannel + 1 : entries.length, 0, entry);
    }
  }
  return entries;
}
