import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct UnicodeRowRunTests {
    private func equalCells(_ a: [CharData],_ b: [CharData]) -> Bool {
        a.count == b.count && zip(a,b).allSatisfy {
            $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute &&
            $0.payload.code == $1.payload.code && $0.unused == $1.unused
        }
    }

    private func compare(_ fast: Terminal,_ scalar: Terminal) {
        let a = fast.buffer,b = scalar.buffer
        #expect(a.x == b.x && a.y == b.y && a.yBase == b.yBase && a.yDisp == b.yDisp)
        #expect(a.lastBufferStorage == b.lastBufferStorage)
        #expect(a.lines.count == b.lines.count)
        guard a.lines.count == b.lines.count else { return }
        for index in 0..<a.lines.count {
            let left = a.lines[index],right = b.lines[index]
            #expect(left.isWrapped == right.isWrapped)
            #expect(left.renderMode == right.renderMode)
            #expect(left.images?.count == right.images?.count)
            let actual = left.getData(),expected = right.getData()
            #expect(actual.count == expected.count)
            for (x,y) in zip(actual,expected) {
                // Extended-grapheme map identifiers may depend on allocation order.
                #expect(fast.getCharacter(for:x) == scalar.getCharacter(for:y))
                #expect(x.width == y.width && x.attribute == y.attribute && x.payload.code == y.payload.code && x.unused == y.unused)
            }
        }
        #expect(fast.exportPlainText() == scalar.exportPlainText())
    }

    private func pair(cols: Int = 19,rows: Int = 4) -> (Terminal,Terminal,TerminalTestDelegate,TerminalTestDelegate) {
        let (fast,fd) = TerminalTestHarness.makeTerminal(cols:cols,rows:rows,scrollback:8)
        let (scalar,sd) = TerminalTestHarness.makeTerminal(cols:cols,rows:rows,scrollback:8)
        scalar.ordinaryUnicodeRunsEnabled = false
        return (fast,scalar,fd,sd)
    }

    @Test func ordinaryNarrowAndWideRunUsesOneMutationAndKeepsFinalAnchor() {
        let (fast,scalar,fd,sd) = pair(cols:160);_ = (fd,sd)
        let row = fast.buffer.lines[0],revision = row.renderRevision
        fast.feed(text:"¢€界🦋𐐷漢語");scalar.feed(text:"¢€界🦋𐐷漢語")
        #expect(row.renderRevision == revision+1)
        compare(fast,scalar)
        // The 64-scalar bound must commit each prefix without losing input.
        let long = String(repeating:"界",count:70)
        fast.feed(text:long);scalar.feed(text:long)
        compare(fast,scalar)
    }

    @Test(arguments:["¢€界🦋𐐷漢語e\u{301}界界", "界界👩🏽‍💻界界❤️界界☀︎界界", "界界\u{200d}👩界界\u{fe0f}¢€", "Café costs €5; λ reads 中文 and 🦋 flies.", "界界#\u{fe0f}*\u{fe0f}1\u{fe0f} e\u{301} words\t界界"])
    func everyFeedBoundaryMatchesScalarPath(text: String) {
        let bytes = Array(text.utf8)
        for cut in 0...bytes.count {
            let (fast,scalar,fd,sd) = pair(cols:13);_ = (fd,sd)
            for chunk in [Array(bytes[..<cut]),Array(bytes[cut...])] {
                fast.feed(buffer:chunk[...]);scalar.feed(buffer:chunk[...])
                compare(fast,scalar)
            }
            fast.feed(text:"\u{301}界界");scalar.feed(text:"\u{301}界界")
            compare(fast,scalar)
        }
        let (fast,scalar,fd,sd) = pair(cols:13);_ = (fd,sd)
        for byte in bytes {
            fast.feed(buffer:[byte][...]);scalar.feed(buffer:[byte][...])
            compare(fast,scalar)
        }
    }

    @Test func diverseScalarsAndCacheCollisionsMatchScalarPath() {
        var cache = UnicodeScalarPrintCache(),text = ""
        for value in stride(from:UInt32(0xa1),through:UInt32(0x10ffff),by:0x401) {
            guard let scalar = UnicodeScalar(value) else { continue }
            let info = cache.info(for:scalar)
            if (info.width == 1 || info.width == 2) && !info.shouldTryCombine { text.unicodeScalars.append(scalar) }
        }
        let (fast,scalar,fd,sd) = pair(cols:83);_ = (fd,sd)
        fast.feed(text:text);scalar.feed(text:text);compare(fast,scalar)
        fast.feed(text:"\r\n"+text);scalar.feed(text:"\r\n"+text);compare(fast,scalar)
    }

    @Test func malformedControlsAndPendingUTF8RetainExistingConsumption() {
        let (fast,scalar,fd,sd) = pair(cols:17);_ = (fd,sd)
        let parts:[[UInt8]] = [Array("界界".utf8),[0xe0,0x80,0x80],[0xed,0xa0,0x80],
            [0xf4,0x90,0x80,0x80],[0xe2,0x41,0x42],[0x80,0x9f,0x7f],
            Array("界界\u{85}\t界界\r\n".utf8),[0xf0,0x9f],Array("界界".utf8),
            [0xe2],Array("AB界界".utf8),Array("界界\u{1b}[31m漢語\u{1b}[0m¢€".utf8)]
        for part in parts {
            fast.feed(buffer:part[...]);scalar.feed(buffer:part[...]);compare(fast,scalar)
        }
    }

    @Test(arguments:["", "\u{1b}[?7l", "\u{1b}[4h", "\u{1b}[?69h\u{1b}[3;11s", "\u{1b}#6", "\u{1b}#3", "\u{1b}(A", "\u{1b}(0", "\u{1b}[?1049h"])
    func terminalModesAndRepeatedWrapsMatchScalarPath(mode: String) {
        let (fast,scalar,fd,sd) = pair(cols:13);_ = (fd,sd)
        fast.feed(text:mode);scalar.feed(text:mode)
        for index in 0..<12 {
            let text = "\u{1b}[38;5;\(index);48;5;4m界界¢€🦋𐐷漢語\u{301}#q\r\n"
            fast.feed(text:text);scalar.feed(text:text);compare(fast,scalar)
        }
    }

    @Test func wrappedCombiningAnchorsHaveExplicitExpectedCells() {
        for text in ["abc界界\u{301}","abcd界界\u{301}"] {
            let (fast,scalar,fd,sd) = pair(cols:4);_ = (fd,sd)
            fast.feed(text:text);scalar.feed(text:text);compare(fast,scalar)
            #expect(fast.getCharacter(for:fast.buffer.lines[1][2]) == "界\u{301}")
            #expect(fast.buffer.lines[1][3].width == 0)
        }
    }

    @Test func scalarWrapMayReenterWithoutRetainingRunPointersOrCursorState() {
        let fd = UnicodeRunScrollDelegate(),sd = UnicodeRunScrollDelegate()
        let options = TerminalOptions(cols:8,rows:2,scrollback:4)
        let fast = Terminal(delegate:fd,options:options),scalar = Terminal(delegate:sd,options:options)
        scalar.ordinaryUnicodeRunsEnabled = false
        let text = String(repeating:"界界¢€",count:12)+"\u{301}"
        fast.feed(text:text);scalar.feed(text:text)
        #expect(fd.reentered && sd.reentered && fd.scrolls == sd.scrolls)
        compare(fast,scalar)
    }

    @Test func rowRunPreservesPayloadsImagesTailAttributesAndSnapshots() {
        let attr = Attribute(fg:.ansi256(code:3),bg:.ansi256(code:4),style:.bold)
        let continuation = Attribute(fg:.defaultColor,bg:.ansi256(code:2),style:.italic)
        let input = [OrdinaryScalar(code:0x754c,width:2),OrdinaryScalar(code:0x20ac,width:1),OrdinaryScalar(code:0x1f98b,width:2)]
        for dense in [false,true] {
            let row = BufferLine(cols:12),reference = ReferenceBufferLineModel(cols:12)
            row.writeASCII(Array("abcdef".utf8)[...],at:0,attribute:attr)
            for (index,byte) in "abcdef".utf8.enumerated() { reference[index] = CharData(attribute:attr,code:Int32(byte),size:1) }
            var marked = row[0];marked.setPayload(atom:TinyAtom.lookup(value:"https://rowrun.example")!);marked.unused = 17
            row[0] = marked;reference[0] = marked
            if dense {
                let other = CharData(attribute:continuation,code:81,size:1)
                row[8] = other;reference[8] = other
            }
            let image = CompactBufferLineTests.Image();row.attach(image:image);reference.attach(image:image)
            row.isWrapped = true;reference.isWrapped = true
            let frozen = row.snapshot(),frozenCells = frozen.getData(),revision = row.renderRevision
            input.withUnsafeBufferPointer { row.writeOrdinaryRun($0,at:0,columns:5,attribute:attr,continuation:continuation) }
            var offset = 0
            for value in input {
                reference[offset] = CharData(attribute:attr,code:value.code,size:value.width);offset += 1
                if value.width == 2 { reference[offset] = CharData(attribute:continuation,code:0,size:0);offset += 1 }
            }
            #expect(equalCells(row.getData(),reference.getData()))
            #expect(equalCells(frozen.getData(),frozenCells) && frozen[0].hasPayload)
            #expect(row.renderRevision == revision+1 && row.isWrapped && row.images?.count == 1)
        }
    }
}

private final class UnicodeRunScrollDelegate: TerminalDelegate {
    var reentered = false
    var scrolls = 0
    func showCursor(source: Terminal) {}
    func hideCursor(source: Terminal) {}
    func setTerminalTitle(source: Terminal,title: String) {}
    func setTerminalIconTitle(source: Terminal,title: String) {}
    func windowCommand(source: Terminal,command: Terminal.WindowManipulationCommand) -> [UInt8]? { nil }
    func sizeChanged(source: Terminal) {}
    func scrolled(source: Terminal,yDisp: Int) {
        scrolls += 1
        if !reentered {
            reentered = true
            source.feed(text:"!")
        }
    }
    func linefeed(source: Terminal) {}
    func bufferActivated(source: Terminal) {}
    func bell(source: Terminal) {}
    func send(source: Terminal,data: ArraySlice<UInt8>) {}
}
