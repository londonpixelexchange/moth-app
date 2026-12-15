#if os(macOS)
import AppKit
import CoreText
import Testing
@testable import SwiftTerm

@MainActor
@Suite(.serialized)
struct MetalTextSnapshotTests {
    private func view(_ text: String) -> TerminalView {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:800,height:160),font:NSFont(name:"Menlo",size:14))
        view.configureTypography(lineHeight:1,characterSpacing:0,ligatures:true,useBold:true,useItalic:true)
        view.feed(text:text)
        return view
    }
    private func snapshot(_ view: TerminalView) throws -> MetalTextSnapshot {
        let model = view.getTerminal(),buffer = model.displayBuffer
        guard case .text(let snapshot) = view.captureMetalTextRow(row:buffer.yDisp,line:buffer.lines[buffer.yDisp],cols:buffer.cols,maximumBytes:16*1024*1024) else {
            throw SnapshotFailure.notRaw
        }
        return snapshot
    }
    private enum SnapshotFailure: Error { case notRaw }

    private func compare(_ actual: [ViewLineSegmentInput],_ expected: ViewLineInfo) {
        #expect(actual.count == expected.segments.count)
        for (input,old) in zip(actual,expected.segments) {
            #expect(input.column == old.column && input.characterCount == old.characterCount)
            #expect(Array(input.attributedString.string.utf16) == Array(old.attributedString.string.utf16))
            #expect(input.utf16Columns == old.utf16Columns && input.utf16Widths == old.utf16Widths)
            let normalized = MetalRenderFrameCapture.frozenInput(ViewLineSegmentInput(column:old.column,characterCount:old.characterCount,
                attributedString:old.attributedString,utf16Columns:old.utf16Columns,utf16Widths:old.utf16Widths,cellWidth:input.cellWidth))
            #expect(normalized != nil)
            if let normalized { #expect(input.attributedString.isEqual(to:normalized.attributedString)) }
            let runs = input.prepare().runs
            #expect(runs.count == old.runs.count)
            for (new,original) in zip(runs,old.runs) {
                #expect(new.glyphs == original.glyphs && new.positions == original.positions)
                #expect(new.font == original.font && new.startColumn == original.startColumn && new.endColumn == original.endColumn)
            }
        }
    }

    @Test(arguments:["ASCII 0123 fi ffi", "  λ界 café → 🦋 mixed Unicode", "e\u{301}👩🏽‍💻🇬🇧\u{FE0F} العربية हिन्दी",
                      "\u{1b}[31mred\u{1b}[0m plain \u{1b}[4:3;38;2;11;99;201munder\u{1b}[0m suffix",
                      "\u{1b}]8;;https://example.com\u{1b}\\link 界\u{1b}]8;;\u{1b}\\ end",
                      "  \u{1b}[44m  \u{1b}[0m\u{1b}[9m \u{1b}[0m text  "])
    func completeContextMatchesIndependentNativeBuilder(text: String) throws {
        let terminal = view(text),model = terminal.getTerminal()
        if terminal.bidiLayout(line:model.buffer.lines[model.buffer.yDisp],cols:model.cols) != nil {
            let frame = try #require(MetalRenderFrameCapture().capture(terminal))
            let row = try #require(frame.rows.first)
            guard case .text(let inputs,_) = row.content else { Issue.record("Bidi requires complete text inputs"); return }
            compare(inputs,terminal.buildAttributedString(row:model.buffer.yDisp,line:model.buffer.lines[model.buffer.yDisp],cols:model.cols))
            return
        }
        let packet = try snapshot(terminal)
        let native = terminal.buildAttributedString(row:model.displayBuffer.yDisp,line:model.displayBuffer.lines[model.displayBuffer.yDisp],cols:model.cols)
        compare(try #require(packet.makeInputs()),native)
        #expect(packet.estimatedBytes <= 16*1024*1024)
        for style in packet.styles {
            for key in [NSAttributedString.Key.foregroundColor,.backgroundColor,.underlineColor,.strikethroughColor,.selectionBackgroundColor] {
                if let color = style.attributes[key] as? NSColor { #expect(color.colorSpace == .sRGB) }
            }
        }
    }

    @Test(arguments:["ordinary", "a\u{1b}[31mb\u{1b}[0mc", "界🦋e\u{301}"])
    func completeRowsHonorExactBudgetAndOwnImmutableInputs(text: String) throws {
        let terminal = view(text),model = terminal.getTerminal()
        let packet = try snapshot(terminal)
        let buffer = model.displayBuffer,row = buffer.yDisp,line = buffer.lines[row]
        guard case .text(let exact) = terminal.captureMetalTextRow(row:row,line:line,cols:buffer.cols,maximumBytes:packet.estimatedBytes)
        else { Issue.record("Exact row budget must fit"); return }
        let inputs = try #require(exact.makeInputs())
        compare(inputs,terminal.buildAttributedString(row:row,line:line,cols:buffer.cols))
        guard case .rejected = terminal.captureMetalTextRow(row:row,line:line,cols:buffer.cols,maximumBytes:packet.estimatedBytes-1)
        else { Issue.record("The final cell must fit the row budget"); return }
        let original = inputs.map { $0.attributedString.string }
        terminal.feed(text:"\r\u{1b}[2Knew")
        #expect(inputs.map { $0.attributedString.string } == original)
    }

    @Test(arguments:[false,true]) func byteSpansPreserveSelectionsAcrossPrefixAndBlankTail(decorated: Bool) throws {
        let terminal = view(""),model = terminal.getTerminal()
        model.resize(cols:96,rows:4)
        model.buffer.lines[0].clear(with:CharData.defaultAttr)
        terminal.feed(text:(decorated ? "\u{1b}[4;9m":"")+"\u{1b}[38;2;11;99;201m   ASCII fi ffi selected prefix\u{1b}[0m")
        terminal.selection.setSoftStart(bufferPosition:Position(col:1,row:0))
        terminal.selection.dragExtend(bufferPosition:Position(col:60,row:0))
        let packet = try snapshot(terminal)
        compare(try #require(packet.makeInputs()),terminal.buildAttributedString(row:0,line:model.buffer.lines[0],cols:model.cols))
    }

    @Test(arguments:[0,2,3,4,8,12]) func compactUnicodeSpansPreserveWideSelectionsAndCompounds(start: Int) throws {
        let terminal = view(""),model = terminal.getTerminal()
        model.resize(cols:96,rows:4)
        model.buffer.lines[0].clear(with:CharData.defaultAttr)
        terminal.feed(text:"\u{1b}[4;38;2;11;99;201m  界 café 🦋 fi e\u{301} → suffix\u{1b}[0m")
        terminal.selection.setSoftStart(bufferPosition:Position(col:start,row:0))
        terminal.selection.dragExtend(bufferPosition:Position(col:start+5,row:0))
        let packet = try snapshot(terminal)
        compare(try #require(packet.makeInputs()),terminal.buildAttributedString(row:0,line:model.buffer.lines[0],cols:model.cols))
        #expect(!packet.compounds.isEmpty)
    }

    @Test func rawScalarsDoNotCreateCompoundStringsAndStyleSlotsFollowRuns() throws {
        let terminal = view("0123456789 λ界 café → 🦋"),packet = try snapshot(terminal)
        #expect(packet.compounds.isEmpty)
        #expect(packet.styles.count == 1)
        #expect(packet.cells.allSatisfy { $0.compound == -1 })
        let styled = view("\u{1b}[31mred\u{1b}[32mgreen\u{1b}[31mred"),other = try snapshot(styled)
        #expect(other.styles.count == 4) // three written styles plus default blank tail
        let coalesced = view("")
        coalesced.configureTypography(lineHeight:1,characterSpacing:0,ligatures:true,useBold:false,useItalic:false)
        coalesced.feed(text:"f\u{1b}[1mi\u{1b}[0m")
        let same = try snapshot(coalesced)
        #expect(same.styles.count == 1)
        compare(try #require(same.makeInputs()),coalesced.buildAttributedString(row:0,line:coalesced.getTerminal().buffer.lines[0],cols:coalesced.getTerminal().cols))
    }

    @Test func sharedFrameStylesPreserveNativeRunsAcrossRowsAndSelection() throws {
        let terminal = view(""),model = terminal.getTerminal()
        model.resize(cols:48,rows:4)
        terminal.configureTypography(lineHeight:1,characterSpacing:0,ligatures:true,useBold:false,useItalic:false)
        terminal.feed(text:"\u{1b}[31mred\u{1b}[0m plain 界\r\n" +
            "fi\u{1b}[1mfi\u{1b}[0m \u{1b}[31mred\u{1b}[0m\r\n" +
            "\u{1b}]8;;https://example.test\u{1b}\\link\u{1b}]8;;\u{1b}\\ \u{1b}[31mred\u{1b}[0m")
        terminal.selection.setSoftStart(bufferPosition:Position(col:2,row:1))
        terminal.selection.dragExtend(bufferPosition:Position(col:7,row:1))
        let styles = MetalTextCaptureStyles<TerminalView.CellRunKey>()
        for row in 0..<3 {
            guard case .text(let packet) = terminal.captureMetalTextRow(row:row,line:model.buffer.lines[row],cols:model.cols,maximumBytes:16*1024*1024,captureStyles:styles) else {
                Issue.record("Shared styles must preserve the ordinary text path");return
            }
            compare(try #require(packet.makeInputs()),terminal.buildAttributedString(row:row,line:model.buffer.lines[row],cols:model.cols))
        }
    }

    @Test func ownedCompoundTextAndMapsOutliveSourceMutation() throws {
        let terminal = view("e\u{301}👩🏽‍💻"),packet = try snapshot(terminal)
        #expect(!packet.compounds.isEmpty)
        let original = try #require(packet.makeInputs()).map { ($0.attributedString.string,$0.utf16Columns,$0.utf16Widths) }
        terminal.feed(text:"\r\u{1b}[2Kreplaced")
        terminal.font = .systemFont(ofSize:30)
        let after = try #require(packet.makeInputs())
        for (input,old) in zip(after,original) {
            #expect(input.attributedString.string == old.0 && input.utf16Columns == old.1 && input.utf16Widths == old.2)
        }
    }

    @Test func selectionOverWideCellsAndLeadingBlankBackgroundsMatchNative() throws {
        let terminal = view("  界 text"),model = terminal.getTerminal()
        terminal.selection.setSoftStart(bufferPosition:Position(col:3,row:0))
        terminal.selection.dragExtend(bufferPosition:Position(col:7,row:0))
        let packet = try snapshot(terminal)
        compare(try #require(packet.makeInputs()),terminal.buildAttributedString(row:0,line:model.buffer.lines[0],cols:model.cols))
        #expect(packet.cells.first?.column == 2)
        #expect(packet.cellBackgrounds.first?.column == 0)
    }

    @Test func blinkTransformRetainsBackgroundAndSelectionWhileRemovingDecorations() {
        let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:14),.foregroundColor:NSColor.red,
            .backgroundColor:NSColor.blue,.underlineStyle:1,.underlineColor:NSColor.green,.strikethroughStyle:1]
        let hidden = MetalTextSnapshot.attributes(attrs,selected:true,selectionColor:.yellow,hidden:true)
        #expect(hidden[.underlineStyle] == nil && hidden[.strikethroughStyle] == nil)
        #expect(hidden[.backgroundColor] as? NSColor == .blue)
        #expect(hidden[.selectionBackgroundColor] as? NSColor == .yellow)
        #expect(hidden[.underlineColor] as? NSColor == .green)
    }

    @Test func budgetsRejectAndSpecialContextsUseLegacyFallback() throws {
        let terminal = view("text"),model = terminal.getTerminal(),line = model.buffer.lines[0]
        if case .rejected = terminal.captureMetalTextRow(row:0,line:line,cols:model.cols,maximumBytes:64) {} else { Issue.record("Small budgets must reject") }
        let huge = BufferLine(cols:Int.max/2)
        if case .rejected = terminal.captureMetalTextRow(row:0,line:huge,cols:huge.count,maximumBytes:Int.max) {} else { Issue.record("Lazy blank rows must reject before an unbounded scan") }
        for text in ["▀", "\u{10EEEE}", "\u{1b}#6wide"] {
            let special = view(text),buffer = special.getTerminal().buffer
            if case .fallback = special.captureMetalTextRow(row:0,line:buffer.lines[0],cols:buffer.cols,maximumBytes:16*1024*1024) {} else { Issue.record("Unsupported drawing must retain the legacy path") }
        }
    }

    @Test func malformedPacketsRejectBeforeDerivedAllocationOrCompoundAppend() throws {
        let terminal = view("text"),valid = try snapshot(terminal)
        func changed(units: Int,bytes: Int,compounds: [String]? = nil,cells: [MetalTextSnapshot.Cell]? = nil) -> MetalTextSnapshot {
            MetalTextSnapshot(cells:cells ?? valid.cells,compounds:compounds ?? valid.compounds,styles:valid.styles,
                cellWidth:valid.cellWidth,utf16Count:units,estimatedBytes:bytes,cellBackgrounds:valid.cellBackgrounds,uniformBackground:nil)
        }
        #expect(changed(units:Int.max,bytes:Int.max).makeInputs() == nil)
        #expect(changed(units:valid.utf16Count,bytes:1).makeInputs() == nil)
        let cell = MetalTextSnapshot.Cell(scalar:0,column:0,width:1,style:0,compound:0)
        #expect(changed(units:1,bytes:1024,compounds:["too long"],cells:[cell]).makeInputs() == nil)
    }

    @Test func normalizationBoundaryChangeAndOversizedUnderlineFallBackButShortUnderlineStaysRaw() throws {
        let boundary = view("")
        boundary.nativeForegroundColor = NSColor(name:nil) { _ in NSColor(srgbRed:1,green:0,blue:0,alpha:1) }
        boundary.feed(text:"f\u{1b}[38;2;255;0;0mi")
        let model = boundary.getTerminal()
        if case .fallback = boundary.captureMetalTextRow(row:0,line:model.buffer.lines[0],cols:model.cols,maximumBytes:16*1024*1024) {} else { Issue.record("Paint normalization must preserve original shaping boundaries") }
        let wide = TerminalView(frame:CGRect(x:0,y:0,width:4000,height:120),font:NSFont(name:"Menlo",size:14))
        wide.feed(text:"\u{1b}[4m🦋\u{1b}[0m"+String(repeating:"x",count:300))
        _ = try snapshot(wide)
        wide.feed(text:"\r\u{1b}[2K\u{1b}[4m"+String(repeating:"x",count:300))
        let buffer = wide.getTerminal().buffer
        if case .fallback = wide.captureMetalTextRow(row:0,line:buffer.lines[0],cols:buffer.cols,maximumBytes:16*1024*1024) {} else { Issue.record("Oversized decoration requires the legacy raster path") }
    }
}
#endif
