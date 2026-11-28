#if os(macOS)
import AppKit
import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct FeatureProtocolTests {
    @Test func underlineSubparametersDoNotTurnOnItalicOrBlink() {
        let (terminal, _) = TerminalTestHarness.makeTerminal()
        for style in 0...5 {
            terminal.feed(text:"\u{1b}[0m\u{1b}[4:\(style);58:2::255:10:20mX")
            let attribute = terminal.buffer.lines[0][style].attribute
            #expect(attribute.style.contains(.underline) == (style != 0))
            #expect(!attribute.style.contains(.italic))
            #expect(!attribute.style.contains(.blink))
            if style != 0 { #expect(attribute.underlineStyle.rawValue == style) }
            #expect(attribute.underlineColor == .trueColor(red:255,green:10,blue:20))
        }
        terminal.feed(text:"\u{1b}[21mD\u{1b}[24mN\u{1b}[4mS")
        #expect(terminal.buffer.lines[0][6].attribute.underlineStyle == .double)
        #expect(!terminal.buffer.lines[0][7].attribute.style.contains(.underline))
        #expect(terminal.buffer.lines[0][8].attribute.underlineStyle == .single)
    }
    @Test func keyboardNegotiationIsBoundedAndIndependentForEachScreen() {
        let (terminal, delegate) = TerminalTestHarness.makeTerminal()
        terminal.feed(text:"\u{1b}[>3u\u{1b}[?u")
        #expect(String(bytes:delegate.sentData.flatMap{$0},encoding:.utf8) == "\u{1b}[?3u")
        terminal.feed(text:"\u{1b}[?1049h")
        #expect(terminal.kittyKeyboardFlags == 0)
        terminal.feed(text:"\u{1b}[>31u\u{1b}[?1049l")
        #expect(terminal.kittyKeyboardFlags == 3)
        terminal.feed(text:"\u{1b}[=4;2u")
        #expect(terminal.kittyKeyboardFlags == 7)
        terminal.feed(text:"\u{1b}[=2;3u")
        #expect(terminal.kittyKeyboardFlags == 5)
        for _ in 0..<50 { terminal.feed(text:"\u{1b}[>1u") }
        #expect(terminal.normalKeyboard.stack.count == 32)
        terminal.feed(text:"\u{1b}[<999999u")
        #expect(terminal.kittyKeyboardFlags == 0)
        terminal.resetFromHost()
        #expect(terminal.alternateKeyboard.flags == 0)
    }
    func event(_ type: NSEvent.EventType = .keyDown,key: UInt16 = 0,chars: String = "a",mods: NSEvent.ModifierFlags = [],repeatKey: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with:type,location:.zero,modifierFlags:mods,timestamp:0,windowNumber:0,context:nil,characters:chars,charactersIgnoringModifiers:chars,isARepeat:repeatKey,keyCode:key)!
    }
    @Test func keyboardEncodesPressRepeatReleaseAndPreservesLegacyText() {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:640,height:320))
        #expect(view.kittyKey(event(mods:.control)) == nil)
        view.feed(text:"\u{1b}[>3u")
        #expect(view.kittyKey(event(mods:.control)) == "\u{1b}[97;5u")
        #expect(view.kittyKey(event(mods:.control,repeatKey:true)) == "\u{1b}[97;5:2u")
        #expect(view.kittyKey(event(.keyUp,mods:.control),release:true) == "\u{1b}[97;5:3u")
        #expect(view.kittyKey(event()) == nil)
        #expect(view.kittyKey(event(key:36,chars:"\r"),release:true) == nil)
        view.feed(text:"\u{1b}[=31u")
        #expect(view.kittyKey(event()) == "\u{1b}[97;1;97u")
        #expect(view.kittyKey(event(.keyUp),release:true) == "\u{1b}[97;1:3u")
        #expect(view.kittyKey(event(key:126,chars:"\u{f700}",mods:.control)) == "\u{1b}[1;5A")
        #expect(view.kittyKey(event(key:99,chars:"\u{f706}")) == "\u{1b}[13~")
        view.isComposing = true
        #expect(view.kittyKey(event()) == nil)
    }
    @Test func tracksCommandOutputExitStatusAndIgnoresAlternateScreenMarkers() {
        let (terminal, _) = TerminalTestHarness.makeTerminal(scrollback:100)
        terminal.feed(text:"\u{1b}]7;file://localhost/tmp\u{7}\u{1b}]133;A\u{7}$ \u{1b}]133;B\u{7}false\r\n\u{1b}]133;C\u{7}output\r\n\u{1b}]133;D;1\u{7}")
        #expect(terminal.shellCommands.count == 1)
        #expect(terminal.shellCommands.last?.command == "false")
        #expect(terminal.shellCommands.last?.exitCode == 1)
        #expect(terminal.lastCommandOutput() == "output\n")
        terminal.feed(text:"\u{1b}[?1049h\u{1b}]133;A\u{7}\u{1b}]133;B\u{7}garbage\u{1b}]133;C\u{7}\u{1b}[?1049l")
        #expect(terminal.shellCommands.count == 1)
        terminal.resetFromHost()
        #expect(terminal.shellCommands.isEmpty)
    }
    private final class CaptureView: LocalProcessTerminalView {
        var sent: [UInt8] = []
        override func send(source: TerminalView,data: ArraySlice<UInt8>) { sent.append(contentsOf:data) }
    }
    @Test func composedTextUsesAssociatedTextAndPasteStaysBracketed() {
        let view = CaptureView(frame:CGRect(x:0,y:0,width:640,height:320))
        view.feed(text:"\u{1b}[>31u\u{1b}[?2004h")
        view.setMarkedText("日",selectedRange:NSRange(location:0,length:1),replacementRange:NSRange(location:NSNotFound,length:0))
        view.insertText("日本",replacementRange:NSRange(location:NSNotFound,length:0))
        #expect(String(bytes:view.sent,encoding:.utf8) == "\u{1b}[0;1;26085:26412u")
        view.sent.removeAll()
        view.insertText("paste\ntext",replacementRange:NSRange(location:0,length:0),isPaste:true)
        #expect(String(bytes:view.sent,encoding:.utf8) == "\u{1b}[200~paste\rtext\u{1b}[201~")
    }
    @Test func styledUnderlinesRemainDistinctInRendererAttributes() {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:640,height:320))
        for style in 1...5 { view.feed(text:"\u{1b}[4:\(style)mX") }
        let info = view.buildAttributedString(row:0,line:view.getTerminal().buffer.lines[0],cols:5)
        let styles = info.segments.flatMap { segment -> [Int] in
            var values: [Int] = []
            segment.attributedString.enumerateAttribute(NSAttributedString.Key("SwiftTermUnderlineStyle"),in:NSRange(location:0,length:segment.attributedString.length)) { value,_,_ in if let value = value as? Int { values.append(value) } }
            return values
        }
        #expect(styles == [1,2,3,4,5])
    }
}
#endif
