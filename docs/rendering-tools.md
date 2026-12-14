# Rendering tools

## Per-pane controls

Use **View → Scrollback Minimap** to show the viewport and jump by clicking
or dragging. Grey marks indicate prompts, blue marks indicate commands,
red marks indicate a non-zero exit status and yellow marks show Find results.
Command information comes from OSC 133 shell integration. No prompts are
guessed from terminal text. The map keeps up to 4,096 recent boundaries
and drops stale positions when rows are evicted or replaced by reflow.
Alternate screens do not show the main buffer's command history.

**View → Renderer HUD** samples twice per second. PTY rate counts received
bytes before transcoding. Changed cells compare character, width and style
against the previous draw of the visible text grid, up to 250,000 cells.
This excludes cursor-only movement, images and changes to palette entries.
Measuring changes adds work while enabled. The small graph shows recent
samples in milliseconds, capped at 19 ms.

Native rendering displays CPU draw time. Metal reports submission time,
GPU command duration when available and capture-to-command-completion age.
These measurements exclude physical display latency. Glyph hits count
atlas lookups, including cached empty glyphs. Shape hits count identical
segment reuse. Whole-row reuse doesn't need an atlas lookup. The GPU
statistics cover the lifetime of the renderer, which can reset on changes
of font or display configuration. No system GPU utilisation is inferred.

## Protocol inspector

Choose **View → Protocol Inspector** to start a trace for the active pane.
It follows that pane until closed or explicitly attached elsewhere. Pause
drops new events and partial sequences. Clear removes the trace. Search by
direction, control name or parameters. The display holds up to 1,000 events
and retains the first 192 bytes of each seven-bit escape sequence. A dot
represents a non-printable or non-ASCII byte. Times are elapsed seconds.

The reader observes incoming PTY data before decoding and outgoing data
before encoding. It skips ordinary text. Escape payloads may include
clipboard contents, paths and input. The inspector never writes a trace to
disk. Close it to clear the buffer. The reader labels common CSI, ESC, OSC
and string controls. It does not interpret every extension or eight-bit C1.

## Metal effects

With Metal enabled in **Settings → Advanced**, choose an effect and
strength under **View → Metal Effects**. Select **Off** to return to the
ordinary rendering path. Live choices apply to one pane. Time Travel can reuse a selected effect for GIF and MP4.
The shader surface includes the pane padding. Window chrome, the cursor
and overlaid controls are composited separately. Holding Command keeps
Metal active, including during link previews and screenshot shortcuts. Curvature is visual and leaves the logical
grid and pointer coordinates unchanged. Effects are bypassed on CPU
rendering and on surfaces larger than 16,777,216 pixels.

**Save Effect Preset** stores the active effect and strength in a JSON file.
Custom effects include the shader source. **Load Effect Preset** prompts
before compiling custom code. Presets never run automatically.

Choose **View → Metal Effects → Custom Shader Editor** to write the body
of a fragment function in Metal Shading Language (MSL). The editor starts with a desaturation example or the current
custom shader. **Compile and Apply** (⌘Return) runs it on the active pane. On a
compiler error, the editor keeps the draft and the pane keeps its previous
effect. Use **Save Effect Preset** to keep the code and strength for later.

**Load Example** fills the editor with Monochrome, Amber Monitor, Spectrum
or Ripple. Choose **Compile and Apply** to see the result. Use Undo to
restore a draft after choosing an example. Spectrum colours text by its
horizontal position. Spectrum and Amber Monitor use separate shades for
dark and light ink, including inverse cells. Ripple changes with the render clock as output arrives.

Try **Strength 100%** to compare the effects, then turn down the intensity.
Bloom spreads light around bright strokes. Chromatic Aberration separates
red and blue edges. Film Grain and Scanlines cover the pane even where its
background shows through. Soft CRT combines curvature, glow, colour
separation and scanlines. Phosphor Persistence is visible when characters
disappear. Try scrolling or clearing a line after a pause. The trail fades
and stops updating within about a second. Reduce Motion disables the live
trail.

**Load Local Shader** compiles a trusted UTF-8 text file containing the
body of a Metal fragment function, up to 64 KiB. Choose only code you trust.
An expensive shader can stall drawing. Compilation errors leave the previous
choice in place. Profiles, terminal output and recordings cannot load code.

Use `color` for effects that cover the whole pane. To recolour just the text,
subtract the original `textInk.rgb` and add the new colour multiplied by
`textInk.a`. This preserves the background beneath antialiased edges.

To colour text amber, paste this fragment into the editor or load it from
a text file. The selected strength controls the mix with the original colour.

```metal
// Keep dark strokes dark on light backgrounds.
float y = dot(textInk.rgb, float3(0.213, 0.715, 0.072));
float tone = smoothstep(0.22, 0.78, y / max(textInk.a, 0.001));
float3 dark = float3(0.54, 0.18, 0.0);
float3 light = float3(1.0, 0.72, 0.18);
float3 amber = mix(dark, light, tone) * textInk.a;
return float4(color.rgb + (amber - textInk.rgb) * strength, color.a);
```

| Variable | Meaning |
| --- | --- |
| `screen`, `previous` | Current terminal texture and previous processed texture. Both use the current texture on the first frame. |
| `linearSampler` | Normalised linear sampler with edge clamping |
| `color` | Full terminal sample including cell backgrounds. Return a premultiplied `float4`. |
| `textInk` | Premultiplied text colour. Alpha measures glyph coverage and is zero on blank backgrounds. |
| `position.xy`, `uv` | Pixel position and normalised coordinates from the top left |
| `resolution`, `cursor` | Size in pixels and nominal cursor cell origin in pixels |
| `time`, `delta` | Seconds since effect setup and since the preceding frame |
| `foreground`, `background` | Default terminal colours |
| `strength` | Selected fraction from 0.25 to 1 |

Local shaders update with the terminal. There is no continuous idle render
loop. The built-in persistence effect schedules a short decay after output.

## Typography and colour

Use **File → Save Typography Preset** to save the active profile’s font,
size, feature settings, spacing and current face coordinates as JSON.
**Load Typography Preset** previews the installed font before saving the
new typography to the active profile. It preserves coordinates for other
faces. Presets contain no font files, shell settings or environment data.

**Settings → Font** controls procedural box drawing, blocks and Powerline
separators. Disable it to use the typeface. Variable font transitions are
opt-in for the destination profile. Switching via **Window → Window Profile** or the Settings preview interpolates
compatible weight, slant and italic axes in the visible workspace using up to
seven intermediate instances. The size and selected typeface must match.

**Settings → Cursor → Spring movement** animates only the displayed position.
Corner radius is available for blocks. Thickness is available for bars
and underlines. Changing the shape keeps both values.
The application sees the new cursor cell immediately. Both motion options
respect Reduce Motion.

**Settings → Colours** previews contrast against a solid base colour. The
preview uses linear-light colour transformations for approximate protanopia,
deuteranopia, tritanopia and greyscale simulation. Ratios below 4.5 to 1
are bold. Pictures, glass and dynamic backgrounds can change actual contrast.

## Static exports

**File → Export Selection** uses the current terminal selection, including
scrollback. **Export Visible Screen** captures the viewport. Choose vector
PDF, SVG or PNG at 1× to 4×, with optional window controls and padding.
Selection is captured before the save dialogue. Check the region for private
output before sharing. Partial rows retain their place within the bounding
rectangle. No text outside the selection is shaped for export.

Text is drawn as paths. Colour glyphs and procedural drawing can use embedded
images. No font binary is included. Inline media, complex underline styles,
double-height lines, cursor, glass and Metal effects are outside the export
model. The grid is limited to 1,000 lines, 100,000 cells and 16,000 points
per side. PNG exports are limited to 64 million pixels.

**File → Font Proof Sheet** accepts an installed PostScript font name.
The initial choice is the active terminal font. Both colour schemes appear
side by side. The specimen includes common scripts, marks and programming
symbols, up to eight axes, 32 named styles and 40 optional feature samples.
Sample text may use fallback. A feature label indicates a requested setting,
not proof of substitution.

## Verification

Use an arm64 Release build with the isolated test launcher. The
`--effects-only` suite compares Metal captures for the built-in presets
and a local shader, rejects invalid Metal syntax and checks resizing and
disabling. The `--artwork-only` suite exercises full-screen, Select All
and partial text capture, SVG parsing, PDF creation, PNG resolution and
a variable-font proof sheet.

A single local run on a 480 × 240 point test pane with three lines of text
measured median offscreen completion at 0.3140 ms for the ordinary Metal path
and 0.4776 ms for Soft CRT. Each phase used five warm-up frames and 60
synchronous samples of cached text. These timings exclude presentation and
shader compilation. They do not predict large-window or scrolling performance.

For an interactive pass, switch effects on a scrolling pane and resize it.
Try spring movement with Reduce Motion on and off. Switch between two profiles
using different weights of the same variable face, with animated transitions
enabled on both. Search for a term in a long session, drag the viewport
through the results and verify marker alignment after older rows drop out.
Compare a mixed-script selection in each export format with the original.
