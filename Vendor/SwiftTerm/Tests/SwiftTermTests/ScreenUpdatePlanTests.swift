import Foundation
import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct ScreenUpdatePlanTests {
    private let esc = "\u{1b}"
    private func frame(_ i: Int,rows: Int,cols: Int,paintAll: Bool) -> String {
        var text = "\(esc)[?25l\(esc)[m\(esc)[1;\(rows-1)r\(esc)[1;1H\(esc)[M\(esc)[1;\(rows)r"
        let line = String(repeating:String(UnicodeScalar(65+i%26)!),count:cols)
        for row in (paintAll ? 1:rows-1)..<rows { text += "\(esc)[\(row);1H\(line)" }
        return text+"\(esc)[\(rows);1H\(esc)[K\(esc)[1;1H\(esc)[?25h"
    }
    private func plan(_ bytes: [UInt8],rows: Int,cols: Int) -> ScreenUpdatePlan? {
        var cache = UnicodeScalarPrintCache()
        return ScreenUpdatePlan.make(bytes[...],from:0,columns:cols,rows:rows,base:0,
            initial:.init(x:0,y:0,top:0,bottom:rows-1,attribute:.empty,hidden:false,last:(0,0,cols,rows)),cache:&cache)
    }
    @Test func slicedAndUnalignedInputsKeepTheSamePlan() {
        let payload = Array((0..<18).map { frame($0,rows:4,cols:12,paintAll:true) }.joined().utf8)
        let reference = plan(payload,rows:4,cols:12)!
        for offset in 0..<24 {
            for tail in 0..<8 {
                let bytes = Array(repeating:UInt8(0xff),count:offset)+payload+Array(repeating:UInt8(0xff),count:tail)
                var cache = UnicodeScalarPrintCache()
                let result = ScreenUpdatePlan.make(bytes[offset..<(offset+payload.count)],from:offset,
                    columns:12,rows:4,base:0,
                    initial:.init(x:0,y:0,top:0,bottom:3,attribute:.empty,hidden:false,last:(0,0,12,4)),cache:&cache)
                #expect(result?.end == reference.end+offset)
                #expect(result?.state.x == reference.state.x && result?.state.y == reference.state.y)
                #expect(result?.state.attribute == reference.state.attribute)
            }
        }
        let single = Array(frame(0,rows:4,cols:12,paintAll:true).utf8)
        let marker = Array("\(esc)[?25l".utf8)
        for prefix in 0...marker.count {
            #expect(plan(single+marker.prefix(prefix),rows:4,cols:12) == nil)
        }
        for count in 0..<16 { #expect(plan(Array(repeating:0x1b,count:count),rows:4,cols:12) == nil) }
    }
    @Test(arguments:[false,true]) func suffixReplacesCellsAndOriginalRowIdentities(paintAll: Bool) {
        for rows in [3,4,7] {
            for cols in [4,12,100] {
                let bytes = Array((0..<18).map { frame($0,rows:rows,cols:cols,paintAll:paintAll) }.joined().utf8)
                let result = plan(bytes,rows:rows,cols:cols)
                #expect(result != nil)
                guard let result else { continue }
                let retainedHides = String(decoding:bytes[result.end...],as:UTF8.self).components(separatedBy:"\(esc)[?25l").count-1
                #expect(retainedHides >= rows-1)
                let (full,fd) = TerminalTestHarness.makeTerminal(cols:cols,rows:rows,scrollback:12)
                let (suffix,sd) = TerminalTestHarness.makeTerminal(cols:cols,rows:rows,scrollback:12)
                withExtendedLifetime((fd,sd)) {
                    for terminal in [full,suffix] {
                        terminal.feed(text:"\(esc)[?1049h")
                        for row in 1...rows { terminal.feed(text:"\(esc)[\(row);1H"+String(repeating:"z",count:cols)) }
                    }
                    full.feed(buffer:bytes[...]);suffix.feed(buffer:bytes[result.end...])
                    #expect(full.buffer.x == suffix.buffer.x && full.buffer.y == suffix.buffer.y)
                    #expect(full.buffer.lastBufferStorage == suffix.buffer.lastBufferStorage)
                    #expect(full.parser._pars == suffix.parser._pars && full.parser._collect == suffix.parser._collect)
                    for row in 0..<rows {
                        #expect(zip(full.buffer.lines[row].getData(),suffix.buffer.lines[row].getData()).allSatisfy {
                            $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute
                        })
                    }
                }
            }
        }
    }
    @Test func queriesAndIncompleteCoverageEndTheEligibleRun() {
        let first = frame(0,rows:7,cols:12,paintAll:false)
        let rest = (1..<18).map { frame($0,rows:7,cols:12,paintAll:false) }.joined()
        #expect(plan(Array((first+"\(esc)[6n"+rest).utf8),rows:7,cols:12) == nil)
        #expect(plan(Array((first+frame(1,rows:7,cols:12,paintAll:false)).utf8),rows:7,cols:12) == nil)
    }

    @Test(arguments:[1,2,7,65536]) func integratedCoalescingMatchesCellsStateAndReplies(chunk: Int) {
        for variant in 0..<12 {
            let rows = 4,cols = 12
            let (fast,fd) = TerminalTestHarness.makeTerminal(cols:cols,rows:rows,scrollback:12)
            let (slow,sd) = TerminalTestHarness.makeTerminal(cols:cols,rows:rows,scrollback:12)
            withExtendedLifetime((fd,sd)) {
                for terminal in [fast,slow] {
                    terminal.setAlternateScreenScrollback(true)
                    terminal.feed(text:"\(esc)[?1049h")
                    for row in 1...rows { terminal.feed(text:"\(esc)[\(row);1Hzzzzzzzzzzzz") }
                    terminal.clearUpdateRange()
                }
                fast.coalescesScreenUpdates = true
                var text = (0..<18).map { frame($0,rows:rows,cols:cols,paintAll:variant%2 == 0) }.joined()
                if variant%3 == 0 { text = text.replacingOccurrences(of:"[m",with:"[94m") }
                if variant%4 == 0 { text = text.replacingOccurrences(of:"AAAAAAAAAAAA",with:"λ界abcdefghi") }
                let inserts = ["", "\(esc)[6n", "\u{7}", "\(esc)[4h", "\(esc)[?1049l", "\(esc)]0;title\u{7}"]
                text += inserts[variant%inserts.count]+"\(esc)[2;3Hdone\(esc)[6n"
                let bytes = Array(text.utf8)
                for start in stride(from:0,to:bytes.count,by:chunk) {
                    let part = bytes[start..<min(start+chunk,bytes.count)]
                    #expect(fast.beginCoalescingOutputCallbacks())
                    #expect(slow.beginCoalescingOutputCallbacks())
                    fast.feed(buffer:part);slow.feed(buffer:part)
                    fast.endCoalescingOutputCallbacks();slow.endCoalescingOutputCallbacks()
                    #expect(fast.buffer.x == slow.buffer.x && fast.buffer.y == slow.buffer.y)
                    #expect(fast.buffer.lastBufferStorage == slow.buffer.lastBufferStorage)
                    #expect(fast.buffer.yBase == slow.buffer.yBase && fast.buffer.yDisp == slow.buffer.yDisp)
                    #expect(fast.buffer.scrollTop == slow.buffer.scrollTop && fast.buffer.scrollBottom == slow.buffer.scrollBottom)
                    #expect(fast.cursorHidden == slow.cursorHidden && fast.isCurrentBufferAlternate == slow.isCurrentBufferAlternate)
                    #expect(fast.parser._pars == slow.parser._pars && fast.parser._collect == slow.parser._collect)
                    #expect(fast.parser.currentState == slow.parser.currentState && fd.sentData == sd.sentData)
                    #expect(fast.getUpdateRange()?.startY == slow.getUpdateRange()?.startY && fast.getUpdateRange()?.endY == slow.getUpdateRange()?.endY)
                    #expect(fast.buffer.lines.count == slow.buffer.lines.count)
                    for row in 0..<fast.buffer.lines.count {
                        let a = fast.buffer.lines[row],b = slow.buffer.lines[row]
                        #expect(a.isWrapped == b.isWrapped && a.renderMode == b.renderMode)
                        #expect(zip(a.getData(),b.getData()).allSatisfy {
                            $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute && $0.payload.code == $1.payload.code && $0.unused == $1.unused
                        })
                    }
                }
                if chunk == 65536,variant == 1 {
                    #if DEBUG
                    #expect(fast.screenUpdateElidedBytes > 0)
                    #endif
                }
            }
        }
    }

    @Test func retainedRowsAndArraySnapshotsKeepTheirNormalMutationPath() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:12,rows:4,scrollback:12)
        withExtendedLifetime(delegate) {
            terminal.feed(text:"\(esc)[?1049h")
            for row in 1...4 { terminal.feed(text:"\(esc)[\(row);1Hzzzzzzzzzzzz") }
            terminal.coalescesScreenUpdates = true
            let bytes = Array((0..<18).map { frame($0,rows:4,cols:12,paintAll:false) }.joined().utf8)
            let retained = terminal.buffer.lines[0]
            #expect(terminal.beginCoalescingOutputCallbacks())
            withExtendedLifetime(retained) { #expect(terminal.consumeScreenUpdatePrefix(bytes[...],from:0) == 0) }
            let snapshot = terminal.buffer.lines.getArray()
            withExtendedLifetime(snapshot) { #expect(terminal.consumeScreenUpdatePrefix(bytes[...],from:0) == 0) }
            terminal.endCoalescingOutputCallbacks()
        }
    }

    @Test func randomizedSupportedUpdatesMatchTheOrdinaryModel() {
        var random: UInt64 = 0x917246
        func next(_ limit: Int) -> Int {
            random = random &* 6364136223846793005 &+ 1
            return Int((random >> 32)%UInt64(limit))
        }
        for seed in 0..<80 {
            let rows = 4+next(4),cols = 12
            let (fast,fd) = TerminalTestHarness.makeTerminal(cols:cols,rows:rows,scrollback:12)
            let (slow,sd) = TerminalTestHarness.makeTerminal(cols:cols,rows:rows,scrollback:12)
            withExtendedLifetime((fd,sd)) {
                for t in [fast,slow] {
                    t.setAlternateScreenScrollback(true);t.feed(text:"\(esc)[?1049h")
                    if seed%2 == 0 { t.feed(text:String(repeating:"old\r\n",count:40)) }
                    t.feed(text:"\(esc)[2J\(esc)[H");t.clearUpdateRange()
                }
                fast.coalescesScreenUpdates = true
                var text = ""
                for _ in 0..<20 {
                    text += "\(esc)[?25l\(esc)[1;\(rows)r"
                    for _ in 0..<8 {
                        let row = next(rows+3)+1,column = next(cols+3)+1
                        text += "\(esc)[\(row);\(column)H"
                        switch next(4) {
                        case 0: text += "\(esc)[\([0,31,94][next(3)])m\(esc)[K"
                        case 1: text += "\(esc)[\(next(rows+3))M"
                        default: text += String(repeating:"x",count:1+next(cols-min(cols-1,column-1)))
                        }
                    }
                    for row in 1...rows { text += "\(esc)[\(row);1H"+String(repeating:"y",count:cols) }
                    text += "\(esc)[?25h"
                }
                text += "\(esc)[6n"
                let bytes = Array(text.utf8)
                #expect(fast.beginCoalescingOutputCallbacks());#expect(slow.beginCoalescingOutputCallbacks())
                fast.feed(buffer:bytes[...]);slow.feed(buffer:bytes[...])
                fast.endCoalescingOutputCallbacks();slow.endCoalescingOutputCallbacks()
                #expect(fast.buffer.x == slow.buffer.x && fast.buffer.y == slow.buffer.y)
                #expect(fast.buffer.lastBufferStorage == slow.buffer.lastBufferStorage)
                #expect(fast.buffer.scrollTop == slow.buffer.scrollTop && fast.buffer.scrollBottom == slow.buffer.scrollBottom)
                #expect(fast.parser._pars == slow.parser._pars && fast.parser._collect == slow.parser._collect)
                #expect(fd.sentData == sd.sentData)
                for row in 0..<fast.buffer.lines.count {
                    let a = fast.buffer.lines[row],b = slow.buffer.lines[row]
                    #expect(a.isWrapped == b.isWrapped && a.renderMode == b.renderMode)
                    #expect(zip(a.getData(),b.getData()).allSatisfy {
                        $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute && $0.payload.code == $1.payload.code && $0.unused == $1.unused
                    })
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MOTH_SCREEN_UPDATE_CAPTURE"] != nil && ProcessInfo.processInfo.environment["MOTH_SCREEN_INITIAL_CAPTURE"] != nil))
    func suppliedCaptureMatchesTheOrdinaryModel() throws {
        let env = ProcessInfo.processInfo.environment
        let initial = [UInt8](try Data(contentsOf:URL(fileURLWithPath:env["MOTH_SCREEN_INITIAL_CAPTURE"]!)))
        let bytes = [UInt8](try Data(contentsOf:URL(fileURLWithPath:env["MOTH_SCREEN_UPDATE_CAPTURE"]!)))
        let (fast,fd) = TerminalTestHarness.makeTerminal(cols:100,rows:30,scrollback:10000)
        let (slow,sd) = TerminalTestHarness.makeTerminal(cols:100,rows:30,scrollback:10000)
        withExtendedLifetime((fd,sd)) {
            for t in [fast,slow] { t.setAlternateScreenScrollback(true);t.feed(buffer:initial[...]);t.clearUpdateRange() }
            fast.coalescesScreenUpdates = true
            #expect(fast.beginCoalescingOutputCallbacks());#expect(slow.beginCoalescingOutputCallbacks())
            fast.feed(buffer:bytes[...]);slow.feed(buffer:bytes[...])
            fast.endCoalescingOutputCallbacks();slow.endCoalescingOutputCallbacks()
            #expect(fast.buffer.x == slow.buffer.x && fast.buffer.y == slow.buffer.y)
            #expect(fast.buffer.lastBufferStorage == slow.buffer.lastBufferStorage)
            #expect(fast.buffer.scrollTop == slow.buffer.scrollTop && fast.buffer.scrollBottom == slow.buffer.scrollBottom)
            #expect(fast.parser._pars == slow.parser._pars && fast.parser._collect == slow.parser._collect)
            #expect(fast.cursorHidden == slow.cursorHidden && fd.sentData == sd.sentData)
            for row in 0..<fast.buffer.lines.count {
                let a = fast.buffer.lines[row],b = slow.buffer.lines[row]
                #expect(a.isWrapped == b.isWrapped && a.renderMode == b.renderMode)
                #expect(zip(a.getData(),b.getData()).allSatisfy {
                    $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute && $0.payload.code == $1.payload.code && $0.unused == $1.unused
                })
            }
            #if DEBUG
            #expect(fast.screenUpdateElidedBytes > 0)
            #endif
        }
    }
}
