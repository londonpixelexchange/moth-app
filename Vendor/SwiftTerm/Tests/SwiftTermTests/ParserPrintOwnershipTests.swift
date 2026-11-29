import Testing
@testable import SwiftTerm

struct ParserPrintOwnershipTests {
    @Test(arguments:Array(0..<16)) func printableScannerPreservesEveryByteBoundary(alignment: Int) {
        for length in [0,1,7,8,15,16,17,31,32,33,63,64] {
            let bytes = Array(repeating:UInt8(65),count:alignment+length)
            bytes.withUnsafeBufferPointer { input in
                #expect(EscapeSequenceParser.printableASCIIEnd(input,from:alignment) == bytes.count)
            }
        }
        var bytes = Array(repeating:UInt8(65),count:alignment+64)
        for offset in 0..<64 {
            let column = alignment+offset
            for value in 0...255 {
                bytes[column] = UInt8(value)
                let expected = (32..<127).contains(value) ? bytes.count:column
                bytes.withUnsafeBufferPointer { input in
                    let actual = EscapeSequenceParser.printableASCIIEnd(input,from:alignment)
                    if actual != expected { #expect(actual == expected,"byte \(value), offset \(offset), alignment \(alignment)") }
                }
            }
            bytes[column] = 65
        }
    }

    @Test func detachedControlsDoNotLoadAnExpiredPrintSink() {
        let delegate = PrintSinkDelegate()
        var terminal: Terminal? = Terminal(delegate:delegate)
        weak var released = terminal
        let parser = terminal!.parser
        parser.terminal = nil;terminal = nil
        #expect(released == nil)
        parser.parse(data:[13,10,9][...])
        #expect(parser.currentState == .ground)
    }

    @Test func replacingASCIISinkInsideControlCallbackAppliesImmediately() {
        let delegate = PrintSinkDelegate()
        let terminal = Terminal(delegate:delegate,options:TerminalOptions(cols:20,rows:4))
        var received: [UInt8] = []
        delegate.onLineFeed = { terminal.parser.asciiPrintHandler = { received.append(contentsOf:$0) } }
        terminal.feed(text:"before\r\nafter\u{1b}[31mcolour")
        #expect(String(decoding:received,as:UTF8.self) == "aftercolour")
        #expect(TerminalTestHarness.lineText(buffer:terminal.buffer,terminal:terminal,row:0) == "before")
        #expect(terminal.buffer.x == 0 && terminal.buffer.y == 1)
    }

    @Test func replacingResetInsideControlCallbackKeepsEveryResetNotification() {
        let delegate = PrintSinkDelegate()
        let terminal = Terminal(delegate:delegate,options:TerminalOptions(cols:20,rows:4))
        var resets = 0
        delegate.onLineFeed = { terminal.parser.printStateReset = { resets += 1 } }
        terminal.feed(text:"before\r\n\u{1b}[31mafter\u{1b}[0m")
        #expect(resets == 4)
        #expect(TerminalTestHarness.lineText(buffer:terminal.buffer,terminal:terminal,row:1) == "after")
    }

    @Test func reassociationKeepsOriginalConfiguredPrintSink() {
        let delegate = PrintSinkDelegate(),other = PrintSinkDelegate()
        let first = Terminal(delegate:delegate,options:TerminalOptions(cols:20,rows:4))
        let second = Terminal(delegate:other,options:TerminalOptions(cols:20,rows:4))
        delegate.onLineFeed = { first.parser.terminal = second }
        first.feed(text:"before\r\nafter\u{1b}[3;7Htail")
        #expect(TerminalTestHarness.lineText(buffer:first.buffer,terminal:first,row:1) == "aftertail")
        #expect(second.buffer.x == 6 && second.buffer.y == 2)
    }
}

private final class PrintSinkDelegate: TerminalDelegate {
    var onLineFeed: (() -> Void)?
    func showCursor(source: Terminal) {}
    func hideCursor(source: Terminal) {}
    func setTerminalTitle(source: Terminal,title: String) {}
    func setTerminalIconTitle(source: Terminal,title: String) {}
    func windowCommand(source: Terminal,command: Terminal.WindowManipulationCommand) -> [UInt8]? { nil }
    func sizeChanged(source: Terminal) {}
    func scrolled(source: Terminal,yDisp: Int) {}
    func linefeed(source: Terminal) { onLineFeed?() }
    func bufferActivated(source: Terminal) {}
    func bell(source: Terminal) {}
    func send(source: Terminal,data: ArraySlice<UInt8>) {}
}
