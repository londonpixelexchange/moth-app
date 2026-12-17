import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct ParserParameterStorageTests {
    private let esc = "\u{1b}"

    @Test func oversizedProtocolPacketsStayBoundedUntilTermination() {
        let parser = EscapeSequenceParser()
        func feed(_ text: String) { parser.parse(data:Array(text.utf8)[...]) }
        for (selector,limit) in [("72",16384),("5522",16384),("7501",4096)] {
            feed(esc+"]"+selector)
            feed(";"+String(repeating:"A",count:65536))
            feed("tail")
            #expect(parser._osc.count == selector.utf8.count + 2 + limit)
            feed("\u{7}")
        }
        feed(esc+"]"+String(repeating:"0",count:100)+"72;data")
        #expect(parser._osc.isEmpty)
        feed("\u{7}"+esc+"]52;"+String(repeating:"B",count:65536))
        #expect(parser._osc.count == 65539)
    }

    @Test func semicolonGroupsMatchBytewiseParsingAcrossEmptyLongAndColonParameters() {
        let fields = (0..<100).map { $0%7 == 0 ? "" : String($0*11) }
        let bodies = ["38;2;11;22;33",fields.joined(separator:";"),
                      "99;;"+String(repeating:"9",count:80)+";12;", "38;2;11;22;33;4:3;58:2::1:2:3"]
        for body in bodies {
            let bytes = Array((esc+"["+body+"z").utf8)
            func capture(chunk: Int) -> (values:[[Int]],separators:[[UInt8]]) {
                let parser = EscapeSequenceParser()
                var values: [[Int]] = [],separators: [[UInt8]] = []
                parser.csiHandlerFallback = { [weak parser] parameters,_,_ in
                    values.append(parameters);separators.append(parser?._paramSeparators ?? [])
                }
                for offset in stride(from:0,to:bytes.count,by:chunk) { parser.parse(data:bytes[offset..<min(offset+chunk,bytes.count)]) }
                return (values,separators)
            }
            let expected = capture(chunk:1)
            for chunk in [2,3,7,64,65536] {
                let actual = capture(chunk:chunk)
                #expect(actual.values == expected.values && actual.separators == expected.separators)
            }
        }
    }

    @Test func separatorMetadataIsLazyAndPreservesEmptyColonParametersAcrossEverySplit() {
        let bytes = Array("\(esc)[;4:3;38:2::19:29:39;9z".utf8)
        let expected = [0,4,3,38,2,0,19,29,39,9]
        let separators = Array(";:;:::::;".utf8)
        for split in 0...bytes.count {
            let parser = EscapeSequenceParser()
            var captured: [[Int]] = [],metadata: [[UInt8]] = []
            parser.csiHandlerFallback = { [weak parser] parameters,_,_ in
                captured.append(parameters);metadata.append(parser?._paramSeparators ?? [])
            }
            parser.parse(data:bytes[..<split]);parser.parse(data:bytes[split...])
            #expect(captured == [expected])
            #expect(metadata == [separators])
            parser.parse(data:Array("\(esc)[9;19;99;999z".utf8)[...])
            #expect(captured.last == [9,19,99,999])
            #expect(metadata.last?.isEmpty == true)
        }
    }

    @Test func fragmentedMixedSGRStillRendersColonColorsAndUnderlineStyles() {
        let bytes = Array("\(esc)[;4:3;38;2;19;29;39;48:2::49:59:69mX\(esc)[4;39mY".utf8)
        for split in 0...bytes.count {
            let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:6,rows:2)
            _ = delegate
            terminal.feed(buffer:bytes[..<split]);terminal.feed(buffer:bytes[split...])
            let first = terminal.buffer.lines[0][0].attribute,second = terminal.buffer.lines[0][1].attribute
            #expect(first.fg == .trueColor(red:19,green:29,blue:39))
            #expect(first.bg == .trueColor(red:49,green:59,blue:69))
            #expect(first.style.contains(.underline) && first.underlineStyle == .curly)
            #expect(second.style.contains(.underline) && second.underlineStyle == .single)
            #expect(second.fg == .defaultColor)
        }
    }

    @Test func resettingOrCancellingCSILeavesNoStaleSeparatorMetadata() {
        let parser = EscapeSequenceParser()
        var captured: [[Int]] = [],metadata: [[UInt8]] = []
        parser.csiHandlerFallback = { [weak parser] parameters,_,_ in
            captured.append(parameters);metadata.append(parser?._paramSeparators ?? [])
        }
        parser.parse(data:Array("\(esc)[38:2::19".utf8)[...])
        parser.reset()
        #expect(parser._pars == [0] && parser._paramSeparators.isEmpty)
        parser.parse(data:Array("\(esc)[9;99z".utf8)[...])
        for cancel: UInt8 in [0x18,0x1a] {
            parser.parse(data:Array("\(esc)[4:3;38:2:19".utf8)[...])
            parser.parse(data:[cancel][...])
            parser.parse(data:Array("\(esc)[19;29z".utf8)[...])
        }
        #expect(captured == [[9,99],[19,29],[19,29]])
        #expect(metadata.allSatisfy { $0.isEmpty })
    }

    @Test func retainedCustomCSIParametersRemainImmutableWhenStorageIsReused() {
        let parser = EscapeSequenceParser()
        var captured: [[Int]] = []
        parser.csiHandlerFallback = { parameters,_,_ in captured.append(parameters) }
        for value in 1...25 {
            parser.parse(data:Array("\(esc)[\(value);9;99z".utf8)[...])
        }
        #expect(captured == (1...25).map { [$0,9,99] })
        let large = Array(1...300)
        parser.parse(data:Array(("\(esc)["+large.map(String.init).joined(separator:";")+"z").utf8)[...])
        parser.parse(data:Array("\(esc)[9z".utf8)[...])
        #expect(captured[captured.count-2] == large)
        #expect(captured.last == [9])
        #expect(parser._pars.capacity <= 128)
        #expect(parser._paramSeparators.isEmpty)
    }

    @Test func retainedDCSParametersRemainImmutableAfterUnhookAndLaterCommands() {
        let parser = RetainingDCSParser()
        for values in [[19,29,39],[9],[99,199,299]] {
            let header = "\(esc)P"+values.map(String.init).joined(separator:";")+"q"
            for byte in header.utf8 { parser.parse(data:[byte][...]) }
            parser.parse(data:Array("BODY\(esc)\\".utf8)[...])
        }
        parser.parse(data:Array("\(esc)[1;2;3z".utf8)[...])
        #expect(parser.receiver.parameters == [[19,29,39],[9],[99,199,299]])
        #expect(parser.receiver.unhooks == 3)
    }
}

private final class RetainingDCSHandler: DcsHandler {
    var parameters: [[Int]] = []
    var unhooks = 0
    func hook(collect: cstring,parameters: [Int],flag: UInt8) { self.parameters.append(parameters) }
    func put(data: ArraySlice<UInt8>) {}
    func unhook() { unhooks += 1 }
}

private final class RetainingDCSParser: EscapeSequenceParser {
    let receiver = RetainingDCSHandler()
    override func dispatchDcs(collect: cstring,code: UInt8,pars: [Int]) -> DcsHandler? { receiver }
    override func dispatchCsi(code: UInt8,pars: [Int],collect: cstring) {}
}
