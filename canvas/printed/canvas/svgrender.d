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
        assert(_tileDepth == 0, "cannot save()/restore() while defining a tile (beginTile/endTile)");
        _stateStack ~= st;
    }

    /// Restore the graphical contect: transformation matrices.
    override void restore()
    {
        assert(_tileDepth == 0, "cannot save()/restore() while defining a tile (beginTile/endTile)");
        // if you crash here => too much restore() without save()
        assert(_stateStack.length > 1);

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
        assert(_tileDepth == 0, "cannot change pages while defining a tile (beginTile/endTile)");
        endPage();
        _numberOfPage += 1;
        beginPage();
    }

    override void fillStyle(Brush brush)
    {
        st.currentFill = brush.toSVGColor();
        if (_tileDepth > 0)
            _tileFillColor = st.currentFill; // use it for filled geometry emitted into the tile
        // An explicit fill style supersedes any tiling pattern installed by endTile, mirroring how the PDF
        // backend clears its "fill is a pattern" flag when a real colour is set. Clear both the coloured-pattern
        // reference and any pending stencil cell so neither leaks into later page drawing.
        _patternFill = null;
        if (_tileDepth == 0)
        {
            _patternIsStencil = false;
            _stencilBaseContent = null;
        }
        if (_tileDepth > 0)
            _tileSetColor = true; // a colour was chosen inside the tile -> bake it (coloured semantics)
    }

    override void fillStyle(const(char)[] color)
    {
        fillStyle(brush(color));
    }

    override void strokeStyle(Brush brush)
    {
        st.currentStroke = brush.toSVGColor();
        if (_tileDepth > 0)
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
        assert(_tileDepth == 0, "nested tiles are not supported");
        ++_tileDepth;

        // Park the page buffer and start a fresh one that will hold the pattern's content.
        _parkedBytes = _bytes;
        _bytes = null;
        _tileWidthMm = widthMm;
        _tileHeightMm = heightMm;

        // `fillRect`/`stroke()` read these fields when they emit each element. A PDF tile stream starts from a
        // fresh graphics state (default black fill/stroke, width 1, no dash), so prime the same defaults here
        // for parity — except that stencil geometry gets a sentinel colour instead of black: filled paths keep
        // `fill="__stencil_fill__"` and stroked paths `stroke="__stencil__"`, both replaced by the contour's
        // respective colour at paint time (see effectiveFill/bakeStencilColors). The page's own values are saved
        // and restored in endTile, mirroring how the PDF backend keeps its logical styles untouched across
        // beginTile/endTile.
        _savedFill = st.currentFill;
        _savedStroke = st.currentStroke;
        _savedLineWidth = st.currentLineWidth;
        _savedDashSegments = st.dashSegments;
        _savedDashOffset = st.dashOffset;
        st.currentFill = "#000";
        st.currentStroke = "#000";
        st.currentLineWidth = 1;
        st.dashSegments = [];
        st.dashOffset = 0f;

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
        assert(_tileDepth == 1, "endTile called without a matching beginTile");

        // Lift the pattern content out of _bytes and restore the parked page buffer.
        string tileContent = cast(string) _bytes;
        _bytes = _parkedBytes;
        _parkedBytes = null;
        --_tileDepth;

        // Remember whether this cell is a stencil (no colour set inside it): its paths were emitted with the
        // sentinel stroke and must be tinted with the contour colour at paint time. If a colour was set, the
        // colour is already baked into the tile content and the pattern can be registered now.
        bool patternIsStencil = !_tileSetColor;

        // Restore the page's paint settings that beginTile temporarily replaced with fresh-state defaults.
        st.currentFill = _savedFill;
        st.currentStroke = _savedStroke;
        st.currentLineWidth = _savedLineWidth;
        st.dashSegments = _savedDashSegments;
        st.dashOffset = _savedDashOffset;

        if (_tileWidthMm <= 0 || _tileHeightMm <= 0 || tileContent.length == 0)
            return; // degenerate/empty cell: keep the current fill rather than install a broken pattern

        if (patternIsStencil)
        {
            // Defer registration: keep the raw cell (with the sentinel stroke) so that at paint time we can bake
            // the contour's stroke colour into it and register one <pattern> per distinct colour. A single SVG
            // <pattern> cannot change its baked stroke per referencing shape, and currentColor inside pattern
            // content does not inherit from the referencing element in most renderers (it falls back to black).
            _stencilBaseContent = tileContent;
            _stencilBaseWidth = _tileWidthMm;
            _stencilBaseHeight = _tileHeightMm;
            _patternIsStencil = true;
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
        _patternIsStencil = false;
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
        string fillColor = _tileDepth > 0 ? _tileFillColor : st.currentFill;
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
        assert(_tileDepth == 0, "cannot draw text while defining a tile (beginTile/endTile)");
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
        string fillColor = _tileDepth > 0 ? _tileFillColor : effectiveFill();
        output(format(`<path d="%s" fill="%s"/>`, _currentPath, fillColor));
    }

    override void stroke()
    {
        // Inside a tile, use the tile's resolved stroke colour: the sentinel for a stencil (replaced by the
        // contour colour at paint time), or the explicit colour baked if one was set.
        string strokeColor = _tileDepth > 0 ? _tileStrokeColor : st.currentStroke;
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
        assert(_tileDepth == 0, "cannot draw an image while defining a tile (beginTile/endTile)");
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

    // Tiling (see beginTile/endTile): the page buffer parked while a tile is defined, its dimensions, and how
    // deep we are (0 = drawing on the page). Patterns collected for <defs>, deduplicated by content.
    ubyte[] _parkedBytes;
    float _tileWidthMm, _tileHeightMm;
    int _tileDepth;

    // Page paint settings saved while a tile is being defined, so beginTile can prime fresh-state defaults
    // (black/1/no-dash, matching a PDF pattern stream) without permanently clobbering the page's own values.
    string _savedFill;
    string _savedStroke;
    float _savedLineWidth;
    float[] _savedDashSegments;
    float _savedDashOffset;

    // Coloured-vs-stencil detection for the tile being defined (see beginTile/endTile): _tileSetColor becomes
    // true when fillStyle/strokeStyle is called inside the tile. _tileStrokeColor/_tileFillColor are the colours
    // used by paths emitted into the tile: sentinel placeholders until an explicit colour is set, then that
    // colour. Placeholders mark stencil geometry whose real colour is baked at paint time.
    bool _tileSetColor;
    string _tileStrokeColor = stencilStrokePlaceholder;
    string _tileFillColor = stencilFillPlaceholder;
    // Whether the currently installed pattern (_patternFill) is a stencil whose colour must be baked at paint time
    // from the contour's stroke colour (SVG cannot resolve currentColor inside <pattern> content reliably).
    bool _patternIsStencil;
    // For a stencil tile, the raw cell captured by endTile with the placeholder stroke, plus its size. The actual
    // <pattern> is registered lazily at paint time with the placeholder replaced by the contour colour, so each
    // distinct contour colour gets its own pattern (a single <pattern> cannot change its baked stroke per shape).
    string _stencilBaseContent;
    float _stencilBaseWidth, _stencilBaseHeight;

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
        _patternIsStencil = false;
        _stencilBaseContent = null;
        _stateStack ~= st;
        st.openedNestedGroups++;
        output(format(`<g transform="translate(0,%s)">`, convertFloatToText(_pageHeightMm * (_numberOfPage-1))));
    }

    void end()
    {
        if (_finished)
            throw new SVGException("SVGDocument already finalized.");

        assert(_tileDepth == 0, "a tile was left open (beginTile without endTile)");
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
        if (_patternIsStencil && _stencilBaseContent.length)
            return format(`url(#%s)`, registerPattern(_stencilBaseWidth, _stencilBaseHeight,
                bakeStencilColors(_stencilBaseContent, st.currentFill, st.currentStroke)));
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
