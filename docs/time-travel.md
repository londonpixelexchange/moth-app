# Time Travel

Choose **File → Start Recording** in the pane to capture. A floating red
indicator shows elapsed time. Choose **Review** to look back while the
pane continues receiving output. Focus stays in a separate history window.
Space toggles playback, the arrow keys step through changes and Escape
returns to the live window. Closing history leaves recording active.
Choose **Stop** on the indicator to finish.

**Set In** and **Set Out** mark the current changes as the inclusive
selection. **Clear** selects the whole recording. Save writes the selection
to a local file. Double-click a `.mothrec` file in Finder or choose
**File → Open Recording** to review it in Time Travel. If a recording is
in progress, stop it before opening another one. Moth asks before replacing
unsaved history. **Discard Recording** clears the in-memory recording.
Use Finder to delete saved files.

Recording is off by default. Only one pane can be recorded at a time.
Recording starts with the current terminal screen, including any secrets
already visible. Echoed input and applications' output can contain sensitive
text. Review the entire selection before sharing. The first frame contains
the complete screen at the in point, including text left by earlier commands.
No recording is saved automatically. Unsaved history is lost on quit.

## Markers

Open **Markers** to add or remove a bookmark on the current change. Jump
between bookmarks, commands, failures, prompts and directory changes, or
click a tick above the scrubber. Orange marks bookmarks, red failures, blue
command starts, green completions, teal directory changes and grey prompts.
The selection label shows the exit status and elapsed time from the most
recent recorded command start when available.

**Markers → Command History** compares command durations, summarises
successes, failures and unknown statuses, and jumps to the selected start.
The activity strip groups starts by time. Darker tiles indicate more starts
and red indicates failures. Click a tile to select its first command.
It includes only commands whose start is in the open recording. An em dash
indicates an unavailable exit status or a missing completion.

Shell marks require OSC 133 integration or OSC 7 directory updates. Moth
does not infer them from prompt text. Each parser batch produces at most
one set of flags and a single final status. Multiple commands in one batch
can therefore share a mark and duration can read zero. Shell markers are
reported by the application and are advisory. The marker fields contain
no command strings or directory names. Screen text can contain both.

**Markers → Terminal State** shows the main, alternate and saved cursor
positions, scroll region, horizontal margins, active mode flags, parser
state and pending decoder byte count for the selected change. These details
are available for new live recordings. The parser state is diagnostic.
Ordinary recordings exclude unfinished control strings.

## Diagnostic recording

**File → Start Diagnostic Recording** asks before collecting incoming PTY
bytes. The indicator reads **RAW**. Echoed input, invisible text and control
payloads may contain secrets. The recorder has no keyboard input hook.
**Markers → Inspect Raw Output** shows up to 4,096 bytes per change in hex.
For recent live events it also compares restored parser registers when a
[checkpoint](typography-and-replay.md#parser-checkpoints) is available.

After stopping, **File → Save Diagnostic Trace** writes the entire unmasked
recording and raw output with owner-only permissions. Selection and export
filters do not apply. **Open Recording** opens the visual timeline and bytes
without feeding any recorded output to the parser. Ordinary saves and exports
exclude raw packets. Discard clears the in-memory trace with its recording.

The trace begins with eight ASCII bytes `MOTHTR01`. A complete native
recording follows, then one raw packet per event, possibly empty. Each
payload has a 32-bit little-endian byte length. A separate 32 MiB capture
budget covers raw and decoded input together. Live checkpoints use additional
memory and stay in the recording session.

## Screen history v1–v5

The file extension is `.mothrec`. A recording stores rendered text grid
changes after a parser batch, with a monotonic time in milliseconds.
Replay writes validated cells into a detached SwiftTerm view. It does not
feed bytes to an escape sequence parser, attach to a process, follow links
or interpret recorded text as commands. A partial escape sequence or UTF-8
character appears when the live parser finishes it. Multiple updates inside
one batch can resolve to a single screen change.

The live parser owns its modes, scroll regions and decoder state. This is
a display history, not a resumable terminal snapshot or a raw PTY stream.
It covers text, wide cells, basic ANSI styles, RGB colours, cursor location
and visibility, alternate screen state and grid dimensions. It omits
scrollback outside the screen, hyperlinks, custom glyph definitions,
special line scaling, precise decoration styles and animated cursor effects.
Playback uses a block cursor and the pane font at recording start or the
current font when reopening. Font changes and profile effects are not stored.

### Binary layout

All integers are unsigned little endian. The header is seven ASCII bytes
`MOTHREC` followed by a version byte from 1 to 5. Events follow until EOF.

* Event header (15 bytes) — time (32 bits), columns, rows, cursor x and y
  (16 bits each, zero based), flags (8 bits), changed row count (16 bits).
  Flag bits 0, 1 and 2 mean hidden cursor, alternate screen and checkpoint.
* If the selection includes any marks, the writer uses at least v2. From v2 event
  flag bit 3 indicates a marker byte after the changed row count. Bits
  0–5 indicate prompt, command, completion, directory, bookmark and exit
  status respectively. A status requires completion and follows the marker
  byte as a signed 32-bit little-endian integer. The writer uses the oldest
  compatible version for each selection.
* From v4, flag bit 4 indicates 13 unsigned 16-bit fields after any marker
  data and before the changed rows. The fields are mode bits, parser state,
  pending byte count, scroll top and bottom, left and right margins, then
  saved, main and alternate cursor coordinates in x, y order. Stored
  coordinates start at zero. Mode bits 0–14 cover application cursor,
  application keypad, origin, margins, insert, wrap, reverse wrap, bracketed
  paste, cursor blink, line feed, reverse video, and the saved origin,
  margin, wrap and reverse wrap flags.
* Row — zero-based index (16 bits), byte count (32 bits), cell payload.
  Changed rows are unique and ascending.
* Cell — width (1 or 2), SwiftTerm CharacterStyle bits, foreground RGB,
  background RGB, UTF-8 byte count (all single-byte components), then exactly
  one grapheme. Colours are stored before inverse and dim styling. Widths
  must add up to the column count.
* From v3, a row may end in a zero sentinel followed by width and height
  (16 bits each) and exactly width × height × 4 bytes of premultiplied
  RGBA in sRGB. The image is limited to 524,288 pixels per row. Attached
  images and virtual Kitty placements are composited into visible stripes.
  In v5 the high bit of width indicates two equal-sized planes. The first
  contains negative Kitty layers behind text and the second contains the
  foreground. Clear the flag before calculating the pixel count. Single
  planes draw above the text. These stripes count toward
  the 32 MiB budget. Large or fast-changing graphics shorten recording time.

The first event is a complete grid at time zero. Size and screen changes
require checkpoints. The first update at least 15 seconds after a checkpoint
also takes a fresh snapshot. At most 119 deltas may follow a checkpoint. The reader
builds the time and checkpoint index on opening. A seek binary-searches the
timestamp and applies row replacements from the closest preceding checkpoint.
Trimming materialises the initial grid and rebases timestamps.

Limits are 32 MiB of encoded data, 100,000 events, one hour, 2–500 columns,
1–250 rows and 50,000 cells per screen. These are format limits. In-memory
objects incur additional overhead. Compression, additional event types and
parser snapshots would require a new version. A file must be validated before
playback. Run `./test-app.sh --recording-only` for the isolated fixtures.

## Validation

The recording suite compares fresh snapshots from a live parser to every
decoded frame in reverse order. It exercises split control sequences and
UTF-8, resizing, alternate screens, hidden cursor, concealed text, trimming,
file permissions, malformed data, playback drawing and continued output
while history is open.

A local arm64 Release run of the suite used 50 warm-up updates followed by
1,000 carriage-return progress messages with ANSI colour in a 100 × 30
grid. Feeding the messages without capture took 0.587 ms total. Feeding
them with capture took 25.640 ms total. The recording occupied 1,284,595
encoded bytes. The 95th percentile across 1,000 deterministic seeks was
0.0017 ms for locating the event and reconstructing row references. This
single run excludes rendering, file decoding and physical display latency.
The 120-event checkpoint interval is provisional. Scrolling, graphics-heavy
applications, large grids and peak memory need separate measurements.

A second arm64 Release exercise used a 132 × 40 grid, 6,000 status
updates including wide text and a line break every hundredth update, with
register capture enabled. One run measured 203.76 ms for feed and capture,
4.52 ms to encode and 53.57 ms to reopen 11,751,871 bytes. All 2,000
deterministic seeks matched the original frames. Seek p95 was 0.0020 ms
for index lookup and row reconstruction. This measures in-memory seeking,
excluding rendering and animation encoding.

For interactive checks, use a disposable session with non-sensitive text.

1. Start recording after some text is on screen. Confirm that the initial
   screen appears in Review. Type in the history window and verify the live
   shell receives no text.
2. Run a progress display, enter a full-screen editor, resize the window and
   exit the editor. Move backwards and forwards across both transitions.
3. Leave a counter running. Pause and scrub in Review. Return to Live and
   confirm that the counter advanced. Stop and check the indicator disappears.
4. Try each speed, then save a short marked interval. Close the original
   terminal and reopen the file. Verify the first and last screens and time
   range. Check both light and dark appearances.

## Export a clip

Choose **Export…** in Review. Set In, Set Out and the playback speed apply
to the exported copy. Export snapshots the selection when the dialog opens.
The final frame holds for half a second. Idle compression caps each gap at
1.5 seconds before speed adjustment. The largest grid sets the canvas size.
Smaller screens stay at the top left. Padding, chrome and cursor are optional.

* **Animated SVG** uses timed visibility changes, reusable rows and glyph
  outlines. Colour glyphs and custom drawing can include embedded PNGs.
  Viewers without declarative animation support may show only the first frame.
* **HTML** includes a local player with speed, seeking and full screen.
  It needs JavaScript and SVG animation support. Terminal text is drawn as
  artwork and cannot be searched or selected.
* **GIF** and **H.264 MP4** render at 1–3× with variable frame durations and
  a maximum update rate. Rapid changes can merge. GIF colours and timing
  are quantised. Looping applies to GIF, SVG and HTML. MP4 playback depends
  on the viewer. Use **GIF / MP4 effect** to render a built-in Metal
  effect at 80% strength or reuse the source pane’s current effect and
  strength. The shader runs on the terminal region with an independent
  history texture and the export clock. Foreground and background uniforms
  use white and black. Effects update at sampled changes, so phosphor and
  grain during idle periods can differ from the live view. Large frames
  can briefly block interaction while the GPU finishes.
* **Moth · original timing** saves a filtered native copy, keeping every
  change, the original cursor state, timing and markers. Save still writes
  an unfiltered selection. **Remove inline graphics** strips image stripes
  from the exported copy. **Mask text** replaces all exact, case-sensitive
  UTF-8 matches across the visible grid, including wrapped and wide cells.
  It also masks matching prefixes at the cursor, before spaces and at the
  end of the grid. This can hide unrelated text. Other fragments, different
  Unicode normalisations and text inside images can still be visible.
  Review the resulting recording. Native cursor positions can reveal lengths.

**Mask rows** accepts one-based ranges such as `1, 4-6`. This replaces
whole screen rows before rendering every exported frame. It leaves the
original and native saves unchanged. Check every frame for text that moved
outside those rows, especially after scrolling or resizing.

Large exports are bounded to limit memory use. GIF has a budget of 100
million pixels across frames. Prefer MP4 for long high-resolution clips.
Rendering uses a separate terminal surface with periodic yields on the
main thread. Large frames and encoder finalisation can delay cancellation.
The destination is replaced only after a successful export.

## Asciicast

**File → Open Recording** accepts `.cast` and `.asciicast` as well as
`.mothrec`. Export offers [v2](https://docs.asciinema.org/manual/asciicast/v2/)
and [v3](https://docs.asciinema.org/manual/asciicast/v3/). Imports start with
a detached empty terminal, accumulate v3 intervals before rounding to
milliseconds, retain output timing and resizes, and turn markers into unnamed
bookmarks. Input events, environment, clipboard, title and other control
strings are discarded. The reader supports basic drawing and cursor
controls, common screen modes and SGR. It skips unsupported sequences and
restricts file size, dimensions, event count and cumulative grid work.
It cannot reproduce arbitrary application-specific terminal behaviour.

Exports generate changed rows with RGB attributes and cursor moves.
They do not preserve original PTY bytes, images, font settings, hyperlinks,
alternate-buffer semantics, command metadata or the source environment.
The final event time follows the marked selection and speed. Use the
native format for continued editing.

Run `./test-app.sh --movie-only` for isolated encoding and decoding checks.
