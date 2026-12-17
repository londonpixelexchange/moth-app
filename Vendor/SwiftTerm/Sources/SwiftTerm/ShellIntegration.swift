import Foundation

/// OSC 133 semantic prompt/command boundaries, independent of visible prompt text.
public struct ShellCommand {
    public let command: String
    public let directory: String?
    public internal(set) var exitCode: Int?
    let outputLine: BufferLine
    let outputColumn: Int
    var endLine: BufferLine?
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
            shellInputStart = (buffer.lines[buffer.yBase+buffer.y],buffer.x)
        case "C":
            guard shellState == .input,let start = shellInputStart,
                  let row = (0..<buffer.lines.count).first(where:{buffer.lines[$0] === start.0}) else { return }
            let end = buffer.yBase+buffer.y
            var command = ""
            if row <= end {
                for index in row...end {
                    command += buffer.lines[index].translateToString(trimRight:true,startCol:index == row ? start.1 : 0,endCol:index == end ? buffer.x : -1,skipNullCellsFollowingWide:true,characterProvider:{self.getCharacter(for:$0)})
                }
            }
            if shellCommands.count == 1000 { shellCommands.removeFirst() }
            historyBoundary?(.command)
            appendSemanticMark(prompt:false)
            shellCommands.append(ShellCommand(command:command,directory:hostCurrentDirectory,outputLine:buffer.lines[end],outputColumn:buffer.x))
            shellState = .running; shellInputStart = nil
        case "D":
            guard shellState == .running,!shellCommands.isEmpty else { return }
            let last = shellCommands.count-1
            shellCommands[last].exitCode = fields.count > 1 ? Int(fields[1]) : nil
            historyBoundary?(.completion(shellCommands[last].exitCode))
            if let i = semanticMarks.indices.last,!semanticMarks[i].prompt {
                semanticMarks[i].failed = (shellCommands[last].exitCode ?? 0) != 0
                semanticRevision &+= 1
            }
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
    public func lastCommandOutput() -> String? {
        guard let command = shellCommands.last, let endLine = command.endLine,
              let start = (0..<buffer.lines.count).first(where:{buffer.lines[$0] === command.outputLine}),
              let end = (start..<buffer.lines.count).first(where:{buffer.lines[$0] === endLine}) else { return nil }
        return (start...end).map { row in
            buffer.lines[row].translateToString(trimRight:true,startCol:row == start ? command.outputColumn : 0,endCol:row == end ? command.endColumn : -1,skipNullCellsFollowingWide:true,characterProvider:{self.getCharacter(for:$0)})
        }.joined(separator:"\n")
    }
}
