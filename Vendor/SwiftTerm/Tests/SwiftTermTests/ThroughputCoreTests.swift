import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct ThroughputCoreTests {
    @Test func richHistoryPreservesBlankStyleAcrossEdits() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:128,rows:3)
        withExtendedLifetime(delegate) {
            terminal.feed(text:"\u{1b}[32m✓\u{1b}[0m 日本語 🦋 \u{1b}[44m\u{1b}[K")
            let row = terminal.buffer.lines[0], original = row.getData()
            let length = row.getTrimmedLength()
            row.compactForHistory()
            let reader = row.cellReader(), snapshot = row.snapshot()
            #expect(row.getTrimmedLength() == length)
            let expanded = row.getData()
            for column in original.indices {
                for cell in [row[column], reader[column], expanded[column]] {
                    #expect(cell.code == original[column].code && cell.attribute == original[column].attribute)
                    #expect(cell.width == original[column].width && row.getWidth(index:column) == Int(cell.width))
                }
            }
            row[127] = original[0]
            #expect(row[127].code == original[0].code && snapshot[127].code == 0)
            #expect(reader[127].attribute == original[127].attribute)
        }
    }

    @Test(arguments:[7,19,80])
    func cachedCompositionsMatchBytewiseReaderAcrossWraps(columns: Int) {
        let sample = "界e\u{301} 👩🏽‍💻 e\u{301} 👩‍💻 ❤️ x\u{301}\u{327}\r\n"
        checkBytewise(String(repeating:sample,count:30), columns:columns, scrollback:12)
    }

    @Test(arguments:[0, 1, 13])
    func consecutiveMixedRowsMatchIndependentDecoding(scrollback: Int) {
        let rows = (0..<80).map { i -> String in
            switch i % 20 {
            case 10: return "000000 a\u{301} repeated accent\r\n"
            case 11: return "000000 e\u{301} repeated accent\r\n"
            case 12: return "00000\t λ界 café 🦋 event received\r\n"
            case 13: return "000000 λ界 café 🦋 event rejected\r\n"
            case 14...17: return "日本語 🦋 もう一度\r\n"
            default: return "\(100000+i) λ界 café 🦋 event received\r\n"
            }
        }.joined()
        checkBytewise("\u{1b}[34;42m"+rows, columns:48, scrollback:scrollback)
    }

    private func checkBytewise(_ text: String, columns: Int, scrollback: Int) {
        let (fast,fd) = TerminalTestHarness.makeTerminal(cols:columns,rows:4,scrollback:scrollback)
        let (slow,sd) = TerminalTestHarness.makeTerminal(cols:columns,rows:4,scrollback:scrollback)
        withExtendedLifetime((fd,sd)) {
            slow.ordinaryUnicodeRunsEnabled = false
            let bytes = Array(text.utf8)
            for part in [bytes[...],bytes.dropLast(3),bytes.suffix(3)] {
                #expect(fast.beginCoalescingOutputCallbacks())
                fast.feed(buffer:part)
                fast.endCoalescingOutputCallbacks()
                for byte in part { slow.feed(buffer:[byte][...]) }
                #expect(fast.buffer.linesTop == slow.buffer.linesTop)
                #expect(fast.buffer.lastBufferStorage == slow.buffer.lastBufferStorage)
                #expect(fast.buffer.x == slow.buffer.x && fast.buffer.y == slow.buffer.y)
                #expect(fast.buffer.lines.count == slow.buffer.lines.count)
                for row in 0..<min(fast.buffer.lines.count,slow.buffer.lines.count) {
                    let a = fast.buffer.lines[row], b = slow.buffer.lines[row]
                    #expect(a.isWrapped == b.isWrapped)
                    for col in 0..<columns {
                        let x = a[col], y = b[col]
                        #expect(fast.getCharacter(for:x).unicodeScalars.elementsEqual(slow.getCharacter(for:y).unicodeScalars))
                        #expect(x.width == y.width && x.attribute == y.attribute)
                    }
                }
            }
        }
    }

    @Test func shortRowsGrowAcrossWideCharactersAndRetainedSnapshots() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:160,rows:3)
        withExtendedLifetime(delegate) {
            terminal.feed(text:String(repeating:"x",count:31))
            let line = terminal.buffer.lines[0], ascii = line.snapshot()
            terminal.feed(text:"界"+String(repeating:"é",count:30)+"語")
            let mixed = line.snapshot()
            terminal.feed(text:String(repeating:"a",count:62)+"🦋end")
            #expect(ascii[30].code == 120 && ascii[31].code == 0)
            #expect(mixed[31].width == 2 && mixed[32].width == 0)
            #expect(mixed[63].width == 2 && mixed[64].width == 0 && mixed[65].code == 0)
            #expect(line[127].width == 2 && line[128].width == 0 && line[131].code == 100)
            #expect(line[159].code == 0 && terminal.buffer.x == 132)
        }
    }

    @Test func repeatedCompositionsKeepCellStyleWidthAndExactScalars() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:40,rows:3)
        withExtendedLifetime(delegate) {
            // These bases collide in the composition table. Include repeated
            // hits, multi-step joins and different attributes on each pass.
            let samples = [("e\u{301}",1),("e\u{301}",1),("%\u{301}",1),("e\u{301}",1),
                           ("👩🏽‍💻",2),("👩🏽‍💻",2),("❤️",2),("❤️",2)]
            var column = 0
            for (index,sample) in samples.enumerated() {
                let (text,width) = sample
                terminal.feed(text:"\u{1b}[\(30+index)m")
                for byte in text.utf8 { terminal.feed(buffer:[byte][...]) }
                let cell = terminal.buffer.lines[0][column]
                let scalars = terminal.getCharacter(for:cell).unicodeScalars
                #expect(scalars.elementsEqual(text.unicodeScalars))
                #expect(cell.attribute.fg == .ansi256(code:UInt8(index)))
                #expect(Int(cell.width) == width)
                column += width
                #expect(terminal.buffer.x == column)
            }
            terminal.feed(text:"\u{1b}[2;40H❤️")
            #expect(terminal.buffer.lines[1][39].width == 1)
            #expect(terminal.buffer.x == 40)
        }
    }

    @Test func rowClearingRetainsSnapshotsAndResetsCellMetadata() {
        let row = BufferLine(cols:8)
        var cell = CharData(attribute:Attribute(fg:.trueColor(red:12,green:34,blue:56),bg:.ansi256(code:3),style:.bold),code:65,size:2)
        cell.setPayload(atom:TinyAtom.lookup(value:"https://example.test")!)
        row[0] = cell;row.isWrapped = true;row.renderMode = .doubleWidth
        let frozen = row.snapshot(),revision = row.renderRevision
        let erased = Attribute(fg:.defaultColor,bg:.trueColor(red:67,green:89,blue:10),style:.none)
        row.clear(with:erased)
        #expect(row.renderRevision > revision)
        #expect(row.count == 8 && !row.isWrapped && row.renderMode == .single)
        for column in 0..<row.count {
            #expect(row[column].code == 0 && row[column].width == 1)
            #expect(row[column].attribute == erased && !row[column].hasPayload)
        }
        #expect(frozen[0].code == 65 && frozen[0].width == 2 && frozen[0].hasPayload)
        #expect(frozen.isWrapped && frozen.renderMode == .doubleWidth)
    }

    @Test(arguments:[false,true])
    func recycledRowsPreserveEraseBackgroundAndWrappedStatus(alternate: Bool) {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:8,rows:3,scrollback:4)
        _ = delegate
        if alternate { terminal.feed(text:"\u{1b}[?1049h") }
        terminal.feed(text:String(repeating:"old\r\n",count:20))
        terminal.feed(text:"\u{1b}[48;2;17;91;163m\r\n")
        let bottom = terminal.buffer.lines[terminal.buffer.yBase+2]
        for column in 0..<8 {
            #expect(bottom[column].code == 0)
            #expect(bottom[column].attribute.bg == .trueColor(red:17,green:91,blue:163))
        }
        terminal.feed(text:String(repeating:"x",count:10))
        let wrapped = terminal.buffer.lines[terminal.buffer.yBase+2]
        #expect(wrapped.isWrapped)
        terminal.feed(text:"\r\n")
        #expect(!terminal.buffer.lines[terminal.buffer.yBase+2].isWrapped)
    }

    @Test(arguments:["¢€界🦋𐐷", "cafe\u{301} 👩🏽‍💻 ❤️ ☀︎", "👩‍👩‍👧‍👦 a\u{301}\u{327}"])
    func unicodeScalarFastPathMatchesEveryByteFragmentation(text: String) {
        let (whole,wd) = TerminalTestHarness.makeTerminal(cols:80,rows:3)
        let (split,sd) = TerminalTestHarness.makeTerminal(cols:80,rows:3)
        _ = (wd,sd)
        whole.feed(text:text)
        for byte in text.utf8 { split.feed(buffer:[byte][...]) }
        #expect(whole.exportPlainText() == split.exportPlainText())
        #expect(whole.buffer.x == split.buffer.x)
        for column in 0..<80 {
            let a = whole.buffer.lines[0][column],b = split.buffer.lines[0][column]
            #expect(whole.getCharacter(for:a) == split.getCharacter(for:b))
            #expect(a.width == b.width && a.attribute == b.attribute)
        }
        #expect(TerminalTestHarness.lineText(buffer:whole.buffer,terminal:whole,row:0)?.hasPrefix(text) == true)
    }

    @Test func nonBMPSingleScalarsDoNotNeedGraphemeMapEntries() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:12,rows:3)
        _ = delegate
        terminal.feed(text:"🦋𐐷")
        let butterfly = terminal.buffer.lines[0][0]
        #expect(butterfly.code == 0x1F98B && butterfly.isSimpleRune)
        #expect(terminal.getCharacter(for:butterfly) == "🦋")
        let deseret = terminal.buffer.lines[0][2]
        #expect(deseret.code == 0x10437 && deseret.isSimpleRune)
        #expect(terminal.getCharacter(for:deseret) == "𐐷")
    }

    @Test(arguments:[[UInt8](arrayLiteral:0xE0,0x80,0x80),[0xED,0xA0,0x80],[0xF4,0x90,0x80,0x80],[0xE2,0x41,0x42]])
    func malformedUTF8KeepsEstablishedFirstByteFallback(bytes: [UInt8]) {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:12,rows:3)
        _ = delegate
        terminal.feed(buffer:bytes[...]);terminal.feed(text:"!")
        let expected = String(UnicodeScalar(bytes[0]))+"!"
        #expect(TerminalTestHarness.lineText(buffer:terminal.buffer,terminal:terminal,row:0) == expected)
    }
    @Test func explicitUSCharsetMatchesDefaultAndScalarInsertion() {
        let (us,ud) = TerminalTestHarness.makeTerminal(cols:24,rows:4,scrollback:8)
        let (plain,pd) = TerminalTestHarness.makeTerminal(cols:24,rows:4,scrollback:8)
        let (scalar,sd) = TerminalTestHarness.makeTerminal(cols:24,rows:4,scrollback:8)
        _ = (ud,pd,sd)
        us.feed(text:"\u{1b}(B");scalar.feed(text:"\u{1b}(A")
        let bytes = Array((0..<35).map { "\u{1b}[38;2;\($0);49;99mrow \($0) abcdef 界e\u{301}🦋\r\n" }.joined().utf8)
        for byte in bytes {
            us.feed(buffer:[byte][...]);plain.feed(buffer:[byte][...]);scalar.feed(buffer:[byte][...])
        }
        #expect(us.exportPlainText() == plain.exportPlainText())
        #expect(us.exportPlainText() == scalar.exportPlainText())
        for row in 0..<us.buffer.lines.count {
            for col in 0..<us.cols {
                let a = us.buffer.lines[row][col],b = plain.buffer.lines[row][col],c = scalar.buffer.lines[row][col]
                #expect(a.attribute == b.attribute && a.attribute == c.attribute)
                #expect(a.width == b.width && a.width == c.width)
            }
        }
    }

    @Test func normalizingEmptyCharsetsPreservesRealDECAndShiftMappings() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:24,rows:4)
        _ = delegate
        terminal.feed(text:"\u{1b}(A#\u{1b}(B#\u{1b}(0q\u{1b}(B#\u{1b})A\u{e}#\u{f}#")
        #expect(TerminalTestHarness.lineText(buffer:terminal.buffer,terminal:terminal,row:0) == "£#─#£#")
    }

    @Test func colonAndSemicolonSGRRemainCorrectAcrossFragmentsAndCancellation() {
        let (whole,wd) = TerminalTestHarness.makeTerminal(cols:24,rows:4)
        let (split,sd) = TerminalTestHarness.makeTerminal(cols:24,rows:4)
        _ = (wd,sd)
        let transcript = "\u{1b}[38;2;19;49;174;48;5;200;4;3mA" +
            "\u{1b}[4:3;58:2::255:10:20mB" +
            "\u{1b}[4;38:2::21:42:84;48;2;8;9;10mC" +
            "\u{1b}[0mD\u{1b}["+String(repeating:"9",count:1000)+"m" +
            "\u{1b}[38:2::255\u{18}\u{1b}[0;4;38;2;10;20;30mE"
        whole.feed(text:transcript)
        for byte in transcript.utf8 { split.feed(buffer:[byte][...]) }
        #expect(whole.exportPlainText() == split.exportPlainText())
        for col in 0..<5 { #expect(whole.buffer.lines[0][col].attribute == split.buffer.lines[0][col].attribute) }
        let a = whole.buffer.lines[0][0].attribute,b = whole.buffer.lines[0][1].attribute
        let c = whole.buffer.lines[0][2].attribute,d = whole.buffer.lines[0][3].attribute,e = whole.buffer.lines[0][4].attribute
        #expect(a.fg == .trueColor(red:19,green:49,blue:174) && a.bg == .ansi256(code:200))
        #expect(a.style.contains(.italic) && a.style.contains(.underline) && a.underlineStyle == .single)
        #expect(b.underlineStyle == .curly && b.underlineColor == .trueColor(red:255,green:10,blue:20))
        #expect(c.fg == .trueColor(red:21,green:42,blue:84) && c.bg == .trueColor(red:8,green:9,blue:10))
        #expect(c.underlineStyle == .single)
        #expect(d == CharData.defaultAttr)
        #expect(e.fg == .trueColor(red:10,green:20,blue:30) && e.underlineStyle == .single && e.style.contains(.underline))
        // Reset a partially received colon parameter before a semicolon SGR.
        split.feed(text:"\u{1b}[38:2:");split.parser.reset();split.feed(text:"\u{1b}[0;4;38;2;1;2;3mF")
        #expect(split.buffer.lines[0][5].attribute.fg == .trueColor(red:1,green:2,blue:3))
        #expect(split.buffer.lines[0][5].attribute.underlineStyle == .single)
    }

    @Test func parserKnownASCIIMatchesRegularPrintForPendingUTF8AndModes() {
        for mode in ["", "\u{1b}[?7l", "\u{1b}[4h", "\u{1b}[?69h\u{1b}[3;18s", "\u{1b}#6", "\u{1b}(A"] {
            let (fast,fd) = TerminalTestHarness.makeTerminal(cols:24,rows:6,scrollback:8)
            let (regular,rd) = TerminalTestHarness.makeTerminal(cols:24,rows:6,scrollback:8)
            _ = (fd,rd);regular.parser.asciiPrintHandler = nil
            fast.feed(text:mode);regular.feed(text:mode)
            let parts:[[UInt8]] = [[0xE2],[0x41],[0x42],Array("abc\u{7f}def\r\n".utf8),[0xF0,0x9F],Array("xyz".utf8),Array("界e\u{301}👩‍💻\r\n".utf8)]
            for _ in 0..<8 { for part in parts { fast.feed(buffer:part[...]);regular.feed(buffer:part[...]) } }
            #expect(fast.exportPlainText() == regular.exportPlainText())
            #expect(fast.buffer.x == regular.buffer.x && fast.buffer.y == regular.buffer.y && fast.buffer.yBase == regular.buffer.yBase)
            for row in 0..<fast.buffer.lines.count { for col in 0..<24 {
                let a = fast.buffer.lines[row][col],b = regular.buffer.lines[row][col]
                #expect(fast.getCharacter(for:a) == regular.getCharacter(for:b))
                #expect(a.width == b.width && a.attribute == b.attribute)
            } }
        }
    }

    @Test func replacingPrintHandlerReceivesASCIIAgain() {
        let parser = EscapeSequenceParser()
        var fastBytes:[UInt8] = [],regularBytes:[UInt8] = []
        parser.asciiPrintHandler = { fastBytes.append(contentsOf:$0) }
        parser.printHandler = { regularBytes.append(contentsOf:$0) }
        #expect(parser.asciiPrintHandler == nil)
        let bytes = Array("first plain 界 then more ASCII".utf8);parser.parse(data:bytes[...])
        #expect(fastBytes.isEmpty && regularBytes == bytes)
    }

    @Test func unicodeMetadataCacheHandlesCollisionsMissesAndStyleChanges() {
        var cache = UnicodeScalarPrintCache()
        var values:[UInt32] = [0,0x7F,0x80,0xA0,0x0301,0x0701,0x200D,0xFE0E,0xFE0F,0x1F3FD,0x1F98B,0x754C,0x10FFFF]
        values += stride(from:UInt32(0x301),through:UInt32(0x10FFFF),by:0x400).filter { UnicodeScalar($0) != nil }
        for value in values + values.reversed() {
            guard let scalar = UnicodeScalar(value) else { continue }
            let actual = cache.info(for:scalar),width = UnicodeUtil.columnWidth(rune:scalar),properties = scalar.properties
            let expected = width >= 0 && (width == 0 || properties.canonicalCombiningClass != .notReordered || properties.isEmojiModifier || properties.isVariationSelector || value == 0x200D)
            #expect(actual.scalar == value && Int(actual.width) == width && actual.shouldTryCombine == expected)
        }
        #expect(MemoryLayout<UnicodeScalarPrintCache.Entry>.stride <= 8)
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:240,rows:4);_ = delegate
        for i in 0..<30 { terminal.feed(text:"\u{1b}[38;5;\(i)m"+"a\u{301}\u{701}界") }
        #expect(terminal.buffer.x == 120)
        for i in 0..<30 {
            #expect(terminal.getCharacter(for:terminal.buffer.lines[0][i*4]) == "a\u{301}")
            #expect(terminal.getCharacter(for:terminal.buffer.lines[0][i*4+1]) == "\u{701}")
            #expect(terminal.buffer.lines[0][i*4+2].width == 2)
            #expect(terminal.buffer.lines[0][i*4].attribute.fg == .ansi256(code:UInt8(i)))
        }
        terminal.feed(text:"👩‍💻 ❤️ ☀︎")
        #expect(TerminalTestHarness.lineText(buffer:terminal.buffer,terminal:terminal,row:0)?.contains("👩‍💻 ❤️ ☀︎") == true)
    }

}
