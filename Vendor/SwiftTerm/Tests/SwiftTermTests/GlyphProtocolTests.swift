#if canImport(CoreGraphics)
import Foundation
#if os(macOS)
import AppKit
#endif
import CoreGraphics
import Testing
@testable import SwiftTerm

struct GlyphProtocolTests {
    private final class Delegate: TerminalDelegate {
        var replies = ""
        func send(source: Terminal,data: ArraySlice<UInt8>) { replies += String(decoding:data,as:UTF8.self) }
    }
    private func request(_ body: String) -> String { "\u{1b}_25a1;"+body+"\u{1b}\\" }
    private func square() -> String {
        let words = [1,0,0,1000,1000,3,0]
        var bytes = words.flatMap { [UInt8(($0 >> 8)&255),UInt8($0&255)] }
        bytes += [1,1,1,1]
        for delta in [0,1000,0,-1000,0,0,1000,0] { bytes += [UInt8((delta >> 8)&255),UInt8(delta&255)] }
        return Data(bytes).base64EncodedString()
    }
    @Test func fragmentedTransportNegotiationAndNamespace() {
        let delegate = Delegate(),terminal = Terminal(delegate:delegate)
        let input = request("s")
        for byte in input.utf8 { terminal.feed(byteArray:[byte]) }
        #expect(delegate.replies == request("s;fmt=glyf"))
        delegate.replies = ""
        terminal.feed(text:request("r;cp=e000;fmt=unknown;garbage"))
        #expect(delegate.replies == request("r;cp=e000;status=1;reason=out_of_namespace"))
        terminal.feed(text:request("r;cp=100000;fmt=vg;garbage"))
        #expect(delegate.replies.hasSuffix(request("r;cp=100000;status=1;reason=unsupported_format")))
        #expect(terminal.protocolGlyphs.isEmpty)
    }
    @Test func registrationReplyControlsQueriesClearAndReset() throws {
        let delegate = Delegate(),terminal = Terminal(delegate:delegate)
        terminal.protocolGlyphSystemCoverage = { $0 == 65 }
        terminal.feed(text:request("r;cp=100000;fmt=glyf;aw=1000;lh=1000;"+square()))
        let glyph = try #require(terminal.protocolGlyphs[0x100000])
        #expect(glyph.path.boundingBox == CGRect(x:0,y:0,width:1000,height:1000))
        #expect(delegate.replies == request("r;cp=100000;status=0"))
        delegate.replies = ""
        terminal.feed(text:request("q;cp=100000")+request("q;cp=41"))
        #expect(delegate.replies == request("q;cp=100000;status=glossary")+request("q;cp=41;status=system"))
        let other = Terminal(delegate:Delegate()); #expect(other.protocolGlyphs.isEmpty)
        delegate.replies = ""
        terminal.feed(text:request("c;cp=100000;reply=2"))
        #expect(delegate.replies.isEmpty && terminal.protocolGlyphs.isEmpty)
        terminal.feed(text:request("r;cp=100000;reply=0;bad"))
        #expect(delegate.replies.isEmpty && terminal.protocolGlyphs.isEmpty)
        terminal.feed(text:request("r;cp=100000;reply=2;"+square()))
        #expect(delegate.replies.isEmpty && terminal.protocolGlyphs.count == 1)
        terminal.feed(text:"\u{1b}c"); #expect(terminal.protocolGlyphs.isEmpty)
    }
    @Test func malformedOutlinesAndPlacementDoNotReplaceRegistration() {
        let delegate = Delegate(),terminal = Terminal(delegate:delegate)
        terminal.feed(text:request("r;cp=100000;"+square()))
        let previous = terminal.protocolGlyphs[0x100000]?.path
        for (fields,payload,reason) in [
            ("upm=0;",square(),"malformed_payload"),
            ("pad=nan,0,0,0;",square(),"malformed_payload"),
            ("",String(repeating:"A",count:44000),"payload_too_large"),
            ("","//8AAAAAAAAAAAAA","composite_unsupported"),
            ("","AAEAAAAAAAAAABVVAAA=","outline_too_large"),
            ("","broken=","malformed_payload")
        ] {
            delegate.replies = ""
            terminal.feed(text:request("r;cp=100000;"+fields+payload))
            #expect(delegate.replies.contains("reason="+reason))
            #expect(terminal.protocolGlyphs[0x100000]?.path == previous)
        }
    }
    #if os(macOS)
    @MainActor @Test func terminalRenderingRetainsSessionRegistryAndInvalidatesCachedRows() throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:400,height:180),font:NSFont(name:"Menlo",size:14))
        let model = view.getTerminal(); model.resize(cols:20,rows:3)
        view.feed(text:request("r;cp=100000;width=2;aw=1000;lh=1000;"+square())+String(UnicodeScalar(0x100000)!)+" ")
        let line = model.buffer.lines[0],revision = line.renderRevision
        let info = view.buildAttributedString(row:0,line:line,cols:model.cols)
        #expect(info.protocolGlyphs.count == 1 && info.protocolGlyphs.first?.width == 2)
        let capture = MetalRenderFrameCapture(),frame = try #require(capture.capture(view))
        guard case .raster = frame.rows[0].content else { Issue.record("Protocol outlines need the native row raster path"); return }
        view.feed(text:request("c;cp=100000"))
        #expect(line.renderRevision > revision)
        #expect(view.buildAttributedString(row:0,line:line,cols:model.cols).protocolGlyphs.isEmpty)
        let cleared = try #require(capture.capture(view))
        #expect(cleared.rows[0].revision > frame.rows[0].revision)
        view.feed(text:request("r;cp=100000;width=2;aw=1000;lh=1000;"+square())+"\u{1b}[1;2HX")
        #expect(view.buildAttributedString(row:0,line:line,cols:model.cols).protocolGlyphs.first?.width == 1)
    }
    #endif

    @Test func widthAndPaddingAndDrawnPixels() throws {
        let glyph = try ProtocolGlyph(payload:square(),fields:["aw":"1000","lh":"1000","width":"2","pad":"1,0,1,0"])
        #expect(glyph.width == 2 && glyph.padding == [0,0,0,0])
        let context = try #require(CGContext(data:nil,width:40,height:40,bitsPerComponent:8,bytesPerRow:160,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red:1,green:0,blue:0,alpha:1))
        glyph.draw(in:context,span:CGRect(x:10,y:10,width:20,height:20),baseline:12)
        let data = try #require(context.data?.assumingMemoryBound(to:UInt8.self))
        #expect(data[(20*40+20)*4] > 200)
        #expect(data[(5*40+5)*4+3] == 0)
    }
}
#endif
