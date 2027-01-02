import Foundation

/// Buffer coordinates use stable scrollback rows; the end column is exclusive.
public struct TerminalSearchMatch: Equatable {
    public let startRow: Int
    public let startColumn: Int
    public let endRow: Int
    public let endColumn: Int
}

public struct TerminalSearchResults {
    public let matches: [TerminalSearchMatch]
    public let truncated: Bool
    public let error: String?
    public init(matches: [TerminalSearchMatch],truncated: Bool,error: String? = nil) { self.matches = matches; self.truncated = truncated; self.error = error }
}

// Kept for the view's existing invalidation hooks. Searches take a fresh snapshot.
class SearchService {
    init(terminal: Terminal) {}
    func invalidate() {}
}

// Store a single offset for contiguous one-column cells. A long soft-wrapped
// paragraph would otherwise need two coordinate pairs per UTF-16 code unit.
private struct SearchColumns {
    private struct Run {
        let offset: Int
        let row: Int
        let column: Int
        // Zero means a linear run. Otherwise all units belong to one cell.
        let fixedEnd: Int
    }
    private var runs: [Run] = []
    private(set) var count = 0

    mutating func appendASCII(row: Int, length: Int) {
        runs.append(Run(offset: count, row: row, column: 0, fixedEnd: 0))
        count += length
    }

    mutating func append(row: Int, column: Int, end: Int, units: Int) {
        guard units > 0 else { return }
        if units != 1 || end != column + 1 {
            runs.append(Run(offset: count, row: row, column: column, fixedEnd: end))
        } else if let last = runs.last, last.row == row, last.fixedEnd == 0,
                  last.column + (count - last.offset) == column {
            // Continue the current run without allocating another entry.
        } else {
            runs.append(Run(offset: count, row: row, column: column, fixedEnd: 0))
        }
        count += units
    }

    func position(_ offset: Int, end: Bool) -> (Int, Int) {
        var low = 0, high = runs.count
        while low + 1 < high {
            let mid = low + (high - low) / 2
            if runs[mid].offset <= offset { low = mid } else { high = mid }
        }
        let run = runs[low]
        if run.fixedEnd != 0 { return (run.row, end ? run.fixedEnd : run.column) }
        return (run.row, run.column + (offset - run.offset) + (end ? 1 : 0))
    }

    mutating func reset() {
        runs.removeAll(keepingCapacity: true)
        count = 0
    }
}

// During a live retry, record the rows read before each suspension.
private final class SearchCheckpoint {
    private struct Seen {
        var line: BufferLine?
        let revision: UInt64
        let wrapped: Bool
    }
    private let screen: Buffer.ScreenIdentity
    private let origin: Int
    private var seen: [Seen] = []
    private var nextWrapped = false
    private var nextStartsWide = false
    private var trimmed = 0
    private var overflow = false
    private static let capacity = 131072

    init(_ buffer: Buffer) {
        screen = buffer.screenIdentity
        origin = buffer.linesTop
    }

    func record(_ buffer: Buffer, before row: Int) {
        let end = trimmed + row
        guard end <= Self.capacity else {
            overflow = true
            return
        }
        while seen.count < end {
            let line = buffer.lines[seen.count - trimmed]
            seen.append(Seen(line: line, revision: line.renderRevision, wrapped: line.isWrapped))
        }
        // Only these two properties of the unscanned row affect the previous
        // line. The cursor may fill this row while the search is suspended.
        let next = buffer.lines[row]
        nextWrapped = next.isWrapped
        nextStartsWide = nextWrapped && next.getWidth(index: 0) == 2
    }

    func canResume(_ buffer: Buffer) -> Bool {
        let dropped = buffer.linesTop - origin
        guard !overflow, buffer.screenIdentity === screen,
              dropped >= trimmed, dropped <= seen.count,
              seen.count - dropped < buffer.lines.count else { return false }
        let next = buffer.lines[seen.count - dropped]
        guard next.isWrapped == nextWrapped,
              !nextWrapped || (next.getWidth(index: 0) == 2) == nextStartsWide else { return false }
        // A cut inside a paragraph can change which matches overlap.
        if dropped > trimmed && buffer.lines[0].isWrapped { return false }
        // Avoid extending the lifetime of scrollback removed by a busy feed.
        for index in trimmed..<dropped { seen[index].line = nil }
        trimmed = dropped
        return true
    }

    func unchanged(_ buffer: Buffer) -> Bool {
        for index in trimmed..<seen.count {
            let line = buffer.lines[index - trimmed]
            let saved = seen[index]
            if line !== saved.line || line.renderRevision != saved.revision ||
                line.isWrapped != saved.wrapped { return false }
        }
        return true
    }
}

extension Terminal {
    /// Literal search of the displayed buffer, including scrollback and soft wraps.
    /// Call on the same queue as terminal input. Results are capped to bound memory.
    public func find(_ query: String, caseSensitive: Bool = false, limit: Int = 10000, regularExpression: Bool = false) -> TerminalSearchResults {
        guard !query.isEmpty, limit > 0 else { return TerminalSearchResults(matches: [], truncated: false) }
        let expression: NSRegularExpression?
        do { expression = regularExpression ? try NSRegularExpression(pattern:query,options:caseSensitive ? [] : [.caseInsensitive]) : nil }
        catch { return TerminalSearchResults(matches:[],truncated:false,error:error.localizedDescription) }
        let scan = makeSearch(query, caseSensitive: caseSensitive, limit: limit, expression: expression)
        return scan(nil).results
    }

    /// Search on the input queue of a UIKit terminal, yielding between batches.
    /// A nil result means the scan was invalidated. On retry, allow output
    /// to advance if the scanned prefix still agrees with the live buffer.
    @MainActor public func findIncrementally(_ query: String, caseSensitive: Bool = false,
                                            limit: Int = 10000, allowOutput: Bool = false) async throws -> TerminalSearchResults? {
        try await findIncrementally(query, caseSensitive: caseSensitive, limit: limit,
                                    allowOutput: allowOutput, pause: { await Task.yield() })
    }

    @MainActor func findIncrementally(_ query: String, caseSensitive: Bool, limit: Int,
                                      allowOutput: Bool = false, sliceDuration: TimeInterval = 0.004,
                                      pause: @MainActor () async -> Void) async throws -> TerminalSearchResults? {
        try Task.checkCancellation()
        guard !query.isEmpty, limit > 0 else { return TerminalSearchResults(matches: [], truncated: false) }
        let version = searchContentVersion, buffer = displayBuffer
        let width = cols, height = rows
        let checkpoint = allowOutput ? SearchCheckpoint(buffer) : nil
        let scan = makeSearch(query, caseSensitive: caseSensitive, limit: limit, expression: nil, checkpoint: checkpoint)
        while true {
            let result = scan(ProcessInfo.processInfo.systemUptime + sliceDuration)
            if !result.pending {
                if version != searchContentVersion, checkpoint?.unchanged(buffer) != true { return nil }
                return result.results
            }
            await pause()
            try Task.checkCancellation()
            guard buffer === displayBuffer, width == cols, height == rows else { return nil }
            if version != searchContentVersion, checkpoint?.canResume(buffer) != true { return nil }
        }
    }

    // The scanner carries the current soft-wrapped paragraph across yields.
    // Synchronous searches pass no time slice and always finish in one call.
    private func makeSearch(_ query: String, caseSensitive: Bool, limit: Int,
                            expression: NSRegularExpression?, checkpoint: SearchCheckpoint? = nil) -> (TimeInterval?) -> (results: TerminalSearchResults, pending: Bool) {
        let deadline = ProcessInfo.processInfo.systemUptime+0.15
        let buffer = displayBuffer
        var results: [TerminalSearchMatch] = []
        var text = "", columns = SearchColumns()
        let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var ascii = [UInt8]()
        let firstByte = query.utf8.allSatisfy { (32...126).contains($0) } ? query.utf8.first : nil
        let overlap = firstByte == nil ? 0 : query.utf8.count
        var scanned = 0, asciiOnly = true
        func finishLine(asciiRow: Int? = nil, partial: Bool = false) -> Bool {
            let string = text as NSString
            if let expression {
                var complete = true
                expression.enumerateMatches(in:text,options:[.reportProgress],range:NSRange(location:0,length:string.length)) { match,_,stop in
                    if ProcessInfo.processInfo.systemUptime > deadline { complete = false; stop.pointee = true; return }
                    guard let range = match?.range,range.length > 0,NSMaxRange(range) <= columns.count else { return }
                    if results.count >= limit { complete = false; stop.pointee = true; return }
                    let first = columns.position(range.location, end: false)
                    let last = columns.position(NSMaxRange(range) - 1, end: true)
                    results.append(TerminalSearchMatch(startRow:first.0,startColumn:first.1,endRow:last.0,endColumn:last.1))
                }
                if !complete { return false }
            } else {
                var offset = 0
                // Leave the last scalar untouched until the next row is known.
                // A combining mark can change whether it matches.
                let end = string.length - (partial ? 1 : 0)
                while offset < end {
                    let range = string.range(of:query,options:options,range:NSRange(location:offset,length:end-offset))
                    guard range.location != NSNotFound,range.length > 0 else { break }
                    if results.count >= limit { return false }
                    if let row = asciiRow {
                        results.append(TerminalSearchMatch(startRow: row, startColumn: range.location,
                                                           endRow: row, endColumn: NSMaxRange(range)))
                    } else {
                        let first = columns.position(scanned + range.location, end: false)
                        let last = columns.position(scanned + NSMaxRange(range) - 1, end: true)
                        results.append(TerminalSearchMatch(startRow:first.0,startColumn:first.1,endRow:last.0,endColumn:last.1))
                    }
                    offset = range.location+range.length
                }
                if partial {
                    // Keep possible cross-boundary starts, without reusing
                    // bytes already included in a non-overlapping match.
                    let consumed = max(offset, string.length - overlap)
                    text = string.substring(from: consumed)
                    scanned += consumed
                    return true
                }
            }
            scanned = 0
            asciiOnly = true
            text.removeAll(keepingCapacity: true)
            columns.reset()
            return true
        }
        var nextRow = 0
        var previousTop = buffer.linesTop
        return { [self] until in
            if previousTop != buffer.linesTop {
                nextRow -= buffer.linesTop - previousTop
                previousTop = buffer.linesTop
                results.removeAll { $0.startRow < previousTop }
                if nextRow == 0 {
                    scanned = 0
                    asciiOnly = true
                    text.removeAll(keepingCapacity: true)
                    columns.reset()
                }
            }
            let first = nextRow
            while nextRow < buffer.lines.count {
                let row = nextRow
                if let until, row > first, (row - first).isMultiple(of: 32),
                   row - first >= 512 || ProcessInfo.processInfo.systemUptime >= until {
                    checkpoint?.record(buffer, before: row)
                    return (TerminalSearchResults(matches: [], truncated: false), true)
                }
                nextRow += 1
                let line = buffer.lines[row]
                if !line.isWrapped && !text.isEmpty { if !finishLine() { return (TerminalSearchResults(matches: results, truncated: true), false) } }
                let wrapsNext = row+1 < buffer.lines.count && buffer.lines[row+1].isWrapped
                let length = min(cols, wrapsNext ? buffer.getWrappedLineTrimmedLength(buffer.lines, row, cols) : line.getTrimmedLength())
                // Single-width ASCII rows map UTF-16 offsets directly to columns.
                // Keep Foundation's matching rules for every query, including Unicode.
                if length > 0 {
                    let reader = line.cellReader()
                    ascii.removeAll(keepingCapacity: true)
                    for column in 0..<length {
                        let cell = reader[column]
                        guard cell.width == 1, cell.unused == 0, (0...127).contains(cell.code) else { break }
                        ascii.append(cell.code == 0 || cell.attribute.style.contains(.invisible) ? 32 : UInt8(cell.code))
                    }
                    if ascii.count == length {
                        if expression != nil || line.isWrapped || wrapsNext {
                            text += String(decoding: ascii, as: UTF8.self)
                            columns.appendASCII(row: row + buffer.linesTop, length: length)
                            // Bound the final Foundation search on long wrapped
                            // ASCII output. Keep full Unicode and regex semantics.
                            if until != nil, asciiOnly, expression == nil, overlap > 0,
                               text.utf8.count - overlap >= 65536, !finishLine(partial: true) {
                                return (TerminalSearchResults(matches: results, truncated: true), false)
                            }
                            continue
                        }
                        // A printable ASCII literal cannot match an ASCII row missing
                        // both cases of its first byte. Avoid bridging those misses.
                        if let firstByte, !ascii.contains(firstByte) {
                            let letter = (97...122).contains(firstByte | 32)
                            if caseSensitive || !letter || !ascii.contains(firstByte ^ 32) { continue }
                        }
                        text = String(decoding: ascii, as: UTF8.self)
                        if !finishLine(asciiRow: row + buffer.linesTop) {
                            return (TerminalSearchResults(matches: results, truncated: true), false)
                        }
                        continue
                    }
                }
                if length > 0 { asciiOnly = false }
                for col in 0..<length {
                    let cell = line[col]
                    if cell.width == 0 { continue } // continuation cell of a wide grapheme
                    let character = getCharacter(for: cell)
                    let run = cell.unused == 1 ? line.sizedRuns?.first { $0.row == 0 && $0.columns.lowerBound == col } : nil
                    let value = cell.attribute.style.contains(.invisible) ? " " : (run?.text ?? (character == "\0" ? " " : String(character)))
                    text += value
                    columns.append(row: row + buffer.linesTop, column: col,
                                   end: min(cols, col + max(1, Int(cell.width))), units: value.utf16.count)
                }
            }
            let complete = finishLine()
            return (TerminalSearchResults(matches: results, truncated: !complete), false)
        }
    }
}

extension Terminal {
    /// A small context window for result lists. Never export the entire
    /// scrollback just to preview one hit.
    public func searchPreview(_ match:TerminalSearchMatch) -> String? {
        let buffer = displayBuffer
        let row = match.startRow - buffer.linesTop
        guard row >= 0, row < buffer.lines.count else { return nil }
        let line = buffer.lines[row]
        guard match.startColumn >= 0, match.startColumn < line.count else { return nil }
        return line.translateToString(trimRight:true,startCol:max(0,match.startColumn-24),
            endCol:min(line.count,match.startColumn+80),skipNullCellsFollowingWide:true,maskConcealed:true,
            characterProvider:{ self.getCharacter(for:$0) })
    }

    /// Plain text of the visible buffer and retained history; soft wraps stay joined.
    public func exportPlainText() -> String {
        let buffer = displayBuffer
        var output = ""
        for row in 0..<buffer.lines.count {
            output += translateBufferLineToString(buffer: buffer, line: row, start: 0, end: -1)
            if row+1 >= buffer.lines.count || !buffer.lines[row+1].isWrapped { output += "\n" }
        }
        while output.hasSuffix("\n\n") { output.removeLast() }
        return output
    }
}

#if os(macOS)
private enum TerminalLinkPatterns {
    static let detector = try? NSDataDetector(types:NSTextCheckingResult.CheckingType.link.rawValue)
    static let scheme = try! NSRegularExpression(pattern:"(?:[A-Za-z][A-Za-z0-9+.-]*://|mailto:)[^\\s<>\\\"'\\x{00}-\\x{1f}]+")
}
extension Terminal {
    /// A URL under a buffer cell, including wraps repainted as separate full-width rows.
    public func detectedLink(column: Int,bufferRow row: Int) -> String? { detectedLinkMatch(column:column,bufferRow:row)?.link }
    public func detectedLinkMatch(column: Int,bufferRow row: Int) -> (link:String,range:TerminalSearchMatch)? {
        let buffer = displayBuffer
        guard row >= 0,row < buffer.lines.count,column >= 0,column < cols else { return nil }
        // Full-screen clients can repaint a wrapped URL with cursor positioning or
        // CR/LF, losing isWrapped. Join only when text reaches the right edge and
        // the next row starts with a URL character. Short rows remain hard breaks.
        func joinsPrevious(_ y: Int) -> Bool {
            guard y > 0,y < buffer.lines.count else { return false }
            if buffer.lines[y].isWrapped { return true }
            let previous = buffer.lines[y-1],next = buffer.lines[y]
            guard previous.getTrimmedLength() == cols else { return false }
            func urlCharacter(_ cell: CharData) -> Bool {
                let c = getCharacter(for:cell)
                return c != "\0" && !c.isWhitespace && !"<>\"'".contains(c) && !c.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains)
            }
            return urlCharacter(previous[cols-1]) && urlCharacter(next[0])
        }
        var first = row,last = row
        while first > 0,joinsPrevious(first),row-first < 64 { first -= 1 }
        while last+1 < buffer.lines.count,joinsPrevious(last+1),last-first < 64 { last += 1 }
        guard !joinsPrevious(first),!joinsPrevious(last+1) else { return nil }
        var text = "",offset: Int?,utf16Length = 0
        var cells: [(offset:Int,start:Position,end:Position)] = []
        for y in first...last {
            let line = buffer.lines[y],wraps = y+1 < buffer.lines.count && buffer.lines[y+1].isWrapped
            let count = min(cols,wraps ? buffer.getWrappedLineTrimmedLength(buffer.lines,y,cols) : line.getTrimmedLength())
            for x in 0..<count {
                let cell = line[x]; if cell.width == 0 { continue }
                if y == row,column >= x,column < x+max(1,Int(cell.width)) { offset = utf16Length }
                let character = getCharacter(for:cell),value = character == "\0" ? " " : String(character)
                cells.append((utf16Length,Position(col:x,row:y),Position(col:x+max(1,Int(cell.width)),row:y)))
                text += value; utf16Length += value.utf16.count
                if utf16Length > 16384 { return nil }
            }
        }
        guard let offset else { return nil }
        let string = text as NSString,range = NSRange(location:0,length:string.length)
        func contains(_ range: NSRange) -> Bool { offset >= range.location && offset < NSMaxRange(range) }
        func result(_ link: String,_ span: NSRange) -> (link:String,range:TerminalSearchMatch)? {
            guard contains(span),let first = cells.first(where: { $0.offset >= span.location }),let last = cells.last(where: { $0.offset < NSMaxRange(span) }) else { return nil }
            return (link,TerminalSearchMatch(startRow:first.start.row,startColumn:first.start.col,endRow:last.end.row,endColumn:last.end.col))
        }
        if let match = TerminalLinkPatterns.detector?.matches(in:text,range:range).first(where: { contains($0.range) }),let url = match.url { return result(url.absoluteString,match.range) }
        if let match = TerminalLinkPatterns.scheme.matches(in:text,range:range).first(where: { contains($0.range) }) {
            var candidate = string.substring(with:match.range)
            while let last = candidate.last,".,;".contains(last) { candidate.removeLast() }
            for (open,close) in [("(",")"),("[","]"),("{","}")] {
                while candidate.hasSuffix(close),candidate.filter({ String($0)==close }).count > candidate.filter({ String($0)==open }).count { candidate.removeLast() }
            }
            guard let url = URL(string:candidate) else { return nil }
            return result(url.absoluteString,NSRange(location:match.range.location,length:candidate.utf16.count))
        }
        return nil
    }
}
#endif
