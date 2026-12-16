# Typography and replay implementation plan

## Baseline and constraints

The macOS 13 app uses AppKit, Core Text, TOMLKit and a local SwiftTerm package.
Moth bundles Wumpus Mono Pro 1.030 with 14 static faces and one variable
font. The variable face has a weight axis (wght, 100–700, default 400)
and a unitless italic axis (ital, 0–1, default 0). Core Text exposes
14 named instances. The static Regular face remains the default, with
the existing symbol cascade. See [font terms](../FONT-PERMISSION).
Check outline export rights separately.

Moth/Configuration.swift already reads GSUB/GPOS tags and creates a feature
descriptor. Moth/Settings.swift has an OpenType editor. Profiles.swift copies
Typography. App.swift's TerminalPreviewView draws a read-only, process-free
Pane into a bitmap. TerminalWorkspace.swift applies fonts by descriptor.
MacTerminalView.FontSet creates four faces, preserving features and fallback.
AppleTerminalView computes columns from the W advance and rows from rounded
vertical metrics. resetFont clears caches and calls processSizeChange.
Existing terminal shaping maps UTF-16 to cells. Keep that mapping authoritative.
MetalRenderFrame freezes fonts and row state for asynchronous rendering.
Neither path should query axes during drawing.

## Implementation sequence

1. Add a regular-face inspector in Font settings. Discover numeric axis IDs,
   names, ranges, defaults and current coordinates with CTFontCopyVariationAxes
   and CTFontCopyVariation. Use the variation descriptor attribute available
   in the deployment SDK. Cache resolved instances by base descriptor, size
   and coordinates. Reject changes to W, printable ASCII advances or vertical
   metrics. Exercise static fallback, malformed ranges, cache identity, TOML
   round trips, profile switching and cursor/grid stability. Compare native
   and Metal output after changing only coordinates.
2. Extend FontSet with atomic style replacement. Add independent bold,
   italic, bold italic, faint and faint italic mappings and preview SGR samples.
   Update both AppleTerminalView attribute paths and MetalRenderFrame state,
   including dim and bright colour policies.
   Check mixed styles, selection, fallback and wide cells.
3. Capture and replay events from reset, then add mid-session checkpoints
   and a bounded file reader. Require deterministic state comparisons before
   introducing the playback timeline or export.
4. Extract a process-free rendering surface from TerminalPreviewView and
   Benchmarks.swift's bitmap/Metal texture targets. Supply immutable grid,
   palette, font coordinates, features, fallback, scale and cursor time.
   Reuse cell runs for SVG outlines and ImageIO for GIF. Check timing, clip
   boundaries, colour glyph fallback, file size and browser playback.
5. Extend feature metadata, shaping tests and inspection using the same runs.
   Add proof sheets and metrics presets. Then add semantic events, redaction,
   AVFoundation video, HTML and asciicast. Keep local Metal effects optional
   and outside recording deserialisation. Measure cache pressure before adding
   further diagnostics, a scrollback overview or animated effects.

## Variable typography

Choose **Wumpus Mono Pro Variable** in Settings → Font → Bundled fonts.
The ANSI style menu chooses Regular, Bold, Italic, Bold Italic, Faint or
Faint Italic. Each inspector shows
its axes and named styles exposed by Core Text for that font file. Dragging
previews in the existing terminal pane. Release commits the values to the
current profile. Reset restores the selected face's original coordinates,
which may differ from the default instance. Static faces have no axis controls.
An unedited style uses automatic face selection. Overridden styles start
from the selected font’s original coordinates. Use the named instance
picker to set weight and slant together. Reset All Axes affects only the
current style. Faint text retains its colour dimming. Bold takes priority
when an application requests bold and faint together.

The optional `[typography.variations]` table uses quoted keys composed of the
selected PostScript name, a slash and the exact case-sensitive axis tag.
The following example uses design coordinates for the bundled variable face.

```toml
[typography.variations]
"WumpusMonoProVF/wght" = 556
"WumpusMonoProVF/ital" = 0.5
"WumpusMonoProVF/bold/wght" = 690
"WumpusMonoProVF/faintItalic/wght" = 280
"WumpusMonoProVF/faintItalic/ital" = 1
```

Only the selected face is resolved. Unknown tags, out-of-range values and
incompatible grid metrics on that face fail validation. Other saved faces
remain available when switching back. A bounded cache holds up to 64
requested instances under normal conditions. SwiftTerm invalidates its
row and attribute caches and Metal controller on a descriptor change.

Run `./test-app.sh --fonts-only` to check the bundled versions, font origins,
static styles, variable controls, profile settings and terminal rendering.

## Current implementation

The first [Time Travel](time-travel.md) format checkpoints the visible
text grid and stores changed rows. It can rewind during live output.
Time Travel includes recorded modes, shell marks, bookmarks, inline image
stripes, row and literal masking, asciicast interchange and exports to
animated SVG, GIF, MP4 and HTML. Diagnostic recording adds raw output inspection and
in-memory parser checkpoints.

Use **View → Inspect Glyph at Cursor** or right-click a cell and choose
**Inspect Glyph**. Select a guide below the enlarged glyph to show or hide
it. The inspector shows the grapheme and prepared Core Text
runs, font fallback, nominal advances, ink bounds, variation coordinates and
configured feature overrides. Column numbers in the inspector start at 1.
JSON uses zero-based indices. A configured feature alone does not confirm a
substitution. Procedural shapes and images need separate inspection support.

**In cell** marks the exact Unicode sequence stored in the terminal.
For example, ガ can be stored as `U+30AC` (NFC) or as `U+30AB U+3099`
(NFD). **Copy text** copies the form in that section. A dotted circle
shows where a combining mark attaches and is omitted when copying.
If the stored sequence differs from both forms, it appears under
**Original**. **Copy JSON** preserves the original `grapheme`, `unicode`
and `utf8` fields and includes both forms under `normalization`.

For cursor geometry see **Settings → Cursor**. The radius is limited to
half the shorter side. Thickness applies to the bar and underline.

See [Rendering tools](rendering-tools.md) for static exports, proof sheets,
colour simulations, the minimap, renderer HUD, Metal fragment effects,
profile transitions and procedural glyph preferences.

Font settings include horizontal and vertical cell padding. Baseline shift
is clamped to the available leading. Increase vertical padding for larger
shifts. Underline and strike offsets are relative to the font’s underline
position and half x-height respectively. Curly waves are anchored per cell.
Zero thickness or amplitude selects automatic underline metrics. Pixel
alignment rounds glyph origins at the renderer scale. Optical sizing uses
the supported opsz range unless a stored coordinate overrides it. Fallback
fonts take comma-separated PostScript names before the bundled symbols.
OpenType **Compare** renders editable sample text with the feature disabled
and enabled in detached terminal panes. It never saves either sample.
Some features require specific glyph sequences to produce a difference.

**Unicode font ranges** accepts up to 32 comma-separated rules such as
`U+0041=Menlo-Regular, U+2190-21FF=Menlo-Regular`. Use installed PostScript
names and non-overlapping scalar ranges. A matching face must cover the
first scalar. The rule applies to the whole grapheme, preserving grid width.
The renderer uses attributed rows when rules are present.

**ANSI faint colour** defaults to reduced brightness. Choose half opacity
to blend with the background, or unchanged to rely on the faint style’s
variation coordinates alone. The bold colour setting controls promotion of
standard ANSI colours. Explicit bright and extended indices are preserved.
Portable type and effect presets use JSON.

## Parser checkpoints

[Diagnostic recording](time-travel.md) captures incoming bytes separately
from the parser's decoded input. A live checkpoint shares immutable row
storage and copies both screens, saved cursors, margins, modes, attributes,
character tables, palette, incomplete UTF-8 and parser buffers. A restore
creates fresh mutable rows and fresh parser callbacks. Device control
strings with active streaming handlers postpone the checkpoint. The first
restorable event and three recent checkpoints are retained. The inspector
limits reconstruction to 240 events and 512 KiB of parser input. Grid
seeking is independent of these limits.

Restoration is a diagnostic comparison. It has no host delegate, response
channel, external image access or live timeout timer. Host-driven changes
and graphics that need callbacks can produce different registers. The
visual timeline always uses the stored grid. Saving a trace excludes the
live scrollback snapshots and decoded parser state.

## Reproducible measurements

Release arm64, macOS 27.2.1, Swift 6.4.2, 11 logical CPUs, 18 GiB.
Starting checkout 3978039 with local changes. Run an isolated Release app
copy with a unique bundle identifier, fresh temporary MOTH_CONFIG_PATH and
MOTH_BENCH_RESULT paths, --self-test --benchmark, MOTH_BENCH_SUITE=features,
MOTH_FEATURE_TARGET=offscreen, MOTH_FEATURE_SHELL=0 and MOTH_FEATURE_GPU
set to 0 then 1. Wumpus Regular 14 pt, ligatures on, 102 × 26, 1760 × 1040
pixels at 2×, 10 warm-ups and 60 measured frames per workload.

Median renderWall milliseconds for one baseline run per renderer

| Workload | Native | Metal |
| --- | ---: | ---: |
| Cached grid | 2.649 | 0.619 |
| Changing styles and Unicode | 5.518 | 4.337 |
| Scrollback | 0.638 | 0.452 |
| Inline images | 0.460 | 0.346 |
| Synchronised output | 5.264 | 4.056 |

Median feed cost for changing styles and Unicode was 0.157 ms native and
0.149 ms Metal. Render time covers bitmap rasterisation or texture completion,
excluding presentation. These samples cannot establish screen FPS, sustained
PTY throughput, idle power or input latency. Repeat paired runs before drawing
performance conclusions. Add extended sparse and unique text, cursor, resize,
long history and full-screen traces. Measure variable changes separately from
steady rendering, then recording, seeking, effects and combined operation.

### Axis inspector measurements

Median of three per-run medians in ms with the same protocol. The starting
build already contained the three pending terminal changes. The comparison
build includes axis settings on the 0.32.6 base. The final repetition reversed
the order. Every run used the same grid and matching mixed-text input hash.

| Renderer and face | Cached | Styles and Unicode | Scrollback | Images | Synchronised |
| --- | ---: | ---: | ---: | ---: | ---: |
| Native baseline | 2.649 | 5.609 | 0.661 | 0.460 | 5.537 |
| Native static | 2.630 | 5.569 | 0.639 | 0.457 | 5.542 |
| Native variable default | 2.591 | 5.703 | 0.650 | 0.463 | 5.618 |
| Native variable adjusted | 2.641 | 6.380 | 0.712 | 0.482 | 6.319 |
| Metal baseline | 0.619 | 4.337 | 0.426 | 0.320 | 4.239 |
| Metal static | 0.660 | 4.641 | 0.418 | 0.319 | 4.079 |
| Metal variable default | 0.594 | 4.571 | 0.445 | 0.319 | 4.424 |
| Metal variable adjusted | 0.561 | 5.244 | 0.451 | 0.320 | 4.935 |

Static measurements above used 1.027 before the bundle upgrade.
For the variable rows use 1.030 with MOTH_FEATURE_FONT set to
WumpusMonoProVF and MOTH_FEATURE_AXES set to `{}` or `{"wght":556,"ital":0.5}`.
Compared with that same face at defaults, adjusted coordinates increased
mixed-text render time by about 12% native and 15% Metal. Median feed times
were 0.158 vs 0.162 ms native and 0.147 vs 0.148 ms Metal. Metal rasterised
ten masks in each mixed-text run. Profile shaping and submission on changing
rows before extending style resolution. No additional masks were observed
for the cached grid.

With axes disabled, the 7% Metal mixed-text increase in the short runs
warranted a longer paired check. At 300 measured frames per workload,
the final build including the named picker measured 4.219 ms against
4.211 ms baseline, with device medians of 0.150 and 0.157 ms respectively.
The short-run difference did not reproduce at that duration. One pair
cannot rule out smaller regressions.

### Bundled 1.030 Regular

One 300-frame run per workload with the upgraded default static face gave
the following median offscreen render times in ms. These single runs serve
as a check on the new bundle. They do not establish a speed improvement.

| Renderer | Cached | Styles and Unicode | Scrollback | Images | Synchronised |
| --- | ---: | ---: | ---: | ---: | ---: |
| Native | 2.522 | 4.933 | 0.582 | 0.434 | 4.922 |
| Metal | 0.596 | 3.971 | 0.421 | 0.341 | 3.947 |
