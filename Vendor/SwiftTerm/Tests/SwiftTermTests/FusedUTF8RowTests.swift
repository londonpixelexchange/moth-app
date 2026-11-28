import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct FusedUTF8RowTests {
    private func write(_ row: BufferLine,_ bytes: [UInt8],at column: Int = 0,columns: Int? = nil,
                       attribute: Attribute = .empty,continuation: Attribute = .empty,
                       cache: inout UnicodeScalarPrintCache) -> OrdinaryUTF8WriteResult {
        bytes.withUnsafeBufferPointer {
            row.writeOrdinaryUTF8($0,at:column,maximumColumns:columns ?? row.count-column,
                                  attribute:attribute,continuation:continuation,cache:&cache)
        }
    }
    private func equal(_ left: [CharData],_ right: [CharData]) -> Bool {
        left.count == right.count && zip(left,right).allSatisfy {
            $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute &&
            $0.payload.code == $1.payload.code && $0.unused == $1.unused
        }
    }
    private func compare(_ fast: Terminal,_ scalar: Terminal) {
        let a = fast.buffer,b = scalar.buffer
        #expect(a.x == b.x && a.y == b.y && a.yBase == b.yBase && a.yDisp == b.yDisp)
        #expect(a.lastBufferStorage == b.lastBufferStorage)
        #expect(a.lines.count == b.lines.count)
        for index in 0..<min(a.lines.count,b.lines.count) {
            let left = a.lines[index],right = b.lines[index]
            #expect(left.isWrapped == right.isWrapped && left.renderMode == right.renderMode)
            for (x,y) in zip(left.getData(),right.getData()) {
                #expect(fast.getCharacter(for:x) == scalar.getCharacter(for:y))
                #expect(x.width == y.width && x.attribute == y.attribute && x.payload.code == y.payload.code && x.unused == y.unused)
            }
        }
    }

    @Test func fittingRowBeyondOldTemporaryCapacityCommitsOnceAndPreservesAnchor() {
        let (fast,fd) = TerminalTestHarness.makeTerminal(cols:180,rows:3,scrollback:4)
        let (scalar,sd) = TerminalTestHarness.makeTerminal(cols:180,rows:3,scrollback:4);_ = (fd,sd)
        scalar.ordinaryUnicodeRunsEnabled = false
        // Initial terminal resize may leave a dense blank row. A cleared row
        // is the compact representation eligible for this transaction.
        fast.buffer.lines[0].clear(with:CharData.defaultAttr)
        scalar.buffer.lines[0].clear(with:CharData.defaultAttr)
        let row = fast.buffer.lines[0],revision = row.renderRevision
        let text = String(repeating:"界",count:70)
        fast.feed(text:text);scalar.feed(text:text)
        #expect(row.renderRevision == revision+1)
        #expect(fast.buffer.x == 140 && fast.buffer.lastBufferStorage.x == 138)
        compare(fast,scalar)
        fast.feed(text:"\u{301}");scalar.feed(text:"\u{301}")
        compare(fast,scalar)
        #expect(fast.getCharacter(for:row[138]) == "界\u{301}")
    }

    @Test func directTransactionPreservesContinuationAttributesPayloadImagesAndSnapshots() {
        let attr = Attribute(fg:.ansi256(code:3),bg:.ansi256(code:4),style:.bold)
        let continuation = Attribute(fg:.defaultColor,bg:.ansi256(code:2),style:.italic)
        let row = BufferLine(cols:24),reference = ReferenceBufferLineModel(cols:24)
        row.writeASCII(Array("abcdef".utf8)[...],at:0,attribute:attr)
        for (index,byte) in "abcdef".utf8.enumerated() { reference[index] = CharData(attribute:attr,code:Int32(byte),size:1) }
        var marked = row[0];marked.setPayload(atom:TinyAtom.lookup(value:"https://fused.example")!);marked.unused = 17
        row[0] = marked;reference[0] = marked
        let image = CompactBufferLineTests.Image();row.attach(image:image);reference.attach(image:image)
        row.isWrapped = true
        let frozen = row.snapshot(),frozenCells = frozen.getData(),revision = row.renderRevision
        let text = "λ界 café → 🦋"
        var cache = UnicodeScalarPrintCache()
        guard case .written(let result) = write(row,Array(text.utf8),attribute:attr,continuation:continuation,cache:&cache) else {
            Issue.record("Ordinary compact text must use the fused writer");return
        }
        var offset = 0,lastLead = 0
        for scalar in text.unicodeScalars {
            let width = UnicodeUtil.columnWidth(rune:scalar);lastLead = offset
            reference[offset] = CharData(attribute:attr,code:Int32(scalar.value),size:Int8(width));offset += 1
            if width == 2 { reference[offset] = CharData(attribute:continuation,code:0,size:0);offset += 1 }
        }
        #expect(result.bytes == text.utf8.count && result.columns == offset && result.lastLeadOffset == lastLead)
        #expect(equal(row.getData(),reference.getData()))
        #expect(equal(frozen.getData(),frozenCells) && frozen[0].hasPayload)
        #expect(row.renderRevision == revision+1 && row.isWrapped && row.images?.count == 1)
    }

    @Test func everyFragmentOnCompactRowsPreservesScalarAndGraphemeFallbackBoundaries() {
        let texts = ["λ界 café → 🦋 mixed text", "界#\u{fe0f} e\u{301} 👩🏽‍💻❤️界\r\nmore 界",
                     "\u{1b}[31mλ界\u{1b}[0m café\t🦋\r\nλ界"]
        let streams = texts.map { Array($0.utf8) } + [Array("λA界".utf8)+[0xe2,0x41,0x42,0xe0,0x80,0x80,0x7f]+Array("🦋tail".utf8)]
        for bytes in streams {
            for cut in 0...bytes.count {
                let (fast,fd) = TerminalTestHarness.makeTerminal(cols:13,rows:4,scrollback:4)
                let (scalar,sd) = TerminalTestHarness.makeTerminal(cols:13,rows:4,scrollback:4);_ = (fd,sd)
                scalar.ordinaryUnicodeRunsEnabled = false
                for index in 0..<4 {
                    fast.buffer.lines[index].clear(with:CharData.defaultAttr)
                    scalar.buffer.lines[index].clear(with:CharData.defaultAttr)
                }
                for chunk in [Array(bytes[..<cut]),Array(bytes[cut...])] {
                    fast.feed(buffer:chunk[...]);scalar.feed(buffer:chunk[...]);compare(fast,scalar)
                }
                fast.feed(text:"\u{301}界");scalar.feed(text:"\u{301}界");compare(fast,scalar)
            }
        }
    }

    @Test func rejectedFirstScalarLeavesTheRowAndCachedSnapshotUntouched() {
        let cases:[[UInt8]] = [[0xe2],[0xe0,0x80,0x80],[0xed,0xa0,0x80],[0xf4,0x90,0x80,0x80],
                              [0xe2,0x41,0x42],[0x7f],[0x9b],Array("\u{301}".utf8),Array("\u{fe0f}".utf8),Array("\u{200d}".utf8)]
        for bytes in cases {
            let row = BufferLine(cols:8),before = row.snapshot(),revision = row.renderRevision
            var cache = UnicodeScalarPrintCache()
            if case .stopped = write(row,bytes,cache:&cache) {} else { Issue.record("Rejected scalar must remain with the established reader") }
            #expect(row.renderRevision == revision && row.snapshot() === before)
            #expect(equal(row.getData(),before.getData()))
        }
        let row = BufferLine(cols:3),before = row.snapshot();var cache = UnicodeScalarPrintCache()
        if case .fallback = write(row,Array("界".utf8),at:2,columns:1,cache:&cache) {} else { Issue.record("A gap must keep the existing decoded path") }
        #expect(row.snapshot() === before)
        row.writeASCII(Array("ab".utf8)[...],at:0,attribute:.empty)
        let edge = row.snapshot(),revision = row.renderRevision
        if case .stopped = write(row,Array("界".utf8),at:2,columns:1,cache:&cache) {} else { Issue.record("A wide glyph may not be split at the edge") }
        #expect(row.snapshot() === edge && row.renderRevision == revision)
    }

    @Test func partialPrefixLeavesMalformedControlCombiningAndNonfittingBytesUnconsumed() {
        let suffixes:[[UInt8]] = [[0xe2,0x41,0x42],[0xe2],[0x0a],[0x7f],[0x9b],Array("\u{301}".utf8),Array("\u{fe0f}".utf8)]
        for suffix in suffixes {
            let row = BufferLine(cols:12),prefix = Array("λA".utf8);var cache = UnicodeScalarPrintCache()
            guard case .written(let result) = write(row,prefix+suffix,cache:&cache) else { Issue.record("Valid prefix must commit");continue }
            #expect(result.bytes == prefix.count && result.columns == 2 && result.lastLeadOffset == 1)
            #expect(row[0].code == 0x3bb && row[1].code == 65 && row[2].code == 0)
        }
        let row = BufferLine(cols:2);var cache = UnicodeScalarPrintCache()
        guard case .written(let result) = write(row,Array("λ界".utf8),cache:&cache) else { Issue.record("Narrow prefix should fit");return }
        #expect(result.bytes == 2 && result.columns == 1 && row[1].code == 0)
    }

    @Test func incompatiblePrefixDenseRowsAndContinuationTagsRetainDecodedFallback() {
        let a = Attribute(fg:.ansi256(code:1),bg:.defaultColor,style:[])
        let b = Attribute(fg:.ansi256(code:2),bg:.defaultColor,style:[])
        let c = Attribute(fg:.ansi256(code:3),bg:.defaultColor,style:[])
        let different = BufferLine(cols:12)
        different.writeASCII(Array("abc".utf8)[...],at:0,attribute:a)
        let dense = BufferLine(from:different);dense[5] = CharData(attribute:b,code:90,size:1)
        let tagged = BufferLine(cols:12)
        tagged.writeCharacter(CharData(attribute:a,code:0x754c,size:2),at:0,continuation:b)
        for (row,attribute,continuation) in [(different,b,a),(dense,a,a),(tagged,a,c)] {
            let before = row.snapshot(),revision = row.renderRevision;var cache = UnicodeScalarPrintCache()
            if case .fallback = write(row,Array("界λ".utf8),attribute:attribute,continuation:continuation,cache:&cache) {} else { Issue.record("Incompatible storage must use the old writer") }
            #expect(row.renderRevision == revision && row.snapshot() === before && equal(row.getData(),before.getData()))
        }
    }

    @Test func cacheCollisionsAndColdMissesKeepScalarMetadataSemantics() {
        var cache = UnicodeScalarPrintCache()
        for value in stride(from:UInt32(0xa1),through:UInt32(0x10ffff),by:0x401) {
            guard let scalar = UnicodeScalar(value) else { continue }
            let entry = cache.info(for:scalar),width = UnicodeUtil.columnWidth(rune:scalar),properties = scalar.properties
            let combining = width >= 0 && (width == 0 || properties.canonicalCombiningClass != .notReordered ||
                properties.isEmojiModifier || properties.isVariationSelector || value == 0x200d)
            #expect(entry.scalar == value && entry.width == width && entry.shouldTryCombine == combining)
            #expect(cache.info(for:scalar).scalar == value)
        }
    }
}
