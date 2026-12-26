# Site

The getsidea.com pages (download, how it works, Side A Remote, pairing, privacy): Vite and TypeScript, three.js for the player.

- Commands from the repository root: `npm --prefix site ci`, then `npm --prefix site run lint`, `npm --prefix site test` and `npm --prefix site run build`. `npm --prefix site run dev` serves it on 127.0.0.1; use another port rather than stopping one you did not start.
- Tests are `node --test` files in `site/tests`, listed in the `test` script in `site/package.json` (a test checks the list).
- The build writes the newest Mac release into the home page (`site/scripts/prepare-download.mjs`, from the app's update feed), and the page itself asks the feed only for something newer. The Linux and Windows pages read GitHub's release list (`site/src/release.mjs`). The version is not stored here, so do not hard-code one. `version` in `site/package.json` is not a release number.
- Copy is user-facing: plain sentences, no feature-explaining subtitles, no claim the app cannot back up.
- **Merging to `main` publishes the site.** Vercel runs the site tests and the build (`vercel.json`), then deploys `main` to getsidea.com; branches get previews (`docs/distribution.md`). `scripts/publish-site.py`, which `scripts/ship.sh` runs, updates only the mirror in the public releases repository. Neither needs a separate yes.
