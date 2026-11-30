/**
PDF renderer.

Copyright: Guillaume Piolat 2018.
License:   $(LINK2 http://www.boost.org/LICENSE_1_0.txt, Boost License 1.0)
*/
module printed.canvas.pdfrender;

import core.stdc.string: strlen;
import core.stdc.stdio: snprintf;

import std.string;
import std.conv;
import std.math;
import std.zlib;
import printed.canvas.irenderer;
import printed.canvas.internals;
import printed.font.fontregistry;
import printed.font.opentype;

class PDFException : Exception
{
    public
    {
        @safe pure nothrow this(string message,
                                string file =__FILE__,
                                size_t line = __LINE__,
                                Throwable next = null)
        {
            super(message, file, line, next);
        }
    }
}


final class PDFDocument : IRenderingContext2D
{
    this(float pageWidthMm = 210, float pageHeightMm = 297, RenderOptions options = defaultRenderOptions)
    {
        // Not embedding fonts isn't supported.
        assert(options.embedFonts);

        _pageWidthMm = pageWidthMm;
        _pageHeightMm = pageHeightMm;

        _pageTreeId = _pool.allocateObjectId();
        _extGStateId = _pool.allocateObjectId();

        // header
        output("%PDF-1.4\n");

        // "If a PDF file contains binary data, as most do (see 7.2, "Lexical Conventions"),
        // the header line shall be immediately followed by a comment line containing at least
        // four binary characters—that is, characters whose codes are 128 or greater.
        // This ensures proper behaviour of file transfer applications that inspect data near
        // the beginning of a file to determine whether to treat the file’s contents as text or as binary."
        output("%¥±ë\n");

        // Start the first page
        beginPage();
    }

    override float pageWidth()
    {
        return _pageWidthMm;
    }

    override float pageHeight()
    {
        return _pageHeightMm;
    }

    override void newPage()
    {
        // end the current page, and add one
        endPage();
        beginPage();
    }

    void end()
    {
        if (_finished)
            throw new PDFException("PDFDocument already finalized.");

        assert(!_inTile, "a tile was left open (beginTile without endTile)");
        _finished = true;

        // end the current page
        endPage();

        // Add all deferred object and finalize the PDF output
        finalizeOutput();
    }

    const(ubyte)[] bytes()
    {
        if (!_finished)
            end();
        return _bytes;
    }

    // <Graphics operations>

    // Text drawing

    override void fontFace(string face)
    {
        _fontFace = face;
    }

    override void fontSize(float size)
    {
        _fontSize = convertPointsToMillimeters(size);
    }

    override void textAlign(TextAlign alignment)
    {
        _textAlign = alignment;
    }

    override void textBaseline(TextBaseline baseline)
    {
        _textBaseline = baseline;
    }

    override void fontWeight(FontWeight weight)
    {
        _fontWeight = weight;
    }

    override void fontStyle(FontStyle style)
    {
        _fontStyle = style;
    }

    override TextMetrics measureText(const(char)[] text)
    {
        string fontPDFName;
        object_id fontObjectId;
        OpenTypeFont font;
        getFont(_fontFace, _fontWeight, _fontStyle, fontPDFName, fontObjectId, font);
        OpenTypeTextMetrics otMetrics = font.measureText(text);
        TextMetrics metrics;

        float scale = _fontSize * font.invUPM(); // convert from glyph to millimeters
        float baseline = font.getBaselineOffset(cast(FontBaseline)_textBaseline) * scale;
        
        // TODO: extent or advance? keep in sync with fillText
        float horzAdvance = otMetrics.horzAdvance * scale; 
        float horzOffset = 0;
        final switch(_textAlign) with (TextAlign)
        {
            case start:
            case left:
                break;
            case end:
            case right:
                horzOffset -= horzAdvance;
                break;
            case center:
                horzOffset -= horzAdvance * 0.5f;
        }

        metrics.width                  = otMetrics.horzAdvance * scale; // convert to millimeters
        metrics.actualBoundingBoxLeft  = -horzOffset + otMetrics.xmin * scale;
        metrics.actualBoundingBoxRight = -horzOffset + otMetrics.xmax * scale;
        metrics.actualBoundingBoxWidth = (otMetrics.xmax - otMetrics.xmin) * scale;
        metrics.fontBoundingBoxAscent  = -baseline + font.ascent() * scale;
        metrics.fontBoundingBoxDescent = -baseline - font.descent() * scale;
        metrics.fontBoundingBoxHeight  = (font.ascent() - font.descent()) * scale;
        metrics.lineGap                = font.lineGap() * scale;
        return metrics;
    }

    override void fillText(const(char)[] text, float x, float y)
    {
        assert(!_inTile, "cannot draw text while defining a tile (beginTile/endTile)");
        string fontPDFName;
        object_id fontObjectId;

        OpenTypeFont font;
        getFont(_fontFace, _fontWeight, _fontStyle, fontPDFName, fontObjectId, font);

        // We need a baseline offset in millimeters
        float textBaselineInGlyphUnits = font.getBaselineOffset(cast(FontBaseline)_textBaseline);
        float textBaselineInMm = _fontSize * textBaselineInGlyphUnits * font.invUPM();
        y += textBaselineInMm;

        // Get width aka horizontal advance
        OpenTypeTextMetrics otMetrics = font.measureText(text);
        // TODO: extent or advance? keep in sync with measureText
        //       and check vs normal HTML
        float horzAdvanceMm = _fontSize * otMetrics.horzAdvance * font.invUPM();
        final switch(_textAlign) with (TextAlign)
        {
            case start: // TODO bidir text
            case left:
                break;
            case end:
            case right:
                x -= horzAdvanceMm;
                break;
            case center:
                x -= horzAdvanceMm * 0.5f;
        }

        // Mark the current page as using this font
        currentPage.markAsUsingThisFont(fontPDFName, fontObjectId);

        // save CTM
        outDelim();
        output('q');

        // Note: text has to be flipped vertically since we have flipped PDF coordinates vertically
        scale(1, -1);

        // begin text object
        outDelim();
        output("BT");

            outName(fontPDFName);
            outFloat(_fontSize);
            output(" Tf");

            outFloat(x);
            outFloat(-y); // inverted else text is not positionned rightly
            output(" Td");

            outStringForDisplay(text);
            output(" Tj");

        // end text object
        outDelim();
        output("ET");

        // restore CTM
        outDelim();
        output('Q');
    }

    // State stack
    //
    // PDF `save`/`restore` bracket only the *device* graphics state (`q`/`Q`): this class keeps no host-side
    // copy of fill/stroke/line-width/dash, so the "what have I already emitted into this stream" caches
    // (_pdfFillStyle, _pdfStrokeStyle, _isSetDashPattern, declared further down) belong to no stack and
    // `restore()` cannot reinstate them. That is the dash-pattern bug of Issue #24
    // (https://github.com/AuburnSounds/printed/issues/24), also flagged on `save()` in irenderer.d.
    // The SVG backend is the model to converge on: its `State` struct holds fill/stroke/line-width/dash plus
    // the count of opened `<g>` groups, and a tiling cell is just one frame of that stack — pushed by
    // `beginTile`, popped by `endTile` (see svgrender.d). Giving PDF the same stack would fix Issue #24 as a
    // side effect and reduce beginTile/endTile here to the same shape: push, reset the caches, draw, pop.

    override void save()
    {
        outDelim();
        output('q');
    }

    override void restore()
    {
        outDelim();
        output('Q');
    }

    // Transformations
    override void scale(float x, float y)
    {
        if (x == 1 && y == 1) return;
        transform(x, 0,
                  0, y,
                  0, 0);
    }

    override void translate(float dx, float dy)
    {
        if (dx == 0 && dy == 0) return;
        transform(1, 0,
                  0, 1,
                  dx, dy);
    }

    override void rotate(float angle)
    {
        if (angle == 0) return;
        float cosi = cos(angle);
        float sine = sin(angle);
        transform(cosi, sine,
                  -sine, cosi,
                  0, 0);
    }

    /// Multiply current transformation matrix by:
    /// [a b 0
    ///  c d 0
    ///  e f 1]
    void transform(float a, float b, float c, float d, float e, float f)
    {
        outFloat(a);
        outFloat(b);
        outFloat(c);
        outFloat(d);
        outFloat(e);
        outFloat(f);
        output(" cm");
    }

    // Images

    override void drawImage(Image image, float x, float y)
    {
        float widthMm = image.printWidth;
        float heightMm = image.printHeight;
        drawImage(image, x, y, widthMm, heightMm);
    }

    override void drawImage(Image image, float x, float y, float width, float height)
    {
        assert(!_inTile, "cannot draw an image while defining a tile (beginTile/endTile)");
        string imageName;
        object_id id;
        getImage(image, imageName, id);

        // save CTM
        outDelim();
        output('q');

        translate(x, y + height);

        // Note: image has to be flipped vertically, since PDF is bottom to up
        scale(width, -height);

        // Set opacity to 100%, fillStyle should not influence image alpha.
        setNonStrokeAlpha(255);

        outName(imageName);
        output(" Do");

        // restore CTM
        outDelim();
        output('Q');

        // Mark the current page as using this image
        currentPage.markAsUsingThisImage(imageName, id);
    }

    // Color selection

    override void fillStyle(Brush brush)
    {
        _fillStyle = brush;
        if (_inTile)
            _tileSetColor = true; // Explicit colour inside a tile -> coloured cell instead of stencil
        if (_fillStyleIsPattern || _fillStyle != _pdfFillStyle)
        {
            ubyte[4] c = brush.toRGBAColor();
            outFloat(c[0] / 255.0f);
            outFloat(c[1] / 255.0f);
            outFloat(c[2] / 255.0f);
            output(" rg");
            setNonStrokeAlpha(c[3]);
            _pdfFillStyle = brush;
            _fillStyleIsPattern = false;
            _activePatternName = null; // An explicit fill colour supersedes any active tiling pattern
            _activePatternIsStencil = false;
            _activeStencilSource = -1;
        }
    }

    override void fillStyle(const(char)[] color)
    {
        fillStyle(brush(color));
    }

    override void strokeStyle(Brush brush)
    {
        _strokeStyle = brush;
        if (_inTile)
            _tileSetColor = true; // Explicit colour inside a tile -> coloured cell instead of stencil
        if (_strokeStyle != _pdfStrokeStyle)
        {
            ubyte[4] c = brush.toRGBAColor();
            outFloat(c[0] / 255.0f);
            outFloat(c[1] / 255.0f);
            outFloat(c[2] / 255.0f);
            output(" RG");
            setStrokeAlpha(c[3]);
            _pdfStrokeStyle = brush;
        }
    }

    override void strokeStyle(const(char)[] color)
    {
        strokeStyle(brush(color));
    }

    override void setLineDash(float[] segments = [])
    {
        if (isValidLineDashPattern(segments))
        {
            auto normSegments = normalizeLineDashPattern(segments);
            if (normSegments != _dashSegments)
            {
                _dashSegments = normalizeLineDashPattern(segments);
                _isSetDashPattern = false;
            }
        }
    }

    override float[] getLineDash()
    {
        return _dashSegments.dup;
    }

    override void lineDashOffset(float offset)
    {
        if (offset != _dashOffset && -float.infinity < offset && offset < float.infinity)
        {
            _dashOffset = offset;
            _isSetDashPattern = false;
        }
    }

    override float lineDashOffset()
    {
        return _dashOffset;
    }

    // Basic shapes
    // UB if you are into a path.

    override void fillRect(float x, float y, float width, float height)
    {
        outFloat(x);
        outFloat(y);
        outFloat(width);
        outFloat(height);
        output(" re");
        fill();
    }

    override void strokeRect(float x, float y, float width, float height)
    {
        setDashPattern();
        outDelim();
        outFloat(x);
        outFloat(y);
        outFloat(width);
        outFloat(height);
        output(" re");
        stroke();
    }

    // Path construction

    override void beginPath(float x, float y)
    {
        setDashPattern();
        outDelim();
        outFloat(x);
        outFloat(y);
        output(" m");
    }

    override void lineTo(float x, float y)
    {
        outFloat(x);
        outFloat(y);
        output(" l");
    }

    // line parameters

    override void lineWidth(float width)
    {
        outFloat(width);
        output(" w");
    }

    // Path painting operators

    override void fill()
    {
        emitActivePattern();
        outDelim();
        output("f");
    }

    override void stroke()
    {
        outDelim();
        output("S");
    }

    override void fillAndStroke()
    {
        emitActivePattern();
        outDelim();
        output("B");
    }

    override void fillAndStrokeWinding()
    {
        emitActivePattern();
        outDelim();
        output("B*");
    }

    override void closePath()
    {
        outDelim();
        output(" h");
    }

    // </Graphics operations>

private:

    bool _finished = false;

    // Current font size
    float _fontSize = convertPointsToMillimeters(11.0f);

    // Current font face
    string _fontFace = "Helvetica";

    // Current font weight
    FontWeight _fontWeight = FontWeight.normal;

    // Current font style
    FontStyle _fontStyle = FontStyle.normal;

    // Current font baseline
    TextBaseline _textBaseline = TextBaseline.alphabetic;

    // Current text alignment
    TextAlign _textAlign = TextAlign.start;

    // <alpha support>

    object_id _extGStateId;

    /// Whether this opacity value is used at all in the document (stroke operations).
    bool[256] _strokeAlpha;

    /// Whether this opacity value is used at all in the document (non-stroke operations).
    bool[256] _nonStrokeAlpha;

    bool _isSetDashPattern;

    float[] _dashSegments = [];

    float _dashOffset = 0f;

    void setStrokeAlpha(ubyte alpha)
    {
        _strokeAlpha[alpha] = true;
        char[3] gsName;
        makeStrokeAlphaName(alpha, gsName);
        outName(gsName[]);
        output(" gs");
    }

    void setNonStrokeAlpha(ubyte alpha)
    {
        _nonStrokeAlpha[alpha] = true;
        char[3] gsName;
        makeNonStrokeAlphaName(alpha, gsName);
        outName(gsName[]);
        output(" gs");
    }

    void setDashPattern()
    {
        if (_isSetDashPattern)
            return; // already emitted to PDF; do nothing

        // Note: no `outDelim()` here since [ is a delimiter char,
        // see PDF PDF 32000-1:2008 section 7.2.2
        output(format!"[%-(%f %)] %f d"(_dashSegments, _dashOffset));
        _isSetDashPattern = true;
    }

    // </alpha support>

    // <tiling patterns>

    bool _fillStyleIsPattern;

    // The pattern that the next painted shape should fill with, resolved at paint time so a stencil's hatch colour
    // is taken from the contour's current colour rather than from whatever was current when endTile ran. For a
    // coloured cell _activePatternName identifies the registered PaintType 1 pattern; for a stencil cell
    // _activeStencilSource indexes the uncoloured source whose PaintType 1 tinted variant is built at paint time.
    string _activePatternName;
    bool _activePatternIsStencil;
    int _activeStencilSource = -1;

    // The page content buffer parked while a tile cell is being defined (see beginTile/endTile), plus the
    // tile's dimensions.
    ubyte[] _parkedBytes;
    float _tileWidthMm, _tileHeightMm;
    bool _inTile;

    // Intent flag for the tile being defined: set by fillStyle/strokeStyle while _inTile. endTile
    // classifies the cell from this flag (coloured when true, stencil when false).
    bool _tileSetColor;

    /**
    Begin defining a tiling pattern by drawing it with the canvas API.

    How it works: PDFDocument writes every operator into one append-only buffer (`_bytes`). A tile is just a
    run of such operators that must end up in the pattern's stream instead of the page's, and its length is
    only known once we are done drawing it. So `beginTile` parks the page buffer and starts a fresh empty
    one; every output()/outFloat()/outDelim() keeps appending to `_bytes` as usual, but that now *is* the tile.
    `endTile` lifts those bytes out and restores the parked page buffer. Because no object/dictionary/xref
    writing happens while a tile is open (guarded by asserts), nothing else observes the swap.

    The tile stream starts from a fresh PDF graphics state, so its coordinate system is primed to match the
    canvas convention (millimeters, y-down, origin at top-left) exactly like beginPage() does for the page.
    Params:
        widthMm = Cell width in millimeters.
        heightMm = Cell height in millimeters.
    */
    public override void beginTile(float widthMm, float heightMm)
    {
        assert(_pageDescriptions.length > 0, "beginTile called outside of a page");
        assert(!_inTile, "nested tiles are not supported");
        _inTile = true;

        // Park the page buffer and start a fresh one for the tile.
        _parkedBytes = _bytes;
        _bytes = null;
        _tileWidthMm = widthMm;
        _tileHeightMm = heightMm;

        // Match the canvas coordinate convention inside the tile (see beginPage for the same flip on a page).
        transform(1, 0, 0, -1, 0, heightMm);

        // The style/dash caches record what was already emitted into the *page* stream. This new tile stream
        // is empty, so those cached operators are not present in it: reset the caches so the tile re-emits
        // whatever colour or dash pattern it actually uses (otherwise a colour equal to the page's current one
        // would be elided and never appear in the tile at all). With a host-side graphics-state stack — see the
        // note at the `save`/`restore` section — one frame pushed here and popped by endTile would replace
        // this pair of resets.
        _pdfFillStyle = Brush.init;
        _pdfStrokeStyle = Brush.init;
        _fillStyleIsPattern = false;
        _isSetDashPattern = false;
        _tileSetColor = false; // until a style setter runs inside this tile, it is a stencil cell
    }

    /**
    Finish the tile started by beginTile and install it as the current fill pattern.
    Whether the pattern keeps its own colours (PaintType 1) or acts as a mask tinted with the contour colour
    (stencil) is decided by _tileSetColor: true when any explicit fill/stroke colour was set between beginTile
    and endTile, false otherwise.
    */
    public override void endTile()
    {
        assert(_inTile, "endTile called without a matching beginTile");

        // Lift the tile content out of _bytes and restore the parked page buffer. The tile bytes never enter
        // the page stream; they become the pattern's content stream instead.
        ubyte[] tileContent = _bytes;
        _bytes = _parkedBytes;
        _parkedBytes = null;
        _inTile = false;

        // Reset the caches again: everything cached just now was emitted into the *tile* stream, which is
        // gone, so subsequent page drawing must re-emit its own colour/dash operators.
        _pdfFillStyle = Brush.init;
        _pdfStrokeStyle = Brush.init;
        _isSetDashPattern = false;

        TilingCell cell;
        cell.width = _tileWidthMm;
        cell.height = _tileHeightMm;
        cell.content = cast(string) tileContent;
        if (cell.width <= 0 || cell.height <= 0)
            return; // degenerate cell: keep the current fill style rather than install a broken pattern

        installPattern(cell, !_tileSetColor);
    }

    /// Register `cell` as a pattern (deduplicated) and make it the pattern the next painted shape fills with.
    /// Used by endTile. Assumes a non-degenerate cell.
    /// The actual colour-space selection / tint operands are deferred to paint time (see emitActivePattern), so a
    /// stencil pattern takes the contour's current fill and stroke colours rather than the colours that happened
    /// to be current when endTile was called.
    /// Params:
    ///     isStencil = true when the cell carries no colours of its own and takes the contour's two colours at
    ///                 paint time; false bakes the cell's own colours into a PaintType 1 pattern.
    void installPattern(TilingCell cell, bool isStencil)
    {
        // A coloured (PaintType 1) cell carries its own colours and is registered as a writable pattern directly.
        // A stencil cell carries no colours of its own: it is kept only as a "source" so its geometry can be reused,
        // and the concrete PaintType 1 pattern (with the contour colour baked in) is created at paint time by
        // emitActivePattern. This sidesteps the PaintType 2 tint/base-space mechanism that viewers disagree about
        // (Ghostscript rejects the inline "[/Pattern [/DeviceRGB]] cs" array operand; PDF.js crashes on a bare
        // "/Pattern cs" with no base). Baking the colour into the cell as PaintType 1 works everywhere and matches
        // what the SVG backend does.
        if (!isStencil)
        {
            PatternDesc* pattern = findOrAddPattern(cell);
            if (pattern is null)
                return;
            _activePatternName = pattern.pdfName;
            _activePatternIsStencil = false;
        }
        else
        {
            if (cell.content.length == 0)
                return; // an empty cell would paint nothing at all
            int src = stencilSourceIndex(cell);
            if (src < 0)
            {
                _stencilSources ~= cell;
                src = cast(int)_stencilSources.length - 1;
            }
            _activeStencilSource = src;
            _activePatternIsStencil = true;
        }

        // Remember the active pattern to apply on the next painted shape; emit nothing yet. The concrete pattern
        // that gets painted (with the right colour baked in for a stencil) is resolved at paint time.
        _fillStyleIsPattern = true;
        _pdfFillStyle = Brush.init;
    }

    /// Emit the colour-space selection and (for a stencil) the tint operands for the active tiling pattern, baked
    /// from the contour's current fill colour (filled cell geometry, `rg`) and stroke colour (`RG`). Called right
    /// before each painted shape so the stencil follows the contour, not endTile. No-op when no pattern is active.
    void emitActivePattern()
    {
        if (!_fillStyleIsPattern)
            return;

        // Resolve which concrete pattern to paint: a coloured cell paints as-is (PaintType 1); a stencil cell is
        // baked with the contour's current fill *and* stroke colours into a PaintType 1 variant, so the hatch
        // follows the outline without relying on the PaintType 2 tint/base-space mechanism viewers disagree about.
        string paintName;
        if (_activePatternIsStencil)
        {
            if (_activeStencilSource < 0 || _activeStencilSource >= cast(int)_stencilSources.length)
                return; // no stencil source to paint from
            // Bake the contour's two colours into the cell: filled geometry paints with the current fill
            // colour (rg), stroked geometry with the current stroke colour (RG).
            ubyte[4] fillTint = _fillStyle.toRGBAColor();
            ubyte[4] strokeTint = _strokeStyle.toRGBAColor();
            PatternDesc* tinted = findOrAddTintedPattern(_activeStencilSource, fillTint, strokeTint);
            if (tinted is null)
                return; // no cell to paint
            paintName = tinted.pdfName;
        }
        else
        {
            if (_activePatternName.length == 0)
                return;
            paintName = _activePatternName;
        }

        // Register the concrete pattern on this page's resources now that it is known, so the "/paintName scn"
        // reference below resolves.
        PatternDesc* used = patternByName(paintName);
        if (used !is null)
            currentPage.markAsUsingThisPattern(used.pdfName, used.id);

        // Select the pattern colour space by name and reference the (coloured) pattern.
        outDelim();
        output("/Pattern cs");
        outName(paintName);
        output(" scn");

        // The cell paints with the colours baked into its own content stream, which never carry an alpha
        // operator. Assert an opaque non-stroke alpha so a coloured tile does not inherit the page's current /ca
        // (e.g. left over from a semi-transparent shape drawn earlier), matching SVG which bakes each colour opaque.
        setNonStrokeAlpha(255);

        // A pattern space has been (re)selected: any cached fill colour must be re-emitted later.
        _pdfFillStyle = Brush.init;
    }

    /// A cell of a repeating (tiling) paint, for hatching and raster fills.
    struct TilingCell
    {
        /// Size of one repetition of the pattern, in millimeters.
        float width, height;
        /// Drawing commands of a single cell, expressed in the cell's own coordinate system:
        /// (0,0) is the top-left corner of the cell, y increases downwards, units are millimeters.
        string content;
    }

    struct PatternDesc
    {
        object_id id;         // the pattern object id (dictionary + content stream in one object)
        string pdfName;       // name used in content streams and page resources, e.g. "Pattern1"
        TilingCell cell;      // the (normalized, coloured) cell this pattern paints with
        int stencilSource;    // index into _stencilSources if this is a baked tint of that source; -1 if natively coloured
    }

    /// A stencil source is just an uncoloured `TilingCell`: it is never written as a pattern object by itself — at
    /// paint time its geometry and content are reused to build PaintType 1 (coloured) variants with the contour's
    /// colours baked in (see findOrAddTintedPattern). Keeping the sources in their own array, apart from
    /// `_patterns`, is what avoids emitting orphan PaintType 2 patterns that no page references.
    PatternDesc[] _patterns;
    TilingCell[] _stencilSources;

    /// Find an existing pattern identical to `cell`, or create a new one. Only natively coloured (PaintType 1)
    /// cells are registered here: a stencil cell is kept apart as a source and turned into a PaintType 1 variant
    /// at paint time by findOrAddTintedPattern, so it can never be looked up or emitted as an orphan pattern.
    /// Returns: pointer into `_patterns`, or null if `cell` has no content.
    PatternDesc* findOrAddPattern(TilingCell cell)
    {
        foreach(ref p; _patterns)
            if (p.stencilSource == -1 && p.cell.width == cell.width && p.cell.height == cell.height
                && p.cell.content == cell.content)
                return &p;

        if (cell.content.length == 0)
            return null; // an empty pattern would paint nothing at all

        PatternDesc p;
        p.id = _pool.allocateObjectId();
        p.pdfName = format("Pattern%d", _patterns.length + 1);
        p.cell = cell;
        p.stencilSource = -1; // natively coloured cell, not derived from a stencil source
        _patterns ~= p;
        return &_patterns[$-1];
    }

    /// Index of an existing stencil source identical to `cell`, or -1 if there is none.
    int stencilSourceIndex(TilingCell cell)
    {
        foreach(ref s; _stencilSources)
            if (s.width == cell.width && s.height == cell.height && s.content == cell.content)
                return cast(int)(&s - &_stencilSources[0]);
        return -1;
    }

    /// Look up a registered pattern by its PDF name. Returns: pointer into `_patterns`, or null if absent.
    PatternDesc* patternByName(string name)
    {
        foreach(ref p; _patterns)
            if (p.pdfName == name)
                return &p;
        return null;
    }

    /**
    Find or create a PaintType 1 (coloured) variant of the stencil source at `srcIndex`, with the contour's
    colours baked into its cell content. The source carries no colours, so we prepend both colour operators:
    "<r> <g> <b> rg" for filled geometry (e.g. checkerboard squares) and "<r> <g> <b> RG" for stroked geometry
    (e.g. hatch lines). A pattern's content stream starts from the default graphics state where fill resolves
    to rg and stroke to RG, so each kind of geometry paints its own tint — which every PDF viewer supports
    (unlike the PaintType 2 tint/base-space mechanism). Deduplicated per (source, fillTint, strokeTint) so
    repeated shapes with the same outline colours reuse one pattern object.
    */
    PatternDesc* findOrAddTintedPattern(int srcIndex, ubyte[4] fillTint, ubyte[4] strokeTint)
    {
        if (srcIndex < 0 || srcIndex >= cast(int)_stencilSources.length)
            return null;
        ref TilingCell src = _stencilSources[srcIndex];
        if (src.content.length == 0)
            return null;

        // The baked cell: "<fr> <fg> <fb> rg <sr> <sg> <sb> RG" then the original stencil content. Formatted
        // exactly like outFloat() (format("%f"), comma->dot, stripNumber) so identical tints dedup to an
        // identical stream string.
        import std.format : format;
        auto numText = (float f) { char[] s = format("%f", f).dup; replaceCommaPerDot(s); return stripNumber(s).idup; };
        string tintedContent = format("%s %s %s rg %s %s %s RG ",
            numText(fillTint[0] / 255.0f), numText(fillTint[1] / 255.0f), numText(fillTint[2] / 255.0f),
            numText(strokeTint[0] / 255.0f), numText(strokeTint[1] / 255.0f), numText(strokeTint[2] / 255.0f))
            ~ src.content;

        // Reuse a previously baked variant of this same source+tint if present.
        foreach(ref p; _patterns)
            if (p.stencilSource == srcIndex && p.cell.content == tintedContent)
                return &p;

        TilingCell tc;
        tc.width = src.width;
        tc.height = src.height;
        tc.content = tintedContent;

        PatternDesc p;
        p.id = _pool.allocateObjectId();
        p.pdfName = format("Pattern%d", _patterns.length + 1);
        p.cell = tc;
        p.stencilSource = srcIndex;
        _patterns ~= p;
        return &_patterns[$-1];
    }

    /// Emit the pattern objects. Must happen after all pages have been written (their resources reference
    /// the patterns) but before the xref table is generated.
    void writePatternObjects()
    {
        foreach(ref p; _patterns)
        {
            // The canvas convention is millimetres with y increasing downwards, but a PDF tiling pattern's
            // /BBox, /XStep and /YStep are interpreted in the pattern's own coordinate system, which is NOT
            // scaled by the page's mm->pt CTM. Without a /Matrix a cell requested as 10mm would be drawn 10
            // points wide (~3.5mm), i.e. too small. So we scale the pattern space into user (point) space with
            // /Matrix = [k 0 0 k 0 0] where k converts millimetres to points; then BBox/XStep/YStep can stay in
            // millimetres and the cell comes out the intended physical size, matching the SVG/HTML backends.
            const float k = kMillimetersToPoints;

            // The cell content is written in that same (y-down, millimetre) pattern space, primed by beginTile,
            // so it lines up with the /Matrix-scaled cell. Every registered pattern is PaintType 1 (coloured): a
            // natively coloured cell already carries its colours, and a stencil cell had the contour's fill and
            // stroke colours baked into its stream as leading "r g b rg" / "r g b RG" operators when its tinted
            // variant was built, so filled geometry paints the fill tint and stroked geometry the stroke tint.
            // No PaintType 2 tint/base-space handling is needed here.
            const(char)[] stream = p.cell.content;

            // One single object holds both the pattern dictionary and its content stream: in a PDF a stream
            // must directly follow the dictionary that describes it (with /Length), so the dictionary cannot
            // be written as a separate object.
            beginObject(p.id);
                outBeginDict();
                    outName("Type"); outName("Pattern");
                    outName("PatternType"); outInteger(1); // tiling pattern
                    outName("PaintType"); outInteger(1);   // coloured: the cell paints with its own baked colours
                    // TilingType 1 = "cell spacing constant, no overlap": the cell content is clipped to the
                    // BBox, so hatch lines may be drawn across the whole cell and are completed by the
                    // neighbouring repetitions. This keeps them crisp (no antialiasing) at any zoom level.
                    outName("TilingType"); outInteger(1);
                    // Map pattern space (millimetres) into user space (points) so the cell is physically mm-sized.
                    outName("Matrix");
                        outBeginArray();
                            outFloat(k); outFloat(0);
                            outFloat(0); outFloat(k);
                            outFloat(0); outFloat(0);
                        outEndArray();
                    outName("BBox");
                        outBeginArray();
                            outFloat(0); outFloat(0);
                            outFloat(p.cell.width); outFloat(p.cell.height);
                        outEndArray();
                    outName("XStep"); outFloat(p.cell.width);
                    outName("YStep"); outFloat(p.cell.height);
                    outName("Length"); outInteger(cast(int) stream.length);
                outEndDict();
                // The cell content as an uncompressed stream: it is short, and readable output helps debugging.
                outBeginStream();
                    outputBytes(cast(const(ubyte)[]) stream);
                outEndStream();
            endObject();
        }
    }

    unittest
    {
        // A tile defined with the canvas API must: (1) not leak its operators into the page stream,
        // (2) keep the page's own drawing intact around it, and (3) emit a colour operator inside the
        // pattern even when that colour equals the page's current one (the enter-cache-flush requirement).
        auto doc = new PDFDocument(100, 100);
        doc.beginPage();

        // Page currently fills with red. If the caches were not flushed on tile entry, a red tile fill
        // would be elided and never appear in the pattern stream.
        doc.fillStyle(brush(255, 0, 0));
        doc.fillRect(0, 0, 10, 10);

        doc.beginTile(4, 4);
        doc.fillStyle(brush(255, 0, 0)); // same colour as the page -> must still be re-emitted in the tile
        doc.fillRect(0, 0, 2, 2);        // top-left square of a checkerboard cell
        doc.endTile();

        // Paint a shape with the (coloured) pattern so its colour-space selection is emitted at paint time.
        doc.beginPath(20, 20);
        doc.lineTo(35, 20);
        doc.lineTo(35, 35);
        doc.closePath();
        doc.fillAndStrokeWinding();

        // Drawing after the tile resumes on the page (blue), and its operator must be present.
        doc.fillStyle(brush(0, 0, 255));
        doc.fillRect(40, 40, 10, 10);
        doc.endPage();

        string pdf = cast(string) doc.bytes;

        // The pattern dictionary + install operator are present (emitted when the shape was painted).
        assert(pdf.indexOf("PatternType") >= 0);
        assert(pdf.indexOf("/Pattern cs") >= 0);
        assert(pdf.indexOf("/Pattern1 scn") >= 0);
        // BBox/XStep/YStep match the requested cell size.
        assert(pdf.indexOf("[0 0 4 4]") >= 0);
        // A /Matrix scaling millimetres into points must be present, otherwise the cell would render at the
        // wrong physical size (10 units = 10 points ~ 3.5mm instead of 10mm), diverging from SVG/HTML output.
        assert(pdf.indexOf("Matrix[2.83465 0 0 2.83465 0 0]") >= 0);

        // The tile's red fill and the page's blue fill both appear as distinct colour operators: proof that
        // neither buffer leaked into the other and that the enter/exit cache resets forced re-emission.
        assert(pdf.indexOf("1 0 0 rg") >= 0); // red (page AND tile each emit it, dedup is per-buffer)
        assert(pdf.indexOf("0 0 1 rg") >= 0); // blue (page, after the tile)

        // The page must not have been corrupted by the swap: it still ends with the trailer/xref.
        assert(pdf.indexOf("%%EOF") >= 0);
    }

    unittest
    {
        // A stencil tiling cell (no colour of its own) is painted by baking the contour's two colours into a
        // PaintType 1 variant and selecting it with the name form "/Pattern cs /Name scn". This avoids the PaintType
        // 2 tint/base-space mechanism that viewers disagree about: Ghostscript rejects the inline "[/Pattern
        // [/DeviceRGB]] cs" array operand, while PDF.js crashes on a bare "/Pattern cs" with no base. Baking the
        // colour into the cell (as SVG does) works everywhere and makes the hatch follow the outline's colour.
        auto doc = new PDFDocument(100, 100);
        doc.beginPage();

        doc.strokeStyle(brush(0, 0, 255)); // blue contour -> the baked hatch colour source
        doc.beginTile(4, 4);
        doc.lineWidth(0.5f);
        doc.beginPath(0, 0);
        doc.lineTo(4, 4);
        doc.stroke();
        doc.endTile(); // no colour set inside the tile -> auto-detected as a stencil cell

        // Build and paint the contour; the pattern is applied at this point using the current fill/stroke colours.
        doc.beginPath(10, 10);
        doc.lineTo(40, 10);
        doc.lineTo(40, 40);
        doc.closePath();
        doc.fillAndStrokeWinding(); // would paint the pattern; only the emitted operators matter here
        doc.endPage();

        string pdf = cast(string) doc.bytes;

        // The cell content is baked with the contour's colours: a fill tint (rg) and a stroke tint (RG), so
        // filled geometry paints in the contour's fill colour just as stroked hatch lines paint in its stroke
        // colour. Baking turns the stencil into a coloured (PaintType 1) pattern, which every viewer supports.
        ptrdiff_t rgT = pdf.indexOf(" rg ");
        assert(rgT >= 0 && pdf.indexOf(" RG ", rgT) > rgT, "stencil cell did not get both contour colours baked in as DeviceRGB");

        // The page selects the pattern with the universally-accepted name form, NOT the array form Ghostscript
        // rejects, and references a PaintType 1 (coloured) pattern.
        assert(pdf.indexOf("[/Pattern [/DeviceRGB]]") < 0, "must not emit the array colour-space operand on cs");
        ptrdiff_t csPos = pdf.indexOf("/Pattern cs");
        assert(csPos >= 0, "pattern colour space was not selected by name at paint time");
        ptrdiff_t scnPos = csPos + pdf[csPos .. $].indexOf("scn");
        assert(scnPos >= 0 && csPos < scnPos, "the pattern name must be referenced by scn after the colour space");
        // Exactly one PaintType value appears in each pattern object; none of them may be a stencil (PaintType 2).
        assert(pdf.indexOf("PaintType 2") < 0, "a stencil cell must not be emitted as PaintType 2");
        assert(pdf.indexOf("PaintType 1") >= 0, "the baked hatch must be emitted as PaintType 1");
    }

    unittest
    {
        // A stencil cell built from FILLED geometry (checkerboard via fillRect, like PIAS d_2x2raster) carries
        // no colour operator of its own: without a baked rg tint it would paint with the default initial fill
        // colour (black). The contour's fill colour must reach the filled squares through the leading "rg"
        // operator, while stroked geometry in the same cell would take the "RG" tint.
        auto doc = new PDFDocument(100, 100);
        doc.beginPage();

        doc.fillStyle(brush(0, 0, 255));   // blue contour: source of the fill tint
        doc.strokeStyle(brush(0, 0, 255)); // and of the stroke tint
        doc.beginTile(4, 4);
        doc.fillRect(0, 0, 2, 2);          // two checker squares, no colour set inside -> stencil
        doc.fillRect(2, 2, 4, 4);
        doc.endTile();

        doc.beginPath(10, 10);
        doc.lineTo(40, 10);
        doc.lineTo(40, 40);
        doc.closePath();
        doc.fillAndStrokeWinding(); // paints the pattern; bake happens here, at paint time
        doc.endPage();

        string pdf = cast(string) doc.bytes;

        // The filled squares paint blue: the baked cell starts with a non-stroke (rg) tint — the contour's
        // fill colour — before beginTile's coordinate priming and the re/f geometry. Without the rg tint the
        // checkerboard rendered black (the default initial fill colour of the pattern's fresh graphics state).
        ptrdiff_t bakedRg = pdf.indexOf(" rg ");
        assert(bakedRg >= 0, "filled stencil cell did not get a contour fill colour baked in");
        ptrdiff_t rePos = pdf.indexOf("re f", bakedRg);
        assert(rePos > bakedRg, "baked colour operator must precede the cell geometry");
        // The stencil stays a mask of uncoloured geometry internally: dedup keeps one source, and the emitted
        // pattern is PaintType 1 like any other.
        assert(pdf.indexOf("PaintType 2") < 0, "filled stencil must not be emitted as PaintType 2");
    }

    unittest
    {
        // A coloured (PaintType 1) tiling pattern painted after a semi-transparent shape must not inherit that
        // shape's fill alpha. PDF keeps /ca as a page-global ExtGState, so without asserting an opaque non-stroke
        // alpha at paint time the tile would render transparent in PDF while SVG bakes each cell colour opaque.
        auto doc = new PDFDocument(100, 100);
        doc.beginPage();

        doc.fillStyle("rgba(0,255,0,0.5)"); // leaves a ca=0.5 ExtGState active on the page
        doc.fillRect(0, 0, 10, 10);

        doc.beginTile(6, 6);
        doc.fillStyle("purple");            // coloured cell (its own colour -> PaintType 1)
        doc.fillRect(0, 0, 3, 3);
        doc.endTile();

        doc.beginPath(20, 20);
        doc.lineTo(50, 20);
        doc.lineTo(50, 50);
        doc.closePath();
        doc.fillAndStroke();                // paints the coloured pattern; must be opaque, not ca=0.5
        doc.endPage();

        string pdf = cast(string) doc.bytes;

        ptrdiff_t scnPos = pdf.indexOf("/Pattern1 scn");
        assert(scnPos >= 0, "coloured pattern was not emitted at paint time");
        // Right after the pattern name comes an opaque (ca=1 -> /Tff) alpha operator, not the leaked 0.5 (/T80).
        ptrdiff_t tailRel = pdf[scnPos .. $].indexOf("/Tff gs");
        assert(tailRel >= 0 && tailRel < 16, "coloured pattern paint did not assert an opaque fill alpha");
        // And no /T80 (ca=0.5) operator sits between the scn and the paint operator B.
        ptrdiff_t bRel = pdf[scnPos .. $].indexOf("B");
        ptrdiff_t t80Rel = pdf[scnPos .. $].indexOf("/T80 gs");
        assert(!(t80Rel >= 0 && bRel >= 0 && t80Rel < bRel), "coloured pattern inherited the earlier semi-transparent alpha");
    }

    // </tiling patterns>


    void finalizeOutput()
    {
        // Add every page object
        foreach(i; 0..numberOfPages())
        {
            beginDictObject(_pageDescriptions[i].id);
            outName("Type"); outName("Page");
            outName("Parent"); outReference(_pageTreeId);
            outName("Contents"); outReference(_pageDescriptions[i].contentId);

            // Necessary for transparent PNGs
            {
                outName("Group");
                outBeginDict();
                    outName("Type"); outName("Group");
                    outName("S"); outName("Transparency");
                    outName("CS"); outName("DeviceRGB");
                outEndDict();
            }

            outName("Resources");
                outBeginDict();

                    // List all fonts used by that page
                    outName("Font");
                        outBeginDict();
                            foreach(f; _pageDescriptions[i].fontUsed.byKeyValue)
                            {
                                outName(f.key);
                                outReference(f.value);
                            }
                        outEndDict();

                    // List all images used by that page
                    outName("XObject");
                        outBeginDict();
                        foreach(iu; _pageDescriptions[i].imageUsed.byKeyValue)
                        {
                            outName(iu.key);
                            outReference(iu.value);
                        }
                        outEndDict();

                    // List all tiling patterns used by that page (only emitted when there are any, as an
                    // empty /Pattern dictionary is not allowed).
                    if (_pageDescriptions[i].patternUsed.length)
                    {
                        outName("Pattern");
                            outBeginDict();
                            foreach(pu; _pageDescriptions[i].patternUsed.byKeyValue)
                            {
                                outName(pu.key);
                                outReference(pu.value);
                            }
                            outEndDict();
                    }

                    // Point to extended graphics state (shared across pages)
                    outName("ExtGState");
                    outReference(_extGStateId);
                outEndDict();
            endDictObject();
        }

        // Generates ExtGState object with alpha graphics states
        beginDictObject(_extGStateId);
            foreach(alpha; 0..256)
                if (_strokeAlpha[alpha])
                {
                    char[3] gs;
                    makeStrokeAlphaName(cast(ubyte)alpha, gs);
                    outName(gs[]);
                    outBeginDict();
                        outName("CA"); outFloat(alpha / 255.0f);
                    outEndDict();
                }

            foreach(alpha; 0..256)
                if (_nonStrokeAlpha[alpha])
                {
                    char[3] gs;
                    makeNonStrokeAlphaName(cast(ubyte)alpha, gs);
                    outName(gs[]);
                    outBeginDict();
                        outName("ca"); outFloat(alpha / 255.0f);
                    outEndDict();
                }
        endDictObject();

        // Generate the tiling pattern objects (referenced by the page resources written above)
        writePatternObjects();

        // Generates /Image objects
        foreach(pair; _imagePDFInfos.byKeyValue())
        {
            Image image = pair.key;
            ImagePDFInfo info = pair.value;

            const(ubyte)[] originalEncodedData = image.encodedData();
            const(ubyte)[] pdfData = originalEncodedData; // what content will be embedded
            const(ubyte)[] smaskData = null; // optional smask object
            object_id smaskId;

            // For JPEG, we can use the JPEG-encoded original image directly.
            // For PNG and BMP, we need to decode it, and reencode using DEFLATE

            string filter;
            switch (image.MIME)
            {
                case "image/jpeg":
                    filter = "DCTDecode";
                    break;
                case "image/png", "image/bmp":
                    import gamut;
                    
                    filter = "FlateDecode";
                    
                    gamut.Image gimage;
                    gimage.loadFromMemory(originalEncodedData, LOAD_NO_PREMUL);

                    // Support greyscale PNG
                    if (gimage.type == PixelType.l8)
                        gimage.convertTo(PixelType.rgb8);

                    // Support luminance + alpha PNG
                    if (gimage.type == PixelType.la8)
                        gimage.convertTo(PixelType.rgba8);

                    if (gimage.type != PixelType.rgb8 && gimage.type != PixelType.rgba8)
                    {
                        throw new Exception("Only support embed of 8-bit PNG images.");
                    }

                    bool hasAlpha = (gimage.type == PixelType.rgba8);
                    int channels = hasAlpha ? 4 : 3;

                    int width = gimage.width;
                    int height = gimage.height;

                    // Extract RGB data
                    ubyte[] rgbData = new ubyte[width * height * 3];
                    {
                        int p = 0;
                        for (int y = 0; y < height; ++y)
                        {
                            ubyte* scan = cast(ubyte*) gimage.scanptr(y);
                            for (int x = 0; x < width; ++x)
                            {
                                rgbData[p++] = scan[x * channels + 0];
                                rgbData[p++] = scan[x * channels + 1];
                                rgbData[p++] = scan[x * channels + 2];
                            }
                        }
                    }

                    pdfData = compress(rgbData);

                    // if PNG has actual alpha information, use separate PDF image as mask
                    if (hasAlpha)
                    {
                        ubyte[] alphaData = new ubyte[width * height];
                        {
                            int p = 0;
                            for (int y = 0; y < height; ++y)
                            {
                                ubyte* scan = cast(ubyte*) gimage.scanptr(y);
                                for (int x = 0; x < width; ++x)
                                {
                                    alphaData[p++] = scan[x * 4 + 3];
                                }
                            }
                        }
                        smaskData = compress(alphaData);
                        smaskId = _pool.allocateObjectId();  // MAYDO: allocate this on first use, detect PNG with alpha before
                    }
                    break;
                default:
                    throw new Exception("Unsupported image as PDF embed");
            }

            beginObject(info.streamId);
                outBeginDict();
                    outName("Type"); outName("XObject");
                    outName("Subtype"); outName("Image");
                    outName("Width"); outFloat(image.width());
                    outName("Height"); outFloat(image.height());
                    outName("ColorSpace"); outName("DeviceRGB");
                    outName("BitsPerComponent"); outInteger(8);
                    outName("Length"); outInteger(cast(int)(pdfData.length));
                    outName("Filter"); outName(filter);
                    if (smaskData)
                    {
                        outName("SMask"); outReference(smaskId);
                    }
                outEndDict();
                outBeginStream();
                    outputBytes(pdfData);
                outEndStream();
            endObject();

            if (smaskData)
            {
                beginObject(smaskId);
                    outBeginDict();
                        outName("Type"); outName("XObject");
                        outName("Subtype"); outName("Image");
                        outName("Width"); outFloat(image.width());
                        outName("Height"); outFloat(image.height());
                        outName("ColorSpace"); outName("DeviceGray");
                        outName("BitsPerComponent"); outInteger(8);
                        outName("Length"); outInteger(cast(int)(smaskData.length));
                        outName("Filter"); outName("FlateDecode");
                    outEndDict();
                    outBeginStream();
                        outputBytes(smaskData);
                    outEndStream();
                endObject();
            }
        }

        // Generates /Font object
        foreach(pair; _fontPDFInfos.byKeyValue())
        {
            OpenTypeFont font = pair.key;
            FontPDFInfo info = pair.value;

            // Important: the font sizes given in the PDF have to be in the default glyph space where 1em = 1000 units
            float scale = font.scaleFactorForPDF();

            beginDictObject(info.compositeFontId);
                outName("Type"); outName("Font");
                outName("Subtype"); outName("Type0");
                outName("BaseFont"); outName(info.baseFont);
                outName("DescendantFonts");
                    outBeginArray();
                        outReference(info.cidFontId);
                    outEndArray();

                // TODO ToUnicode?
                outName("Encoding"); outName("Identity-H"); // map character to same CID
            endDictObject();

            beginDictObject(info.cidFontId);
                outName("Type"); outName("Font");
                outName("Subtype"); outName("CIDFontType2");
                outName("BaseFont"); outName(info.baseFont);
                outName("FontDescriptor"); outReference(info.descriptorId);

                // Export text advance ("widths") of glyphs in the font
                outName("W");
                    outBeginArray();
                        foreach(crange; font.charRanges())
                        {
                            outInteger(crange.start); // first glyph index is always 0
                            outBeginArray();
                                foreach(dchar ch; crange.start .. crange.stop)
                                {
                                    int glyph = font.glyphIndexFor(ch);
                                    outFloat(scale * font.horizontalAdvanceForGlyph(glyph));
                                }
                            outEndArray();
                        }
                    outEndArray();

                outName("CIDToGIDMap"); outReference(info.cidToGidId);

                outName("CIDSystemInfo");
                outBeginDict();
                    outName("Registry"); outLiteralString("Adobe");
                    outName("Ordering"); outLiteralString("Identity");
                    outName("Supplement"); outInteger(0);
                outEndDict();
            endDictObject();

            beginDictObject(info.descriptorId);
                outName("Type"); outName("FontDescriptor");
                outName("FontName"); outName(info.baseFont);
                outName("Flags"); outInteger( font.isMonospaced ? 5 : 4);

                outName("FontBBox");
                    outBeginArray();
                        int[4] bb = font.boundingBox();
                        outFloat(scale * bb[0]);
                        outFloat(scale * bb[1]);
                        outFloat(scale * bb[2]);
                        outFloat(scale * bb[3]);
                    outEndArray();

                outName("ItalicAngle"); outFloat(font.postScriptItalicAngle);

                outName("Ascent"); outFloat(scale * font.ascent);
                outName("Descent"); outFloat(scale * font.descent);
                outName("Leading"); outFloat(scale * font.lineGap);
                outName("CapHeight"); outFloat(scale * font.capHeight);

                // See_also: https://stackoverflow.com/questions/35485179/stemv-value-of-the-truetype-font
                outName("StemV"); outFloat(scale * 120); // since the font is always embedded in the PDF, we do not feel obligated with a valid value

               outName("FontFile2"); outReference(info.streamId);
            endDictObject();

            // font embedded as stream
            outStream(info.streamId, font.fileData);

            // CIDToGIDMap as a stream
            // this can take quite some space
            {
                dchar N = font.maxAvailableChar()+1;
                ubyte[] cidToGid = new ubyte[N*2];
                foreach(dchar ch;  0..N)
                {
                    ushort gid = font.glyphIndexFor(ch);
                    cidToGid[ch*2] = (gid >> 8);
                    cidToGid[ch*2+1] = (gid & 255);
                }
                outStream(info.cidToGidId, cidToGid[]);
            }
        }


        // Add the pages object
        beginDictObject(_pageTreeId);
            outName("Type"); outName("Pages");
            outName("Count"); outInteger(numberOfPages());
            outName("MediaBox");
            outBeginArray();
                outInteger(0);
                outInteger(0);
                // Note: device space is in point by default
                outFloat(convertMillimetersToPoints(_pageWidthMm));
                outFloat(convertMillimetersToPoints(_pageHeightMm));
            outEndArray();
            outName("Kids");
            outBeginArray();
                foreach(i; 0..numberOfPages())
                    outReference(_pageDescriptions[i].id);
            outEndArray();
        endDictObject();

        // Add the root object
        object_id rootId = _pool.allocateObjectId();
        beginDictObject(rootId);
            outName("Type"); outName("Catalog");
            outName("Pages"); outReference(_pageTreeId);
        endDictObject();
        output("\n");

        // Note: at this point all indirect objects should have been added to the output
        byte_offset offsetOfXref = generatexrefTable();

        output("trailer\n");
        outBeginDict();
            outName("Size");
            outInteger(_pool.numberOfObjects());
            outName("Root");
            outReference(rootId);
        outEndDict();

        output("\nstartxref\n");
        output(format("%s\n", offsetOfXref));
        output("%%EOF\n");
    }

    alias object_id = int;
    alias byte_offset = int;

    // <pages>

    void beginPage()
    {
        PageDesc p;
        p.id = _pool.allocateObjectId();
        p.contentId = _pool.allocateObjectId();
        p.fontUsed = null;

        _pageDescriptions ~= p;

        _currentStreamLengthId = _pool.allocateObjectId();

        // start a new stream object with this id, referencing a future length object
        // (as described in the PDF 32000-1:2008 specification section 7.3.2)
        beginObject(p.contentId);
        outBeginDict();
            outName("Length"); outReference(_currentStreamLengthId);
        outEndDict();
        _currentStreamStart = outBeginStream();

        // Change coordinate system to match CSS, SVG, and general intuition
        float scale = kMillimetersToPoints;
        transform(scale, 0.0f,
                  0.0f, -1 * scale,
                  0.0f, scale * _pageHeightMm);

        _pdfFillStyle = Brush(0, 0, 0);
        _pdfStrokeStyle = Brush(0, 0, 0);
        _fillStyleIsPattern = false; // a new page always starts in DeviceRGB colour space
        _activePatternName = null;   // no tiling pattern carries over to a new page
        _activePatternIsStencil = false;
        _activeStencilSource = -1;

        // Restore existing state (Note: not necessary the first page, should be cached).
        fillStyle(_fillStyle);
        strokeStyle(_strokeStyle);
    }

    byte_offset _currentStreamStart;
    object_id _currentStreamLengthId;

    void endPage()
    {
        // end the stream object started in beginPage()
        byte_offset streamStop = outEndStream();
        int streamBytes = streamStop - _currentStreamStart;
        endObject();

        // Create a new object with the length
        beginObject(_currentStreamLengthId);
        outInteger(streamBytes);
        endObject();

        // close stream object
    }

    object_id _pageTreeId;

    struct PageDesc
    {
        object_id id;              // page id
        object_id contentId;       // content of the page id
        object_id[string] fontUsed;  // a map of font objects used in that page
        object_id[string] imageUsed;  // a map of image objects used in that page
        object_id[string] patternUsed; // a map of pattern objects used in that page

        void markAsUsingThisImage(string imagePDFName, object_id imageObjectId)
        {
            imageUsed[imagePDFName] = imageObjectId;
        }

        void markAsUsingThisPattern(string patternPDFName, object_id patternObjectId)
        {
            patternUsed[patternPDFName] = patternObjectId;
        }

        void markAsUsingThisFont(string fontPDFName, object_id fontObjectId)
        {
            fontUsed[fontPDFName] = fontObjectId;
        }
    }

    PageDesc[] _pageDescriptions;

    int numberOfPages()
    {
        return cast(int)(_pageDescriptions.length);
    }

    PageDesc* currentPage()
    {
        return &_pageDescriptions[$-1];
    }

    float _pageWidthMm, _pageHeightMm;

    // </pages>

    // <Mid-level syntax>, knows about indirect objects

    // Opens a new dict object.
    // Returns: the object ID.
    void beginDictObject(object_id id)
    {
        beginObject(id);
        outBeginDict();
    }

    // Closes a dict object.
    void endDictObject()
    {
        outEndDict();
        endObject();
    }

    // Opens a new indirect object.
    // Returns: the object ID.
    void beginObject(object_id id)
    {
        // While defining a tile we have parked the page buffer and are collecting content-stream operators;
        // writing an object (or starting/ending a page, drawing text or images, which all open objects) would
        // corrupt both streams and register resources on the wrong object. Tiles only hold path output.
        assert(!_inTile, "cannot write PDF objects while defining a tile (beginTile/endTile)");

        outDelim();

        _pool.setObjectOffset(id, currentOffset());

        // Note: all objects are generation zero
        output(format("%s 0 obj", id));
    }

    // Closes an indirect object.
    void endObject()
    {
        outDelim();
        output("endobj");
    }

    void outStream(object_id id, const(ubyte)[] content)
    {
        // Note: there is very little to win between compression level 6 and 9
        ubyte[] compressedContent = compress(content);

        // Only compress if this actually reduce sizes
        bool compressed = true;
        if (compressedContent.length > content.length)
            compressed = false;

        const(ubyte)[] streamData = compressed ? compressedContent : content;

        beginObject(id);
            outBeginDict();
                outName("Length"); outInteger(cast(int)(streamData.length));
                if (compressed)
                {
                    outName("Filter"); outName("FlateDecode");
                }
            outEndDict();
            outBeginStream();
                outputBytes(streamData);
            outEndStream();
        endObject();
    }

    /// Returns: the offset of the xref table generated
    byte_offset generatexrefTable()
    {
        int numberOfObjects = _pool.numberOfObjects;
        byte_offset offsetOfLastXref = currentOffset();
        output("xref\n");
        output(format("0 %s\n", numberOfObjects+1));

        // special object 0, head of the freelist of objects
        output("0000000000 65535 f \n");

        // writes all labelled objects
        foreach(id; 1..numberOfObjects+1)
        {
            // Writing offset of object (i+1), not (i)
            // Note: all objects are generation 0
            output(format("%010s 00000 n \n",  _pool.offsetOfObject(id)));
        }
        return offsetOfLastXref;
    }

    // </Mid-level syntax>


    // <Low-level syntax>, don't know about objects

    static immutable bool[256] spaceOrdelimiterFlag =
        (){
            bool[256] t;

            // space characters
            t[0] = true;
            t[9] = true;
            t[10] = true;
            t[12] = true;
            t[13] = true;
            t[32] = true;

            // delimiter
            t['('] = true;
            t[')'] = true;
            t['<'] = true;
            t['>'] = true;
            t['['] = true;
            t[']'] = true;
            t['{'] = true;
            t['}'] = true;
            t['/'] = true; // Note: % left out
            return t;
        }();

    bool isDelimiter(char c)
    {
        return spaceOrdelimiterFlag[c];
    }

    // insert delimiter only if necessary
    void outDelim()
    {
        if (_bytes.length && !isDelimiter(_bytes[$-1]))
            output(' '); // space separates entities
    }

    void outReference(object_id id)
    {
        outDelim();
        output( format("%d 0 R", id) );
    }

    ubyte[] _bytes;

    byte_offset currentOffset()
    {
        return cast(byte_offset) _bytes.length;
    }

    void output(ubyte b)
    {
        _bytes ~= b;
    }

    void outputBytes(const(ubyte)[] b)
    {
        _bytes ~= b;
    }

    void output(const(char)[] s)
    {
        _bytes ~= s.representation;
    }

    void outStringForDisplay(const(char)[] s)
    {

        bool allCharUnder128 = true;

        foreach(dchar ch; s)
        {
            if (ch >= 128)
            {
                allCharUnder128 = false;
                break;
            }
        }

        if (false) /*  allCharUnder128) */ // DOESN'T WORK FOR make-manual 
        {
            // FUTURE: apparently "8-bit" text can be put into that form, not sure the encoding

            // Use a Literal String (7.3.4.2), most probably this is smaller
            outDelim();
            output('(');
            foreach(char ch; s)
            {
                // Note: it's not clear why to escape any other character than those, 
                // since they are allowed in literals.
                switch(ch)
                {
                    case '\n': output(`\n`); break;
                    case '\r': output(`\r`); break;
                    case '\\': output(`\\`); break;
                    case  '(': output(`\(`); break;
                    case  ')': output(`\)`); break;
                default:
                    output(ch); break;
                }

            }
            output(')');
        }
        else

        {
            // Use a Hexadecimal String (7.3.4.3)
            output('<');
            foreach(dchar ch; s)
            {
                ushort CID = cast(ushort)(ch); // TODO: no surrogate support???
                ubyte hi = (CID >> 8) & 255;
                ubyte lo = CID & 255;
                static immutable string hex = "0123456789ABCDEF";
                output(hex[hi >> 4]);
                output(hex[hi & 15]);
                output(hex[lo >> 4]);
                output(hex[lo & 15]);
            }
            output('>');
        }
    }

    void outLiteralString(string s)
    {
        outLiteralString(cast(ubyte[])s);
    }

    void outLiteralString(const(ubyte)[] s)
    {
        outDelim();
        output('(');
        foreach(ubyte b; s)
        {
            if (b == '(')
            {
                output('\\');
                output('(');
            }
            else if (b == ')')
            {
                output('\\');
                output(')');
            }
            else if (b == '\\')
            {
                output('\\');
                output('\\');
            }
            else
                output(b);
        }
        output(')');
    }

    void outBool(bool b)
    {
        outDelim();
        output(b ? "true" : "false");
    }

    void outInteger(int d)
    {
        outDelim();
        output(format("%d", d));
    }

    void outFloat(float f)
    {
        outDelim();
        char[] fstr = format("%f", f).dup;
        replaceCommaPerDot(fstr);
        output(stripNumber(fstr));
    }

    void outName(const(char)[] name)
    {
        // no delimiter needed as '/' is a delimiter
        output('/');
        output(name);
    }

    // begins a stream, return the current byte offset
    byte_offset outBeginStream()
    {
        outDelim();
        output("stream\n");
        return currentOffset();
    }

    byte_offset outEndStream()
    {
        byte_offset here = currentOffset();
        output("endstream");
        return here;
    }

    void outBeginDict()
    {
        output("<<");
    }

    void outEndDict()
    {
        output(">>");
    }

    void outBeginArray()
    {
        output("[");
    }

    void outEndArray()
    {
        output("]");
    }
    // </Low-level syntax>


    // <Object Pool>
    // The object pool stores id and offsets of indirect objects
    // exluding the "zero object".
    // There is support for allocating objects in advance, in order to reference them
    // in the stream before they appear.
    ObjectPool _pool;

    static struct ObjectPool
    {
    public:

        enum invalidOffset = cast(byte_offset)-1;

        // Return a new object ID
        object_id allocateObjectId()
        {
            _currentObject += 1;
            _offsetsOfIndirectObjects ~= invalidOffset;
            assert(_currentObject == _offsetsOfIndirectObjects.length);
            return _currentObject;
        }

        byte_offset offsetOfObject(object_id id)
        {
            assert(id > 0);
            assert(id <= _currentObject);
            return _offsetsOfIndirectObjects[id - 1];
        }

        int numberOfObjects()
        {
            assert(_currentObject == _offsetsOfIndirectObjects.length);
            return _currentObject;
        }

        void setObjectOffset(object_id id, byte_offset offset)
        {
            assert(id > 0);
            assert(id <= _currentObject);
            _offsetsOfIndirectObjects[id - 1] = offset;
        }

    private:
        byte_offset[] _offsetsOfIndirectObjects; // offset of
        object_id _currentObject = 0;
    }

    static struct ImagePDFInfo
    {
        string pdfName;            // "Ixx", associated name in the PDF (will be of the form /Ixx)
        object_id streamId;
    }

    /// Associates with each open image information about
    /// the PDF embedding of that image.
    /// Note: they key act as reference that keeps the Image alive
    ImagePDFInfo[Image] _imagePDFInfos;

    void getImage(Image image,
                  out string imagePdfName,
                  out object_id imageObjectId)
    {
        // Is this image known already? lazily create it
        ImagePDFInfo* pInfo = image in _imagePDFInfos;
        if (pInfo is null)
        {
            // Give a PDF name, and object id for this image
            ImagePDFInfo info;
            info.pdfName = format("I%d", _imagePDFInfos.length);
            info.streamId = _pool.allocateObjectId();
            _imagePDFInfos[image] = info;
            pInfo = image in _imagePDFInfos;
        }
        imagePdfName = pInfo.pdfName;
        imageObjectId = pInfo.streamId;
    }

    // Enough data to describe a font resource in a PDF
    static struct FontPDFInfo
    {
        object_id compositeFontId; // ID for the composite Type0 /Font object
        object_id cidFontId;       // ID for the CID /Font object
        object_id descriptorId;    // ID for the /FontDescriptor object
        object_id streamId;        // ID for the file stream
        object_id cidToGidId;      // ID for the /CIDToGIDMap stream object
        string pdfName;            // "Fxx", associated name in the PDF (will be of the form /Fxx)
        string baseFont;
    }

    // Ensure this font exist, generate a /name and give it back
    // Only PDF builtin fonts supported.
    // TODO: bold and oblique support
    void getFont(string fontFamily,
                 FontWeight weight,
                 FontStyle style,
                 out string fontPDFName,
                 out object_id fontObjectId,
                 out OpenTypeFont outFont)
    {
        auto otWeight = cast(OpenTypeFontWeight)weight;
        auto otStyle = cast(OpenTypeFontStyle)style;
        OpenTypeFont font = theFontRegistry().findBestMatchingFont(fontFamily, otWeight, otStyle);
        outFont = font;

        // is this font known already?
        FontPDFInfo* info = font in _fontPDFInfos;

        // lazily create the font object in the PDF
        if (info is null)
        {
            // Give a PDF name, and object id for this font
            FontPDFInfo f;
            f.compositeFontId = _pool.allocateObjectId();
            f.cidFontId = _pool.allocateObjectId();
            f.descriptorId = _pool.allocateObjectId();
            f.streamId = _pool.allocateObjectId();
            f.cidToGidId = _pool.allocateObjectId();
            f.pdfName = format("F%d", _fontPDFInfos.length); // technically this is only namespaced at the /Page resource level

            /*
            This is tricky. The specification says:

            "The PostScript name for the value of BaseFont
            may be determined in one of two ways:
            - If the TrueType font program's “name” table contains a
              PostScript name, it shall be used.
            - In the absence of such an entry in the “name” table, a
              PostScript name shall be derived from the name by
              which the font is known in the host operating system.
              On a Windows system, the name shall be based on
              the lfFaceName field in a LOGFONT structure; in the Mac OS,
              it shall be based on the name of the FOND resource. If the
              name contains any SPACEs, the SPACEs shall be removed."
            */
            f.baseFont = font.postScriptName();

            // FIXME: follow the above instruction if no PostScript name in the truetype file.
            if (f.baseFont is null)
                throw new Exception("Couldn't find a PostScript name in the %s font.");

            // TODO: throw if the PostScript name is not a valid PDF name

            _fontPDFInfos[font] = f;
            info = font in _fontPDFInfos;
            assert(info !is null);
        }

        fontObjectId = info.compositeFontId;
        fontPDFName = info.pdfName;
    }

    /// Associates with each open font information about
    /// the PDF embedding of that font.
    FontPDFInfo[OpenTypeFont] _fontPDFInfos;

    // <state stack>
    // Currently only one level deep for restoring state on a new page.
    Brush _fillStyle = Brush(0, 0, 0); // the default fillStyle in PDF is black.
    Brush _strokeStyle = Brush(0, 0, 0); // the default strokeStyle in PDF is black.

    Brush _pdfFillStyle; // currently set PDF fill style, in order to cache commands
    Brush _pdfStrokeStyle; // currently set PDF stroke style, in order to cache commands
    // </state stack>
}

private:

void replaceCommaPerDot(char[] s)
{
    foreach(ref char ch; s)
    {
        if (ch == ',')
        {
            ch = '.';
            break;
        }
    }
}
unittest
{
    char[] s = "1,5".dup;
    replaceCommaPerDot(s);
    assert(s == "1.5");
}

// Strip number of non-significant characters.
// "1.10000" => "1.1"
// "1.00000" => "1"
// "4"       => "4"
const(char)[] stripNumber(const(char)[] s)
{
    assert(s.length > 0);

    // Remove leading +
    // "+0.4" => "0.4"
    if (s[0] == '+')
        s = s[1..$];

    // if there is a dot, remove all trailing zeroes
    // ".45000" => ".45"
    int positionOfDot = -1;
    foreach(size_t i, char c; s)
    {
        if (c == '.')
            positionOfDot = cast(int)i;
    }
    if (positionOfDot != -1)
    {
        for (size_t i = s.length - 1; i > positionOfDot ; --i)
        {
            bool isZero = (s[i] == '0');
            if (isZero)
                s = s[0..$-1]; // drop last char
            else
                break;
        }
    }

    // if the final character is a dot, drop it
    if (s.length >= 2 && s[$-1] == '.')
        s = s[0..$-1];

    // Remove useless zero
    // "-0.1" => "-.1"
    // "0.1" => ".1"
    if (s.length >= 2 && s[0..2] == "0.")
        s = "." ~ s[2..$]; // TODO: this allocates
    else if (s.length >= 3 && s[0..3] == "-0.")
        s = "-." ~ s[3..$]; // TODO: this allocates

    return s;
}

unittest
{
    assert(stripNumber("1.10000") == "1.1");
    assert(stripNumber("1.0000") == "1");
    assert(stripNumber("4") == "4");
    assert(stripNumber("+0.4") == ".4");
    assert(stripNumber("-0.4") == "-.4");
    assert(stripNumber("0.0") == "0");
}

/// Returns: scale factor to convert from glyph space to the PDF glyph space which is fixed for the CIFFont we use.
float scaleFactorForPDF(OpenTypeFont font)
{
    return 1000.0f * font.invUPM();
}

enum float kMillimetersToPoints = 2.83465f;


/// Returns: scale factor to convert from glyph space to the PDF glyph space which is fixed for the CIFFont we use.
float convertMillimetersToPoints(float x) pure
{
    return x * kMillimetersToPoints;
}

static immutable string HEX = "0123456789abcdef";

// Name /S80 means a stroke alpha value of 128.0 / 255.0
void makeStrokeAlphaName(ubyte alpha, ref char[3] outName) pure
{
    outName[0] = 'S';
    outName[1] = HEX[(alpha >> 4)];
    outName[2] = HEX[alpha & 15];
}

// Name /T80 means a non-stroke alpha value of 128.0 / 255.0
void makeNonStrokeAlphaName(ubyte alpha, ref char[3] outName) pure
{
    outName[0] = 'T';
    outName[1] = HEX[(alpha >> 4)];
    outName[2] = HEX[alpha & 15];
}
