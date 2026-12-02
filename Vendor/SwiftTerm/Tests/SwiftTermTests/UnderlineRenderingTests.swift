#if os(macOS)
import AppKit
import CoreText
import Testing
@testable import SwiftTerm

@MainActor
@Suite(.serialized)
struct UnderlineRenderingTests {
    private func bitmap(scale: CGFloat,draw: (CGContext) -> Void) throws -> [UInt8] {
        let width = Int(160*scale),height = Int(32*scale)
        let context = try #require(CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,
                                            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x:scale,y:scale)
        context.translateBy(x:0,y:16)
        draw(context)
        return Array(UnsafeBufferPointer(start:context.data!.assumingMemoryBound(to:UInt8.self),count:width*height*4))
    }

    @Test(arguments: [1,2,3,4,5])
    func ligatureUnderlineCoversEverySourceCell(_ style: Int) throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:400,height:100))
        let font = try #require(NSFont(name:"Times-Roman",size:20))
        let attributes: [NSAttributedString.Key:Any] = [.font:font,.ligature:1,.underlineStyle:1,
            NSAttributedString.Key("SwiftTermUnderlineStyle"):style]
        let segment = ViewLineSegment(column:0,characterCount:3,attributedString:NSAttributedString(string:"ffi",attributes:attributes),
                                      utf16Columns:[0,1,2],utf16Widths:[1,1,1],cellWidth:view.cellDimension.width)
        #expect(segment.runs.reduce(0) { $0+$1.glyphs.count } < 3)
        let pixels = try bitmap(scale:1) { context in
            for run in segment.runs { view.drawRunAttributes(run,in:context) }
        }
        let width = view.cellDimension.width
        for column in 0..<3 {
            let ink = (Int(ceil(CGFloat(column)*width))..<Int(CGFloat(column+1)*width)).contains { x in
                (0..<32).contains { y in pixels[(y*160+x)*4+3] > 0 }
            }
            #expect(ink,"Missing underline in ligature cell \(column)")
        }
    }

    @Test func curlyUnderlineHonorsDisabledAntialiasing() throws {
        let attributes: [NSAttributedString.Key:Any] = [.underlineStyle:1,NSAttributedString.Key("SwiftTermUnderlineStyle"):3]
        let metrics = TerminalDecorationMetrics(scale:2,cellWidth:7.5,underlinePosition:-1.25,underlineThickness:0.5)
        let pixels = try bitmap(scale:2) { context in
            drawTerminalRunDecoration(attributes,from:.zero,toX:90,patternOffset:0,metrics:metrics,
                                      defaultColor:CGColor(gray:1,alpha:1),antialias:false,in:context)
        }
        let alpha = stride(from:3,to:pixels.count,by:4).map { pixels[$0] }
        #expect(alpha.contains(255))
        #expect(alpha.allSatisfy { $0 == 0 || $0 == 255 })
    }

    @Test(arguments: [1.0,2.0])
    func dottedAndDashedPatternsKeepPhaseAcrossRunBoundaries(_ scale: CGFloat) throws {
        for style in [4,5] {
            let attributes: [NSAttributedString.Key:Any] = [.underlineStyle:1,NSAttributedString.Key("SwiftTermUnderlineStyle"):style]
            let metrics = TerminalDecorationMetrics(scale:scale,cellWidth:7.5,underlinePosition:0,underlineThickness:1)
            func render(_ spans: [(CGFloat,CGFloat)]) throws -> [UInt8] {
                try bitmap(scale:scale) { context in
                    for (left,right) in spans {
                        drawTerminalRunDecoration(attributes,from:CGPoint(x:left,y:0),toX:right,patternOffset:left,
                                                  metrics:metrics,defaultColor:CGColor(gray:1,alpha:1),in:context)
                    }
                }
            }
            let whole = try render([(0,90)])
            // Font fallback, selection and paint changes may divide one underline.
            let split = try render([(0,22.5),(22.5,52.5),(52.5,90)])
            #expect(whole == split)
            let imageWidth = Int(160*scale)
            let occupied = (0..<Int(90*scale)).map { x in
                (0..<Int(32*scale)).contains { y in whole[(y*imageWidth+x)*4+3] > 0 }
            }
            let starts = occupied.indices.filter { occupied[$0] && ($0 == 0 || !occupied[$0-1]) }
            let period = Int((style == 4 ? 3:5)*scale)
            #expect(starts.count > 5)
            #expect(zip(starts,starts.dropFirst()).allSatisfy { $1-$0 == period })
        }
    }
}
#endif
