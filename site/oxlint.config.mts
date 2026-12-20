import nkzw from '@nkzw/oxlint-config';
import { defineConfig } from 'oxlint';

export default defineConfig({
  env: {
    browser: true,
    es2022: true,
  },
  extends: [nkzw],
  ignorePatterns: ['dist', 'node_modules', 'src/generated', 'public', '.wrangler'],
  options: {
    denyWarnings: true,
    reportUnusedDisableDirectives: 'error',
    typeAware: true,
  },
  categories: {
    correctness: 'error',
    suspicious: 'error',
  },
  overrides: [
    {
      // Build scripts, bake tools and node:test files run in Node.
      files: ['tools/**/*.mjs', 'scripts/**', 'tests/**'],
      env: { node: true },
    },
    {
      files: ['tools/**', 'scripts/**'],
      rules: { 'no-console': 'off' },
    },
    {
      // Backlog, fixed when a file is touched; new files get no exception. Take a file out once it passes.
      // `querySelector(...)!` on elements the page always has.
      files: ['src/app-mock.ts', 'src/island.ts', 'src/keep-awake.ts', 'src/live-mock.ts', 'src/main.ts', 'src/player.ts', 'src/remote.ts'],
      rules: { '@typescript-eslint/no-non-null-assertion': 'off' },
    },
    {
      // Backlog, as above: casts of `dataset` values and event targets.
      files: ['src/app-mock.ts', 'src/island.ts', 'src/main.ts'],
      rules: { '@typescript-eslint/no-unsafe-type-assertion': 'off' },
    },
    {
      // node:test registers each test and the runner awaits it.
      files: ['tests/**'],
      rules: { '@typescript-eslint/no-floating-promises': 'off' },
    },
    {
      files: ['src/heart3d.ts'],
      rules: { 'max-lines': ['error', { max: 340 }] },
    },
    {
      files: ['src/app-mock.ts'],
      rules: {
        'max-lines': ['error', { max: 301 }],
        'max-lines-per-function': ['error', { max: 252 }],
        'max-nested-callbacks': ['error', { max: 4 }],
      },
    },
    {
      files: ['tests/how.test.mjs'],
      rules: { 'max-lines': ['error', { max: 341 }] },
    },
    {
      files: ['src/effects-core.mjs'],
      rules: { 'max-params': ['error', { max: 10 }] },
    },
  ],
  rules: {
    // Bad practice worth an error. `x == null` stays legal: it is the one-check idiom for null or undefined.
    eqeqeq: ['error', 'always', { null: 'ignore' }],
    'no-var': 'error',
    'prefer-const': 'error',
    'no-console': ['error', { allow: ['warn', 'error'] }],
    '@typescript-eslint/no-explicit-any': 'error',
    '@typescript-eslint/no-non-null-assertion': 'error',
    // The `$<T>(selector)` helpers are the DOM idiom for a typed query.
    '@typescript-eslint/no-unnecessary-type-parameters': 'off',
    '@typescript-eslint/no-unsafe-type-assertion': 'error',
    // Stylesheets are imported for their effect.
    'import/no-unassigned-import': ['error', { allow: ['**/*.css'] }],
    '@typescript-eslint/consistent-type-imports': 'error',
    '@typescript-eslint/no-import-type-side-effects': 'error',
    '@typescript-eslint/no-floating-promises': 'error',
    '@typescript-eslint/no-misused-promises': 'error',
    '@typescript-eslint/await-thenable': 'error',
    'import/no-duplicates': 'error',
    'import/no-cycle': 'error',
    'promise/no-return-wrap': 'error',
    'promise/no-nesting': 'error',
    'promise/param-names': 'error',

    // Size limits, set to the tightest the code passes today; a file that needs more gets a named override above.
    // Split the code before raising a number.
    'max-lines': ['error', { max: 189 }],
    'max-lines-per-function': ['error', { max: 181 }],
    'max-params': ['error', { max: 5 }],
    complexity: ['error', { max: 20 }],
    'max-depth': ['error', { max: 4 }],
    'max-nested-callbacks': ['error', { max: 3 }],

    // Base rules that fight what this code does on purpose.
    // Single-line guards (`if (!el) return;`) are the house style.
    curly: 'off',
    // Small helpers stay beside the page code that uses them.
    'unicorn/consistent-function-scoping': 'off',
    // Page scripts start async work without holding up the rest of the module; top-level await would.
    'unicorn/prefer-top-level-await': 'off',
    // `import * as THREE from 'three'` is how three.js is used.
    'import/no-namespace': 'off',
    // Hex literals are colours and bit patterns, read as written (`0xff5048`); decimals get separators.
    'unicorn/numeric-separators-style': ['error', { hexadecimal: { onlyIfContainsSeparator: true } }],
  },
});
