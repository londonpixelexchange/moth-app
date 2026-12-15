#if os(macOS)
import AppKit
import CoreText
import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct CoreTextRunExtractionTests {
    private static let corpus = [
        "AV To fi ffi fl st -> != ===",
        "abc אבג שָׁלוֹם 123 xyz",
        "prefix العَرَبِيَّة لا الله suffix",
        "हिन्दी क्षि त्रि श्रे क्‍ष 123",
        "বাংলা ক্ষি ত্র ক্‍ষ",
        "தமிழ் தமிழ் ಕನ್ನಡ ಕನ್ನಡ",
        "日本語 中文 한글 fallback",
        "a界e\u{301}👩🏽‍💻z 🦋 ❤️ ☀︎ 🇬🇧",
        "\u{301}\u{327}a\u{301}\u{327}b\u{308}",
        "A\u{202e}abc\u{202c} xyz \u{2067}אבג\u{2069}",
        "\u{200b}\u{200d}\u{fe0f} text",
        ""
    ]

    private var font: NSFont { NSFont(name:"Menlo",size:14) ?? .monospacedSystemFont(ofSize:14,weight:.regular) }

    private func input(_ text: NSAttributedString,column: Int = 3,cellWidth: CGFloat = 8.375) -> ViewLineSegmentInput {
        var columns: [Int] = [],widths: [Int] = [],next = column
        for character in text.string {
            let width = max(1,character.unicodeScalars.map { UnicodeUtil.columnWidth(rune:$0) }.max() ?? 1)
            for _ in String(character).utf16 { columns.append(next);widths.append(width) }
            next += width
        }
        return ViewLineSegmentInput(column:column,characterCount:text.string.count,attributedString:text,
                                    utf16Columns:columns,utf16Widths:widths,cellWidth:cellWidth)
    }

    // Preserve the pre-optimization extractor as an independent oracle. It
    // always uses CoreText's copying APIs and a dictionary for cell anchors;
    // no production extraction helper or pointer option is involved.
    private func oldExtractor(_ input: ViewLineSegmentInput) -> [PreparedViewRun] {
        let line = CTLineCreateWithAttributedString(input.attributedString)
        var prepared: [PreparedViewRun] = []
        for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
            let count = CTRunGetGlyphCount(run)
            if count == 0 { continue }
            let attrs = CTRunGetAttributes(run) as? [NSAttributedString.Key:Any] ?? [:]
            let font = attrs[.font] as! NSFont
            var glyphs = [CGGlyph](repeating:0,count:count)
            var positions = [CGPoint](repeating:.zero,count:count)
            var indices = [CFIndex](repeating:0,count:count)
            CTRunGetGlyphs(run,CFRange(),&glyphs)
            CTRunGetPositions(run,CFRange(),&positions)
            CTRunGetStringIndices(run,CFRange(),&indices)
            var origins: [Int:CGFloat] = [:]
            for index in 0..<count {
                let source = indices[index],col = source < input.utf16Columns.count ? input.utf16Columns[source] : input.column
                let original = positions[index],first = origins[col] ?? original.x
                origins[col] = first
                positions[index] = CGPoint(x:CGFloat(col)*input.cellWidth+original.x-first,y:original.y)
            }
            let source = CTRunGetStringRange(run)
            let start = min(max(0,source.location),input.utf16Columns.count-1)
            let end = min(max(0,source.location+source.length-1),input.utf16Columns.count-1)
            prepared.append(PreparedViewRun(attributes:attrs,font:font,glyphs:glyphs,positions:positions,
                                            startColumn:(start...end).map { input.utf16Columns[$0] }.min()!,
                                            endColumn:(start...end).map { input.utf16Columns[$0]+input.utf16Widths[$0] }.max()!,
                                            sourceRange:source))
        }
        return prepared
    }

    private func extract(_ input: ViewLineSegmentInput,pointers: ViewRunPointerAccess = .all) -> [PreparedViewRun] {
        ViewLineSegment(column:input.column,characterCount:input.characterCount,attributedString:input.attributedString,
                        utf16Columns:input.utf16Columns,utf16Widths:input.utf16Widths,cellWidth:input.cellWidth,
                        directRunPointers:pointers).runs
    }

    private func compare(_ actual: [PreparedViewRun],_ expected: [PreparedViewRun]) {
        #expect(actual.count == expected.count)
        for (a,b) in zip(actual,expected) {
            #expect(a.glyphs == b.glyphs)
            #expect(a.positions == b.positions)
            #expect(a.startColumn == b.startColumn && a.endColumn == b.endColumn)
            #expect(a.sourceRange.location == b.sourceRange.location && a.sourceRange.length == b.sourceRange.length)
            #expect(a.font.isEqual(b.font))
            #expect((a.attributes as NSDictionary).isEqual(b.attributes as NSDictionary))
        }
    }

    @Test(arguments:corpus)
    func nativeContextAndEveryPointerFallbackMatchOldExtractor(text: String) {
        let value = input(NSAttributedString(string:text,attributes:[.font:font,.foregroundColor:NSColor.systemBlue,.ligature:0]))
        let expected = oldExtractor(value)
        // A getter may return NULL independently of the other two. Force all
        // eight combinations in addition to testing the OS's actual choices.
        for bits in UInt8(0)..<8 { compare(extract(value,pointers:ViewRunPointerAccess(rawValue:bits)),expected) }
    }

    @Test func fontFeaturesAndAttributedRunBoundariesKeepExactOutput() {
        for ligatures in [0,1,2] {
            let settings = ["liga","calt","dlig","hlig"].map {
                [kCTFontOpenTypeFeatureTag as String:$0,kCTFontOpenTypeFeatureValue as String:ligatures] as [String:Any]
            }
            let featured = NSFont(descriptor:font.fontDescriptor.addingAttributes([.featureSettings:settings]),size:14) ?? font
            let text = NSMutableAttributedString(string:"ffi -> a界e\u{301} 👩🏽‍💻 אבג العربية क्षि suffix",
                                                attributes:[.font:featured,.ligature:ligatures])
            text.addAttributes([.foregroundColor:NSColor.red,.kern:0.25,.baselineOffset:1.5],range:NSRange(location:0,length:8))
            text.addAttributes([.font:NSFont.systemFont(ofSize:17,weight:.semibold),.underlineStyle:1],range:NSRange(location:8,length:9))
            let value = input(text),expected = oldExtractor(value)
            compare(extract(value),expected)
            compare(extract(value,pointers:[]),expected)
        }
    }

    private func splitPaint(_ text: NSAttributedString) -> MetalTerminalRenderer.SplitPaint? {
        var range = NSRange()
        let first = text.attributes(at:0,effectiveRange:&range)
        return MetalTerminalRenderer.SplitPaint(text,attributes:first,range:range)
    }

    @Test func recoloringTwoStylesMatchesIndependentShaping() throws {
        func line(_ color: NSColor,selected: Bool) -> NSAttributedString {
            var first: [NSAttributedString.Key:Any] = [.font:font,.ligature:1,.foregroundColor:color,
                .underlineStyle:1,.underlineColor:color,.backgroundColor:NSColor.black]
            if selected { first[.selectionBackgroundColor] = NSColor.yellow }
            let text = NSMutableAttributedString(string:"ffi -> 界 e\u{301} 👩🏽‍💻 אבג ",attributes:first)
            text.append(NSAttributedString(string:"suffix العربية",attributes:[.font:font,.ligature:1,
                .foregroundColor:NSColor.white,.backgroundColor:color,.strikethroughStyle:1,.strikethroughColor:color]))
            return text
        }
        let before = line(.red,selected:true),after = line(.green,selected:false)
        let original = try #require(splitPaint(before))
        let updated = try #require(splitPaint(after))
        #expect(original.text == updated.text && original.boundary == updated.boundary)
        let cached = input(before).prepare().runs
        #expect(cached.count > 2)
        let repainted = try #require(updated.repaint(cached))
        compare(repainted,oldExtractor(input(after)))
        let restored = try #require(original.repaint(repainted))
        compare(restored,oldExtractor(input(before)))
    }

    @Test func colorOnlyBoundariesAndAmbiguousSourceRangesKeepExactShaping() throws {
        let text = NSMutableAttributedString(string:"ffi",attributes:[.font:font,.ligature:1,.foregroundColor:NSColor.red])
        text.addAttribute(.foregroundColor,value:NSColor.blue,range:NSRange(location:1,length:2))
        #expect(splitPaint(text) == nil)
        text.addAttribute(.underlineStyle,value:1,range:NSRange(location:0,length:1))
        let pair = try #require(splitPaint(text))
        #expect(pair.boundary == 1)
        for range in [CFRange(location:0,length:2),CFRange(location:-1,length:1),
                      CFRange(location:1,length:0),CFRange(location:2,length:2)] {
            let run = PreparedViewRun(attributes:[:],font:font,glyphs:[1],positions:[.zero],
                                      startColumn:0,endColumn:1,sourceRange:range)
            #expect(pair.repaint([run]) == nil)
        }
        text.addAttribute(.kern,value:1,range:NSRange(location:2,length:1))
        #expect(splitPaint(text) == nil)
    }

    @Test func nonmonotonicAndOutOfRangeCustomMapsRetainDictionaryAnchors() {
        let text = NSAttributedString(string:"ABCDEF",attributes:[.font:font,.ligature:0])
        for columns in [[3,5,3,6,5,7],[9,8,7,6,5,4],[3,3,4]] {
            let value = ViewLineSegmentInput(column:3,characterCount:6,attributedString:text,
                                            utf16Columns:columns,utf16Widths:Array(repeating:1,count:columns.count),cellWidth:8.375)
            let expected = oldExtractor(value)
            for bits in UInt8(0)..<8 { compare(extract(value,pointers:ViewRunPointerAccess(rawValue:bits)),expected) }
        }
    }

    @Test func glyphOutputsRemainOwnedAfterLayoutsAndSourceMutation() {
        var owned: [PreparedViewRun] = [],expected: [PreparedViewRun] = []
        autoreleasepool {
            let text = NSMutableAttributedString(string:"ffi a界e\u{301}👩🏽‍💻 אבג क्षि",attributes:[.font:font,.ligature:1])
            let value = input(text)
            expected = oldExtractor(value)
            owned = extract(value)
            text.replaceCharacters(in:NSRange(location:0,length:text.length),with:"different source")
            text.setAttributes([.font:NSFont.systemFont(ofSize:28)],range:NSRange(location:0,length:text.length))
        }
        compare(owned,expected)
        #expect(!owned.isEmpty)
    }
}
#endif
