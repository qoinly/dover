# Third-party notices

Dover includes the works below. Each keeps its own license; the full texts are in
[licenses/](licenses/). Every Dover download ships this file and that folder.

## Compiled into Dover

| Work | Where in Dover | Copyright | License |
| --- | --- | --- | --- |
| Inter (font) | `assets/font/Inter-*.ttf`, `assets/font/subset/Inter-*.ttf` | 2016 The Inter Project Authors | SIL Open Font License 1.1, [licenses/Inter-OFL-1.1.txt](licenses/Inter-OFL-1.1.txt) |
| Geist Mono (font) | `assets/font/GeistMono-*.ttf`, `assets/font/subset/GeistMono-*.ttf` | 2024 The Geist Project Authors | SIL Open Font License 1.1, [licenses/GeistMono-OFL-1.1.txt](licenses/GeistMono-OFL-1.1.txt) |
| Zig standard library TLS client | `src/net/http/tls_client.zig` (adapted from `std.crypto.tls.Client`) | Zig contributors | MIT, [licenses/Zig-MIT.txt](licenses/Zig-MIT.txt) |
| zigui (UI toolkit, fetched at build time) | dependency | 2026 Qoinly | MIT, [licenses/zigui-MIT.txt](licenses/zigui-MIT.txt) |
| Lucide (icons, through zigui) | zigui's icon set | Lucide Icons and Contributors; portions Cole Bemis (Feather) | ISC, [licenses/Lucide-ISC.txt](licenses/Lucide-ISC.txt) |
| talas (JavaScript engine, fetched at build time) | dependency | 2026 Qoinly | MIT, [licenses/talas-MIT.txt](licenses/talas-MIT.txt) |

The files in `assets/font/subset/` are subsets of the fonts above, under the same license.

## Color palettes

These built-in themes and share-image styles use color palettes from the projects below. Some
colors were adjusted for contrast.

| Palette | Where in Dover | Project | License |
| --- | --- | --- | --- |
| Tokyo Night, Tokyo Night Day | `assets/theme/tokyo-night*.zon` | [folke/tokyonight.nvim](https://github.com/folke/tokyonight.nvim) | Apache-2.0, [licenses/tokyonight-Apache-2.0.txt](licenses/tokyonight-Apache-2.0.txt) |
| Rose Pine, Rose Pine Dawn | `assets/theme/rose-pine*.zon` | [rose-pine/rose-pine-theme](https://github.com/rose-pine/rose-pine-theme) | MIT, [licenses/rose-pine-MIT.txt](licenses/rose-pine-MIT.txt) |
| Catppuccin Mocha | `assets/theme/catppuccin-mocha.zon`, `src/core/theme/catppuccin.zig`, `src/core/theme/color_maps.zig`, share images | [catppuccin/catppuccin](https://github.com/catppuccin/catppuccin) | MIT, [licenses/catppuccin-MIT.txt](licenses/catppuccin-MIT.txt) |
| Dracula | share images (`src/modules/response/share_themes.zig`) | [dracula/dracula-theme](https://github.com/dracula/dracula-theme) | MIT, [licenses/dracula-MIT.txt](licenses/dracula-MIT.txt) |
| One Dark Pro | share images | [Binaryify/OneDark-Pro](https://github.com/Binaryify/OneDark-Pro) | MIT, [licenses/one-dark-pro-MIT.txt](licenses/one-dark-pro-MIT.txt) |
| GitHub Light, GitHub Dark | share images | [primer/github-vscode-theme](https://github.com/primer/github-vscode-theme) | MIT, [licenses/github-vscode-theme-MIT.txt](licenses/github-vscode-theme-MIT.txt) |
