# Contributing

Use short feature/fix branches and focused pull requests. Keep business logic out
of views, keep the native UI and bridge state contracts documented, and do not add
dependencies when the platform/standard library is sufficient.

Checks run on your Mac, not GitHub Actions. The pre-push hook (`.githooks`) runs `scripts/check.sh` on each pushed commit,
with the gates the changed files need; `scripts/check.sh --all` runs them all. `scripts/setup-hooks.sh` sets
`core.hooksPath` when it is unset, and `dev.sh` and `check.sh` call it, so every worktree of a clone gets the hook; a
scratch clone gets it the first time either runs, or run `scripts/setup-hooks.sh` yourself.
A run against `origin/main` (or `--all`) that passes every gate its change needs, on a clean tree with nothing skipped,
posts a `local-check` commit status on that commit (after the push, from the hook; or `scripts/check.sh --post <sha>`). Merge with `scripts/merge-pr.sh <number>`
instead of `gh pr merge`: it refuses a PR whose head commit has no `local-check` success, checking the commit itself first.
Any change also gets the public-source scan (home paths, tailnet names, tokens) over `git archive HEAD`.
A `Packages/` change runs the iOS tests too, since apps/ios builds against `Packages/SideAProtocol`; with no
iPhone simulator it fails, unless `SIDEA_IOS_TESTS=skip` is set, which says loudly that they were skipped.
An `apps/` change always needs them.
`scripts/dev.sh` runs your checkout in place of the installed Side A and puts the installed one back when it quits.
A change a Mac user would notice adds a paragraph under `## Unreleased` in CHANGELOG.md in the same PR;
`scripts/check-release.py` refuses a release whose version has no changelog section, or that leaves
Unreleased entries behind.
Any auth or session change needs fixture tests that prove failure paths as well as
the happy path. Never use a real login or paid model call in CI. Record which live
acceptance checks remain unverified. New UI actions need native keyboard/VoiceOver
equivalents, and motion must respect Reduced Motion.

Anything Side A adds to a file the user owns (`~/.zshrc`, `~/.claude/settings.json`,
`~/.codex/hooks.json`) must carry its marker (`side-a shell integration`,
`side-a host terminal sessions`, `side-a-live`, `side-a-limit`, `side-a-island`), sit beside the user's own entries, be
removed cleanly by its toggle and by Remove Side A, and leave the CLI behaving
normally when Side A isn't running. Hooks that run on every tool call must stay cheap:
the island's mail hooks cost one file test unless mail is waiting. Try UI changes with
`--demo`, which shows fictional accounts and sessions and must never write outside its
temporary folder. Update `docs/` and `SECURITY.md` when behavior, files touched, or
network requests change.

The Blender script is the source for exported geometry. Preserve the `.blend` and
reproduce the export when changing the object. Do not hand-edit the generated JSON
or the copied bridge resource. Never commit Application Support data, credentials,
.env files, conversations, or build products.

## Landing a branch

- Landing a branch from a worktree: merge `origin/main`, confirm a clean tree, run `scripts/check.sh origin/main` there, push, `scripts/check.sh --post <sha>`, then `scripts/merge-pr.sh <n>`. Without a status it re-checks the commit in a tree under the git directory, where a fresh checkout has no `relay/node_modules`: check a relay change where they are installed.
- `CHANGELOG.md` merges by union locally (`.gitattributes`), which GitHub does not apply: a PR can show as conflicting until `origin/main` is merged into the branch locally.
- SwiftLint's baseline does not match in a checkout whose real path is under `/private/var`, `/private/tmp` or `/private/etc`, and `scripts/lint-swift.sh` refuses there. Use a worktree under the repository or home folder.
