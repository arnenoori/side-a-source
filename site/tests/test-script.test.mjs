import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { test } from 'node:test';

const here = new URL('.', import.meta.url);
const script = JSON.parse(readFileSync(new URL('../package.json', here), 'utf8')).scripts.test;

test('every test file is named in the test script, or npm test never runs it', () => {
  const listed = new Set(script.split(/\s+/).filter((word) => word.startsWith('tests/')).map((word) => word.slice('tests/'.length)));
  const files = readdirSync(here).filter((name) => name.endsWith('.test.mjs'));
  const missing = files.filter((name) => !listed.has(name));
  assert.deepEqual(missing, [], `add ${missing.join(', ')} to the "test" script in site/package.json`);
  const gone = [...listed].filter((name) => !files.includes(name));
  assert.deepEqual(gone, [], `the "test" script names ${gone.join(', ')}, which does not exist`);
});
