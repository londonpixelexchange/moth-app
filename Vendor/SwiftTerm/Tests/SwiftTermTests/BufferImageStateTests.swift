#if os(macOS)
import Foundation
import Testing
@testable import SwiftTerm

struct BufferImageStateTests {
    @Test func customRecycleObserverSeesImageFreeBatches() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:40,rows:3,scrollback:6)
        withExtendedLifetime(delegate) {
            terminal.feed(text:String(repeating:"warm\r\n",count:15))
            let lines = terminal.buffer.lines
            var events = [Bool]()
            lines.onLineRecycled = { events.append($0) }
            for text in ["plain", "\u{1b}[32mgreen\u{1b}[0m", "日本語"] {
                events.removeAll()
                #expect(terminal.beginCoalescingOutputCallbacks())
                terminal.feed(text:String(repeating:text+"\r\n",count:200))
                terminal.endCoalescingOutputCallbacks()
                #expect(events == Array(repeating:false,count:200))
            }
        }
    }

    @Test func retainedListAndCopiedCallbacksDoNotRetainOrAccessTheRetiredBuffer() {
        weak var retired: Buffer?
        var lines: CircularBufferLineList?
        var pushed: ((Bool) -> Void)?,recycled: ((Bool) -> Void)?
        autoreleasepool {
            let buffer = Buffer(cols:4,rows:1,tabStopWidth:4,scrollback:nil)
            let line = BufferLine(cols:4)
            line.attach(image:MockTerminalImage())
            buffer.lines.push(line)
            #expect(buffer.hasAnyImages)
            retired = buffer
            lines = buffer.lines
            pushed = lines?.onLinePushed;recycled = lines?.onLineRecycled
        }
        #expect(retired == nil)
        // A retained, already-full list can still recycle its existing row;
        // copied callbacks also remain safe after their original owner dies.
        lines?.recycle()
        pushed?(true);recycled?(true)
        #expect(retired == nil)
        #expect(lines?[0].images == nil)
        pushed = nil;recycled = nil;lines = nil
    }

    @Test func imageCountSnapshotsCopyValuesWithoutSharingMutableCountState() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:8,rows:2,scrollback:3)
        _ = delegate
        let source = terminal.buffer
        source.lines[0][0] = CharData(attribute:.empty,code:65,size:1)
        source.attachImage(MockTerminalImage(),toLineAt:0)
        source.attachImage(MockTerminalImage(),toLineAt:1)
        let snapshot = Buffer(cols:8,rows:2,tabStopWidth:4,scrollback:3)
        snapshot.copyLinesForSnapshot(from:source)
        source.lines[0][0] = CharData(attribute:.empty,code:66,size:1)
        #expect(snapshot.lines[0][0].code == 65)
        source.clearImagesFromLine(at:0);source.clearImagesFromLine(at:1)
        #expect(!source.hasAnyImages && snapshot.hasAnyImages)
        snapshot.clearImagesFromLine(at:0)
        #expect(snapshot.hasAnyImages)
        snapshot.clearImagesFromLine(at:1)
        #expect(!snapshot.hasAnyImages)
        source.attachImage(MockTerminalImage(),toLineAt:1)
        #expect(source.hasAnyImages && !snapshot.hasAnyImages)
        snapshot.copyLinesForSnapshot(from:source)
        #expect(snapshot.hasAnyImages)
        snapshot.clear()
        #expect(!snapshot.hasAnyImages && source.hasAnyImages)
        // Reset creates a new list and reinstalls its callbacks against the
        // snapshot's own count, without aliasing the source's count.
        let imageLine = BufferLine(cols:8)
        imageLine.attach(image:MockTerminalImage())
        snapshot.lines.push(imageLine)
        #expect(snapshot.hasAnyImages && source.hasAnyImages)
        snapshot.clearImagesFromLine(at:0)
        #expect(!snapshot.hasAnyImages && source.hasAnyImages)
    }

    @Test func callbacksKeepTheirExistingMutationAndCountUpdateOrder() throws {
        let buffer = Buffer(cols:4,rows:1,tabStopWidth:4,scrollback:nil),lines = buffer.lines
        let pushed = try #require(lines.onLinePushed),recycled = try #require(lines.onLineRecycled)
        var events: [String] = []
        lines.onLinePushed = { hasImages in
            events.append("push:\(hasImages):\(lines[0].images != nil):\(buffer.hasAnyImages)")
            pushed(hasImages)
            events.append("count:\(buffer.hasAnyImages)")
        }
        lines.onLineRecycled = { hadImages in
            events.append("recycle:\(hadImages):\(lines[0].images != nil):\(buffer.hasAnyImages)")
            recycled(hadImages)
            events.append("count:\(buffer.hasAnyImages)")
        }
        defer { lines.onLinePushed = pushed;lines.onLineRecycled = recycled }
        let line = BufferLine(cols:4)
        line.attach(image:MockTerminalImage())
        lines.push(line)
        lines.recycle()
        lines.recycle()
        #expect(events == ["push:true:true:false","count:true", "recycle:true:false:true","count:false", "recycle:false:false:false","count:false"])
    }
}
#endif
