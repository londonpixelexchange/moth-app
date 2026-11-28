#if os(macOS)
import Testing
@testable import SwiftTerm

struct DCSFragmentationTests {
    private let esc: [UInt8] = [0x1b]
    private let sixelBody = Array("\u{1b}Pq\"1;1;4;6#0;2;100;0;0!4~".utf8)
    private let followingText = Array("AFTER_IMAGE".utf8)

    @Test func customPayloadIsDeliveredExactlyOnceAcrossEveryBoundary() {
        for terminator in [[UInt8]("\u{1b}\\".utf8), [0x9c]] {
            let bytes = Array("\u{1b}P19;29qBODY".utf8) + terminator
            for split in 0...bytes.count {
                let parser = DCSCaptureParser()
                parser.parse(data:bytes[..<split])
                parser.parse(data:bytes[split...])
                expectCompleted(parser)
            }
            let parser = DCSCaptureParser()
            for byte in bytes { parser.parse(data:[byte][...]) }
            expectCompleted(parser)
        }
    }

    private func expectCompleted(_ parser: DCSCaptureParser) {
        #expect(parser.receiver.parameters == [[19,29]])
        #expect(parser.receiver.payload == Array("BODY".utf8))
        #expect(parser.receiver.unhooks == 1)
        #expect(parser.activeDcsHandler == nil)
    }

    @Test func emptyPayloadStillCompletesOnASeparateTerminator() {
        let parser = DCSCaptureParser()
        parser.parse(data:Array("\u{1b}Pq".utf8)[...])
        parser.parse(data:[0x9c][...])
        #expect(parser.receiver.payload.isEmpty)
        #expect(parser.receiver.unhooks == 1)
        #expect(parser.activeDcsHandler == nil)
    }

    @Test func sixelPixelsAndFollowingTextAreIndependentOfChunkBoundaries() {
        for terminator in [[UInt8]("\u{1b}\\".utf8), [0x9c]] {
            let bytes = sixelBody + terminator + followingText
            let baseline = render(chunks:[bytes])
            #expect(baseline.images.count == 1)
            #expect(baseline.images.first?.width == 4)
            #expect(baseline.images.first?.height == 6)
            #expect(baseline.images.first?.pixels.count == 4*6*4)
            #expect(baseline.text == "AFTER_IMAGE")
            for split in 0...bytes.count {
                let actual = render(chunks:[Array(bytes[..<split]),Array(bytes[split...])])
                #expect(actual.images == baseline.images)
                #expect(actual.text == baseline.text)
            }
            let bytewise = render(chunks:bytes.map { [$0] })
            #expect(bytewise.images == baseline.images)
            #expect(bytewise.text == baseline.text)
        }
    }

    @Test func fragmentedDECRQSSSendsExactlyOneCompleteResponse() {
        let expected = Array("\u{1b}P1$r1;24r\u{1b}\\".utf8)
        for terminator in [[UInt8]("\u{1b}\\".utf8), [0x9c]] {
            let bytes = Array("\u{1b}P$qr".utf8) + terminator
            for split in 0...bytes.count {
                let (terminal, delegate) = TerminalTestHarness.makeTerminal()
                terminal.feed(buffer:bytes[..<split])
                terminal.feed(buffer:bytes[split...])
                #expect(delegate.sentData == [expected])
            }
            let (terminal, delegate) = TerminalTestHarness.makeTerminal()
            for byte in bytes { terminal.feed(buffer:[byte][...]) }
            #expect(delegate.sentData == [expected])
        }
    }

    @Test func CANAndSUBDiscardDCSWithoutFinalizingAStaleHandler() {
        for cancel: UInt8 in [0x18,0x1a] {
            let bytes = Array("\u{1b}PqCANCELED".utf8) + [cancel]
            for split in 0...bytes.count {
                let parser = DCSCaptureParser()
                parser.parse(data:bytes[..<split])
                parser.parse(data:bytes[split...])
                #expect(parser.activeDcsHandler == nil)
                #expect(parser.receiver.unhooks == 0)
                // Unknown DCS must not finish the canceled handler, even when
                // its terminator and payload arrive in separate calls.
                parser.parse(data:Array("\u{1b}PzIGNORED".utf8)[...])
                parser.parse(data:esc[...])
                parser.parse(data:[0x5c][...])
                #expect(parser.receiver.unhooks == 0)
                #expect(parser.activeDcsHandler == nil)
            }
            let canceledImage = sixelBody + [cancel] + Array("\u{1b}PzIGNORED\u{1b}\\AFTER_IMAGE".utf8)
            let actual = render(chunks:canceledImage.map { [$0] })
            #expect(actual.images.isEmpty)
            #expect(actual.text == "AFTER_IMAGE")
        }
    }

    private func render(chunks: [[UInt8]]) -> (images: [DCSCapturedImage],text: String) {
        let delegate = DCSImageDelegate()
        let terminal = Terminal(delegate:delegate,options:TerminalOptions(cols:80,rows:24,scrollback:0))
        for chunk in chunks { terminal.feed(buffer:chunk[...]) }
        return (delegate.images,terminal.getLine(row:0)?.translateToString(trimRight:true) ?? "")
    }
}

private final class DCSCaptureHandler: DcsHandler {
    var parameters: [[Int]] = []
    var payload: [UInt8] = []
    var unhooks = 0
    func hook(collect: cstring,parameters: [Int],flag: UInt8) { self.parameters.append(parameters) }
    func put(data: ArraySlice<UInt8>) { payload.append(contentsOf:data) }
    func unhook() { unhooks += 1 }
}

private final class DCSCaptureParser: EscapeSequenceParser {
    let receiver = DCSCaptureHandler()
    override func dispatchDcs(collect: cstring,code: UInt8,pars: [Int]) -> DcsHandler? { code == 0x71 ? receiver : nil }
}

private struct DCSCapturedImage: Equatable {
    var pixels: [UInt8]
    var width: Int
    var height: Int
}

private final class DCSImageDelegate: TerminalDelegate {
    var images: [DCSCapturedImage] = []
    func send(source: Terminal,data: ArraySlice<UInt8>) {}
    func createImageFromBitmap(source: Terminal,bytes: inout [UInt8],width: Int,height: Int) {
        images.append(DCSCapturedImage(pixels:bytes,width:width,height:height))
    }
}
#endif
