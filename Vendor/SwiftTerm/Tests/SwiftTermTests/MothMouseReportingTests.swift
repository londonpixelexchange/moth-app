import Testing
@testable import SwiftTerm

final class MothMouseReportingTests: TerminalDelegate {
    private var bytes = [UInt8]()
    func send(source: Terminal, data: ArraySlice<UInt8>) { bytes += data }

    @Test func encodingResetsPreserveTracking() {
        let terminal = Terminal(delegate: self)
        terminal.feed(text: "\u{1b}[?1000h\u{1b}[?1015l\u{1b}[?1006l\u{1b}[?1005l")
        #expect(terminal.mouseMode == .vt200)
        terminal.feed(text: "\u{1b}[?1006h\u{1b}[?1005l\u{1b}[?1016l")
        for button in [0, 3] {
            terminal.sendEvent(buttonFlags: button, x: 4, y: 2, pixelX: 40, pixelY: 20)
        }
        #expect(bytes == Array("\u{1b}[<0;5;3M\u{1b}[<0;5;3m".utf8))
        terminal.feed(text: "\u{1b}[?1006l")
        #expect(terminal.mouseMode == .vt200)
        terminal.feed(text: "\u{1b}[?1000l")
        #expect(terminal.mouseMode == .off)
    }
}
