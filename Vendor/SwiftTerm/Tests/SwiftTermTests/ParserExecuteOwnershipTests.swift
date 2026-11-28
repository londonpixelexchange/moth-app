import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct ParserExecuteOwnershipTests {
    @Test func defaultControlsKeepCursorAndLineFeedObservers() {
        let delegate = ExecuteObserver()
        let terminal = Terminal(delegate:delegate,options:TerminalOptions(cols:20,rows:4))
        terminal.feed(text:"abcd\r\nx\t\u{8}\u{7}")
        #expect(terminal.buffer.x == 7 && terminal.buffer.y == 1)
        #expect(delegate.events == ["linefeed","bell"])
        #expect(TerminalTestHarness.lineText(buffer:terminal.buffer,terminal:terminal,row:0) == "abcd")
        #expect(TerminalTestHarness.lineText(buffer:terminal.buffer,terminal:terminal,row:1) == "x")
    }

    @Test func standaloneParserKeepsCustomPrintSinkAndNilAssociation() {
        let parser = EscapeSequenceParser()
        var printed: [UInt8] = []
        parser.printHandler = { printed.append(contentsOf:$0) }
        parser.parse(data:Array("first\r\nsecond\tend".utf8)[...])
        #expect(String(decoding:printed,as:UTF8.self) == "firstsecondend")
    }

    @Test func subclassExecuteOverrideReceivesEveryControlAndCanForward() {
        let delegate = ExecuteObserver()
        let terminal = Terminal(delegate:delegate,options:TerminalOptions(cols:20,rows:4))
        let parser = RecordingExecuteParser(terminal:terminal)
        terminal.parser = parser;terminal.configureParser(parser)
        terminal.feed(text:"abcd\r\nx\t\u{7}")
        #expect(parser.controls == [13,10,9,7])
        #expect(terminal.buffer.x == 8 && terminal.buffer.y == 1)
        #expect(delegate.events == ["linefeed","bell"])
        // The same override remains usable without an associated terminal.
        parser.terminal = nil;parser.parse(data:[13,10][...])
        #expect(parser.controls == [13,10,9,7,13,10])
    }

    @Test(arguments:[false,true])
    func executeCallbackReassociationAppliesToTheVeryNextControl(detach: Bool) {
        let delegate = ExecuteObserver(),otherDelegate = ExecuteObserver()
        let first = Terminal(delegate:delegate,options:TerminalOptions(cols:20,rows:4))
        let second = Terminal(delegate:otherDelegate,options:TerminalOptions(cols:20,rows:4))
        first.buffer.x = 3;second.buffer.x = 7
        delegate.onLineFeed = { source in source.parser.terminal = detach ? nil : second }
        first.feed(text:"\n\r")
        #expect(first.buffer.x == 3 && first.buffer.y == 1)
        #expect(second.buffer.x == (detach ? 7 : 0) && second.buffer.y == 0)
        #expect(delegate.events == ["linefeed"] && otherDelegate.events.isEmpty)
    }

    @Test func customPrintSinkMayReassociateBetweenExecuteCalls() {
        let (first,fd) = TerminalTestHarness.makeTerminal(cols:20,rows:4)
        let (second,sd) = TerminalTestHarness.makeTerminal(cols:20,rows:4);_ = (fd,sd)
        first.buffer.x = 3;second.buffer.x = 7
        let parser = EscapeSequenceParser(terminal:first)
        var printed: [UInt8] = []
        parser.printHandler = { [unowned parser] bytes in
            printed.append(contentsOf:bytes)
            parser.terminal = second
        }
        parser.parse(data:Array("\rhello\r".utf8)[...])
        #expect(first.buffer.x == 0 && second.buffer.x == 0)
        #expect(String(decoding:printed,as:UTF8.self) == "hello")
    }

    @Test func nestedExecuteParseAndReassociationRestoreTheOuterTarget() {
        let delegate = ExecuteObserver(),otherDelegate = ExecuteObserver()
        let first = Terminal(delegate:delegate,options:TerminalOptions(cols:20,rows:4))
        let second = Terminal(delegate:otherDelegate,options:TerminalOptions(cols:20,rows:4))
        first.buffer.x = 3;second.buffer.x = 7
        delegate.onLineFeed = { source in
            let parser = source.parser
            parser.terminal = second
            parser.parse(data:[13][...])
            parser.terminal = source
        }
        first.feed(text:"\n\r")
        #expect(first.buffer.x == 0 && first.buffer.y == 1 && second.buffer.x == 0)
        #expect(delegate.events == ["linefeed"] && otherDelegate.events.isEmpty)
    }

    @Test func ownedCachedTargetSurvivesCallbackDetachAndReleasesAfterParse() {
        let delegate = ExecuteObserver()
        var terminal: Terminal? = Terminal(delegate:delegate,options:TerminalOptions(cols:20,rows:4))
        weak var released = terminal
        let parser = terminal!.parser
        delegate.onLineFeed = { _ in
            parser.terminal = nil
            terminal = nil
        }
        // The first callback drops the last external Terminal owner. The
        // immutable parse-local target must still cover that call's lifetime;
        // the following control observes the detached association.
        parser.parse(data:[10,13][...])
        #expect(delegate.events == ["linefeed"])
        #expect(released == nil)
    }
}

private final class RecordingExecuteParser: EscapeSequenceParser {
    var controls: [UInt8] = []
    override func dispatchExecute(code: UInt8) {
        controls.append(code)
        super.dispatchExecute(code:code)
    }
}

private final class ExecuteObserver: TerminalDelegate {
    var events: [String] = []
    var onLineFeed: ((Terminal) -> Void)?
    func showCursor(source: Terminal) {}
    func hideCursor(source: Terminal) {}
    func setTerminalTitle(source: Terminal,title: String) {}
    func setTerminalIconTitle(source: Terminal,title: String) {}
    func windowCommand(source: Terminal,command: Terminal.WindowManipulationCommand) -> [UInt8]? { nil }
    func sizeChanged(source: Terminal) {}
    func scrolled(source: Terminal,yDisp: Int) {}
    func linefeed(source: Terminal) { events.append("linefeed");onLineFeed?(source) }
    func bufferActivated(source: Terminal) {}
    func bell(source: Terminal) { events.append("bell") }
    func send(source: Terminal,data: ArraySlice<UInt8>) {}
}
