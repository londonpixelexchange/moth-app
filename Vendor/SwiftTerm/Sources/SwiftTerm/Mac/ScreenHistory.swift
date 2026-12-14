#if os(macOS)
import AppKit

/// Visible text state only. The decoder never sends bytes to the parser.
public struct ScreenGeometry: Codable, Equatable {
    public let columns, rows, x, y: Int
    public let alternate, hidden: Bool
    public init(columns:Int,rows:Int,x:Int,y:Int,alternate:Bool,hidden:Bool) {
        self.columns = columns
        self.rows = rows
        self.x = x
        self.y = y
        self.alternate = alternate
        self.hidden = hidden
    }
    public var valid: Bool {
        (2...500).contains(columns) && (1...250).contains(rows) && columns*rows <= 50000 &&
            (0..<columns).contains(x) && (0..<rows).contains(y)
    }
}

public enum ScreenHistoryError: LocalizedError {
    case invalid, limit
    public var errorDescription: String? {
        switch self {
        case .invalid: return "This recording is damaged or uses an unsupported format."
        case .limit: return "Recording stopped at the size, time or terminal grid limit."
        }
    }
}

/// Cache the previous screen's immutable row bytes while recording.
public final class ScreenCapture {
    private var lines: [(BufferLine,UInt64,Data)] = []
    private var palette: [UInt16] = []
    private var colours: [Attribute:[UInt8]] = [:]
    public init() {}
    public func read(_ view:TerminalView) throws -> (ScreenGeometry,[Data]) {
        let terminal = view.terminal!, b = terminal.displayBuffer
        let geometry = ScreenGeometry(columns:b.cols,rows:b.rows,x:min(b.cols-1,max(0,b.x)),y:b.y,
                                      alternate:terminal.isDisplayBufferAlternate,hidden:terminal.cursorHidden)
        guard geometry.valid, b.yBase >= 0, b.yBase+b.rows <= b.lines.count else { throw ScreenHistoryError.limit }
        func rgb(_ colour:NSColor) -> [UInt8] {
            guard let c = colour.usingColorSpace(.sRGB) else { return [0,0,0] }
            return [c.redComponent,c.greenComponent,c.blueComponent].map { UInt8(clamping:Int(round($0*255))) }
        }
        var signature = terminal.ansiColors.flatMap { [$0.red,$0.green,$0.blue] }
        signature += (rgb(view.nativeForegroundColor)+rgb(view.nativeBackgroundColor)).map { UInt16($0) }
        signature.append(terminal.reverseVideo ? 1 : 0)
        signature.append(view.brightenBold ? 1 : 0)
        signature.append(view.faintColour == "dim" ? 1 : 0)
        signature.append(view.useBrightColors ? 1 : 0)
        signature.append(UInt16(b.cols))
        signature.append(terminal.kittyGraphicsState.placementsByKey.values.contains { $0.isVirtual } ? 1 : 0)
        if signature != palette {
            lines.removeAll()
            colours.removeAll()
            palette = signature
        }
        var virtual:[UInt32:[KittyPlacementRecord]] = [:]
        for placement in terminal.kittyGraphicsState.placementsByKey.values where placement.isVirtual && placement.isAlternateBuffer == terminal.isCurrentBufferAlternate {
            virtual[placement.imageId,default:[]].append(placement)
        }
        var imageCache:[UInt32:NSImage] = [:]
        var next: [(BufferLine,UInt64,Data)] = []
        var total = 0
        for row in 0..<b.rows {
            let line = b.lines[b.yBase+row]
            guard line.count >= b.cols else { throw ScreenHistoryError.limit }
            if virtual.isEmpty,line.images == nil,row < lines.count, lines[row].0 === line, lines[row].1 == line.renderRevision {
                next.append(lines[row])
                total += lines[row].2.count
                continue
            }
            let info = virtual.isEmpty ? nil : view.buildAttributedString(row:b.yBase+row,line:line,cols:b.cols)
            let placeholders = Set(info?.kittyPlaceholders.map { $0.col } ?? [])
            var bytes = Data()
            var x = 0
            while x < b.cols {
                let cell = line[x], attr = cell.attribute
                let width = cell.width == 2 && x+1 < b.cols ? 2 : 1
                let text = cell.code == 0 || placeholders.contains(x) || attr.style.contains(.invisible) ? " " : String(terminal.getCharacter(for:cell))
                guard text.utf8.count <= 255 else { throw ScreenHistoryError.limit }
                if colours[attr] == nil {
                    if colours.count >= 4096 { colours.removeAll() }
                    let fg = view.mapColor(color:attr.fg,isFg:true,isBold:attr.style.contains(.bold),useBrightColors:view.useBrightColors)
                    let bg = view.mapColor(color:attr.bg,isFg:false,isBold:false)
                    colours[attr] = rgb(fg)+rgb(bg)
                }
                bytes.append(UInt8(width))
                var style = attr.style
                if view.faintColour != "dim" { style.remove(.dim) }
                bytes.append(style.rawValue)
                bytes.append(contentsOf:colours[attr]!)
                bytes.append(UInt8(text.utf8.count))
                bytes.append(contentsOf:text.utf8)
                x += width
            }
            if line.images?.isEmpty == false || !placeholders.isEmpty {
                try Self.appendGraphics(line.images ?? [],view:view,columns:b.cols,to:&bytes,info:info,virtual:virtual,cache:&imageCache)
            }
            total += bytes.count
            guard total <= 12_000_000 else { throw ScreenHistoryError.limit }
            next.append((line,line.renderRevision,bytes))
        }
        guard total <= 12_000_000 else { throw ScreenHistoryError.limit }
        lines = next
        return (geometry,next.map { $0.2 })
    }

    // Store only the composited visible stripe. No source filenames, file formats or protocol payloads.
    private static func appendGraphics(_ images:[TerminalImage],view:TerminalView,columns:Int,to bytes:inout Data,info:ViewLineInfo?,virtual:[UInt32:[KittyPlacementRecord]],cache:inout [UInt32:NSImage]) throws {
        let cell = view.cellDimension!
        let w = Int(ceil(cell.width*CGFloat(columns))),h = Int(ceil(cell.height))
        guard w > 0,h > 0,w <= 16000,h <= 256,w*h <= 524288,
              let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                                  space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw ScreenHistoryError.limit }
        let stripes = images.compactMap { $0 as? TerminalView.AppleImage }
        let kitty = stripes.filter { $0.kittyIsKitty }.sorted { a,b in
            if a.kittyZIndex != b.kittyZIndex { return a.kittyZIndex < b.kittyZIndex }
            return (a.kittyImageId ?? 0) < (b.kittyImageId ?? 0)
        }
        let behind = kitty.contains { $0.kittyZIndex < 0 }
        guard let pixels = ctx.data else { throw ScreenHistoryError.limit }
        bytes.append(0)
        for dimension in [w | (behind ? 0x8000 : 0),h] {
            bytes.append(UInt8(truncatingIfNeeded:dimension))
            bytes.append(UInt8(dimension >> 8))
        }
        let scale = view.getImageScale()
        func paint(_ stripe:TerminalView.AppleImage) {
            let x = CGFloat(stripe.col)*cell.width + CGFloat(stripe.kittyPixelOffsetX)/scale
            let y = cell.height - CGFloat(stripe.pixelHeight) + CGFloat(stripe.kittyPixelOffsetY)/scale
            stripe.image.draw(in:CGRect(x:x,y:y,width:CGFloat(stripe.pixelWidth),height:CGFloat(stripe.pixelHeight)))
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext:ctx,flipped:false)
        if behind {
            for stripe in kitty where stripe.kittyZIndex < 0 { paint(stripe) }
            ctx.flush()
            bytes.append(pixels.assumingMemoryBound(to:UInt8.self),count:w*h*4)
            ctx.clear(CGRect(x:0,y:0,width:w,height:h))
        }
        if let info,!info.kittyPlaceholders.isEmpty {
            view.drawVirtualPlacements(info,at:.zero,in:ctx,placements:virtual,cache:&cache)
        }
        for stripe in kitty where stripe.kittyZIndex >= 0 { paint(stripe) }
        for stripe in stripes where !stripe.kittyIsKitty { paint(stripe) }
        ctx.flush()
        bytes.append(pixels.assumingMemoryBound(to:UInt8.self),count:w*h*4)
    }
    public static func graphicOffset(_ data:Data) -> Int? {
        var i = data.startIndex
        while i < data.endIndex {
            if data[i] == 0 { return i }
            guard data.endIndex-i >= 9 else { return nil }
            i += 9+Int(data[i+8])
        }
        return nil
    }
    public static func layered(_ data:Data,at i:Int) -> Bool {
        data.endIndex-i >= 5 && data[i+2] & 128 != 0
    }
    fileprivate static func stripe(_ data:Data,at i:Int,under:Bool = false) throws -> CGImage {
        guard data.endIndex-i >= 5 else { throw ScreenHistoryError.invalid }
        let two = layered(data,at:i)
        let w = Int(data[i+1])+256*Int(data[i+2] & 127),h = Int(data[i+3])+256*Int(data[i+4])
        guard (1...16000).contains(w),(1...256).contains(h),w*h <= 524288,
              data.endIndex-i == 5+w*h*(two ? 8 : 4) else { throw ScreenHistoryError.invalid }
        let start = i+5+(two && !under ? w*h*4 : 0)
        guard let provider = CGDataProvider(data:data.subdata(in:start..<start+w*h*4) as CFData),
              let image = CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,
                    space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent)
        else { throw ScreenHistoryError.invalid }
        return image
    }
    public static func validate(_ data:Data, columns:Int) throws {
        try decode(data,columns:columns,apply:nil)
    }
    fileprivate static func decode(_ data:Data,columns:Int,apply:((Int,Attribute,Character,Int8)->Void)?) throws {
        var i = data.startIndex, x = 0
        func colour(_ j:Int) -> Attribute.Color { .trueColor(red:data[j],green:data[j+1],blue:data[j+2]) }
        while i < data.endIndex {
            if data[i] == 0 {
                _ = try stripe(data,at:i)
                break
            }
            guard data.endIndex-i >= 9 else { throw ScreenHistoryError.invalid }
            let width = Int(data[i]), n = Int(data[i+8])
            guard width == 1 || width == 2, x+width <= columns, n > 0, n <= data.endIndex-i-9,
                  let text = String(bytes:data[(i+9)..<(i+9+n)],encoding:.utf8),text.count == 1,let ch = text.first
            else { throw ScreenHistoryError.invalid }
            if let apply {
                let attr = Attribute(fg:colour(i+2),bg:colour(i+5),style:CharacterStyle(rawValue:data[i+1]))
                apply(x,attr,ch,Int8(width))
            }
            x += width
            i += n+9
        }
        guard x == columns else { throw ScreenHistoryError.invalid }
    }
}

/// A detached rendering surface with no process or host delegate.
public final class ScreenPlayback {
    private let view: TerminalView
    public init(font:NSFont) {
        view = TerminalView(frame:NSRect(x:0,y:0,width:640,height:400),font:font)
    }
    public var font:NSFont { view.font }
    public var cellSize:CGSize { view.cellDimension }
    public func artwork(_ geometry:ScreenGeometry,lines:[Data]) throws -> TerminalArtwork {
        _ = try install(geometry,lines:lines)
        let art = try view.artwork(selectionOnly:false)
        var rows = art.rows
        for (i,data) in lines.enumerated() {
            if let offset = ScreenCapture.graphicOffset(data) {
                rows[i].underlay = view.playbackUnderlays[i]
                rows[i].overlay = try ScreenCapture.stripe(data,at:offset)
            }
        }
        return TerminalArtwork(size:art.size,paper:art.paper,rows:rows)
    }
    private func install(_ geometry:ScreenGeometry,lines:[Data]) throws -> CGSize {
        guard geometry.valid,lines.count == geometry.rows,let cell = view.cellDimension else { throw ScreenHistoryError.invalid }
        let size = CGSize(width:cell.width*CGFloat(geometry.columns),height:cell.height*CGFloat(geometry.rows))
        guard size.width > 0,size.height > 0 else { throw ScreenHistoryError.invalid }
        if view.frame.size != size { view.setFrameSize(size) }
        let terminal = view.terminal!
        terminal.resize(cols:geometry.columns,rows:geometry.rows)
        view.playbackUnderlays.removeAll(keepingCapacity:true)
        for (row,bytes) in lines.enumerated() {
            if let i = ScreenCapture.graphicOffset(bytes),ScreenCapture.layered(bytes,at:i) {
                view.playbackUnderlays[row] = try ScreenCapture.stripe(bytes,at:i,under:true)
            }
            guard let line = terminal.getLine(row:row),line.count >= geometry.columns else { throw ScreenHistoryError.invalid }
            try ScreenCapture.decode(bytes,columns:geometry.columns) { x,attr,ch,width in
                line[x] = terminal.makeCharData(attribute:attr,char:ch,size:width)
                if width == 2 { line[x+1] = terminal.makeCharData(attribute:attr,code:0,size:0) }
            }
        }
        return size
    }
    public func draw(_ geometry:ScreenGeometry,lines:[Data],in context:CGContext,bounds:CGRect,cursor:Bool = true,inkOnly:Bool = false) throws {
        let size = try install(geometry,lines:lines)
        let cell = cellSize
        context.saveGState()
        // AppKit labels can leave a flipped text matrix and a text origin in
        // the context. Terminal glyph positions are already in grid space.
        let matrix = context.textMatrix, position = context.textPosition
        defer {
            context.restoreGState()
            context.textMatrix = matrix
            context.textPosition = position
        }
        context.textMatrix = .identity
        context.textPosition = .zero
        let scale = min(bounds.width/size.width,bounds.height/size.height)
        context.translateBy(x:bounds.midX-size.width*scale/2,y:bounds.midY-size.height*scale/2)
        context.scaleBy(x:scale,y:scale)
        context.clip(to:view.bounds)
        view.renderCPUFrame(in:context,inkOnly:inkOnly)
        if inkOnly { context.setBlendMode(.destinationOut) }
        for (i,data) in lines.enumerated() {
            if let offset = ScreenCapture.graphicOffset(data) {
                let image = try ScreenCapture.stripe(data,at:offset)
                context.draw(image,in:CGRect(x:0,y:CGFloat(geometry.rows-i-1)*cell.height,width:size.width,height:cell.height))
            }
        }
        if !inkOnly && cursor && !geometry.hidden {
            context.setBlendMode(.difference)
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x:CGFloat(geometry.x)*cell.width,y:CGFloat(geometry.rows-geometry.y-1)*cell.height,width:cell.width,height:cell.height))
        }
    }
}
#endif
