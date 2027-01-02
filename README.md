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

The pointer changes from an I-beam to an arrow when a program enables mouse
reporting. Hold Shift to select text locally. Command-click to follow a link.
Programs can request pointer shapes with OSC 22. The main and alternate
screens each keep a stack of up to 16 shapes.

Programs can use DEC private mode 2033 to pause drawing in a hidden tab or
an occluded or minimised window. Each enable sends the current visibility,
then Moth reports changes. `CSI ? 998 n` queries visibility once.

OSC 7501 shows program status in the pane label and active pane's tab and
window titles. Blocked tasks take priority, followed by errors, work in
progress, completed tasks and idle tasks. A new OSC 133 prompt clears
working and blocked records. This example shows progress for two seconds.

```sh
printf '\033]7501;state=working:app=build:progress=40\033\\' && sleep 2 && printf '\033]7501;state=clear\033\\'
```

Drop text or a Finder text clipping into a terminal to paste its contents.
To ignore dropped text and insert the file path for a clipping, turn off
**Paste dropped text and text clippings** in **Settings → Advanced → Clipboard**
or set `pasteDroppedText = false` under `[advanced]`. Other files still
insert their paths.

Programs that opt into kitty drag and drop (OSC 72) handle drops separately.
They can receive copies of text, images and file URLs. Hovering reports
coordinates and available formats.
Data becomes available only after a drop. Programs can also offer preloaded
data for a drag started by the user. Moth uses a native drag badge and
supports copy operations. Remote file and directory transfers, deferred
drag data and custom drag images are unsupported.

OSC 21 can set, query and reset the 256 palette entries and the foreground,
background, cursor, cursor text and selection colours. For example, use
`printf '\033]21;foreground=rgb:ff/aa/44\007'` to change the text colour and
`printf '\033]21;foreground\007'` to restore it. Use RGB values for portability.

OSC 66 sizes text in the terminal grid. The first example draws a heading
two rows high. The second uses fractional sizing for a subscript and superscript.

```sh
printf '\033]66;s=2;Moth\007\r\n\r\n'
printf 'H\033]66;n=1:d=2:v=1;2\007O   x\033]66;n=1:d=2:w=1;12\007\n'
```

Mixed-direction text uses CoreText bidi ordering within each row, with an LTR
terminal grid. Arabic runs retain cursive joins and ligatures. Cursor and mouse
coordinates follow the visual cells; copying and output export retain logical
text order. Glyph Protocol accepts monochrome `glyf` registrations without
installing fonts; see [protocol support and limits](docs/glyph-protocol.md).

Moth is addressable by AppleScript. Use `do script` to open a window or submit
input to an existing window, tab or pane, and read session output through
`contents`. See the [AppleScript guide](docs/applescript.md).

Terminal output uses Metal to composite cached glyph and underline masks, retaining
CoreText shaping for Unicode and ligatures. Images and custom cell graphics use
cached row textures. Native drawing remains available when Metal is unavailable. Disable it with
`advanced.gpuAcceleration = false`.

Automatic shell integration for zsh, bash and fish reports working directories,
command boundaries and exit codes without editing your dotfiles. The terminal
context menu can copy the last command's output. Disable the startup wrappers
with `advanced.shellIntegration = false`. Existing bash DEBUG traps are preserved;
command tracking requires that trap to be available.

In new zsh and Bash sessions, press Tab to complete `moth` commands,
options and targets. See [shell completions](docs/command-line-and-sessions.md#complete-commands-with-tab)
for setup outside Moth. Use ⌘[ and ⌘] to cycle through panes, or add Shift
to cycle through tabs.

When a bell rings in another tab or an inactive window, an orange dot marks
the tab until you view it. To try this, run `sleep 3 && printf '\a'` and switch tabs.

To receive desktop notifications from programs, enable them in Settings → Bell
or set `bell.desktopNotifications = true`. Try this OSC 777 command in a shell.

```sh
printf '\033]777;notify;Build;Done\007'
```

macOS requests permission on first use. Click the notification to return to the
sending pane. The final `\007` ends the notification without ringing the bell.
Replaying session history never sends notifications again.

The same setting enables OSC 99. Programs can send multipart titles and bodies,
update or close a notification by ID, request click and dismissal reports, and
limit delivery to unfocused or hidden terminals. Delivery is limited to one
notification per pane per second.

```sh
printf '\033]99;i=build:d=0;Build\007\033]99;i=build:p=body;Done\007'
```

Send a PNG, JPEG or GIF with `p=icon:e=1` and Base64 data. Moth accepts up to
1 MiB per icon and 2048 × 2048 pixels. It uses the first frame as a thumbnail.
Use `g` to reuse an icon in the same pane or `n` for a Base64-encoded icon
name such as `info`. A matching system symbol takes priority.

Use `p=buttons` for up to four labels separated by U+2028. Hover over the
notification to see its actions. Programs that request `a=report` receive the
button number starting at 1. Clicking the notification itself leaves the
response payload empty. This example reads `icon.png` from the current
directory and displays two buttons without requesting a reply.

```sh
printf '\033]99;i=demo:d=0;Moth\007'
base64 < icon.png | tr -d '\n' | fold -w 2048 |
  while IFS= read -r chunk || [ -n "$chunk" ]; do
    printf '\033]99;i=demo:p=icon:e=1:d=0;%s\007' "$chunk"
  done
printf '\033]99;i=demo:p=buttons;✓\342\200\250✕\007'
```

OSC 52 and kitty OSC 5522 clipboard writes require
`advanced.allowRemoteClipboard = true`. OSC 5522 supports multiple MIME types,
aliases and chunked transfers up to 64 MiB. Programs can list available formats.
Reading content requires approval in the focused pane. When a program enables
private mode 5522, Paste sends the format list and a single-use token valid
for 30 seconds while the clipboard remains unchanged. Moth supports the
system clipboard only and does not remember passwords.

When a command requests access to Bluetooth, the camera or another protected
resource, macOS may show Moth's name in the permission prompt. Allow access
only if you trust the command and expected the request. You can review Moth's
permissions in System Settings → Privacy & Security.

Enable the drop-down terminal in Settings → Advanced. Its default global shortcut
is Command-Control-Backtick. The `[dropDown]` configuration controls `enabled`,
`shortcut` and `height` (a screen fraction from 0.2 to 1). The terminal slides
from the top by default. Set `direction` to `top`, `bottom`, `left` or `right`
to change the entry and exit edge while keeping the same resting position.
Set `animation` to `slide` for a symmetric slide, `glide` for a faster entrance
with a gentle landing, or `fold` for accordion folds along the chosen edge.
The other two options work in place. `fade` changes opacity and `powerDown`
mimics an old television switching off.
Set `speed` from 0.5 to 2 (1 takes 500 ms, or 220 ms for Fade). Set
`animate = false` or enable Reduce Motion in macOS to show and hide the
terminal instantly. At a shared
display edge the slide is clipped to the selected screen.

Move or resize the drop-down to set its resting position and size for that
display. Hiding it keeps those adjustments until you close the window or quit
Moth. Changing Screen height overrides the manual height on the next reveal
while keeping your chosen width.

The built-in session helper keeps PTYs running independently of the UI. Use
**Moth → Quit and Keep Sessions**, then relaunch and choose **Recover Sessions**
to reattach to the original shells, jobs, tabs and panes. Sessions survive UI
crashes and intentional detachment, but not a Mac restart.

### Command-line control and detached sessions

Use the `moth` command for pane control and explicit session
detaching. See the [complete guide](docs/command-line-and-sessions.md) for command
syntax, examples, ID handling and troubleshooting. Available in Moth 0.30.0 and later.

Choose **Moth → Install Command Line Tool…** to create `/usr/local/bin/moth`.
The link follows updates to the app in the same location. Reinstall it if you move
or rename the app. New Moth shells also provide `MOTH_CLI`, the full executable
path, so `"$MOTH_CLI" --help` works without installing the link.

```sh
moth .
moth '/path/to/project with spaces'
moth list-panes
moth send-text --pane PANE_ID --submit -- 'echo ready'
moth resize-pane --pane PANE_ID --width-percent 60
moth equal-panes --tab TAB_ID --axis both
```

Use **Shell → Send Text to Pane…** for a one-off send, or **Shell → Broadcast
Input to Tab** for typing, paste and macros in every live pane of the tab. An
orange indicator remains visible while broadcasting is active. Explicit CLI sends
still target only the selected pane.

**Shell → Detach Session** removes the pane while its shell and jobs keep running.
Use **Shell → Detached Sessions**, select a session and choose **Reattach in New
Window** to return to it. Enable
**Keep new sessions available for detaching and recovery** in Advanced settings
before creating a session you want to detach.

```sh
moth detach-pane --pane PANE_ID --name 'background worker'
moth list-sessions
moth attach-session --session SESSION_ID
```

Detached sessions survive ordinary app quits. Detaching does not pause jobs;
closing an attached pane ends its session. No session survives a Mac restart.
The [guide](docs/command-line-and-sessions.md#detach-and-reattach-a-session)
explains how detaching, quitting and crash recovery differ.

Use `moth list-layouts` and `moth restore-layout --name 'Work'` to open a saved
arrangement with fresh shells. Use the returned pane IDs to send commands to
individual panes. See [layout automation](docs/command-line-and-sessions.md#run-commands-in-a-saved-layout).

These capabilities follow the definitions in
[Terminal Trove's feature guide](https://terminaltrove.com/compare/terminals/#feature-guide).

## Terminal fingerprint resistance

In **Settings → Advanced → Terminal queries**, enable **Limit terminal
fingerprinting** for the default or a named profile. The setting is off by
default. In TOML, set `limitFingerprinting = true` under `[advanced]`.
Moth also reports zero pixel dimensions to the local PTY when enabled.

Open **Protocol Inspector → Terminal queries** for a snapshot of the pane’s
in-memory counts. Counts contain no reply data and are independent of the
inspector trace. The trace itself can contain sensitive information.

With protection enabled, programs get a standard palette and contrasting
black and white colours based on the background brightness (OSC 4, 10–12
and 21). This changes replies only. Pixel size queries (CSI 14, 15 and 16 t)
go unanswered. Screen checksum requests are always blocked.

Programs can still read the character grid and cursor position. Text width,
response timing and supported features can still identify a terminal.
Some image viewers may fall back to approximate sizing.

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
