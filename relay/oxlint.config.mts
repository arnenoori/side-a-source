import nkzw from '@nkzw/oxlint-config';
import { defineConfig } from 'oxlint';

export default defineConfig({
  extends: [nkzw],
  ignorePatterns: ['worker-configuration.d.ts', 'dist', 'node_modules', '.wrangler'],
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
      // The smoke scripts run in Node against a deployed relay.
      files: ['scripts/**'],
      env: { node: true },
    },
    {
      // Backlog in the tests, fixed when a file is touched: a response's JSON read as `any`, `!` on a socket or push
      // that the next line asserts on, and casts from validated JSON.
      files: ['test/**'],
      rules: {
        '@typescript-eslint/no-explicit-any': 'off',
        '@typescript-eslint/no-non-null-assertion': 'off',
        '@typescript-eslint/no-unsafe-type-assertion': 'off',
        'quality/no-chained-type-assertions': 'off',
      },
    },
    {
      // Backlog, as above: casts from validated JSON. New files get no exception; take a file out once it passes.
      files: ['src/index.ts', 'src/send.ts', 'src/tunnel.ts', 'vitest.config.ts'],
      rules: { '@typescript-eslint/no-unsafe-type-assertion': 'off' },
    },
    {
      files: ['test/**', 'scripts/**'],
      rules: {
        'no-console': 'off',
      },
    },
    {
      // Tests nest describe and it callbacks, so a describe body counts as one long function.
      files: ['test/**'],
      rules: {
        'max-lines-per-function': ['error', { max: 156 }],
        'max-nested-callbacks': ['error', { max: 4 }],
      },
    },
    {
      files: ['test/tunnel.test.ts'],
      rules: {
        'max-lines': ['error', { max: 620 }],
        'max-lines-per-function': ['error', { max: 211 }],
      },
    },
    {
      files: ['src/install.ts'],
      rules: {
        'max-lines': ['error', { max: 590 }],
        'max-params': ['error', { max: 7 }],
      },
    },
    {
      files: ['src/tunnel.ts'],
      rules: { 'max-lines': ['error', { max: 587 }] },
    },
    {
      files: ['src/send.ts'],
      rules: { complexity: ['error', { max: 43 }] },
    },
  ],
  rules: {
    // Bad practice worth an error. `x == null` stays legal: it is the one-check idiom for null or undefined.
    eqeqeq: ['error', 'always', { null: 'ignore' }],
    'no-var': 'error',
    'prefer-const': 'error',
    // Logs are one JSON line through console.log or console.error (the Workers observability format).
    'no-console': ['error', { allow: ['log', 'error'] }],
    '@typescript-eslint/no-explicit-any': 'error',
    '@typescript-eslint/no-non-null-assertion': 'error',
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
    'vitest/valid-expect': ['error', { maxArgs: 2 }],
    '@typescript-eslint/no-unsafe-type-assertion': 'error',

    // Size limits, set to the tightest the code passes today; a file that needs more gets a named override above.
    // Split the code before raising a number.
    'max-lines': ['error', { max: 377 }],
    'max-lines-per-function': ['error', { max: 58 }],
    'max-params': ['error', { max: 6 }],
    complexity: ['error', { max: 32 }],
    'max-depth': ['error', { max: 3 }],
    'max-nested-callbacks': ['error', { max: 1 }],

    // Off: typescript-eslint's autofix removes `as` casts that narrow from `any`, and tsc then fails.
    '@typescript-eslint/no-unnecessary-type-assertion': 'off',
    // Off: tsc already checks that every exhaustive switch returns.
    '@typescript-eslint/consistent-return': 'off',

    // Base rules that fight what this code does on purpose.
    // Single-line guards (`if (!x) return;`) are the house style.
    curly: 'off',
    // Same-realm narrowing (`instanceof Invalid`, `instanceof WebSocket`); nothing crosses a realm.
    '@nkzw/no-instanceof': 'off',
    // Small helpers stay beside the code that uses them.
    'unicorn/consistent-function-scoping': 'off',
    // Optional wire fields are omitted, never null (AGENTS.md), so `...(x ? { x } : {})` is the idiom; explicit
    // dictionary and object types are the contract at the APNs and JSON boundaries, parsed where they are read.
    'quality/no-conditional-empty-object-spread': 'off',
    'quality/no-known-value-widening': 'off',
    'quality/no-unknown-returns': 'off',
    'quality/no-unsafe-dictionary-type': 'off',
    // Hex literals are read as written; decimals get separators.
    'unicorn/numeric-separators-style': ['error', { hexadecimal: { onlyIfContainsSeparator: true } }],
  },
});
