import Testing
@testable import SwiftTerm

struct ParserCSIOwnershipTests {
    @Test(arguments:[0,1,2])
    func eraseAfterPositionMatchesSplitCommand(mode: Int) {
        let (whole,wd) = TerminalTestHarness.makeTerminal(cols:12,rows:3)
        let (split,sd) = TerminalTestHarness.makeTerminal(cols:12,rows:3)
        withExtendedLifetime((wd,sd)) {
            let prefix = "abcdefghij\u{1b}[44m\u{1b}[1;5H\u{1b}[\(mode)"
            #expect(whole.beginCoalescingOutputCallbacks())
            whole.feed(text:prefix+"K")
            whole.endCoalescingOutputCallbacks()
            split.feed(text:prefix)
            split.feed(text:"K")
            #expect(whole.parser._pars == [mode] && whole.parser._paramSeparators.isEmpty)
            #expect(whole.buffer.x == split.buffer.x && whole.buffer.y == split.buffer.y)
            for col in 0..<12 {
                let a = whole.buffer.lines[0][col], b = split.buffer.lines[0][col]
                #expect(a.code == b.code && a.attribute == b.attribute)
            }
        }
    }

    @Test(arguments:[false,true])
    func adjacentColourSpansMatchFragmentedInput(coalescing: Bool) {
        let esc = "\u{1b}["
        let text = "\(esc)1;4mA\(esc)31mred\(esc)44mb\(esc)97mW\(esc)103m!\(esc)0mnormal" +
                   "\(esc)32mwrap\(esc)49mZ\u{301}界\(esc)38;5;27mindex\(esc)K\r\n" +
                   "\(esc)4hI\(esc)34mN\(esc)4l\(esc)2;2HX\(esc)91mY\(esc)39mZ"
        let bytes = Array(text.utf8)
        let (reference,rd) = TerminalTestHarness.makeTerminal(cols:11,rows:4,scrollback:8)
        withExtendedLifetime(rd) {
            for byte in bytes { reference.feed(buffer:[byte][...]) }
            for split in 0...bytes.count {
                let (actual,ad) = TerminalTestHarness.makeTerminal(cols:11,rows:4,scrollback:8)
                withExtendedLifetime(ad) {
                    for chunk in [bytes[..<split],bytes[split...]] {
                        if coalescing { _ = actual.beginCoalescingOutputCallbacks() }
                        actual.feed(buffer:chunk)
                        if coalescing { actual.endCoalescingOutputCallbacks() }
                    }
                    #expect(actual.parser._pars == reference.parser._pars)
                    #expect(actual.parser._paramSeparators == reference.parser._paramSeparators)
                    #expect(actual.buffer.x == reference.buffer.x && actual.buffer.y == reference.buffer.y)
                    #expect(actual.buffer.lastBufferStorage == reference.buffer.lastBufferStorage)
                    #expect(actual.buffer.lines.count == reference.buffer.lines.count)
                    for row in 0..<min(actual.buffer.lines.count,reference.buffer.lines.count) {
                        let a = actual.buffer.lines[row], b = reference.buffer.lines[row]
                        #expect(a.isWrapped == b.isWrapped)
                        for col in 0..<11 {
                            let x = a[col], y = b[col]
                            #expect(actual.getCharacter(for:x) == reference.getCharacter(for:y))
                            #expect(x.attribute == y.attribute && x.width == y.width)
                        }
                    }
                }
            }
        }
    }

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
