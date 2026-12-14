import Testing
@testable import SwiftTerm

final class SynchronizedOutputTests {
    private class TestDelegate: TerminalDelegate {
        func showCursor(source: Terminal) {}
        func hideCursor(source: Terminal) {}
        func setTerminalTitle(source: Terminal, title: String) {}
        func setTerminalIconTitle(source: Terminal, title: String) {}
        func windowCommand(source: Terminal, command: Terminal.WindowManipulationCommand) -> [UInt8]? { return nil }
        func sizeChanged(source: Terminal) {}
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
        func scrolled(source: Terminal, yDisp: Int) {}
        func linefeed(source: Terminal) {}
        func bufferActivated(source: Terminal) {}
        func bell(source: Terminal) {}
    }

    private func topLineText(from buffer: Buffer, terminal: Terminal? = nil) -> String {
        let characterProvider: ((CharData) -> Character)?
        if let terminal {
            characterProvider = { terminal.getCharacter(for: $0) }
        } else {
            characterProvider = nil
        }
        return buffer.translateBufferLineToString(
            lineIndex: buffer.yDisp,
            trimRight: true,
            startCol: 0,
            endCol: -1,
            skipNullCellsFollowingWide: true,
            characterProvider: characterProvider
        ).replacingOccurrences(of: "\u{0}", with: " ")
    }

    @Test func testSynchronizedOutputBlocksDisplayUntilReset() {
        let terminal = Terminal(
            delegate: TestDelegate(),
            options: TerminalOptions(cols: 20, rows: 5, scrollback: 0)
        )
        let esc = "\u{1b}"

        terminal.feed(text: "\(esc)[2J\(esc)[HOLD")
        #expect(topLineText(from: terminal.displayBuffer).hasPrefix("OLD"))

        terminal.feed(text: "\(esc)[?2026h")
        terminal.feed(text: "\(esc)[2J\(esc)[HNEW")

        #expect(topLineText(from: terminal.displayBuffer).hasPrefix("OLD"))
        #expect(topLineText(from: terminal.buffer).hasPrefix("NEW"))

        terminal.feed(text: "\(esc)[?2026l")
        #expect(topLineText(from: terminal.displayBuffer).hasPrefix("NEW"))
    }

    @Test func synchronizedOutputAfterEmptyPaneShrinks() {
        let terminal = Terminal(delegate: TestDelegate(),
                                options: TerminalOptions(cols: 80, rows: 30, scrollback: 10000))
        // An unused alternate screen retains its original backing capacity
        // when a horizontal split reduces the terminal height.
        terminal.resize(cols: 80, rows: 15)
        terminal.feed(text: "\u{1b}[?1049hOLD\u{1b}[?2026h\u{1b}[HNEW")
        #expect(topLineText(from: terminal.displayBuffer).hasPrefix("OLD"))
        #expect(topLineText(from: terminal.buffer).hasPrefix("NEW"))
        terminal.feed(text: "\u{1b}[?2026l")
        #expect(topLineText(from: terminal.displayBuffer).hasPrefix("NEW"))
    }

    @Test func snapshotPreservesWrappedRingWithDifferentCapacity() {
        let source = CircularBufferLineList(maxLength: 3)
        for value in 0..<5 {
            let line = BufferLine(cols: 1, fillData: CharData.Null)
            line[0] = CharData(attribute: .empty, code: Int32(65 + value), size: 1)
            source.push(line)
        }
        for capacity in [1, 6] {
            let copy = CircularBufferLineList(maxLength: capacity)
            copy.copySnapshot(from: source)
            #expect(copy.maxLength == source.maxLength)
            #expect(copy.count == 3)
            #expect(copy.getStartIndex() == source.getStartIndex())
            #expect((0..<3).map { copy[$0][0].code } == [67, 68, 69])
            source[0][0] = CharData(attribute: .empty, code: 90, size: 1)
            #expect(copy[0][0].code == 67)
            source[0][0] = CharData(attribute: .empty, code: 67, size: 1)
        }
    }

    @Test func successiveLargeSnapshotsPreserveEditsRotationAndRetainedFrames() {
        let source = CircularBufferLineList(maxLength:512)
        for _ in 0..<512 { source.push(BufferLine(cols:4)) }
        func freeze(detached: Bool = false) -> CircularBufferLineList {
            CircularBufferLineList(snapshotOf:source, detached:detached)
        }
        let first = freeze()
        source[2].isWrapped = true
        source[3].renderMode = .doubleWidth
        source[4][0] = CharData(attribute:.empty,code:65,size:1)
        source[4][0] = CharData(attribute:.empty,code:66,size:1)
        source.recycle()
        let second = freeze()
        #expect(!first[2].isWrapped && first[3].renderMode == .single && first[4][0].code == 0)
        #expect(second[1].isWrapped && second[2].renderMode == .doubleWidth && second[3][0].code == 66)
        #expect(second[100] === first[101])
        let detached = freeze(detached:true)
        detached[3].clear(with:.empty)
        #expect(source[3][0].code == 66 && second[3][0].code == 66)
        source[3] = BufferLine(cols:4)
        let third = freeze()
        #expect(third[3][0].code == 0 && second[3][0].code == 66)
        source[4] = source[3]
        let shared = freeze()
        source[3][0] = CharData(attribute:.empty,code:67,size:1)
        let updated = freeze()
        #expect(shared[3][0].code == 0 && shared[4][0].code == 0)
        #expect(updated[3][0].code == 67 && updated[4][0].code == 67)
    }

    @Test func growingHistoryAndBulkRecyclingKeepSnapshotsIndependent() {
        let source = CircularBufferLineList(maxLength:600)
        for _ in 0..<300 { source.push(BufferLine(cols:4)) }
        let first = CircularBufferLineList(snapshotOf:source, detached:false)
        for _ in 300..<600 {
            let line = BufferLine(cols:4)
            source.push(line)
            line[0] = CharData(attribute:.empty,code:65,size:1)
        }
        let full = CircularBufferLineList(snapshotOf:source, detached:false)
        #expect(first.count == 300 && full.count == 600)
        #expect(full[300][0].code == 65 && full[599][0].code == 65)
        for _ in 0..<600 { source.recycle() }
        let cleared = CircularBufferLineList(snapshotOf:source, detached:false)
        #expect(full[599][0].code == 65 && cleared[599][0].code == 0)
    }
}
