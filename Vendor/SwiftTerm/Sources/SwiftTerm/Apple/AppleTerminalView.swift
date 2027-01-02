//
//  AppleTerminalView.swift
//
// Shared code for UIKit and Appkit for the terminal view
//
//  Created by Miguel de Icaza on 4/21/20.
//
#if os(macOS) || os(iOS) || os(visionOS)
import Foundation
import CoreGraphics
import CoreText
#if canImport(ImageIO)
import ImageIO
#endif
import SwiftUI

#if os(iOS) || os(visionOS)
import UIKit
typealias TTColor = UIColor
typealias TTFont = UIFont
typealias TTRect = CGRect
typealias TTBezierPath = UIBezierPath
public typealias TTImage = UIImage
#endif

#if os(macOS)
import AppKit
typealias TTColor = NSColor
typealias TTFont = NSFont
typealias TTRect = CGRect
typealias TTBezierPath = NSBezierPath
public typealias TTImage = NSImage
#endif

/// Immutable font/grid values required by the decoration rasterizer. A worker
/// never consults a view, screen, font set or appearance while drawing.
struct TerminalDecorationMetrics {
    let scale: CGFloat
    let cellWidth: CGFloat
    let underlinePosition: CGFloat
    let underlineThickness: CGFloat
    var amplitude:CGFloat = 0
    var cycles:CGFloat = 1
    var strike:CGFloat = 4
    var strikeWidth:CGFloat = 1
    var bottom:CGFloat = -128
    var top:CGFloat = 128
}

/// Calls from native drawing and immutable GPU frames remain independent.
/// Worker attributes contain concrete, main-resolved sRGB colors only.
func drawTerminalRunDecoration(_ attributes: [NSAttributedString.Key:Any],from start: CGPoint,toX end: CGFloat,
                               patternOffset: CGFloat,metrics: TerminalDecorationMetrics,defaultColor: CGColor,antialias: Bool = true,in currentContext: CGContext) {
    guard end > start.x else { return }
    if attributes[.strikethroughStyle] != nil {
        currentContext.saveGState()
        currentContext.setFillColor(defaultColor)
        currentContext.fill(CGRect(x:start.x,y:start.y+metrics.strike-metrics.strikeWidth/2,width:end-start.x,height:metrics.strikeWidth))
        currentContext.restoreGState()
    }
    guard attributes[.underlineStyle] != nil else { return }
    currentContext.saveGState()
    defer { currentContext.restoreGState() }
    let scale = metrics.scale
    let nativeStyle = NSUnderlineStyle(rawValue: attributes[.underlineStyle] as? Int ?? 1)
    let requested = (attributes[NSAttributedString.Key("SwiftTermUnderlineStyle")] as? Int).flatMap(Attribute.UnderlineStyle.init(rawValue:))
    let style = requested ?? (nativeStyle.contains(.patternDash) ? .dashed : .single)
    let color = (attributes[.underlineColor] as? TTColor)?.cgColor ?? defaultColor
    let thickness = max(round(scale * metrics.underlineThickness) / scale, 1 / scale)
    // Keep curve construction local in both native and atlas contexts. This
    // avoids different rounding at distant row origins with antialiasing off.
    currentContext.translateBy(x:start.x,y:start.y)
    let spanWidth = end-start.x
    // Set this before clipping so fractional run boundaries do not fade straight strokes.
    currentContext.setShouldAntialias(antialias && style == .curly)
    currentContext.clip(to:CGRect(x:0,y:metrics.bottom,width:spanWidth,height:metrics.top-metrics.bottom))
    let y = metrics.underlinePosition
    currentContext.setStrokeColor(color)
    currentContext.setLineWidth(thickness)
    currentContext.beginPath()
    switch style {
    case .curly:
        let amplitude = metrics.amplitude > 0 ? metrics.amplitude : max(1 / scale, thickness)
        // Use exact cell boundaries so fractional cell widths do not overlap.
        var x: CGFloat = 0
        while x < spanWidth {
            let width = min(metrics.cellWidth/max(1,metrics.cycles),spanWidth-x)
            currentContext.move(to:CGPoint(x:x,y:y))
            currentContext.addCurve(to:CGPoint(x:x+width/2,y:y),control1:CGPoint(x:x+width/6,y:y+amplitude*2),control2:CGPoint(x:x+width/3,y:y+amplitude*2))
            currentContext.addCurve(to:CGPoint(x:x+width,y:y),control1:CGPoint(x:x+width*2/3,y:y-amplitude*2),control2:CGPoint(x:x+width*5/6,y:y-amplitude*2))
            x += width
        }
    case .single, .double, .dotted, .dashed:
        // One path for the entire cell span, independent of shaping. Anchor
        // patterns to the row so font fallback and colour changes keep phase.
        if style == .dotted { currentContext.setLineDash(phase:patternOffset,lengths:[thickness,thickness*2]) }
        if style == .dashed { currentContext.setLineDash(phase:patternOffset,lengths:[thickness*3,thickness*2]) }
        currentContext.move(to:CGPoint(x:0,y:y))
        currentContext.addLine(to:CGPoint(x:spanWidth,y:y))
        if style == .double {
            currentContext.move(to:CGPoint(x:0,y:y-thickness-1))
            currentContext.addLine(to:CGPoint(x:spanWidth,y:y-thickness-1))
        }
    }
    currentContext.strokePath()
}

/// A rendered fragment that starts at a specific column and contains a run of
/// characters that all occupy the same number of columns.
struct PreparedViewRun {
    let attributes: [NSAttributedString.Key:Any]
    let font: TTFont
    let glyphs: [CGGlyph]
    let positions: [CGPoint]
    let startColumn: Int
    let endColumn: Int
    /// CoreText's source range is in UTF-16, independent of visual run order.
    let sourceRange: CFRange
}
/// The immutable inputs to shaping one complete attributed segment. The GPU
/// can reuse exact shaping results without changing native reference drawing.
struct ViewLineSegmentInput {
    let column: Int
    let characterCount: Int
    let attributedString: NSAttributedString
    let utf16Columns: [Int]
    let utf16Widths: [Int]
    let cellWidth: CGFloat
    func prepare() -> ViewLineSegment {
        ViewLineSegment(column:column,characterCount:characterCount,attributedString:attributedString,
                        utf16Columns:utf16Columns,utf16Widths:utf16Widths,cellWidth:cellWidth)
    }
}

/// An optional main-capture allocation budget. Native drawing passes nil.
/// Reserve before extending UTF16 maps/text so a rejected row never creates
/// an arbitrarily large temporary snapshot before the frame budget check.
final class ViewLineInputBudget {
    private var remaining: Int
    private(set) var rejected = false
    init(maximumBytes: Int) { remaining = max(0,maximumBytes) }
    func reserveCell() -> Bool { reserve(256) }
    func reserveText(utf16Count: Int,newSpan: Bool) -> Bool {
        let (units,overflow) = utf16Count.multipliedReportingOverflow(by:2+2*MemoryLayout<Int>.stride+128)
        let (bytes,additionOverflow) = units.addingReportingOverflow(newSpan ? 128:0)
        guard !overflow,!additionOverflow else { rejected = true;return false }
        return reserve(bytes)
    }
    private func reserve(_ bytes: Int) -> Bool {
        guard !rejected,bytes >= 0,bytes <= remaining else { rejected = true;return false }
        remaining -= bytes;return true
    }
}
/// Internal extraction controls also exercise each CoreText NULL-pointer
/// fallback without depending on a particular installed font's storage.
struct ViewRunPointerAccess: OptionSet {
    let rawValue: UInt8
    static let glyphs = Self(rawValue:1)
    static let positions = Self(rawValue:2)
    static let stringIndices = Self(rawValue:4)
    static let all: Self = [.glyphs,.positions,.stringIndices]
}
struct ViewLineSegment {
    let column: Int
    let characterCount: Int
    let attributedString: NSAttributedString
    let utf16Columns: [Int]
    let utf16Widths: [Int]
    let runs: [PreparedViewRun]
    init(input: ViewLineSegmentInput,runs: [PreparedViewRun]) {
        column = input.column; characterCount = input.characterCount; attributedString = input.attributedString
        utf16Columns = input.utf16Columns; utf16Widths = input.utf16Widths; self.runs = runs
    }
    var columnSpan: Int { zip(utf16Columns,utf16Widths).map(+).max().map { $0-column } ?? 0 }
    func column(atUTF16 index: Int) -> Int {
        guard index >= 0 else { return column }
        return index < utf16Columns.count ? utf16Columns[index] : column+columnSpan
    }
    init(column: Int,characterCount: Int,attributedString: NSAttributedString,utf16Columns: [Int],utf16Widths: [Int],cellWidth: CGFloat,
         directRunPointers: ViewRunPointerAccess = .all) {
        self.column = column; self.characterCount = characterCount; self.attributedString = attributedString
        self.utf16Columns = utf16Columns; self.utf16Widths = utf16Widths
        let line = CTLineCreateWithAttributedString(attributedString)
        var prepared: [PreparedViewRun] = []
        // The builder's map is ordered even for RTL text; CoreText reorders
        // its source indices, not this input map. Preserve the generic path
        // for callers supplying a custom, nonmonotonic map.
        let orderedColumns = zip(utf16Columns,utf16Columns.dropFirst()).allSatisfy { before,after in before <= after }
        withExtendedLifetime(line) { for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
            let count = CTRunGetGlyphCount(run)
            if count == 0 { continue }
            let attrs = CTRunGetAttributes(run) as? [NSAttributedString.Key:Any] ?? [:]
            let font = attrs[.font] as! TTFont
            // Prepared runs own their output. CoreText pointers only supply
            // reads during this live run; each getter may independently fail.
            let glyphs: [CGGlyph]
            if directRunPointers.contains(.glyphs),let pointer = CTRunGetGlyphsPtr(run) {
                glyphs = Array(UnsafeBufferPointer(start:pointer,count:count))
            } else {
                glyphs = Array(unsafeUninitializedCapacity:count) { storage,initialized in
                    CTRunGetGlyphs(run,CFRange(),storage.baseAddress!)
                    initialized = count
                }
            }
            func withPositions(_ body: (UnsafePointer<CGPoint>) -> Void) {
                if directRunPointers.contains(.positions),let pointer = CTRunGetPositionsPtr(run) { body(pointer) }
                else {
                    withUnsafeTemporaryAllocation(of:CGPoint.self,capacity:count) { storage in
                        CTRunGetPositions(run,CFRange(),storage.baseAddress!)
                        body(UnsafePointer(storage.baseAddress!))
                    }
                }
            }
            func withIndices(_ body: (UnsafePointer<CFIndex>) -> Void) {
                if directRunPointers.contains(.stringIndices),let pointer = CTRunGetStringIndicesPtr(run) { body(pointer) }
                else {
                    withUnsafeTemporaryAllocation(of:CFIndex.self,capacity:count) { storage in
                        CTRunGetStringIndices(run,CFRange(),storage.baseAddress!)
                        body(UnsafePointer(storage.baseAddress!))
                    }
                }
            }
            let sourceRange = CTRunGetStringRange(run)
            let sourceStart = min(utf16Columns.count,max(0,sourceRange.location))
            let sourceEnd = min(utf16Columns.count,max(sourceStart,sourceRange.location+sourceRange.length))
            let mappedSources = sourceStart..<sourceEnd
            let runLeft = mappedSources.map { utf16Columns[$0] }.min() ?? column
            let runRight = mappedSources.map { utf16Columns[$0]+utf16Widths[$0] }.max() ?? column
            let advance = CGFloat(CTRunGetTypographicBounds(run,CFRange(),nil,nil,nil))
            // Cursive joining depends on the original inter-glyph advances.
            // Fit the whole RTL run to its cells instead of separating its
            // glyphs at individual cell origins. Scale outlines and advances
            // together so Arabic connections and ligatures remain intact.
            let joined = !orderedColumns && CTRunGetStatus(run).contains(.rightToLeft) && advance > 0
            let runScale = joined ? CGFloat(runRight-runLeft)*cellWidth/advance:1
            var matrix = CGAffineTransform(scaleX:runScale,y:1)
            let renderFont = joined ? CTFontCreateCopyWithAttributes(font,0,&matrix,nil) as TTFont:font
            let orderedRun = !CTRunGetStatus(run).contains(.nonMonotonic)
            let positions = [CGPoint](unsafeUninitializedCapacity:count) { storage,initialized in
                withPositions { rawPositions in withIndices { indices in
                    // Monotonic indices can descend (RTL). Valid endpoints
                    // bound all source indices, so equal mapped columns stay
                    // contiguous in either direction.
                    let firstSource = indices[0],lastSource = indices[count-1]
                    let contiguous = orderedRun && orderedColumns &&
                        firstSource >= 0 && lastSource >= 0 &&
                        firstSource < utf16Columns.count && lastSource < utf16Columns.count
                    if joined {
                        let origin = rawPositions[0].x
                        for index in 0..<count {
                            storage[index] = CGPoint(x:CGFloat(runLeft)*cellWidth+(rawPositions[index].x-origin)*runScale,y:rawPositions[index].y)
                        }
                    } else if contiguous {
                        var lastColumn: Int?,firstX: CGFloat = 0
                        for index in 0..<count {
                            let col = utf16Columns[indices[index]],original = rawPositions[index]
                            if col != lastColumn { lastColumn = col;firstX = original.x }
                            storage[index] = CGPoint(x:CGFloat(col)*cellWidth+original.x-firstX,y:original.y)
                        }
                    } else {
                        var origins: [Int:CGFloat] = [:]
                        for index in 0..<count {
                            let source = indices[index],col = source >= 0 && source < utf16Columns.count ? utf16Columns[source] : column
                            let original = rawPositions[index],first = origins[col] ?? original.x
                            origins[col] = first
                            storage[index] = CGPoint(x:CGFloat(col)*cellWidth+original.x-first,y:original.y)
                        }
                    }
                } }
                initialized = count
            }
            let start = min(max(0,sourceRange.location),utf16Columns.count-1)
            let end = min(max(0,sourceRange.location+sourceRange.length-1),utf16Columns.count-1)
            let mapped = start <= end ? Array(start...end):[]
            let left = mapped.map { utf16Columns[$0] }.min() ?? column
            let right = mapped.map { utf16Columns[$0]+utf16Widths[$0] }.max() ?? column
            prepared.append(PreparedViewRun(attributes:attrs,font:renderFont,glyphs:glyphs,positions:positions,
                                            startColumn:left,endColumn:right,sourceRange:sourceRange))
        } }
        runs = prepared
    }
}

struct PowerlineRenderItem {
    let column: Int
    let columnWidth: Int
    let codePoint: Int32
    let foregroundColor: TTColor
}

struct ProtocolGlyphRenderItem {
    let column: Int
    let width: Int
    let glyph: ProtocolGlyph
    let color: TTColor
}

struct CellBackgroundRenderItem {
    let column: Int
    let columnWidth: Int
    let color: TTColor
}

// Holds the information used to render a line
struct ViewLineInfo {
    // Contains the generated segments for this line
    var segments: [ViewLineSegment]
    // contains an array of (image, column where the image was found)
    var images: [TerminalImage]?
    var kittyPlaceholders: [KittyPlaceholderCell]
    var blockElements: [BlockElementRenderItem]
    var boxDrawings: [BoxDrawingRenderItem]
    var powerline: [PowerlineRenderItem]
    var cellBackgrounds: [CellBackgroundRenderItem] = []
    var uniformBackground: TTColor? = nil
    var protocolGlyphs: [ProtocolGlyphRenderItem] = []
}

#if os(macOS)
struct CachedViewLine {
    let line: BufferLine
    let revision: UInt64
    let cols: Int
    let row: Int
    let selection: Range<Int>?
    let blinkVisible: Bool
    let info: ViewLineInfo
}
#endif

extension TerminalView {
    typealias CellDimension = CGSize
    
    func resetCaches ()
    {
        #if os(macOS)
        metalCaptureStyleGeneration &+= 1
        metalRenderController?.invalidate()
        lineRenderCache.removeAll(keepingCapacity:true)
        #endif
        self.attributes = [:]
        self.urlAttributes = [:]
        self.colors = Array(repeating: nil, count: 256)
        self.trueColors = [:]
    }
    
    // This is invoked when the font changes to recompute state
    func resetFont()
    {
        resetCaches()
        self.cellDimension = computeFontDimensions ()
        // A font change resizes the grid without resetting application modes.
        if !processSizeChange(newSize:frame.size) {
            terminalDelegate?.sizeChanged(source:self,newCols:terminal.cols,newRows:terminal.rows)
        }
        updateCaretView()
    }
    
    func updateCaretView ()
    {
        guard let caretView else { return }
        caretView.frame.size = CGSize(width: cellDimension.width, height: cellDimension.height)
        caretView.updateCursorStyle()
    }
    
    /// The frame used by the caretView
    public var caretFrame: CGRect {
        return caretView?.frame ?? CGRect.zero
    }
    
    func setupOptions(width: CGFloat, height: CGFloat)
    {
        resetCaches ()
        // Calculation assume that all glyphs in the font have the same advancement.
        // Get the ascent + descent + leading from the font, already scaled for the font's size
        self.cellDimension = computeFontDimensions ()
        
        let terminalOptions = TerminalOptions(cols: Int(width / cellDimension.width),
                                              rows: Int(height / cellDimension.height))
        
        if terminal == nil {
            terminal = Terminal(delegate: self, options: terminalOptions)
            terminal.rowsChangedOutsideFeed = { [weak self] origin in
                self?.restoreSelection(after: origin)
            }
            terminal.protocolGlyphSystemCoverage = { [weak self] code in
                guard let self,let scalar = UnicodeScalar(code) else { return false }
                let text = String(scalar),units = Array(text.utf16)
                let fallback = CTFontCreateForString(self.fontSet.normal,text as CFString,CFRange(location:0,length:units.count))
                var glyphs = [CGGlyph](repeating:0,count:units.count)
                return CTFontGetGlyphsForCharacters(fallback,units,&glyphs,units.count)
            }
        } else {
            terminal.options = terminalOptions
            terminal.setup(isReset: false)
        }
        terminal.backgroundColor = Color.defaultBackground
        terminal.foregroundColor = Color.defaultForeground

        selection = SelectionService(terminal: terminal)
        
        // Install carret view
        if caretView == nil {
            let v = CaretView(frame: CGRect(origin: .zero, size: CGSize(width: cellDimension.width, height: cellDimension.height)), cursorStyle: terminal.options.cursorStyle, terminal: self)
            addSubview(v)
            caretView = v
        } else {
            updateCaretView ()
        }
        
        search = SearchService (terminal: terminal)
        
        #if os(macOS)
        needsDisplay = true
        #else
        setNeedsDisplay(frame)
        #endif
    }

    /// Returns the underlying terminal emulator that the `TerminalView` is a view for
    public func getTerminal () -> Terminal
    {
        return terminal
    }
    
    /// This function computes the new columns and rows for the terminal when a pixel-size changes
    /// Returns true if this changed the number of columns/rows, false otherwise
    @discardableResult
    func processSizeChange (newSize: CGSize) -> Bool {
        let newRows = Int (newSize.height / cellDimension.height)
        let newCols = Int (getEffectiveWidth (size: newSize) / cellDimension.width)
        
        if newCols != terminal.cols || newRows != terminal.rows {
            let state = selection.captureResizeState()
            terminal.resize (cols: newCols, rows: newRows)
            selection.restoreResizeState(state)
            
            // These used to be outside
            accessibility.invalidate ()
            search.invalidate ()
            
            terminalDelegate?.sizeChanged (source: self, newCols: newCols, newRows: newRows)
           
            updateScroller()
            return true
        }
        return false
    }
    
    // Computes the font dimensions once font.normal has been set
    func computeFontDimensions () -> CellDimension
    {
        let lineAscent = CTFontGetAscent (fontSet.normal)
        let lineDescent = CTFontGetDescent (fontSet.normal)
        let lineLeading = CTFontGetLeading (fontSet.normal)
        var cellHeight = ceil(lineAscent + lineDescent + lineLeading)
        #if os(macOS)
        cellHeight = ceil(cellHeight * lineHeightMultiplier + 2*verticalPadding)
        #endif
        #if os(macOS)
        // The following is a more robust way of getting the largest ascii character width, but comes with a performance hit.
        // See: https://github.com/migueldeicaza/SwiftTerm/issues/286
        // var sizes = UnsafeMutablePointer<NSSize>.allocate(capacity: 95)
        // let ctFont = (font as CTFont)
        // var glyphs = (32..<127).map { CTFontGetGlyphWithName(ctFont, String(Unicode.Scalar($0)) as CFString) }
        // withUnsafePointer(to: glyphs[0]) { glyphsPtr in
        //     fontSet.normal.getAdvancements(NSSizeArray(sizes), forCGGlyphs: glyphsPtr, count: 95)
        // }
        // let cellWidth = (0..<95).reduce(into: 0) { partialResult, idx in
        //     partialResult = max(partialResult, sizes[idx].width)
        // }
        let glyph = fontSet.normal.glyph(withName: "W")
        let cellWidth = fontSet.normal.advancement(forGlyph: glyph).width
        #else
        let fontAttributes = [NSAttributedString.Key.font: fontSet.normal]
        let cellWidth = "W".size(withAttributes: fontAttributes).width
        #endif
        #if os(macOS)
        let adjustedWidth = cellWidth + characterSpacing + 2*horizontalPadding
        #else
        let adjustedWidth = cellWidth
        #endif
        return CellDimension(width: max (1, adjustedWidth), height: max (min (cellHeight, 8192), 1))
    }
    
    func mapColor (color: Attribute.Color, isFg: Bool, isBold: Bool, useBrightColors: Bool = true) -> TTColor
    {
        let defaultForeground = terminal.reverseVideo ? nativeBackgroundColor.withAlphaComponent(1) : nativeForegroundColor
        let defaultBackground = terminal.reverseVideo ? nativeForegroundColor.withAlphaComponent(1) : nativeBackgroundColor
        switch color {
        case .defaultColor:
            return isFg ? defaultForeground : defaultBackground
        case .defaultInvertedColor:
            return (isFg ? defaultForeground : defaultBackground).inverseColor()
        case .ansi256(let ansi):
            var midx: Int
            // if high - bright colors are enabled we will represent bold text by using more intense colors
            // otherwise we will reduce colors but use bold fonts
            if useBrightColors {
                #if os(macOS)
                let promote = isBold && brightenBold
                #else
                let promote = isBold
                #endif
                midx = ansi < 7 && promote ? Int(ansi)+8 : Int(ansi)
            } else {
                midx = ansi > 7 ? (Int (ansi) - 8) : Int(ansi)
            }
            if let c = colors [midx] {
                return c
            }
            let tcolor = terminal.ansiColors [midx]
            let newColor = TTColor.make (color: tcolor)
            colors [midx] = newColor
            return newColor
        case .trueColor(let r, let g, let b):
            if let tc = trueColors [color] {
                return tc
            }
            let newColor = TTColor.make(red: CGFloat (r) / 255.0,
                                        green: CGFloat (g) / 255.0,
                                        blue: CGFloat (b) / 255.0,
                                        alpha: 1.0)
            
            // Animated truecolour output can otherwise retain millions of colours.
            if trueColors.count >= 4096 { trueColors.removeAll(keepingCapacity: true) }
            trueColors [color] = newColor
            return newColor
        }
    }

    public func reverseVideoChanged(source: Terminal) { colorsChanged() }

    // Clears the cached state for colors and triggers a full display
    func colorsChanged ()
    {
        resetCaches()
        terminal.updateFullScreen ()
        queuePendingDisplay()
    }
    
    public func hostCurrentDirectoryUpdated (source: Terminal)
    {
        terminalDelegate?.hostCurrentDirectoryUpdate(source: self, directory: terminal.hostCurrentDirectory)
    }

    
    /// Installs the new colors as the default colors and recomputes the
    /// current and ansi palette.   This installs both the colors into the terminal
    /// engine and updates the UI accordingly.
    /// 
    /// - Parameter colors: this should be an array of 16 values that correspond to the 16 ANSI colors,
    /// if the array does not contain 16 elements, it will not do anything
    public func installColors (_ colors: [Color])
    {
        terminal.installPalette(colors: colors)
        self.colors = Array(repeating: nil, count: 256)
        self.colorsChanged()
    }
    
    public func colorChanged (source: Terminal, idx: Int?)
    {
        if let index = idx {
            colors [index] = nil
        } else {
            colors = Array(repeating: nil, count: 256)
        }
        colorsChanged ()
    }

    public func synchronizedOutputChanged (source: Terminal, active: Bool)
    {
        updateScroller()
        queuePendingDisplay()
    }

    public func setBackgroundColor(source: Terminal, color: Color) {
        // Can not implement this until I change the color to not be this struct
        nativeBackgroundColor = TTColor.make (color: color)
        colorsChanged()
    }
    
    public func setForegroundColor(source: Terminal, color: Color) {
        nativeForegroundColor = TTColor.make (color: color)
        colorsChanged()
    }
    
    /// Sets the color for the cursor block, and the text when it is under that cursor in block mode
    public func setCursorColor(source: Terminal, color: Color?, textColor: Color?) {
        if let setColor = color {
            caretColor = TTColor.make (color: setColor)
        } else {
            if let caretView {
                caretColor = caretView.defaultCaretColor
            }
        }
        if let setColor = textColor {
            caretTextColor = TTColor.make (color: setColor)
        } else {
            if let caretView {
                caretTextColor = caretView.defaultCaretTextColor
            }
        }
    }
    
    func getAttributedValue (_ attribute: Attribute, usingFg: TTColor, andBg: TTColor) -> [NSAttributedString.Key:Any]?
    {
        let flags = attribute.style
        var bg = andBg
        var fg = usingFg
        
        if flags.contains (.inverse) {
            swap (&bg, &fg)
        }
        
        var tf: TTFont
        #if os(macOS)
        let isBold = flags.contains(.bold) && usesBoldFont
        let isItalic = flags.contains(.italic) && usesItalicFont
        #else
        let isBold = flags.contains(.bold)
        let isItalic = flags.contains(.italic)
        #endif
        if isBold {
            if isItalic {
                tf = fontSet.boldItalic
            } else {
                tf = fontSet.bold
            }
        } else if isItalic {
            tf = fontSet.italic
        } else {
            tf = fontSet.normal
        }
        
        #if os(macOS)
        tf = styleFont(bold:isBold,italic:isItalic,faint:flags.contains(.dim)) ?? tf
        #endif
        var nsattr: [NSAttributedString.Key:Any] = [
            .font: tf,
            .ligature: 0,
            .kern: 0,
            .foregroundColor: fg,
            .backgroundColor: bg
        ]
        #if os(macOS)
        nsattr[.ligature] = usesLigatures ? 1 : 0
        #endif
        if flags.contains (.underline) {
            let underlineColor = attribute.underlineColor.map {
                mapColor(color: $0, isFg: true, isBold: flags.contains(.bold), useBrightColors: useBrightColors)
            } ?? fg
            nsattr [.underlineColor] = underlineColor
            nsattr [.underlineStyle] = attribute.underlineStyle == .double ? NSUnderlineStyle.double.rawValue : NSUnderlineStyle.single.rawValue
            nsattr [NSAttributedString.Key("SwiftTermUnderlineStyle")] = attribute.underlineStyle.rawValue
        }
        if flags.contains (.crossedOut) {
            nsattr [.strikethroughColor] = fg
            nsattr [.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        return nsattr
    }
    
    //
    // Shared by text and geometric cells, including inverse, bright and faint colours.
    private func hidesForeground(_ attr:Attribute) -> Bool {
        #if os(iOS) || os(visionOS)
        if attr.style.contains(.invisible) { return true }
        #endif
        return attr.style.contains(.blink) && !textBlinkVisible
    }

    func cellColors(_ attribute: Attribute) -> (foreground: TTColor, background: TTColor) {
        let fg = attribute.fg, bg = attribute.bg, flags = attribute.style
        let isBold = flags.contains(.bold), inverse = flags.contains(.inverse)
        var fgColor = mapColor (color: fg, isFg: true, isBold: isBold, useBrightColors: useBrightColors)
        var bgColor = mapColor(color:bg,isFg:false,isBold:false)
        // Resolve default colours in their original roles before swapping.
        if inverse {
            swap(&fgColor,&bgColor)
            fgColor = fgColor.withAlphaComponent(1)
            bgColor = bgColor.withAlphaComponent(1)
        }
        // Apply dim/faint attribute (SGR 2) - reduce color intensity
        if flags.contains(.dim) {
            #if os(macOS)
            switch faintColour {
            case "opacity": fgColor = fgColor.withAlphaComponent(fgColor.alphaComponent*0.5)
            case "unchanged": break
            default: fgColor = fgColor.dimmedColor()
            }
            #else
            fgColor = fgColor.dimmedColor()
            #endif
        }
        return (fgColor, bgColor)
    }

    // Given a vt100 attribute, return the NSAttributedString attributes used to render it.
    func getAttributes (_ attribute: Attribute, withUrl: Bool) -> [NSAttributedString.Key:Any]?
    {
        let flags = attribute.style
        let fg = attribute.fg
        
        if let result = withUrl ? urlAttributes [attribute] : attributes [attribute] {
            return result
        }
        
        var useBoldForBrightColor: Bool = false
        // if high - bright colors are disabled in settings we will use bold font instead
        if case .ansi256(let code) = fg, code > 7, !useBrightColors {
            useBoldForBrightColor = true
        }
        var tf: TTFont
        let isBold = flags.contains(.bold)
        #if os(macOS)
        let boldFont = (isBold || useBoldForBrightColor) && usesBoldFont
        let italicFont = flags.contains(.italic) && usesItalicFont
        #else
        let boldFont = isBold || useBoldForBrightColor
        let italicFont = flags.contains(.italic)
        #endif
        if boldFont {
            if italicFont {
                tf = fontSet.boldItalic
            } else {
                tf = fontSet.bold
            }
        } else if italicFont {
            tf = fontSet.italic
        } else {
            tf = fontSet.normal
        }
        
        #if os(macOS)
        tf = styleFont(bold:boldFont,italic:italicFont,faint:flags.contains(.dim)) ?? tf
        #endif
        let (fgColor, bgColor) = cellColors(attribute)
        var nsattr: [NSAttributedString.Key:Any] = [
            .font: tf,
            .foregroundColor: fgColor,
            .backgroundColor: bgColor
        ]
        #if os(macOS)
        nsattr[.ligature] = usesLigatures ? 1 : 0
        #endif
        if flags.contains (.underline) {
            let underlineColor = attribute.underlineColor.map {
                mapColor(color: $0, isFg: true, isBold: isBold, useBrightColors: useBrightColors)
            } ?? fgColor
            nsattr [.underlineColor] = underlineColor
            nsattr [.underlineStyle] = attribute.underlineStyle == .double ? NSUnderlineStyle.double.rawValue : NSUnderlineStyle.single.rawValue
            nsattr [NSAttributedString.Key("SwiftTermUnderlineStyle")] = attribute.underlineStyle.rawValue
        }
        if flags.contains (.crossedOut) {
            nsattr [.strikethroughColor] = fgColor
            nsattr [.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }

        if withUrl {
            if !flags.contains(.underline) {
                nsattr [.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDash.rawValue
                nsattr [.underlineColor] = fgColor
            }
            
            // Add to cache
            if urlAttributes.count >= 4096 { urlAttributes.removeAll(keepingCapacity: true) }
            urlAttributes [attribute] = nsattr
        } else {
            // Just add to cache
            if attributes.count >= 4096 { attributes.removeAll(keepingCapacity: true) }
            attributes [attribute] = nsattr
        }
        return nsattr
    }

    private func kittyImageFromRgba(bytes: [UInt8], width: Int, height: Int) -> TTImage? {
        let rgbColorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let data = Data(bytes)
        guard let providerRef = CGDataProvider(data: data as CFData) else {
            return nil
        }
        guard let cgimage = CGImage(width: width,
                                    height: height,
                                    bitsPerComponent: 8,
                                    bitsPerPixel: 32,
                                    bytesPerRow: width * 4,
                                    space: rgbColorSpace,
                                    bitmapInfo: bitmapInfo,
                                    provider: providerRef,
                                    decode: nil,
                                    shouldInterpolate: true,
                                    intent: .defaultIntent) else {
            return nil
        }
        return TTImage(cgImage: cgimage, size: CGSize(width: width, height: height))
    }

    func drawVirtualPlacements(_ lineInfo:ViewLineInfo,at lineOrigin:CGPoint,in context:CGContext,
                               placements virtualPlacementsByImageId:[UInt32:[KittyPlacementRecord]],
                               cache placeholderImageCache:inout [UInt32:TTImage]) {
        if !lineInfo.kittyPlaceholders.isEmpty {
            for placeholder in lineInfo.kittyPlaceholders {
                guard let records = virtualPlacementsByImageId[placeholder.imageId] else {
                    continue
                }
                guard let record = records.first(where: { record in
                    if placeholder.placementId != 0 && record.placementId != placeholder.placementId {
                        return false
                    }
                    return record.cols > placeholder.placeholderCol &&
                        record.rows > placeholder.placeholderRow &&
                        record.cols > 0 &&
                        record.rows > 0
                }) else {
                    continue
                }
                guard let image = kittyPlaceholderImage(imageId: placeholder.imageId, cache: &placeholderImageCache) else {
                    continue
                }

                let offsetScale = getImageScale()
                let offsetX = CGFloat(record.pixelOffsetX) / offsetScale
                let offsetY = CGFloat(record.pixelOffsetY) / offsetScale
                let placementOriginX = lineOrigin.x + CGFloat(placeholder.col - placeholder.placeholderCol) * cellDimension.width + offsetX
                let placementTopY = lineOrigin.y + CGFloat(placeholder.placeholderRow) * cellDimension.height
                let placementOriginY = placementTopY - CGFloat(record.rows - 1) * cellDimension.height + offsetY
                let placementRect = CGRect(x: placementOriginX,
                                           y: placementOriginY,
                                           width: CGFloat(record.cols) * cellDimension.width,
                                           height: CGFloat(record.rows) * cellDimension.height)
                if placementRect.width <= 0 || placementRect.height <= 0 {
                    continue
                }
                let imageRect = kittyAspectFitRect(imageSize: image.size, in: placementRect)
                let cellRect = CGRect(x: lineOrigin.x + CGFloat(placeholder.col) * cellDimension.width,
                                      y: lineOrigin.y,
                                      width: cellDimension.width,
                                      height: cellDimension.height)
                context.saveGState()
                context.clip(to: cellRect)
                image.draw(in: imageRect)
                context.restoreGState()
            }
        }

    }

    private func kittyPlaceholderImage(imageId: UInt32, cache: inout [UInt32: TTImage]) -> TTImage? {
        if let cached = cache[imageId] {
            return cached
        }
        guard let kittyImage = terminal.kittyGraphicsState.imagesById[imageId] else {
            return nil
        }
        let image: TTImage?
        switch kittyImage.payload {
        case .png(let data):
            image = Self.decodeInlineImage(data: data, terminal: terminal, useKittyLimits: true)
        case .rgba(let bytes, let width, let height):
            image = kittyImageFromRgba(bytes: bytes, width: width, height: height)
        }
        if let image {
            cache[imageId] = image
        }
        return image
    }

    private func kittyAspectFitRect(imageSize: CGSize, in rect: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, rect.width > 0, rect.height > 0 else {
            return rect
        }
        let scale = min(rect.width / imageSize.width, rect.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        return CGRect(x: rect.origin.x + (rect.width - width) / 2,
                      y: rect.origin.y + (rect.height - height) / 2,
                      width: width,
                      height: height)
    }
    
    //
    // Helper used by buildAttributedString to construct segments.
    //
    struct CellRunKey: Hashable {
        let attribute: Attribute
        let url: Bool
        let selected: Bool
        let hidden: Bool
        var overrideIndex:Int? = nil
    }
    fileprivate struct ViewLineSegmentBuilder {
        let column: Int
        let cellWidth: CGFloat
        private var nextColumn: Int
        private var attributedString = NSMutableAttributedString()
        private var pendingText = ""
        private var pendingKey: CellRunKey?
        private var pendingAttributes: [NSAttributedString.Key:Any] = [:]
        private var characterCount: Int = 0
        private var utf16Columns: [Int] = []
        private var utf16Widths: [Int] = []
        private let inputBudget: ViewLineInputBudget?
        private let bidi: TerminalBidiLayout?
        init(column: Int,cellWidth: CGFloat,inputBudget: ViewLineInputBudget? = nil,bidi: TerminalBidiLayout? = nil) {
            self.column = column; self.nextColumn = column; self.cellWidth = cellWidth
            self.inputBudget = inputBudget; self.bidi = bidi
        }
        
        var isEmpty: Bool {
            characterCount == 0
        }
        
        private mutating func flush() {
            guard !pendingText.isEmpty else { return }
            attributedString.append(NSAttributedString(string:pendingText,attributes:pendingAttributes))
            pendingText.removeAll(keepingCapacity:true)
        }
        mutating func append(text: String, attributes: [NSAttributedString.Key: Any], key: CellRunKey,width: Int) {
            let count = text.utf16.count
            if let inputBudget,!inputBudget.reserveText(utf16Count:count,newSpan:pendingKey != key) { return }
            utf16Columns.append(contentsOf:repeatElement(bidi?.visual(nextColumn) ?? nextColumn,count:count))
            utf16Widths.append(contentsOf:repeatElement(width,count:count))
            nextColumn += width
            if pendingKey != key { flush(); pendingKey = key; pendingAttributes = attributes }
            pendingText += text
            characterCount += 1
        }
        mutating func buildIfNeeded(preparing: ((ViewLineSegmentInput) -> ViewLineSegment)? = nil) -> ViewLineSegment? {
            guard !isEmpty else { return nil }
            flush()
            let input = ViewLineSegmentInput(column:column,characterCount:characterCount,attributedString:attributedString,
                                             utf16Columns:utf16Columns,utf16Widths:utf16Widths,cellWidth:cellWidth)
            return preparing?(input) ?? input.prepare()
        }
    }

    #if os(macOS)
    /// Main captures primitive cells and one concrete dictionary per style
    /// transition. Complete text, UTF16 maps and Foundation attributed storage
    /// are constructed later by the renderer, never by this ordinary path.
    func captureMetalTextRow(row: Int,line: BufferLine,cols: Int,maximumBytes: Int,
                             captureStyles: MetalTextCaptureStyles<CellRunKey>? = nil) -> MetalTextSnapshotResult {
        precondition(Thread.isMainThread)
        guard selectionInk == nil,line.sizedRuns == nil,line.renderMode == .single,line.images == nil,unicodeFonts.isEmpty else { return .fallback }
        guard let dimension = cellDimension,cols >= 0,cols <= line.count,
              dimension.width.isFinite,dimension.width > 0,maximumBytes >= 512 else { return .rejected }
        let model = terminal!,version = model.searchContentVersion,revision = line.renderRevision
        let generation = metalCaptureStyleGeneration,selection = selectedColumnsRange(row:row,cols:cols),blink = textBlinkVisible
        let scale = backingScaleFactor()
        var cells: [MetalTextSnapshot.Cell] = [],compounds: [String] = [],styles: [MetalTextSnapshot.Style] = []
        var backgrounds: [MetalRenderBackground] = []
        var estimated = 512,unitCount = 0,col = 0
        var lastKey: CellRunKey?,lastBlankKey: CellRunKey?,blankColor: SIMD4<Float>?
        var previousOriginal: [NSAttributedString.Key:Any]?
        var previousOriginalComparison: NSDictionary?,previousFrozenComparison: NSDictionary?
        var styleIndex = -1,effectiveStart = 0,effectiveLast = 0
        let limit = min(maximumBytes,MetalRenderFrame.maximumTextBytes)
        func reserve(_ amount: Int) -> Bool {
            guard amount >= 0,amount <= limit-estimated else { return false }
            estimated += amount;return true
        }
        // Compact blank lines can represent enormous logical widths without
        // allocating cells. Bound scan work before touching even their first
        // cell, including leading blanks that never produce shaped text.
        let (scanBytes,scanOverflow) = cols.multipliedReportingOverflow(by:64)
        guard !scanOverflow,reserve(scanBytes) else { return .rejected }
        func unchanged() -> Bool {
            model.searchContentVersion == version && line.renderRevision == revision &&
            metalCaptureStyleGeneration == generation && textBlinkVisible == blink &&
            selectedColumnsRange(row:row,cols:cols) == selection && cols <= line.count && cellDimension == dimension
        }
        func oversized(_ attributes: [NSAttributedString.Key:Any]?,first: Int,last: Int) -> Bool {
            guard attributes?[.underlineStyle] != nil else { return false }
            let width = CGFloat(last-first)*dimension.width*scale+ceil(dimension.width)*scale+2
            return width > 2048 || max(4,dimension.height*scale)*2 > 2048
        }
        let reader = line.cellReader()
        while col < cols {
            let cell = reader[col],width = max(1,Int(cell.width)),attribute = cell.attribute,url = cell.hasPayload
            let hidden = attribute.style.contains(.blink) && !blink
            let selected = isColumnSelected(selection,column:col,width:width)
            let key = CellRunKey(attribute:attribute,url:url,selected:selected,hidden:hidden)
            if model.protocolGlyphs[UInt32(bitPattern:cell.code)] != nil || TerminalBidiLayout.needsLayout(UInt32(bitPattern:cell.code)) || (!cell.isSimpleRune && model.getCharacter(for:cell).unicodeScalars.contains { TerminalBidiLayout.needsLayout($0.value) }) { return .fallback }
            // Keep all image/custom and DEC drawing on the proven main path.
            if customBlockGlyphs,
               (cell.code >= BoxDrawingRenderer.lowerBoundary && cell.code <= BlockElementMapping.upperBoundary ||
                (0xE0B0...0xE0B7).contains(cell.code)) { return .fallback }
            if !url,attribute.style.intersection([.underline,.crossedOut]).isEmpty,
               cells.isEmpty,(cell.code == 0 || cell.code == 32) {
                if lastBlankKey != key {
                    let colors = cellColors(attribute)
                    let color = selected ? selectedTextBackgroundColor:colors.background
                    blankColor = MetalRenderFrameCapture.rgba(MetalRenderFrameCapture.frozenColor(color))
                    lastBlankKey = key
                    guard unchanged() else { return .rejected }
                }
                if let color = blankColor,color.w > 0 {
                    if let previous = backgrounds.last,previous.column+previous.columnWidth == col,previous.color == color {
                        backgrounds[backgrounds.count-1] = MetalRenderBackground(column:previous.column,columnWidth:previous.columnWidth+width,color:color)
                    } else {
                        guard reserve(64) else { return .rejected }
                        backgrounds.append(MetalRenderBackground(column:col,columnWidth:width,color:color))
                    }
                }
                col += width;continue
            }
            if lastKey != key {
                let cached = captureStyles?.entries[key]
                let original: [NSAttributedString.Key:Any]
                let originalComparison: NSDictionary
                if let cached {
                    original = cached.original;originalComparison = cached.originalComparison
                } else {
                    guard let source = getAttributes(attribute,withUrl:url) else { return .fallback }
                    original = MetalTextSnapshot.attributes(source,selected:selected,selectionColor:selectedTextBackgroundColor,hidden:hidden)
                    originalComparison = NSDictionary(dictionary:original)
                }
                let sameOriginal = previousOriginalComparison?.isEqual(originalComparison) ?? false
                guard unchanged() else { return .rejected }
                if !sameOriginal {
                    guard reserve(3072) else { return .rejected }
                    let frozen = cached?.frozen ?? MetalRenderFrameCapture.frozenAttributes(original)
                    let frozenComparison = cached?.frozenComparison ?? NSDictionary(dictionary:frozen)
                    guard unchanged() else { return .rejected }
                    // Native append coalesces equal original dictionaries even
                    // across cell keys. Freeze exactly those effective spans.
                    if let fixed = previousFrozenComparison,fixed.isEqual(frozenComparison) { return .fallback }
                    if oversized(previousOriginal,first:effectiveStart,last:effectiveLast) { return .fallback }
                    effectiveStart = col
                    styles.append(MetalTextSnapshot.Style(attributes:frozen));styleIndex = styles.count-1
                    previousOriginal = original
                    previousOriginalComparison = originalComparison;previousFrozenComparison = frozenComparison
                    if cached == nil,let captureStyles,captureStyles.entries.count < captureStyles.maximumEntries {
                        captureStyles.entries[key] = .init(original:original,frozen:frozen,originalComparison:originalComparison,frozenComparison:frozenComparison)
                    }
                }
                lastKey = key
            }
            if var end = reader.byteSpanEnd(from:col,limit:cols) {
                if let selection {
                    if col < selection.lowerBound { end = min(end,selection.lowerBound) }
                    else if col < selection.upperBound { end = min(end,selection.upperBound) }
                }
                let count = end-col
                let unitBytes = 2+2*MemoryLayout<Int>.stride+128
                let (bytes,overflow) = count.multipliedReportingOverflow(by:unitBytes)
                guard count > 0,!overflow,reserve(bytes),count <= Int.max-unitCount else { return .rejected }
                unitCount += count
                // The prefix, selection and blank tail can occupy separate spans.
                // Reserve their cells together within the remaining row budget.
                if cells.isEmpty {
                    cells.reserveCapacity(count + min(cols-end,(limit-estimated)/unitBytes))
                } else {
                    cells.reserveCapacity(cells.count+count)
                }
                for column in col..<end {
                    let byte = reader.byte(at:column)
                    cells.append(MetalTextSnapshot.Cell(scalar:hidden || byte == 0 ? 32:UInt32(byte),
                                                       column:column,width:1,style:styleIndex,compound:-1))
                }
                effectiveLast = end-1;col = end
                continue
            }
            let scalar: UInt32,compound: Int,units: Int
            if hidden || cell.code == 0 {
                scalar = 32;compound = -1;units = 1
            } else if cell.code >= 0,cell.code <= 0x10FFFF,!(0xD800...0xDFFF).contains(cell.code) {
                scalar = UInt32(cell.code);compound = -1;units = scalar < 0x10000 ? 1:2
                if scalar == 0x10EEEE { return .fallback }
            } else {
                // Synthetic grapheme IDs are dereferenced only on main. The
                // packet owns this String even if the source terminal dies.
                let text = String(model.getCharacter(for:cell))
                if text.unicodeScalars.first?.value == 0x10EEEE { return .fallback }
                units = text.utf16.count
                let (bytes,overflow) = units.multipliedReportingOverflow(by:2)
                guard !overflow,bytes <= Int.max-32,reserve(bytes+32) else { return .rejected }
                scalar = 0;compound = compounds.count;compounds.append(text)
            }
            // Includes retained packet storage plus simultaneous worker UTF16,
            // maps, string/attribute and owned shaping-result allocations.
            let (textBytes,overflow) = units.multipliedReportingOverflow(by:2+2*MemoryLayout<Int>.stride+128)
            guard !overflow,reserve(textBytes),units <= Int.max-unitCount else { return .rejected }
            unitCount += units
            cells.append(MetalTextSnapshot.Cell(scalar:scalar,column:col,width:width,style:styleIndex,compound:compound))
            effectiveLast = col;col += width
        }
        guard unchanged() else { return .rejected }
        if oversized(previousOriginal,first:effectiveStart,last:effectiveLast) { return .fallback }
        var uniform: SIMD4<Float>?
        if cells.isEmpty {
            if backgrounds.isEmpty { uniform = .zero }
            else if backgrounds.count == 1,backgrounds[0].column == 0,backgrounds[0].columnWidth == cols { uniform = backgrounds[0].color }
        }
        return .text(MetalTextSnapshot(cells:cells,compounds:compounds,styles:styles,cellWidth:dimension.width,
                                       utf16Count:unitCount,estimatedBytes:estimated,cellBackgrounds:backgrounds,uniformBackground:uniform))
    }
    #endif

    //
    // Given a line of text with attributes, returns column-aware segments that can be drawn later.
    //
    func buildAttributedString (row: Int, line: BufferLine, cols: Int,
                                preparingSegments: ((ViewLineSegmentInput) -> ViewLineSegment)? = nil,
                                inputBudget: ViewLineInputBudget? = nil) -> ViewLineInfo
    {
        var segments: [ViewLineSegment] = []
        let selectionColumns = selectedColumnsRange(row: row, cols: cols)
        let bidi = bidiLayout(line:line,cols:cols)
        #if os(macOS)
        let identity = ObjectIdentifier(line)
        if preparingSegments == nil,inputBudget == nil,let cached = lineRenderCache[identity],cached.revision == line.renderRevision,cached.cols == cols,
           cached.selection == selectionColumns,cached.blinkVisible == textBlinkVisible,
           cached.row == row || cached.info.kittyPlaceholders.isEmpty { return cached.info }
        #endif
        var col = 0
        var builder: ViewLineSegmentBuilder?
        var kittyPlaceholders: [KittyPlaceholderCell] = []
        var previousPlaceholder: KittyPlaceholderCell?
        var previousPlaceholderAttribute: Attribute?
        var blockElements: [BlockElementRenderItem] = []
        var cellBackgrounds: [CellBackgroundRenderItem] = []
        var boxDrawings: [BoxDrawingRenderItem] = []
        var powerline: [PowerlineRenderItem] = []
        var protocolGlyphs: [ProtocolGlyphRenderItem] = []
        
        while col < cols {
            if let inputBudget,!inputBudget.reserveCell() { break }
            let ch: CharData = line[col]
            let width = max(1, Int(ch.width))
            let attr = ch.attribute
            let hasUrl = ch.hasPayload
            let isSpace = ch.code == 0 || ch.code == 32
            let blockRects = customBlockGlyphs && ch.code >= BlockElementMapping.lowerBoundary && ch.code <= BlockElementMapping.upperBoundary
                ? BlockElementMapping.rects(for: UInt32(ch.code)) : nil
            // Spaces and undecorated block elements need no font shaping. In
            // per-cell colour animations even the replacement spaces previously
            // produced thousands of CoreText attribute runs every frame.
            if !hasUrl && attr.style.intersection([.underline, .crossedOut]).isEmpty,
               (isSpace && builder == nil) || blockRects != nil {
                if let finished = builder?.buildIfNeeded(preparing:preparingSegments) { segments.append(finished) }
                builder = nil
                let colors = cellColors(attr)
                let background = isColumnSelected(selectionColumns, column: col, width: width)
                    ? selectedTextBackgroundColor : colors.background
                if background.cgColor.alpha > 0 { cellBackgrounds.append(CellBackgroundRenderItem(column: bidi?.visual(col) ?? col, columnWidth: width, color: background)) }
                let hide = hidesForeground(attr)
                if !isSpace, !hide, let rects = blockRects {
                    blockElements.append(BlockElementRenderItem(column: bidi?.visual(col) ?? col, columnWidth: width, rects: rects, foregroundColor: colors.foreground))
                }
                previousPlaceholder = nil; previousPlaceholderAttribute = nil
                col += width
                continue
            }
            guard let attributes = getAttributes(attr, withUrl: hasUrl) else {
                if let finished = builder?.buildIfNeeded(preparing:preparingSegments) {
                    segments.append(finished)
                }
                builder = nil
                previousPlaceholder = nil
                previousPlaceholderAttribute = nil
                col += width
                continue
            }
            
            if builder == nil {
                if let finished = builder?.buildIfNeeded(preparing:preparingSegments) {
                    segments.append(finished)
                }
                builder = ViewLineSegmentBuilder(column:col,cellWidth:cellDimension.width,inputBudget:inputBudget,bidi:bidi)
            }
            
            var currentAttributes = attributes
            let selected = isColumnSelected(selectionColumns, column: col, width: width)
            if selected {
                currentAttributes[.selectionBackgroundColor] = selectedTextBackgroundColor
                if let selectionInk { currentAttributes[.foregroundColor] = selectionInk }
            }
            
            if let bidi {
                let color = selected ? selectedTextBackgroundColor : (currentAttributes[.backgroundColor] as? TTColor ?? .clear)
                if color.cgColor.alpha > 0 { cellBackgrounds.append(CellBackgroundRenderItem(column:bidi.visual(col),columnWidth:width,color:color)) }
                currentAttributes.removeValue(forKey:.backgroundColor)
                currentAttributes.removeValue(forKey:.selectionBackgroundColor)
            }
            let character = ch.code == 0 ? " " : terminal.getCharacter(for: ch)

            let hideBlink = hidesForeground(attr)
            var runKey = CellRunKey(attribute:attr,url:hasUrl,selected:selected,hidden:hideBlink)
            #if os(macOS)
            if !unicodeFonts.isEmpty,let scalar = character.unicodeScalars.first,
               let index = unicodeFonts.firstIndex(where:{ $0.0.contains(scalar.value) && $0.1.coveredCharacterSet.contains(scalar) }) {
                currentAttributes[.font] = unicodeFonts[index].1
                runKey.overrideIndex = index
            }
            #endif
            // Blink suppresses foreground and decorations, never the cell background.
            // Emit a space so inverse, truecolor backgrounds and selected cells remain intact.
            if hideBlink || (ch.unused == 1 && line.sizedRuns != nil) {
                currentAttributes.removeValue(forKey:.underlineStyle)
                currentAttributes.removeValue(forKey:.strikethroughStyle)
                builder?.append(text:" ",attributes:currentAttributes,key:runKey,width:width)
                previousPlaceholder = nil; previousPlaceholderAttribute = nil
            } else if let glyph = terminal.protocolGlyphs[UInt32(bitPattern:ch.code)] {
                let followingBlank = col+1 < cols && [0,32].contains(line[col+1].code)
                let span = width > 1 ? width : (glyph.width == 2 && followingBlank ? 2:1)
                protocolGlyphs.append(ProtocolGlyphRenderItem(column:bidi?.visual(col) ?? col,width:span,glyph:glyph,color:(currentAttributes[.foregroundColor] as? TTColor) ?? nativeForegroundColor))
                builder?.append(text:" ",attributes:currentAttributes,key:runKey,width:width)
                previousPlaceholder = nil; previousPlaceholderAttribute = nil
            } else if runKey.overrideIndex == nil, customBlockGlyphs, (0xE0B0...0xE0B7).contains(ch.code) {
                let foreground = (currentAttributes[.foregroundColor] as? TTColor) ?? nativeForegroundColor
                powerline.append(PowerlineRenderItem(column: bidi?.visual(col) ?? col, columnWidth: width, codePoint: ch.code, foregroundColor: foreground))
                builder?.append(text: " ", attributes: currentAttributes,key:runKey,width:width)
                previousPlaceholder = nil
                previousPlaceholderAttribute = nil
            } else if runKey.overrideIndex == nil, customBlockGlyphs,
               ch.code >= BoxDrawingRenderer.lowerBoundary,
               ch.code <= BoxDrawingRenderer.upperBoundary {
                let fgColor = (currentAttributes[.foregroundColor] as? TTColor) ?? nativeForegroundColor
                boxDrawings.append(BoxDrawingRenderItem(column: bidi?.visual(col) ?? col,
                                                        columnWidth: width,
                                                        codePoint: UInt32(ch.code),
                                                        foregroundColor: fgColor))
                builder?.append(text: " ", attributes: currentAttributes,key:runKey,width:width)
                previousPlaceholder = nil
                previousPlaceholderAttribute = nil
            // Renders block elements independently of the font
            // U+2580...U+259F
            } else if runKey.overrideIndex == nil, customBlockGlyphs,
                      (ch.code >= BlockElementMapping.lowerBoundary && ch.code <= BlockElementMapping.upperBoundary),
                      let rects = BlockElementMapping.rects(for: UInt32(ch.code)) {
                let fgColor = (currentAttributes[.foregroundColor] as? TTColor) ?? nativeForegroundColor
                blockElements.append(BlockElementRenderItem(column: bidi?.visual(col) ?? col, columnWidth: width, rects: rects, foregroundColor: fgColor))
                builder?.append(text: " ", attributes: currentAttributes,key:runKey,width:width)
                previousPlaceholder = nil
                previousPlaceholderAttribute = nil
            } else if let placeholder = KittyPlaceholderDecoder.decode(character: character,
                                                                       attribute: attr,
                                                                       row: row,
                                                                       col: col,
                                                                       previous: previousPlaceholder,
                                                                       previousAttribute: previousPlaceholderAttribute) {
                kittyPlaceholders.append(placeholder)
                builder?.append(text: " ", attributes: currentAttributes,key:runKey,width:width)
                previousPlaceholder = placeholder
                previousPlaceholderAttribute = attr
            } else {
                builder?.append(text: String(character), attributes: currentAttributes,key:runKey,width:width)
                previousPlaceholder = nil
                previousPlaceholderAttribute = nil
            }
            
            col += width
        }
        
        if let finished = builder?.buildIfNeeded(preparing:preparingSegments) {
            segments.append(finished)
        }
        
        if bidi != nil {
            let sorted = cellBackgrounds.sorted { $0.column < $1.column }
            cellBackgrounds.removeAll(keepingCapacity:true)
            for item in sorted {
                if let previous = cellBackgrounds.last,previous.column+previous.columnWidth == item.column,previous.color == item.color {
                    cellBackgrounds[cellBackgrounds.count-1] = CellBackgroundRenderItem(column:previous.column,columnWidth:previous.columnWidth+item.columnWidth,color:item.color)
                } else { cellBackgrounds.append(item) }
            }
        }
        var info = ViewLineInfo(segments: segments,
                            images: line.images,
                            kittyPlaceholders: kittyPlaceholders,
                            blockElements: blockElements,
                            boxDrawings: boxDrawings,
                            powerline: powerline,
                            cellBackgrounds: cellBackgrounds,protocolGlyphs:protocolGlyphs)
        if protocolGlyphs.isEmpty,segments.isEmpty,kittyPlaceholders.isEmpty,blockElements.isEmpty,boxDrawings.isEmpty,powerline.isEmpty,line.images == nil {
            if cellBackgrounds.isEmpty { info.uniformBackground = .clear }
            else if let first = cellBackgrounds.first,first.column == 0,
                    cellBackgrounds.reduce(0, { $0+$1.columnWidth }) == cols,
                    cellBackgrounds.allSatisfy({ $0.color == first.color }) {
                info.uniformBackground = first.color
                info.cellBackgrounds = [CellBackgroundRenderItem(column:0,columnWidth:cols,color:first.color)]
            }
        }
        #if os(macOS)
        if preparingSegments == nil,inputBudget == nil {
            if lineRenderCache.count >= max(64,terminal.rows*3) { lineRenderCache.removeAll(keepingCapacity:true) }
            lineRenderCache[identity] = CachedViewLine(line:line,revision:line.renderRevision,cols:cols,row:row,selection:selectionColumns,blinkVisible:textBlinkVisible,info:info)
        }
        #endif
        return info
    }
    
    /// Returns the selection range for the specified row, if any.
    func selectedColumnsRange(row: Int, cols: Int) -> Range<Int>? {
        guard let selection = self.selection, selection.active else {
            return nil
        }

        let startRow = selection.start.row
        let endRow = selection.end.row
        let startCol = selection.start.col
        let endCol = selection.end.col

        var selectionRange: NSRange = .empty

        // single row
        if endRow == startRow && startRow == row {
            if startCol < endCol {
                let extra = endCol == terminal.cols-1 ? 1 : 0
                selectionRange = NSRange(location: startCol, length: endCol - startCol + extra)
            } else if startCol > endCol {
                selectionRange = NSRange(location: endCol, length: startCol - endCol)
            }
        } else if endRow > startRow {
            // first row
            if startRow == row && endRow > row {
                selectionRange = NSRange(location: startCol, length: cols - startCol)
            }

            // in between
            if startRow < row && endRow > row {
                selectionRange = NSRange(location: 0, length: cols)
            }

            // last row
            if startRow < row && endRow == row {
                let extra = endCol == terminal.cols-1 ? 1 : 0
                selectionRange = NSRange(location: 0, length: endCol + extra)
            }
        } else if endRow < startRow {
            // first row
            if endRow == row && startRow > row {
                selectionRange = NSRange(location: endCol, length: cols - endCol)
            }

            // in between
            if startRow > row && endRow < row {
                selectionRange = NSRange(location: 0, length: cols)
            }

            // last row
            if endRow < row && startRow == row {
                let extra = startCol == terminal.cols-1 ? 1 : 0
                selectionRange = NSRange(location: 0, length: startCol + extra)
            }
        }

        if selectionRange == .empty || selectionRange.length == 0 {
            return nil
        }

        let lowerBound = max(0, min(selectionRange.location, cols))
        let upperBound = max(lowerBound, min(cols, selectionRange.location + selectionRange.length))
        if lowerBound == upperBound {
            return nil
        }
        return lowerBound..<upperBound
    }
    
    func isColumnSelected(_ selectionRange: Range<Int>?, column: Int, width: Int) -> Bool {
        guard let selectionRange else {
            return false
        }
        let endColumn = column + width
        return selectionRange.lowerBound < endColumn && column < selectionRange.upperBound
    }

    func drawRunAttributes(_ run: PreparedViewRun, in currentContext: CGContext) {
        #if os(macOS)
        let metrics = decorationMetrics(backingScaleFactor())
        #else
        let scale = backingScaleFactor()
        let descent = ceil(CTFontGetDescent(fontSet.normal) + CTFontGetLeading(fontSet.normal))
        let thickness = max(1 / scale,round(scale * fontSet.underlineThickness()) / scale)
        // Leave room for the second stroke and the trough of a curly underline.
        let double = run.attributes[NSAttributedString.Key("SwiftTermUnderlineStyle")] as? Int == Attribute.UnderlineStyle.double.rawValue
        let inset = double ? 1 + thickness * 1.5 : thickness * 2
        let position = min(0,max(fontSet.underlinePosition(),inset - descent))
        let metrics = TerminalDecorationMetrics(scale:scale,cellWidth:cellDimension.width,
            underlinePosition:position,underlineThickness:thickness,strike:CTFontGetXHeight(fontSet.normal)/2,
            strikeWidth:thickness,bottom:-descent,top:cellDimension.height-descent)
        #endif
        let left = CGFloat(run.startColumn)*metrics.cellWidth
        #if os(macOS)
        let antialias = antialiasText
        #else
        let antialias = true
        #endif
        drawTerminalRunDecoration(run.attributes,from:CGPoint(x:left,y:0),toX:CGFloat(run.endColumn)*metrics.cellWidth,
                                  patternOffset:left,metrics:metrics,defaultColor:(run.attributes[.foregroundColor] as? TTColor ?? nativeForegroundColor).cgColor,antialias:antialias,in:currentContext)
    }

    private func alignToPixel(_ value: CGFloat, scale: CGFloat, rule: FloatingPointRoundingRule) -> CGFloat {
        guard scale > 0 else {
            return value
        }
        return (value * scale).rounded(rule) / scale
    }

    private func pixelAlignedRect(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let minX = alignToPixel(rect.minX, scale: scale, rule: .down)
        let maxX = alignToPixel(rect.maxX, scale: scale, rule: .up)
        let minY = alignToPixel(rect.minY, scale: scale, rule: .down)
        let maxY = alignToPixel(rect.maxY, scale: scale, rule: .up)
        return CGRect(x: minX,
                      y: minY,
                      width: max(0, maxX - minX),
                      height: max(0, maxY - minY))
    }

    func drawBlockElements(_ elements: [BlockElementRenderItem], lineOrigin: CGPoint, in context: CGContext) {
        guard !elements.isEmpty else {
            return
        }
        context.saveGState()
        let useAntialias = antiAliasCustomBlockGlyphs
        context.setShouldAntialias(useAntialias)
        context.setAllowsAntialiasing(useAntialias)

        let scale = backingScaleFactor()
        let cellHeight = cellDimension.height

        for element in elements {
            let cellWidth = cellDimension.width * CGFloat(element.columnWidth)
            let cellOrigin = CGPoint(x: lineOrigin.x + CGFloat(element.column) * cellDimension.width,
                                     y: lineOrigin.y)
            let xEighth = cellWidth / 8.0
            let yEighth = cellHeight / 8.0
            let baseAlpha = element.foregroundColor.cgColor.alpha

            for rect in element.rects {
                var drawRect = rect.rect(in: cellOrigin, xEighth: xEighth, yEighth: yEighth, cellHeight: cellHeight)
                if !useAntialias {
                    drawRect = pixelAlignedRect(drawRect, scale: scale)
                }
                if drawRect.width <= 0 || drawRect.height <= 0 {
                    continue
                }
                let resolvedAlpha = max(0, min(1, baseAlpha * rect.alpha.rawValue))
                let fillColor = element.foregroundColor.withAlphaComponent(resolvedAlpha)
                context.setFillColor(fillColor.cgColor)
                context.fill(drawRect)
            }
        }
        context.restoreGState()
    }

    // Powerline separators must meet the cell backgrounds, not the font's ascender/baseline.
    func drawPowerline(_ items: [PowerlineRenderItem], lineOrigin: CGPoint, in context: CGContext) {
        guard !items.isEmpty else { return }
        for item in items {
            let x = lineOrigin.x + CGFloat(item.column) * cellDimension.width
            let y = lineOrigin.y
            let w = cellDimension.width * CGFloat(item.columnWidth), h = cellDimension.height
            // Match the hard raster edge of adjacent cell backgrounds. Keep the sloping
            // separator edges antialiased, but place the closed base outside the clip.
            let pixelX = 1 / max(1,abs(context.ctm.a))
            let pixelY = 1 / max(1,abs(context.ctm.d))
            let filled = [Int32(0xE0B0),0xE0B2,0xE0B4,0xE0B6].contains(item.codePoint)
            let left = filled ? floor(x/pixelX)*pixelX:x
            let right = filled ? ceil((x+w)/pixelX)*pixelX:x+w
            let bottom = filled ? floor(y/pixelY)*pixelY:y
            let top = filled ? ceil((y+h)/pixelY)*pixelY:y+h
            let rect = CGRect(x:left,y:bottom,width:right-left,height:top-bottom)
            context.saveGState()
            context.clip(to: rect)
            context.setShouldAntialias(true)
            context.setFillColor(item.foregroundColor.cgColor)
            context.setStrokeColor(item.foregroundColor.cgColor)
            context.setLineWidth(max(1 / backingScaleFactor(), fontSet.underlineThickness()))
            let path = CGMutablePath()
            switch item.codePoint {
            case 0xE0B0, 0xE0B1:
                if item.codePoint == 0xE0B0 {
                    // Extend only the vertical join outside the clip. Moving the
                    // triangle's vertices left shortens both slopes at the join.
                    path.move(to:CGPoint(x:left-pixelX,y:bottom))
                    path.addLine(to:CGPoint(x:left,y:bottom))
                    path.addLine(to:CGPoint(x:right,y:(bottom+top)/2))
                    path.addLine(to:CGPoint(x:left,y:top))
                    path.addLine(to:CGPoint(x:left-pixelX,y:top))
                    path.closeSubpath(); context.addPath(path); context.fillPath()
                } else {
                    path.move(to:CGPoint(x:x,y:y));path.addLine(to:CGPoint(x:x+w,y:y+h/2));path.addLine(to:CGPoint(x:x,y:y+h))
                    context.addPath(path); context.strokePath()
                }
            case 0xE0B2, 0xE0B3:
                if item.codePoint == 0xE0B2 {
                    path.move(to:CGPoint(x:right+pixelX,y:bottom))
                    path.addLine(to:CGPoint(x:right,y:bottom))
                    path.addLine(to:CGPoint(x:left,y:(bottom+top)/2))
                    path.addLine(to:CGPoint(x:right,y:top))
                    path.addLine(to:CGPoint(x:right+pixelX,y:top))
                    path.closeSubpath(); context.addPath(path); context.fillPath()
                } else {
                    path.move(to:CGPoint(x:x+w,y:y));path.addLine(to:CGPoint(x:x,y:y+h/2));path.addLine(to:CGPoint(x:x+w,y:y+h))
                    context.addPath(path); context.strokePath()
                }
            case 0xE0B4, 0xE0B5:
                let ellipse = CGRect(x: x-w, y: y, width: w*2, height: h)
                if item.codePoint == 0xE0B4 { context.fillEllipse(in: ellipse) } else { context.strokeEllipse(in: ellipse) }
            case 0xE0B6, 0xE0B7:
                let ellipse = CGRect(x: x, y: y, width: w*2, height: h)
                if item.codePoint == 0xE0B6 { context.fillEllipse(in: ellipse) } else { context.strokeEllipse(in: ellipse) }
            default: break
            }
            context.restoreGState()
        }
    }

    func drawBoxDrawings(_ items: [BoxDrawingRenderItem], lineOrigin: CGPoint, in context: CGContext) {
        guard !items.isEmpty else {
            return
        }
        context.saveGState()
        context.setShouldAntialias(false)
        context.setAllowsAntialiasing(false)

        let scale = backingScaleFactor()
        let boxThicknessScale: CGFloat = 1.35
        let minThicknessPx = max(1, Int(round(scale)))
        let baseThicknessPx = max(minThicknessPx,
                                  Int(round(scale * fontSet.underlineThickness() * boxThicknessScale)))
        let baseCellHeightPx = max(1, Int(round(cellDimension.height * scale)))
        let cellHeight = CGFloat(baseCellHeightPx) / scale
        let lineOriginPxY = round(lineOrigin.y * scale)

        for item in items {
            // Snap each edge in the shared terminal grid, not the width before
            // multiplying by the column. Early rounding accumulates across wide TUIs.
            let leftPx = round((lineOrigin.x + CGFloat(item.column) * cellDimension.width) * scale)
            let rightPx = round((lineOrigin.x + CGFloat(item.column + item.columnWidth) * cellDimension.width) * scale)
            let cellWidth = max(1, rightPx - leftPx) / scale
            let cellOrigin = CGPoint(x: leftPx / scale,
                                     y: lineOriginPxY / scale)
            let baseAlpha = item.foregroundColor.cgColor.alpha
            let resolvedAlpha = max(0, min(1, baseAlpha))
            let color = item.foregroundColor.withAlphaComponent(resolvedAlpha)
            BoxDrawingRenderer.draw(codePoint: item.codePoint,
                                    in: context,
                                    cellOrigin: cellOrigin,
                                    cellSize: CGSize(width: cellWidth, height: cellHeight),
                                    scale: scale,
                                    color: color,
                                    baseThicknessPx: baseThicknessPx)
        }

        context.restoreGState()
    }

    
    // TODO: this should not render any lines outside the dirtyRect
    func drawTerminalContents (dirtyRect: TTRect, context: CGContext, bufferOffset: Int, onlyRow: Int? = nil, inkOnly: Bool = false)
    {
        let lineDescent = CTFontGetDescent(fontSet.normal)
        let lineLeading = CTFontGetLeading(fontSet.normal)
        var yOffset = ceil(lineDescent+lineLeading)
        #if os(macOS)
        yOffset = textBaseline
        #endif
        let displayBuffer = terminal.displayBuffer

        func calcLineOffset (forRow: Int) -> CGFloat {
            cellDimension.height * CGFloat (forRow-bufferOffset+1)
        }
        // draw lines
        #if os(iOS) || os(visionOS)
        // On iOS, we are drawing the exposed region
        let cellHeight = cellDimension.height
        let firstRow = Int (dirtyRect.minY/cellHeight)
        let lastRow = Int(dirtyRect.maxY/cellHeight)
        #else
        // On Mac, we are drawing the terminal buffer
        let cellHeight = cellDimension.height
        let boundsMaxY = bounds.maxY
        let firstRow = displayBuffer.yDisp+Int ((boundsMaxY-dirtyRect.maxY)/cellHeight)
        let lastRow = displayBuffer.yDisp+Int((boundsMaxY-dirtyRect.minY)/cellHeight)
        #endif

        let isAltBuffer = terminal.isCurrentBufferAlternate
        var virtualPlacementsByImageId: [UInt32: [KittyPlacementRecord]] = [:]
        if !terminal.kittyGraphicsState.placementsByKey.isEmpty {
            for record in terminal.kittyGraphicsState.placementsByKey.values where record.isVirtual && record.isAlternateBuffer == isAltBuffer {
                virtualPlacementsByImageId[record.imageId, default: []].append(record)
            }
        }
        var placeholderImageCache: [UInt32: TTImage] = [:]

        for row in (onlyRow ?? firstRow)...(onlyRow ?? lastRow) {
            if row < 0 {
                continue
            }
            if row >= displayBuffer.lines.count {
                continue
            }
            #if os(iOS) || os(visionOS)
            observeBlink(in:displayBuffer.lines[row])
            #endif
            let renderMode = displayBuffer.lines [row].renderMode
            let lineOffset = calcLineOffset(forRow: row)
            let lineOrigin = CGPoint(x: 0, y: frame.height - lineOffset)
            
            switch renderMode {
            case .single:
                break
            case .doubledDown:
                context.saveGState()
                let pivot = lineOrigin.y
                let lineRect = CGRect (origin: CGPoint (x: 0, y: lineOrigin.y), size: CGSize (width: bounds.width, height: cellDimension.height))
                context.clip(to: [lineRect])
                // Debug aid
                //  context.setFillColor(CGColor(red: 0, green: Double (row)/25.0, blue: 0, alpha: 1))
                // context.fill([lineRect])

                context.translateBy(x: 0, y: pivot)
                context.scaleBy (x: 2, y: 2)
                context.translateBy(x: 0, y: -pivot)

            case .doubledTop:
                context.saveGState()
                let pivot = lineOrigin.y + cellDimension.height
                let lineRect = CGRect (origin: CGPoint (x: 0, y: lineOrigin.y), size: CGSize (width: bounds.width, height: cellDimension.height))

                context.clip(to: [lineRect])
                
                // Debug Aid
                //context.setFillColor(CGColor(red: Double (row)/25.0, green: 0, blue: 0, alpha: 1))
                //context.fill([lineRect])

                context.translateBy(x: 0, y: pivot)
                context.scaleBy (x: 2, y: 2)
                context.translateBy(x: 0, y: -pivot)
                
            case .doubleWidth:
                context.saveGState()
                context.scaleBy (x: 2, y: 1)
            }
            #if false
            // This optimization is useful, but only if we can get proper exposed regions
            // and while it works most of the time with the BigSur change, there is still
            // a case where we just get full exposes despite requesting only a line
            // repro: fill 300 lines, then clear screen then repeatedly output commands
            // that produce 3-5 lines of text: while we send AppKit the right boundary,
            // AppKit still send everything.  
            let lineRect = CGRect (origin: lineOrigin, size: CGSize (width: bounds.width, height: cellDimension.height))
            
            if !lineRect.intersects(dirtyRect) {
                //print ("Skipping row \(row) because it does nto intersect")
                continue
            } 
            #endif
            let line = displayBuffer.lines [row]
            let lineInfo = buildAttributedString(row: row, line: line, cols: displayBuffer.cols)
            let rowBase = lineOrigin.y + cellDimension.height
            var underTextImages: [AppleImage] = []
            var overTextKittyImages: [AppleImage] = []
            var otherImages: [AppleImage] = []
            if !inkOnly,let images = lineInfo.images {
                for basicImage in images {
                    guard let image = basicImage as? AppleImage else {
                        continue
                    }
                    if image.kittyIsKitty {
                        if image.kittyZIndex < 0 {
                            underTextImages.append(image)
                        } else {
                            overTextKittyImages.append(image)
                        }
                    } else {
                        otherImages.append(image)
                    }
                }
                let sortKitty: (AppleImage, AppleImage) -> Bool = { lhs, rhs in
                    if lhs.kittyZIndex != rhs.kittyZIndex {
                        return lhs.kittyZIndex < rhs.kittyZIndex
                    }
                    let leftId = lhs.kittyImageId ?? 0
                    let rightId = rhs.kittyImageId ?? 0
                    return leftId < rightId
                }
                underTextImages.sort(by: sortKitty)
                overTextKittyImages.sort(by: sortKitty)
            }

            for segment in lineInfo.segments {
                guard segment.attributedString.length > 0 else {
                    continue
                }
                
                for run in segment.runs {
                    let runAttributes = run.attributes
                    let startColumn = run.startColumn
                    let endColumn = run.endColumn
                    var backgroundColor: TTColor?
                    if runAttributes.keys.contains(.selectionBackgroundColor) {
                        backgroundColor = runAttributes[.selectionBackgroundColor] as? TTColor
                    } else if runAttributes.keys.contains(.backgroundColor) {
                        backgroundColor = runAttributes[.backgroundColor] as? TTColor
                    }
                    
                    if !inkOnly,let backgroundColor = backgroundColor, backgroundColor.cgColor.alpha > 0 {
                        let columnSpan = max(0, endColumn - startColumn)
                        if columnSpan > 0 {
                            context.saveGState ()
                            context.setShouldAntialias (false)
                            context.setLineCap (.square)
                            context.setLineWidth(0)
                            context.setFillColor(backgroundColor.cgColor)
                            
                            var rect = CGRect(
                                x: lineOrigin.x + (CGFloat(startColumn) * cellDimension.width),
                                y: lineOrigin.y,
                                width: CGFloat(columnSpan) * cellDimension.width,
                                height: cellDimension.height)
                            
                            #if (lastLineExtends)
                            if (row-displayBuffer.yDisp) >= displayBuffer.rows - 1 {
                                let missing = frame.height - (cellDimension.height + CGFloat(row) + 1)
                                rect.size.height += missing
                                rect.origin.y -= missing
                            }
                            #endif
                            
                            #if os(macOS)
                            // NSRect.fill() uses NSColor (set via NSColor.set()/setFill()),
                            // not CGContext's fill color. Must call setFill() before fill().
                            backgroundColor.setFill()
                            rect.fill()
                            #else
                            context.fill(rect)
                            #endif
                            context.restoreGState()
                        }
                    }
                }
            }

            if !inkOnly && !lineInfo.cellBackgrounds.isEmpty {
                context.saveGState()
                context.setShouldAntialias(false)
                for background in lineInfo.cellBackgrounds {
                    if background.color.cgColor.alpha == 0 { continue }
                    let rect = CGRect(x: lineOrigin.x + CGFloat(background.column) * cellDimension.width,
                                      y: lineOrigin.y, width: CGFloat(background.columnWidth) * cellDimension.width,
                                      height: cellDimension.height)
                    #if os(macOS)
                    background.color.setFill()
                    rect.fill()
                    #else
                    context.setFillColor(background.color.cgColor)
                    context.fill(rect)
                    #endif
                }
                context.restoreGState()
            }

            #if os(macOS)
            if !inkOnly,let underlay = playbackUnderlays[row-displayBuffer.yDisp] {
                context.draw(underlay,in:CGRect(origin:lineOrigin,size:CGSize(width:CGFloat(displayBuffer.cols)*cellDimension.width,height:cellDimension.height)))
            }
            #endif
            if !underTextImages.isEmpty {
                let offsetScale = getImageScale()
                for image in underTextImages {
                    let col = image.col
                    let offsetX = CGFloat(image.kittyPixelOffsetX) / offsetScale
                    let offsetY = CGFloat(image.kittyPixelOffsetY) / offsetScale
                    let rect = CGRect(x: CGFloat (col)*cellDimension.width + offsetX,
                                      y: rowBase - CGFloat (image.pixelHeight) + offsetY,
                                      width: CGFloat (image.pixelWidth),
                                      height: CGFloat (image.pixelHeight))
                    image.image.draw (in: rect)
                }
            }

            drawPowerline(lineInfo.powerline, lineOrigin: lineOrigin, in: context)

            if !lineInfo.boxDrawings.isEmpty {
                drawBoxDrawings(lineInfo.boxDrawings, lineOrigin: lineOrigin, in: context)
            }

            if !lineInfo.blockElements.isEmpty {
                drawBlockElements(lineInfo.blockElements, lineOrigin: lineOrigin, in: context)
            }

            #if os(macOS)
            context.setShouldAntialias(antialiasText)
            context.setAllowsAntialiasing(antialiasText)
            // Grayscale coverage is independent of foreground colour, so native
            // rendering and reusable GPU masks have identical antialiasing.
            context.setShouldSmoothFonts(false)
            context.setAllowsFontSmoothing(false)
            #else
            context.setShouldAntialias(true)
            context.setAllowsAntialiasing(true)
            #endif

            for segment in lineInfo.segments {
                guard segment.attributedString.length > 0 else {
                    continue
                }
                
                for run in segment.runs {
                    context.saveGState()
                    context.translateBy(x:lineOrigin.x,y:lineOrigin.y+yOffset)
                    let color = run.attributes[.foregroundColor] as? TTColor ?? nativeForegroundColor
                    context.setFillColor(color.cgColor)
                    #if os(macOS)
                    let colored = CTFontGetSymbolicTraits(run.font).contains(.traitColorGlyphs)
                    #else
                    let colored = false
                    #endif
                    context.saveGState()
                    #if os(macOS)
                    let positions:[CGPoint]
                    if pixelAligned {
                        let scale = backingScaleFactor()
                        positions = run.positions.map { p in
                            let y = lineOrigin.y+yOffset
                            return CGPoint(x:((p.x+horizontalPadding)*scale).rounded()/scale,y:((p.y+y)*scale).rounded()/scale-y)
                        }
                    } else {
                        context.translateBy(x:horizontalPadding,y:0)
                        positions = run.positions
                    }
                    #else
                    let positions = run.positions
                    #endif
                    if colored {
                        // Colour bitmap glyphs use a local zero glyph origin.
                        // Keep translation in the CTM consistently with the GPU atlas.
                        context.setFillColor(TTColor.white.cgColor)
                        for index in run.glyphs.indices {
                            context.saveGState()
                            context.translateBy(x:positions[index].x,y:positions[index].y)
                            var glyph = run.glyphs[index],origin = CGPoint.zero
                            CTFontDrawGlyphs(run.font,&glyph,&origin,1,context)
                            context.restoreGState()
                        }
                    } else {
                        run.glyphs.withUnsafeBufferPointer { glyphs in positions.withUnsafeBufferPointer { positions in
                            CTFontDrawGlyphs(run.font,glyphs.baseAddress!,positions.baseAddress!,glyphs.count,context)
                        } }
                    }
                    context.restoreGState()
                    drawRunAttributes(run,in:context)
                    context.restoreGState()
                }
            }

            #if os(macOS)
            if let runs = displayBuffer.lines[row].sizedRuns {
                drawSizedText(runs,line:displayBuffer.lines[row],row:row,origin:lineOrigin,context:context)
            }
            #endif
            for item in lineInfo.protocolGlyphs {
                context.saveGState(); context.setFillColor(item.color.cgColor)
                let span = CGRect(x:lineOrigin.x+CGFloat(item.column)*cellDimension.width,y:lineOrigin.y,width:CGFloat(item.width)*cellDimension.width,height:cellDimension.height)
                item.glyph.draw(in:context,span:span,baseline:lineOrigin.y+yOffset)
                context.restoreGState()
            }

            if !inkOnly && !lineInfo.kittyPlaceholders.isEmpty {
                drawVirtualPlacements(lineInfo,at:lineOrigin,in:context,placements:virtualPlacementsByImageId,cache:&placeholderImageCache)
            }
            if !overTextKittyImages.isEmpty {
                let offsetScale = getImageScale()
                for image in overTextKittyImages {
                    let col = image.col
                    let offsetX = CGFloat(image.kittyPixelOffsetX) / offsetScale
                    let offsetY = CGFloat(image.kittyPixelOffsetY) / offsetScale
                    let rect = CGRect(x: CGFloat (col)*cellDimension.width + offsetX,
                                      y: rowBase - CGFloat (image.pixelHeight) + offsetY,
                                      width: CGFloat (image.pixelWidth),
                                      height: CGFloat (image.pixelHeight))
                    image.image.draw (in: rect)
                }
            }
            if !otherImages.isEmpty {
                for image in otherImages {
                    let col = image.col
                    let rect = CGRect(x: CGFloat (col)*cellDimension.width,
                                      y: rowBase - CGFloat (image.pixelHeight),
                                      width: CGFloat (image.pixelWidth),
                                      height: CGFloat (image.pixelHeight))
                    image.image.draw (in: rect)
                }
            }
            switch renderMode {
            case .single:
                break
            case .doubledDown:
                context.restoreGState()
            case .doubledTop:
                context.restoreGState()
            case .doubleWidth:
                context.restoreGState()
            }
        }
        
#if os(macOS)
        // Fills gaps at the end with the default terminal background
        let box = CGRect (x: 0, y: 0, width: bounds.width, height: bounds.height.truncatingRemainder(dividingBy: cellHeight))
        if !inkOnly && dirtyRect.intersects(box) {
            nativeBackgroundColor.setFill()
            context.fill ([box])
        }
#elseif false
        // Currently the caller on iOS is clearing the entire dirty region due to the ordering of
        // font change sizes, but once we fix that, we should remove the clearing of the dirty
        // region in the calling code, and enable this code instead.
        let lineOffset = calcLineOffset(forRow: lastRow)
        let lineOrigin = CGPoint(x: 0, y: frame.height - lineOffset)

        let inter = dirtyRect.intersection(CGRect (x: 0, y: lineOrigin.y, width: bounds.width, height: cellHeight))
        if !inter.isEmpty {
            nativeBackgroundColor.setFill()
            context.fill ([inter])
        }
#endif
        
#if os(iOS) || os(visionOS)
        if selection.active {
            let start, end: Position

            func drawSelectionHandle (drawStart: Bool, row: Int) {
                let lineOffset = calcLineOffset(forRow: row)
                let lineOrigin = frame.height - lineOffset
                
                context.saveGState ()
                let start = CGPoint (
                    x: CGFloat(drawStart ? start.col : end.col) * columnWidth(at:row),
                    y: lineOrigin)
                let end = CGPoint(x: start.x, y: start.y + cellDimension.height)
                
                context.move(to: end)
                context.addLine(to: start)
                let size = 12.0
                let location = drawStart ? end : start
                
                let rect = CGRect (origin:
                                    CGPoint (x: location.x-(size/2.0),
                                             y: location.y - (drawStart ? 0.0 : size)),
                                   size: CGSize (width: size, height: size))
                context.addEllipse(in: rect)
                context.closePath()
                context.setLineWidth(2)
                selectionHandleColor.set ()
                //TTColor.systemBlue.set ()
                context.drawPath(using: .fillStroke)
                context.restoreGState()
            }
            
            // Normalize the selection start/end, regardless of where it started
            let sstart = selection.start
            let send = selection.end
            if Position.compare (sstart, send) == .before {
                start = sstart
                end = send
            } else {
                start = send
                end = sstart
            }
            
            drawSelectionHandle (drawStart: true, row: start.row)
            drawSelectionHandle (drawStart: false, row: end.row)
        }
#endif
    }
    
    /// Update visible area
    func updateDisplay (notifyAccessibility: Bool)
    {
        #if os(iOS) || os(visionOS)
        guard !displaySuspended else { pendingDisplay = false; return }
        #endif
        #if os(macOS)
        let now = DispatchTime.now().uptimeNanoseconds
        let keyboardEcho = consumeKeyboardEcho(now:now) && pendingDisplay
        lastDisplayUpdateNanoseconds = Self.outputRefreshTime(now:now, target:scheduledOutputTime,
                                                             interval:outputDisplayIntervalNanoseconds)
        scheduledOutputTime = nil
        #endif
        updateCursorPosition()
        guard let (rowStart, rowEnd) = terminal.getUpdateRange () else {
            if notifyUpdateChanges {
                let buffer = terminal.displayBuffer
                let y = buffer.yDisp+buffer.y
                terminalDelegate?.rangeChanged (source: self, startY: y, endY: y)
            }
            return
        }
        if notifyUpdateChanges {
            terminalDelegate?.rangeChanged (source: self, startY: rowStart, endY: rowEnd)
        }

        terminal.clearUpdateRange ()
                
        #if os(macOS)
        let baseLine = frame.height
        var region = CGRect (x: 0,
                             y: baseLine - (cellDimension.height + CGFloat(rowEnd) * cellDimension.height),
                             width: frame.width,
                             height: CGFloat(rowEnd-rowStart + 1) * cellDimension.height)
        
        // If we are the last line, we should also queue a refresh for the "remaining" bits at the
        // end which can be redrawn by large unicode
        if rowEnd == terminal.rows - 1 {
            let oh = region.height
            let oy = region.origin.y
            region = CGRect (x: 0, y: 0, width: frame.width, height: oh + oy)
        }
        if !keyboardEcho || !submitKeyboardEcho() { setNeedsDisplay(region) }
        #else
        // TODO iOS: need to update the code above, but will do that when I get some real
        // life data being fed into it.
        setNeedsDisplay(bounds)
        #endif
        
        pendingDisplay = false
        updateDebugDisplay ()
        
        if (notifyAccessibility) {
            accessibility.invalidate ()
            #if os(macOS)
            NSAccessibility.post (element: self, notification: .valueChanged)
            NSAccessibility.post (element: self, notification: .selectedTextChanged)
            #endif
        }
    }
    
    func updateCursorPosition(animate: Bool = true)
    {
        guard let caretView else { return }
        //let lineOrigin = CGPoint(x: 0, y: frame.height - (cellDimension.height * (CGFloat(terminal.buffer.y - terminal.buffer.yDisp + 1))))
        //caretView.frame.origin = CGPoint(x: lineOrigin.x + (cellDimension.width * CGFloat(terminal.buffer.x)), y: lineOrigin.y)
        let buffer = terminal.displayBuffer
        let vy = buffer.yBase + buffer.y
        
        if vy >= buffer.yDisp + buffer.rows {
            caretView.removeFromSuperview()
            return
        } else if terminal.cursorHidden == false && caretView.superview != self {
            addSubview(caretView)
        } else if terminal.cursorHidden == true && caretView.superview == self {
            caretView.removeFromSuperview()
        }
        let doublePosition = buffer.lines [vy].renderMode == .single ? 1.0 : 2.0
        #if os(iOS) || os(visionOS)
        let offset = (cellDimension.height * (CGFloat(buffer.y+(buffer.yBase))))
        let lineOrigin = CGPoint(x: 0, y: offset)
        #else
        let offset = (cellDimension.height * (CGFloat(buffer.y-(buffer.yDisp-buffer.yBase)+1)))
        let lineOrigin = CGPoint(x: 0, y: frame.height - offset)
        #endif
        let size = CGSize(width:cellDimension.width*doublePosition,height:cellDimension.height)
        if caretView.frame.size != size { caretView.frame.size = size }
        let visualColumn = bidiLayout(line:buffer.lines[vy],cols:buffer.cols)?.visual(buffer.x) ?? buffer.x
        let origin = CGPoint(x:lineOrigin.x + cellDimension.width * doublePosition * CGFloat(visualColumn),y:lineOrigin.y)
        #if os(macOS)
        let allowMotion = animate && !inLiveResize
        if springCursor && !allowMotion { caretView.layer?.removeAnimation(forKey:"motion") }
        if springCursor, allowMotion, caretView.frame.origin != origin, let layer = caretView.layer {
            let start = layer.presentation()?.position ?? layer.position
            caretView.frame.origin = origin
            if caretView.superview != nil,window?.isVisible == true,!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let spring = CASpringAnimation(keyPath:"position")
                spring.fromValue = start
                spring.toValue = layer.position
                spring.mass = 1
                spring.stiffness = 1550
                spring.damping = 62
                spring.duration = 0.16
                layer.add(spring,forKey:"motion")
            } else { layer.removeAnimation(forKey:"motion") }
        } else if caretView.frame.origin != origin { caretView.frame.origin = origin }
        // Keep geometry current for input methods while the caret is hidden.
        // Shape the glyph when the caret is attached again.
        if terminal.cursorHidden { return }
        #else
        caretView.frame.origin = origin
        #endif
        caretView.setText (ch: buffer.lines [vy][buffer.x])
    }
    
    // Does not use a default argument and merge, because it is called back
    func updateDisplay ()
    {
        updateDisplay (notifyAccessibility: true)
        updateDebugDisplay()
        pendingDisplay = false
    }
    
    //
    // Interactive output after idle is ready on the next main-queue turn.
    // On the normal screen, large log writes may arrive in several PTY
    // reads. Give the rest of the burst up to one millisecond to join
    // the first display request. Leave alternate screens alone. This
    // deadline never slides and does not delay parsing or terminal replies.
    //
    // It is also cheap, so should be called when new data has been posted or received.
    func queuePendingDisplay (bulkOutput: Bool = false)
    {
        #if os(iOS) || os(visionOS)
        guard !displaySuspended else { return }
        #endif
        #if os(macOS)
        if bulkOutput { keyboardInputTime = nil }
        #endif
        // throttle
        if !pendingDisplay {
            #if os(macOS)
            let interval = outputDisplayIntervalNanoseconds
            #else
            #if os(iOS)
            if window != nil, let link, window?.windowScene?.activationState == .foregroundActive {
                pendingDisplay = true
                link.isPaused = false
                return
            }
            #endif
            let interval: UInt64 = 16_670_000
            #endif
            let now = DispatchTime.now().uptimeNanoseconds
            #if os(macOS)
            let elapsed = now >= lastDisplayUpdateNanoseconds ? now-lastDisplayUpdateNanoseconds : interval
            let remaining = elapsed < interval ? interval-elapsed : 0
            let delay = max(remaining,
                            bulkOutput && coalesceOutputCallbacks && !terminal.isCurrentBufferAlternate ? 1_000_000 : 0)
            scheduledOutputTime = coalesceOutputCallbacks && remaining > 0 && delay == remaining ? now+delay : nil
            #else
            let delay = interval
            #endif
            pendingDisplay = true
            if delay == 0 { DispatchQueue.main.async(execute:updateDisplay) }
            else {
                DispatchQueue.main.asyncAfter(deadline:DispatchTime(uptimeNanoseconds:now+delay),execute:updateDisplay)
            }
        }
    }
    
    ///
    /// This takes a string returned by events (NSEvent or UIKey) as the 'charactersIngoringModifiers'
    /// and returns the control-version of that, and only applies to a handful of characters
    ///
    func applyControlToEventCharacters (_ ch: String) -> [UInt8]
    {
        let arr = [UInt8](ch.utf8)
        if arr.count == 1 {
            let ch = Character (UnicodeScalar (arr [0]))
            var value: UInt8
            switch ch {
            case "A"..."Z":
                value = (ch.asciiValue! - 0x40 /* - 'A' + 1 */)
            case "a"..."z":
                value = (ch.asciiValue! - 0x60 /* - 'a' + 1 */)
            case "\\":
                value = 0x1c
            case "_":
                value = 0x1f
            case "]":
                value = 0x1d
            case "[":
                value = 0x1b
            case "^", "6":
                value = 0x1e
            case " ":
                value = 0
            default:
                return []
            }
            return [value]
        }
        return []
    }
    /**
     * Returns the visible fraction of content; buffers without history return 0.
     */
    public var scrollThumbsize: CGFloat {
        get {
            let displayBuffer = terminal.displayBuffer
            if !displayBuffer.hasScrollback {
                return 0
            }
            
            // the thumb size is the proportion of the visible content of the
            // entire content but don't make it too small
            return max (CGFloat (displayBuffer.rows) / CGFloat (displayBuffer.lines.count), 0.01)
        }
    }
    
    /**
     * Gets a value indicating the relative position of the terminal viewport
     */
    public var scrollPosition: Double {
        get {
            let displayBuffer = terminal.displayBuffer
            if !displayBuffer.hasScrollback || displayBuffer.yDisp <= 0 {
                return 0
            }
            
            let maxScrollback = displayBuffer.lines.count - displayBuffer.rows
            if displayBuffer.yDisp >= maxScrollback {
                return 1
            }
            
            return Double (displayBuffer.yDisp) / Double (maxScrollback)
        }
    }
    
    /// <summary>
    /// Gets a value indicating whether or not the user can scroll the terminal contents
    /// </summary>
    public var canScroll: Bool {
        get {
            let displayBuffer = terminal.displayBuffer
            return displayBuffer.hasScrollback &&
                displayBuffer.lines.count > displayBuffer.rows
        }
    }
    
    public func scroll (toPosition: Double)
    {
        userScrolling = true
        let displayBuffer = terminal.displayBuffer
        let oldPosition = displayBuffer.yDisp
        
        let maxScrollback = displayBuffer.lines.count - displayBuffer.rows
        var newScrollPosition = Int (Double (maxScrollback) * toPosition)
        
        if newScrollPosition < 0 {
            newScrollPosition = 0
        }
        if newScrollPosition > maxScrollback {
            newScrollPosition = maxScrollback
        }

        if newScrollPosition != oldPosition {
            scrollTo(row: newScrollPosition)
        }
        userScrolling = false
    }
    
    func scrollTo (row: Int, notifyAccessibility: Bool = true)
    {
        let displayBuffer = terminal.displayBuffer
        terminal.userScrolling = row < displayBuffer.yBase
        if row != displayBuffer.yDisp {
            #if os(macOS)
            // Reject pre-scroll work immediately, before AppKit schedules the
            // replacement frame for this viewport on a later display pass.
            metalRenderController?.invalidateViewport()
            #endif
            terminal.setViewYDisp (row)
            
            // tell the terminal we want to refresh all the rows
            terminal.refresh (startRow: 0, endRow: terminal.rows)
            
            // do the display update
            updateDisplay (notifyAccessibility: notifyAccessibility)
            //selectionView.notifyScrolled(source: terminal)
            terminalDelegate?.scrolled (source: self, position: scrollPosition)
            updateScroller()
            setNeedsDisplay(frame)
        }
    }
    
    /// Scrolls the content of the terminal one page up
    public func pageUp()
    {
        if terminal.isDisplayBufferAlternate {
            send (EscapeSequences.cmdPageUp)
        } else {
            scrollUp (lines: terminal.rows)
        }
    }
    
    /// Scrolls the content of the terminal one page down
    public func pageDown ()
    {
        if terminal.isDisplayBufferAlternate {
            send (EscapeSequences.cmdPageDown)
        } else {
            scrollDown (lines: terminal.rows)
        }
    }

    /// Scrolls up the content of the terminal the specified number of lines
    public func scrollUp (lines: Int)
    {
        let newPosition = max (terminal.displayBuffer.yDisp - lines, 0)
        scrollTo (row: newPosition)
    }
    
    /// Scrolls down the content of the terminal the specified number of lines
    public func scrollDown (lines: Int)
    {
        let displayBuffer = terminal.displayBuffer
        let newPosition = max (0, min (displayBuffer.yDisp + lines, displayBuffer.lines.count - displayBuffer.rows))
        scrollTo (row: newPosition)
    }
      
    func feedPrepare() -> Buffer.RowOrigin
    {
        let state = terminal.displayBuffer.rowOrigin
        search.invalidate()
        #if !os(iOS)
        startDisplayUpdates()
        #endif
        return state
    }
    
    private func restoreSelection(after state: Buffer.RowOrigin) {
        selection.restoreOutputState(state)
        #if os(macOS)
        adjustSelectionDragAnchor(rowOffset: state.linesTop-terminal.displayBuffer.linesTop,
                                  bufferChanged: state.screen !== terminal.displayBuffer.screenIdentity)
        #endif
    }

    func feedFinish (_ state: Buffer.RowOrigin, bulkOutput: Bool = false)
    {
        restoreSelection(after: state)
        #if os(macOS)
        if terminalEffect != nil { scheduleEffectDecay() }
        #endif
        #if !os(iOS)
        suspendDisplayUpdates ()
        #endif
        queuePendingDisplay(bulkOutput:bulkOutput)
    }
    
    /// Sends data to the terminal emulator for interpretation, this can be invoked from a background thread
    public func feed (byteArray: ArraySlice<UInt8>)
    {
        let state = feedPrepare()
        terminal.feed (buffer: byteArray)
        feedFinish(state,bulkOutput:byteArray.count >= 1024)
    }
    
    /// Sends data to the terminal emulator for interpretation, this can be invoked from a background thread
    public func feed (text: String)
    {
        let state = feedPrepare()
        terminal.feed (text: text)
        feedFinish(state)
    }
         
    /**
     * Triggers a resize of the underlying terminal to the desired columsn and rows
     */
    public func resize (cols: Int, rows: Int)
    {
        terminal.resize (cols: cols, rows: rows)
        sizeChanged (source: terminal)
        terminal.softReset()
    }
    
    /**
     * Sends the specified slice of byte arrays to the program running under the terminal emulator
     * - Parameter data: the slice of an array to send to the client
     */
    public func send(data: ArraySlice<UInt8>)
    {
        ensureCaretIsVisible ()
        #if os(macOS)
        if !data.isEmpty { noteKeyboardSend() }
        #endif
        #if os(iOS) || os(visionOS)
        if TerminalView.textInputDebugEnabled {
            let previewBytes = data.prefix(32).map { String(format: "%02X", $0) }.joined(separator: " ")
            print("UITextInput[\(TerminalView.textInputLogCounter + 1)]: send bytes=\(data.count) [\(previewBytes)]")
            TerminalView.textInputLogCounter += 1
        }
        #endif
        #if os(iOS) || os(visionOS)
        if routeLocalInput?(data) == true { return }
        #endif
        terminalDelegate?.send (source: self, data: data)
    }
    
    /**
     * Sends the specified string encoded at utf8 to the program running under the terminal emulator
     * - Parameter txt: the string to send to the client
     */
    public func send (txt: String) {
        #if os(iOS) || os(visionOS)
        if TerminalView.textInputDebugEnabled {
            print("UITextInput[\(TerminalView.textInputLogCounter + 1)]: send txt=\(txt.debugDescription)")
            TerminalView.textInputLogCounter += 1
        }
        #endif
        let array = [UInt8] (txt.utf8)
        send (data: array[...])
    }
    
    /**
     * Sends the specified array of bytes to the program running under the terminal emulator
     * - Parameter bytes: the bytes to send to the client
     */
    public func send (_ bytes: [UInt8]) {
        send (data: (bytes)[...])
    }
    
    func sendKeyUp ()
    {
        send (terminal.applicationCursor ? EscapeSequences.moveUpApp : EscapeSequences.moveUpNormal)
    }
    
    func sendKeyDown ()
    {
        send (terminal.applicationCursor ? EscapeSequences.moveDownApp : EscapeSequences.moveDownNormal)
    }
    
    func sendKeyLeft()
    {
        send (terminal.applicationCursor ? EscapeSequences.moveLeftApp : EscapeSequences.moveLeftNormal)
    }
    
    func sendKeyRight ()
    {
        send (terminal.applicationCursor ? EscapeSequences.moveRightApp : EscapeSequences.moveRightNormal)
    }
    
    class AppleImage: TerminalImage, KittyPlacementImage {
        var image: TTImage
        var pixelWidth: Int
        var pixelHeight: Int
        var col: Int
        var kittyIsKitty: Bool = false
        var kittyImageId: UInt32?
        var kittyImageNumber: UInt32?
        var kittyPlacementId: UInt32?
        var kittyZIndex: Int = 0
        var kittyCol: Int = 0
        var kittyRow: Int = 0
        var kittyCols: Int = 0
        var kittyRows: Int = 0
        var kittyPixelOffsetX: Int = 0
        var kittyPixelOffsetY: Int = 0
        
        init (image: TTImage, width: Int, height: Int, onCol: Int) {
            self.image = image
            self.pixelWidth = width
            self.pixelHeight = height
            self.col = onCol
        }
    }
    // Computes the number of columns and rows used by the image
    func computeCellRows (_ size: CGSize) -> (cols: Int, rows: Int) {
        return (cols: Int ((size.width+cellDimension.width-1)/cellDimension.width),
                rows: Int ((size.height+cellDimension.height-1)/cellDimension.height))
    }
    
    public func createImageFromBitmap(source: Terminal, bytes: inout [UInt8], width: Int, height: Int) {
        guard width > 0, height > 0 else {
            source.kittyPlacementContext?.placementRejected = true
            return
        }
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        let (totalBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !rowOverflow, !totalOverflow, bytes.count >= totalBytes else {
            source.kittyPlacementContext?.placementRejected = true
            return
        }
        let rgbColorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo: CGBitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let pixelData = NSData(bytes: bytes, length: bytes.count)
        guard let providerRef: CGDataProvider = CGDataProvider(data: pixelData) else {
            source.kittyPlacementContext?.placementRejected = true
            return
        }
        guard let cgimage: CGImage = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: bytesPerRow, space: rgbColorSpace, bitmapInfo: bitmapInfo,
                provider: providerRef, decode: nil, shouldInterpolate: true,
                intent: .defaultIntent) else {
            source.kittyPlacementContext?.placementRejected = true
            return
        }
        
        let image = TTImage (cgImage: cgimage, size: CGSize (width: width, height: height))
        if let context = terminal.kittyPlacementContext {
            insertImage (image, width: context.widthRequest, height: context.heightRequest, preserveAspectRatio: context.preserveAspectRatio)
        } else {
            insertImage (image, width: CGFloat (width) / getImageScale() > frame.width ? .percent(100) : .auto, height: .auto, preserveAspectRatio: true)
        }
    }
   

    /// ImageIO formats that support subsampled decoding without allocating the
    /// full uncompressed pixel buffer first.
    private static let subsampledRasterImageTypes: Set<String> = [
        "public.jpeg",
        "public.heic",
        "public.heif",
    ]

    /// Draws a lazy ImageIO `CGImage` once into an RGBA bitmap so `insertImage`
    /// does not re-decode the source container on every stripe.
    private static func rasterizeInlineCGImage(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        let (bytesPerRow, overflow) = width.multipliedReportingOverflow(by: 4)
        guard width > 0, height > 0, !overflow,
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Decodes page 0 of an untrusted raster image payload through ImageIO using
    /// `Terminal.allowedRasterImageTypes`, bit-depth-aware pixel byte limits, and
    /// single-pass rasterization. Returns the rasterized `CGImage` and its logical point size.
    static func decodeInlineCGImage(
        data: Data,
        terminal: Terminal,
        useKittyLimits: Bool? = nil
    ) -> (cgImage: CGImage, pointSize: CGSize)? {
        let isKitty = useKittyLimits ?? (terminal.kittyPlacementContext != nil)
        let maxPixelDimension = isKitty
            ? terminal.options.kittyGraphics.maximumImageDimension
            : terminal.options.inlineImages.maximumPixelDimension
        let maxDecodedBytes = isKitty
            ? terminal.options.kittyGraphics.maximumImageBytes
            : terminal.options.inlineImages.maximumDecodedBytes
        let allowDownsample = !isKitty && terminal.options.inlineImages.downsampleOversizedImages

        guard !data.isEmpty,
              maxPixelDimension > 0,
              maxDecodedBytes > 0 else {
            return nil
        }
        #if canImport(ImageIO)
        let pngSignature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        if data.starts(with: pngSignature),
           !terminal.validateKittyPNGHeader(
                data,
                maxDimension: maxPixelDimension,
                maxPixelBytes: maxDecodedBytes) {
            return nil
        }
        let imageOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, imageOptions),
              let type = CGImageSourceGetType(source) as String?,
              Terminal.allowedRasterImageTypes.contains(type),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, imageOptions) as? [CFString: Any],
              let pixelWidth = props[kCGImagePropertyPixelWidth] as? Int,
              let pixelHeight = props[kCGImagePropertyPixelHeight] as? Int,
              let bytesPerPixel = Terminal.estimatedDecodedBytesPerPixel(from: props),
              pixelWidth > 0,
              pixelHeight > 0,
              pixelWidth <= maxPixelDimension,
              pixelHeight <= maxPixelDimension else {
            return nil
        }
        let (pixelCount, pixelOverflow) = Int64(pixelWidth).multipliedReportingOverflow(by: Int64(pixelHeight))
        let (fullDecodedBytes, byteOverflow) = pixelCount.multipliedReportingOverflow(by: Int64(bytesPerPixel))
        guard !pixelOverflow, !byteOverflow, fullDecodedBytes > 0 else {
            return nil
        }

        let canDownsample = allowDownsample && Self.subsampledRasterImageTypes.contains(type)
        let sourceByteCeiling: Int64
        if canDownsample {
            let (quadBytes, quadOverflow) = Int64(maxDecodedBytes).multipliedReportingOverflow(by: 4)
            let cappedQuad = min(Int64(400 * 1024 * 1024), quadOverflow ? Int64.max : quadBytes)
            sourceByteCeiling = max(Int64(maxDecodedBytes), cappedQuad)
        } else {
            sourceByteCeiling = Int64(maxDecodedBytes)
        }
        guard fullDecodedBytes <= sourceByteCeiling else {
            return nil
        }

        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
        let swapsAxes = orientation >= 5 && orientation <= 8
        let needsDownsample = fullDecodedBytes > Int64(maxDecodedBytes)
        let needsTransform = orientation != 1

        let cgImage: CGImage
        if !needsDownsample && !needsTransform {
            guard let decoded = CGImageSourceCreateImageAtIndex(source, 0, imageOptions),
                  decoded.width == pixelWidth,
                  decoded.height == pixelHeight else {
                return nil
            }
            let decodedBpp = max(4, (decoded.bitsPerPixel + 7) / 8)
            let (decodedPixels, dpOverflow) = Int64(decoded.width).multipliedReportingOverflow(by: Int64(decoded.height))
            let (decodedBytes, dbOverflow) = decodedPixels.multipliedReportingOverflow(by: Int64(decodedBpp))
            guard !dpOverflow, !dbOverflow, decodedBytes <= Int64(maxDecodedBytes) else {
                return nil
            }
            // Rasterize once into an 8-bit RGBA bitmap (including JPEG) so
            // multi-stripe rendering does not re-decode the container per row.
            cgImage = Self.rasterizeInlineCGImage(decoded) ?? decoded
        } else {
            let maxPixelSize: Int
            if needsDownsample {
                let scale = sqrt(Double(maxDecodedBytes) / Double(fullDecodedBytes))
                maxPixelSize = max(1, Int(floor(Double(max(pixelWidth, pixelHeight)) * scale)))
            } else {
                maxPixelSize = max(pixelWidth, pixelHeight)
            }
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceShouldCache: false,
            ]
            guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
                  thumb.width > 0,
                  thumb.height > 0 else {
                return nil
            }
            let thumbBpp = max(4, (thumb.bitsPerPixel + 7) / 8)
            let (thumbPixels, thumbPixelOverflow) = Int64(thumb.width).multipliedReportingOverflow(by: Int64(thumb.height))
            let (thumbBytes, thumbByteOverflow) = thumbPixels.multipliedReportingOverflow(by: Int64(thumbBpp))
            guard !thumbPixelOverflow, !thumbByteOverflow,
                  thumbBytes <= Int64(maxDecodedBytes) else {
                return nil
            }
            cgImage = Self.rasterizeInlineCGImage(thumb) ?? thumb
        }

        func validDpi(_ key: CFString) -> CGFloat {
            guard let raw = (props[key] as? NSNumber)?.doubleValue,
                  raw.isFinite, raw >= 1.0, raw <= 72_000.0 else {
                return 72.0
            }
            return CGFloat(raw)
        }
        let rawDpiWidth = validDpi(kCGImagePropertyDPIWidth)
        let rawDpiHeight = validDpi(kCGImagePropertyDPIHeight)
        let orientedPixelWidth = swapsAxes ? pixelHeight : pixelWidth
        let orientedPixelHeight = swapsAxes ? pixelWidth : pixelHeight
        let orientedDpiWidth = swapsAxes ? rawDpiHeight : rawDpiWidth
        let orientedDpiHeight = swapsAxes ? rawDpiWidth : rawDpiHeight
        let pointWidth = CGFloat(orientedPixelWidth) * 72.0 / orientedDpiWidth
        let pointHeight = CGFloat(orientedPixelHeight) * 72.0 / orientedDpiHeight
        guard pointWidth.isFinite, pointHeight.isFinite, pointWidth > 0, pointHeight > 0 else {
            return nil
        }
        return (cgImage, CGSize(width: pointWidth, height: pointHeight))
        #else
        return nil
        #endif
    }

    /// Decodes an untrusted inline image payload through ImageIO using
    /// `Terminal.allowedRasterImageTypes` and the pixel and byte limits in
    /// `terminal.options.inlineImages` (or `terminal.options.kittyGraphics`
    /// while placing or rendering a Kitty image). Rejects vector formats, document
    /// formats, and oversized images before allocating a bitmap.
    static func decodeInlineImage(
        data: Data,
        terminal: Terminal,
        useKittyLimits: Bool? = nil
    ) -> TTImage? {
        guard let decoded = decodeInlineCGImage(
            data: data,
            terminal: terminal,
            useKittyLimits: useKittyLimits) else {
            return nil
        }
        #if os(iOS) || os(visionOS)
        let imageScale = CGFloat(decoded.cgImage.width) / decoded.pointSize.width
        let validScale = (imageScale.isFinite && imageScale > 0) ? imageScale : 1.0
        return UIImage(cgImage: decoded.cgImage, scale: validScale, orientation: .up)
        #else
        return NSImage(cgImage: decoded.cgImage, size: decoded.pointSize)
        #endif
    }

    public func createImage (source: Terminal, data: Data, width widthRequest: ImageSizeRequest, height heightRequest: ImageSizeRequest, preserveAspectRatio: Bool)
    {
        guard let img = Self.decodeInlineImage(data: data, terminal: source) else {
            source.kittyPlacementContext?.placementRejected = true
            return
        }
        insertImage (img, width: widthRequest, height: heightRequest, preserveAspectRatio: preserveAspectRatio)
    }
    
    // Inserts the specified image at the current buffer position (x, y) using the specified size requests
    // and aspect ratio request.   The insertion is done by adding slices of the image, one per line
    // to the buffer.
    func insertImage (_ image: TTImage, width widthRequest: ImageSizeRequest, height heightRequest: ImageSizeRequest, preserveAspectRatio: Bool)
    {
        let placementContext = terminal.kittyPlacementContext
        func rejectKittyIfNeeded() {
            if placementContext != nil {
                terminal.kittyPlacementContext?.placementRejected = true
            }
        }

        let limits = terminal.options.inlineImages
        if placementContext != nil {
            guard terminal.kittyMaxPlacementCellsLimit > 0 else {
                rejectKittyIfNeeded()
                return
            }
        } else {
            guard limits.maximumDisplayDimension > 0,
                  limits.maximumDisplayRows > 0 else {
                return
            }
        }
        let displayScale = getImageScale ()
        guard image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0,
              cellDimension.width.isFinite, cellDimension.height.isFinite,
              cellDimension.width > 0, cellDimension.height > 0,
              displayScale.isFinite, displayScale > 0 else {
            rejectKittyIfNeeded()
            return
        }
        let buffer = terminal.buffer
        var img = image
        
        // Converts a size request in a single dimension into an absolute pixel value, where
        // the `dim` is the request, `regionSize` is the available view space, and `imageSize` is
        // the size of the image along the dimension being requested
        func getPixels (fromDim dim: ImageSizeRequest, regionSize: CGFloat, imageSize: CGFloat, cellSize: CGFloat) -> CGFloat {
            switch dim {
            case .auto:
                return imageSize/displayScale
            case .cells(let n):
                return cellSize * CGFloat (n)
            case .pixels(let n):
                return CGFloat (n)
            case .percent(let pct):
                return CGFloat (pct) * 0.01 * regionSize
            }
        }

        func pixelSizeForImage (_ image: TTImage) -> CGSize? {
            #if os(macOS)
            for rep in image.representations {
                if rep.pixelsWide > 0 && rep.pixelsHigh > 0 {
                    return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
                }
            }
            return nil
            #else
            if let cgImage = image.cgImage {
                return CGSize(width: cgImage.width, height: cgImage.height)
            }
            let scale = image.scale
            if scale > 0 {
                return CGSize(width: image.size.width * scale, height: image.size.height * scale)
            }
            return nil
            #endif
        }

        let pixelSize = placementContext == nil ? nil : pixelSizeForImage(img)
        let widthImageSize: CGFloat
        let heightImageSize: CGFloat
        switch widthRequest {
        case .auto:
            widthImageSize = pixelSize?.width ?? img.size.width
        default:
            widthImageSize = img.size.width
        }
        switch heightRequest {
        case .auto:
            heightImageSize = pixelSize?.height ?? img.size.height
        default:
            heightImageSize = img.size.height
        }

        var width = getPixels (fromDim: widthRequest, regionSize: frame.width, imageSize: widthImageSize, cellSize: cellDimension.width)
        var height = getPixels (fromDim: heightRequest, regionSize: frame.height, imageSize: heightImageSize, cellSize: cellDimension.height)
        
        var needsScale = false
        if preserveAspectRatio {
            switch (widthRequest, heightRequest) {
            case (.auto, .auto):
                break
            case (_, .auto):
                height = (width * img.size.height) / img.size.width
            case (.auto, _):
                width = (height * img.size.width) / img.size.height
            case (_, _):
                needsScale = true
            }
        }

        guard width.isFinite, height.isFinite, width > 0, height > 0 else {
            rejectKittyIfNeeded()
            return
        }

        let maxRows: Int
        if placementContext != nil {
            // Kitty placements enforce Kitty's own maximumPlacementCells limit
            // rather than OSC 1337's inlineImages display clamp, so rendered
            // dimensions stay consistent with Kitty's grid and cursor math.
            let maxSurface: CGFloat = 32_768
            guard width <= maxSurface, height <= maxSurface else {
                rejectKittyIfNeeded()
                return
            }
            maxRows = terminal.kittyMaxPlacementCellsLimit
        } else {
            let maxDisplay = CGFloat(limits.maximumDisplayDimension)
            if width > maxDisplay || height > maxDisplay {
                if preserveAspectRatio {
                    let factor = min(maxDisplay / width, maxDisplay / height)
                    width *= factor
                    height *= factor
                } else {
                    width = min(width, maxDisplay)
                    height = min(height, maxDisplay)
                }
            }
            guard width.isFinite, height.isFinite, width > 0, height > 0 else {
                return
            }
            maxRows = limits.maximumDisplayRows
        }

        let rowsDouble = ceil (height / cellDimension.height)
        let colsDouble = ceil (width / cellDimension.width)
        guard rowsDouble.isFinite, colsDouble.isFinite,
              rowsDouble >= 1, colsDouble >= 1,
              rowsDouble <= Double(maxRows) else {
            rejectKittyIfNeeded()
            return
        }
        if placementContext != nil, colsDouble > Double(terminal.kittyMaxPlacementCellsLimit) {
            rejectKittyIfNeeded()
            return
        }
        let rows = Int (rowsDouble)
        let cols = Int (colsDouble)

        let stripeSize = CGSize (width: width, height: cellDimension.height)
        let stripePixelWidth = max(1, Int(stripeSize.width.rounded(.up)))
        let stripePixelHeight = max(1, Int(cellDimension.height.rounded(.up)))

        if placementContext != nil {
            #if os(macOS)
            let backingScale = max(displayScale, NSScreen.main?.backingScaleFactor ?? 1.0)
            #else
            let backingScale = max(displayScale, traitCollection.displayScale > 0 ? traitCollection.displayScale : 1.0)
            #endif
            let backingWidthDouble = (stripeSize.width * backingScale).rounded(.up)
            let backingHeightDouble = (cellDimension.height * backingScale).rounded(.up)
            guard backingWidthDouble.isFinite, backingHeightDouble.isFinite,
                  backingWidthDouble >= 1, backingHeightDouble >= 1,
                  backingWidthDouble <= Double(Int64.max),
                  backingHeightDouble <= Double(Int64.max) else {
                rejectKittyIfNeeded()
                return
            }
            let backingStripeWidth = Int64(backingWidthDouble)
            let backingStripeHeight = Int64(backingHeightDouble)
            let stripeArea = backingStripeWidth.multipliedReportingOverflow(by: backingStripeHeight)
            let totalStripePixels = stripeArea.overflow
                ? (partialValue: Int64.max, overflow: true)
                : stripeArea.partialValue.multipliedReportingOverflow(by: Int64(rows))
            let maxStripePixels = terminal.kittyMaxPlacementStripePixelsLimit
            guard maxStripePixels > 0,
                  !totalStripePixels.overflow,
                  totalStripePixels.partialValue <= maxStripePixels else {
                rejectKittyIfNeeded()
                return
            }
        }

        if needsScale {
            img = scale (image: img, size: CGSize (width: width, height: height))
            guard img.size.width.isFinite, img.size.height.isFinite,
                  img.size.width > 0, img.size.height > 0 else {
                rejectKittyIfNeeded()
                return
            }
        }

        let heightRatio = img.size.height / height
        guard heightRatio.isFinite, heightRatio > 0 else {
            rejectKittyIfNeeded()
            return
        }

        if placementContext != nil {
            terminal.kittyPlacementContext?.actualPlacementGrid = (cols: cols, rows: rows)
        }

        let placementRow = buffer.y + buffer.yBase
        let placementCol = buffer.x
        if let context = placementContext,
           let imageId = context.imageId,
           let placementId = context.placementId {
            terminal.registerKittyPlacement(imageId: imageId,
                                            placementId: placementId,
                                            parentImageId: context.parentImageId,
                                            parentPlacementId: context.parentPlacementId,
                                            parentOffsetH: context.parentOffsetH,
                                            parentOffsetV: context.parentOffsetV,
                                            pixelOffsetX: context.pixelOffsetX,
                                            pixelOffsetY: context.pixelOffsetY,
                                            col: placementCol,
                                            row: placementRow,
                                            cols: cols,
                                            rows: rows,
                                            zIndex: context.zIndex,
                                            isVirtual: false)
        }
        
        var didScroll = false
        #if os(iOS) || os(visionOS)
        var srcY: CGFloat = 0
        #else
        var srcY: CGFloat = img.size.height
        #endif
        
        for _ in 0..<rows {
            autoreleasepool {
                #if os(macOS)
                srcY -= cellDimension.height * heightRatio
                #endif
                guard let stripe = drawImageInStripe (image: img, srcY: srcY, width: width, srcHeight: cellDimension.height * heightRatio, dstHeight: cellDimension.height, size: stripeSize) else {
                    return
                }
                #if os(iOS) || os(visionOS)
                srcY += cellDimension.height * heightRatio
                #endif

                let attachedImage = AppleImage (image: stripe, width: stripePixelWidth, height: stripePixelHeight, onCol: terminal.buffer.x)
                if let context = placementContext {
                    attachedImage.kittyIsKitty = true
                    attachedImage.kittyImageId = context.imageId
                    attachedImage.kittyImageNumber = context.imageNumber
                    attachedImage.kittyPlacementId = context.placementId
                    attachedImage.kittyZIndex = context.zIndex
                    attachedImage.kittyCol = placementCol
                    attachedImage.kittyRow = placementRow
                    attachedImage.kittyCols = cols
                    attachedImage.kittyRows = rows
                    attachedImage.kittyPixelOffsetX = context.pixelOffsetX
                    attachedImage.kittyPixelOffsetY = context.pixelOffsetY
                }

                buffer.attachImage(attachedImage, toLineAt: buffer.y+buffer.yBase)

                terminal.updateRange (buffer.y)

                // The buffer.x position would have changed depending on the lineFeedMode (LNM)
                // for image rendering, we want the x to remain the same
                let savedX = buffer.x
                let previousYBase = buffer.yBase
                let previousLinesTop = buffer.linesTop
                terminal.cmdLineFeed()
                if buffer.yBase != previousYBase || buffer.linesTop != previousLinesTop {
                    didScroll = true
                }
                buffer.x = savedX
            }
        }
        if didScroll {
            terminal.updateFullScreen()
        }
        if let context = placementContext,
           context.cursorPolicy == 0,
           !context.isRelative {
            let moveCols = max(1, cols)
            let moveRows = max(1, rows)
            let colAdd = placementCol.addingReportingOverflow(moveCols)
            let rowAdd = placementRow.addingReportingOverflow(moveRows)
            let targetCol = colAdd.overflow ? Int.max : colAdd.partialValue
            let targetRow = rowAdd.overflow ? Int.max : rowAdd.partialValue
            let ySub = targetRow.subtractingReportingOverflow(buffer.yBase)
            buffer.x = targetCol
            buffer.y = ySub.overflow ? Int.max : ySub.partialValue
            terminal.restrictCursor()
        }
    }
    
    /// Set to true if the selection is active, false otherwise
    public var selectionActive: Bool {
        get {
            selection.active
        }
    }
    
    
    /// Returns the contents of the selection, if active, or nil otherwise
    public func getSelection () -> String?
    {
        if selection.active {
            return selection.getSelectedText()
        }
        return nil
    }
    
    /// Select and reveal a search result without sending anything to the PTY.
    /// Returns false if scrollback eviction has invalidated its stable row indices.
    @discardableResult
    public func revealSearchMatch(_ match: TerminalSearchMatch) -> Bool {
        let buffer = terminal.displayBuffer
        let start = match.startRow - buffer.linesTop, end = match.endRow - buffer.linesTop
        guard start >= 0, end >= start, end < buffer.lines.count,
              match.startColumn >= 0, match.endColumn <= terminal.cols else { return false }
        selection.selectNone()
        selection.setSoftStart(bufferPosition: Position(col: match.startColumn, row: start))
        selection.shiftExtend(bufferPosition: Position(col: match.endColumn, row: end))
        scrollTo(row: min(buffer.yBase, max(0, start - terminal.rows/2)))
        terminal.updateFullScreen(); queuePendingDisplay()
        return true
    }

    /// Selects the entire buffer
    public func selectAll () {
        selection.selectAll()
    }
    
    /// Clears the selection
    public func selectNone () {
        selection.selectNone()
    }
    
}

#if canImport(UIKit) && DEBUG
#Preview {
    SwiftUITerminalView { t in
        t.nativeBackgroundColor = UIColor.black
        t.selectedTextBackgroundColor = UIColor.red
        t.caretColor = UIColor.blue
        t.feed(text: "م اَلْفِرَاق\n\rbbفِaa\n\r123456\n\r🖐🏾 or 👩‍👩‍👦‍👦")
    }
}
#endif

#endif
