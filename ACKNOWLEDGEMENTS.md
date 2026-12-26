# Acknowledgements

Side A ships a build of tmux at `Side A.app/Contents/Helpers/tmux` so hosted sessions work without Homebrew. `scripts/build-tmux.sh` builds it from pinned sources, with these libraries linked in statically. Each license's full text ships in the app at `Contents/Resources/Licenses/`.

| Software | Version | License |
| --- | --- | --- |
| [tmux](https://github.com/tmux/tmux) | 3.7c | ISC |
| [libevent](https://libevent.org) | 2.1.13 | BSD 3-Clause |
| [ncurses](https://invisible-island.net/ncurses/) | 6.6 | MIT (X11) |
| [utf8proc](https://github.com/JuliaStrings/utf8proc) | 2.12.0 | MIT |
| [jemalloc](https://github.com/jemalloc/jemalloc) | 5.4.0 | BSD 2-Clause |

The `tmux-256color` terminal description in `Contents/Resources/terminfo` is compiled from ncurses' `misc/terminfo.src`.

The terminal themes use palettes published by these projects. Side A's own two themes use GitHub's 16 colors.

| Theme | Palette | License |
| --- | --- | --- |
| Side A, Side A Light, GitHub Dark, GitHub Light | [GitHub VS Code theme](https://github.com/primer/github-vscode-theme) | MIT, Copyright (c) 2020 Primer |
| Dracula, Alucard | [Dracula specification](https://github.com/dracula/spec) | MIT, Copyright (c) 2020 Dracula Theme |
| Catppuccin Mocha | [Catppuccin for Ghostty](https://github.com/catppuccin/ghostty) | MIT, Copyright (c) 2021 Catppuccin |
| Tokyo Night | [tokyonight.nvim](https://github.com/folke/tokyonight.nvim) by Folke Lemaitre, a port of [Enkia's theme](https://github.com/enkia/tokyo-night-vscode-theme) | Apache 2.0; Enkia's is MIT, Copyright (c) 2018-present Enkia |
| Gruvbox Dark | [gruvbox](https://github.com/morhetz/gruvbox) by Pavel Pertsev | MIT/X11, as its README and package.json say; it has no license file |
| Nord | [Nord for Alacritty](https://github.com/nordtheme/alacritty) | MIT, Copyright (c) 2016-present Sven Greb |
| Solarized Dark | [Solarized](https://github.com/altercation/solarized) | MIT, Copyright (c) 2011 Ethan Schoonover |
| One Dark | [One Dark for Atom](https://github.com/atom/one-dark-syntax) | MIT, Copyright (c) 2016 GitHub Inc. |

[Sparkle](https://sparkle-project.org) 2.9.6 (MIT) provides automatic updates.

The iPhone app (Side A Remote) draws its terminal with [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) 1.99.6 (MIT).

Its terminal can use [JetBrains Mono](https://github.com/JetBrains/JetBrainsMono) 2.304 (SIL Open Font License 1.1). The license ships in the app as `JetBrainsMono-OFL.txt`.
