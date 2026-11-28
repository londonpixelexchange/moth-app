#if os(macOS)
import AppKit
import Metal
import QuartzCore
import Testing
@testable import SwiftTerm

@MainActor
struct MetalRenderCacheBoundsTests {
    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func repeatedPreparedFramesRejectedAtCommitKeepRowCachesBounded() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let layer = CAMetalLayer() // Layer hierarchy/configuration stays on main.
        layer.device = device
        let font = try #require(NSFont(name:"Menlo",size:14))
        let input = ViewLineSegmentInput(column:0,characterCount:8,
            attributedString:NSAttributedString(string:"same row",attributes:[
                .font:font,.foregroundColor:NSColor(srgbRed:1,green:1,blue:1,alpha:1)
            ]),utf16Columns:Array(0..<8),utf16Widths:Array(repeating:1,count:8),cellWidth:10)
        let geometry = MetalRenderGeometry(bounds:CGRect(x:0,y:0,width:100,height:40),frameHeight:40,
            scale:1,cellDimension:CGSize(width:10,height:20),columns:10,pixelWidth:100,pixelHeight:40)
        let metrics = TerminalDecorationMetrics(scale:1,cellWidth:10,underlinePosition:font.underlinePosition,
            underlineThickness:font.underlineThickness)
        let worker = DispatchQueue(label:"test.renderer.rejected-cache-bounds")
        let result: (maximumRows: Int,commitAttempts: Int,rendered: Int,shaped: Int,hits: Int)? = worker.sync {
            guard let engine = MetalTerminalRenderer(device:device,layer:layer) else { return nil }
            var maximumRows = 0,attempts = 0
            for index in 1...100 {
                let row = MetalRenderRow(identity:UInt64(index),revision:1,sourceRow:0,visibleRow:0,
                    rect:CGRect(x:0,y:20,width:100,height:20),phase:0,baseline:23,selection:nil,
                    blinkVisible:true,graphicsVersion:0,graphicsRow:0,content:.text(segments:[input],cellBackgrounds:[]))
                let frame = MetalRenderFrame(capturedAtNanoseconds:DispatchTime.now().uptimeNanoseconds,
                    geometry:geometry,rows:[row],foreground:SIMD4<Float>(repeating:1),
                    background:SIMD4<Float>(0,0,0,1),decorationMetrics:metrics,antialias:true,
                    cacheEpoch:1,estimatedBytes:4096)
                // Exercise actual shaping/atlas/row preparation and command
                // encoding; model invalidation wins the final commit gate.
                let rejected = engine.submit(frame,capture:false,offscreen:true,isCurrent:{ true },commit:{ _ in
                    attempts += 1;return false
                })
                rejected.fence?.waitUntilCompleted()
                _ = engine.complete(rejected.completion,command:rejected.fence)
                maximumRows = max(maximumRows,engine.cachedRowCount)
            }
            let stats = engine.statistics
            return (maximumRows,attempts,stats.renderedFrames,stats.shapedSegments,stats.shapeCacheHits)
        }
        let stats = try #require(result)
        #expect(stats.commitAttempts == 100)
        #expect(stats.rendered == 0)
        #expect(stats.shaped > 0 && stats.hits > 0)
        // One-row frames retain at most the existing three-frame cache window,
        // even when no prepared frame ever reaches a successful submission.
        #expect(stats.maximumRows <= 3)
    }
}
#endif
