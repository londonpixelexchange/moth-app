import Testing
@testable import SwiftTerm

final class TerminalPrivacyTests: TerminalDelegate {
    private var trusted = false
    private var replies = [UInt8]()
    func isProcessTrusted(source: Terminal) -> Bool { trusted }
    func send(source: Terminal, data: ArraySlice<UInt8>) { replies.append(contentsOf: data) }

    @Test func checksumsNeverReadScreen() {
        for trust in [false, true] {
            trusted = trust
            let terminal = Terminal(delegate: self, options: TerminalOptions())
            terminal.feed(text: "example\u{1b}[1;1;1;1;1;1*")
            terminal.feed(text: "y\u{1b}[?1049hother\u{1b}[2;1;1;1;2;5*y")
            #expect(terminal.queryCounts.blockedChecksums == 2)
            #expect(replies.isEmpty)
        }
    }

    @Test func restrictedGeometryPreservesGridAndCursorReports() {
        let terminal = Terminal(delegate: self, options: TerminalOptions(cols: 80, rows: 24))
        let pixels = "\u{1b}[14t\u{1b}[14;2t\u{1b}[15t\u{1b}[16t"
        terminal.feed(text: pixels)
        #expect(!replies.isEmpty)
        replies.removeAll()
        terminal.limitFingerprinting = true
        terminal.feed(text: "\u{1b}c" + pixels + "\u{1b}[18t\u{1b}[6n\u{1b}[?6n")
        #expect(String(decoding: replies, as: UTF8.self) == "\u{1b}[8;24;80t\u{1b}[1;1R\u{1b}[?1;1;1R")
        #expect(terminal.queryCounts.allowedPixels == 4)
        #expect(terminal.queryCounts.blockedPixels == 4)
        #expect(terminal.queryCounts.cursorPositions == 2)
    }

    @Test func standardRepliesLeaveActualPaletteIntact() {
        let terminal = Terminal(delegate: self, options: TerminalOptions())
        let query = "\u{1b}]4;1;?;255;?\u{7}\u{1b}]10;?;?;?\u{7}"
        func read() -> String {
            replies.removeAll()
            terminal.feed(text: query)
            return String(decoding: replies, as: UTF8.self)
        }
        terminal.feed(text: "\u{1b}]4;1;rgb:1234/5678/9abc\u{7}\u{1b}]11;#111111\u{7}")
        let actual = read()
        #expect(actual.contains("1234/5678/9abc"))
        terminal.limitFingerprinting = true
        let dark = read()
        #expect(!dark.contains("1234/5678/9abc"))
        #expect(dark.contains("11;rgb:0000/0000/0000"))
        #expect(dark.contains("12;rgb:ffff/ffff/ffff"))
        terminal.limitFingerprinting = false
        #expect(read() == actual)
        terminal.limitFingerprinting = true
        terminal.feed(text: "\u{1b}]11;#eeeeee\u{7}")
        #expect(read().contains("11;rgb:ffff/ffff/ffff"))
        #expect(terminal.queryCounts.standardisedColours == 10)
        #expect(terminal.queryCounts.allowedColours == 10)
    }
}
