import Foundation

/// OSC 133 semantic prompt/command boundaries, independent of visible prompt text.
public struct ShellCommand: Identifiable {
    public let id = UUID()
    public let startedAt = Date()
    fileprivate let startTime = DispatchTime.now()
    public internal(set) var elapsed: TimeInterval?
    let outputRow: Int
    var endRow: Int?
    public let command: String
    public let directory: String?
    public internal(set) var exitCode: Int?
    // History must not keep discarded scrollback rows alive.
    weak var outputLine: BufferLine?
    let outputColumn: Int
    weak var endLine: BufferLine?
    var endColumn: Int = 0
}

extension Terminal {
    public enum ShellState { case unknown, prompt, input, running }
    func oscShellIntegration(_ data: ArraySlice<UInt8>) {
        guard !isCurrentBufferAlternate, let message = String(bytes:data,encoding:.utf8) else { return }
        let fields = message.split(separator:";",omittingEmptySubsequences:false)
        guard let marker = fields.first else { return }
        switch marker {
        case "A":
            promptStarted?()
            historyBoundary?(.prompt)
            appendSemanticMark(prompt:true)
            shellState = .prompt; shellInputStart = nil
        case "B":
            shellState = .input
            let row = buffer.yBase+buffer.y
            shellInputStart = (buffer.lines[row],buffer.x,buffer.linesTop+row)
        case "C":
            guard shellState == .input,let start = shellInputStart else { return }
            let row = start.absoluteRow-buffer.linesTop
            guard row >= 0, row < buffer.lines.count, buffer.lines[row] === start.line else {
                shellInputStart = nil
                shellState = .unknown
                return
            }
            let end = buffer.yBase+buffer.y
            var command = ""
            if row <= end {
                for index in row...end {
                    let part = buffer.lines[index].translateToString(trimRight:true,startCol:index == row ? start.column : 0,endCol:index == end ? buffer.x : -1,skipNullCellsFollowingWide:true,maskConcealed:true,characterProvider:{self.getCharacter(for:$0)})
                    if command.utf8.count + part.utf8.count > 16384 {
                        command.append("…")
                        break
                    }
                    command += part
                }
            }
            if shellCommands.count == 1000 { shellCommands.removeFirst() }
            historyBoundary?(.command)
            appendSemanticMark(prompt:false)
            shellCommands.append(ShellCommand(outputRow:buffer.linesTop+end,command:command,directory:hostCurrentDirectory,outputLine:buffer.lines[end],outputColumn:buffer.x))
            shellState = .running; shellInputStart = nil
        case "D":
            guard shellState == .running,!shellCommands.isEmpty else { return }
            let last = shellCommands.count-1
            let start = shellCommands[last].startTime.uptimeNanoseconds
            let now = DispatchTime.now().uptimeNanoseconds
            shellCommands[last].elapsed = Double(max(now,start)-start)/1_000_000_000
            shellCommands[last].exitCode = fields.count > 1 ? Int(fields[1]) : nil
            historyBoundary?(.completion(shellCommands[last].exitCode))
            if let i = semanticMarks.indices.last,!semanticMarks[i].prompt {
                semanticMarks[i].failed = (shellCommands[last].exitCode ?? 0) != 0
                semanticRevision &+= 1
            }
            shellCommands[last].endRow = buffer.linesTop + buffer.yBase + buffer.y
            shellCommands[last].endLine = buffer.lines[buffer.yBase+buffer.y]
            shellCommands[last].endColumn = buffer.x
            shellState = .prompt
        default: return
        }
    }
    private func appendSemanticMark(prompt:Bool) {
        let y = buffer.yBase + buffer.y
        if semanticMarks.count >= 4096 { semanticMarks.removeFirst(512) }
        semanticMarks.append((buffer.linesTop+y,ObjectIdentifier(buffer.lines[y]),prompt,false))
        semanticRevision &+= 1
    }
    /// Resolve on demand. An evicted or reflowed row must not be mistaken
    /// for another command's output, even if the ring reused its storage.
    public func commandOutput(id:UUID,limit:Int = 65_536) -> String? {
        guard limit > 0, !isDisplayBufferAlternate,
              let command = shellCommands.last(where:{ $0.id == id }),
              let last = command.endRow, let line = command.endLine else { return nil }
        let first = command.outputRow-buffer.linesTop, end = last-buffer.linesTop
        guard first >= 0, end >= first, end < buffer.lines.count,
              buffer.lines[first] === command.outputLine, buffer.lines[end] === line else { return nil }
        var result = ""
        var remaining = min(limit,262_144)
        for row in first...end {
            let item = buffer.lines[row]
            let start = row == first ? command.outputColumn : 0
            let stop = row == end ? command.endColumn : item.count
            guard start <= stop, stop <= item.count else { return nil }
            if row > first && !item.isWrapped {
                guard remaining > 0 else { return result + "…" }
                result.append("\n")
                remaining -= 1
            }
            let value = item.translateToString(trimRight:true,startCol:start,endCol:stop,
                skipNullCellsFollowingWide:true,maskConcealed:true,characterProvider:{ self.getCharacter(for:$0) })
            if value.utf8.count > remaining {
                for scalar in value.unicodeScalars {
                    guard scalar.utf8.count <= remaining else { break }
                    result.unicodeScalars.append(scalar)
                    remaining -= scalar.utf8.count
                }
                return result + "…"
            }
            remaining -= value.utf8.count
            result += value
        }
        return result
    }

    public func lastCommandOutput() -> String? {
        guard !isDisplayBufferAlternate, let command = shellCommands.last,
              let endRow = command.endRow, let endLine = command.endLine else { return nil }
        let start = command.outputRow-buffer.linesTop, end = endRow-buffer.linesTop
        guard start >= 0, end >= start, end < buffer.lines.count,
              buffer.lines[start] === command.outputLine, buffer.lines[end] === endLine,
              command.outputColumn <= buffer.lines[start].count,
              command.endColumn <= endLine.count else { return nil }
        return (start...end).map { row in
            buffer.lines[row].translateToString(trimRight:true,startCol:row == start ? command.outputColumn : 0,endCol:row == end ? command.endColumn : -1,skipNullCellsFollowingWide:true,maskConcealed:true,characterProvider:{self.getCharacter(for:$0)})
        }.joined(separator:"\n")
    }
}
