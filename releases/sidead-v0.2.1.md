# sidead 0.2.1

- **Shared core parity with macOS:** `sidead` now shares session-move transfer validation and event subscription tracking directly with Side A on Mac via `SideACore`, closing cross-platform drift between macOS, Linux, and Windows (WSL 2).
- **Reliable early transcript subscriptions:** Fixed a race where transcript subscriptions arriving before the initial welcome completed could drop their callback on Linux and WSL 2.
- **Relay & sleep reliability:** Pairs with the updated Side A push relay (silent sleep handling, phone-side notification controls, and improved tunnel reconnection).
- **Upgrade:** Run the install line again: `curl -fsSL https://getsidea.com/install.sh | sh`.

x86-64 and arm64, glibc 2.39 or newer (Ubuntu 24.04, Debian 13, Fedora 40, Windows WSL 2), tmux 3.4 or newer, Python 3.9 or newer. Packages: a tarball and a `.deb` for each architecture, with SHA-256 sums.
