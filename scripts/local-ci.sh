#!/bin/bash
# All gates run on this Mac. Intel is cross-compiled; native tests use this host.
# It tests what this release ships. The iPhone app, sidead and the relay ship by themselves, so their tests stay in
# check.sh; ship.sh runs the public-source scan before it starts the release.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/lint-scripts.sh
./scripts/lint-python.sh
python3 -m unittest discover -s scripts/tests -v
./scripts/test-bridge.sh -v
./scripts/lint-swift.sh
./scripts/sync-bridge.sh
./scripts/test-swift.sh
swift test --package-path Packages/SideAProtocol
npm --prefix site ci
npm --prefix site run lint
npm --prefix site test
npm --prefix site run build
SIDEA_RELEASE_BUILD=1 ./scripts/build-app.sh release arm64
SIDEA_RELEASE_BUILD=1 ./scripts/build-app.sh release x86_64
./scripts/assemble-universal.sh
# dmgbuild needs Python 3.10+; a Homebrew upgrade can leave python3 pointing at Apple's 3.9.
dmg_python=""
for candidate in python3.14 python3.13 python3.12 python3.11 python3.10; do
  if command -v "$candidate" >/dev/null; then dmg_python=$candidate; break; fi
done
[[ -n "$dmg_python" ]] || { echo "Python 3.10 or later is needed to build the disk image." >&2; exit 1; }
"$dmg_python" -m venv --clear .build/dmg-tools
.build/dmg-tools/bin/pip install -r scripts/requirements-dmg.txt
./scripts/build-dmg.sh
