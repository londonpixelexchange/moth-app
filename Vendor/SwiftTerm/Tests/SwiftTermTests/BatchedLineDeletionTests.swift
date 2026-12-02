import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct BatchedLineDeletionTests {
    private func compare(_ a: Terminal,_ b: Terminal) {
        let x = a.buffer,y = b.buffer
        #expect(x.x == y.x && x.y == y.y && x.yBase == y.yBase && x.yDisp == y.yDisp)
        #expect(x.lines.count == y.lines.count && x.lastBufferStorage == y.lastBufferStorage)
        for row in 0..<min(x.lines.count,y.lines.count) {
            let p = x.lines[row],q = y.lines[row]
            #expect(p.isWrapped == q.isWrapped && p.renderMode == q.renderMode && p.images?.count == q.images?.count)
            #expect(zip(p.getData(),q.getData()).allSatisfy {
                $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute && $0.payload.code == $1.payload.code && $0.unused == $1.unused
            })
        }
        #expect(a.getUpdateRange()?.startY == b.getUpdateRange()?.startY)
        #expect(a.getUpdateRange()?.endY == b.getUpdateRange()?.endY)
        #expect(a.parser.currentState == b.parser.currentState && a.parser._pars == b.parser._pars)
    }
    @Test(arguments:[1,7,65536]) func countsMarginsHistoryAndFragmentsMatchRepeatedDeletion(chunk: Int) {
        for alternate in [false,true] {
            for region in [(1,7),(2,6)] {
                for cursor in [1,2,5,7] {
                    for count in [0,1,2,5,14,9999] {
                        let (fast,fd) = TerminalTestHarness.makeTerminal(cols:12,rows:7,scrollback:12)
                        let (slow,sd) = TerminalTestHarness.makeTerminal(cols:12,rows:7,scrollback:12)
                        withExtendedLifetime((fd,sd)) {
                            for t in [fast,slow] {
                                t.setAlternateScreenScrollback(true)
                                if alternate { t.feed(text:"\u{1b}[?1049h") }
                                for i in 0..<30 { t.feed(text:"\(i) λ界\r\n") }
                                for i in 0..<t.buffer.lines.count { t.buffer.lines[i].isWrapped = i%2 == 0 }
                            }
                            let frozen = fast.buffer.lines[fast.buffer.yBase].snapshot(),saved = frozen.getData()
                            let command = Array("\u{1b}[\(region.0);\(region.1)r\u{1b}[\(cursor);3H\u{1b}[42m\u{1b}[\(count)M\u{1b}[6n".utf8)
                            for start in stride(from:0,to:command.count,by:chunk) {
                                let part = command[start..<min(start+chunk,command.count)]
                                fast.clearUpdateRange();slow.clearUpdateRange()
                                #expect(fast.beginCoalescingOutputCallbacks())
                                fast.feed(buffer:part);fast.endCoalescingOutputCallbacks();slow.feed(buffer:part)
                                compare(fast,slow);#expect(fd.sentData == sd.sentData)
                            }
                            #expect(zip(frozen.getData(),saved).allSatisfy { $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute })
                        }
                    }
                }
            }
        }
    }
    @Test func fourteenLineVimDeletionPreservesStatusAndIndependentBlanks() {
        let (fast,fd) = TerminalTestHarness.makeTerminal(cols:100,rows:30,scrollback:10000)
        let (slow,sd) = TerminalTestHarness.makeTerminal(cols:100,rows:30,scrollback:10000)
        withExtendedLifetime((fd,sd)) {
            for t in [fast,slow] {
                t.setAlternateScreenScrollback(true);t.feed(text:"\u{1b}[?1049h")
                t.feed(text:String(repeating:"history λ界\r\n",count:10040))
                t.feed(text:"\u{1b}[30;1HSTATUS\u{1b}[1;29r\u{1b}[1;1H")
            }
            let status = fast.buffer.lines[fast.buffer.yBase+29]
            fast.clearUpdateRange();slow.clearUpdateRange()
            #expect(fast.beginCoalescingOutputCallbacks());fast.feed(text:"\u{1b}[14M");fast.endCoalescingOutputCallbacks()
            slow.feed(text:"\u{1b}[14M");compare(fast,slow)
            #expect(fast.buffer.lines[fast.buffer.yBase+29] === status)
            for i in 15..<29 { for j in i+1..<29 { #expect(fast.buffer.lines[fast.buffer.yBase+i] !== fast.buffer.lines[fast.buffer.yBase+j]) } }
            fast.feed(text:"\u{1b}[16;1HX");slow.feed(text:"\u{1b}[16;1HX");compare(fast,slow)
        }
    }
    @Test func deletedAndMovedImagesPreserveSnapshotsAndStatusRows() {
        let (fast,fd) = TerminalTestHarness.makeTerminal(cols:20,rows:6,scrollback:12)
        let (slow,sd) = TerminalTestHarness.makeTerminal(cols:20,rows:6,scrollback:12)
        let deleted = CompactBufferLineTests.Image(),moved = CompactBufferLineTests.Image(),statusImage = CompactBufferLineTests.Image()
        withExtendedLifetime((fd,sd)) {
            for t in [fast,slow] {
                t.feed(text:String(repeating:"image rows\r\n",count:30))
                let base = t.buffer.yBase
                t.buffer.lines[base+1].attach(image:deleted)
                t.buffer.lines[base+3].attach(image:moved)
                t.buffer.lines[base+5].attach(image:statusImage)
                t.feed(text:"\u{1b}[1;5r\u{1b}[1;1H")
            }
            let base = fast.buffer.yBase,frozen = fast.buffer.lines[base+1].snapshot()
            let status = fast.buffer.lines[base+5],moving = fast.buffer.lines[base+3]
            fast.clearUpdateRange();slow.clearUpdateRange()
            #expect(fast.beginCoalescingOutputCallbacks());fast.feed(text:"\u{1b}[2M");fast.endCoalescingOutputCallbacks()
            slow.feed(text:"\u{1b}[2M");compare(fast,slow)
            #expect(fast.buffer.lines[base+1] === moving && fast.buffer.lines[base+5] === status)
            #expect(frozen.images?.count == 1 && fast.buffer.lines[base+1].images?.count == 1)
            #expect(fast.buffer.lines[base+3].images == nil && fast.buffer.lines[base+4].images == nil)
        }
    }

}
