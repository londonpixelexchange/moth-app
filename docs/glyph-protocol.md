# Glyph Protocol

Moth implements [Glyph Protocol](https://github.com/raphamorim/rio/blob/main/specs/glyph-protocol.md)
with the monochrome OpenType `glyf` payload format. The support probe returns
`APC 25a1;s;fmt=glyf ST`. Applications should negotiate support before sending
registrations, queries or clear commands.

Each PTY has its own temporary glossary of up to 1,024 codepoints, U+100000
through U+1003FF. Registrations never replace ordinary text or existing Nerd
Font icons. Full terminal reset clears the glossary.

Simple TrueType contours render in the cell's foreground colour. Registration
supports the protocol's sizing, alignment, padding and one- or two-cell drawing
hints. A two-cell hint overflows only into a following blank cell and does not
change cursor advance, wrapping or text selection. Composite outlines and
hinting bytecode are rejected. Encoded glyphs are limited to 32 KiB after base64
decoding, and each outline to 5,461 points. A session also has a shared decoded
point budget; exhausted registrations report `no_space`.

Queries report system-font and glossary coverage. They are rate limited to 128
per second; queries without a native font resolver return `reason=unknown`.
Grapheme queries are not advertised and return `reason=unsupported`.
Registrations and clears accept `reply=0`, `1` and `2`.

Registrations apply to existing cells as well as new text. Replacing or clearing
an outline invalidates cached rows, including scrollback. Registrations are not
saved to configuration or installed as system fonts.
