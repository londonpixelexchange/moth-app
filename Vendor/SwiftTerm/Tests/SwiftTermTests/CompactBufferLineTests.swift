import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct CompactBufferLineTests {
    struct Random {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state ^= state << 13;state ^= state >> 7;state ^= state << 17
            return Int(state % UInt64(bound))
        }
        mutating func attribute() -> Attribute {
            let foreground:Attribute.Color = next(2) == 0 ? .ansi256(code:UInt8(next(256))) : .trueColor(red:UInt8(next(256)),green:UInt8(next(256)),blue:UInt8(next(256)))
            return Attribute(fg:foreground,bg:next(2) == 0 ? .defaultColor : .ansi256(code:UInt8(next(256))),style:CharacterStyle(rawValue:UInt8(next(256))),underlineStyle:Attribute.UnderlineStyle(rawValue:1+next(5))!,underlineColor:next(2) == 0 ? nil : foreground)
        }
        mutating func cell() -> CharData {
            let codes:[Int32] = [0,32,65,0x754C,0x1F98B,0x400001]
            var result = CharData(attribute:attribute(),code:codes[next(codes.count)],size:Int8(next(3)))
            result.unused = UInt8(next(256))
            return result
        }
    }
    func equal(_ actual: [CharData],_ expected: [CharData]) -> Bool {
        actual.count == expected.count && zip(actual,expected).allSatisfy { a,b in a.code == b.code && a.width == b.width && a.attribute == b.attribute && a.payload.code == b.payload.code && a.unused == b.unused }
    }
    func check(_ line: BufferLine,_ reference: ReferenceBufferLineModel) {
        #expect(line.count == reference.count)
        #expect(equal(line.getData(),reference.getData()))
        // The old dense model counts the missing second cell of a wide glyph
        // in the last column. Reflow can only copy cells that exist.
        #expect(line.getTrimmedLength() == min(reference.count, reference.getTrimmedLength()))
        #expect(line.hasAnyContent() == reference.hasAnyContent())
        #expect(line.isWrapped == reference.isWrapped)
        #expect(String(describing:line.renderMode) == String(describing:reference.renderMode))
        for column in 0..<line.count {
            #expect(equal([line[column]],[reference[column]]))
            #expect(line.getWidth(index:column) == reference.getWidth(index:column))
            #expect(line.hasContent(index:column) == reference.hasContent(index:column))
        }
    }

    @Test func blinkDetectionMatchesVisibleCellsAcrossStorageChanges() {
        let blink = Attribute(fg:.defaultColor,bg:.defaultColor,style:[.bold,.blink])
        let line = BufferLine(cols:80)
        func checkVisibleColumns(_ row: BufferLine) {
            let cells = row.getData()
            for width in 0...(row.count+1) {
                let expected = cells.prefix(width).contains { $0.attribute.style.contains(.blink) }
                #expect(row.hasBlink(inFirst:width) == expected)
            }
        }

        checkVisibleColumns(line)
        line.clear(with:blink)
        line.writeASCII(Array("plain".utf8)[...],at:0,attribute:.empty)
        checkVisibleColumns(line)
        line.writeASCII(Array(repeating:UInt8(65),count:80)[...],at:0,attribute:.empty)
        checkVisibleColumns(line)
        line.clear(with:.empty)
        line.writeASCII(Array("blink".utf8)[...],at:0,attribute:blink)
        checkVisibleColumns(line)

        line.clear(with:.empty)
        line.writeCharacter(CharData(attribute:.empty,code:0x754C,size:2),at:0,continuation:blink)
        checkVisibleColumns(line)
        let frozen = line.snapshot()
        line[1] = CharData(attribute:.empty,code:0,size:0)
        checkVisibleColumns(line)
        checkVisibleColumns(frozen)

        // Mixed styles force dense storage. History compaction keeps the
        // blank suffix's attribute separately from the stored cells.
        line.clear(with:blink)
        line.writeASCII(Array("example".utf8)[...],at:0,attribute:.empty)
        let bold = Attribute(fg:.defaultColor,bg:.defaultColor,style:.bold)
        line[7] = CharData(attribute:bold,code:88)
        checkVisibleColumns(line)
        line.compactForHistory()
        checkVisibleColumns(line)
        line.clear(with:.empty)
        line[7] = CharData(attribute:blink,code:89)
        line.compactForHistory()
        checkVisibleColumns(line)
    }

    @Test func uniformPrefixPreservesBlankTailAttributesAndSnapshotCOW() {
        let blank = Attribute(fg:.defaultColor,bg:.ansi256(code:4),style:.none)
        let text = Attribute(fg:.trueColor(red:17,green:90,blue:200),bg:.ansi256(code:4),style:.underline,underlineStyle:.curly)
        let line = BufferLine(cols:12,fillData:CharData(attribute:blank))
        line.writeASCII(Array("abcdef".utf8)[...],at:0,attribute:text)
        let first = line.snapshot(),firstCells = first.getData()
        #expect(line[5].attribute == text && line[6].attribute == blank)
        line.clear(with:.empty)
        #expect(equal(first.getData(),firstCells))
        line.writeASCII(Array("xyz".utf8)[...],at:0,attribute:.empty)
        #expect(equal(first.getData(),firstCells))
        #expect(line[3].code == 0 && line[3].attribute == .empty)
        // An incompatible partial edit must materialize without changing the tail.
        line[1] = CharData(attribute:text,code:81,size:2)
        #expect(line[0].code == 120 && line[1].code == 81 && line[2].code == 122)
        #expect(line[3].attribute == .empty && line[3].code == 0)
        let dense = line.snapshot(),denseCells = dense.getData()
        line.fill(with:CharData(attribute:blank))
        line.writeASCII(Array("new".utf8)[...],at:0,attribute:text)
        #expect(equal(dense.getData(),denseCells))
    }

    final class Image: TerminalImage { var pixelWidth = 2;var pixelHeight = 2;var col = 0 }
    @Test func compactUnicodePayloadImagesAndReadArraysRemainIndependent() {
        let line = BufferLine(cols:8)
        let payload = TinyAtom.lookup(value:"https://compact.example")!
        var value = CharData(attribute:.empty,code:0x1F98B,size:2);value.setPayload(atom:payload)
        line[0] = value;line[1] = CharData(attribute:.empty,code:0,size:0)
        line.attach(image:Image());let frozen = line.snapshot()
        var exported = line.getData();exported[0] = .Null
        #expect(line[0].code == 0x1F98B && line[0].payload.code == payload.code)
        #expect(line[1].width == 0)
        line.clear(with:.empty)
        #expect(line.images == nil && frozen.images?.count == 1)
        #expect(frozen[0].payload.code == payload.code && frozen[1].width == 0)
        #expect(line[0].code == 0 && !line[0].hasPayload)
    }

    @Test func payloadCollectionMatchesDenseAndCompactCellsAndIgnoresClearedGlyphs() {
        let line = BufferLine(cols:12)
        line.writeASCII(Array("abcdef".utf8)[...],at:0,attribute:.empty)
        let first = TinyAtom.lookup(value:"https://first.example")!,second = TinyAtom.lookup(value:"https://second.example")!
        var glyph = line[3];glyph.setPayload(atom:first);line[3] = glyph
        let frozen = line.snapshot()
        var compact:Set<UInt16> = [];line.collectPayloadCodes(into:&compact)
        #expect(compact == [first.code])
        var other = CharData(attribute:Attribute(fg:.ansi256(code:3),bg:.defaultColor,style:.bold),code:81,size:1)
        other.setPayload(atom:second);line[1] = other
        var dense:Set<UInt16> = [];line.collectPayloadCodes(into:&dense)
        #expect(dense == Set(line.getData().map { $0.payload.code }.filter { $0 != 0 }))
        #expect(dense == [first.code,second.code])
        line.clear(with:.empty)
        var cleared:Set<UInt16> = [];line.collectPayloadCodes(into:&cleared)
        #expect(cleared.isEmpty)
        var preserved:Set<UInt16> = [];frozen.collectPayloadCodes(into:&preserved)
        #expect(preserved == [first.code])
    }

    @Test func wideContinuationsKeepDistinctAttributesAcrossAllReadersAndSnapshots() {
        let glyphAttribute = Attribute(fg:.trueColor(red:13,green:71,blue:199),bg:.ansi256(code:4),style:.underline,underlineStyle:.dashed)
        let continuationAttribute = Attribute.empty
        let line = BufferLine(cols:12),reference = ReferenceBufferLineModel(cols:12)
        let glyph = CharData(attribute:glyphAttribute,code:0x754C,size:2)
        line.writeCharacter(glyph,at:0,continuation:continuationAttribute)
        reference[0] = glyph;reference[1] = CharData(attribute:continuationAttribute,code:0,size:0)
        line.writeCharacter(CharData(attribute:glyphAttribute,code:65,size:1),at:2,continuation:nil)
        reference[2] = CharData(attribute:glyphAttribute,code:65,size:1)
        // A zero-width cell with the glyph's own attribute can coexist with
        // separately styled continuations; it must not inherit their style.
        line[3] = CharData(attribute:glyphAttribute,code:0,size:0);reference[3] = line[3]
        check(line,reference)
        #expect(line.getWidth(index:1) == 0 && line[1].attribute == continuationAttribute)
        #expect(line[3].attribute == glyphAttribute)
        #expect(line.translateToString(skipNullCellsFollowingWide:true) == reference.translateToString(skipNullCellsFollowingWide:true))
        let frozen = line.snapshot(),expected = reference.getData()
        line.writeASCII(Array("replacement".utf8)[...],at:0,attribute:.empty)
        #expect(equal(frozen.getData(),expected))
        line.clear(with:.empty)
        line.writeCharacter(glyph,at:0,continuation:glyphAttribute)
        #expect(line[1].attribute == glyphAttribute && line[1].width == 0)
        // Arbitrary negative public cell widths remain exact on dense fallback.
        var negative = CharData(attribute:glyphAttribute,code:81,size:Int8.min)
        line[0] = negative
        #expect(line.getWidth(index:0) == Int(Int8.min) && line[0].width == Int8.min)
        let constructed = BufferLine(cols:4,fillData:negative)
        #expect(constructed.getData().allSatisfy { $0.width == Int8.min })
        line.clear(with:.empty);negative.setValue(code:82,size:-1);line.fill(with:negative)
        #expect(line.getData().allSatisfy { $0.width == -1 })
    }

    @Test func ordinaryScalarAndASCIIFastPathsMatchFullWidthMarginReference() {
        let (fast,fd) = TerminalTestHarness.makeTerminal(cols:24,rows:5,scrollback:12)
        let (reference,rd) = TerminalTestHarness.makeTerminal(cols:24,rows:5,scrollback:12)
        _ = (fd,rd)
        // Full-width margins disable the new fitting paths while retaining the
        // same effective bounds and scrolling semantics as ordinary output.
        reference.feed(text:"\u{1b}[?69h\u{1b}[1;24s")
        let transcript = (0..<65).map { i in
            "\u{1b}[38;2;\(i);91;217;48;5;\(i%16)mrow\(i) 界🦋a\u{301} ❤️☀︎ abcdefghijklmnopqrstuvwxyz\r\n"
        }.joined()
        let bytes = Array(transcript.utf8)
        var start = 0
        while start < bytes.count {
            let end = min(bytes.count,start+1+start%53)
            fast.feed(buffer:bytes[start..<end]);reference.feed(buffer:bytes[start..<end]);start = end
        }
        #expect(fast.exportPlainText() == reference.exportPlainText())
        #expect(fast.buffer.x == reference.buffer.x && fast.buffer.y == reference.buffer.y && fast.buffer.yBase == reference.buffer.yBase)
        for row in 0..<fast.buffer.lines.count {
            #expect(equal(fast.buffer.lines[row].getData(),reference.buffer.lines[row].getData()))
        }
    }

    @Test func tailEraseMatchesDenseBoundariesWithoutChangingRowMetadata() {
        let blank = Attribute(fg:.defaultColor,bg:.ansi256(code:4),style:.none)
        let written = Attribute(fg:.ansi256(code:7),bg:.ansi256(code:4),style:.underline)
        let other = Attribute(fg:.defaultColor,bg:.ansi256(code:6),style:.bold)
        for start in [0,1,3,6,8,12,13] {
            for end in [2,12,14] {
                for erase in [blank,other] {
                    let line = BufferLine(cols:12,fillData:CharData(attribute:blank)),reference = ReferenceBufferLineModel(cols:12,fillData:CharData(attribute:blank))
                    let bytes = Array("abcdef".utf8)
                    line.writeASCII(bytes[...],at:0,attribute:written)
                    for (i,b) in bytes.enumerated() { reference[i] = CharData(attribute:written,code:Int32(b),size:1) }
                    line.isWrapped = true;reference.isWrapped = true
                    line.renderMode = .doubleWidth;reference.renderMode = .doubleWidth
                    let image = Image();line.attach(image:image);reference.attach(image:image)
                    let frozen = line.snapshot(),expected = reference.getData()
                    let erased = CharData(attribute:erase)
                    line.replaceCells(start:start,end:end,fillData:erased);reference.replaceCells(start:start,end:end,fillData:erased)
                    check(line,reference)
                    #expect(line.images?.count == 1 && line.isWrapped && line.renderMode == .doubleWidth)
                    #expect(equal(frozen.getData(),expected))
                }
            }
        }
        let line = BufferLine(cols:12),reference = ReferenceBufferLineModel(cols:12)
        let wide = CharData(attribute:written,code:0x754C,size:2)
        line.writeCharacter(wide,at:0,continuation:.empty)
        reference[0] = wide;reference[1] = CharData(attribute:.empty,code:0,size:0)
        line.writeASCII(Array("text".utf8)[...],at:2,attribute:written)
        for (i,b) in "text".utf8.enumerated() { reference[i+2] = CharData(attribute:written,code:Int32(b),size:1) }
        line.replaceCells(start:4,end:12,fillData:CharData(attribute:other));reference.replaceCells(start:4,end:12,fillData:CharData(attribute:other))
        check(line,reference)
        #expect(line[1].attribute == .empty && line.getWidth(index:1) == 0)
    }

    @Test func combiningMarksAttachToThePostWrapGlyph() {
        for wide in [false,true] {
            let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:4,rows:3)
            _ = delegate
            terminal.feed(text:wide ? "abc" : "abcd")
            terminal.feed(text:wide ? "界" : "X")
            terminal.feed(text:"\u{301}")
            #expect(terminal.getCharacter(for:terminal.buffer.lines[1][0]) == (wide ? "界\u{301}" : "X\u{301}"))
            #expect(terminal.buffer.lines[1].isWrapped)
            #expect(terminal.buffer.x == (wide ? 2 : 1) && terminal.buffer.y == 1)
            #expect(terminal.buffer.lines[1][3].code == 0)
        }
        let (whole,delegate) = TerminalTestHarness.makeTerminal(cols:4,rows:3)
        _ = delegate
        whole.feed(text:"abc界\u{301}")
        #expect(whole.getCharacter(for:whole.buffer.lines[1][0]) == "界\u{301}")
    }

    @Test(arguments:Array(1...8)) func randomizedEditsMatchPriorDenseImplementation(seed: Int) {
        var random = Random(state:UInt64(seed)*0x1234567)
        let line = BufferLine(cols:40),reference = ReferenceBufferLineModel(cols:40)
        var snapshots:[(BufferLine,[CharData])] = []
        for step in 0..<350 {
            let count = line.count,op = random.next(12)
            switch op {
            case 0:
                let attribute = random.attribute();line.clear(with:attribute);reference.clear(with:attribute)
            case 1:
                let column = random.next(count),length = 1+random.next(count-column),attribute = random.attribute()
                let bytes = (0..<length).map { _ in UInt8(32+random.next(95)) }
                line.writeASCII(bytes[...],at:column,attribute:attribute)
                for (offset,byte) in bytes.enumerated() { reference[column+offset] = CharData(attribute:attribute,code:Int32(byte),size:1) }
            case 2:
                let column = random.next(count),value = random.cell();line[column] = value;reference[column] = value
            case 3:
                let pos = random.next(count),n = random.next(count+1),value = random.cell()
                line.insertCells(pos:pos,n:n,rightMargin:count-1,fillData:value);reference.insertCells(pos:pos,n:n,rightMargin:count-1,fillData:value)
            case 4:
                let pos = random.next(count),n = random.next(count+1),value = random.cell()
                line.deleteCells(pos:pos,n:n,rightMargin:count-1,fillData:value);reference.deleteCells(pos:pos,n:n,rightMargin:count-1,fillData:value)
            case 5:
                let start = random.next(count),end = start+random.next(count-start+1),value = random.cell()
                line.replaceCells(start:start,end:end,fillData:value);reference.replaceCells(start:start,end:end,fillData:value)
            case 6:
                let newCount = 4+random.next(77),value = random.cell()
                line.resize(cols:newCount,fillData:value);reference.resize(cols:newCount,fillData:value)
            case 7:
                let value = random.cell();line.fill(with:value);reference.fill(with:value)
            case 8:
                let column = random.next(count),length = random.next(count-column+1),value = random.cell()
                line.fill(with:value,atCol:column,len:length);reference.fill(with:value,atCol:column,len:length)
            case 9:
                let from = random.next(count),to = random.next(count),length = random.next(min(count-from,count-to)+1)
                line.copyFrom(line,srcCol:from,dstCol:to,len:length);reference.copyFrom(reference,srcCol:from,dstCol:to,len:length)
            case 10:
                let value = random.cell(),other = BufferLine(cols:count,fillData:value),oldOther = ReferenceBufferLineModel(cols:count,fillData:value)
                other.isWrapped = step%2 == 0;oldOther.isWrapped = other.isWrapped
                line.copyFrom(line:other);reference.copyFrom(line:oldOther)
            default:
                snapshots.append((line.snapshot(),reference.getData()))
                if snapshots.count > 12 { snapshots.removeFirst() }
            }
            check(line,reference)
            for (snapshot,expected) in snapshots { #expect(equal(snapshot.getData(),expected)) }
        }
    }
}
