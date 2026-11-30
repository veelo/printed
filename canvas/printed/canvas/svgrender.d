/**
SVG renderer.

Copyright: Guillaume Piolat 2018-2026.
License:   $(LINK2 http://www.boost.org/LICENSE_1_0.txt, Boost License 1.0)
*/
module printed.canvas.svgrender;

import std.string;
import std.file;
import std.math;
import std.base64;

import printed.canvas.irenderer;
import printed.font.fontregistry;
import printed.font.opentype;
import printed.canvas.internals;

class SVGException : Exception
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

/// Renders 2D commands in a SVG file.
/// For comparisons between PDF and SVG.
class SVGDocument : IRenderingContext2D
{
public:
    this(float pageWidthMm = 210, float pageHeightMm = 297, RenderOptions options = defaultRenderOptions)
    {
        _pageWidthMm = pageWidthMm;
        _pageHeightMm = pageHeightMm;
        _options = options;

        _stateStack = [ State.init ];
        beginPage();
    }

    const(ubyte)[] bytes()
    {
        if (!_finished)
            end();
        auto header = cast(const(ubyte)[])( getHeader() );
        auto defs = cast(const(ubyte)[])( getDefinitions() );

        return header ~ defs ~ _bytes;
    }

    override float pageWidth()
    {
        return _pageWidthMm;
    }

    override float pageHeight()
    {
        return _pageHeightMm;
    }

    override void save()
    {
        _stateStack ~= st;
    }

    /// Restore the graphical contect: transformation matrices.
    override void restore()
    {
        // if you crash here => too much restore() without save()
        assert(_stateStack.length > 1);
        // While a tile is being defined, `beginTile` pushed a frame that belongs to the tiling machinery: user
        // save()/restore() pairs may nest on top of it, but must not pop it — only `endTile` may.
        assert(_stateStack.length > _tileStackLength, "restore() without a matching save() inside a tile (beginTile/endTile)");

        int nestedGroupsBefore = st.openedNestedGroups;
        _stateStack = _stateStack[0..$-1]; // pop
        int nestedGroupsAfter = st.openedNestedGroups;

        for (int n = nestedGroupsBefore; n > nestedGroupsAfter; --n)
        {
            output("</g>");
        }
    }

    /// Start a new page, finish the previous one.
    override void newPage()
    {
        assert(!_inTile, "cannot change pages while defining a tile (beginTile/endTile)");
        endPage();
        _numberOfPage += 1;
        beginPage();
    }

    override void fillStyle(Brush brush)
    {
        st.currentFill = brush.toSVGColor();
        if (_inTile)
        {
            // Inside a cell the colour belongs to the cell being defined: it is used for the cell's geometry, it
            // marks the cell as coloured (rather than stencil), and it must not disturb the page's fill.
            _tileFillColor = st.currentFill;
            _tileSetColor = true;
        }
        else
        {
            // An explicit fill style supersedes the installed fill pattern, mirroring how the PDF backend clears
            // its "fill is a pattern" flag when a real colour is set: effectiveFill() ranks the installed pattern
            // above st.currentFill, so without this a solid fill would be unreachable once a tile is installed.
            _patternFill = null;            // the coloured-pattern reference
            _stencilCell = StencilCell.init; // and the parked cell: empty content == no stencil installed
        }
    }

    override void fillStyle(const(char)[] color)
    {
        fillStyle(brush(color));
    }

    override void strokeStyle(Brush brush)
    {
        st.currentStroke = brush.toSVGColor();
        if (_inTile)
        {
            _tileSetColor = true;     // a colour was chosen inside the tile -> bake it (coloured semantics)
            _tileStrokeColor = st.currentStroke; // and use it for paths emitted into the tile
        }
    }

    override void strokeStyle(const(char)[] color)
    {
        strokeStyle(brush(color));
    }

    /**
    Begin defining a tiling pattern by drawing it with the canvas API.

    SVG supports tiling natively via `<pattern>` in `<defs>`, and hatching maps cleanly onto it because each
    `stroke()` emits a self-contained `<path>` element. So `beginTile` parks the page buffer and starts a fresh
    one; every stroke drawn before `endTile` lands in that buffer and becomes the pattern's content. Unlike PDF,
    no coordinate transform is primed: SVG's user space is already y-down with millimetre units (the page only
    applies a translate for multi-page stacking), which matches the canvas convention the hatch geometry uses.
    Params:
        widthMm = Cell width in millimeters.
        heightMm = Cell height in millimeters.
    */
    override void beginTile(float widthMm, float heightMm)
    {
        assert(!_inTile, "nested tiles are not supported");
        _inTile = true;

        // Park the page buffer and start a fresh one that will hold the pattern's content.
        _parkedBytes = _bytes;
        _bytes = null;
        _tileWidthMm = widthMm;
        _tileHeightMm = heightMm;
        save();
        _tileStackLength = _stateStack.length; // floor: restore() inside the tile may not pop this frame

        // `fillRect`/`stroke()` read these fields when they emit each element. A PDF tile stream starts from a
        // fresh graphics state (default black fill/stroke, width 1, no dash), so prime the same defaults here
        // for parity — except that stencil geometry gets a sentinel colour instead of black: filled paths keep
        // `fill="__stencil_fill__"` and stroked paths `stroke="__stencil__"`, both replaced by the contour's
        // respective colour at paint time (see effectiveFill/bakeStencilColors). `openedNestedGroups` is
        // deliberately *not* reset: it counts markup already emitted, it is not paint state.
        const openedNestedGroups = st.openedNestedGroups;
        st = State.init;
        st.openedNestedGroups = openedNestedGroups;

        // Decide coloured vs stencil lazily: unless a colour is set inside the tile (see fillStyle/strokeStyle),
        // the tile geometry is emitted with sentinel colours that are replaced by the contour's fill/stroke
        // colours at paint time (stencil). If a colour *is* set, _tileStrokeColor/_tileFillColor become that
        // colour and it is baked as-is.
        _tileSetColor = false;
        _tileStrokeColor = stencilStrokePlaceholder;
        _tileFillColor = stencilFillPlaceholder;
    }

    /// Finish the tile started by `beginTile` and install it as the fill for subsequent shapes (via `url(#id)`).
    override void endTile()
    {
        assert(_inTile, "endTile called without a matching beginTile");
        assert(_stateStack.length == _tileStackLength, "save()/restore() inside a tile must be balanced");

        // Pop the frame beginTile pushed: this reinstates the page's fill/stroke/line-width/dash and closes any
        // `<g>` opened by translate/scale/rotate inside the cell. Do it *before* swapping the buffer back, so
        // those closings belong to the pattern content and not to the page.
        _tileStackLength = 0;
        _inTile = false;
        restore();

        // Lift the pattern content out of _bytes and restore the parked page buffer.
        string tileContent = cast(string) _bytes;
        _bytes = _parkedBytes;
        _parkedBytes = null;

        if (_tileWidthMm <= 0 || _tileHeightMm <= 0 || tileContent.length == 0)
            return; // degenerate/empty cell: keep the current fill rather than install a broken pattern

        if (!_tileSetColor)
        {
            // Defer registration: keep the raw cell, placeholders still in it, so that at paint time the contour's
            // fill and stroke colours can be baked into it and one <pattern> registered per distinct colour pair —
            // a single <pattern> cannot change its baked stroke per referencing shape, and currentColor inside
            // pattern content does not inherit from the referencing element in most renderers (it falls back to
            // black).
            // Parking a non-empty cell *is* the "a stencil pattern is installed" state: effectiveFill() keys off it.
            _stencilCell = StencilCell(_tileWidthMm, _tileHeightMm, tileContent);
            _patternFill = null; // resolved lazily in effectiveFill() at paint time
            return;
        }

        string patternId = registerPattern(_tileWidthMm, _tileHeightMm, tileContent);
        if (patternId.length == 0)
            return;

        // The next filled shape paints with this pattern.
        // Keep it separate from `_currentFill` so the logical colour survives: an explicit `fillStyle` or a new
        // page clears the pattern, matching the PDF backend rather than leaking `url(#..)` into later drawing.
        _patternFill = format(`url(#%s)`, patternId);
        _stencilCell = StencilCell.init; // supersedes any stencil cell: an empty cell means none is installed
    }

    override void setLineDash(float[] segments = [])
    {
        if (isValidLineDashPattern(segments))
            st.dashSegments = normalizeLineDashPattern(segments);
    }

    override float[] getLineDash()
    {
        return st.dashSegments.dup;
    }

    override void lineDashOffset(float offset)
    {
        st.dashOffset = offset;
    }

    override float lineDashOffset()
    {
        return st.dashOffset;
    }

    override void fillRect(float x, float y, float width, float height)
    {
        // Inside a tile, filled geometry takes the tile's fill colour: a sentinel for a stencil cell (baked at
        // paint time), or the explicit colour set inside the tile. On the page it paints with _currentFill.
        string fillColor = _inTile ? _tileFillColor : st.currentFill;
        output(format(`<rect x="%s" y="%s" width="%s" height="%s" fill="%s"/>`,
                      convertFloatToText(x), convertFloatToText(y), convertFloatToText(width), convertFloatToText(height), fillColor));
    }

    override void strokeRect(float x, float y, float width, float height)
    {
        output(format(`<rect x="%s" y="%s" width="%s" height="%s" stroke="%s" stroke-width="%s" stroke-dasharray="%-(%f %)" stroke-dashoffset="%f" fill="none"/>`,
                      convertFloatToText(x), convertFloatToText(y), convertFloatToText(width), convertFloatToText(height), 
                      st.currentStroke, convertFloatToText(st.currentLineWidth), st.dashSegments, st.dashOffset));
    }

    override TextMetrics measureText(const(char)[] text)
    {
        string svgFamilyName;
        OpenTypeFont font;
        getFont(_fontFace, _fontWeight, _fontStyle, svgFamilyName, font);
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
        string svgFamilyName;
        OpenTypeFont font;
        getFont(_fontFace, _fontWeight, _fontStyle, svgFamilyName, font);

        // We need a baseline offset in millimeters
        float textBaselineInGlyphUnits = font.getBaselineOffset(cast(FontBaseline)_textBaseline);
        float textBaselineInMm = _fontSize * textBaselineInGlyphUnits * font.invUPM();

        // Get width aka horizontal advance
        // TODO: instead of relying on the SVG viewer, compute the right x here.
        version(manualHorzAlign)
        {
            OpenTypeTextMetrics otMetrics = font.measureText(text);
            float horzAdvanceMm = _fontSize * otMetrics.horzAdvance * font.invUPM();
        }

        string textAnchor="start";
        final switch(_textAlign) with (TextAlign)
        {
            case start: // TODO bidir text
            case left:
                textAnchor="start";
                break;
            case end:
            case right:
                textAnchor="end";
                break;
            case center:
                textAnchor="middle";
        }

        output(format(`<text x="%s" y="%s" font-family="%s" font-size="%s" fill="%s" text-anchor="%s">%s</text>`,
                      convertFloatToText(x), convertFloatToText(y + textBaselineInMm), svgFamilyName, convertFloatToText(_fontSize), st.currentFill, textAnchor, text));
        // TODO escape XML sequences in text
    }

    override void beginPath(float x, float y)
    {
        _currentPath = format("M%s %s", convertFloatToText(x), convertFloatToText(y));
    }

    override void lineWidth(float width)
    {
        st.currentLineWidth = width;
    }

    override void lineTo(float dx, float dy)
    {
        _currentPath ~= format(" L%s %s", convertFloatToText(dx), convertFloatToText(dy));
    }

    override void fill()
    {
        string fillColor = _inTile ? _tileFillColor : effectiveFill();
        output(format(`<path d="%s" fill="%s"/>`, _currentPath, fillColor));
    }

    override void stroke()
    {
        // Inside a tile, use the tile's resolved stroke colour: the sentinel for a stencil (replaced by the
        // contour colour at paint time), or the explicit colour baked if one was set.
        string strokeColor = _inTile ? _tileStrokeColor : st.currentStroke;
        output(format(`<path d="%s" fill="none" stroke="%s" stroke-width="%s" stroke-dasharray="%-(%f %)" stroke-dashoffset="%f"/>`, _currentPath, strokeColor, convertFloatToText(st.currentLineWidth), st.dashSegments, st.dashOffset));
    }

    override void fillAndStroke()
    {
        output(format(`<path d="%s" fill="%s" stroke="%s" stroke-width="%s" stroke-dasharray="%-(%f %)" stroke-dashoffset="%f"/>`, _currentPath, effectiveFill(), st.currentStroke, convertFloatToText(st.currentLineWidth), st.dashSegments, st.dashOffset));
    }

    override void fillAndStrokeWinding()
    {
        output(format(`<path d="%s" fill="%s" fill-rule="nonzero" stroke="%s" stroke-width="%s" stroke-dasharray="%-(%f %)" stroke-dashoffset="%f"/>`, _currentPath, effectiveFill(), st.currentStroke, convertFloatToText(st.currentLineWidth), st.dashSegments, st.dashOffset));
    }

    override void closePath()
    {
        _currentPath ~= " Z";
    }

    override void fontFace(string fontFace)
    {
        _fontFace = fontFace;
    }

    override void fontWeight(FontWeight fontWeight)
    {
        _fontWeight = fontWeight;
    }

    override void fontStyle(FontStyle fontStyle)
    {
        _fontStyle = fontStyle;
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

    override void scale(float x, float y)
    {
        output(format(`<g transform="scale(%s %s)">`, convertFloatToText(x), convertFloatToText(y)));
        st.openedNestedGroups += 1;
    }

    override void translate(float dx, float dy)
    {
        output(format(`<g transform="translate(%s %s)">`, convertFloatToText(dx), convertFloatToText(dy)));
        st.openedNestedGroups += 1;
    }

    override void rotate(float angle)
    {
        float angleInDegrees = (angle * 180) / PI;
        output(format(`<g transform="rotate(%s)">`, convertFloatToText(angleInDegrees)));
        st.openedNestedGroups += 1;
    }

    override void drawImage(Image image, float x, float y)
    {
        drawImage(image, x, y, image.printWidth(), image.printHeight());
    }

    override void drawImage(Image image, float x, float y, float width, float height)
    {
        assert(!_inTile, "cannot draw an image while defining a tile (beginTile/endTile)");
        output(format(`<image xlink:href="%s" x="%s" y="%s" width="%s" height="%s" preserveAspectRatio="none"/>`,
                      image.toDataURI(), convertFloatToText(x), convertFloatToText(y), convertFloatToText(width), convertFloatToText(height)));
    }

protected:
    string getXMLHeader()
    {
        return `<?xml version="1.0" encoding="UTF-8" standalone="no"?>`;
    }

private:

    bool _finished = false;
    ubyte[] _bytes;
    RenderOptions _options;

    // When a tiling pattern has been installed by endTile, this holds its `url(#..)` reference and is used as
    // the fill for subsequent painted shapes; it is cleared by an explicit `fillStyle` or at page start so the
    // pattern never leaks into unrelated drawing (mirrors PDF's _fillStyleIsPattern handling).
    string _patternFill;

    int _numberOfPage = 1;
    float _pageWidthMm;
    float _pageHeightMm;

    string _currentPath;

    // Tiling (see beginTile/endTile): the page buffer parked while a tile is defined, its dimensions, and
    // whether one is being defined at all. Patterns collected for <defs>, deduplicated by content.
    ubyte[] _parkedBytes;
    float _tileWidthMm, _tileHeightMm;
    bool _inTile;

    // A tile cell runs inside its own state-stack frame (beginTile pushes it, endTile pops it) so the page's
    // fill/stroke/line-width/dash survive the fresh-state defaults the cell is primed with. _tileStackLength is
    // the stack length just after that push (0 when no tile is open) and acts as the floor a user restore()
    // inside the tile may not pop.
    size_t _tileStackLength;

    // Coloured-vs-stencil detection for the tile being defined (see beginTile/endTile): _tileSetColor becomes
    // true when fillStyle/strokeStyle is called inside the tile. _tileStrokeColor/_tileFillColor are the colours
    // used by paths emitted into the tile: sentinel placeholders until an explicit colour is set, then that
    // colour. Placeholders mark stencil geometry whose real colour is baked at paint time.
    bool _tileSetColor;
    string _tileStrokeColor = stencilStrokePlaceholder;
    string _tileFillColor = stencilFillPlaceholder;
    // The stencil cell currently installed as the page's fill: the raw cell captured by endTile, still carrying
    // the placeholder colours, plus its size. The actual <pattern> is registered lazily at paint time with the
    // placeholders replaced by the contour's colours, so each distinct contour colour gets its own pattern (a
    // single <pattern> cannot change its baked stroke per shape). This is the SVG twin of an entry in the PDF
    // backend's `_stencilSources`: an uncoloured cell kept apart from the patterns that are really registered.
    struct StencilCell
    {
        float  width;   // cell width in millimeters
        float  height;  // cell height in millimeters
        string content; // the captured markup of one cell, placeholders still in it
    }
    StencilCell _stencilCell;
    // An empty cell *is* the state "no stencil pattern is installed": every site that installs a coloured pattern
    // or a plain colour clears the whole _stencilCell, so no separate flag is needed and a stale cell can never
    // be mistaken for an installed stencil.
    bool patternIsStencil() => _stencilCell.content.length > 0;

    /// Sentinel placed as the stroke of stencil tile paths; replaced with the contour colour at paint time. Chosen
    /// so it can never collide with a real SVG colour string produced by Brush.toSVGColor()/named colours.
    enum string stencilStrokePlaceholder = "__stencil__";
    /// Sentinel placed as the fill of stencil tile geometry (e.g. checkerboard squares drawn with fillRect);
    /// replaced with the contour's fill colour at paint time, mirroring the stroke placeholder above.
    enum string stencilFillPlaceholder = "__stencil_fill__";

    static struct PatternSVGInfo
    {
        string svgId;   // id referenced as url(#svgId) from the page body
        float width;    // cell width in millimeters
        float height;   // cell height in millimeters
        string content; // the captured <path .../> elements of one cell
    }

    PatternSVGInfo[] _patterns;

    string _fontFace = "Helvetica";
    FontWeight _fontWeight = FontWeight.normal;
    FontStyle _fontStyle = FontStyle.normal;
    float _fontSize = convertPointsToMillimeters(11.0f);
    TextAlign _textAlign = TextAlign.start;
    TextBaseline _textBaseline = TextBaseline.alphabetic;

    // Hold state that can be `save`/`restore`.
    static struct State
    {
        // Note: State.init is the default value of the stack top

        /// Number of opened <g> currently.
        int openedNestedGroups  = 0; 

        /// Current fill style.
        string currentFill      = "#000";

        /// Current stroke style.
        string currentStroke    = "#000";

        /// Current line width.
        float currentLineWidth  = 1;

        /// Current dash pattern.
        float[] dashSegments    = [];
        float dashOffset        = 0f;
    }
    State[] _stateStack;

    // return ref to current state
    alias st = currentState;
    ref State currentState()
    {
        assert(_stateStack.length > 0);
        return _stateStack[$-1];
    }

    void output(ubyte b)
    {
        _bytes ~= b;
    }

    void outputBytes(const(ubyte)[] b)
    {
        _bytes ~= b;
    }

    void output(string s)
    {
        _bytes ~= s.representation;
    }

    void endPage()
    {
        restore();
        assert(_stateStack.length == 1);
    }

    void beginPage()
    {
        _patternFill = null;
        _stencilCell = StencilCell.init;
        _stateStack ~= st;
        st.openedNestedGroups++;
        output(format(`<g transform="translate(0,%s)">`, convertFloatToText(_pageHeightMm * (_numberOfPage-1))));
    }

    void end()
    {
        if (_finished)
            throw new SVGException("SVGDocument already finalized.");

        assert(!_inTile, "a tile was left open (beginTile without endTile)");
        _finished = true;

        endPage();
        output(`</svg>`);
    }

    string getHeader()
    {
        float heightInMm = _pageHeightMm * _numberOfPage;
        return getXMLHeader()
            ~ format(`<svg xmlns="http://www.w3.org/2000/svg" xmlns:svg="http://www.w3.org/2000/svg" xmlns:xlink= "http://www.w3.org/1999/xlink"`
                     ~` width="%smm" height="%smm" viewBox="0 0 %s %s" version="1.1">`,
                     convertFloatToText(_pageWidthMm), convertFloatToText(heightInMm), convertFloatToText(_pageWidthMm), convertFloatToText(heightInMm));
    }

    static struct FontSVGInfo
    {
        string svgFamilyName; // name used as family name in this SVG, doesn't have to be the real one
    }

    /// Associates with each open font information about
    /// the SVG embedding of that font.
    FontSVGInfo[OpenTypeFont] _fontSVGInfos;

    /// The fill reference used by the next painted shape: a tiling pattern's `url(#..)` when one is active,
    /// otherwise the current solid colour. Mirrors the PDF backend's "_fillStyleIsPattern".
    /// For a stencil tile the pattern is registered lazily here (at paint time) with its sentinel colours replaced
    /// by the contour's fill and stroke colours, so filled geometry follows the contour's fill colour and stroked
    /// geometry its stroke colour, instead of defaulting to black. Mirrors the PDF backend baking "rg"/"RG" tints.
    string effectiveFill()
    {
        if (patternIsStencil())
            return format(`url(#%s)`, registerPattern(_stencilCell.width, _stencilCell.height,
                bakeStencilColors(_stencilCell.content, st.currentFill, st.currentStroke)));
        return _patternFill.length ? _patternFill : st.currentFill;
    }

    /// Replace the sentinels in a stencil cell's content: filled geometry gets `fillColor`, stroked geometry
    /// `strokeColor`. The result is deduplicated by registerPattern, giving one <pattern> per distinct colour
    /// pair.
    string bakeStencilColors(string content, string fillColor, string strokeColor)
    {
        import std.array : replace;
        return content.replace(`fill="` ~ stencilFillPlaceholder ~ `"`, `fill="` ~ fillColor ~ `"`)
                      .replace(`stroke="` ~ stencilStrokePlaceholder ~ `"`, `stroke="` ~ strokeColor ~ `"`);
    }

    /// Register a captured tile as a pattern for <defs>, deduplicated by size and content.
    /// Returns: the SVG id to reference (e.g. "Pattern1"), or empty if `content` is empty.
    string registerPattern(float width, float height, string content)
    {
        foreach(ref p; _patterns)
            if (p.width == width && p.height == height && p.content == content)
                return p.svgId;

        PatternSVGInfo info;
        info.svgId = format("Pattern%d", _patterns.length + 1);
        info.width = width;
        info.height = height;
        info.content = content;
        _patterns ~= info;
        return _patterns[$-1].svgId;
    }

    // Generates the <defs> section.
    string getDefinitions()
    {
        string defs;
        defs ~=
        `<defs>` ~
            `<style type="text/css">` ~
                "<![CDATA[\n";

                // Embed this font into the SVG as a base64 data URI
                foreach(pair; _fontSVGInfos.byKeyValue())
                {
                    OpenTypeFont font = pair.key;
                    FontSVGInfo info = pair.value;

                    const(ubyte)[] fontContent = font.fileData;
                    const(char)[] base64font = Base64.encode(fontContent);
                    defs ~=
                        `@font-face` ~
                        `{` ~
                            `font-family: ` ~ info.svgFamilyName ~ `;`;

                    if (_options.embedFonts)
                        defs ~= `src: url('data:application/x-font-ttf;charset=utf-8;base64,` ~ base64font ~ `');`; 
                    else
                    {
                        /// Ref: MDN
                        /// "Specifies the name of a locally-installed font face using the local() function, 
                        ///  which uniquely identifies a single font face within a larger family."
                        string fullFontName = font.fullFontName();
                        assert(fullFontName !is null); // if false, it would mean not all font have this table and name and we have to chnge our method
                        defs ~= `src: local('` ~ fullFontName ~ `');`;
                    }
                        
                    defs ~= "}\n";
                }

        defs ~= `]]>`~
            `</style>`;

        // Tiling patterns collected by beginTile/endTile. patternUnits="userSpaceOnUse" makes width/height be in
        // the same millimetre user space as the page, so a cell of N mm tiles every N mm. The captured content is
        // already y-down path data (SVG's native convention), so no extra transform is needed inside the pattern.
        foreach(ref p; _patterns)
        {
            defs ~= format(`<pattern id="%s" patternUnits="userSpaceOnUse" width="%s" height="%s">`,
                p.svgId, convertFloatToText(p.width), convertFloatToText(p.height));
            defs ~= p.content;
            defs ~= `</pattern>`;
        }

        defs ~= `</defs>`;
        return defs;
    }

    // Ensure this font exist, generate a /name and give it back
    void getFont(string fontFamily,
                 FontWeight weight,
                 FontStyle style,
                 out string svgFamilyName,
                 out OpenTypeFont outFont)
    {
        auto otWeight = cast(OpenTypeFontWeight)weight;
        auto otStyle = cast(OpenTypeFontStyle)style;
        OpenTypeFont font = theFontRegistry().findBestMatchingFont(fontFamily, otWeight, otStyle);
        outFont = font;

        // is this font known already?
        FontSVGInfo* info = font in _fontSVGInfos;

        // lazily create the font object in the PDF
        if (info is null)
        {
            // Give a family name for this font
            FontSVGInfo f;
            f.svgFamilyName = format("f%d", cast(int)(_fontSVGInfos.length));
            _fontSVGInfos[font] = f;
            info = font in _fontSVGInfos;
            assert(info !is null);
        }

        svgFamilyName = info.svgFamilyName;
    }
}

private:

const(char)[] convertFloatToText(float f)
{
    char[] fstr = format("%f", f).dup;
    replaceCommaPerDot(fstr);
    return stripNumber(fstr);
}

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

// Verify SVG tiling (beginTile/endTile) emits a <pattern> in defs and references it from the painted shape.
unittest
{
    import std.algorithm : canFind;

    auto svg = new SVGDocument(210, 297);

    // Draw a hatched rectangle: define one cell with two diagonal strokes, then paint the shape with it.
    void drawHatchCell(IRenderingContext2D c)
    {
        c.lineWidth(0.25f);
        c.beginPath(0, 0);
        c.lineTo(3.8f, 3.8f);
        c.stroke();
        c.beginPath(3.8f, 0);
        c.lineTo(0, 3.8f);
        c.stroke();
    }

    svg.beginTile(3.8f, 3.8f);
    drawHatchCell(svg);
    svg.endTile();

    // The hatched shape itself: fill with the pattern, stroke its border in red. Because no colour was set inside
    // the tile it is a stencil, so the hatch must follow this contour (stroke) colour rather than default to black.
    svg.strokeStyle("#ff0000");
    svg.beginPath(10, 10);
    svg.lineTo(60, 10);
    svg.lineTo(60, 40);
    svg.closePath();
    svg.fillAndStrokeWinding();

    // A second identical tile must deduplicate to the same pattern id.
    svg.beginTile(3.8f, 3.8f);
    drawHatchCell(svg);
    svg.endTile();

    // After an explicit fillStyle, a following shape must NOT inherit the pattern (no leak).
    svg.fillStyle("#00ff00");
    svg.beginPath(70, 10);
    svg.lineTo(90, 10);
    svg.lineTo(90, 30);
    svg.closePath();
    svg.fill();

    string svgText = cast(string) svg.bytes;

    // A <pattern> with the cell size must be emitted in defs.
    assert(canFind(svgText, `<pattern id="Pattern1" patternUnits="userSpaceOnUse"`), "no Pattern1 element in defs");
    // The painted shape must reference the pattern as its fill.
    assert(canFind(svgText, `fill="url(#Pattern1)"`), "shape does not fill with url(#Pattern1)");
    // Deduplication: only one pattern element should exist despite two identical tiles.
    assert(!canFind(svgText, `"Pattern2"`), "identical tile was not deduplicated");
    // The green shape after an explicit fillStyle must use the colour, proving the pattern did not leak.
    assert(canFind(svgText, `fill="rgba(0,255,0,1.000000)"`), "explicit fillStyle after a tile was overridden by the pattern");

    // No colour was set inside the tile, so it is a stencil: at paint time its cell paths must be emitted with the
    // contour (stroke) colour baked into the pattern, not "currentColor" (which most SVG renderers resolve to black
    // inside <pattern> content). This matches the PDF backend tinting PaintType 2 from the contour's stroke colour,
    // so both backends agree when no style is set inside the tile (the hatch follows the contour, not black).
    assert(!canFind(svgText, `stroke="currentColor"`), "stencil tile paths still used currentColor");
    assert(!canFind(svgText, `"__stencil__"`), "stencil placeholder was not replaced at paint time");
    // The pattern content must carry the red contour colour as its baked stroke.
    assert(canFind(svgText, `stroke="rgba(255,0,0,1.000000)"`), "stencil pattern did not bake the contour stroke colour");
}

// A tile cell brackets its drawing with its own state frame (beginTile pushes, endTile pops). This checks the two
// consequences: (1) a transform used *inside* the cell opens a `<g>` that endTile closes inside the <pattern>, so
// the group count cannot leak into the page state, and (2) the page's line width and dash pattern survive the
// fresh-state defaults the cell is primed with.
unittest
{
    import std.algorithm : canFind, count;

    auto svg = new SVGDocument(210, 297);
    svg.lineWidth(0.5f);
    svg.setLineDash([2, 1]);
    svg.strokeStyle("#ff0000");

    svg.beginTile(4, 4);
        svg.translate(1, 1); // opens a `<g>` that endTile must close inside the cell
        svg.beginPath(0, 0);
        svg.lineTo(4, 4);
        svg.stroke();
    svg.endTile();

    // Fill a contour with the pattern so the <pattern> is actually emitted in <defs>, then stroke one with the
    // page's own settings, which beginTile had to set aside.
    svg.beginPath(100, 100);
    svg.lineTo(140, 100);
    svg.lineTo(140, 140);
    svg.closePath();
    svg.fillAndStrokeWinding();

    string svgText = cast(string) svg.bytes;

    // The cell's `<g>` must be closed inside the pattern body, and the document must stay balanced.
    assert(canFind(svgText, `</g></pattern>`), "transform inside a tile was not closed inside the pattern");
    assert(count(svgText, "<g") == count(svgText, "</g>"), "unbalanced <g> markup around a tile");
    // Page paint state must be exactly what it was before beginTile.
    assert(canFind(svgText, `stroke-width=".5"`), "page line width was not restored after endTile");
    assert(canFind(svgText, `stroke-dasharray="2.000000 1.000000`), "page dash pattern was not restored after endTile");
}

// User save()/restore() pairs are legal inside a tile. The inner frame must restore the *cell's* state (the
// fresh-state defaults primed by beginTile), not the page's, and the page's own state must survive endTile.
unittest
{
    import std.algorithm : canFind;

    auto svg = new SVGDocument(210, 297);
    svg.lineWidth(7);
    svg.setLineDash([3, 3]);

    svg.beginTile(10, 10);
        svg.lineWidth(0.5f);
        svg.save();
            svg.lineWidth(2);
            svg.setLineDash([1, 1]);
            svg.beginPath(-5, 0);
            svg.lineTo(10, 15);
            svg.stroke(); // width 2, dashed
        svg.restore();
        svg.beginPath(0, -5);
        svg.lineTo(15, 10);
        svg.stroke(); // back to the cell's width .5 and no dash, not the page's 7 and [3,3]
    svg.endTile();

    // Paint a contour with the pattern (so the cell markup is emitted) using the page's restored settings.
    svg.beginPath(100, 100);
    svg.lineTo(160, 100);
    svg.lineTo(160, 160);
    svg.closePath();
    svg.fillAndStrokeWinding();

    string svgText = cast(string) svg.bytes;

    assert(canFind(svgText, `stroke-width="2" stroke-dasharray="1.000000 1.000000"`), "save() inside a tile did not apply");
    assert(canFind(svgText, `stroke-width=".5" stroke-dasharray=""`), "restore() inside a tile did not restore the cell's state");
    assert(canFind(svgText, `stroke-width="7"`), "page line width was not restored after endTile");
    assert(canFind(svgText, `stroke-dasharray="3.000000 3.000000"`), "page dash pattern was not restored after endTile");
}

// "What the page currently fills with" is page-level install state, so a colour set *inside* a cell that endTile
// then abandons (degenerate or empty cell) must not disturb it: the cell was never installed, and the page must
// keep filling with the pattern it already had. This holds for both halves of the install state — the coloured
// pattern reference below, and the pending stencil cell (see effectiveFill and _stencilCell).
unittest
{
    import std.algorithm : canFind;

    auto svg = new SVGDocument(210, 297);

    // A coloured cell: a colour is set inside the tile, so endTile registers it immediately and the page from now
    // on fills with url(#Pattern1).
    svg.beginTile(4, 4);
        svg.strokeStyle("#ff0000");
        svg.lineWidth(0.25f);
        svg.beginPath(0, 0);
        svg.lineTo(4, 4);
        svg.stroke();
    svg.endTile();

    // A cell abandoned at the size guard (zero width) — after it set a fill colour inside itself.
    svg.beginTile(0, 4);
        svg.fillStyle("#00ff00");
        svg.beginPath(0, 0);
        svg.lineTo(4, 4);
        svg.stroke();
    svg.endTile();

    // The page must still fill with the installed pattern: neither the abandoned cell's colour nor its absence
    // may reach the page.
    svg.beginPath(10, 10);
    svg.lineTo(30, 10);
    svg.lineTo(30, 30);
    svg.closePath();
    svg.fill();

    string svgText = cast(string) svg.bytes;
    assert(canFind(svgText, `<pattern id="Pattern1" patternUnits="userSpaceOnUse"`), "the installed cell was not registered");
    assert(canFind(svgText, `fill="url(#Pattern1)"`), "an abandoned cell dropped the fill pattern installed on the page");
    assert(!canFind(svgText, `"Pattern2"`), "the abandoned cell installed a pattern of its own");
}

