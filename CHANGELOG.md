# Changelog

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
