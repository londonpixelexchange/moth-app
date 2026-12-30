#if os(macOS) || os(iOS)
#if os(macOS)
import AppKit
#else
import UIKit
import CoreText
#endif
import Metal
import QuartzCore

/// Immutable atlas regions can be read by queued frames while new regions are
/// uploaded. Resetting the atlas drops ownership; Metal retains in-flight pages.
private final class TerminalTextAtlas {
    struct Key: Hashable {
        let font: TTFont
        let glyphs: [CGGlyph]
        let coordinates: [CGFloat]
        let decoration: Int
        let decorationMetrics: [CGFloat]
        let scale: CGFloat
        let antialias: Bool
    }
    struct Sprite {
        let texture: MTLTexture
        let pixels: CGRect
        let ink: CGRect
        let colored: Bool
        let uv: SIMD4<Float>
    }
    struct Page {
        let texture: MTLTexture
        var x = 0, y = 0, rowHeight = 0
    }
    let device: MTLDevice
    let queue: MTLCommandQueue
    private(set) var frameBlits: [MTLCommandBuffer] = []
    func beginFrame() { frameBlits.removeAll(keepingCapacity:true) }
    var pages: [Page] = []
    var sprites: [Key:Sprite] = [:]
    var glyphHits = 0, glyphRequests = 0
    private(set) var rasterized = 0
    private(set) var generation = 0
    private(set) var growths = 0
    var allocatedBytes: Int { pages.reduce(0) { $0+$1.texture.width*$1.texture.height*4 } }
    init(device: MTLDevice,queue: MTLCommandQueue) { self.device = device; self.queue = queue }
    func reset() { generation &+= 1; pages.removeAll(); sprites.removeAll(); glyphs.removeAll(); emptyGlyphs.removeAll(); fonts.removeAll() }
    enum Failure: Error { case allocation }
    func sprite(run: PreparedViewRun,baseline: CGFloat,scale: CGFloat,decoration: Bool,
                metrics: TerminalDecorationMetrics,cellHeight: CGFloat,antialias: Bool) throws -> (Sprite,CGPoint)? {
        guard let firstGlyph = run.positions.first else { return nil }
        let left = CGFloat(run.startColumn)*metrics.cellWidth
        let right = CGFloat(run.endColumn)*metrics.cellWidth
        let first = decoration ? CGPoint(x:left,y:0):firstGlyph
        let origin = CGPoint(x:floor(first.x*scale),y:floor(baseline*scale))
        var coordinates: [CGFloat] = []
        let style = decoration ? (run.attributes[NSAttributedString.Key("SwiftTermUnderlineStyle")] as? Int ?? -(run.attributes[.underlineStyle] as? Int ?? 1)) : 0
        if decoration {
            coordinates = [left*scale-origin.x,baseline*scale-origin.y,right*scale-origin.x,baseline*scale-origin.y]
        } else {
            coordinates.reserveCapacity(run.positions.count*2)
            for p in run.positions { coordinates.append(p.x*scale-origin.x); coordinates.append((p.y+baseline)*scale-origin.y) }
        }
        let key = Key(font:run.font,glyphs:decoration ? []:run.glyphs,coordinates:coordinates,decoration:style,
                      decorationMetrics:decoration ? [left,metrics.cellWidth,metrics.underlinePosition,metrics.underlineThickness,
                        metrics.amplitude,metrics.cycles,metrics.strike,metrics.strikeWidth,metrics.bottom,metrics.top,
                        run.attributes[.strikethroughStyle] == nil ? 0 : 1,run.attributes[.underlineStyle] == nil ? 0 : 1]:[],scale:scale,antialias:antialias)
        if let sprite = sprites[key] { return (sprite,origin) }
        let positions = stride(from:0,to:coordinates.count,by:2).map { CGPoint(x:coordinates[$0]/scale,y:coordinates[$0+1]/scale) }
        var ink = CGRect.null
        if decoration {
            // The same CoreGraphics decoration routine is used by both paths.
            let pad = max(4,cellHeight*scale)
            let left = min(coordinates[0],coordinates[2])
            let right = max(coordinates[0],coordinates[2])
            ink = CGRect(x:floor(left)-1,y:-pad,width:ceil(right-left)+2,height:pad*2)
        } else {
            var boxes = [CGRect](repeating:.zero,count:run.glyphs.count)
            run.glyphs.withUnsafeBufferPointer { glyphs in
                CTFontGetBoundingRectsForGlyphs(run.font,.horizontal,glyphs.baseAddress!,&boxes,glyphs.count)
            }
            for index in boxes.indices where !boxes[index].isEmpty {
                let b = boxes[index]
                ink = ink.union(CGRect(x:b.minX*scale+coordinates[index*2],y:b.minY*scale+coordinates[index*2+1],width:b.width*scale,height:b.height*scale))
            }
            if ink.isNull || ink.isEmpty { return nil }
            ink = CGRect(x:floor(ink.minX)-1,y:floor(ink.minY)-1,width:ceil(ink.maxX)-floor(ink.minX)+2,height:ceil(ink.maxY)-floor(ink.minY)+2)
        }
        let width = Int(ink.width),height = Int(ink.height)
        guard width > 0,height > 0,width <= 2048,height <= 2048,
              let context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { throw Failure.allocation }
        context.translateBy(x:-ink.minX,y:-ink.minY); context.scaleBy(x:scale,y:scale)
        context.setShouldAntialias(antialias); context.setAllowsAntialiasing(antialias)
        context.setShouldSmoothFonts(false); context.setAllowsFontSmoothing(false)
        if decoration {
            var attrs = run.attributes; attrs.removeValue(forKey:.underlineColor)
            drawTerminalRunDecoration(attrs,from:positions[0],toX:positions[1].x,patternOffset:left,
                                      metrics:metrics,defaultColor:CGColor(gray:1,alpha:1),antialias:antialias,in:context)
        } else {
            context.setFillColor(CGColor(gray:1,alpha:1))
            run.glyphs.withUnsafeBufferPointer { glyphs in positions.withUnsafeBufferPointer { positions in
                CTFontDrawGlyphs(run.font,glyphs.baseAddress!,positions.baseAddress!,glyphs.count,context)
            } }
        }
        let colored = !decoration && CTFontGetSymbolicTraits(run.font).contains(.traitColorGlyphs)
        guard let sprite = try uploadTrimmed(context:context,ink:ink,colored:colored) else { return nil }
        sprites[key] = sprite
        return (sprite,origin)
    }
    struct GlyphKey: Hashable {
        let font: Int
        let glyph: CGGlyph
        let x: CGFloat
        let y: CGFloat
        let scale: CGFloat
        let antialias: Bool
    }
    struct FontHandle { let index: Int; let emptySpace: CGGlyph? }
    private var fonts: [TTFont:FontHandle] = [:]
    private var nextFont = 0
    func fontHandle(_ font: TTFont) -> FontHandle {
        if let cached = fonts[font] { return cached }
        var character: UniChar = 32,glyph: CGGlyph = 0
        let mapped = CTFontGetGlyphsForCharacters(font,&character,&glyph,1)
        let empty = mapped && CTFontGetBoundingRectsForGlyphs(font,.horizontal,&glyph,nil,1).isEmpty
        let handle = FontHandle(index:nextFont,emptySpace:empty ? glyph:nil)
        nextFont += 1; fonts[font] = handle; return handle
    }
    private var glyphs: [GlyphKey:Sprite] = [:]
    private var emptyGlyphs = Set<GlyphKey>()
    func glyph(font: TTFont,fontIndex: Int,glyph: CGGlyph,position: CGPoint,scale: CGFloat,antialias: Bool) throws -> (Sprite,CGPoint)? {
        var origin = CGPoint(x:floor(position.x*scale),y:floor(position.y*scale))
        // Arithmetic on repeated cell advances can differ by a few ulps.
        // Stabilize phases to 1/4096 pixel rather than caching duplicate masks.
        var x = ((position.x*scale-origin.x)*4096).rounded()/4096
        var y = ((position.y*scale-origin.y)*4096).rounded()/4096
        if x == 1 { origin.x += 1; x = 0 }; if y == 1 { origin.y += 1; y = 0 }
        let key = GlyphKey(font:fontIndex,glyph:glyph,x:x,y:y,scale:scale,antialias:antialias)
        glyphRequests &+= 1
        if let sprite = glyphs[key] { glyphHits &+= 1; return (sprite,origin) }
        if emptyGlyphs.contains(key) { glyphHits &+= 1; return nil }
        var value = glyph
        let box = CTFontGetBoundingRectsForGlyphs(font,.horizontal,&value,nil,1)
        if box.isEmpty || box.isNull { emptyGlyphs.insert(key); return nil }
        let minX = floor(box.minX*scale+key.x)-1,minY = floor(box.minY*scale+key.y)-1
        let ink = CGRect(x:minX,y:minY,width:ceil(box.maxX*scale+key.x)-minX+1,height:ceil(box.maxY*scale+key.y)-minY+1)
        let width = Int(ink.width),height = Int(ink.height)
        guard width > 0,height > 0,width <= 2048,height <= 2048,
              let context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { throw Failure.allocation }
        context.translateBy(x:-ink.minX,y:-ink.minY); context.scaleBy(x:scale,y:scale)
        context.setShouldAntialias(antialias); context.setAllowsAntialiasing(antialias)
        context.setShouldSmoothFonts(false); context.setAllowsFontSmoothing(false)
        context.setFillColor(CGColor(gray:1,alpha:1))
        var point = CGPoint(x:key.x/scale,y:key.y/scale)
        let colored = CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
        if colored { context.translateBy(x:point.x,y:point.y); point = .zero }
        CTFontDrawGlyphs(font,&value,&point,1,context)
        guard let sprite = try uploadTrimmed(context:context,ink:ink,colored:colored) else {
            emptyGlyphs.insert(key)
            return nil
        }
        glyphs[key] = sprite
        return (sprite,origin)
    }
    // A decoration can span the full row but cover only a few scanlines.
    // Trim glyphs and decorations once, retaining every antialiased pixel.
    private func uploadTrimmed(context: CGContext,ink: CGRect,colored: Bool) throws -> Sprite? {
        guard let data = context.data else { throw Failure.allocation }
        defer { withExtendedLifetime(context) {} }
        let width = Int(ink.width), height = Int(ink.height), stride = context.bytesPerRow
        var left = width, right = 0, top = height, bottom = 0
        for row in 0..<height {
            let pixels = data.advanced(by:row*stride).assumingMemoryBound(to:UInt8.self)
            for col in 0..<width where pixels[col*4+3] != 0 {
                left = min(left,col); right = max(right,col+1)
                top = min(top,row); bottom = max(bottom,row+1)
            }
        }
        guard left < right else { return nil }
        let tight = CGRect(x:ink.minX+CGFloat(left),y:ink.minY+CGFloat(height-bottom),
                           width:CGFloat(right-left),height:CGFloat(bottom-top))
        return try upload(data:data.advanced(by:top*stride+left*4),stride:stride,ink:tight,colored:colored)
    }
    private func upload(data: UnsafeRawPointer,stride: Int,ink: CGRect,colored: Bool) throws -> Sprite {
        let width = Int(ink.width),height = Int(ink.height)
        if pages.isEmpty {
            guard addPage(width:width,height:height) else { throw Failure.allocation }
        } else if width > pages[pages.count-1].texture.width || height > pages[pages.count-1].texture.height {
            if !growPage(width:width,height:height) {
                if pages.count >= 4 { reset() }
                guard addPage(width:width,height:height) else { throw Failure.allocation }
            }
        }
        var index = pages.count-1
        if pages[index].x+width > pages[index].texture.width { pages[index].x = 0; pages[index].y += pages[index].rowHeight; pages[index].rowHeight = 0 }
        if pages[index].y+height > pages[index].texture.height {
            if growPage(width:width,height:height) { index = 0 }
            else {
                if pages.count >= 4 { reset() }
                guard addPage(width:width,height:height) else { throw Failure.allocation }; index = pages.count-1
            }
        }
        if pages[index].y+height > pages[index].texture.height {
            if pages.count >= 4 { reset() }
            guard addPage(width:width,height:height) else { throw Failure.allocation }; index = pages.count-1
        }
        let x = pages[index].x,y = pages[index].y,texture = pages[index].texture
        texture.replace(region:MTLRegionMake2D(x,y,width,height),mipmapLevel:0,withBytes:data,bytesPerRow:stride)
        pages[index].x += width; pages[index].rowHeight = max(pages[index].rowHeight,height)
        rasterized += 1
        return Sprite(texture:texture,pixels:CGRect(x:x,y:y,width:width,height:height),ink:ink,colored:colored,uv:SIMD4(Float(x)/Float(texture.width),Float(y)/Float(texture.height),Float(x+width)/Float(texture.width),Float(y+height)/Float(texture.height)))
    }
    /// Grow the initial small page before introducing texture switches. Old
    /// pages remain immutable and Metal retains them for already queued frames.
    private func growPage(width: Int,height: Int) -> Bool {
        guard pages.count == 1 else { return false }
        let old = pages[0].texture
        let side = max(old.width,old.height)
        guard side <= 1024, old.height+height <= 2048 else { return false }
        let size = side <= 512 && width <= 1024 && old.height+height <= 1024 ? 1024 : 2048
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:size,height:size,mipmapped:false)
        desc.usage = .shaderRead
        guard let larger = device.makeTexture(descriptor:desc),let command = queue.makeCommandBuffer(),let blit = command.makeBlitCommandEncoder() else { return false }
        blit.copy(from:old,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(x:0,y:0,z:0),sourceSize:MTLSize(width:old.width,height:old.height,depth:1),to:larger,destinationSlice:0,destinationLevel:0,destinationOrigin:MTLOrigin(x:0,y:0,z:0))
        blit.endEncoding(); command.commit(); frameBlits.append(command)
        // Reserve the copied quadrant; new CPU uploads never race the blit.
        pages[0] = Page(texture:larger,x:0,y:old.height,rowHeight:0)
        func remap(_ sprite: Sprite) -> Sprite {
            let rect = sprite.pixels, extent = Float(size)
            return Sprite(texture:larger,pixels:rect,ink:sprite.ink,colored:sprite.colored,uv:SIMD4(Float(rect.minX)/extent,Float(rect.minY)/extent,Float(rect.maxX)/extent,Float(rect.maxY)/extent))
        }
        sprites = sprites.mapValues(remap); glyphs = glyphs.mapValues(remap)
        generation &+= 1; growths += 1
        return true
    }
    private func addPage(width: Int,height: Int) -> Bool {
        let minimum = pages.isEmpty && width <= 512 && height <= 512 ? 512 : 1024
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:max(minimum,width),height:max(minimum,height),mipmapped:false)
        desc.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor:desc) else { return false }
        pages.append(Page(texture:texture)); return true
    }
}

struct MetalRenderStatistics {
    var glyphHits = 0, glyphRequests = 0
    var rasterizedRows = 0
    var presentedFrames = 0
    var renderedFrames = 0
    var rasterizedMasks = 0
    var atlasGrowths = 0
    var atlasBytes = 0
    var drawBatches = 0
    var shapeCacheHits = 0
    var shapedSegments = 0
    var lastSubmissionSeconds: Double = 0
    var lastDrawableWaitSeconds: Double = 0
    var lastDeviceSeconds: Double?
}

/// CoreText shapes text and rasterizes glyphs only on atlas misses. Metal
/// composes cached glyphs and decorations using instanced draws. Image/custom
/// rows retain the native rasterizer, and cached commands survive scrolling.
final class MetalTerminalRenderer {
    struct SegmentShapeKey: Hashable {
        let text: NSAttributedString
        let column: Int
        let utf16Columns: [Int]
        let utf16Widths: [Int]
        let cellWidth: CGFloat
        let paintSplit: Int
        let fingerprint: Int

        init(text: NSAttributedString,column: Int,utf16Columns: [Int],utf16Widths: [Int],cellWidth: CGFloat,paintSplit: Int = 0) {
            // A builder's NSMutableAttributedString must never remain a key.
            self.text = text.copy() as! NSAttributedString
            self.column = column; self.utf16Columns = utf16Columns; self.utf16Widths = utf16Widths; self.cellWidth = cellWidth
            self.paintSplit = paintSplit
            var hasher = Hasher()
            hasher.combine(self.text.string)
            self.text.enumerateAttributes(in:NSRange(location:0,length:self.text.length),options:[]) { attributes,range,_ in
                // Default enumeration uses longest effective ranges, so equal
                // strings built with different append boundaries hash equally.
                hasher.combine(range.location); hasher.combine(range.length)
                for key in attributes.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
                    hasher.combine(key.rawValue)
                    let value = attributes[key]!
                    if let object = value as? NSObject { hasher.combine(object.hash) }
                    else if let value = value as? AnyHashable { hasher.combine(value) }
                    else { hasher.combine(0) } // Equality remains authoritative for unknown values.
                }
            }
            // Hash contiguous integer maps in bulk. Keep both lengths and
            // compare the complete maps on a fingerprint match.
            hasher.combine(column)
            hasher.combine(utf16Columns.count)
            utf16Columns.withUnsafeBytes { hasher.combine(bytes:$0) }
            hasher.combine(utf16Widths.count)
            utf16Widths.withUnsafeBytes { hasher.combine(bytes:$0) }
            hasher.combine(cellWidth)
            hasher.combine(paintSplit)
            fingerprint = hasher.finalize()
        }
        func hash(into hasher: inout Hasher) { hasher.combine(fingerprint) }
        static func == (lhs: Self,rhs: Self) -> Bool {
            lhs.fingerprint == rhs.fingerprint && lhs.column == rhs.column && lhs.cellWidth == rhs.cellWidth && lhs.paintSplit == rhs.paintSplit &&
                lhs.utf16Columns == rhs.utf16Columns && lhs.utf16Widths == rhs.utf16Widths && lhs.text == rhs.text
        }
    }
    private struct SegmentShape {
        let runs: [PreparedViewRun]
        let bytes: Int
    }
    private static let shapeEntryLimit = 256
    private static let shapeByteLimit = 2*1024*1024
    private static let paintKeys: [NSAttributedString.Key] = [.foregroundColor,.backgroundColor,.selectionBackgroundColor,.underlineColor,.strikethroughColor]
    private var segmentShapes: [SegmentShapeKey:SegmentShape] = [:]
    private var shapeOrder = [SegmentShapeKey?](repeating:nil,count:shapeEntryLimit)
    private var shapeHead = 0,shapeTail = 0,shapeCount = 0,shapeBytes = 0
    private(set) var shapeCacheHits = 0
    private(set) var shapedSegments = 0
    // Changing log lines can evict every reusable shape without producing a
    // single hit. After a streak of misses, only build a full attributed key
    // for text seen recently. A collision only causes an extra exact lookup.
    struct ShapeAdmission {
        private static let missLimit = 4
        private var misses = 0
        private var recent = [Int](repeating:0,count:512)

        // Give a fresh display update a chance to reuse the first row
        // immediately, even when the preceding frame was entirely unique.
        mutating func beginFrame() { misses = 0 }

        mutating func shouldLookup(_ text: NSAttributedString) -> Bool {
            guard misses >= Self.missLimit else { return true }
            let fingerprint = text.string.hashValue
            let slot = fingerprint & (recent.count-1)
            let tag = fingerprint | 1 // Zero marks an empty slot.
            let repeated = recent[slot] == tag
            recent[slot] = tag
            return repeated
        }

        mutating func record(hit: Bool) {
            misses = hit ? 0 : min(Self.missLimit,misses+1)
        }
    }
    private var shapeAdmission = ShapeAdmission()

    /// A styled prefix and a plain suffix often survive many changes of color.
    /// Keep both spans in one CoreText line. Only the cache key omits paint.
    struct SplitPaint {
        let text: NSAttributedString
        let boundary: Int
        private let first: [NSAttributedString.Key:Any]
        private let second: [NSAttributedString.Key:Any]

        init?(_ source: NSAttributedString,attributes: [NSAttributedString.Key:Any],range: NSRange) {
            guard range.location == 0,range.length > 0,range.length < source.length else { return nil }
            var suffix = NSRange()
            let trailing = source.attributes(at:range.length,effectiveRange:&suffix)
            guard suffix.location == range.length,NSMaxRange(suffix) == source.length else { return nil }
            var left = attributes,right = trailing
            for key in MetalTerminalRenderer.paintKeys {
                left.removeValue(forKey:key)
                right.removeValue(forKey:key)
            }
            // A color-only boundary can separate ligatures and glyph runs.
            // Keep the exact key when removing paint would merge the spans.
            guard !(left as NSDictionary).isEqual(right as NSDictionary) else { return nil }
            let key = NSMutableAttributedString(string:source.string,attributes:left)
            key.setAttributes(right,range:suffix)
            text = key.copy() as! NSAttributedString
            boundary = range.length
            first = attributes
            second = trailing
        }

        func repaint(_ runs: [PreparedViewRun]) -> [PreparedViewRun]? {
            var painted: [PreparedViewRun] = []
            painted.reserveCapacity(runs.count)
            for run in runs {
                // Fallback fonts and bidi reordering break a one-to-one
                // correspondence between style spans and CoreText runs.
                let range = run.sourceRange
                let leading = range.location < boundary
                guard range.location >= 0,range.length > 0,
                      range.length <= (leading ? boundary:text.length)-range.location else { return nil }
                let paint = leading ? first:second
                var attributes = run.attributes
                for key in MetalTerminalRenderer.paintKeys { attributes[key] = paint[key] }
                painted.append(PreparedViewRun(attributes:attributes,font:run.font,glyphs:run.glyphs,positions:run.positions,
                                               startColumn:run.startColumn,endColumn:run.endColumn,sourceRange:range))
            }
            return painted
        }
    }

    /// Cache an entire shaping context. All font, feature, kerning and
    /// language attributes and the complete UTF-16 maps remain in the key.
    private func prepareSegment(_ input: ViewLineSegmentInput) -> ViewLineSegment {
        guard input.attributedString.length > 0 else { return input.prepare() }
        guard shapeAdmission.shouldLookup(input.attributedString) else {
            shapedSegments += 1
            return input.prepare()
        }
        var paint: [NSAttributedString.Key:Any] = [:]
        var split: SplitPaint?
        let text: NSAttributedString
        var range = NSRange()
        let attributes = input.attributedString.attributes(at:0,effectiveRange:&range)
        if range.location == 0,range.length == input.attributedString.length {
            var shaping = attributes
            for key in Self.paintKeys { paint[key] = shaping.removeValue(forKey:key) }
            text = NSAttributedString(string:input.attributedString.string,attributes:shaping)
        } else if let pair = SplitPaint(input.attributedString,attributes:attributes,range:range) {
            split = pair
            text = pair.text
        } else { text = input.attributedString.copy() as! NSAttributedString }
        let key = SegmentShapeKey(text:text,column:input.column,utf16Columns:input.utf16Columns,
                                  utf16Widths:input.utf16Widths,cellWidth:input.cellWidth,paintSplit:split?.boundary ?? 0)
        let runs: [PreparedViewRun]
        if let cached = segmentShapes[key] {
            shapeAdmission.record(hit:true)
            if let split {
                guard let painted = split.repaint(cached.runs) else {
                    shapedSegments += 1
                    return input.prepare()
                }
                shapeCacheHits += 1
                return ViewLineSegment(input:input,runs:painted)
            }
            runs = cached.runs; shapeCacheHits += 1
        } else {
            shapeAdmission.record(hit:false)
            let source = ViewLineSegmentInput(column:input.column,characterCount:input.characterCount,
                                             attributedString:split == nil ? text:input.attributedString,
                                             utf16Columns:input.utf16Columns,utf16Widths:input.utf16Widths,cellWidth:input.cellWidth)
            runs = source.prepare().runs; shapedSegments += 1
            // Include both map arrays, text, glyphs and positions in the budget;
            // entry count also bounds retained attribute/font dictionaries.
            let mapBytes = (input.utf16Columns.count+input.utf16Widths.count)*MemoryLayout<Int>.stride
            let glyphBytes = runs.reduce(0) { $0+256+$1.glyphs.count*MemoryLayout<CGGlyph>.stride+$1.positions.count*MemoryLayout<CGPoint>.stride }
            let bytes = 512+text.length*2+mapBytes+glyphBytes
            if bytes <= Self.shapeByteLimit {
                while shapeCount >= Self.shapeEntryLimit || shapeBytes+bytes > Self.shapeByteLimit {
                    if let oldest = shapeOrder[shapeHead],let old = segmentShapes.removeValue(forKey:oldest) { shapeBytes -= old.bytes }
                    shapeOrder[shapeHead] = nil; shapeHead = (shapeHead+1)%Self.shapeEntryLimit; shapeCount -= 1
                }
                segmentShapes[key] = SegmentShape(runs:runs,bytes:bytes); shapeBytes += bytes
                shapeOrder[shapeTail] = key; shapeTail = (shapeTail+1)%Self.shapeEntryLimit; shapeCount += 1
            }
        }
        let painted: [PreparedViewRun]
        if paint.isEmpty { painted = runs }
        else {
            painted = runs.map { run in
                var attributes = run.attributes
                for (key,value) in paint { attributes[key] = value }
                return PreparedViewRun(attributes:attributes,font:run.font,glyphs:run.glyphs,positions:run.positions,
                                       startColumn:run.startColumn,endColumn:run.endColumn,sourceRange:run.sourceRange)
            }
        }
        return ViewLineSegment(input:input,runs:painted)
    }

    let layer: CAMetalLayer
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    private let makeInkPipeline:()->MTLRenderPipelineState?
    private lazy var inkPipeline = makeInkPipeline()
    private struct RowKey: Hashable {
        let line: UInt64
        let revision: UInt64
        let width: Int
        let height: Int
        let phase: CGFloat
        let selection: Range<Int>?
        let blinkVisible: Bool
        let graphicsVersion: UInt64
        let graphicsRow: Int
        let solidColor: SIMD4<Float>?
    }
    private final class RowTexture {
        let texture: MTLTexture
        init(texture: MTLTexture) { self.texture = texture }
    }
    private var rowKeys: [UInt64:RowKey] = [:]
    private var lastCommand: MTLCommandBuffer?
    private var instanceBuffer: MTLBuffer?
    private var offscreenTexture: MTLTexture?
    private struct TextRow { let rect: CGRect; let batches: [Batch] }
    private var textRows: [RowKey:TextRow] = [:]
    // Worker-only diagnostic for bounded-cache regression checks.
    var cachedRowCount: Int { textRows.count+cache.count }
    private var textRowsGeneration = 0
    private var cache: [RowKey:RowTexture] = [:]
    private lazy var atlas = TerminalTextAtlas(device:device,queue:queue)
    private var geometry: MetalRenderGeometry?
    private var cacheEpoch: UInt64?
    private var cachedBytes = 0
    private(set) var rasterizedRows = 0
    private(set) var presentedFrames = 0
    private(set) var renderedFrames = 0
    var rasterizedMasks: Int { atlas.rasterized }
    var atlasGrowths: Int { atlas.growths }
    var atlasBytes: Int { atlas.allocatedBytes }
    private(set) var drawBatches = 0
    private(set) var lastSubmissionSeconds: Double = 0
    private(set) var lastDrawableWaitSeconds: Double = 0
    private(set) var lastDeviceSeconds: Double?
    init?(device: MTLDevice,layer: CAMetalLayer) {
        guard let queue = device.makeCommandQueue() else { return nil }
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct Instance { float4 rect; float4 uv; float4 color; float4 mode; };
        struct Out { float4 position [[position]]; float2 uv; float4 color; float mode; };
        vertex Out terminal_vertex(uint id [[vertex_id]],uint instance [[instance_id]],constant Instance *items [[buffer(0)]]) {
            constexpr float2 corners[4] = {float2(0,0),float2(1,0),float2(0,1),float2(1,1)};
            Instance item=items[instance]; float2 p=corners[id];
            Out out; out.position=float4(mix(item.rect.xy,item.rect.zw,p),0,1);
            out.uv=float2(mix(item.uv.x,item.uv.z,p.x),mix(item.uv.w,item.uv.y,p.y));
            out.color=item.color; out.mode=item.mode.x; return out;
        }
        float4 shade(Out in, texture2d<float> image) {
            constexpr sampler sampling(filter::nearest,address::clamp_to_edge);
            if (in.mode > 1.5) return in.color;
            float4 pixel=image.sample(sampling,in.uv);
            return in.mode > 0.5 ? pixel*in.color : float4(in.color.rgb*pixel.a,in.color.a*pixel.a);
        }
        fragment float4 terminal_fragment(Out in [[stage_in]],texture2d<float> image [[texture(0)]]) {
            return shade(in,image);
        }
        struct Layers { float4 scene [[color(0)]]; float4 ink [[color(1)]]; };
        fragment Layers ink_fragment(Out in [[stage_in]],texture2d<float> image [[texture(0)]]) {
            if (in.mode > 2.5) {
                constexpr sampler nearest(filter::nearest,address::clamp_to_edge);
                float2 uv = float2(in.uv.x, in.uv.y * 0.5);
                return Layers{image.sample(nearest,uv),image.sample(nearest,uv+float2(0,0.5))};
            }
            float4 scene = shade(in,image);
            return Layers{scene, in.mode < 0.5 ? scene : float4(0)};
        }
        """
        guard let library = try? device.makeLibrary(source:source,options:nil) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name:"terminal_vertex")
        descriptor.fragmentFunction = library.makeFunction(name:"terminal_fragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.colorAttachments[0].isBlendingEnabled = true
        descriptor.colorAttachments[0].sourceRGBBlendFactor = .one
        descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
        descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let pipeline = try? device.makeRenderPipelineState(descriptor:descriptor) else { return nil }
        // Only text-aware shaders need a second blended colour attachment.
        makeInkPipeline = {
            descriptor.fragmentFunction = library.makeFunction(name:"ink_fragment")
            descriptor.colorAttachments[1] = descriptor.colorAttachments[0].copy() as? MTLRenderPipelineColorAttachmentDescriptor
            return try? device.makeRenderPipelineState(descriptor:descriptor)
        }
        self.device = device; self.queue = queue; self.pipeline = pipeline; self.layer = layer
    }
    #if os(macOS)
    private let effects = TerminalEffectPass()
    #endif
    func invalidate() {
        #if os(macOS)
        effects.clear()
        #endif
        instanceBuffer = nil
        cache.removeAll(); rowKeys.removeAll(); textRows.removeAll(); colorCache.removeAll()
        segmentShapes.removeAll(); shapeOrder = [SegmentShapeKey?](repeating:nil,count:Self.shapeEntryLimit)
        shapeAdmission = ShapeAdmission()
        shapeHead = 0; shapeTail = 0; shapeCount = 0; shapeBytes = 0; cachedBytes = 0; atlas.reset()
    }
    struct Instance { var rect: SIMD4<Float>; var uv: SIMD4<Float>; var color: SIMD4<Float>; var mode: SIMD4<Float> }
    struct Batch { let texture: MTLTexture; var instances: [Instance] }
    private lazy var whiteTexture: MTLTexture = {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:1,height:1,mipmapped:false)
        let texture = device.makeTexture(descriptor:desc)!
        var white: UInt32 = .max
        texture.replace(region:MTLRegionMake2D(0,0,1,1),mipmapLevel:0,withBytes:&white,bytesPerRow:4)
        return texture
    }()
    private var colorCache: [TTColor:SIMD4<Float>] = [:]
    private func color(_ value: TTColor) -> SIMD4<Float> {
        if let cached = colorCache[value] { return cached }
        // Snapshot paints are already concrete sRGB. No appearance resolution
        // or AppKit color-space conversion runs on the renderer queue.
        #if os(macOS)
        let a = Float(value.alphaComponent)
        let result = SIMD4(Float(value.redComponent)*a,Float(value.greenComponent)*a,Float(value.blueComponent)*a,a)
        #else
        let result = MetalRenderFrameCapture.rgba(value)
        #endif
        if colorCache.count >= 512 { colorCache.removeAll(keepingCapacity:true) }
        colorCache[value] = result
        return result
    }
    struct CompletionData {
        let frameSubmitted: Bool
        let readback: MTLBuffer?
        let width: Int
        let height: Int
        let stride: Int
    }
    struct Submission {
        // The final command fences all atlas maintenance on this same queue.
        // A rejected final frame still fences any already-committed atlas blit.
        let fence: MTLCommandBuffer?
        let completion: CompletionData
    }
    var statistics: MetalRenderStatistics {
        MetalRenderStatistics(glyphHits:atlas.glyphHits,glyphRequests:atlas.glyphRequests,rasterizedRows:rasterizedRows,presentedFrames:presentedFrames,renderedFrames:renderedFrames,
                              rasterizedMasks:atlas.rasterized,atlasGrowths:atlas.growths,atlasBytes:atlas.allocatedBytes,
                              drawBatches:drawBatches,shapeCacheHits:shapeCacheHits,shapedSegments:shapedSegments,
                              lastSubmissionSeconds:lastSubmissionSeconds,lastDrawableWaitSeconds:lastDrawableWaitSeconds,
                              lastDeviceSeconds:lastDeviceSeconds)
    }

    /// Only immutable frame data is consumed here. The controller owns this
    /// engine on one serial queue, including all CoreText and atlas lifetimes.
    func submit(_ frame: MetalRenderFrame,capture: Bool,offscreen: Bool,
                isCurrent: () -> Bool,commit: (() -> Void) -> Bool) -> Submission {
        let started = ProcessInfo.processInfo.systemUptime
        lastDeviceSeconds = nil; lastDrawableWaitSeconds = 0
        atlas.beginFrame()
        let g = frame.geometry,bounds = g.bounds,scale = g.scale
        let width = g.surfaceWidth,height = g.surfaceHeight
        func rejected() -> Submission {
            lastSubmissionSeconds = ProcessInfo.processInfo.systemUptime-started
            return Submission(fence:atlas.frameBlits.last,
                              completion:CompletionData(frameSubmitted:false,readback:nil,width:width,height:height,stride:0))
        }
        guard isCurrent(),width > 0,height > 0,width <= 16384,height <= 16384 else { return rejected() }
        if geometry != g || cacheEpoch != frame.cacheEpoch {
            invalidate(); geometry = g; cacheEpoch = frame.cacheEpoch
        }
        var batches: [Batch] = [],rowBatches: [Batch] = []
        func appendRows(_ source: [Batch],deltaY: CGFloat = 0) {
            for batch in source {
                let last = batches.count-1
                if last >= 0, batches[last].texture === batch.texture {
                    batches[last].instances.append(contentsOf:batch.instances)
                } else {
                    batches.append(batch)
                }
                // Move just the appended range in the frame's batch. Keep the
                // cached row at its original position for future scrolls.
                if deltaY != 0 {
                    let delta = Float(deltaY/bounds.height*2)
                    batches[batches.count-1].instances.withUnsafeMutableBufferPointer { instances in
                        for i in (instances.count-batch.instances.count)..<instances.count {
                            instances[i].rect.y += delta
                            instances[i].rect.w += delta
                        }
                    }
                }
            }
        }
        func quad(_ rect: CGRect,_ pixels: CGRect,_ texture: MTLTexture,_ tint: SIMD4<Float>,_ colored: Bool,clip: CGRect,solid: Bool = false) {
            let clipped = rect.intersection(clip)
            guard !clipped.isNull,!clipped.isEmpty else { return }
            let u0 = Float((pixels.minX+(clipped.minX-rect.minX)/rect.width*pixels.width)/CGFloat(texture.width))
            let u1 = Float((pixels.minX+(clipped.maxX-rect.minX)/rect.width*pixels.width)/CGFloat(texture.width))
            let v0 = Float((pixels.minY+(rect.maxY-clipped.maxY)/rect.height*pixels.height)/CGFloat(texture.height))
            let v1 = Float((pixels.minY+(rect.maxY-clipped.minY)/rect.height*pixels.height)/CGFloat(texture.height))
            let l = Float(clipped.minX/bounds.width*2-1),r = Float(clipped.maxX/bounds.width*2-1)
            let b = Float(clipped.minY/bounds.height*2-1),t = Float(clipped.maxY/bounds.height*2-1)
            let instance = Instance(rect:SIMD4(l,b,r,t),uv:SIMD4(u0,v0,u1,v1),color:tint,
                                    mode:SIMD4(solid ? 2:(colored ? (g.needsInk ? 3:1):0),0,0,0))
            if !rowBatches.isEmpty,rowBatches[rowBatches.count-1].texture === texture { rowBatches[rowBatches.count-1].instances.append(instance) }
            else { rowBatches.append(Batch(texture:texture,instances:[instance])) }
        }
        func glyphQuad(_ sprite: TerminalTextAtlas.Sprite,_ origin: CGPoint,_ tint: SIMD4<Float>) {
            let left = origin.x+sprite.ink.origin.x,bottom = origin.y+sprite.ink.origin.y
            let right = left+sprite.ink.width,top = bottom+sprite.ink.height
            // Keep full overhang, including offscreen ink, in cached commands.
            // The final Metal viewport performs the only foreground clipping.
            let instance = Instance(rect:SIMD4(Float(left/(bounds.width*scale)*2-1),Float(bottom/(bounds.height*scale)*2-1),Float(right/(bounds.width*scale)*2-1),Float(top/(bounds.height*scale)*2-1)),uv:sprite.uv,color:tint,mode:SIMD4(sprite.colored ? 1:0,0,0,0))
            if !rowBatches.isEmpty,rowBatches[rowBatches.count-1].texture === sprite.texture { rowBatches[rowBatches.count-1].instances.append(instance) }
            else { rowBatches.append(Batch(texture:sprite.texture,instances:[instance])) }
        }
        var liveKeys = Set<RowKey>()
        defer {
            // Failed drawable/encoding/commit attempts still prepared rows.
            // Bound those caches even if no later frame ever commits. Active
            // batches and Metal commands independently retain their textures.
            let maxRows = max(1,frame.rows.count)
            if textRows.count > maxRows*3 { textRows = textRows.filter { liveKeys.contains($0.key) } }
            if cachedBytes > 64*1024*1024 || cache.count > maxRows*3 {
                cache = cache.filter { liveKeys.contains($0.key) };rowKeys = rowKeys.filter { cache[$0.value] != nil }
                cachedBytes = cache.values.reduce(0) { $0+$1.texture.width*$1.texture.height*4 }
            }
        }
        let canReuseTextures = lastCommand == nil || lastCommand?.status == .completed
        shapeAdmission.beginFrame()
        for row in frame.rows {
            guard isCurrent() else { return rejected() }
            let solid: SIMD4<Float>?
            if case .solid(let value) = row.content {
                if value.w == 0 { continue }; solid = value
            } else { solid = nil }
            let key = RowKey(line:solid == nil ? row.identity:0,revision:solid == nil ? row.revision:0,
                             width:g.pixelWidth,height:Int(ceil(row.rect.height*scale)),phase:row.phase,
                             selection:row.selection,blinkVisible:row.blinkVisible,
                             graphicsVersion:solid == nil ? row.graphicsVersion:0,
                             graphicsRow:solid == nil ? row.graphicsRow:0,solidColor:solid)
            liveKeys.insert(key)
            rowBatches.removeAll(keepingCapacity:true)
            if atlas.generation != textRowsGeneration { textRows.removeAll(); textRowsGeneration = atlas.generation }
            if let cached = textRows[key] {
                appendRows(cached.batches,deltaY:row.rect.minY-cached.rect.minY); continue
            }
            let bottom = g.frameHeight-CGFloat(row.visibleRow+1)*g.cellDimension.height
            func background(_ column: Int,_ count: Int,_ tint: SIMD4<Float>) {
                guard tint.w > 0 else { return }
                let left = (CGFloat(column)*g.cellDimension.width*scale).rounded()/scale
                let right = (CGFloat(column+count)*g.cellDimension.width*scale).rounded()/scale
                let low = (bottom*scale).rounded()/scale,high = ((bottom+g.cellDimension.height)*scale).rounded()/scale
                quad(CGRect(x:left,y:low,width:right-left,height:high-low),CGRect(x:0,y:0,width:1,height:1),atlas.pages.first?.texture ?? whiteTexture,tint,false,clip:row.rect,solid:true)
            }
            switch row.content {
            case .solid(let tint):
                background(0,g.columns,tint)
                textRows[key] = TextRow(rect:row.rect,batches:rowBatches)
            case .rawText,.text,.preparedText:
                let segments: [ViewLineSegment],backgrounds: [MetalRenderBackground]
                switch row.content {
                case .rawText(let snapshot):
                    guard let inputs = snapshot.makeInputs() else { return rejected() }
                    segments = inputs.map(prepareSegment);backgrounds = snapshot.cellBackgrounds
                case .text(let inputs,let paints): segments = inputs.map(prepareSegment);backgrounds = paints
                case .preparedText(let prepared,let paints): segments = prepared;backgrounds = paints
                default: preconditionFailure("Expected text snapshot")
                }
                for segment in segments { for run in segment.runs {
                    if let c = (run.attributes[.selectionBackgroundColor] ?? run.attributes[.backgroundColor]) as? TTColor {
                        background(run.startColumn,run.endColumn-run.startColumn,color(c))
                    }
                } }
                for value in backgrounds { background(value.column,value.columnWidth,value.color) }
                do {
                    for segment in segments { for run in segment.runs {
                        let foreground = (run.attributes[.foregroundColor] as? TTColor).map(color) ?? frame.foreground
                        // Let a wide decoration size the first atlas page before
                        // placing glyphs. Draw it last to preserve paint order.
                        let decoration: (TerminalTextAtlas.Sprite, CGPoint)?
                        if run.attributes[.underlineStyle] != nil || run.attributes[.strikethroughStyle] != nil {
                            decoration = try atlas.sprite(run:run,baseline:row.baseline,scale:scale,decoration:true,
                                                          metrics:frame.decorationMetrics,cellHeight:g.cellDimension.height,antialias:frame.antialias)
                        } else { decoration = nil }
                        let font = atlas.fontHandle(run.font)
                        for index in run.glyphs.indices {
                            if run.glyphs[index] == font.emptySpace { continue }
                            var position = CGPoint(x:run.positions[index].x+frame.horizontalPadding,y:run.positions[index].y+row.baseline)
                            if frame.pixelAligned {
                                position.x = (position.x*scale).rounded()/scale
                                position.y = (position.y*scale).rounded()/scale
                            }
                            if let (sprite,origin) = try atlas.glyph(font:run.font,fontIndex:font.index,glyph:run.glyphs[index],position:position,scale:scale,antialias:frame.antialias) {
                                glyphQuad(sprite,origin,sprite.colored ? SIMD4<Float>(repeating:1):foreground)
                            }
                        }
                        if let (sprite,origin) = decoration {
                            let tint = (run.attributes[.underlineColor] as? TTColor).map(color) ?? frame.foreground
                            glyphQuad(sprite,origin,tint)
                        }
                    } }
                } catch { return rejected() }
                textRows[key] = TextRow(rect:row.rect,batches:rowBatches)
            case .raster(let image):
                guard row.rect.height > 0 else { continue }
                let texture: MTLTexture
                if let existing = cache[key] { texture = existing.texture }
                else {
                    let pixelsHigh = max(1,Int(ceil(row.rect.height*scale))) * (g.needsInk ? 2 : 1)
                    guard image.width == g.pixelWidth,image.height == pixelsHigh,image.bitsPerComponent == 8,image.bitsPerPixel == 32,
                          image.alphaInfo == .premultipliedFirst,
                          image.bitmapInfo.contains(.byteOrder32Little),let provider = image.dataProvider,
                          let data = provider.data else { return rejected() }
                    let (required,overflow) = image.bytesPerRow.multipliedReportingOverflow(by:pixelsHigh)
                    guard !overflow,CFDataGetLength(data) >= required,let bytes = CFDataGetBytePtr(data) else { return rejected() }
                    var reused: RowTexture?
                    if let oldKey = rowKeys[key.line],let old = cache.removeValue(forKey:oldKey) {
                        cachedBytes -= old.texture.width*old.texture.height*4
                        if canReuseTextures,old.texture.width == g.pixelWidth,old.texture.height == pixelsHigh { reused = old }
                    }
                    let entry: RowTexture
                    if let reused { entry = reused }
                    else {
                        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:g.pixelWidth,height:pixelsHigh,mipmapped:false)
                        descriptor.usage = .shaderRead
                        guard let created = device.makeTexture(descriptor:descriptor) else { return rejected() }
                        entry = RowTexture(texture:created)
                    }
                    entry.texture.replace(region:MTLRegionMake2D(0,0,g.pixelWidth,pixelsHigh),mipmapLevel:0,withBytes:bytes,bytesPerRow:image.bytesPerRow)
                    rasterizedRows += 1
                    let bytesCount = g.pixelWidth*pixelsHigh*4
                    if cachedBytes+bytesCount > 64*1024*1024 { invalidate() }
                    cache[key] = entry; rowKeys[key.line] = key; cachedBytes += bytesCount
                    texture = entry.texture
                }
                quad(row.rect,CGRect(x:0,y:0,width:texture.width,height:texture.height),texture,SIMD4<Float>(repeating:1),true,clip:row.rect)
            }
            appendRows(rowBatches)
        }
        if !frame.linkUnderlines.isEmpty {
            rowBatches.removeAll(keepingCapacity:true)
            for rect in frame.linkUnderlines {
                quad(rect,CGRect(x:0,y:0,width:1,height:1),whiteTexture,frame.foreground,false,clip:bounds,solid:true)
            }
            appendRows(rowBatches)
        }
        let gapPixels = bounds.height.truncatingRemainder(dividingBy:g.cellDimension.height)*scale
        if gapPixels > 0,frame.background.w > 0 {
            rowBatches.removeAll(keepingCapacity:true)
            let full = floor(gapPixels),tint = frame.background
            if full > 0 { quad(CGRect(x:0,y:0,width:bounds.width,height:full/scale),CGRect(x:0,y:0,width:1,height:1),whiteTexture,tint,false,clip:bounds,solid:true) }
            if gapPixels > full { quad(CGRect(x:0,y:full/scale,width:bounds.width,height:1/scale),CGRect(x:0,y:0,width:1,height:1),whiteTexture,tint*Float(gapPixels-full),false,clip:bounds,solid:true) }
            appendRows(rowBatches)
        }
        guard isCurrent(),let command = queue.makeCommandBuffer() else { return rejected() }
        // Drawable acquisition follows CPU preparation and can block only this
        // private renderer queue. Its dimensions must match the frozen frame.
        let drawable: CAMetalDrawable?,target: MTLTexture
        if offscreen {
            if offscreenTexture?.width != width || offscreenTexture?.height != height {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:width,height:height,mipmapped:false)
                descriptor.usage = [.renderTarget,.shaderRead]; offscreenTexture = device.makeTexture(descriptor:descriptor)
            }
            guard let texture = offscreenTexture else { return rejected() }
            drawable = nil; target = texture
        } else {
            let acquire = ProcessInfo.processInfo.systemUptime
            guard let surface = layer.nextDrawable() else { return rejected() }
            lastDrawableWaitSeconds = ProcessInfo.processInfo.systemUptime-acquire
            guard surface.texture.width == width,surface.texture.height == height else { return rejected() }
            drawable = surface; target = surface.texture
        }
        let pass = MTLRenderPassDescriptor()
        #if os(macOS)
        let intermediate = effects.input(frame.effect,target:target)
        let drawingPipeline:MTLRenderPipelineState
        if let ink = effects.ink {
            guard let inkPipeline else { return rejected() }
            drawingPipeline = inkPipeline
            pass.colorAttachments[1].texture = ink
            pass.colorAttachments[1].loadAction = .clear
            pass.colorAttachments[1].clearColor = MTLClearColorMake(0,0,0,0)
            pass.colorAttachments[1].storeAction = .store
        } else { drawingPipeline = pipeline }
        pass.colorAttachments[0].texture = intermediate ?? target
        #else
        let drawingPipeline = pipeline
        pass.colorAttachments[0].texture = target
        #endif
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        let paper = g.effectBounds == nil ? SIMD4<Float>.zero : frame.background
        pass.colorAttachments[0].clearColor = MTLClearColorMake(Double(paper.x),Double(paper.y),Double(paper.z),Double(paper.w))
        guard let encoder = command.makeRenderCommandEncoder(descriptor:pass) else { return rejected() }
        if g.effectBounds != nil {
            encoder.setViewport(MTLViewport(originX:Double(g.gridLeft),originY:Double(g.gridTop),
                                            width:Double(g.pixelWidth),height:Double(g.pixelHeight),znear:0,zfar:1))
        }
        encoder.setRenderPipelineState(drawingPipeline); drawBatches = batches.count
        // Pack the frame into one shared upload. Reuse it only after the
        // previous GPU read completes, and keep large outliers transient.
        func alignedSize(_ batch: Batch) -> Int {
            (MemoryLayout<Instance>.stride * batch.instances.count + 255) & ~255
        }
        let length = batches.reduce(0) { $0 + alignedSize($1) }
        let upload: MTLBuffer?
        if canReuseTextures, let buffer = instanceBuffer, buffer.length >= length {
            upload = buffer
        } else if length > 0, length <= 512 * 1024 {
            upload = device.makeBuffer(length:(length + 4095) & ~4095,options:.storageModeShared)
            instanceBuffer = upload
        } else { upload = nil }
        var offset = 0
        for batch in batches {
            if let upload {
                batch.instances.withUnsafeBytes { bytes in
                    upload.contents().advanced(by:offset).copyMemory(from:bytes.baseAddress!,byteCount:bytes.count)
                }
                encoder.setVertexBuffer(upload,offset:offset,index:0)
                offset += alignedSize(batch)
            } else {
                guard let instances = device.makeBuffer(bytes:batch.instances,length:MemoryLayout<Instance>.stride*batch.instances.count,options:.storageModeShared) else {
                    encoder.endEncoding(); return rejected()
                }
                encoder.setVertexBuffer(instances,offset:0,index:0)
            }
            encoder.setFragmentTexture(batch.texture,index:0)
            encoder.drawPrimitives(type:.triangleStrip,vertexStart:0,vertexCount:4,instanceCount:batch.instances.count)
        }
        encoder.endEncoding()
        #if os(macOS)
        if intermediate != nil && !effects.encode(command,target:target,frame:frame) { return rejected() }
        #endif
        let stride = ((width*4+255)/256)*256
        var readback: MTLBuffer?
        if capture {
            guard let buffer = device.makeBuffer(length:stride*height,options:.storageModeShared),let blit = command.makeBlitCommandEncoder() else { return rejected() }
            blit.copy(from:target,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(x:0,y:0,z:0),sourceSize:MTLSize(width:width,height:height,depth:1),to:buffer,destinationOffset:0,destinationBytesPerRow:stride,destinationBytesPerImage:stride*height)
            blit.endEncoding(); readback = buffer
        }
        guard commit({
            if let drawable { command.present(drawable) }
            command.commit()
        }) else { return rejected() }
        if drawable != nil { presentedFrames += 1 }
        renderedFrames += 1; lastCommand = command
        lastSubmissionSeconds = ProcessInfo.processInfo.systemUptime-started
        return Submission(fence:command,completion:CompletionData(frameSubmitted:true,readback:readback,width:width,height:height,stride:stride))
    }

    /// Called only after the submission fence completes, on the renderer queue.
    /// There is no main-thread work in the completion/capture path.
    func complete(_ data: CompletionData,command: MTLCommandBuffer?) -> (Bool,CGImage?) {
        // A later fence establishes ordering, but cannot turn a failed atlas
        // upload into a successful frame. Discard any partially populated cache.
        if atlas.frameBlits.contains(where: { $0.status != .completed }) || command?.status == .error {
            invalidate()
            return (false,nil)
        }
        guard data.frameSubmitted,let command,command.status == .completed else { return (false,nil) }
        let duration = command.gpuEndTime-command.gpuStartTime
        if duration.isFinite,duration > 0 {
            lastDeviceSeconds = duration+atlas.frameBlits.reduce(0) { $0+max(0,$1.gpuEndTime-$1.gpuStartTime) }
        }
        guard let readback = data.readback else { return (true,nil) }
        let bytes = Data(bytes:readback.contents(),count:data.stride*data.height)
        guard let provider = CGDataProvider(data:bytes as CFData),
              let image = CGImage(width:data.width,height:data.height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:data.stride,
                                  space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent) else { return (false,nil) }
        return (true,image)
    }
}

public extension TerminalView {
    /// Exact full-segment shaping reuse, separate from glyph-mask atlas reuse.
    var gpuShapeCacheHits: Int { metalRenderController?.statistics.shapeCacheHits ?? 0 }
    var gpuShapedSegments: Int { metalRenderController?.statistics.shapedSegments ?? 0 }
}
#endif
