// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftTerm

/// A recording stores changes to the visible terminal grid, never commands or keystrokes.
final class Recording {
    struct Frame: Equatable {
        let geometry: ScreenGeometry
        let lines: [Data]
    }
    struct Marks:Equatable {
        var prompt = false
        var command = false
        var completion = false
        var directory = false
        var bookmark = false
        var status:Int32?
        var failed:Bool { (status ?? 0) != 0 }
        var flags:UInt8 {
            var value:UInt8 = 0
            if prompt { value |= 1 }
            if command { value |= 2 }
            if completion { value |= 4 }
            if directory { value |= 8 }
            if bookmark { value |= 16 }
            if status != nil { value |= 32 }
            return value
        }
    }
    struct Event {
        var marks:Marks
        let registers:[UInt16]
        let ms: Int
        let geometry: ScreenGeometry
        let checkpoint: Int
        let changes: [(Int,Data)]
    }
    private static let magic = Data("MOTHREC\u{1}".utf8)
    static let limit = 32*1024*1024
    static let durationLimit = 3_600_000
    private(set) var events: [Event] = []
    private(set) var bytes = 8
    private var last: Frame?
    private var pending = Marks()
    private(set) var marked:[Int] = []
    func note(_ boundary:Terminal.HistoryBoundary) {
        switch boundary {
        case .prompt: pending.prompt = true
        case .command: pending.command = true
        case .completion(let status):
            pending.completion = true
            pending.status = status.flatMap { Int32(exactly:$0) }
        case .directory: pending.directory = true
        }
    }
    func toggleBookmark(_ i:Int) throws {
        guard events.indices.contains(i) else { throw ScreenHistoryError.invalid }
        if events[i].marks.flags == 0 {
            guard bytes < Self.limit else { throw ScreenHistoryError.limit }
            marked.insert(i,at:marked.firstIndex { $0 > i } ?? marked.count)
            bytes += 1
        }
        events[i].marks.bookmark.toggle()
        if events[i].marks.flags == 0 {
            marked.removeAll { $0 == i }
            bytes -= 1
        }
    }
    struct Command {
        let index:Int
        let start:Int
        var elapsed:Int?
        var status:Int32?
    }
    func commands() -> [Command] {
        var result:[Command] = []
        for i in marked {
            let e = events[i]
            if e.marks.command { result.append(Command(index:i,start:e.ms)) }
            if e.marks.completion,let last = result.indices.last,result[last].elapsed == nil {
                result[last].elapsed = e.ms-result[last].start
                result[last].status = e.marks.status
            }
        }
        return result
    }
    var duration: Int { events.last?.ms ?? 0 }
    private let captureState:Bool
    init(captureState:Bool = false) { self.captureState = captureState }

    func capture(_ view:TerminalView,using capture:ScreenCapture,ms:Int,force:Bool = false) throws {
        let (geometry,lines) = try capture.read(view)
        guard ms >= duration,ms <= Self.durationLimit else { throw ScreenHistoryError.limit }
        let changedSize = geometry.columns != last?.geometry.columns || geometry.rows != last?.geometry.rows
        let registers = captureState ? view.getTerminal().historyRegisters : []
        let checkpoint = events.last?.checkpoint ?? 0
        let key = changedSize || geometry.alternate != last?.geometry.alternate || events.count-checkpoint >= 120 ||
            (!events.isEmpty && ms-events[checkpoint].ms >= 15000)
        var changes: [(Int,Data)] = []
        for i in lines.indices where key || last?.lines[i] != lines[i] { changes.append((i,lines[i])) }
        guard force || registers != events.last?.registers || pending.flags != 0 || !changes.isEmpty || last?.geometry != geometry else { return }
        try append(ms,geometry,changes,full:key,marks:pending,registers:registers)
        pending = Marks()
        last = Frame(geometry:geometry,lines:lines)
    }
    private func append(_ ms:Int,_ geometry:ScreenGeometry,_ changes:[(Int,Data)],full:Bool,marks:Marks,registers:[UInt16]) throws {
        let cost = changes.reduce(15 + registers.count*2 + (marks.flags == 0 ? 0 : 1) + (marks.status == nil ? 0 : 4)) { $0+6+$1.1.count }
        guard cost+bytes <= Self.limit, events.count < 100_000 else { throw ScreenHistoryError.limit }
        let key = full ? events.count : (events.last?.checkpoint ?? 0)
        if marks.flags != 0 { marked.append(events.count) }
        events.append(Event(marks:marks,registers:registers,ms:ms,geometry:geometry,checkpoint:key,changes:changes))
        bytes += cost
    }
    func index(at ms:Int) -> Int {
        var lo = 0, hi = events.count
        while lo < hi {
            let mid = (lo+hi)/2
            if events[mid].ms <= ms { lo = mid+1 } else { hi = mid }
        }
        return max(0,lo-1)
    }
    func frame(_ index:Int) -> Frame? {
        guard events.indices.contains(index) else { return nil }
        let event = events[index]
        var lines = Array(repeating:Data(),count:event.geometry.rows)
        for i in event.checkpoint...index {
            for (row,data) in events[i].changes { lines[row] = data }
        }
        return Frame(geometry:event.geometry,lines:lines)
    }
    struct Redaction {
        var rows = IndexSet()
        var literal = ""
        var stripGraphics = false
        var enabled:Bool { !rows.isEmpty || !literal.isEmpty || stripGraphics }
        var typedPrefixes = true

        /// Scan the logical grid before removing rows. A match can extend into an
        /// unchanged row or be split across several wide and combining cells.
        func filtered(_ lines:[Data],geometry g:ScreenGeometry) -> [Data] {
            let blank:[UInt8] = [1,0,0,0,0,35,35,35,1,32]
            let pattern = Array(literal.utf8)
            var hidden = IndexSet()
            if !pattern.isEmpty {
                var failure = Array(repeating:0,count:pattern.count)
                var matched = 0
                for n in 1..<pattern.count {
                    while matched > 0 && pattern[n] != pattern[matched] { matched = failure[matched-1] }
                    if pattern[n] == pattern[matched] { matched += 1 }
                    failure[n] = matched
                }
                matched = 0
                var starts = Array(repeating:0,count:pattern.count), offset = 0
                var last = 0
                func cover() {
                    if matched == 0 { return }
                    let first = starts[(offset-matched)%pattern.count]
                    hidden.insert(integersIn:first...last)
                }
                for (row,data) in lines.enumerated() {
                    var i = data.startIndex,x = 0
                    while i < data.endIndex,data[i] != 0 {
                        let next = i+9+Int(data[i+8])
                        let width = Int(data[i]), column = row*g.columns+x
                        if typedPrefixes && row == g.y && x == g.x { cover() }
                        let space = data[i+8] == 1 && data[i+9] == 32
                        if typedPrefixes && space && matched > 0 && pattern[matched] != 32 { cover() }
                        // A double-width character wrapping at the right edge leaves a spacer.
                        if space && x == g.columns-1 && row+1 < lines.count && lines[row+1].first == 2 &&
                            pattern[matched] != 32 {
                            x += width; i = next; continue
                        }
                        for byte in data[i+9..<next] {
                            while matched > 0 && byte != pattern[matched] { matched = failure[matched-1] }
                            if byte == pattern[matched] { matched += 1 }
                            starts[offset%pattern.count] = column
                            last = column+width-1
                            offset += 1
                            if matched == pattern.count {
                                cover()
                                matched = failure[matched-1]
                            }
                        }
                        x += width; i = next
                        if typedPrefixes && row == g.y && g.x == g.columns-1 && x == g.columns { cover() }
                    }
                }
                if typedPrefixes { cover() }
            }
            return lines.enumerated().map { row,data in
                if rows.contains(row) { return Data(Array(repeating:blank,count:g.columns).joined()) }
                let start = row*g.columns
                if !hidden.intersects(integersIn:start..<(start+g.columns)) {
                    if stripGraphics,let offset = ScreenCapture.graphicOffset(data) { return data.subdata(in:data.startIndex..<offset) }
                    return data
                }
                var output = Data(), i = data.startIndex, x = start
                while i < data.endIndex,data[i] != 0 {
                    let next = i+9+Int(data[i+8]),width = Int(data[i])
                    if hidden.intersects(integersIn:x..<(x+width)) {
                        for _ in 0..<width { output.append(contentsOf:blank) }
                    } else { output.append(data[i..<next]) }
                    x += width; i = next
                }
                if !stripGraphics { output.append(data[i...]) }
                return output
            }
        }
    }

    /// Rebase a selected interval onto a complete first checkpoint.
    func encoded(from start:Int = 0, through end:Int? = nil,redaction:Redaction = Redaction()) throws -> Data {
        let stop = end ?? events.count-1
        guard start <= stop, events.indices.contains(stop),let first = frame(start) else { throw ScreenHistoryError.invalid }
        var out = Self.magic
        func number(_ n:Int,_ count:Int = 2) {
            for shift in 0..<count { out.append(UInt8(truncatingIfNeeded:n >> (8*shift))) }
        }
        var previous:[Data] = []
        var current = first.lines
        for i in start...stop {
            let event = events[i], g = event.geometry
            let changes:[(Int,Data)]
            if redaction.enabled {
                let full = i == start || i == event.checkpoint
                if i != start {
                    if full { current = Array(repeating:Data(),count:g.rows) }
                    for (r,data) in event.changes { current[r] = data }
                }
                let filtered = redaction.filtered(current,geometry:g)
                changes = filtered.indices.compactMap { full || filtered[$0] != previous[$0] ? ($0,filtered[$0]) : nil }
                previous = filtered
            } else {
                changes = i == start ? first.lines.indices.map { ($0,first.lines[$0]) } : event.changes
            }
            number(event.ms-events[start].ms,4)
            number(g.columns); number(g.rows); number(g.x); number(g.y)
            var flags: UInt8 = g.hidden ? 1 : 0
            if g.alternate { flags |= 2 }
            if i == start || i == event.checkpoint { flags |= 4 }
            if event.marks.flags != 0 {
                out[7] = max(out[7],2)
                flags |= 8
            }
            if !event.registers.isEmpty {
                guard event.registers.count == 13 else { throw ScreenHistoryError.invalid }
                out[7] = max(out[7],4)
                flags |= 16
            }
            out.append(flags)
            number(changes.count)
            if flags & 8 != 0 {
                out.append(event.marks.flags)
                if let status = event.marks.status { number(Int(status),4) }
            }
            for value in event.registers { number(Int(value)) }
            for (row,data) in changes {
                if out[7] < 5,let offset = ScreenCapture.graphicOffset(data) {
                    out[7] = max(out[7],ScreenCapture.layered(data,at:offset) ? 5 : 3)
                }
                number(row); number(data.count,4); out.append(data)
            }
            guard out.count <= Self.limit else { throw ScreenHistoryError.limit }
        }
        return out
    }
    convenience init(data:Data) throws {
        self.init()
        guard data.count <= Self.limit,data.count >= 8,data.starts(with:Self.magic.prefix(7)) else { throw ScreenHistoryError.invalid }
        let version = data[data.startIndex+7]
        guard (1...5).contains(version) else { throw ScreenHistoryError.invalid }
        var p = data.startIndex+Self.magic.count
        func number(_ count:Int = 2) throws -> Int {
            guard data.endIndex-p >= count else { throw ScreenHistoryError.invalid }
            var value = 0
            for shift in 0..<count { value |= Int(data[p]) << (8*shift); p += 1 }
            return value
        }
        while p < data.endIndex {
            let ms = try number(4),cols = try number(),rows = try number(),x = try number(),y = try number()
            let flags = try number(1),count = try number(),full = flags & 4 != 0
            let g = ScreenGeometry(columns:cols,rows:rows,x:x,y:y,alternate:flags & 2 != 0,hidden:flags & 1 != 0)
            guard flags < (version == 1 ? 8 : version >= 4 ? 32 : 16),g.valid,ms >= duration,ms <= Self.durationLimit,(!events.isEmpty || ms == 0),count <= rows else { throw ScreenHistoryError.invalid }
            var marks = Marks()
            if flags & 8 != 0 {
                let bits = try number(1)
                guard bits > 0,bits < 64,bits & 32 == 0 || bits & 4 != 0 else { throw ScreenHistoryError.invalid }
                marks.prompt = bits & 1 != 0
                marks.command = bits & 2 != 0
                marks.completion = bits & 4 != 0
                marks.directory = bits & 8 != 0
                marks.bookmark = bits & 16 != 0
                if bits & 32 != 0 { marks.status = Int32(truncatingIfNeeded:try number(4)) }
            }
            var registers:[UInt16] = []
            if flags & 16 != 0 {
                for _ in 0..<13 { registers.append(UInt16(try number())) }
                guard registers[0] < 32768,registers[1] <= 14 else { throw ScreenHistoryError.invalid }
            }
            if full {
                guard count == rows else { throw ScreenHistoryError.invalid }
            } else {
                guard let prev = events.last,prev.geometry.columns == cols,prev.geometry.rows == rows,
                      prev.geometry.alternate == g.alternate,events.count-prev.checkpoint < 120 else { throw ScreenHistoryError.invalid }
            }
            var changes: [(Int,Data)] = []
            for _ in 0..<count {
                let row = try number(),size = try number(4)
                guard row > (changes.last?.0 ?? -1), row < rows,size <= cols*264+(version >= 5 ? 4194309 : version >= 3 ? 2097157 : 0),size <= data.endIndex-p else { throw ScreenHistoryError.invalid }
                let line = data.subdata(in:p..<(p+size))
                if let offset = ScreenCapture.graphicOffset(line),version < 3 || (version < 5 && ScreenCapture.layered(line,at:offset)) {
                    throw ScreenHistoryError.invalid
                }
                try ScreenCapture.validate(line,columns:cols)
                changes.append((row,line))
                p += size
            }
            try append(ms,g,changes,full:full,marks:marks,registers:registers)
        }
        guard !events.isEmpty else { throw ScreenHistoryError.invalid }
    }
    convenience init(url:URL) throws {
        guard try url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else { throw ScreenHistoryError.invalid }
        let file = try FileHandle(forReadingFrom:url)
        defer { try? file.close() }
        let data = try file.read(upToCount:Self.limit+1) ?? Data()
        try self.init(data:data)
    }
    func save(_ url:URL,from start:Int,through end:Int) throws {
        try Self.writePrivate(encoded(from:start,through:end),to:url)
    }
    static func writePrivate(_ data:Data,to url:URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent("."+UUID().uuidString)
        let fd = Darwin.open(temp.path,O_WRONLY|O_CREAT|O_EXCL,0o600)
        guard fd >= 0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno)) }
        defer { try? FileManager.default.removeItem(at:temp) }
        let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        try file.write(contentsOf:data)
        try file.close()
        guard rename(temp.path,url.path) == 0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno)) }
    }
}

/// Raw output has its own opt-in lifetime and format. Ordinary recordings,
/// including all export paths, have no reference to this data.
final class OutputTrace {
    private static let magic = Data("MOTHTR01".utf8)
    static let archiveLimit = Recording.limit*2+400_012
    private(set) var packets:[Data] = []
    private var input:[Data] = []
    private var checkpoints:[(index:Int,restore:()->Terminal)] = []
    private var wire = Data(), parsed = Data()
    private var bytes = 0, sinceKey = 0
    private var keyDue = false
    var pending:Bool { !wire.isEmpty || !parsed.isEmpty }

    func receive(_ part:ArraySlice<UInt8>,raw:Bool) throws {
        guard part.count <= Recording.limit-bytes else { throw ScreenHistoryError.limit }
        bytes += part.count
        if raw { wire.append(contentsOf:part) }
        else { parsed.append(contentsOf:part) }
    }

    func commit(_ terminal:Terminal,film:Recording) {
        let i = packets.count
        guard film.events.count == i+1 else { return }
        packets.append(wire)
        input.append(parsed == wire ? wire : parsed)
        sinceKey += parsed.count
        wire = Data()
        parsed = Data()
        keyDue = keyDue || i == film.events[i].checkpoint || sinceKey >= 262144
        if keyDue,let restore = terminal.historyCheckpoint() {
            // Retain the initial snapshot and the three most recent seeks.
            if checkpoints.count == 4 { checkpoints.remove(at:1) }
            checkpoints.append((i,restore))
            keyDue = false
            sinceKey = 0
        }
    }

    /// Available only for locally captured parser input. A file read never
    /// populates input or checkpoints, even for a file created in this session.
    func resume(at index:Int,film:Recording) -> Terminal? {
        guard input.indices.contains(index), film.events.indices.contains(index),
              let key = checkpoints.last(where:{ $0.index <= index }) else { return nil }
        // Older seeks may have lost their nearest checkpoint. Bound work
        // on the UI thread. The validated grid remains available at every event.
        guard index-key.index <= 240 else { return nil }
        let cost = input[key.index...index].dropFirst().reduce(0) { $0+$1.count }
        guard cost <= 524288 else { return nil }
        let t = key.restore()
        for i in (key.index+1)..<(index+1) {
            let g = film.events[i].geometry
            if !input[i].isEmpty { t.feed(byteArray:Array(input[i])) }
            if g.columns != t.cols || g.rows != t.rows { t.resize(cols:g.columns,rows:g.rows) }
        }
        return t
    }

    func archive(_ film:Recording) throws -> Data {
        guard packets.count == film.events.count else { throw ScreenHistoryError.invalid }
        var data = Self.magic
        func chunk(_ part:Data) {
            var size = UInt32(part.count).littleEndian
            withUnsafeBytes(of:&size) { data.append(contentsOf:$0) }
            data.append(part)
        }
        try chunk(film.encoded())
        for part in packets { chunk(part) }
        return data
    }

    static func open(_ data:Data) throws -> (Recording,OutputTrace) {
        guard data.count <= archiveLimit,data.starts(with:magic) else { throw ScreenHistoryError.invalid }
        var cursor = data.startIndex+magic.count
        func chunk() throws -> Data {
            guard data.endIndex-cursor >= 4 else { throw ScreenHistoryError.invalid }
            let n = data[cursor..<cursor+4].reversed().reduce(0) { $0*256+Int($1) }
            cursor += 4
            guard n <= Recording.limit,n <= data.endIndex-cursor else { throw ScreenHistoryError.invalid }
            defer { cursor += n }
            return data.subdata(in:cursor..<cursor+n)
        }
        let film = try Recording(data:chunk()), trace = OutputTrace()
        for _ in film.events {
            let packet = try chunk()
            trace.bytes += packet.count
            guard trace.bytes <= Recording.limit else { throw ScreenHistoryError.limit }
            trace.packets.append(packet)
        }
        guard cursor == data.endIndex else { throw ScreenHistoryError.invalid }
        return (film,trace)
    }
}
