import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';

const read = path => readFileSync(new URL(path, import.meta.url), 'utf8');
const page = read('../index.html');
const steer = '../../Sources/SideA/AccountStore+Steer.swift';

test('without scripts or with Reduce Motion, the account move shows finished', () => {
  assert.match(page, /class="mm-row active" data-account="studio"/);
  assert.match(page, /data-pct="97" data-climb/);
  assert.match(page, /class="island move-notch large"/);
});

// Vercel builds without the Swift files (.vercelignore).
test('the notice says what the app says', { skip: !existsSync(new URL(steer, import.meta.url)) }, () => {
  const app = read(steer).replaceAll(String.raw`\(accountName(best))`, 'Studio').replaceAll(String.raw`\(accountName(id))`, 'Personal');
  const notice = page.match(/<b>(Now playing: [^<]+)<\/b><span>([^<]+)<\/span>/);
  assert.ok(app.includes(`island.show(.track, "${notice[1]}", "${notice[2]}")`));
  assert.match(read('../../Sources/SideA/IslandView.swift'), /case \.track: "Track change"/);
  assert.match(page, /<\/span>Track change<\/span>/);
});
