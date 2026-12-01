# Tiling patterns: design notes

`beginTile` / `endTile` (declared in `canvas/printed/canvas/irenderer.d`, implemented by the PDF and SVG
backends; `HTMLDocument : SVGDocument` inherits the SVG one) define a repeating paint cell using the normal
canvas API. Everything drawn between them goes into the cell rather than onto the page, and `endTile` installs
the cell as the current fill.

## Model shared by both backends

- A cell is a size plus the operators or markup of one repetition, in millimetres, y down, origin at the cell's
  top-left corner.
- While a cell is being defined, a colour set with `fillStyle`/`strokeStyle` belongs to the cell: it paints the
  cell's geometry and does not change what the page fills with, nor the page's current colours. A cell may set
  either colour, both, or neither.
- The contour's two colours are the cell's defaults. Geometry inside a cell that carries no colour of its own
  takes the contour's, so a hatch follows the outline it fills; geometry that carries a colour keeps it, since
  its colour is applied later and overrides the default for what follows it. Neither backend decides which
  geometry is which: it only has to make the defaults available (below).
- What the page fills with is separate install state: a plain colour, or an installed pattern. An explicit
  colour, a new page, or a new tile replaces it. A cell that `endTile` rejects — zero size, or nothing drawn
  beyond the priming that `beginTile` emits — leaves it untouched. Both backends have a unittest for this.
- Patterns are content-addressed, deduplicated by size and content, and their identity is document-wide, unlike
  fonts and images which are tracked per page. Because the contour's colours are part of the content, a cell
  painted with two different colour pairs becomes two patterns.
- PDF tracks patterns by index into `_patterns` rather than by name: the names are unique by construction, but
  looking one up by name is a needless scan and a pointer into that array is invalidated by the next append.
- A cell paints with colours, never with another pattern: PDF can only select a pattern colour space when painting
  on the page, so a cell's markup must not reference one either. All four paint methods (`fill`, `stroke`,
  `fillRect`/`strokeRect`, `fillAndStroke`/`fillAndStrokeWinding`) therefore take their colours from the same two
  helpers inside a cell.
- Misuse is asserted (nested tiles, text, images or PDF objects inside a cell, unmatched `endTile`);
  degenerate but legal input degrades quietly by keeping the previous fill. Exceptions stay reserved for
  conditions a caller can act on, such as finalizing a document twice. In `-release` the asserts are gone.

## Where the contour's colours come from

Both backends postpone the choice to paint time and bake the colours into the cell rather than use the PDF
PaintType 2 tint/base-space mechanism: Ghostscript rejects the inline `[/Pattern [/DeviceRGB]] cs` operand and
PDF.js crashes on a bare `/Pattern cs` with no base. Every pattern emitted is therefore PaintType 1 (coloured).

- PDF keeps the cells as they were drawn in `_cellSources`, apart from `_patterns`, so no pattern object is ever
  emitted without colours. The pattern that is really painted is built per (cell, fill colour, stroke colour) by
  prepending `rg` and `RG` to the cell, formatted with the same helper as `outFloat` so that equal tints produce
  an identical stream and deduplicate. The cell's own colour operators, coming later in the stream, simply win
  from where they appear.
- SVG registers the `<pattern>` at paint time with the cell's markup wrapped in `<g fill=".." stroke="..">`
  carrying the contour's colours, which the geometry inherits wherever it carries no colour attribute; `fillAttr`
  and `strokeAttr` decide that per emitted element, and each also switches off the paint it does not use, so
  geometry never picks up the other colour of the group. One `<pattern>` per colour pair, because a `<pattern>`
  cannot vary its colours per referencing shape and `currentColor` inside pattern content does not inherit from
  the referencing element in most renderers. `effectiveFill()` is where that happens.

## PDF specifics

- The cell's operators are collected by parking the page buffer and starting a fresh one; no other writing may
  happen while a cell is open, and the asserts enforce that. A separate tile appender was tried and reverted:
  it puts a branch in the shared low-level emit path, adds about nine lines, and changes no behaviour.
- `beginTile` primes the cell's coordinate system the way `beginPage` primes a page. Pattern dictionaries set
  `/Matrix [k 0 0 k 0 0]` (millimetres to points) because `/BBox`, `/XStep` and `/YStep` are interpreted in the
  pattern's own space and are not scaled by the page's CTM: without it a 10 mm cell draws 10 points wide.
- `/TilingType 1` clips the cell to its bounding box, so hatch lines may be drawn across the whole cell and are
  completed by the neighbouring repetitions, which keeps them crisp at any zoom.
- `_pdfFillStyle`, `_pdfStrokeStyle` and `_isSetDashPattern` cache what has been emitted *into the current
  stream*, so they are flushed both when entering and when leaving a cell; otherwise a cell colour equal to the
  page's current colour would be elided and never appear in the cell.
- Painting with a pattern asserts an opaque non-stroke alpha and invalidates the cached fill, because PDF keeps
  `/ca` in a page-global ExtGState: a semi-transparent shape drawn earlier would otherwise make the tile
  transparent. SVG bakes every cell colour opaque.

## Open questions

- The PDF backend holds no host-side graphics state, so `q`/`Q` cannot bracket a cell the way SVG's `State`
  frame does; the cache flushes above are the manual equivalent (issue #24).
- Whether a cell is worth anything if it may not carry colours at all. Branch `stencil_only_tiling` explores
  that: it asserts a cell's colour setters away, which takes the per-cell colour fields and the coloured-cell
  half of the pattern registration out of both backends (87 insertions, 179 deletions, with the unittests
  adapted rather than dropped), and the example's two-colour checker cell then stops working. Since the default
  rule above already removed the coloured/stencil distinction from the code, what that branch removes on top is
  the ability to colour a cell at all, so it stays an experiment about what the hatching styles must express.

## Checking a change

```
dub test :canvas --arch=x86              # from the repository root
cd examples/simple && dub run --force    # regenerate output.pdf / output.svg / output.html
```

The judge is a person looking at the regenerated tiles. Whole-file hashes are useless here: the same binary
alternates between two hashes from run to run because the embedded font blocks are emitted in associative-array
order (`_fontSVGInfos`, `_fontPDFInfos`). The drawing markup, which is what tiling changes, is stable; compare
sizes, the `Pattern<n>` names and the extracted pattern blocks instead. A refactoring should not change emitted
bytes; if it does, that needs a deliberate justification and an updated test.
