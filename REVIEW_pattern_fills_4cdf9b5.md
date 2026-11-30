# Code review: `4cdf9b5` "Implement pattern fills" — actionable items

Scope: commit `4cdf9b5` on branch `tiling` (files: `canvas/printed/canvas/irenderer.d`,
`canvas/printed/canvas/pdfrender.d`, `canvas/printed/canvas/svgrender.d`, `examples/simple/source/app.d`).
Only still-open items are listed: anything settled since the review was deleted rather than annotated. Item
letters are stable — closing one does not renumber the others, so `C3`, `D1.2`, … stay valid references. Line
references have been refreshed against the current `tiling` working tree, but they drift on every edit — treat
them as anchors, not truth.

Upstream reference: [PR #58 "Fix SVG not restoring paint state."](https://github.com/AuburnSounds/printed/pull/58)
(open, 1 commit `dc49fd3`, touches only `svgrender.d`); its paint-state-in-`State` model is what this branch
builds on.

---

## 0. Root cause of the complexity (read this first)

Almost every awkwardness in this change traces back to one decision: **a tile cell reuses the single
append-only output buffer `_bytes`**. `beginTile` parks it and starts a fresh one; `endTile` lifts the
bytes out and restores the page buffer (`pdfrender.d:630-631`, `svgrender.d:159-160`).

Once "which stream am I writing into?" is mutable global state, every piece of *derived* state that
caches "what have I already emitted into this stream" must be invalidated **twice** — on entry and on exit:

| What | Reset on `beginTile` | Reset on `endTile` |
|---|---|---|
| PDF `_pdfFillStyle`, `_pdfStrokeStyle`, `_isSetDashPattern` | `pdfrender.d:649-652` | `pdfrender.d:675-677` |
| SVG paint **and text** state (`State`, `openedNestedGroups` excepted) | one `State` frame pushed, then overwritten with `State.init` (`svgrender.d:163-174`) | that frame popped (`svgrender.d:194-196`) |

SVG already pays that entry/exit cost as a single push/pop; PDF has to hand-write four assignments going in and
three coming out, because it holds no host-side graphics state at all — see the note at its `save`/`restore`
section in `pdfrender.d` (Issue #24) and item D1.1 below.

It also creates two secondary hazards that the code patches around rather than removes:

- `outDelim()` reads `_bytes[$-1]`, which is invalid on an empty buffer — worked around by seeding a
  newline (`pdfrender.d:635-638`).
- Eight `assert(!_inTile)` guards are needed to stop object/xref/page/text/image/finalize writing from
  observing the swap (`pdfrender.d:85, 177, 318, 1619`; `svgrender.d:95, 312, 449, 603`).

**This is the structural debt.** Items in tier D attack it; everything else manages its symptoms.

---

## B. Deduplication (your question: should an AA be used?)

The linear scans are `findOrAddPattern` (`pdfrender.d:816-821`), `stencilSourceIndex` (`pdfrender.d:836-841`),
`patternByName` (`pdfrender.d:845`), SVG `registerPattern` (`svgrender.d:653`). All O(n) per lookup.

Idiomatic D would use an AA, but **the obvious key is unusable**: `TilingCell.width/height` are `float`,
and floats cannot be hashed as AA keys (NaN/−0/+0; differing bit patterns for equal values). The `==`
loops are not sloppiness — they're forced by the current representation.

### B1. Key the dedup on formatted strings, not floats

**Action:** introduce a hashable key built from already-formatted text:

```d
// both backends already format sizes through convertFloatToText()/outFloat()+stripNumber()
struct PatternKey { string widthText; string heightText; string content; }
PatternKey[PatternKey] _patternIndex;   // PDF: -> int index into _patterns; SVG: -> svgId
```

Verify equality semantics stay identical (two cells that `==` today must produce the same key). Add a
unittest asserting that two logically-equal cells with different float bit patterns still dedup to one.

### B2. Replace `patternByName` outright

`patternByName(paintName)` (`pdfrender.d:770`, defined `845`) scans `_patterns` for a name the caller
*just obtained from that same array*. The PDF name is unique by construction
(`format("Pattern%d", _patterns.length + 1)`, `pdfrender.d:828, 892`).

**Action:** have the lookup functions return the `PatternDesc*` (or its index) directly and delete
`patternByName`. In `emitActivePattern`, `findOrAddTintedPattern`/the coloured path already hand back a
pointer; use it for `markAsUsingThisPattern` instead of re-finding it by name.

### B3. Document that dedup is global, unlike fonts/images

Fonts and images are tracked **per page** (`fontUsed`, `imageUsed` in `PageDesc`); patterns are collected
in one document-wide `_patterns` list, so a pattern used on three pages is one object. That's an
improvement over the existing pattern — but it is undocumented and reads as asymmetry later.

**Action:** one sentence in the `<tiling patterns>` header comment stating that pattern identity and object
emission are document-wide while font/image identity is per-page, and why (pattern objects are immutable
and content-addressed).

---

## C. Stencil vs coloured collection asymmetry (your question: agreed)

**Standing cautions — C1 and C2 are applied; keep these properties when touching the stencil paths.**

- Do not merge `_patterns` and `_stencilSources` into one array. The separation is load-bearing and explained at
  `pdfrender.d:805-810`: a stencil must never be emitted as an orphan PaintType 2 pattern that no page references,
  so the source is kept apart from the concrete PaintType 1 variants built at paint time. `StencilSource` itself is
  gone; `_stencilSources` is a plain `TilingCell[]`.
- Both backends now hold an uncoloured cell in one value: PDF keeps `TilingCell` entries in `_stencilSources`, SVG
  keeps `_stencilCell` (`struct StencilCell`, `svgrender.d:501-507`). In SVG an empty `_stencilCell.content` *is*
  the state "no stencil pattern is installed": `patternIsStencil()` (`svgrender.d:511`) and `effectiveFill()`
  (`svgrender.d:633-637`) key off it, and every site that installs a coloured pattern or a plain colour clears the
  whole cell (`117`, `232`, `592`). A site that installs something else without clearing leaves a stale cell that
  reads as an installed stencil.
- "What the page currently fills with" is page-level install state, so `fillStyle()` drops both halves — the
  coloured-pattern reference and the parked cell — only in its `else` branch, i.e. only outside a cell
  (`svgrender.d:111-118`): a colour set inside a cell belongs to that cell, and `endTile` may still abandon it
  (degenerate or empty), in which case the page must keep filling with exactly what it filled with before. Pinned
  by the unittest at `svgrender.d:967-1007`. Whether `st.currentFill`, `_patternFill` and `_stencilCell` should
  become one sum type is the SVG twin of E5.


### C3. SVG: stop round-tripping data through magic colour strings

Stencil geometry is emitted with sentinel colours `__stencil__` / `__stencil_fill__` (`svgrender.d:515, 518`)
and rewritten later by two `.replace()` calls over the serialized markup (`bakeStencilColors`,
`svgrender.d:644-649`). This carries data through text and depends on attribute formatting staying exactly
as emitted.

PDF does this better: it **prepends** tint operators to the stream rather than patching inside it
(`pdfrender.d:875-878`).

**Action (medium effort):** align SVG with PDF — keep the cell content colour-free and wrap it in a group
carrying the tints at registration time, or prepend/append the paint attributes structurally. Minimum
fallback if you don't want to restructure now: funnel both placeholders through one helper so each literal
exists exactly once and the search strings cannot drift from what `fill()`/`stroke()` emit.

---

## D. Structural (largest payoff, largest diff)

### D1. Replace the `_bytes` swap with an explicit tile output range

This is where the tier-0 table's double cache-flushing disappears. Options, roughly increasing effort:

1. **Keep the swap, but centralize it.** One `enterTileStream()` / `leaveTileStream()` pair that does the
   parking, the delimiter seed, and *all* cache invalidation in one place. The two reset sites
   (`pdfrender.d:649-652` + `675-677`) become one each, so they cannot drift out of sync. Low risk, removes
   a real bug class (a future cached field invalidated on entry but forgotten on exit). SVG already has its
   half of this — one `save()`/`restore()` pair around the cell (`svgrender.d:163-174, 194-196`) — so this
   item is now PDF-only.
3. **Separate output range for tiles.** Tiles write into their own appender; `_bytes` is never swapped.
   Removes the need for most of the eight `!_inTile` asserts. Largest change, touches every writer.

Recommendation: do 1+2 now (small, testable), schedule 3 only if tiles grow (e.g. nested tiles, pattern
inside pattern, or image-in-tile support).

### D2. Decide the assert-vs-exception policy

Misuse is asserted (`nested tiles`, `text in tile`, `tile left open` — `pdfrender.d:85, 177, 626`;
`svgrender.d:155, 312, 603`), but degenerate input silently keeps the previous fill
(`pdfrender.d:683-684, 716-717, 823-824`; `svgrender.d:208-209`). In `-release` builds, asserts vanish and
misuse becomes silent wrong output.

The module already has `PDFException` / `SVGException`. **Action:** pick one rule — API misuse throws,
degenerate-but-legal input degrades quietly — and apply it consistently. Document the choice next to the
first guard.

---

## E. Small cleanups (batch these; no behaviour change)

| # | Item | Location | Action |
|---|---|---|---|
| E1 | Duplicated float→PDF-text pipeline: a lambda re-implements `outFloat` (`format("%f")` → `replaceCommaPerDot` → `stripNumber`) | `pdfrender.d:874`; cf. `outFloat`, and SVG `convertFloatToText` (`svgrender.d:755-760`) | Extract `floatToPDFString(float)`; use in `outFloat` **and** the tint baker. Dedup correctness depends on identical formatting, which duplication undermines. |
| E3 | Interface additions not documented for HTML | `irenderer.d:86-100, 160-163` | One line stating `HTMLDocument : SVGDocument` inherits tiling and `fillAndStrokeWinding` verbatim. |
| E4 | Tests assert on serialized bytes (`" rg "`, `"re f"`, `"/Pattern1 scn"`, `"/Tff gs"` within 16 chars, absence of `"PaintType 2"`) | `pdfrender.d:957-1127` | Defensible for a writer, but they pin formatting as well as semantics. Add a header comment saying so, and prefer asserting on one extracted stream rather than scattered offsets. |
| E5 | `_fillStyleIsPattern` plus three parallel "active pattern" fields (`_activePatternName`, `_activePatternIsStencil`, `_activeStencilSource`) encode a sum type as four variables, with a manual bounds check at use (`pdfrender.d:750-751`) | `pdfrender.d:587-595` | Consider one small tagged union/struct for "the active fill". Not urgent; note the defensive bounds check exists only because the index is an `int` rather than a pointer/range. |

---

## Suggested order of work

1. **E3** document the HTML inheritance of tiling — zero risk, pure noise removal.
2. **D1(1)+(2)** centralize stream enter/leave; make `outDelim()` empty-safe.
3. **B1/B2** AA on formatted-string keys; delete `patternByName`.
4. **C3** remove sentinel-colour string patching in SVG.
5. **D2** error-handling policy; then **B3/E1/E4/E5**.

## How to verify each step

```
dub test :canvas --arch=x86              # canvas unittests (DMD, 32-bit per AGENTS.md), run from the repo root
cd examples/simple && dub run --force    # regenerate output.pdf / output.svg / output.html, eyeball the tiles
```

Run both **before and after** each item, and use `--force` for the example so the library is really rebuilt. The
judge is a person looking at the regenerated tiles, not a hash. Whole-file hashes are useless here: the *same*
binary alternates between two different hashes from run to run, because the embedded `@font-face` blocks are
emitted in associative-array order (`_fontSVGInfos.byKeyValue()` at `svgrender.d:678`, `_fontPDFInfos.byKeyValue()`
at `pdfrender.d:1351`) and the AA is keyed on font objects. Only the font blocks move — the drawing markup, which
is what tiling changes, is stable. So: keep the unittests green, regenerate the example, and look at it.

Every item in tiers B, C and E is intended to produce byte-identical output; if a step changes emitted bytes,
that step needs a deliberate justification and an updated test, not a silently relaxed expectation.

## Summary of the three questions you raised

| Question | Verdict |
|---|---|
| Can existing save&restore be used for tiling? | **In SVG yes — and it is now**: `beginTile` pushes a `State` frame, `endTile` pops it (`svgrender.d:163-174, 194-196`). `save()` emits nothing on its own — only `translate`/`scale`/`rotate` open `<g>` — so a bare pair is byte-neutral and cannot shift `<pattern>` dedup keys. **In PDF not yet**: `q`/`Q` carry no host state, so the derived caches are still reset by hand (see the note at `pdfrender.d`'s state stack, Issue #24, and D1.1). |
| Should an AA be used for dedup? | **Yes, but not keyed on floats.** The float `width`/`height` fields are what force the linear scans; key on formatted size strings + content (B1). Independently, `patternByName` is a redundant re-scan and should just go away (B2). |
| Is the stencil/coloured collection asymmetrical? | **Yes.** In PDF it's justified (avoiding orphan PaintType 2 patterns) but was over-wrapped (`StencilSource`, C1 — now collapsed). In SVG it was accidental: three parallel fields whose emptiness also served as the "is a stencil" flag (C2 — now one `_stencilCell`); `patternIsStencil()` still reads that emptiness, so the invariant survives the collapse. Magic-string colour patching is still open (C3), and PDF does that more cleanly by prepending tints. |


