#if os(iOS)
import UIKit
import CoreText

/// The UIKit adapter snapshots only visible, cell-aligned text. Complex
/// graphics, fractional scrolling and oversized rows use the native path.
final class MetalRenderFrameCapture {
    private var sequence: UInt64 = 0
    private var epoch: UInt64 = 0
    func invalidate() { epoch &+= 1 }

    static func rgba(_ color: UIColor) -> SIMD4<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green:&g, blue:&b, alpha:&a) else { return .zero }
        return SIMD4(Float(r*a), Float(g*a), Float(b*a), Float(a))
    }

    @MainActor func capture(_ view: TerminalView) -> MetalRenderFrame? {
        let started = DispatchTime.now().uptimeNanoseconds
        let buffer = view.terminal.displayBuffer
        let version = view.terminal.searchContentVersion
        let bounds = view.bounds, scale = view.contentScaleFactor
        // UIKit draws interactive selection handles in the native pass.
        guard !view.selection.active, let cell = view.cellDimension, cell.width > 0, cell.height > 0,
              bounds.minX == 0, bounds.minY >= 0, bounds.minY.isFinite,
              bounds.width > 0, bounds.height > 0, scale > 0,
              bounds.width*scale <= 8192, bounds.height*scale <= 8192,
              !buffer.hasAnyImages, view.terminal.kittyGraphicsState.placementsByKey.isEmpty,
              buffer.cols > 0, buffer.cols <= 4096 else { return nil }
        let first = bounds.minY / cell.height
        guard first.rounded() == first, first < CGFloat(buffer.lines.count),
              bounds.height / cell.height <= 1024 else { return nil }
        let start = Int(first), count = min(buffer.lines.count-start,Int(ceil(bounds.height/cell.height)))
        let geometry = MetalRenderGeometry(bounds: CGRect(origin:.zero,size:bounds.size),
            frameHeight:bounds.height,scale:scale,cellDimension:cell,columns:buffer.cols,
            pixelWidth:Int(ceil(bounds.width*scale)),pixelHeight:Int(ceil(bounds.height*scale)))
        let font = view.fontSet.normal
        let descent = ceil(CTFontGetDescent(font)+CTFontGetLeading(font))
        let thickness = max(1/scale,round(scale*view.fontSet.underlineThickness())/scale)
        let metrics = TerminalDecorationMetrics(scale:scale,cellWidth:cell.width,
            underlinePosition:min(0,max(view.fontSet.underlinePosition(),thickness*2-descent)),
            underlineThickness:thickness,strike:CTFontGetXHeight(font)/2,strikeWidth:thickness,
            bottom:-descent,top:cell.height-descent)
        let traits = view.traitCollection
        func resolved(_ color:UIColor) -> UIColor {
            let value = color.resolvedColor(with:traits)
            return UIColor(cgColor:value.cgColor)
        }
        var rows = [MetalRenderRow]()
        let limit = MetalRenderFrame.maximumTextBytes / 2
        var bytes = 0
        for visible in 0..<count {
            let source = start + visible, line = buffer.lines[source]
            guard line.renderMode == .single, line.sizedRuns == nil,
                  line.count >= buffer.cols else { return nil }
            view.observeBlink(in:line)
            var inputs = [ViewLineSegmentInput]()
            let budget = ViewLineInputBudget(maximumBytes:limit-bytes)
            let info = view.buildAttributedString(row:source,line:line,cols:buffer.cols,preparingSegments:{ input in
                let text = NSMutableAttributedString(attributedString:input.attributedString)
                input.attributedString.enumerateAttributes(in:NSRange(location:0,length:text.length)) { attrs, range, _ in
                    for (key,value) in attrs {
                        if let color = value as? UIColor { text.addAttribute(key,value:resolved(color),range:range) }
                    }
                }
                inputs.append(ViewLineSegmentInput(column:input.column,characterCount:input.characterCount,
                    attributedString:NSAttributedString(attributedString:text),utf16Columns:input.utf16Columns,
                    utf16Widths:input.utf16Widths,cellWidth:input.cellWidth))
                return ViewLineSegment(input:input,runs:[])
            },inputBudget:budget)
            guard !budget.rejected, info.images == nil, info.kittyPlaceholders.isEmpty,
                  info.blockElements.isEmpty, info.boxDrawings.isEmpty, info.powerline.isEmpty,
                  info.protocolGlyphs.isEmpty else { return nil }
            bytes += 256 + buffer.cols*256 + inputs.reduce(0) { $0 + 256 + $1.attributedString.length*160 }
            guard bytes <= limit else { return nil }
            let backgrounds = info.cellBackgrounds.map {
                MetalRenderBackground(column:$0.column,columnWidth:$0.columnWidth,color:Self.rgba(resolved($0.color)))
            }
            let bottom = bounds.height - CGFloat(visible+1)*cell.height
            let rect = CGRect(x:0,y:bottom,width:bounds.width,height:cell.height)
            // Fresh identities avoid stale row reuse across UIKit trait or
            // palette changes. Shaped runs and glyph atlas entries still reuse.
            sequence &+= 1
            let content = info.uniformBackground.map { MetalRenderRowContent.solid(Self.rgba(resolved($0))) }
                ?? .text(segments:inputs,cellBackgrounds:backgrounds)
            rows.append(MetalRenderRow(identity:sequence,revision:line.renderRevision,sourceRow:source,
                visibleRow:visible,rect:rect,phase:0,baseline:bottom+descent,
                selection:view.selectedColumnsRange(row:source,cols:buffer.cols),blinkVisible:view.textBlinkVisible,
                graphicsVersion:0,graphicsRow:0,content:content))
        }
        guard view.bounds == bounds, view.terminal.displayBuffer === buffer,
              view.terminal.searchContentVersion == version else { return nil }
        return MetalRenderFrame(capturedAtNanoseconds:started,geometry:geometry,rows:rows,
            foreground:Self.rgba(resolved(view.nativeForegroundColor)),
            background:Self.rgba(resolved(view.nativeBackgroundColor)),decorationMetrics:metrics,
            antialias:true,cacheEpoch:epoch,estimatedBytes:bytes)
    }
}
#endif
