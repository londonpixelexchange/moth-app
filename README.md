<img src="moth-readme-cropped.png" alt="Moth — A native macOS terminal" width="768">

[Website](https://getmoth.dev) · [Documentation](https://getmoth.dev/docs/)

## Install

For Apple silicon Macs running macOS 13 or later.

**Recommended:** [Download the signed and notarised disk image](https://getmoth.dev/download/) from the Moth website. Open it and drag Moth to Applications.

Alternatively, if you use [Homebrew](https://brew.sh/):

```sh
brew install --cask londonpixelexchange/tap/moth
```

## Updates

Signed releases support **Moth → Check for Updates…** to download and install an
update in the app. In **Settings → Updates**, enable **Download updates automatically
and install when Moth quits** for unattended downloads. This option is off by
default, applies across profiles, and does not interrupt running terminal sessions.
Moth verifies the signed update feed and downloaded archive before installation.

Copies released before in-app updating was added need one installation from the
website to gain this feature. Development builds keep the browser download flow.

© 2026 T E Vaughan.


## Terminal features

Set terminal spacing in **Settings → Window → Padding (pt)**. The default is
10 points on each edge; choose 0 for full bleed, or set `window.padding = 0` in
your configuration. Split-pane controls keep their own strip above the output.

Moth supports true colour, Unicode, programming ligatures, tabs and split panes,
OSC 8 hyperlinks, synchronized output (mode 2026), and inline images through
Sixel, Kitty graphics, and iTerm2's image protocol. Styled underlines include
single, double, curly, dotted and dashed styles with independent colours.
Kitty keyboard negotiation supports press, repeat and release events.

Terminal output uses Metal to composite cached glyph and underline masks, retaining
CoreText shaping for Unicode and ligatures. Images and custom cell graphics use
cached row textures. Native drawing remains available when Metal is unavailable. Disable it with
`advanced.gpuAcceleration = false`.

Automatic shell integration for zsh, bash and fish reports working directories,
command boundaries and exit codes without editing your dotfiles. The terminal
context menu can copy the last command's output. Disable the startup wrappers
with `advanced.shellIntegration = false`. Existing bash DEBUG traps are preserved;
command tracking requires that trap to be available.

Enable native notifications in Settings → Bell, or set
`bell.desktopNotifications = true`. Programs can send OSC 777 notifications;
macOS requests permission on first use. Historical output replay does not notify
again. OSC 52 clipboard writes are separately enabled through
`advanced.allowRemoteClipboard = true`.

Enable the drop-down terminal in Settings → Advanced. Its default global shortcut
is Command-Control-Backtick. The `[dropDown]` configuration controls `enabled`,
`shortcut` and `height` (a screen fraction from 0.2 to 1).

The built-in session helper keeps PTYs running independently of the UI. Use
**Moth → Quit and Keep Sessions**, then relaunch and choose **Recover Sessions**
to reattach to the original shells, jobs, tabs and panes. Sessions survive UI
crashes and intentional detachment, but not a Mac restart.

These capabilities follow the definitions in
[Terminal Trove's feature guide](https://terminaltrove.com/compare/terminals/#feature-guide).

## Benchmarks

Run `python3 scripts/run-feature-benchmarks.py --app Build/Moth.app --runs 3`
after building from a clean commit, or add `--allow-dirty` for a labelled development
measurement. This runs the existing benchmarks alongside the new renderer/protocol
suite and reports changes against the latest saved historical results. Reports
include the app version, build number, commit and executable hash. See
[performance comparison instructions](CONTRIBUTING.md#performance-comparisons).

## Licence

Moth’s code and documentation are free and open source under the [GNU General Public License, version 3 or later](LICENSE) (`GPL-3.0-or-later`). You may use, modify and redistribute the code, including commercially, under the GPL’s terms. Distributed modified versions must also provide corresponding source under those terms.

Third-party components retain their own licences. The bundled Wumpus Mono Pro font files are proprietary and have [separate terms](FONT-PERMISSION). Modified forks must use a different name, icon and logo under the [Moth branding policy](TRADEMARKS).

See [NOTICE](NOTICE) and [third-party notices](THIRD-PARTY-NOTICES). Earlier releases retain the [Moth Source-Available Licence 1.0](licences/moth-source-available-1.0.txt) and their original [font permission](licences/wumpus-font-permission-1.0.txt).
