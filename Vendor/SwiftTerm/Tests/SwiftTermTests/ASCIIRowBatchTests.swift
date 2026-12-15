import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct ASCIIRowBatchTests {
    @Test func longRowsRespectControlAndUnicodeBoundaries() {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:160,rows:5,scrollback:20)
        let (reference,other) = TerminalTestHarness.makeTerminal(cols:160,rows:5,scrollback:20)
        withExtendedLifetime((sink,other)) {
            let warm = String(repeating:"warm\r\n",count:30)
            fast.feed(text:warm);reference.feed(text:warm)
            for suffix in ["","λ界","\u{1b}[6n","\u{1b}[31mend\u{1b}[m"] {
                let rows = [63,64,65,127,128,129,160,161].map {
                    String(repeating:"A",count:$0)+suffix+"\r\n"
                }
                let bytes = Array(("skip"+rows.joined()).utf8)
                #expect(fast.beginCoalescingOutputCallbacks())
                fast.feed(buffer:bytes[4...])
                fast.endCoalescingOutputCallbacks()
                reference.feed(buffer:bytes[4...])
                compare(fast,reference)
                #expect(sink.sentData == other.sentData)
            }
        }
    }

    @Test func growingHistoryDamageMatchesPrintedRows() {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:40,rows:4,scrollback:96)
        let (reference,other) = TerminalTestHarness.makeTerminal(cols:40,rows:4,scrollback:96)
        withExtendedLifetime((sink,other)) {
            let warm = String(repeating:"warm\r\n",count:6)
            fast.feed(text:warm);reference.feed(text:warm)
            let colored = String(repeating:"\u{1b}[44mcolored row\u{1b}[0m\r\n",count:30)
            for text in ["single\r\n","one\r\ntwo\r\n",colored,"界\r\nλ\r\n","café\r\n界"] {
                fast.clearUpdateRange();reference.clearUpdateRange()
                #expect(fast.beginCoalescingOutputCallbacks())
                fast.feed(text:text)
                fast.endCoalescingOutputCallbacks()
                reference.feed(text:text)
                #expect(fast.getUpdateRange()?.startY == reference.getUpdateRange()?.startY)
                #expect(fast.getUpdateRange()?.endY == reference.getUpdateRange()?.endY)
                let damage = fast.getScrollInvariantUpdateRange()
                let expected = reference.getScrollInvariantUpdateRange()
                #expect(damage?.startY == expected?.startY)
                #expect(damage?.endY == expected?.endY)
            }
        }
    }

    @Test(arguments:[17, 512, 65536])
    func growingHistoryMatchesOrdinaryRowsThroughFirstRotation(chunk: Int) {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:40,rows:4,scrollback:96)
        let (reference,other) = TerminalTestHarness.makeTerminal(cols:40,rows:4,scrollback:96)
        withExtendedLifetime((sink,other)) {
            let plain = String(repeating:"short row\r\n",count:25)
            let rgb = (0..<40).map { "\u{1b}[38;2;\($0);8;9mvalue \($0)\u{1b}[0m\r\n" }.joined()
            let palette = String(repeating:"\u{1b}[44mcolored tail\r\n\u{1b}[m",count:35)
            let query = "\u{1b}[6n"
            let input = Array(("prefix"+plain+query+rgb+query+palette+query+plain+"café 界"+query).utf8)
            for offset in stride(from:6,to:input.count,by:chunk) {
                let part = input[offset..<min(offset+chunk,input.count)]
                #expect(fast.beginCoalescingOutputCallbacks())
                fast.feed(buffer:part)
                fast.endCoalescingOutputCallbacks()
                reference.feed(buffer:part)
                compare(fast,reference)
                #expect(sink.sentData == other.sentData)
                #expect(fast.currentAttribute == reference.currentAttribute)
                #expect(fast.parser.currentState == reference.parser.currentState && fast.parser._pars == reference.parser._pars)
                for row in 0..<fast.buffer.lines.count {
                    #expect(fast.buffer.lines[row].renderRevision == reference.buffer.lines[row].renderRevision)
                }
            }
        }
    }

    @Test func cursorReportsPreserveDecimalBoundaries() {
        let (terminal,sink) = TerminalTestHarness.makeTerminal(cols:1200,rows:10)
        for column in [1,9,10,99,100,101,999,1000,1200] {
            terminal.feed(text:"\u{1b}[10;\(column)H\u{1b}[6n")
            #expect(sink.sentData.last == Array("\u{1b}[10;\(column)R".utf8))
        }
    }

    @Test func cursorReportsKeepOriginAndControlEncoding() {
        let (terminal,sink) = TerminalTestHarness.makeTerminal(cols:160,rows:60)
        terminal.feed(text:"\u{1b}[35;125H\u{1b}[6n")
        #expect(sink.sentData.last == Array("\u{1b}[35;125R".utf8))
        terminal.feed(text:"\u{1b}[5;40r\u{1b}[?6h\u{1b}[10;8H\u{1b}[6n")
        #expect(sink.sentData.last == Array("\u{1b}[10;8R".utf8))
        terminal.cc.send8bit = true
        terminal.feed(text:"\u{1b}[6n")
        #expect(sink.sentData.last == [0x9b]+Array("10;8R".utf8))
    }

    @Test(arguments:[1,7,64,65536]) func paletteCommandsMatchOrdinaryAttributesAndMetadata(chunk: Int) {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:48,rows:4,scrollback:5)
        let (reference,other) = TerminalTestHarness.makeTerminal(cols:48,rows:4,scrollback:5)
        withExtendedLifetime((sink,other)) {
            let warm = String(repeating:"warm\r\n",count:20)
            fast.feed(text:warm);reference.feed(text:warm)
            let codes = Array(30...37)+[39]+Array(40...47)+[49]+Array(90...97)+Array(100...107)
            let commands = codes.map { "\($0)" }+["38;5;0","48;5;1","38;5;196","48;5;255","38;5;999","48;5;1000"]
            let rows = commands.enumerated().map { index,command in
                "\u{1b}[1;3;4m\u{1b}[\(command)mrow \(index) palette\u{1b}[6n\u{1b}[0m\r\n" +
                String(repeating:"\u{1b}[\(command)mplain palette row\r\n\u{1b}[0m",count:30)
            }.joined()
            let bytes = Array((rows+"\u{1b}[2;1H\u{1b}[31mred\u{1b}[K\u{1b}[39m\u{1b}[6n").utf8)
            for offset in stride(from:0,to:bytes.count,by:chunk) {
                let part = bytes[offset..<min(offset+chunk,bytes.count)]
                fast.clearUpdateRange();reference.clearUpdateRange()
                #expect(fast.beginCoalescingOutputCallbacks())
                fast.feed(buffer:part);fast.endCoalescingOutputCallbacks();reference.feed(buffer:part)
                compare(fast,reference)
                #expect(fast.currentAttribute == reference.currentAttribute && sink.sentData == other.sentData)
                #expect(fast.parser._pars == reference.parser._pars && fast.parser._paramSeparators == reference.parser._paramSeparators && fast.parser.currentState == reference.parser.currentState)
                #expect(fast.getUpdateRange()?.startY == reference.getUpdateRange()?.startY && fast.getUpdateRange()?.endY == reference.getUpdateRange()?.endY)
                for row in 0..<fast.buffer.lines.count { #expect(fast.buffer.lines[row].renderRevision == reference.buffer.lines[row].renderRevision) }
            }
        }
    }

    @Test func resetLookaheadStopsAtTheEndOfTheSlice() {
        for sequence in ["\u{1b}[m","\u{1b}[0m","\u{1b}[31m","\u{1b}[0K","\u{1b}[0;m","\u{1b}]m"] {
            let bytes = Array(("skip"+sequence+"x").utf8)
            for end in 5...bytes.count {
                let slice = bytes[4..<end]
                let reset = EscapeSequenceParser.sgrResetEnd(slice,from:4)
                let valid = sequence == "\u{1b}[m" || sequence == "\u{1b}[0m"
                #expect(reset == (valid && end >= bytes.count-1 ? bytes.count-1:nil))
            }
        }
    }

    @Test(arguments:[1,7,64,1024,65536]) func coloredScrollRowsMatchOrdinaryParsing(chunk: Int) {
        for resetAfterLineFeed in [false,true] {
            let (fast,sink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
            let (reference,other) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
            withExtendedLifetime((sink,other)) {
                let warm = String(repeating:"warm\r\n",count:20)
                fast.feed(text:warm);reference.feed(text:warm)
                let rows = (0..<80).map { index in
                    let reset = index.isMultiple(of:2) ? "\u{1b}[0m":"\u{1b}[m"
                    return "\u{1b}[38;2;\(index);33;211m\u{1b}[48;2;\(index);5;6mrow \(index) text" + (resetAfterLineFeed ? "\r\n"+reset:reset+"\r\n")
                }.joined()
                let wrapped = "\u{1b}[38;2;1;2;3m"+String(repeating:"wide",count:20)+"\r\n\u{1b}[0m"
                let bytes = Array(("\u{1b}[1;4;58;2;99;88;77m"+rows+"\u{1b}[6n\u{1b}[31mlegacy\u{1b}[0m\r\n"+wrapped+rows+"\u{1b}[38;2;1;2;3m界e\u{301}\u{1b}[0m\r\n").utf8)
                for offset in stride(from:0,to:bytes.count,by:chunk) {
                    let part = bytes[offset..<min(offset+chunk,bytes.count)]
                    fast.clearUpdateRange();reference.clearUpdateRange()
                    #expect(fast.beginCoalescingOutputCallbacks())
                    fast.feed(buffer:part);fast.endCoalescingOutputCallbacks();reference.feed(buffer:part)
                    compare(fast,reference)
                    #expect(fast.currentAttribute == reference.currentAttribute && sink.sentData == other.sentData)
                    #expect(fast.parser._pars == reference.parser._pars && fast.parser._collect == reference.parser._collect && fast.parser.currentState == reference.parser.currentState)
                    #expect(fast.getUpdateRange()?.startY == reference.getUpdateRange()?.startY && fast.getUpdateRange()?.endY == reference.getUpdateRange()?.endY)
                    for row in 0..<fast.buffer.lines.count { #expect(fast.buffer.lines[row].renderRevision == reference.buffer.lines[row].renderRevision) }
                }
            }
        }
    }

    @Test func compactWordsPreserveAllCellFields() {
        let row = BufferLine(cols:1)
        for code in [Int32.min,-1,0,32,0x10ffff,Int32.max] {
            for width: Int8 in [0,1,2,63,127] {
                for payload: UInt16 in [0,1,4096,65534] {
                    for unused in UInt8.min...UInt8.max {
                        var value = CharData(attribute:CharData.defaultAttr,code:code,size:width)
                        value.payload.code = payload;value.unused = unused
                        row[0] = value
                        let result = row[0]
                        #expect(result.code == code && result.width == width && result.payload.code == payload && result.unused == unused)
                    }
                }
            }
        }
    }

    @Test func bulkASCIIWritesPreserveEveryCellAndSnapshotAtAllAlignments() {
        for column in 0..<16 {
            for length in 0...96 {
                let row = BufferLine(cols:128)
                row.writeASCII(Array(repeating:UInt8(88),count:128)[...],at:0,attribute:CharData.defaultAttr)
                let frozen = row.snapshot()
                let bytes = (0..<length).map { UInt8(32+($0*17+column)%95) }
                row.writeASCII(bytes[...],at:column,attribute:CharData.defaultAttr)
                for index in 0..<128 {
                    let cell = row[index]
                    let expected: Int32 = index >= column && index < column+length ? Int32(bytes[index-column]):88
                    #expect(cell.code == expected && cell.width == 1 && cell.payload.code == 0 && cell.unused == 0)
                    #expect(cell.attribute == CharData.defaultAttr && frozen[index].code == 88)
                }
            }
        }
    }

    @Test(arguments:[false,true]) func fullRowASCIIReplacementKeepsClearSemantics(dense: Bool) {
        let row = BufferLine(cols:32)
        let previous = Attribute(fg:.ansi256(code:3),bg:.ansi256(code:4),style:.bold)
        row.writeASCII(Array("a long preexisting row of text".utf8)[...],at:0,attribute:previous)
        if dense {
            var cell = CharData(attribute:previous,code:88,size:-1)
            cell.payload.code = 123;cell.unused = 173;row[2] = cell
        }
        row.isWrapped = true;row.renderMode = .doubleWidth
        let reference = BufferLine(from:row),frozen = row.snapshot(),old = frozen.getData(),revision = row.renderRevision
        let attribute = Attribute(fg:.trueColor(red:11,green:22,blue:33),bg:.ansi256(code:5),style:.italic)
        let blank = Attribute(fg:.defaultColor,bg:.ansi256(code:6),style:.none)
        let bytes = Array("new".utf8)[...]
        reference.writeASCII(bytes,at:0,attribute:attribute)
        reference.replaceCells(start:bytes.count,end:32,fillData:CharData(attribute:blank))
        row.replaceWithFittingASCII(bytes,attribute:attribute,blank:blank)
        #expect(row.renderRevision == revision+2 && row.isWrapped && row.renderMode == .doubleWidth)
        for index in 0..<32 {
            let actual = row[index],expected = reference[index],saved = frozen[index]
            #expect(actual.code == expected.code && actual.width == expected.width && actual.attribute == expected.attribute &&
                    actual.payload.code == expected.payload.code && actual.unused == expected.unused)
            #expect(saved.code == old[index].code && saved.width == old[index].width && saved.attribute == old[index].attribute &&
                    saved.payload.code == old[index].payload.code && saved.unused == old[index].unused)
        }
    }

    @Test(arguments:[false,true]) func recycledASCIIKeepsClearWriteSemanticsAndSnapshots(dense: Bool) {
        let row = BufferLine(cols:16),reference = BufferLine(cols:16)
        for line in [row,reference] {
            line.writeASCII(Array("old row values".utf8)[...],at:0,attribute:CharData.defaultAttr)
            if dense { line[3] = CharData(attribute:CharData.defaultAttr,code:88,size:-1) }
            line.renderMode = .doubleWidth;line.isWrapped = true
        }
        let frozen = row.snapshot(),old = frozen.getData()
        let attribute = Attribute(fg:.trueColor(red:11,green:22,blue:33),bg:.ansi256(code:4),style:.bold)
        let blank = Attribute(fg:.defaultColor,bg:.ansi256(code:7),style:.none)
        let bytes = Array("fresh".utf8)[...]
        reference.clear(with:blank);reference.writeASCII(bytes,at:0,attribute:attribute)
        row.writeRecycledASCII(bytes,attribute:attribute,blank:blank)
        #expect(row.renderRevision == reference.renderRevision && row.renderMode == reference.renderMode && row.isWrapped == reference.isWrapped)
        #expect(zip(row.getData(),reference.getData()).allSatisfy { $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute })
        #expect(zip(frozen.getData(),old).allSatisfy { $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute })
    }

    @Test(arguments:[1,2,3,7,65536]) func batchedColorsPreserveAttributesMetadataAndRetainedParameters(chunk: Int) {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        let (reference,referenceSink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        withExtendedLifetime((sink,referenceSink)) {
            let esc = "\u{1b}"
            var retained: [[Int]] = [],expectedRetained: [[Int]] = []
            fast.parser.csiHandlerFallback = { values,_,_ in retained.append(values) }
            reference.parser.csiHandlerFallback = { values,_,_ in expectedRetained.append(values) }
            let large = esc+"["+(1...300).map(String.init).joined(separator:";")+"w"
            let commands = [large,esc+"[1;4:3;58:2::7:8:9m",
                            esc+"[38;2;001;299;33mX",esc+"[48;2;11;22;33mY",esc+"[mZ",esc+"[0mA",
                            esc+"[38;2;11;22;33;1mB",esc+"[38:2::1:2:3mC",esc+"[38;2;12345;6;7mD",
                            esc+"[38;2;;8;9mE",esc+"[38;2;000;000;000mF",esc+"[38;2;255;9;10m"]
            let bytes = Array(commands.joined().utf8)
            for offset in stride(from:0,to:bytes.count,by:chunk) {
                let part = bytes[offset..<min(offset+chunk,bytes.count)]
                #expect(fast.beginCoalescingOutputCallbacks())
                fast.feed(buffer:part);fast.endCoalescingOutputCallbacks();reference.feed(buffer:part)
                compare(fast,reference)
                #expect(fast.parser._pars == reference.parser._pars && fast.parser._paramSeparators == reference.parser._paramSeparators)
                #expect(fast.parser.currentState == reference.parser.currentState)
            }
            let edit = Array((esc+"[2;1H"+esc+"[38;2;9;8;7mcolored"+esc+"[K").utf8)
            #expect(fast.beginCoalescingOutputCallbacks())
            fast.feed(buffer:edit[...]);fast.endCoalescingOutputCallbacks();reference.feed(buffer:edit[...])
            compare(fast,reference)
            #expect(fast.parser._pars == reference.parser._pars && fast.parser._paramSeparators == reference.parser._paramSeparators)
            fast.feed(text:"next");reference.feed(text:"next");compare(fast,reference)
            #expect(retained == expectedRetained && retained.first == Array(1...300))
        }
    }

    @Test(arguments:[1,7,1024,65536]) func coloredPrefixRepaintsMatchEveryObservableState(chunk: Int) {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        let (reference,referenceSink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        withExtendedLifetime((sink,referenceSink)) {
            let esc = "\u{1b}"
            for terminal in [fast,reference] {
                for row in 0..<4 {
                    terminal.buffer.lines[row].writeASCII(Array(repeating:UInt8(88),count:30)[...],at:0,attribute:CharData.defaultAttr)
                    terminal.buffer.lines[row].isWrapped = true
                }
                terminal.buffer.lines[0].resize(cols:40,fillData:CharData(attribute:CharData.defaultAttr,code:90,size:1))
                var cell = CharData(attribute:CharData.defaultAttr,code:88,size:-1)
                cell.payload.code = 123;cell.unused = 173;terminal.buffer.lines[2][8] = cell
            }
            let frozen = fast.buffer.lines[0].snapshot(),saved = frozen.getData()
            func frames(_ count: Int,shorten: Bool = false) -> String {
                (0..<count).map { frame in
                    esc+"[H"+(0..<4).map { row in
                        let length = shorten ? 8+(frame+row)%16:24
                        return esc+"[\(row+1);\(frame%7 == 0 ? 0:1)H"+esc+"[38;2;\(frame);\(row*20);80m"
                            + esc+"[48;2;1;2;\(frame)m"+String(repeating:String(UnicodeScalar(65+row)!),count:length)
                    }.joined()
                }.joined()
            }
            let payload = esc+"[1;4:3;58:2::9:8:7m"+frames(40)+esc+"[6n"+frames(30,shorten:true)
                + "\u{301}"+esc+"[6n"+esc+"[3;1H"+esc+"#6"+frames(20)
                + esc+"[4h"+frames(10)+esc+"[4l"+esc+"[0m"+frames(20)+esc+"[6n"
            let bytes = Array(payload.utf8)
            for offset in stride(from:0,to:bytes.count,by:chunk) {
                let part = bytes[offset..<min(offset+chunk,bytes.count)]
                fast.clearUpdateRange();reference.clearUpdateRange()
                #expect(fast.beginCoalescingOutputCallbacks())
                fast.feed(buffer:part);fast.endCoalescingOutputCallbacks();reference.feed(buffer:part)
                compare(fast,reference)
                for row in 0..<4 { #expect(fast.buffer.lines[row].renderRevision == reference.buffer.lines[row].renderRevision) }
                #expect(fast.getUpdateRange()?.startY == reference.getUpdateRange()?.startY)
                #expect(fast.getUpdateRange()?.endY == reference.getUpdateRange()?.endY)
                #expect(fast.parser._pars == reference.parser._pars && fast.parser._paramSeparators == reference.parser._paramSeparators)
                #expect(fast.parser.currentState == reference.parser.currentState && sink.sentData == referenceSink.sentData)
            }
            fast.feed(text:"tail");reference.feed(text:"tail");compare(fast,reference)
            for index in saved.indices {
                let actual = frozen[index],old = saved[index]
                #expect(actual.code == old.code && actual.width == old.width && actual.attribute == old.attribute &&
                        actual.payload.code == old.payload.code && actual.unused == old.unused)
            }
        }
    }

    @Test func coloredPrefixCoalescingConsumesRepeatedRepaintPasses() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        withExtendedLifetime(delegate) {
            let first = "\u{1b}[1;1H\u{1b}[38;2;1;2;3mfirst"
            let text = first+(0..<100).map { "\u{1b}[H\u{1b}[\($0%4+1);1H\u{1b}[38;2;\($0);2;3mvalue \($0)" }.joined()
            let bytes = Array(text.utf8),revision = terminal.buffer.lines[0].renderRevision
            let result = terminal.buffer.coalesceColoredPositionedPrefixes(bytes[...],from:6,firstRow:0,
                            attribute:CharData.defaultAttr,lastCSI:FastCSI(end:6,kind:72,first:1,second:1,third:0),columns:32)
            #expect(result?.end == bytes.count && result?.first == 0 && result?.last == 3)
            #expect(terminal.buffer.lines[0].renderRevision == revision+26)
            #expect(terminal.buffer.x == 8 && terminal.buffer.y == 3)
        }
    }

    @Test(arguments:[1,7,1024,65536]) func repeatedPositionedRowsMatchEveryObservableState(chunk: Int) {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        let (reference,referenceSink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        withExtendedLifetime((sink,referenceSink)) {
            let esc = "\u{1b}"
            for terminal in [fast,reference] {
                terminal.buffer.lines[0].writeASCII(Array("old".utf8)[...],at:0,attribute:CharData.defaultAttr)
                terminal.buffer.lines[0].isWrapped = true
                var cell = CharData(attribute:CharData.defaultAttr,code:88,size:-1)
                cell.payload.code = 123;cell.unused = 173;terminal.buffer.lines[1][8] = cell
            }
            let frozen = fast.buffer.lines[0].snapshot(),saved = frozen.getData()
            func rows(_ count: Int) -> String {
                (0..<count).map { esc+"[\($0%4+1);\($0%7 == 0 ? 0:1)Hvalue \($0)"+esc+($0%2 == 0 ? "[K":"[0K") }.joined()
            }
            let payload = rows(100)+esc+"[6n"+esc+"[38;2;11;22;33m"+rows(100)
                + "\u{301}"+esc+"[6n"+esc+"[3;1H"+esc+"#6"+rows(60)
                + esc+"[4h"+rows(40)+esc+"[4l"+esc+"[6n"
            let bytes = Array(payload.utf8)
            for offset in stride(from:0,to:bytes.count,by:chunk) {
                let part = bytes[offset..<min(offset+chunk,bytes.count)]
                fast.clearUpdateRange();reference.clearUpdateRange()
                #expect(fast.beginCoalescingOutputCallbacks())
                fast.feed(buffer:part);fast.endCoalescingOutputCallbacks();reference.feed(buffer:part)
                compare(fast,reference)
                for row in 0..<4 { #expect(fast.buffer.lines[row].renderRevision == reference.buffer.lines[row].renderRevision) }
                #expect(fast.getUpdateRange()?.startY == reference.getUpdateRange()?.startY)
                #expect(fast.getUpdateRange()?.endY == reference.getUpdateRange()?.endY)
                #expect(fast.parser._pars == reference.parser._pars && fast.parser._paramSeparators == reference.parser._paramSeparators)
                #expect(sink.sentData == referenceSink.sentData)
            }
            for index in saved.indices {
                let actual = frozen[index],old = saved[index]
                #expect(actual.code == old.code && actual.width == old.width && actual.attribute == old.attribute &&
                        actual.payload.code == old.payload.code && actual.unused == old.unused)
            }
        }
    }

    @Test func positionedRowCoalescingConsumesTheWholeEligibleRun() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        withExtendedLifetime(delegate) {
            let first = "\u{1b}[1;1Hfirst\u{1b}[K"
            let text = first+(0..<100).map { "\u{1b}[\($0%4+1);1Hvalue \($0)\u{1b}[K" }.joined()
            let bytes = Array(text.utf8)
            let initialRevisions = (0..<4).map { terminal.buffer.lines[$0].renderRevision }
            let result = terminal.buffer.coalescePositionedASCIIRows(bytes[...],firstStart:6,firstTextEnd:11,
                            firstEnd:first.utf8.count,firstRow:0,attribute:CharData.defaultAttr,eraseAttribute:CharData.defaultAttr,columns:32)
            #expect(result?.end == bytes.count && result?.first == 0 && result?.last == 3)
            #expect(terminal.buffer.lines[0].renderRevision == initialRevisions[0]+52)
            #expect(terminal.buffer.lines[1].renderRevision == initialRevisions[1]+50)
            #expect(terminal.buffer.x == 8 && terminal.buffer.y == 3)
        }
    }

    @Test(arguments:[1,2,7,65536]) func positionedClearPreservesCursorDamageAndGraphemeAnchor(chunk: Int) {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        let (reference,referenceSink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        withExtendedLifetime((sink,referenceSink)) {
            let esc = "\u{1b}"
            fast.feed(text:esc+"[4;8Hseed");reference.feed(text:esc+"[4;8Hseed")
            let frozen = fast.buffer.lines[0].snapshot(),old = frozen.getData()
            for text in [esc+"[2;3Hshort"+esc+"[K",esc+"[4;5Hnext"+esc+"[0K",
                         esc+"[38;2;11;22;33m"+esc+"[1;2Hcolor"+esc+"[K",
                         esc+"[3;2Hplain"+esc+"[K\u{301}",esc+"[6n"] {
                let bytes = Array(text.utf8)
                for offset in stride(from:0,to:bytes.count,by:chunk) {
                    let part = bytes[offset..<min(offset+chunk,bytes.count)]
                    fast.clearUpdateRange();reference.clearUpdateRange()
                    #expect(fast.beginCoalescingOutputCallbacks())
                    fast.feed(buffer:part);fast.endCoalescingOutputCallbacks();reference.feed(buffer:part)
                    compare(fast,reference)
                    #expect(fast.getUpdateRange()?.startY == reference.getUpdateRange()?.startY)
                    #expect(fast.getUpdateRange()?.endY == reference.getUpdateRange()?.endY)
                    #expect(fast.parser._pars == reference.parser._pars && fast.parser._paramSeparators == reference.parser._paramSeparators)
                    #expect(sink.sentData == referenceSink.sentData)
                }
            }
            for index in old.indices {
                let actual = frozen[index],expected = old[index]
                #expect(actual.code == expected.code && actual.width == expected.width && actual.attribute == expected.attribute &&
                        actual.payload.code == expected.payload.code && actual.unused == expected.unused)
            }
        }
    }

    @Test(arguments:[1,2,7,65536]) func fittingTextAndEraseMatchesSeparateCommands(chunk: Int) {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        let (reference,referenceSink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        withExtendedLifetime((sink,referenceSink)) {
            let warm = String(repeating:"warm\r\n",count:20)
            fast.feed(text:warm);reference.feed(text:warm)
            let frozen = fast.buffer.lines[fast.buffer.yBase].snapshot(),frozenText = frozen.translateToString()
            let esc = "\u{1b}"
            let payload = esc+"[1;1Habcdefghijk"+esc+"[K"+esc+"[1;4H"+esc+"[31;44mshort"+esc+"[0K"
                + esc+"[2;1H"+String(repeating:"x",count:32)+esc+"[K"
                + esc+"[4h"+esc+"[2;1Hinsert"+esc+"[K"+esc+"[4l"
                + esc+"[3;1H"+esc+"#6double"+esc+"[K"+esc+"#5"
                + esc+"(0qqq"+esc+"[K"+esc+"(B"
                + esc+"[?69h"+esc+"[2;20s"+esc+"[4;2Hmargin"+esc+"[K"+esc+"[?69l"
                + esc+"[99;99Hbounded"+esc+"[K"+esc+"[;Hdefault"+esc+"[0K"
                + esc+"[2;4r"+esc+"[?6h"+esc+"[1;2Horigin"+esc+"[K"+esc+"[?6l"+esc+"[r"
                + esc+"[1;1H界 e\u{301} 🦋"+esc+"[K"+esc+"[1;4Hplain"+esc+"[K"+esc+"[6n"
            let bytes = Array(payload.utf8)
            for offset in stride(from:0,to:bytes.count,by:chunk) {
                let part = bytes[offset..<min(offset+chunk,bytes.count)]
                fast.clearUpdateRange();reference.clearUpdateRange()
                #expect(fast.beginCoalescingOutputCallbacks())
                fast.feed(buffer:part);fast.endCoalescingOutputCallbacks();reference.feed(buffer:part)
                compare(fast,reference)
                #expect(fast.getUpdateRange()?.startY == reference.getUpdateRange()?.startY)
                #expect(fast.getUpdateRange()?.endY == reference.getUpdateRange()?.endY)
                #expect(fast.parser._pars == reference.parser._pars && fast.parser._paramSeparators == reference.parser._paramSeparators)
                #expect(sink.sentData == referenceSink.sentData)
            }
            #expect(frozen.translateToString() == frozenText)
        }
    }

    @Test(arguments:[1,2,7,65536]) func completeCursorCommandsPreserveStateAndDamage(chunk: Int) {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        let (reference,referenceSink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        withExtendedLifetime((sink,referenceSink)) {
            let esc = "\u{1b}"
            let commands = ["0;0H","001;002H","4;31H","999;999H","1000;1000H",
                            ";H","2H","2:3H","?2;3H","2;3;4H"]
            let modes = ["",esc+"[2;4r"+esc+"[?6h",esc+"[?69h"+esc+"[2;20s",esc+"#6"]
            for mode in modes {
                let text = mode+commands.map { esc+"["+$0+"X" }.joined()+esc+"[?6l"+esc+"[?69l"+esc+"#5"+esc+"[6n"
                let bytes = Array(text.utf8)
                for offset in stride(from:0,to:bytes.count,by:chunk) {
                    let part = bytes[offset..<min(offset+chunk,bytes.count)]
                    fast.clearUpdateRange();reference.clearUpdateRange()
                    #expect(fast.beginCoalescingOutputCallbacks())
                    fast.feed(buffer:part);fast.endCoalescingOutputCallbacks();reference.feed(buffer:part)
                    compare(fast,reference)
                    #expect(fast.getUpdateRange()?.startY == reference.getUpdateRange()?.startY)
                    #expect(fast.getUpdateRange()?.endY == reference.getUpdateRange()?.endY)
                    #expect(fast.parser._pars == reference.parser._pars && fast.parser._paramSeparators == reference.parser._paramSeparators)
                    #expect(sink.sentData == referenceSink.sentData)
                }
            }
        }
    }

    @Test(arguments:[7,65536]) func colorRowContextInvalidatesAcrossTerminalCommands(chunk: Int) {
        let esc = "\u{1b}"
        let modes = [esc+"[2;3H",esc+"#6",esc+"(0",esc+"[4h",
                     esc+"[2;3r"+esc+"[?6h",esc+"[?1049h",esc+"]0;row context test\u{7}"]
        for mode in modes {
            let (fast,sink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
            let (reference,referenceSink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
            withExtendedLifetime((sink,referenceSink)) {
                let warm = String(repeating:"warm\r\n",count:20)
                fast.feed(text:warm);reference.feed(text:warm)
                let rows = String(repeating:esc+"[38;2;11;22;33mcolored row\r\n"+esc+"[0m",count:8)
                let reset = esc+"[?1049l"+esc+"[?6l"+esc+"[r"+esc+"[4l"+esc+"(B"+esc+"#5"
                let bytes = Array((rows+mode+rows+reset+rows+esc+"[6n").utf8)
                for offset in stride(from:0,to:bytes.count,by:chunk) {
                    let part = bytes[offset..<min(offset+chunk,bytes.count)]
                    #expect(fast.beginCoalescingOutputCallbacks())
                    fast.feed(buffer:part);fast.endCoalescingOutputCallbacks();reference.feed(buffer:part)
                    compare(fast,reference)
                    #expect(sink.sentData == referenceSink.sentData)
                }
            }
        }
    }

    @Test func asciiScannerStopsAtEveryByteAndBoundary() {
        for value in UInt8.min...UInt8.max {
            for position in 0..<24 {
                var data = Array(repeating:UInt8(65),count:32)
                data[position] = value
                let expected = value >= 32 && value < 127 ? data.count : position
                #expect(data.withUnsafeBufferPointer { EscapeSequenceParser.printableASCIIEnd($0,from:0) } == expected)
            }
        }
        for count in 0..<40 {
            let data = Array(repeating:UInt8(126),count:count)
            for start in 0...count {
                #expect(data.withUnsafeBufferPointer { EscapeSequenceParser.printableASCIIEnd($0,from:start) } == count)
            }
        }
    }

    @Test(arguments:[false,true]) func ordinaryUnicodeRowsUseBatchWithoutChangingFrozenHistory(alternate: Bool) {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        let (reference,referenceSink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        reference.ordinaryUnicodeRunsEnabled = false
        withExtendedLifetime((sink,referenceSink)) {
            if alternate {
                fast.setAlternateScreenScrollback(true);reference.setAlternateScreenScrollback(true)
                fast.feed(text:"\u{1b}[?1049h");reference.feed(text:"\u{1b}[?1049h")
            }
            let warm = String(repeating:"warm\r\n",count:20)
            fast.feed(text:warm);reference.feed(text:warm)
            let frozen = fast.buffer.lines[0].snapshot(),expected = frozen.getData()
            let bytes = Array(String(repeating:"λ界 café → 🦋\r\n",count:20).utf8)
            #expect(fast.beginCoalescingOutputCallbacks())
            #expect(fast.consumeOrdinaryRows(bytes[...],from:0) == bytes.count)
            fast.endCoalescingOutputCallbacks();reference.feed(byteArray:bytes)
            compare(fast,reference)
            #expect(zip(frozen.getData(),expected).allSatisfy { $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute })
        }
    }

    @Test(arguments:[1,2,7,65536]) func unicodeFallbacksMatchScalarPath(chunk: Int) {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        let (reference,referenceSink) = TerminalTestHarness.makeTerminal(cols:32,rows:4,scrollback:5)
        reference.ordinaryUnicodeRunsEnabled = false
        withExtendedLifetime((sink,referenceSink)) {
            let bytes = Array((String(repeating:"warm\r\n",count:20)
                + String(repeating:"λ界 café → 🦋\r\n日本語 abc\r\n",count:20)
                + "\u{1b}[31m界 e\u{301} 👩‍💻 ❤️ ☀︎\r\n"
                + String(repeating:"界",count:20)+"\r\n\u{1b}#6double λ\r\n\u{1b}#5\u{1b}[6n").utf8)
            for offset in stride(from:0,to:bytes.count,by:chunk) {
                let part = bytes[offset..<min(offset+chunk,bytes.count)]
                #expect(fast.beginCoalescingOutputCallbacks())
                fast.feed(buffer:part);fast.endCoalescingOutputCallbacks();reference.feed(buffer:part)
                compare(fast,reference)
                #expect(sink.sentData == referenceSink.sentData)
            }
        }
    }

    func compare(_ actual: Terminal,_ expected: Terminal) {
        let a = actual.buffer,b = expected.buffer
        #expect(a.x == b.x && a.y == b.y && a.yBase == b.yBase && a.yDisp == b.yDisp)
        #expect(a.linesTop == b.linesTop && a.lines.count == b.lines.count)
        #expect(a.lastBufferStorage == b.lastBufferStorage)
        #expect(actual.exportPlainText() == expected.exportPlainText())
        for row in 0..<a.lines.count {
            #expect(a.lines[row].isWrapped == b.lines[row].isWrapped)
            let left = a.lines[row].getData(),right = b.lines[row].getData()
            #expect(zip(left,right).allSatisfy { $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute && $0.payload.code == $1.payload.code && $0.unused == $1.unused })
        }
    }

    @Test(arguments:[1,2,7,65536]) func rowsMatchOrdinaryParsingAcrossChunkBoundaries(chunk: Int) {
        let (fast,fastSink) = TerminalTestHarness.makeTerminal(cols:12,rows:4,scrollback:5)
        let (reference,referenceSink) = TerminalTestHarness.makeTerminal(cols:12,rows:4,scrollback:5)
        withExtendedLifetime((fastSink,referenceSink)) {
            let payload = String(repeating:"warm\r\n",count:20)+String(repeating:"abcdefghijkl\r\nshort\r\n",count:20)
                + "\u{1b}[31;44mcoloured\r\nnext\r\n\u{1b}[0m界x\r\n"
                + "a longer line that wraps\r\n\r\nlast\r\n\u{301}\u{1b}[6n"
            let bytes = Array(payload.utf8)
            for offset in stride(from:0,to:bytes.count,by:chunk) {
                let part = bytes[offset..<min(offset+chunk,bytes.count)]
                #expect(fast.beginCoalescingOutputCallbacks())
                fast.feed(buffer:part);fast.endCoalescingOutputCallbacks()
                reference.feed(buffer:part)
                compare(fast,reference)
                #expect(fastSink.sentData == referenceSink.sentData)
            }
        }
    }

    @Test func steadyHistoryRowsUseBatchAndPreserveFrozenRows() {
        let (fast,sink) = TerminalTestHarness.makeTerminal(cols:12,rows:4,scrollback:5)
        let (reference,referenceSink) = TerminalTestHarness.makeTerminal(cols:12,rows:4,scrollback:5)
        withExtendedLifetime((sink,referenceSink)) {
            let warm = String(repeating:"warm\r\n",count:20)
            fast.feed(text:warm);reference.feed(text:warm)
            fast.buffer.lines[0].renderMode = .doubleWidth;reference.buffer.lines[0].renderMode = .doubleWidth
            let frozen = fast.buffer.lines[0].snapshot(),text = frozen.translateToString()
            let bytes = Array("one\r\ntwo\r\nthree\r\n".utf8)
            #expect(fast.beginCoalescingOutputCallbacks())
            #expect(fast.consumeASCIIRows(bytes[...],from:0) == bytes.count)
            fast.endCoalescingOutputCallbacks();reference.feed(byteArray:bytes)
            compare(fast,reference)
            #expect(frozen.translateToString() == text)
        }
    }
}
