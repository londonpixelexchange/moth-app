import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct PositionedASCIIPrefixTests {
    @Test func positionedReplacementsRespectShortAndPaddedCoordinates() {
        let (fast,fd) = TerminalTestHarness.makeTerminal(cols:16,rows:128)
        let (slow,sd) = TerminalTestHarness.makeTerminal(cols:16,rows:128)
        withExtendedLifetime((fd,sd)) {
            let csi = "\u{1b}["
            let rows = ["1","09","99","100","128","129","000","0001",";",""]
            let body = rows.enumerated().map { index, row in
                "\(csi)\(row);\(index % 2)H\(index)\(csi)K"
            }.joined()
            let prefix = String(repeating:body,count:8)
            let last = Array("\(csi)128;1HX\(csi)0K".utf8)
            for cut in 0...last.count {
                let bytes = Array(prefix.utf8) + last.prefix(cut)
                #expect(fast.beginCoalescingOutputCallbacks())
                fast.feed(buffer:bytes[...])
                fast.endCoalescingOutputCallbacks()
                slow.feed(buffer:bytes[...])
                #expect(fast.parser.currentState == slow.parser.currentState)
                #expect(fast.buffer.x == slow.buffer.x && fast.buffer.y == slow.buffer.y)
                for terminal in [fast,slow] {
                    terminal.feed(buffer:last.dropFirst(cut))
                    terminal.feed(text:"\(csi)6n")
                }
                #expect(fd.sentData == sd.sentData)
                #expect(fast.exportPlainText() == slow.exportPlainText())
            }
        }
    }

    @Test(arguments:[false,true]) func unchangedCursorPreservesDamageAndReplies(batched: Bool) {
        let (terminal,sink) = TerminalTestHarness.makeTerminal(cols:20,rows:6)
        func feed(_ text: String) {
            if batched { #expect(terminal.beginCoalescingOutputCallbacks()) }
            terminal.feed(text:text)
            if batched { terminal.endCoalescingOutputCallbacks() }
        }
        feed("\u{1b}[3;7H")
        terminal.clearUpdateRange()
        feed("\u{1b}[3;7H\u{1b}[6n")
        #expect(terminal.getUpdateRange() == nil)
        #expect(sink.sentData == [Array("\u{1b}[3;7R".utf8)])

        terminal.updateRange(5)
        feed("\u{1b}[3;7H")
        #expect(terminal.getUpdateRange()?.startY == 5)
        #expect(terminal.getUpdateRange()?.endY == 5)
        terminal.clearUpdateRange()
        feed("\u{1b}[3;8H")
        #expect(terminal.getUpdateRange()?.startY == 2)
        #expect(terminal.getUpdateRange()?.endY == 2)
        terminal.clearUpdateRange()
        feed("\u{1b}[1;8H")
        #expect(terminal.getUpdateRange()?.startY == 0)
        #expect(terminal.getUpdateRange()?.endY == 2)

        // Double-width rows clamp the requested column before comparison.
        feed("\u{1b}#6\u{1b}[1;10H")
        terminal.clearUpdateRange()
        feed("\u{1b}[1;20H\u{1b}[6n")
        #expect(terminal.getUpdateRange() == nil)
        #expect(sink.sentData.last == Array("\u{1b}[1;10R".utf8))
        terminal.setCursor(col:9,row:0)
        #expect(terminal.getUpdateRange()?.startY == 0)
    }

    @Test(arguments:[1,2,7,65536]) func fittingPositionedTextMatchesOrdinaryParsing(chunk: Int) {
        let esc = "\u{1b}"
        var cases = ["\(esc)[2;3Habcdef", "\(esc)[2;1Habcdefghijkl\(esc)[3;2HX", "\(esc)[2;3Habc\(esc)[K", "\(esc)[2;3Habc\(esc)[0K", "\(esc)[2;3Habc λ界\(esc)[3;7Hdef", "\(esc)[99;99Hclipped", "\(esc)[2;3Habcdefghijklmnopqrstuvwxyz", "\(esc)[?6h\(esc)[2;3Horigin", "\(esc)[?69h\(esc)[2;11s\(esc)[2;3Hmargins", "\(esc)[4h\(esc)[2;3Hinsert"]
        cases += ["\(esc)[2;3H界 café\(esc)[3;1Habc\(esc)[1;2Hλ界",
                  "\(esc)[2;3H界 café\(esc)[3;1Habc λ界\(esc)[4;1Hdef",
                  "\(esc)[2;3H界 café\(esc)[3;1Habc\(esc)[K",
                  "\(esc)[2;3H界 café\(esc)[99;99Hx",
                  "\(esc)[2;3H界 café\(esc)[3;12Hyz",
                  "👩‍\(esc)[2;3H界 café", "\(esc)[2;3H👩‍👩‍👧‍👦",
                  "\(esc)[2;12H界", "\(esc)[2;3H\u{301}x"]
        cases += ["\(esc)[2;1Habλ\(esc)[2;4H界cd\(esc)[2;8Hefghi",
                  "\(esc)[2;1Habλ\(esc)[2;4H界cd\(esc)[2;8HefghiTAIL",
                  "\(esc)[2;1Habλ\(esc)[2;4H界cd\(esc)[2;8Hefgh",
                  "\(esc)[2;1Habλ\(esc)[2;5H界cd\(esc)[2;8Hefghi",
                  "\(esc)[2;1Habλ\(esc)[2;4H界cd\(esc)[3;8Hefghi",
                  "\(esc)[2;1Habλ\(esc)[2;4H界cd\(esc)[2;8Hefgh\u{301}i",
                  "\(esc)[2;1Habλ\(esc)[2;4H界cd\(esc)[2;8Hefgh界"]
        var payloads = cases.flatMap({ [Array($0.utf8),Array(($0+"\(esc)[6n").utf8)] })
        for malformed: [UInt8] in [[0xe7],[0xe7,0x80],[0xe7,0xff,0xff],[0xc0,0x80],[0xf4,0x90,0x80,0x80]] {
            payloads.append(Array("\(esc)[2;3H".utf8)+malformed+Array("\(esc)[3;1Hdone\(esc)[6n".utf8))
        }
        for bytes in payloads {
            let (fast,fd) = TerminalTestHarness.makeTerminal(cols:12,rows:4,scrollback:12)
            let (slow,sd) = TerminalTestHarness.makeTerminal(cols:12,rows:4,scrollback:12)
            withExtendedLifetime((fd,sd)) {
                for t in [fast,slow] { t.feed(text:"old text λ界\r\nsecond line\r\nthird line\(esc)[94m\(esc)[2;1HXXXXXXXXXXXX\(esc)[m") }
                let frozen = fast.buffer.lines[1].snapshot(),saved = frozen.getData()
                for start in stride(from:0,to:bytes.count,by:chunk) {
                    let part = bytes[start..<min(start+chunk,bytes.count)]
                    fast.clearUpdateRange();slow.clearUpdateRange()
                    #expect(fast.beginCoalescingOutputCallbacks())
                    fast.feed(buffer:part);fast.endCoalescingOutputCallbacks();slow.feed(buffer:part)
                    #expect(fast.buffer.x == slow.buffer.x && fast.buffer.y == slow.buffer.y)
                    #expect(fast.buffer.lastBufferStorage == slow.buffer.lastBufferStorage)
                    #expect(fast.parser._pars == slow.parser._pars && fast.parser._collect == slow.parser._collect && fast.parser.currentState == slow.parser.currentState)
                    #expect(fast.getUpdateRange()?.startY == slow.getUpdateRange()?.startY && fast.getUpdateRange()?.endY == slow.getUpdateRange()?.endY)
                    #expect(fd.sentData == sd.sentData)
                    for row in 0..<fast.buffer.lines.count {
                        let a = fast.buffer.lines[row],b = slow.buffer.lines[row]
                        #expect(a.isWrapped == b.isWrapped && a.renderMode == b.renderMode)
                        #expect(zip(a.getData(),b.getData()).allSatisfy { $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute && $0.payload.code == $1.payload.code && $0.unused == $1.unused })
                    }
                }
                #expect(zip(frozen.getData(),saved).allSatisfy { $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute })
                fast.resize(cols:17,rows:6);slow.resize(cols:17,rows:6)
                #expect(fast.buffer.x == slow.buffer.x && fast.buffer.y == slow.buffer.y)
                #expect(fast.buffer.lines.count == slow.buffer.lines.count)
                for row in 0..<fast.buffer.lines.count {
                    let a = fast.buffer.lines[row],b = slow.buffer.lines[row]
                    #expect(a.isWrapped == b.isWrapped && a.renderMode == b.renderMode)
                    #expect(zip(a.getData(),b.getData()).allSatisfy { $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute && $0.payload.code == $1.payload.code && $0.unused == $1.unused })
                }
            }
        }
    }
}
