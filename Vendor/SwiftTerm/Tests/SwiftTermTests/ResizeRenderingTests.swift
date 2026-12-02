#if os(macOS)
import AppKit
import Metal
import QuartzCore
import Testing
@testable import SwiftTerm

@MainActor
@Suite(.serialized)
struct ResizeRenderingTests {
    private func context(_ size: CGSize,scale: CGFloat) throws -> CGContext {
        let width=Int(size.width*scale),height=Int(size.height*scale)
        let result=try #require(CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,
                                          space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        result.scaleBy(x:scale,y:scale)
        return result
    }
    private func ink(_ context: CGContext) -> CGRect {
        let data=context.data!.assumingMemoryBound(to:UInt8.self)
        var rect=CGRect.null
        for y in 0..<context.height { for x in 0..<context.width {
            let p=data+y*context.bytesPerRow+x*4
            if p[0]>200 && p[1]>200 && p[2]>200 && p[3]>128 { rect=rect.union(CGRect(x:x,y:y,width:1,height:1)) }
        } }
        return rect
    }
    private func fixture(scale: CGFloat) throws -> (TerminalView,CGImage,CGRect) {
        let view=TerminalView(frame:CGRect(x:0,y:0,width:160,height:80),font:NSFont(name:"Menlo",size:14))
        view.usesGPU=false;view.nativeForegroundColor = .white;view.nativeBackgroundColor = .clear
        view.feed(text:"HHH")
        let original=try context(view.bounds.size,scale:scale)
        view.renderCPUFrame(in:original)
        let image=try #require(original.makeImage()),expected=ink(original)
        #expect(!expected.isNull && expected.width>10 && expected.height>5)
        return (view,image,expected)
    }
    /// Freeze a completed frame while measuring the configured layer placement.
    /// The detached layer prevents AppKit from replacing the retained fixture
    /// with a fresh draw, and lets the same pixel check cover Metal surfaces.
    private func retainedInk(_ image: CGImage,on source: CALayer,scale: CGFloat) throws -> CGRect {
        let retained=CALayer()
        retained.frame=source.bounds;retained.contents=image;retained.contentsScale=scale
        retained.contentsGravity=source.contentsGravity;retained.masksToBounds=true
        let output=try context(source.bounds.size,scale:scale)
        retained.render(in:output)
        return ink(output)
    }
    @Test(arguments: [1.0,2.0])
    func retainedNativeGlyphsKeepTheirSizeWhileTheViewResizes(_ scale: CGFloat) throws {
        let (view,image,expected)=try fixture(scale:scale)
        let layer=try #require(view.layer)
        for size in [CGSize(width:240,height:120),CGSize(width:125,height:65),CGSize(width:185,height:97)] {
            CATransaction.begin();CATransaction.setDisableActions(true)
            view.setFrameSize(size);view.layoutSubtreeIfNeeded()
            CATransaction.commit()
            #expect(layer.bounds.size==size)
            #expect(try retainedInk(image,on:layer,scale:scale).size==expected.size)
        }
        // The default placement must expose the original distortion, proving
        // that this checks retained pixels instead of freshly redrawn text.
        view.layerContentsPlacement = .scaleAxesIndependently
        view.setFrameSize(CGSize(width:240,height:120));view.layoutSubtreeIfNeeded()
        #expect(try retainedInk(image,on:layer,scale:scale).size != expected.size)
    }
    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil),arguments: [1.0,2.0])
    func retainedMetalFrameKeepsGlyphSizeWhileItsViewportResizes(_ scale: CGFloat) throws {
        let (_,image,expected)=try fixture(scale:scale)
        let controller=try #require(MetalRenderController())
        defer { controller.close() }
        for size in [CGSize(width:240,height:120),CGSize(width:125,height:65),CGSize(width:185,height:97)] {
            controller.layer.frame=CGRect(origin:.zero,size:size)
            #expect(try retainedInk(image,on:controller.layer,scale:scale).size==expected.size)
        }
    }
}
#endif
