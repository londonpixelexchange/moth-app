#if os(macOS)
import AppKit
import CoreText
import Testing
@testable import SwiftTerm

@MainActor
@Suite(.serialized)
struct MetalRenderFrameCaptureTests {
    private func view(_ text: String = "") -> TerminalView {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:640,height:240),font:NSFont(name:"Menlo",size:14))
        view.feed(text:text)
        return view
    }
    private func inputs(_ frame: MetalRenderFrame) -> [ViewLineSegmentInput] {
        frame.rows.flatMap { row in
            if case .text(let segments,_) = row.content { return segments }
            if case .rawText(let snapshot) = row.content { return snapshot.makeInputs() ?? [] }
            return []
        }
    }
    private func texts(_ frame: MetalRenderFrame) -> [String] { inputs(frame).map { $0.attributedString.string } }

    @Test func capturedInputsStayImmutableAfterModelPaletteFontAndSourceChanges() throws {
        let terminal = view("\u{1b}[31mfirst 界e\u{301}👩🏽‍💻")
        let capture = MetalRenderFrameCapture()
        let before = try #require(capture.capture(terminal)),oldTexts = texts(before)
        let oldMaps = inputs(before).map { ($0.utf16Columns,$0.utf16Widths) }
        let oldColors = inputs(before).flatMap { input in
            (0..<input.attributedString.length).compactMap { input.attributedString.attribute(.foregroundColor,at:$0,effectiveRange:nil) as? NSColor }
        }
        #expect(!oldTexts.isEmpty)
        for input in inputs(before) {
            #expect(!(input.attributedString is NSMutableAttributedString))
            #expect(input.attributedString.attribute(.font,at:0,effectiveRange:nil) is NSFont)
        }
        #expect(oldColors.allSatisfy { $0.colorSpace == .sRGB })
        terminal.feed(text:"\r\u{1b}[2Ksecond\u{1b}]4;1;rgb:00/ff/00\u{7}")
        terminal.font = .monospacedSystemFont(ofSize:19,weight:.bold)
        terminal.getTerminal().resize(cols:25,rows:5)
        let after = try #require(capture.capture(terminal))
        #expect(texts(before) == oldTexts)
        for (input,map) in zip(inputs(before),oldMaps) {
            #expect(input.utf16Columns == map.0 && input.utf16Widths == map.1)
        }
        #expect(texts(after) != oldTexts)
        #expect(after.cacheEpoch > before.cacheEpoch)
    }

    @Test func unchangedFramesReuseRawDraftsAndPaletteInvalidationRefreshesThem() throws {
        let terminal = view("\u{1b}[31mhello")
        let capture = MetalRenderFrameCapture()
        let first = try #require(capture.capture(terminal)),builds = capture.draftBuilds
        let second = try #require(capture.capture(terminal))
        #expect(capture.draftBuilds == builds)
        #expect(first.rows.map(\.identity) == second.rows.map(\.identity))
        #expect(first.cacheEpoch == second.cacheEpoch)
        #expect(second.capturedAtNanoseconds >= first.capturedAtNanoseconds)
        terminal.feed(text:"\u{1b}]4;1;rgb:00/ff/00\u{7}")
        let recolored = try #require(capture.capture(terminal))
        #expect(capture.draftBuilds > builds)
        #expect(recolored.cacheEpoch > second.cacheEpoch)
        #expect(first.rows.map(\.identity) == recolored.rows.map(\.identity))
        let original = try #require(inputs(first).first?.attributedString.attribute(.foregroundColor,at:0,effectiveRange:nil) as? NSColor)
        let changed = try #require(inputs(recolored).first?.attributedString.attribute(.foregroundColor,at:0,effectiveRange:nil) as? NSColor)
        #expect(original != changed)
        #expect(capture.retainedDraftBytes <= 8*1024*1024)
    }

    @Test func rowIdentitiesSurviveInvalidationWithoutRetainingRowsOrReusingIDs() {
        let capture = MetalRenderFrameCapture()
        var previous: UInt64 = 0
        weak var retired: BufferLine?
        autoreleasepool {
            let line = BufferLine(cols:4)
            retired = line
            previous = capture.identity(for:line)
            capture.invalidate()
            #expect(capture.identity(for:line) == previous)
        }
        #expect(retired == nil)
        let replacement = BufferLine(cols:4),next = capture.identity(for:replacement)
        #expect(next > previous && next != 0)
        let otherCapture = MetalRenderFrameCapture()
        #expect(otherCapture.identity(for:replacement) == next)
        #expect(otherCapture.identity(for:BufferLine(cols:4)) > next)
    }

    @Test func typographyAndAppearanceInvalidateDraftsWithoutChangingCells() throws {
        let terminal = view("\u{1b}[1;3mTypography")
        terminal.nativeForegroundColor = .textColor
        terminal.appearance = NSAppearance(named:.aqua)
        let capture = MetalRenderFrameCapture(),first = try #require(capture.capture(terminal))
        let revision = terminal.getTerminal().buffer.lines[0].renderRevision
        terminal.configureTypography(lineHeight:Double(terminal.lineHeightMultiplier),characterSpacing:Double(terminal.characterSpacing),
                                     ligatures:true,useBold:false,useItalic:false,antialias:terminal.antialiasText)
        let normal = try #require(capture.capture(terminal))
        #expect(terminal.getTerminal().buffer.lines[0].renderRevision == revision)
        #expect(normal.cacheEpoch > first.cacheEpoch)
        let attr = try #require(inputs(normal).first?.attributedString.attributes(at:0,effectiveRange:nil))
        #expect(attr[.font] as? NSFont == terminal.fontSet.normal)
        #expect(attr[.ligature] as? Int == 1)
        let color = try #require(attr[.foregroundColor] as? NSColor),oldComponents = color.cgColor.components
        terminal.appearance = NSAppearance(named:.darkAqua)
        let dark = try #require(capture.capture(terminal))
        #expect(dark.cacheEpoch > normal.cacheEpoch)
        #expect(color.cgColor.components == oldComponents)
        #expect(color.colorSpace == .sRGB)
    }

    @Test func exactRowGeometryKeepsExtraOverhangAndDistinctFrameHeightBaseline() throws {
        let terminal = view()
        terminal.feed(text:(0..<40).map { "row\($0) 🦋" }.joined(separator:"\r\n"))
        let model = terminal.getTerminal(),cell = try #require(terminal.cellDimension)
        terminal.setFrameSize(CGSize(width:terminal.frame.width,height:cell.height*CGFloat(model.rows)))
        #expect(model.buffer.lines[model.buffer.lines.count-1].translateToString(characterProvider:model.getCharacter).contains("🦋"))
        model.buffer.yDisp = max(0,model.buffer.yBase-1)
        let capture = MetalRenderFrameCapture(),frame = try #require(capture.capture(terminal))
        #expect(frame.rows.count == model.rows+1)
        let extra = try #require(frame.rows.last)
        #expect(extra.rect.height == 0)
        if case .rawText = extra.content {} else { Issue.record("The overhang row must remain unshaped ordinary text") }
        terminal.setBoundsSize(CGSize(width:terminal.bounds.width,height:terminal.frame.height+7))
        let changed = try #require(capture.capture(terminal)),row = try #require(changed.rows.first)
        #expect(changed.geometry.frameHeight != changed.geometry.bounds.height)
        let font = terminal.fontSet.normal,descent = CTFontGetDescent(font),leading = CTFontGetLeading(font)
        let offset = ceil(descent+leading)+floor((cell.height-ceil(CTFontGetAscent(font)+descent+leading))/2)
        #expect(row.baseline == terminal.frame.height-cell.height+offset)
        #expect(row.rect.maxY == ceil(terminal.bounds.height*changed.geometry.scale)/changed.geometry.scale)
    }

    @Test func synchronizedDisplayAndSelectionAreCapturedRatherThanReadLater() throws {
        let terminal = view("before")
        let capture = MetalRenderFrameCapture()
        let first = try #require(capture.capture(terminal)),before = texts(first)
        terminal.feed(text:"\u{1b}[?2026h\r\u{1b}[2Kafter")
        let frozen = try #require(capture.capture(terminal))
        #expect(texts(frozen) == before)
        terminal.feed(text:"\u{1b}[?2026l")
        terminal.selection.setSoftStart(bufferPosition:Position(col:0,row:0))
        terminal.selection.dragExtend(bufferPosition:Position(col:3,row:0))
        let selected = try #require(capture.capture(terminal))
        #expect(texts(selected) != before)
        #expect(selected.rows.first?.selection != nil)
        #expect(first.rows.first?.selection == nil)
    }

    @Test func customRowsOwnFrozenPixelsAndBudgetsRejectBeforeAllocation() throws {
        let terminal = view("a▀b")
        let capture = MetalRenderFrameCapture(maximumDraftBytes:1024*1024)
        let frame = try #require(capture.capture(terminal))
        let row = try #require(frame.rows.first)
        guard case .raster(let image) = row.content else { Issue.record("Custom row needs main-thread raster fallback");return }
        let original = try #require(image.dataProvider?.data) as Data
        terminal.feed(text:"\r\u{1b}[2Kdifferent")
        _ = capture.capture(terminal)
        #expect((image.dataProvider!.data! as Data) == original)
        #expect(frame.estimatedBytes <= MetalRenderFrame.maximumEstimatedBytes)
        #expect(capture.retainedDraftBytes <= 1024*1024)
        terminal.feed(text:"\r▀")
        let rejected = MetalRenderFrameCapture(maximumBitmapBytes:1)
        #expect(rejected.capture(terminal) == nil)
        #expect(rejected.bitmapAllocations == 0 && rejected.retainedDraftBytes == 0)
        #expect(MetalRenderFrameCapture.bitmapByteCount(width:Int.max,height:2,limit:Int.max) == nil)
        #expect(MetalRenderFrameCapture.bitmapByteCount(width:4,height:4,limit:63) == nil)
        #expect(MetalRenderFrameCapture.bitmapByteCount(width:4,height:4,limit:64) == 64)
        let noText = MetalRenderFrameCapture(maximumTextBytes:1)
        #expect(noText.capture(terminal) == nil)
        #expect(noText.retainedDraftBytes == 0 && noText.bitmapAllocations == 0)
    }

    @Test func frozenPaintPreservesCoreTextContextAcrossEquivalentColorBoundaries() {
        let font = NSFont(name:"Times New Roman",size:20) ?? .systemFont(ofSize:20)
        let dynamic = NSColor(name:nil) { _ in NSColor(srgbRed:1,green:0,blue:0,alpha:1) }
        let fixed = NSColor(srgbRed:1,green:0,blue:0,alpha:1)
        for text in ["fi", "ffi", "العربية", "e\u{301}👩🏽‍💻"] {
            for admit in [false,true] {
                let original = NSMutableAttributedString(string:text,attributes:[.font:font,.ligature:1,.foregroundColor:dynamic])
                original.addAttribute(.foregroundColor,value:admit ? NSColor.blue:fixed,range:NSRange(location:1,length:original.length-1))
                let columns = Array(0..<original.length)
                let input = ViewLineSegmentInput(column:0,characterCount:text.count,attributedString:original,
                                                 utf16Columns:columns,utf16Widths:Array(repeating:1,count:columns.count),cellWidth:8)
                let frozen = MetalRenderFrameCapture.frozenInput(input)
                if !admit {
                    #expect(frozen == nil)
                    continue
                }
                guard let frozen else { Issue.record("Distinct RGB boundaries should remain safe to freeze");continue }
                let native = input.prepare().runs,worker = frozen.prepare().runs
                #expect(native.count == worker.count)
                for (a,b) in zip(native,worker) {
                    #expect(a.glyphs == b.glyphs && a.positions == b.positions)
                    #expect(a.font == b.font && a.startColumn == b.startColumn && a.endColumn == b.endColumn)
                }
                #expect(!(frozen.attributedString is NSMutableAttributedString))
            }
        }
    }

    @Test func equalRGBBoundaryFallbackOwnsTheOriginalNativeGlyphsAndContext() throws {
        let terminal = view()
        terminal.font = NSFont(name:"Times New Roman",size:20) ?? .systemFont(ofSize:20)
        terminal.configureTypography(lineHeight:1,characterSpacing:0,ligatures:true,useBold:true,useItalic:true)
        terminal.nativeForegroundColor = NSColor(name:nil) { _ in NSColor(srgbRed:1,green:0,blue:0,alpha:1) }
        terminal.feed(text:"f\u{1b}[38;2;255;0;0mi")
        let capture = MetalRenderFrameCapture(),frame = try #require(capture.capture(terminal))
        let row = try #require(frame.rows.first)
        guard case .preparedText(let segments,_) = row.content else {
            Issue.record("Coalescing paints must preserve the independent native shaping context");return
        }
        let model = terminal.getTerminal()
        let native = terminal.buildAttributedString(row:row.sourceRow,line:model.displayBuffer.lines[row.sourceRow],cols:model.displayBuffer.cols)
        #expect(segments.count == native.segments.count)
        for (a,b) in zip(segments,native.segments) {
            #expect(!(a.attributedString is NSMutableAttributedString))
            #expect(a.utf16Columns == b.utf16Columns && a.utf16Widths == b.utf16Widths)
            #expect(a.runs.count == b.runs.count)
            for (actual,expected) in zip(a.runs,b.runs) {
                #expect(actual.glyphs == expected.glyphs && actual.positions == expected.positions)
                #expect(actual.font == expected.font && actual.startColumn == expected.startColumn && actual.endColumn == expected.endColumn)
                #expect((actual.attributes[.foregroundColor] as? NSColor)?.colorSpace == .sRGB)
            }
        }
        let preparations = capture.mainPreparedSegments
        #expect(preparations > 0 && capture.bitmapAllocations == 0)
        _ = capture.capture(terminal)
        #expect(capture.mainPreparedSegments == preparations)
        let ownedGlyphs = segments.flatMap { $0.runs.flatMap(\.glyphs) }
        terminal.feed(text:"\rchanged")
        #expect(segments.flatMap { $0.runs.flatMap(\.glyphs) } == ownedGlyphs)
    }

    @Test func preparedGlyphStorageIsIncludedInTheFrameBudgetBeforeAdmission() {
        let terminal = view()
        terminal.nativeForegroundColor = NSColor(name:nil) { _ in NSColor(srgbRed:1,green:0,blue:0,alpha:1) }
        let columns = terminal.getTerminal().cols
        terminal.feed(text:(0..<columns).map { $0%2 == 0 ? "\u{1b}[39mf":"\u{1b}[38;2;255;0;0mi" }.joined())
        // Raw construction fits; the many retained native glyph/attribute runs
        // exceed the remaining estimate and must be rejected before caching.
        let capture = MetalRenderFrameCapture(maximumTextBytes:columns*600)
        #expect(capture.capture(terminal) == nil)
        #expect(capture.mainPreparedSegments > 0)
        #expect(capture.retainedDraftBytes == 0 && capture.bitmapAllocations == 0)
    }

    @Test func dynamicPaintProviderReentryCannotPublishMixedModelGenerations() throws {
        let terminal = view("original")
        var armed = false
        let color = NSColor(name:nil) { [weak terminal] _ in
            if armed { armed = false;terminal?.feed(text:"\r\u{1b}[2Kreentered") }
            return .red
        }
        terminal.nativeForegroundColor = color
        let capture = MetalRenderFrameCapture()
        armed = true
        #expect(capture.capture(terminal) == nil)
        let complete = try #require(capture.capture(terminal))
        #expect(texts(complete).first?.hasPrefix("reentered") == true)
    }

    @Test func cachedStylesFollowResolvedDynamicPaintAcrossFrames() throws {
        let terminal = view("original")
        var paint = NSColor(srgbRed:1,green:0,blue:0,alpha:1)
        terminal.nativeForegroundColor = NSColor(name:nil) { _ in paint }
        let capture = MetalRenderFrameCapture()
        func foreground(_ frame: MetalRenderFrame) throws -> NSColor {
            let input = try #require(inputs(frame).first)
            return try #require(input.attributedString.attribute(.foregroundColor,at:0,effectiveRange:nil) as? NSColor)
        }
        let first = try #require(capture.capture(terminal)),epoch = capture.cacheEpoch
        #expect(try foreground(first) == NSColor(srgbRed:1,green:0,blue:0,alpha:1))
        paint = NSColor(srgbRed:0,green:1,blue:0,alpha:1)
        terminal.feed(text:"\rchanged")
        let second = try #require(capture.capture(terminal))
        #expect(capture.cacheEpoch > epoch)
        #expect(try foreground(second) == paint)
        #expect(try foreground(first) == NSColor(srgbRed:1,green:0,blue:0,alpha:1))
    }

    @Test func retainedStylesAreBoundedByCacheBudgetAndExplicitlyInvalidated() throws {
        let terminal = view("initial"),capture = MetalRenderFrameCapture(maximumDraftBytes:4*4096)
        for value in 0..<30 {
            terminal.feed(text:"\r\u{1b}[38;2;\(value);91;163mchanged-\(value)\u{1b}[0m")
            #expect(capture.capture(terminal) != nil)
            #expect(capture.retainedStyleCount <= 4)
        }
        #expect(capture.retainedStyleCount > 0)
        capture.invalidate()
        #expect(capture.retainedStyleCount == 0)
        let uncached = MetalRenderFrameCapture(maximumDraftBytes:0)
        #expect(uncached.capture(terminal) != nil)
        #expect(uncached.retainedStyleCount == 0)
    }

    @Test func shortUnderlineInWideTextDoesNotForceClippedRasterFallback() throws {
        let terminal = TerminalView(frame:CGRect(x:0,y:0,width:3200,height:120),font:NSFont(name:"Menlo",size:14))
        terminal.feed(text:"\u{1b}[4m🦋\u{1b}[0m"+String(repeating:"x",count:300))
        let capture = MetalRenderFrameCapture(),frame = try #require(capture.capture(terminal))
        guard case .rawText = try #require(frame.rows.first).content else {
            Issue.record("A short underline must retain ordinary text and foreground overhang");return
        }
        #expect(capture.bitmapAllocations == 0)
    }

    @Test func preparedUnderlinePreflightUsesOriginalColorRunBoundaries() throws {
        let terminal = view(),cell = try #require(terminal.cellDimension),scale = terminal.backingScaleFactor()
        let span = max(2,Int(1800/(cell.width*scale)))
        terminal.setFrameSize(CGSize(width:CGFloat(span*2+8)*cell.width,height:terminal.frame.height))
        terminal.nativeForegroundColor = NSColor(name:nil) { _ in NSColor(srgbRed:1,green:0,blue:0,alpha:1) }
        terminal.feed(text:"\u{1b}[4m"+String(repeating:"f",count:span-2)+"🦋\u{1b}[38;2;255;0;0m"+String(repeating:"x",count:span))
        let capture = MetalRenderFrameCapture(),frame = try #require(capture.capture(terminal))
        guard case .preparedText = try #require(frame.rows.first).content else {
            Issue.record("Normalized metadata must not merge original short underline runs for atlas preflight");return
        }
        #expect(capture.bitmapAllocations == 0 && capture.mainPreparedSegments > 0)
    }

    @Test(arguments:["🦋▀","\u{1b}#6🦋"])
    func mixedOffscreenTextRequestsFullNativeFallbackInsteadOfDroppingOverhang(lastRow: String) throws {
        let terminal = view(),model = terminal.getTerminal(),cell = try #require(terminal.cellDimension)
        terminal.feed(text:(0..<39).map { "row\($0)" }.joined(separator:"\r\n")+"\r\n"+lastRow)
        terminal.setFrameSize(CGSize(width:terminal.frame.width,height:cell.height*CGFloat(model.rows)))
        model.buffer.yDisp = max(0,model.buffer.yBase-1)
        let capture = MetalRenderFrameCapture()
        #expect(capture.capture(terminal) == nil)
    }
}
#endif
