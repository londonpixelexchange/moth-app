# Changelog

## 0.42.0

### Security

- Search, command history and copied command output now omit concealed text.

### Added

- Double-click a `.mothrec` file in Finder to open it in Time Travel. Recordings have a new filmstrip icon.
- Drop text or Finder text clippings to paste them. This is on by default. Turn it off in Advanced settings to ignore dropped text and insert file paths for clippings.
- Programs can detect true colour and 256-colour support with `XTGETTCAP`.

### Fixed

- Copy Last Command Output no longer copies unrelated text when old lines leave the scrollback buffer.
- Programs now get consistent terminal pixel sizes across displays and in recoverable sessions.
- Terminal style queries now preserve RGB and indexed colours, underline colours, dim text, italics and strikethrough.
- Backspace now erases whole UTF-8 characters in new terminal sessions.
- Mouse tracking stays on when programs such as Mosh reset the coordinate format.

### Development

- The shared terminal engine adds command timings, bounded command output and search previews.
- The iOS terminal supports touch selection across wrapped lines, quoted paths and command blocks.
- The iOS terminal adds an experimental Metal renderer, display suspension, progress notifications and local input routing.

## 0.41.1

### Fixed

- Press ⌥⌘H to hide other apps. Sorry, Scott.

## 0.41.0

### Security

- Moth blocks screen checksum requests in every session.
- Turn on Limit terminal fingerprinting in a profile to hide pixel dimensions and report standard colours.

### Added

- Open executable .command files from Finder after confirming each script. The window stays open when the script finishes.
- Press Tab in zsh or Bash to complete moth commands, options and targets.
- Use ⌘[ for the previous pane and ⇧⌘[ for the previous tab. Existing shortcuts take priority.
- View terminal query counts in the Protocol Inspector.

### Improved

- Search follows new output and stays responsive through long wrapped lines.
- Clearing scrollback releases discarded rows and images.

### Fixed

- Search highlights now follow wide characters and wrapped text more accurately.
- Hyperlinks stay with their text as lines scroll, wrap or change. Oversized links no longer inherit earlier targets.
- Shifted bracket shortcuts now switch tabs correctly.
- Development builds can no longer replace the installed moth command.

### Development

- Bound custom OSC payloads across input fragments and isolate scrollback lifetime tests.
- The shared iOS view exposes visible text to accessibility, releases idle views and cancels pending input and timers when interrupted.

## 0.40.0

### Security

- Applied [SwiftTerm security fixes](https://github.com/migueldeicaza/SwiftTerm/security/advisories) for status requests, inline images, window commands and scrollback reflow. These changes address crashes, hangs, excessive memory use and out-of-bounds reads.
- Kitty graphics accepts image data directly from programs. File and shared-memory transfers are disabled by default.

### Fixed

- Hyperlinks in scrollback end at the correct character and preserve explicit underline styles and colours.
- Partial redraws no longer clip text on the right side of a row.
- The terminal accepts the ANSI mode restoration sequence (`ESC <`).

## 0.39.0

### Added

- Programs can show progress, errors and requests for input in pane labels and titles (OSC 7501).
- Programs can query visibility and receive updates when the terminal is hidden or shown (DEC 2033).
- Paste events and clipboard transfers support multiple data formats (OSC 5522).
- Programs can receive dropped text, images and file URLs and offer preloaded data for copying (OSC 72).

## 0.38.1

### Fixed

- Corrected translations in Settings and release notes.

## 0.38.0

### Added

- Choose from five drop-down terminal animations and adjust their speed.
- The drop-down terminal remembers its size and position on each display until you close it.

### Fixed

- Notification thumbnails stay inside banners that show only a title.

## 0.37.1

### Fixed

- Corrected translations for mouse pointer behaviour, session recovery warnings and font metrics.

## 0.37.0

### Added

- The pointer becomes an arrow when apps request mouse events. Hold Shift and drag to select text in Moth.
- Programs can change colours, pointer shapes and text size, and add icons and buttons to notifications (OSC 21, 22, 66 and 99).

## 0.36.0

### Added

- Glyph Inspector shows the magnified glyph beside its Unicode code points and font metrics. Toggle the guides to examine the cell, baseline, ascent, descent, ink bounds and advance.
- Compare and copy the composed (NFC) and decomposed (NFD) forms of a character. The inspector marks the sequence stored in the cell and includes both forms in the JSON export.

### Fixed

- Terminal cells preserve the original order of combining marks even when an equivalent sequence appeared earlier.

## 0.35.1

### Fixed

- The window border now follows the window edges as you resize it.
- Split pane dividers and terminal cursors stay aligned as you resize the window.
- Resizing nested panes no longer cuts off the end of a prompt that fits in the pane.
- Fixed a freeze when resizing nested split panes.
- Clearing scrollback now resets the scrollbar immediately. Enlarging a pane to show all its history lets it follow new output again.
- Changing the scrollback limit preserves the saved cursor position and keeps selections on the correct lines.
- Resetting the terminal clears both screens, returns the cursor to the top left and lets closed terminals release their memory.
- Switching between full-screen programs no longer transfers a selection to unrelated text. Find and selections update when synchronized output times out.
- Saved scrollback preserves emoji, wide characters and spaces inserted by cursor movement.

### Improved

- Moth uses Sparkle 2.11.0 for signed app updates and disables package installers.

## 0.35.0

### Added

- Moth now supports 45 locales across 34 languages, including Arabic.

## 0.34.3

### Added

- An orange dot marks tabs that ring the bell in the background. Viewing the tab clears the dot.

### Improved

- Scrolling and Unicode output use less processing time, and session recovery uses less memory.

### Fixed

- Desktop notifications now work in background tabs and in panes hidden behind a maximised pane. Clicking a notification opens the sending pane.

## 0.34.2

### Improved

- Moth uses less memory for scrollback and redraws less often when the cursor moves or logs scroll.
- Selected text now uses native macOS drag previews.

### Fixed

- Programs can now request Bluetooth access without macOS terminating them because of a missing privacy description. Added descriptions for other protected resources, including the camera, microphone and location.

## 0.34.1

### Added

- Drag selected terminal text into Finder to create a text clipping.

### Fixed

- Holding Command over a tab no longer changes the pointer to a text cursor.

## 0.34.0

### Added

- Moth now supports 14 languages. The Find bar, Settings sidebar and command history adapt to longer labels.

## 0.33.0

### Added

- Time Travel records one pane on demand. Review output while the shell runs, mark commands and failures, redact sensitive text and export selected clips.
- Share recordings as interactive HTML, animated SVG, GIF, H.264 video or asciicast. Export a selection or the visible screen as SVG, PDF or PNG.
- Wumpus Mono Pro 1.030 includes a variable face. Set axes for each ANSI style, inspect glyphs, save typography presets and create font proof sheets.
- Metal effects include an editor for custom shaders, four editable examples and portable effect presets.
- Explore command markers and search matches on the scrollback minimap. Inspect terminal controls and view live renderer statistics.
- Search Settings with ⌘F, preview palette contrast and colour vision differences, and adjust cursor geometry and motion.

### Changed

- Tabs have a close button with a hover highlight. Crash reports accept optional comments before saving or preparing an email draft.
- The terminal parser scans printable text in larger blocks.

### Fixed

- Changing unrelated settings preserves terminal colours. Bidirectional text layout handles stale row widths after resizing.

## 0.32.6

### Fixed

- Tab previews stay upright while dragging tabs.

## 0.32.4

### Fixed

- Scrolling discards queued Metal frames from the previous scroll position, preventing stale scrollback text from flashing during a redraw.

## 0.32.3

### Added

- Install and Relaunch offers to keep running sessions, end them, or cancel when terminal sessions are open.
- Keeping sessions reconnects to the original processes and restores windows, tabs, splits and terminal history automatically after the update.
- Cancelling or failing to save recovery state leaves sessions connected. Updates default to Cancel when a running pane cannot be preserved.

## 0.32.2

### Fixed

- Terminal text keeps its size and proportions while resizing windows in both native and Metal rendering.

## 0.32.1

### Fixed

- Underlines cover every terminal cell in a ligature, including wide characters.
- Dotted and dashed underlines keep even spacing across characters, font fallback and colour changes.
- Native and Metal rendering use matching underline geometry, including when antialiasing is disabled.

## 0.32.0

### Improved

- Faster command output processing, including coloured text, multilingual text and full-screen editor updates.
- More efficient screen updates avoid redundant work within a batch while preserving terminal contents, scrollback and command replies.
- Reduced copying and allocation during output delivery, with persistent sessions and recovery retained.

## 0.30.1

### Improved

- Faster plain, ANSI-coloured and Unicode output through batched parsing, compact scrollback storage and fewer allocations.
- Lower session transport overhead with a dedicated broker and ordered direct input, preserving persistent sessions and recovery.
- More efficient Metal snapshots and text preparation, with output scheduling matched to the display refresh rate.

## 0.30.0

### Added

- Shortcut fields capture pressed Command key combinations; Delete clears the binding. Macro shortcuts save with Apply Macro.

- Install the `moth` command from the Moth menu. Its link follows updates to the app in the same location.
- Open a new window in a directory with `moth .` or `moth DIRECTORY`, launching Moth if needed.
- Send text and supported control keys to a specific pane, or broadcast typing, paste and macros to live panes in the current tab with a visible indicator.
- Script pane splits, focus, resizing and `equal-panes` for widths, heights or both.
- Detach named sessions explicitly and reattach through the Shell menu or CLI. Detached shells and jobs keep running across ordinary app quits.
- List and restore saved layouts and address the new panes by their returned IDs.
- A [complete CLI and session guide](docs/command-line-and-sessions.md), including setup, update behaviour, examples and operational limits.

### Fixed

- Deleted or renamed macros stay deleted after saving or reloading settings, including the last macro and inline/dotted TOML forms.
- Validation rejects writes to live preferences and configuration overrides that resolve into the personal Moth settings directory.

## 0.29.1

### Fixed

- Shell integration loads the existing zsh command history and preserves custom history paths.

## 0.29.0

### Added

- Grouped Bell sound selection with standard macOS alerts and 54 bundled Moth sounds.

- Configurable terminal padding from 0 to 64 points in Window settings, with live updates and full bleed at zero.
- Reduced terminal text-ingestion allocations and batched scrollbar geometry updates.
- A continuous PTY read operation that avoids adding reads for partial callbacks.

- In-app installation of signed updates, with optional automatic downloads and installation when Moth quits.

- Faster printable ASCII ingestion, coalesced GPU presentation, cached text shaping and glyph positions, mixed-width Unicode layout batching, and reuse of unchanged synchronized-output snapshots.
- Metal terminal rendering with reusable glyph and underline atlases, instanced draws, cached row commands, and native bitmap fallback.
- Matched offscreen renderer benchmarks, unique-text and native partial-redraw workloads, and output pixel verification.
- External cross-terminal PTY and response benchmarks with matching payloads, app identities and foreground validation.
- Consistent grayscale text antialiasing and corrected native colour-emoji positioning.
- Kitty keyboard negotiation and enhanced key press, repeat and release events.
- Double, curly, dotted and dashed underlines with independent colours.
- Optional native OSC 777 desktop notifications with click-to-focus.
- Automatic shell command tracking for zsh, bash and fish, including exit status and copying command output.
- A configurable global-hotkey drop-down terminal that keeps its shell running while hidden.

## 0.28.3

### Changed

- Moth’s own code, build scripts and documentation use GNU GPL version 3 or later (`GPL-3.0-or-later`). Third-party components retain their existing licences.
- Contribution commits require a DCO sign-off.
- Modified forks must use a different name, icon and logo under the separate branding policy.
- Wumpus Mono Pro remains proprietary, with a separate permission for the bundled font files.

Earlier releases retain their original code and font licences. The historical terms are preserved in `licences/`.
