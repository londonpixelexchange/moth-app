#if os(macOS)
import AppKit
import CoreText

/// Capture the shaped, grid-fitted text before presenting a save panel.
/// Only selected cells enter shaping, including on partial first/last lines.
public struct TerminalArtwork {
    public struct Glyph {
        public let id: CGGlyph
        public let font: NSFont
        public let origin: CGPoint
        public let color: NSColor
    }
    public struct Row {
        public var fills: [(CGRect,NSColor)] = []
        public var glyphs: [Glyph] = []
        public var decorations: [(CGRect,NSColor)] = []
        public var custom: CGImage?
        public var underlay:CGImage?
        public var overlay: CGImage?
        public let bounds: CGRect
    }
    public let size: CGSize
    public let paper: NSColor
    public let rows: [Row]
}

extension TerminalView {
    public func artwork(selectionOnly:Bool) throws -> TerminalArtwork {
        let b = terminal.displayBuffer
        let invalid = NSError(domain:"Terminal",code:1,userInfo:[NSLocalizedDescriptionKey:"Choose a smaller text region of up to 100,000 cells and 1,000 lines."])
        let first = selectionOnly ? min(selection.start.row,selection.end.row) : b.yDisp
        let end = selectionOnly ? min(b.lines.count,max(selection.start.row,selection.end.row)+1) : b.yDisp+b.rows
        guard first >= 0,end <= b.lines.count,end > first,end-first <= 1000,b.cols <= 4096 else { throw invalid }
        var ranges: [(Int,Range<Int>)] = []
        for row in first..<end {
            let line = b.lines[row]
            let available = 0..<min(line.count,b.cols)
            guard var span = selectionOnly ? selectedColumnsRange(row:row,cols:b.cols)?.clamped(to:available) : available,
                  !span.isEmpty else { continue }
            if span.lowerBound > 0,line[span.lowerBound-1].width == 2 { span = (span.lowerBound-1)..<span.upperBound }
            if span.upperBound < available.upperBound,line[span.upperBound-1].width == 2 { span = span.lowerBound..<(span.upperBound+1) }
            ranges.append((row,span))
        }
        guard let left = ranges.map({$0.1.lowerBound}).min(),let right = ranges.map({$0.1.upperBound}).max(),
              (right-left)*ranges.count <= 100000 else { throw invalid }
        let w = cellDimension.width,h = cellDimension.height
        let baseline = textBaseline
        let metrics = decorationMetrics(backingScaleFactor())
        let size = CGSize(width:CGFloat(right-left)*w,height:CGFloat(ranges.count)*h)
        guard size.width <= 16000,size.height <= 16000 else { throw invalid }
        var result: [TerminalArtwork.Row] = []
        var bitmapBudget = 40_000_000
        for (i,entry) in ranges.enumerated() {
            let (row,span) = entry
            let line = BufferLine(cols:right-left)
            for x in span { line[x-left] = b.lines[row][x] }
            // A synthetic row cannot acquire the user's selection highlight.
            let info = buildAttributedString(row:-1,line:line,cols:right-left,preparingSegments:{ $0.prepare() })
            let y = CGFloat(ranges.count-1-i)*h
            let bounds = CGRect(x:0,y:y,width:size.width,height:h)
            var output = TerminalArtwork.Row(bounds:bounds)
            for x in (span.lowerBound-left)..<(span.upperBound-left) {
                let attr = line[x].attribute
                let colors = cellColors(attr)
                let box = CGRect(x:CGFloat(x)*w,y:y,width:w,height:h)
                if colors.background.cgColor.alpha > 0 {
                    if let last = output.fills.last,last.1 == colors.background,last.0.maxX == box.minX {
                        output.fills[output.fills.count-1].0 = last.0.union(box)
                    } else { output.fills.append((box,colors.background)) }
                }
                for (flag,offset,weight) in [(CharacterStyle.underline,metrics.underlinePosition,metrics.underlineThickness),(.crossedOut,metrics.strike,metrics.strikeWidth)] where attr.style.contains(flag) {
                    output.decorations.append((CGRect(x:box.minX,y:y+baseline+offset-weight/2,width:w,height:weight),colors.foreground))
                }
            }
            for segment in info.segments { for run in segment.runs {
                let ink = run.attributes[.foregroundColor] as? NSColor ?? nativeForegroundColor
                for j in run.glyphs.indices {
                    let p = run.positions[j]
                    output.glyphs.append(.init(id:run.glyphs[j],font:run.font,origin:CGPoint(x:p.x+horizontalPadding,y:y+baseline+p.y),color:ink))
                }
            } }
            if !info.boxDrawings.isEmpty || !info.powerline.isEmpty || !info.blockElements.isEmpty || !info.protocolGlyphs.isEmpty {
                let width = Int(ceil(size.width*3)),height = Int(ceil(h*3))
                bitmapBudget -= width*height
                guard bitmapBudget >= 0,let ctx = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { throw invalid }
                ctx.scaleBy(x:CGFloat(width)/size.width,y:CGFloat(height)/h)
                drawBoxDrawings(info.boxDrawings,lineOrigin:.zero,in:ctx)
                drawBlockElements(info.blockElements,lineOrigin:.zero,in:ctx)
                drawPowerline(info.powerline,lineOrigin:.zero,in:ctx)
                for item in info.protocolGlyphs {
                    ctx.setFillColor(item.color.cgColor)
                    item.glyph.draw(in:ctx,span:CGRect(x:CGFloat(item.column)*w,y:0,width:CGFloat(item.width)*w,height:h),baseline:baseline)
                }
                output.custom = ctx.makeImage()
            }
            result.append(output)
        }
        return TerminalArtwork(size:size,paper:nativeBackgroundColor.withAlphaComponent(1),rows:result)
    }
}
#endif
