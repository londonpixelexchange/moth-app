#if os(macOS)
import AppKit
import Testing
@testable import SwiftTerm

struct SegmentShapeKeyTests {
    @Test func oneOffTextStopsChurningTheCacheAndRepeatedTextRestoresIt() {
        var admission = MetalTerminalRenderer.ShapeAdmission()
        let text = NSAttributedString(string:"界 café 🦋")
        func lookup(_ string: NSAttributedString) -> Bool { admission.shouldLookup(string) }
        for i in 0..<4 {
            #expect(lookup(NSAttributedString(string:"row \(i)")))
            admission.record(hit:false)
        }
        #expect(!lookup(text))
        #expect(lookup(text))
        admission.record(hit:false)
        #expect(lookup(text))
        admission.record(hit:true)
        #expect(lookup(NSAttributedString(string:"brand new")))
        for _ in 0..<4 { admission.record(hit:false) }
        admission.beginFrame()
        #expect(lookup(NSAttributedString(string:"new frame")))
    }

    private typealias Key = MetalTerminalRenderer.SegmentShapeKey
    private func key(_ text: NSAttributedString,column: Int = 0,cellWidth: CGFloat = 8) -> Key {
        Key(text:text,column:column,utf16Columns:Array(0..<text.length),utf16Widths:Array(repeating:1,count:text.length),cellWidth:cellWidth)
    }
    private func styled(_ value: Int) -> NSAttributedString {
        let string = NSMutableAttributedString(string:"same shaped text",attributes:[.font:NSFont.monospacedSystemFont(ofSize:14,weight:.regular),.ligature:0])
        string.addAttribute(.foregroundColor,value:NSColor(srgbRed:CGFloat(value)/255,green:0.2,blue:0.3,alpha:1),range:NSRange(location:0,length:5))
        string.addAttribute(.foregroundColor,value:NSColor(srgbRed:0.1,green:CGFloat(value)/255,blue:0.7,alpha:1),range:NSRange(location:5,length:string.length-5))
        return string
    }

    @Test func sameTextWithManyColorSpansHasDistributedHashesAndCorrectLookups() {
        let keys = (0..<256).map { key(styled($0)) }
        // Foundation's attributed-string hash can omit these paint differences.
        // This checks distribution without imposing a timing threshold or
        // relying on that implementation detail remaining true in a future OS.
        #expect(Set(keys.map(\.fingerprint)).count > 240)
        let stored = Dictionary(uniqueKeysWithValues:keys.enumerated().map { ($0.element,$0.offset) })
        #expect(stored.count == 256)
        for index in 0..<256 { #expect(stored[key(styled(index))] == index) }
        #expect(keys[0] != keys[255])
    }

    @Test func equalAttributesAcrossAppendBoundariesKeepEqualHashes() {
        let attributes: [NSAttributedString.Key:Any] = [.foregroundColor:NSColor.red,.ligature:0,.kern:0.25]
        let whole = NSAttributedString(string:"same context",attributes:attributes)
        let pieces = NSMutableAttributedString(string:"same ",attributes:attributes)
        pieces.append(NSAttributedString(string:"context",attributes:attributes))
        let a = key(whole),b = key(pieces)
        #expect(a == b && a.fingerprint == b.fingerprint)
        #expect(Set([a,b]).count == 1)
    }

    @Test func laterBuilderMutationCannotChangeAnExistingKey() {
        let builder = NSMutableAttributedString(string:"immutable key",attributes:[.foregroundColor:NSColor.red])
        let frozen = key(builder),reference = key(NSAttributedString(attributedString:builder))
        let stored = [frozen:19]
        builder.addAttribute(.foregroundColor,value:NSColor.blue,range:NSRange(location:0,length:builder.length))
        #expect(frozen == reference && frozen.fingerprint == reference.fingerprint)
        #expect(stored[reference] == 19)
        #expect(frozen != key(builder))
    }

    @Test func shapingAttributesAndGridMappingsRemainPartOfTheKey() {
        let base = NSAttributedString(string:"context",attributes:[.ligature:0])
        let original = key(base)
        for (name,value) in [(NSAttributedString.Key.ligature,1 as Any),(.kern,0.5 as Any),(.baselineOffset,2 as Any),(.verticalGlyphForm,1 as Any)] {
            let changed = NSMutableAttributedString(attributedString:base)
            changed.addAttribute(name,value:value,range:NSRange(location:0,length:changed.length))
            #expect(key(changed) != original)
        }
        #expect(key(base,column:1) != original)
        #expect(key(base,cellWidth:8.5) != original)
        let mapped = Key(text:base,column:0,utf16Columns:Array(repeating:0,count:base.length),utf16Widths:Array(repeating:2,count:base.length),cellWidth:8)
        #expect(mapped != original)
    }
}
#endif
