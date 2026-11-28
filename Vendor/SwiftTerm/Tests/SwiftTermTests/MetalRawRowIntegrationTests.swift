#if os(macOS)
import AppKit
import CoreText
import Testing
@testable import SwiftTerm

@MainActor
@Suite(.serialized)
struct MetalRawRowIntegrationTests {
    private enum FixtureError: Error { case expectedRawText }
    private final class ColorProbe {
        private let lock = NSLock()
        private var workerResolutions = 0
        func color() -> NSColor {
            lock.lock()
            if !Thread.isMainThread { workerResolutions += 1 }
            lock.unlock()
            return NSColor(srgbRed:0.2,green:0.7,blue:0.4,alpha:1)
        }
        var offMainCalls: Int {
            lock.lock();defer { lock.unlock() }
            return workerResolutions
        }
    }
    private final class WorkerResult {
        private let lock = NSLock()
        private var stored: (inputs:[ViewLineSegmentInput],prepared:[ViewLineSegment])?
        func set(_ value: (inputs:[ViewLineSegmentInput],prepared:[ViewLineSegment])?) {
            lock.lock();stored = value;lock.unlock()
        }
        var value: (inputs:[ViewLineSegmentInput],prepared:[ViewLineSegment])? {
            lock.lock();defer { lock.unlock() };return stored
        }
    }

    private func view(_ text: String) -> TerminalView {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:640,height:240),font:NSFont(name:"Menlo",size:14))
        view.getTerminal().resize(cols:40,rows:3)
        view.configureTypography(lineHeight:1,characterSpacing:0,ligatures:true,useBold:true,useItalic:true)
        view.getTerminal().feed(text:text)
        return view
    }

    private func raw(_ frame: MetalRenderFrame) throws -> MetalTextSnapshot {
        let row = try #require(frame.rows.first(where: { $0.visibleRow == 0 }))
        guard case .rawText(let snapshot) = row.content else {
            Issue.record("Ordinary first-row text must use the raw worker packet")
            throw FixtureError.expectedRawText
        }
        return snapshot
    }

    private func buildOnWorker(_ snapshot: MetalTextSnapshot) -> (inputs:[ViewLineSegmentInput],prepared:[ViewLineSegment])? {
        let result = WorkerResult(),done = DispatchSemaphore(value:0)
        DispatchQueue(label:"SwiftTerm.RawRowIntegrationTest").async {
            defer { done.signal() }
            #expect(!Thread.isMainThread)
            guard let inputs = snapshot.makeInputs() else { return }
            result.set((inputs,inputs.map { $0.prepare() }))
        }
        guard done.wait(timeout:.now()+5) == .success else {
            Issue.record("Pure worker construction did not finish without a main callback")
            return nil
        }
        return result.value
    }

    private func expectEquivalent(_ actual: (inputs:[ViewLineSegmentInput],prepared:[ViewLineSegment]),
                                  _ native: [ViewLineSegment]) {
        #expect(actual.inputs.count == native.count)
        #expect(actual.prepared.count == native.count)
        for (input,expected) in zip(actual.inputs,native) {
            #expect(!(input.attributedString is NSMutableAttributedString))
            #expect(Array(input.attributedString.string.utf16) == Array(expected.attributedString.string.utf16))
            #expect(input.column == expected.column && input.characterCount == expected.characterCount)
            #expect(input.utf16Columns == expected.utf16Columns)
            #expect(input.utf16Widths == expected.utf16Widths)
        }
        for (segment,expected) in zip(actual.prepared,native) {
            #expect(segment.runs.count == expected.runs.count)
            for (run,reference) in zip(segment.runs,expected.runs) {
                #expect(run.glyphs == reference.glyphs)
                #expect(run.positions == reference.positions)
                #expect(run.startColumn == reference.startColumn && run.endColumn == reference.endColumn)
                #expect(run.font.fontName == reference.font.fontName)
                for key in [NSAttributedString.Key.foregroundColor,.backgroundColor,.selectionBackgroundColor,.underlineColor,.strikethroughColor] {
                    let captured = run.attributes[key] as? NSColor
                    let original = (reference.attributes[key] as? NSColor).map(MetalRenderFrameCapture.frozenColor)
                    #expect(captured == original)
                }
            }
        }
    }

    @Test func workerBuildPreservesNativeContextAfterSourcePaletteAndFontMutation() throws {
        let terminal = view("   ÅÅ A\u{30a} office 界e\u{301}👩🏽‍💻\u{1b}]8;;https://example.test\u{1b}\\URL\u{1b}]8;;\u{1b}\\  ")
        let model = terminal.getTerminal(),row = model.displayBuffer.yDisp
        let native = terminal.buildAttributedString(row:row,line:model.displayBuffer.lines[row],cols:model.cols).segments
        let capture = MetalRenderFrameCapture(),frame = try #require(capture.capture(terminal)),snapshot = try raw(frame)
        #expect(capture.mainPreparedSegments == 0)
        #expect(!snapshot.compounds.isEmpty)
        #expect(snapshot.cells.first?.column == 3)
        terminal.feed(text:"\r\u{1b}[2Kchanged\u{1b}]4;1;rgb:00/ff/00\u{7}")
        terminal.font = .monospacedSystemFont(ofSize:19,weight:.bold)
        let actual = try #require(buildOnWorker(snapshot))
        expectEquivalent(actual,native)
        #expect(actual.inputs.first?.attributedString.string.contains("URL") == true)
    }

    @Test func packetOutlivesTerminalAndNeverResolvesDynamicPaintOnWorker() async throws {
        let probe = ColorProbe()
        weak var retiredView: TerminalView?,retiredModel: Terminal?
        let frame = try autoreleasepool { () throws -> MetalRenderFrame in
            let terminal = view("owned e\u{301}👩🏽‍💻")
            terminal.nativeForegroundColor = NSColor(name:nil) { _ in probe.color() }
            retiredView = terminal;retiredModel = terminal.getTerminal()
            return try #require(MetalRenderFrameCapture().capture(terminal))
        }
        // Color changes queue an existing delayed main display callback that
        // retains the view. Let that UI ownership retire before testing the
        // independently retained packet; a packet owner cycle still fails.
        for _ in 0..<100 {
            if retiredView == nil && retiredModel == nil { break }
            try await Task.sleep(nanoseconds:10_000_000)
        }
        #expect(retiredView == nil && retiredModel == nil)
        let snapshot = try raw(frame),actual = try #require(buildOnWorker(snapshot))
        #expect(!snapshot.compounds.isEmpty)
        #expect(actual.inputs.first?.attributedString.string.hasPrefix("owned e\u{301}👩🏽‍💻") == true)
        #expect(probe.offMainCalls == 0)
        #expect(frame.rows.first?.identity != 0)
    }

    @Test func frameDraftReuseAndSelectionInvalidateOnlyTheRelevantRawContent() throws {
        let terminal = view("office 界e\u{301}"),capture = MetalRenderFrameCapture()
        let first = try #require(capture.capture(terminal)),builds = capture.draftBuilds
        let second = try #require(capture.capture(terminal))
        #expect(capture.draftBuilds == builds)
        #expect(first.rows.first?.identity == second.rows.first?.identity)
        terminal.selection.setSoftStart(bufferPosition:Position(col:0,row:0))
        terminal.selection.dragExtend(bufferPosition:Position(col:8,row:0))
        let selected = try #require(capture.capture(terminal))
        #expect(capture.draftBuilds > builds)
        #expect(first.rows.first?.revision == selected.rows.first?.revision)
        #expect(first.rows.first?.selection == nil && selected.rows.first?.selection != nil)
        let original = try #require(buildOnWorker(try raw(first)))
        let changed = try #require(buildOnWorker(try raw(selected)))
        #expect(original.inputs.map { $0.attributedString.string } == changed.inputs.map { $0.attributedString.string })
        #expect(original.prepared.flatMap(\.runs).allSatisfy { $0.attributes[.selectionBackgroundColor] == nil })
        #expect(changed.prepared.flatMap(\.runs).contains { $0.attributes[.selectionBackgroundColor] != nil })
    }

    @Test func frameBudgetIncludesRawStorageAndDerivedWorkerMapsBeforeAdmission() throws {
        let terminal = view("budget 界e\u{301}👩🏽‍💻"),normal = MetalRenderFrameCapture()
        let frame = try #require(normal.capture(terminal)),snapshot = try raw(frame)
        let minimumRaw = snapshot.cells.count*MemoryLayout<MetalTextSnapshot.Cell>.stride
        let minimumDerived = snapshot.utf16Count*(MemoryLayout<UInt16>.stride+2*MemoryLayout<Int>.stride)
        let minimumCompounds = snapshot.compounds.reduce(0) { $0+$1.utf16.count*MemoryLayout<UInt16>.stride }
        #expect(snapshot.estimatedBytes >= minimumRaw+minimumDerived+minimumCompounds)
        let constrained = MetalRenderFrameCapture(maximumTextBytes:snapshot.estimatedBytes-1)
        #expect(constrained.capture(terminal) == nil)
        #expect(constrained.retainedDraftBytes == 0)
        #expect(constrained.bitmapAllocations == 0 && constrained.mainPreparedSegments == 0)
        #expect(normal.capture(terminal) != nil)
    }

    @Test func mismatchedModelRowsCaptureOnlyNativeVisibleRowsAndOneOverhangRow() throws {
        let terminal = view("geometry"),dimension = try #require(terminal.cellDimension)
        terminal.setFrameSize(CGSize(width:terminal.frame.width,height:dimension.height*4))
        let model = terminal.getTerminal()
        model.resize(cols:40,rows:5000)
        #expect(model.rows == 5000)
        let buffer = model.displayBuffer
        let visible = Int(floor(terminal.bounds.height/dimension.height))
        let expected = min(visible+1,buffer.lines.count-buffer.yDisp)
        buffer.lines[buffer.yDisp+visible][0] = CharData(attribute:.empty,code:0x1f98b,size:2)
        let frame = try #require(MetalRenderFrameCapture().capture(terminal))
        #expect(frame.rows.count == expected && frame.rows.count < model.rows)
        let edge = try #require(frame.rows.last)
        #expect(edge.visibleRow == visible && edge.rect.height == 0)
        if case .rawText(let packet) = edge.content {
            #expect(packet.cells.first?.scalar == 0x1f98b)
        } else {
            Issue.record("The native-inclusive extra row must retain ordinary glyph overhang")
        }
    }
}
#endif
