#if os(macOS) || os(iOS)
#if os(macOS)
import AppKit
#else
import UIKit
import CoreText
#endif
import CoreText

struct MetalRenderGeometry: Equatable {
    let bounds: CGRect
    let frameHeight: CGFloat
    let scale: CGFloat
    let cellDimension: CGSize
    let columns: Int
    let pixelWidth: Int
    let pixelHeight: Int
    var effectBounds: CGRect? = nil
    var needsInk = false
    var surface:CGRect { effectBounds ?? bounds }
    var surfaceWidth:Int { Int(ceil(surface.width*scale)) }
    var surfaceHeight:Int { Int(ceil(surface.height*scale)) }
    var gridLeft:Int { Int(((bounds.minX-surface.minX)*scale).rounded()) }
    var gridTop:Int { Int(((surface.maxY-bounds.maxY)*scale).rounded()) }
}

struct MetalRenderBackground {
    let column: Int
    let columnWidth: Int
    let color: SIMD4<Float>
}

/// Only immutable values cross the render boundary. Attributed input is an
/// immutable copy containing immutable fonts and concrete, main-resolved sRGB
/// NSColors, preserving CoreText's existing AppKit attribute types. No dynamic
/// color provider, model object, NSImage or mutable image placement escapes.
enum MetalRenderRowContent {
    /// Primitive cells and frozen style spans; strings/maps/attributed text are
    /// constructed only by the serial renderer worker.
    case rawText(MetalTextSnapshot)
    case text(segments: [ViewLineSegmentInput],cellBackgrounds: [MetalRenderBackground])
    /// A rare paint-normalization boundary change is shaped from its original
    /// context on main. The worker draws these owned runs without reshaping.
    case preparedText(segments: [ViewLineSegment],cellBackgrounds: [MetalRenderBackground])
    case solid(SIMD4<Float>)
    case raster(CGImage)
}

struct MetalRenderRow {
    let identity: UInt64
    let revision: UInt64
    let sourceRow: Int
    let visibleRow: Int
    let rect: CGRect
    let phase: CGFloat
    let baseline: CGFloat
    let selection: Range<Int>?
    let blinkVisible: Bool
    let graphicsVersion: UInt64
    let graphicsRow: Int
    let content: MetalRenderRowContent
}

struct MetalRenderFrame {
    #if os(macOS)
    var effect: TerminalEffect? = nil
    #endif
    var pixelAligned = false
    var horizontalPadding:CGFloat = 0
    var effectOptions = SIMD4<Float>.zero
    var linkUnderlines:[CGRect] = []
    let capturedAtNanoseconds: UInt64
    let geometry: MetalRenderGeometry
    let rows: [MetalRenderRow]
    let foreground: SIMD4<Float>
    let background: SIMD4<Float>
    let decorationMetrics: TerminalDecorationMetrics
    let antialias: Bool
    let cacheEpoch: UInt64
    let estimatedBytes: Int

    // The controller owns at most one active and one pending snapshot. These
    // per-frame caps bound that pair to 64MiB raster + 32MiB estimated text.
    static let maximumBitmapBytes = 32*1024*1024
    static let maximumTextBytes = 16*1024*1024
    static let maximumEstimatedBytes = maximumBitmapBytes+maximumTextBytes
}

#if os(macOS)
/// Main-thread ownership ends at capture(). The single renderer worker never
/// receives this object, its draft cache or the live rows it captures.
final class MetalRenderFrameCapture {
    // All callers are main-thread checked; tokens never wrap or reset, even
    // when a view/controller/cache is discarded and an address is reused.
    private static var nextIdentity: UInt64 = 0
    private struct DraftKey: Hashable {
        let identity: UInt64
        let revision: UInt64
        let cols: Int
        let selection: Range<Int>?
        let blink: Bool
        let graphicsVersion: UInt64
        let graphicsRow: Int
        let phase: CGFloat
        let pixelHeight: Int
    }
    private struct Draft {
        let content: MetalRenderRowContent
        let textBytes: Int
        let bitmapBytes: Int
        var bytes: Int { textBytes+bitmapBytes }
    }
    private struct State: Equatable {
        let geometry: MetalRenderGeometry
        let fonts: [NSFont]
        let foreground: NSColor
        let background: NSColor
        let selection: NSColor
        let appearance: String
        let antialias: Bool
        let customBlocks: Bool
        let customAntialias: Bool
        let ligatures: Bool
        let bold: Bool
        let italic: Bool
        let brightenBold: Bool
        let faintColour: String
        let brightColors: Bool
        let reverseVideo: Bool
        let styleGeneration: UInt64
    }
    private static let paintKeys: [NSAttributedString.Key] = [
        .foregroundColor,.backgroundColor,.selectionBackgroundColor,.underlineColor,.strikethroughColor
    ]
    private let maximumDraftBytes: Int
    private let maximumBitmapBytes: Int
    private let maximumTextBytes: Int
    private let captureStyles: MetalTextCaptureStyles<TerminalView.CellRunKey>
    private var drafts: [DraftKey:Draft] = [:]
    private var order: [DraftKey] = []
    private var orderHead = 0
    private var state: State?
    private(set) var cacheEpoch: UInt64 = 0
    private(set) var draftBuilds = 0
    private(set) var bitmapAllocations = 0
    private(set) var mainPreparedSegments = 0
    private(set) var retainedDraftBytes = 0
    var retainedStyleCount: Int { captureStyles.entries.count }

    init(maximumDraftBytes: Int = 8*1024*1024,
         maximumBitmapBytes: Int = MetalRenderFrame.maximumBitmapBytes,
         maximumTextBytes: Int = MetalRenderFrame.maximumTextBytes) {
        self.maximumDraftBytes = max(0,maximumDraftBytes)
        self.maximumBitmapBytes = max(0,min(maximumBitmapBytes,MetalRenderFrame.maximumBitmapBytes))
        self.maximumTextBytes = max(0,min(maximumTextBytes,MetalRenderFrame.maximumTextBytes))
        captureStyles = MetalTextCaptureStyles(maximumEntries:min(1024,max(0,maximumDraftBytes)/4096))
    }

    func invalidate() {
        precondition(Thread.isMainThread)
        precondition(cacheEpoch < UInt64.max)
        cacheEpoch += 1
        drafts.removeAll(keepingCapacity:true);order.removeAll(keepingCapacity:true)
        captureStyles.entries.removeAll(keepingCapacity:true)
        orderHead = 0;retainedDraftBytes = 0;state = nil
    }

    func identity(for line: BufferLine) -> UInt64 {
        precondition(Thread.isMainThread)
        if line.renderIdentity != 0 { return line.renderIdentity }
        precondition(Self.nextIdentity < UInt64.max)
        Self.nextIdentity += 1
        line.renderIdentity = Self.nextIdentity
        return line.renderIdentity
    }

    /// Copy a resolved color into a concrete RGB instance; the worker does
    /// not invoke appearance resolution or color-space conversion.
    static func frozenColor(_ color: NSColor) -> NSColor {
        precondition(Thread.isMainThread)
        let rgb = color.usingColorSpace(.sRGB) ?? .white
        return NSColor(srgbRed:rgb.redComponent,green:rgb.greenComponent,blue:rgb.blueComponent,alpha:color.alphaComponent)
    }

    static func rgba(_ color: NSColor) -> SIMD4<Float> {
        let a = Float(color.alphaComponent)
        return SIMD4(Float(color.redComponent)*a,Float(color.greenComponent)*a,Float(color.blueComponent)*a,a)
    }

    static func bitmapByteCount(width: Int,height: Int,limit: Int) -> Int? {
        guard width > 0,height > 0,limit >= 0 else { return nil }
        let (stride,strideOverflow) = width.multipliedReportingOverflow(by:4)
        let (bytes,sizeOverflow) = stride.multipliedReportingOverflow(by:height)
        guard !strideOverflow,!sizeOverflow,bytes <= limit else { return nil }
        return bytes
    }

    /// Resolve paints only if doing so preserves the complete effective
    /// attribute partition. Coalescing equal RGB paints can remove a shaping
    /// boundary and create ligatures absent from the native input.
    static func frozenInput(_ input: ViewLineSegmentInput) -> ViewLineSegmentInput? {
        let result = normalizedInput(input)
        return result.contextUnchanged ? result.input:nil
    }

    static func frozenAttributes(_ original: [NSAttributedString.Key:Any]) -> [NSAttributedString.Key:Any] {
        var attributes = original
        for key in Self.paintKeys {
            if let color = attributes[key] as? NSColor { attributes[key] = Self.frozenColor(color) }
        }
        return attributes
    }

    private static func normalizedInput(_ input: ViewLineSegmentInput) -> (input: ViewLineSegmentInput,contextUnchanged: Bool) {
        precondition(Thread.isMainThread)
        let text = NSMutableAttributedString(attributedString:input.attributedString)
        var originalRanges: [NSRange] = []
        input.attributedString.enumerateAttributes(in:NSRange(location:0,length:input.attributedString.length),options:[]) { attrs,range,_ in
            originalRanges.append(range)
            text.setAttributes(Self.frozenAttributes(attrs),range:range)
        }
        var frozenRanges: [NSRange] = []
        text.enumerateAttributes(in:NSRange(location:0,length:text.length),options:[]) { _,range,_ in frozenRanges.append(range) }
        let frozen = ViewLineSegmentInput(column:input.column,characterCount:input.characterCount,
                                         attributedString:text.copy() as! NSAttributedString,
                                         utf16Columns:input.utf16Columns,utf16Widths:input.utf16Widths,cellWidth:input.cellWidth)
        return (frozen,originalRanges == frozenRanges)
    }

    private func estimateText(_ inputs: [ViewLineSegmentInput],backgrounds: Int) -> Int? {
        var bytes = 512
        for input in inputs {
            // Both UTF16 maps, string contents and a conservative attribute
            // object budget. Check every arithmetic step before retaining.
            let (perUnit,overflow) = input.attributedString.length.multipliedReportingOverflow(by:2+2*MemoryLayout<Int>.stride+128)
            guard !overflow else { return nil }
            let (next,additionOverflow) = bytes.addingReportingOverflow(perUnit)
            guard !additionOverflow else { return nil };bytes = next
        }
        let (paintBytes,overflow) = backgrounds.multipliedReportingOverflow(by:64)
        let (result,additionOverflow) = bytes.addingReportingOverflow(paintBytes)
        return !overflow && !additionOverflow ? result:nil
    }

    private func estimatePrepared(_ segments: [ViewLineSegment],baseBytes: Int) -> Int? {
        var bytes = baseBytes
        for segment in segments { for run in segment.runs {
            let (glyphBytes,a) = run.glyphs.count.multipliedReportingOverflow(by:MemoryLayout<CGGlyph>.stride)
            let (positionBytes,b) = run.positions.count.multipliedReportingOverflow(by:MemoryLayout<CGPoint>.stride)
            let (arrays,c) = glyphBytes.addingReportingOverflow(positionBytes)
            let (runBytes,d) = arrays.addingReportingOverflow(512)
            let (next,e) = bytes.addingReportingOverflow(runBytes)
            guard !a,!b,!c,!d,!e else { return nil };bytes = next
        } }
        return bytes
    }

    private func decorationNeedsRaster(_ inputs: [ViewLineSegment],geometry: MetalRenderGeometry) -> Bool {
        for input in inputs {
            var oversized = false
            input.attributedString.enumerateAttributes(in:NSRange(location:0,length:input.attributedString.length),options:[]) { attributes,range,stop in
                guard attributes[.underlineStyle] != nil,range.length > 0 else { return }
                // A decoration belongs to an attributed run, not all text in
                // its shaping context. Long undecorated neighbours must not
                // force a short underline (and its glyph overhang) to raster.
                let sources = range.location..<(range.location+range.length)
                let first = sources.map { input.utf16Columns[$0] }.min() ?? 0
                let last = sources.map { input.utf16Columns[$0]+input.utf16Widths[$0] }.max() ?? first
                let width = ceil(CGFloat(last-first)*geometry.cellDimension.width*geometry.scale)+2
                let height = max(4,geometry.cellDimension.height*geometry.scale)*2
                if width > 2048 || height > 2048 { oversized = true;stop.pointee = true }
            }
            if oversized { return true }
        }
        return false
    }

    private func admit(_ draft: Draft,for key: DraftKey,countLimit: Int) {
        guard draft.bytes <= maximumDraftBytes,maximumDraftBytes > 0 else { return }
        while !drafts.isEmpty && (drafts.count >= countLimit || retainedDraftBytes > maximumDraftBytes-draft.bytes) {
            let oldest = order[orderHead];orderHead += 1
            if let old = drafts.removeValue(forKey:oldest) { retainedDraftBytes -= old.bytes }
        }
        if orderHead >= 1024 { order.removeFirst(orderHead);orderHead = 0 }
        drafts[key] = draft;order.append(key);retainedDraftBytes += draft.bytes
    }

    private func raster(_ view: TerminalView,geometry: MetalRenderGeometry,rect: CGRect,sourceRow: Int,
                        bufferOffset: Int,remainingBytes: Int) -> (CGImage,Int)? {
        // For rows requiring native drawing, pack the scene and ink into
        // the top and bottom of one texture, charged to the same byte limit.
        let rowHeight = max(1,Int(ceil(rect.height*geometry.scale)))
        let height = rowHeight * (geometry.needsInk ? 2 : 1)
        guard let bytes = Self.bitmapByteCount(width:geometry.pixelWidth,height:height,limit:remainingBytes) else { return nil }
        // The bound is established before allocation. makeImage owns a frozen
        // snapshot; no mutable bitmap context/NSGraphicsContext is published.
        guard let context = CGContext(data:nil,width:geometry.pixelWidth,height:height,bitsPerComponent:8,
                                      bytesPerRow:geometry.pixelWidth*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,
                                      bitmapInfo:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        bitmapAllocations += 1
        context.clear(CGRect(x:0,y:0,width:geometry.pixelWidth,height:height))
        for offset in stride(from:height-rowHeight,through:0,by:-rowHeight) {
            context.saveGState()
            context.translateBy(x:0,y:CGFloat(offset))
            context.scaleBy(x:geometry.scale,y:geometry.scale);context.translateBy(x:0,y:-rect.minY)
            context.clip(to:rect)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext:context,flipped:false)
            view.drawTerminalContents(dirtyRect:rect,context:context,bufferOffset:bufferOffset,onlyRow:sourceRow,
                                      inkOnly:geometry.needsInk && offset == 0)
            NSGraphicsContext.restoreGraphicsState()
            context.restoreGState()
        }
        guard let image = context.makeImage() else { return nil }
        return (image,bytes)
    }

    func capture(_ view: TerminalView) -> MetalRenderFrame? {
        precondition(Thread.isMainThread)
        let capturedAt = DispatchTime.now().uptimeNanoseconds
        let version = view.terminal.searchContentVersion,style = view.metalCaptureStyleGeneration
        let buffer = view.terminal.displayBuffer,displayOffset = buffer.yDisp
        let originalBounds = view.bounds,originalFrameHeight = view.frame.height,originalCell = view.cellDimension
        var result: MetalRenderFrame?
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            result = captureResolved(view,capturedAt:capturedAt,version:version,style:style)
        }
        // AppKit color providers or image drawing can synchronously reenter
        // client code on main. Reject a changed source instead of publishing
        // a frame assembled from two model/UI generations.
        guard let result,view.terminal.searchContentVersion == version,view.metalCaptureStyleGeneration == style,
              view.terminal.displayBuffer === buffer,buffer.yDisp == displayOffset,
              view.bounds == originalBounds,view.frame.height == originalFrameHeight,view.cellDimension == originalCell,
              result.rows.allSatisfy({ row in
                  row.sourceRow < buffer.lines.count && buffer.lines[row.sourceRow].renderRevision == row.revision &&
                  identity(for:buffer.lines[row.sourceRow]) == row.identity && view.textBlinkVisible == row.blinkVisible &&
                  view.selectedColumnsRange(row:row.sourceRow,cols:buffer.cols) == row.selection
              }) else { invalidate();return nil }
        return result
    }

    private func captureResolved(_ view: TerminalView,capturedAt: UInt64,version: UInt64,style: UInt64) -> MetalRenderFrame? {
        guard let cell = view.cellDimension else { return nil }
        let bounds = view.bounds,scale = view.backingScaleFactor()
        guard bounds.width.isFinite,bounds.height.isFinite,view.frame.height.isFinite,
              scale.isFinite,scale > 0,cell.width.isFinite,cell.height.isFinite,cell.width > 0,cell.height > 0,
              bounds.width > 0,bounds.height > 0 else { return nil }
        let pixelWidth = ceil(bounds.width*scale),pixelHeight = ceil(bounds.height*scale)
        guard pixelWidth > 0,pixelHeight > 0,pixelWidth <= 16384,pixelHeight <= 16384 else { return nil }
        var geometry = MetalRenderGeometry(bounds:bounds,frameHeight:view.frame.height,scale:scale,cellDimension:cell,
                                           columns:view.terminal.displayBuffer.cols,
                                           pixelWidth:Int(pixelWidth),pixelHeight:Int(pixelHeight))
        if view.terminalEffect != nil,view.effectsFillSuperview,let pane = view.superview {
            let outer = view.convert(pane.bounds,from:pane)
            if outer.contains(bounds),outer.width*scale <= 16384,outer.height*scale <= 16384 {
                geometry.effectBounds = outer
            }
        }
        geometry.needsInk = view.terminalEffect?.usesTextInk == true
        let fg = Self.frozenColor(view.nativeForegroundColor),bg = Self.frozenColor(view.nativeBackgroundColor)
        let next = State(geometry:geometry,fonts:[view.fontSet.normal,view.fontSet.bold,view.fontSet.italic,view.fontSet.boldItalic],
                         foreground:fg,background:bg,selection:Self.frozenColor(view.selectedTextBackgroundColor),
                         appearance:view.effectiveAppearance.name.rawValue,antialias:view.antialiasText,
                         customBlocks:view.customBlockGlyphs,customAntialias:view.antiAliasCustomBlockGlyphs,ligatures:view.usesLigatures,
                         bold:view.usesBoldFont,italic:view.usesItalicFont,brightenBold:view.brightenBold,faintColour:view.faintColour,brightColors:view.useBrightColors,reverseVideo:view.terminal.reverseVideo,
                         styleGeneration:view.metalCaptureStyleGeneration)
        guard view.terminal.searchContentVersion == version,view.metalCaptureStyleGeneration == style else { return nil }
        if state != next { invalidate();state = next }
        let metrics = view.decorationMetrics(scale)
        let baselineOffset = view.textBaseline
        let buffer = view.terminal.displayBuffer
        // Native draws the viewport's complete rows plus its inclusive edge
        // row. Model dimensions can temporarily differ during resize; never
        // reserve/scan their untrusted offscreen row count.
        let visibleRows = floor(bounds.height/cell.height)
        guard visibleRows.isFinite,visibleRows >= 0,visibleRows < CGFloat(Int.max),
              buffer.yDisp >= 0,buffer.yDisp <= buffer.lines.count else { return nil }
        let (inclusiveRows,overflow) = Int(visibleRows).addingReportingOverflow(1)
        guard !overflow else { return nil }
        let maxRows = min(inclusiveRows,buffer.lines.count-buffer.yDisp)
        // Each retained row is charged at least 256 text bytes, including a
        // solid/raster row header. Reject before any oversized reserve.
        guard maxRows > 0,maxRows <= maximumTextBytes/256 else { return nil }
        let graphics = buffer.hasAnyImages || !view.terminal.kittyGraphicsState.placementsByKey.isEmpty
        let graphicsVersion = graphics ? view.terminal.searchContentVersion:0
        var rows: [MetalRenderRow] = [],textBytes = 0,bitmapBytes = 0
        rows.reserveCapacity(maxRows)
        for visible in 0..<maxRows {
            guard view.terminal.searchContentVersion == version,view.metalCaptureStyleGeneration == style else { return nil }
            let source = buffer.yDisp+visible,line = buffer.lines[source]
            let top = min(bounds.height,bounds.height-CGFloat(visible)*cell.height)
            let bottom = max(0,bounds.height-CGFloat(visible+1)*cell.height)
            let rect = CGRect(x:0,y:floor(bottom*scale)/scale,width:bounds.width,height:ceil(top*scale)/scale-floor(bottom*scale)/scale)
            // Keep a zero-background-height ordinary row: its glyphs may
            // overhang into the exact-height viewport from below.
            let token = identity(for:line),selection = view.selectedColumnsRange(row:source,cols:buffer.cols)
            let phase = (bounds.height-CGFloat(visible+1)*cell.height-rect.minY)*scale
            let key = DraftKey(identity:token,revision:line.renderRevision,cols:buffer.cols,selection:selection,
                               blink:view.textBlinkVisible,graphicsVersion:graphicsVersion,graphicsRow:graphics ? source:0,
                               phase:phase,pixelHeight:Int(ceil(rect.height*scale)))
            let draft: Draft
            var newDraft = false
            if let cached = drafts[key] { draft = cached }
            else {
                draftBuilds += 1
                switch view.captureMetalTextRow(row:source,line:line,cols:buffer.cols,maximumBytes:maximumTextBytes-textBytes,captureStyles:captureStyles) {
                case .text(let snapshot):
                    if let uniform = snapshot.uniformBackground {
                        draft = Draft(content:.solid(uniform),textBytes:256,bitmapBytes:0)
                    } else {
                        draft = Draft(content:.rawText(snapshot),textBytes:snapshot.estimatedBytes,bitmapBytes:0)
                    }
                case .rejected:
                    return nil
                case .fallback:
                    guard view.terminal.searchContentVersion == version,view.metalCaptureStyleGeneration == style,
                          line.renderRevision == key.revision else { return nil }
                    // The hook captures unshaped immutable inputs. Native retains
                    // the nil-hook builder and its independent complete CTLine.
                    var inputs: [ViewLineSegmentInput] = []
                    var needsNativeContext = false
                    let inputBudget = ViewLineInputBudget(maximumBytes:maximumTextBytes-textBytes)
                    let info = view.buildAttributedString(row:source,line:line,cols:buffer.cols,preparingSegments: { input in
                        if inputBudget.rejected { return ViewLineSegment(input:input,runs:[]) }
                        let frozen = Self.normalizedInput(input)
                        needsNativeContext = needsNativeContext || !frozen.contextUnchanged
                        inputs.append(frozen.input)
                        // Original context remains main-local for the rare
                        // prepared fallback; normalized input alone crosses when
                        // worker shaping is known to preserve its partition.
                        return ViewLineSegment(input:input,runs:[])
                    },inputBudget:inputBudget)
                    guard !inputBudget.rejected else { return nil }
                    if let uniform = info.uniformBackground,line.sizedRuns == nil,line.renderMode == .single {
                        draft = Draft(content:.solid(Self.rgba(Self.frozenColor(uniform))),textBytes:256,bitmapBytes:0)
                    } else if line.sizedRuns == nil,line.renderMode == .single,info.images == nil,info.kittyPlaceholders.isEmpty,
                              info.blockElements.isEmpty,info.boxDrawings.isEmpty,info.powerline.isEmpty,info.protocolGlyphs.isEmpty,
                              !decorationNeedsRaster(info.segments,geometry:geometry) {
                        let backgrounds = info.cellBackgrounds.map {
                            MetalRenderBackground(column:$0.column,columnWidth:$0.columnWidth,color:Self.rgba(Self.frozenColor($0.color)))
                        }
                        guard let bytes = estimateText(inputs,backgrounds:backgrounds.count),bytes <= maximumTextBytes-textBytes else { return nil }
                        if needsNativeContext {
                            guard inputs.count == info.segments.count else { return nil }
                            let segments = zip(info.segments,inputs).map { original,frozen -> ViewLineSegment in
                                let source = ViewLineSegmentInput(column:original.column,characterCount:original.characterCount,
                                                                  attributedString:original.attributedString,utf16Columns:original.utf16Columns,
                                                                  utf16Widths:original.utf16Widths,cellWidth:cell.width)
                                let runs = source.prepare().runs.map { run in
                                    PreparedViewRun(attributes:Self.frozenAttributes(run.attributes),font:run.font,glyphs:run.glyphs,
                                                    positions:run.positions,startColumn:run.startColumn,endColumn:run.endColumn,
                                                    sourceRange:run.sourceRange)
                                }
                                mainPreparedSegments += 1
                                return ViewLineSegment(input:frozen,runs:runs)
                            }
                            guard let preparedBytes = estimatePrepared(segments,baseBytes:bytes),preparedBytes <= maximumTextBytes-textBytes else { return nil }
                            draft = Draft(content:.preparedText(segments:segments,cellBackgrounds:backgrounds),textBytes:preparedBytes,bitmapBytes:0)
                        } else {
                            draft = Draft(content:.text(segments:inputs,cellBackgrounds:backgrounds),textBytes:bytes,bitmapBytes:0)
                        }
                    } else {
                        // Row-clipped rasters cannot represent foreground from a
                        // zero-height extra row. Use full native drawing instead
                        // of silently dropping text/graphics that may overhang.
                        if rect.height <= 0 && (!info.segments.isEmpty || info.images != nil || !info.kittyPlaceholders.isEmpty) { return nil }
                        if rect.height <= 0 { continue }
                        guard let (image,bytes) = raster(view,geometry:geometry,rect:rect,sourceRow:source,
                                                        bufferOffset:buffer.yDisp,remainingBytes:maximumBitmapBytes-bitmapBytes) else { return nil }
                        draft = Draft(content:.raster(image),textBytes:256,bitmapBytes:bytes)
                    }
                }
                newDraft = true
            }
            // Stop capture on the first rejected row; do not build or retain
            // further drafts after exhausting a frame's ownership budget.
            guard draft.textBytes <= maximumTextBytes-textBytes,draft.bitmapBytes <= maximumBitmapBytes-bitmapBytes else { return nil }
            guard view.terminal.searchContentVersion == version,view.metalCaptureStyleGeneration == style,
                  line.renderRevision == key.revision else { return nil }
            if newDraft { admit(draft,for:key,countLimit:max(1,maxRows*3)) }
            textBytes += draft.textBytes;bitmapBytes += draft.bitmapBytes
            rows.append(MetalRenderRow(identity:token,revision:key.revision,sourceRow:source,visibleRow:visible,
                                       rect:rect,phase:phase,baseline:view.frame.height-CGFloat(visible+1)*cell.height+baselineOffset,
                                       selection:selection,blinkVisible:view.textBlinkVisible,graphicsVersion:graphicsVersion,
                                       graphicsRow:graphics ? source:0,content:draft.content))
        }
        let cursor = SIMD4<Float>(Float(geometry.gridLeft)+Float(buffer.x)*Float(cell.width*geometry.scale),Float(geometry.gridTop)+Float(buffer.y)*Float(cell.height*geometry.scale),view.effectStrength,view.effectDecayActive ? 1 : 0)
        return MetalRenderFrame(effect:view.terminalEffect,pixelAligned:view.pixelAligned,horizontalPadding:view.horizontalPadding,effectOptions:cursor,linkUnderlines:view.linkUnderlineRects,capturedAtNanoseconds:capturedAt,geometry:geometry,rows:rows,foreground:Self.rgba(fg),background:Self.rgba(bg),
                                decorationMetrics:metrics,antialias:view.antialiasText,cacheEpoch:cacheEpoch,
                                estimatedBytes:textBytes+bitmapBytes)
    }
}
#endif
#endif
