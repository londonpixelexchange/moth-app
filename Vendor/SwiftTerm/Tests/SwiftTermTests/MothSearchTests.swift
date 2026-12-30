#if os(macOS) || os(iOS)
import Foundation
import Testing
@testable import SwiftTerm

@Suite(.serialized)
final class MothSearchTests: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
    func terminal(cols: Int = 20, rows: Int = 6, history: Int = 100) -> Terminal {
        Terminal(delegate: self, options: TerminalOptions(cols: cols, rows: rows, scrollback: history))
    }
    @MainActor @Test func streamedWrappedLiteralMatchesWholeParagraph() async throws {
        let t = terminal(cols: 100, history: 2500)
        let block = String(repeating:"x",count:65594) + "AbAbAbAbAb"
        t.feed(text:block + block + "界ababab\r\nababab")
        for query in ["ababab","AbA","missing","界a","ab"] {
            for limit in [1,3,30] {
                let whole = t.find(query,limit:limit)
                let sliced = try await t.findIncrementally(query,caseSensitive:false,limit:limit,
                                                            sliceDuration:0) { await Task.yield() }
                #expect(sliced?.matches == whole.matches)
                #expect(sliced?.truncated == whole.truncated)
            }
        }
    }
    @Test func concealedTextStaysOutOfSearchAndHistory() throws {
        let t = terminal(cols:60)
        t.feed(text:"\u{1b}]133;B\u{7}echo \u{1b}[8msecret\u{1b}[28m\r\n\u{1b}]133;C\u{7}")
        t.feed(text:"here \u{1b}[8mhidden界\u{1b}[28m shown\r\n\u{1b}]133;D;0\u{7}")
        let entry = try #require(t.shellCommands.first)
        #expect(!entry.command.contains("secret"))
        let output = try #require(t.commandOutput(id:entry.id))
        #expect(output.contains("shown") && !output.contains("hidden"))
        let match = try #require(t.find("shown").matches.first)
        let preview = try #require(t.searchPreview(match))
        #expect(!preview.contains("hidden"))
        for text in ["secret","hidden","界"] { #expect(t.find(text).matches.isEmpty) }
    }

    @Test func commandOutputsAreBoundedAndExpireWithHistory() throws {
        let t = terminal(cols:16,rows:6,history:4)
        for word in ["first","second"] {
            t.feed(text:"\u{1b}]133;A\u{7}$ \u{1b}]133;B\u{7}echo\r\n\u{1b}]133;C\u{7}\(word) 界\r\n\u{1b}]133;D;0\u{7}")
        }
        let id = try #require(t.shellCommands.first?.id)
        #expect(t.commandOutput(id:id) == "first 界\n")
        #expect(t.commandOutput(id:id,limit:7) == "first …")
        let match = try #require(t.find("first").matches.first)
        #expect(t.searchPreview(match) == "first 界")
        t.feed(text:String(repeating:"other\r\n",count:25))
        #expect(t.commandOutput(id:id) == nil)
        #expect(t.searchPreview(match) == nil)
    }

    @Test func historyDoesNotReadRecycledRows() throws {
        let t = terminal(cols:30,rows:6,history:8)
        t.feed(text:"\u{1b}]133;B\u{7}make\r\n\u{1b}]133;C\u{7}building\r\n")
        #expect(t.shellCommands.last?.elapsed == nil)
        t.feed(text:"\u{1b}]133;D;1\u{7}")
        let item = try #require(t.shellCommands.last)
        #expect(try #require(item.elapsed) >= 0)
        #expect(item.outputLine != nil)
        #expect(item.endLine != nil)
        t.feed(text:String(repeating:"new row\r\n",count:64))
        #expect(t.commandOutput(id:item.id) == nil)
        #expect(t.lastCommandOutput() == nil)
        #expect(t.shellCommands.last?.command == "make")
        t.feed(text:"\u{1b}]133;B\u{7}start\r\n")
        t.feed(text:String(repeating:"different\r\n",count:64))
        t.feed(text:"\u{1b}]133;C\u{7}")
        #expect(t.shellCommands.count == 1)
    }

    @Test func literalAndCaseSensitivity() {
        let t = terminal(); t.feed(text: "Moth moth .*[test]\r\n")
        #expect(t.find("moth").matches.count == 2)
        #expect(t.find("moth", caseSensitive: true).matches.count == 1)
        #expect(t.find(".*[test]").matches.count == 1)
        #expect(t.find("").matches.isEmpty)
    }
    @Test func literalCoordinatesAcrossMixedRows() {
        let t = terminal(cols: 12)
        t.feed(text: "a\u{1b}[3CB\r\n界a   b\r\n1234567890A   b\r\n\u{1b}[32ma   B")
        let results = t.find("a   b")
        #expect(results.matches == [
            TerminalSearchMatch(startRow: 0, startColumn: 0, endRow: 0, endColumn: 5),
            TerminalSearchMatch(startRow: 1, startColumn: 2, endRow: 1, endColumn: 7),
            TerminalSearchMatch(startRow: 2, startColumn: 10, endRow: 3, endColumn: 3),
            TerminalSearchMatch(startRow: 4, startColumn: 0, endRow: 4, endColumn: 5)
        ])
        #expect(t.find("a   b", caseSensitive: true).matches.count == 1)
        #expect(t.find("a   b", limit: 3).truncated)
        #expect(!t.find("a   b", limit: 4).truncated)
    }
    @Test func matchesAcrossSoftWrapsButNotNewlines() {
        let t = terminal(cols: 10); t.feed(text: "abcdefghijklmnop\r\nQRST\r\nUVWX")
        let matches = t.find("ijklmn").matches
        #expect(matches.count == 1)
        #expect(matches.first?.startRow == 0 && matches.first?.startColumn == 8)
        #expect(matches.first?.endRow == 1 && matches.first?.endColumn == 4)
        #expect(t.find("QRSTUVWX").matches.isEmpty)
    }
    @Test func compressedOffsetsAcrossUnicodeAndWraps() {
        let t = terminal(cols: 10, history: 2000)
        t.feed(text: String(repeating: "0123456789", count: 1000) + "a界be\u{301}fg界h\r\nlast")
        for regex in [false, true] {
            for (value, startRow, start, end) in [
                ("89a界", 999, 8, 3), ("界b", 1000, 1, 4),
                ("e\u{301}", 1000, 4, 5), ("fg界h", 1000, 5, 10)
            ] {
                let result = t.find(value, regularExpression: regex)
                #expect(result.matches == [
                    TerminalSearchMatch(startRow: startRow, startColumn: start, endRow: 1000, endColumn: end)
                ])
            }
            #expect(t.find("last", regularExpression: regex).matches.first?.startRow == 1001)
        }
    }
    @MainActor @Test func incrementalSearchPreservesWrappedMatchesAcrossSlices() async throws {
        let t = terminal(cols: 10, history: 2000)
        t.feed(text: String(repeating: "entry\r\n", count: 511))
        t.feed(text: "0123456789界abc\r\n" + String(repeating: "END\r\n", count: 550))
        for (query, limit) in [("89界a", 1), ("entry", 511), ("end", 512), ("absent", 100)] {
            var pauses = 0
            let result = try await t.findIncrementally(query, caseSensitive: false, limit: limit) {
                pauses += 1
            }
            let expected = t.find(query, limit: limit)
            #expect(pauses >= 1)
            #expect(result?.matches == expected.matches)
            #expect(result?.truncated == expected.truncated)
        }
        #expect(t.find("89界a").matches.first?.endRow == 512)
    }

    @MainActor @Test func incrementalSearchDiscardsChangedBufferAndHonoursCancellation() async throws {
        let t = terminal(history: 2000)
        t.feed(text: String(repeating: "entry\r\n", count: 1000))
        for change in [{ t.feed(text: "later") }, { t.resize(cols: 24, rows: 8) }, { t.changeHistorySize(10) }] {
            let stale = try await t.findIncrementally("entry", caseSensitive: false, limit: 2000) {
                change()
            }
            #expect(stale == nil)
        }
        t.changeHistorySize(2000)
        t.feed(text: String(repeating: "entry\r\n", count: 1000))
        let job = Task { @MainActor in
            try await t.findIncrementally("absent", caseSensitive: false, limit: 1) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await job.value
            Issue.record("Cancelled search returned results")
        } catch is CancellationError {}
        let fresh = try await t.findIncrementally("entry", limit: 10)
        #expect(fresh?.matches.count == 10 && fresh?.truncated == true)
    }
    @MainActor @Test func liveRetryFollowsGrowingAndRotatingHistory() async throws {
        for history in [1200, 4000] {
            for limit in [5, 2000] {
                let t = terminal(cols: 16, history: history)
                t.feed(text: "entry-first\r\n" + String(repeating: "row\r\n", count: 1100))
                t.feed(text: String(repeating: "entry\r\n", count: 105))
                var yields = 0
                let result = try await t.findIncrementally("entry", caseSensitive: false, limit: limit, allowOutput: true) {
                    yields += 1
                    t.feed(text: "entry-live\r\n")
                }
                let fresh = t.find("entry", limit: limit)
                #expect(yields >= 2)
                #expect(result?.matches == fresh.matches)
                #expect(result?.truncated == fresh.truncated)
            }
        }
    }

    @MainActor @Test func liveRetryRejectsChangedPrefixAndScreen() async throws {
        for change in 0..<5 {
            let t = terminal(history: 2000)
            t.feed(text: "anchor\r\n" + String(repeating: "row\r\n", count: 1100))
            let result = try await t.findIncrementally("anchor", caseSensitive: false, limit: 100, allowOutput: true) {
                switch change {
                case 0: t.resize(cols: 24, rows: 8)
                case 1: t.feed(text: "\u{1b}[?1049h")
                case 2: t.feed(text: "\u{1b}[3J")
                case 3:
                    t.buffer.lines[0].copyFrom(line: t.buffer.lines[1])
                    t.feed(text: "more\r\n")
                default:
                    t.buffer.lines[0].isWrapped = true
                    t.feed(text: "more\r\n")
                }
            }
            #expect(result == nil)
        }
    }

    @MainActor @Test func liveRetryRejectsTrimmedParagraph() async throws {
        let t = terminal(cols: 10, history: 1100)
        t.feed(text: String(repeating: "0123456789", count: 1105) + "\r\n")
        let result = try await t.findIncrementally("absent", caseSensitive: false, limit: 10, allowOutput: true) {
            t.feed(text: "more\r\n")
        }
        #expect(result == nil)
    }

    @MainActor @Test func liveRetryReadsNewTextInUnscannedLastRow() async throws {
        let t = terminal(cols: 10, history: 2000)
        t.feed(text: String(repeating: "row\r\n", count: 32))
        var pauses = 0
        let result = try await t.findIncrementally("tail", caseSensitive: false, limit: 10, allowOutput: true, sliceDuration: 0) {
            pauses += 1
            t.feed(text: "tail\r\n")
        }
        #expect(pauses == 1)
        #expect(result?.matches == t.find("tail").matches)
    }

    @MainActor @Test func liveRetryRejectsChangedWrapAtNextRow() async throws {
        let t = terminal(cols: 10, history: 2000)
        t.feed(text: String(repeating: "row\r\n", count: 32))
        let result = try await t.findIncrementally("rowtail", caseSensitive: false, limit: 10, allowOutput: true, sliceDuration: 0) {
            t.buffer.lines[32].isWrapped = true
            t.feed(text: "tail")
        }
        #expect(result == nil)
    }

    @MainActor @Test func liveRetryChecksWideLeadAfterWrap() async throws {
        for replacement in ["語", "x"] {
            let t = terminal(cols: 10, history: 2000)
            t.feed(text: String(repeating: "row\r\n", count: 31) + "123456789界")
            #expect(t.buffer.lines[32].isWrapped)
            let result = try await t.findIncrementally("9語", caseSensitive: false, limit: 10, allowOutput: true, sliceDuration: 0) {
                t.feed(text: "\r" + replacement)
            }
            if replacement == "x" {
                #expect(result == nil)
            } else {
                #expect(result?.matches.count == 1)
                #expect(result?.matches == t.find("9語").matches)
            }
        }
    }

    @MainActor @Test func liveRetryPreservesUnicodeAcrossBatchBoundary() async throws {
        let t = terminal(cols: 10, history: 2000)
        t.feed(text: String(repeating: "row\r\n", count: 511) + "0123456789界abc\r\n")
        t.feed(text: String(repeating: "row\r\n", count: 600))
        let result = try await t.findIncrementally("89界a", caseSensitive: false, limit: 10, allowOutput: true) {
            t.feed(text: "tail\r\n")
        }
        #expect(result?.matches == t.find("89界a").matches)
        #expect(result?.matches.count == 1)
    }

    @Test func unicodeGraphemesMapToTerminalCells() {
        let t = terminal(); t.feed(text: "a界e\u{301} 👩‍💻 z")
        let wide = t.find("界").matches.first
        #expect(wide?.startColumn == 1 && wide?.endColumn == 3)
        #expect(t.find("e\u{301}").matches.count == 1)
        #expect(t.find("👩‍💻").matches.count == 1)
    }
    @Test func scrollbackEvictionAndAlternateScreen() {
        let t = terminal(rows: 3, history: 4)
        t.feed(text: (0..<20).map { "record\($0)\r\n" }.joined())
        #expect(t.find("record0", caseSensitive: true).matches.isEmpty)
        #expect(t.find("record19").matches.first?.startRow ?? 0 > 0)
        t.feed(text: "\u{1b}[?1049hALTERNATE")
        #expect(t.find("record19").matches.isEmpty)
        #expect(t.find("ALTERNATE").matches.count == 1)
        t.feed(text: "\u{1b}[?1049l")
        #expect(t.find("record19").matches.count == 1)
    }
    @Test func shrinkingHistoryKeepsStableRowIndices() {
        let t = terminal(rows: 3, history: 100)
        t.feed(text: (0..<20).map { "record\($0)\r\n" }.joined())
        let recent = t.find("record19").matches.first!
        t.changeHistorySize(1)
        #expect(t.find("record19").matches.first == recent)
        #expect(t.find("record0").matches.isEmpty)
    }
    @Test func boundedResultsAndOutputRevision() {
        let t = terminal(); let version = t.searchContentVersion
        t.feed(text: "a a a a a")
        #expect(t.searchContentVersion > version)
        let result = t.find("a", limit: 3)
        #expect(result.matches.count == 3 && result.truncated)
        let beforeResize = t.searchContentVersion; t.resize(cols: 12, rows: 6)
        #expect(t.searchContentVersion > beforeResize)
    }
    @Test func wideCharacterWrapDoesNotInsertASpace() {
        let t = terminal(cols: 10, rows: 12)
        t.feed(text: "first\r\nabcdefghi界WXYZ\r\nend\r\n")
        #expect(t.find("abcdefghi界WXYZ").matches.count == 1)
        t.resize(cols: 22, rows: 12)
        #expect(t.find("abcdefghi界WXYZ").matches.count == 1)
    }
    @Test func imageAnchorsSurviveWrappedTextReflow() {
        struct Anchor: TerminalImage {
            var pixelWidth = 100
            var pixelHeight = 100
            var col: Int
        }
        let t = terminal(cols: 10, rows: 12)
        t.feed(text: "first\r\nabcdefghijklmnopqr\r\nend\r\n")
        t.buffer.attachImage(Anchor(col: 2), toLineAt: 2)
        t.resize(cols: 22, rows: 12)
        #expect(t.buffer.hasAnyImages)
        #expect(t.buffer.lines[1].images?.first?.col == 12)
        #expect((0..<t.buffer.lines.count).reduce(0) { $0 + (t.buffer.lines[$1].images?.count ?? 0) } == 1)
        t.resize(cols: 7, rows: 12)
        #expect(t.buffer.hasAnyImages)
        #expect((0..<t.buffer.lines.count).reduce(0) { $0 + (t.buffer.lines[$1].images?.count ?? 0) } == 1)
    }
    @Test func wideningLaterParagraphKeepsText() {
        let t = terminal(cols: 10, rows: 12)
        t.feed(text: "x\r\nabcdefghijklmnopqr\r\nend\r\n")
        #expect(t.find("abcdefghijklmnopqr").matches.count == 1)
        t.resize(cols: 22, rows: 12)
        #expect(t.find("abcdefghijklmnopqr").matches.count == 1)
        t.resize(cols: 7, rows: 12)
        #expect(t.find("abcdefghijklmnopqr").matches.count == 1)
    }
}

extension MothSearchTests {
    @Test func regexPatternsCaseAndErrors() {
        let t = terminal(cols:40); t.feed(text:"error 123\r\nERROR 456\r\nnot-an-error")
        #expect(t.find("error [0-9]+",regularExpression:true).matches.count == 2)
        #expect(t.find("error [0-9]+",caseSensitive:true,regularExpression:true).matches.count == 1)
        #expect(t.find("[",regularExpression:true).error != nil)
        #expect(t.find("[",regularExpression:false).error == nil)
    }
    @Test func regexSoftWrapsAndUnicodeCellCoordinates() {
        let t = terminal(cols:10); t.feed(text:"abcdefghi界WXYZ\r\n👩‍💻 e\u{301}")
        let wrapped = t.find("ghi界W.*",regularExpression:true).matches.first
        #expect(wrapped?.startColumn == 6 && wrapped?.endRow == 1)
        #expect(t.find("👩‍💻.*e\\p{M}",regularExpression:true).matches.count == 1)
    }
    @Test func regexLimitAndZeroLengthMatches() {
        let t = terminal(); t.feed(text:"a a a a a")
        let result = t.find("a",limit:3,regularExpression:true)
        #expect(result.matches.count == 3 && result.truncated)
        #expect(t.find("^",regularExpression:true).matches.isEmpty)
    }
    @Test func regexBacktrackingCanBeCancelled() {
        let t = terminal(cols:1000,rows:20); t.feed(text:String(repeating:"a",count:10000)+"!")
        let start = Date(); let result = t.find("^(a+)+$",regularExpression:true)
        #expect(Date().timeIntervalSince(start) < 2)
        #expect(result.truncated)
    }
    @Test func plainTextExportPreservesGraphemesAndCursorGaps() {
        let t = terminal(cols: 10)
        t.feed(text: "abcdefghi界e\u{301}👩‍💻\r\nA\u{1b}[3CB")
        #expect(t.exportPlainText() == "abcdefghi界e\u{301}👩‍💻\nA   B\n")
    }

    @Test func plainTextExportJoinsSoftWraps() {
        let t = terminal(cols:10); t.feed(text:"\u{1b}[31mabcdefghijklmnop\u{1b}[0m\r\nsecond")
        #expect(t.exportPlainText().contains("abcdefghijklmnop\nsecond"))
        #expect(!t.exportPlainText().contains("\u{1b}"))
    }
}
#endif
