import Testing
@testable import SwiftTerm

struct ParserCSIOwnershipTests {
    @Test func subclassDispatchStillReceivesParametersAndCanForward() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:20,rows:4)
        withExtendedLifetime(delegate) {
            let parser = ObservingCSIParser(terminal:terminal)
            terminal.parser = parser;terminal.configureParser(parser)
            #expect(terminal.beginCoalescingOutputCallbacks())
            terminal.feed(text:"\u{1b}[2;4H\u{1b}[31mX\u{1b}[K\u{1b}[2;4HX\u{1b}[K")
            terminal.endCoalescingOutputCallbacks()
            #expect(parser.codes == [0x48,0x6d,0x4b,0x48,0x4b])
            #expect(terminal.buffer.x == 4 && terminal.buffer.y == 1)
            #expect(terminal.buffer.lines[1][3].attribute.fg == .ansi256(code:1))
        }
    }

    @Test func printCallbackReassociationAffectsNextCSIInSameChunk() {
        let (first,fd) = TerminalTestHarness.makeTerminal(cols:20,rows:4)
        let (second,sd) = TerminalTestHarness.makeTerminal(cols:20,rows:4)
        withExtendedLifetime((fd,sd)) {
            let parser = first.parser
            parser.printHandler = { [unowned parser] _ in parser.terminal = second }
            parser.parse(data:Array("hello\u{1b}[3;7H\u{1b}[32m".utf8)[...])
            #expect(first.buffer.x == 0 && first.buffer.y == 0)
            #expect(second.buffer.x == 6 && second.buffer.y == 2)
            second.feed(text:"Y")
            #expect(second.buffer.lines[2][6].attribute.fg == .ansi256(code:2))
        }
    }

    @Test func detachedParserUsesFallbackForNextCSI() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:20,rows:4)
        withExtendedLifetime(delegate) {
            let parser = terminal.parser
            var received: [[Int]] = []
            parser.printHandler = { [unowned parser] _ in parser.terminal = nil }
            parser.csiHandlerFallback = { pars,_,_ in received.append(pars) }
            parser.parse(data:Array("detach\u{1b}[3;7H\u{1b}[32m".utf8)[...])
            #expect(received == [[3,7],[32]])
            #expect(terminal.buffer.x == 0 && terminal.buffer.y == 0)
        }
    }
}

private final class ObservingCSIParser: EscapeSequenceParser {
    var codes: [UInt8] = []
    override func dispatchCsi(code: UInt8,pars: [Int],collect: cstring) {
        codes.append(code)
        super.dispatchCsi(code:code,pars:pars,collect:collect)
    }
}
