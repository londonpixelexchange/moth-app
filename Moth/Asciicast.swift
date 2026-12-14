// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftTerm

/// Restrict imported data to drawing commands. Retain partial sequences between events.
private struct CastFilter {
    enum State { case normal, escape, csi, string, charset }
    var state = State.normal
    var params = ""
    var escaped = false
    var osc = false
    mutating func filter(_ text:String) -> String {
        var out = ""
        for ch in text.unicodeScalars {
            switch state {
            case .normal:
                if ch.value == 27 { state = .escape }
                else if [8,9,10,13].contains(ch.value) || (ch.value >= 32 && !(127...159).contains(ch.value)) {
                    out.unicodeScalars.append(ch)
                }
            case .escape:
                params = ""
                switch ch {
                case "[": state = .csi
                case "]","P","_","^","X": state = .string; osc = ch == "]"; escaped = false
                case "(",")","*","+": state = .charset
                default:
                    if "78DEM".unicodeScalars.contains(ch) { out += "\u{1b}"+String(ch) }
                    state = .normal
                }
            case .charset: state = .normal
            case .string:
                if (escaped && ch == "\\") || (osc && ch.value == 7) {
                    state = .normal
                }
                escaped = ch.value == 27
            case .csi:
                if (64...126).contains(ch.value) {
                    let parts = params.drop(while:{ $0 == "?" }).split(whereSeparator:{ $0 == ";" || $0 == ":" })
                    let drawing = "ABCDEFGHJKLMPSTX@dfmrus".unicodeScalars.contains(ch) && !params.contains("?")
                    let mode = (ch == "h" || ch == "l") && ["?25","?1049","?47","?1047","?7","?6","4"].contains(params)
                    if (drawing || mode) && params.count <= 128 && parts.count <= 32 &&
                        parts.allSatisfy({ $0.count <= 4 && (Int($0) ?? 9999) <= 4096 }) {
                        out += "\u{1b}["+params+String(ch)
                    }
                    state = .normal
                } else if params.count <= 128 {
                    params += "0123456789;:?".unicodeScalars.contains(ch) ? String(ch) : "!"
                }
            }
        }
        return out
    }
}

enum Asciicast {
    private struct Header:Decodable {
        struct Term:Decodable { let cols,rows:Int }
        let version:Int
        let width,height:Int?
        let term:Term?
    }
    private struct Event:Decodable {
        let time:Double
        let code,data:String
        init(from decoder:Decoder) throws {
            var row = try decoder.unkeyedContainer()
            time = try row.decode(Double.self)
            code = try row.decode(String.self)
            data = try row.decode(String.self)
            guard row.isAtEnd else { throw ScreenHistoryError.invalid }
        }
    }
    @MainActor static func read(_ data:Data) throws -> Recording {
        let invalid = Configuration.invalid(localized("Choose a valid asciicast v2 or v3 file within the recording limits."))
        guard data.count <= Recording.limit else { throw invalid }
        let lines = data.split(separator:10,maxSplits:100001)
        guard let first = lines.first,first.count <= 65536,lines.count <= 100001 else { throw invalid }
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self,from:first)
        guard [2,3].contains(header.version),
              let w = header.version == 2 ? header.width : header.term?.cols,
              let h = header.version == 2 ? header.height : header.term?.rows else { throw invalid }
        let view = TerminalView(frame:NSRect(x:0,y:0,width:640,height:360))
        let terminal = view.getTerminal()
        terminal.changeHistorySize(0)
        let film = Recording(), reader = ScreenCapture()
        var work = 0, area = 0
        func resize(_ cols:Int,_ rows:Int) throws {
            guard (2...500).contains(cols),(1...250).contains(rows),cols*rows <= 50000 else { throw invalid }
            area = cols*rows
            terminal.resize(cols:cols,rows:rows)
        }
        try resize(w,h)
        try film.capture(view,using:reader,ms:0)
        var time = 0.0, filter = CastFilter()
        for line in lines.dropFirst() {
            let e = try decoder.decode(Event.self,from:line)
            let next = header.version == 3 ? time+e.time : e.time
            guard next.isFinite,next >= time,next <= 3600.000001 else { throw invalid }
            time = next
            work += area
            guard work <= 80_000_000 else { throw invalid }
            switch e.code {
            case "o":
                let safe = filter.filter(e.data)
                if !safe.isEmpty { view.feed(text:safe) }
            case "r":
                let parts = e.data.components(separatedBy:"x")
                guard parts.count == 2,let cols = Int(parts[0]),let rows = Int(parts[1]) else { throw invalid }
                try resize(cols,rows)
            case "m","x": break
            default: continue
            }
            try film.capture(view,using:reader,ms:Int((time*1000).rounded()),force:true)
            if e.code == "m" { try film.toggleBookmark(film.events.count-1) }
        }
        return film
    }

    /// Regenerate safe SGR and cursor moves from validated cells only.
    static func ansi(_ row:Data) -> String {
        var i = row.startIndex, out = "", previous:[UInt8] = []
        while i < row.endIndex && row[i] != 0 {
            let attrs = Array(row[i+1...i+7])
            if attrs != previous {
                var codes = "0"
                for (bit,code) in [(1,1),(2,4),(4,5),(8,7),(16,8),(32,2),(64,3),(128,9)] where Int(attrs[0]) & bit != 0 {
                    codes += ";\(code)"
                }
                out += "\u{1b}[\(codes);38;2;\(attrs[1]);\(attrs[2]);\(attrs[3]);48;2;\(attrs[4]);\(attrs[5]);\(attrs[6])m"
                previous = attrs
            }
            let end = i+9+Int(row[i+8])
            let text = String(decoding:row[i+9..<end],as:UTF8.self)
            if attrs[0] & 16 != 0 || text.unicodeScalars.contains(where:{ $0.value < 32 || (127...159).contains($0.value) }) {
                out += String(repeating:" ",count:Int(row[i]))
            } else { out += text }
            i = end
        }
        return out
    }
}

extension Movie {
    func cast(version:Int) async throws -> Data {
        let g = film.events[0].geometry
        var out = Data()
        func line(_ obj:Any) throws {
            out.append(try JSONSerialization.data(withJSONObject:obj,options:[.sortedKeys]))
            out.append(10)
            if out.count > Recording.limit { throw Self.limit }
        }
        if version == 2 { try line(["version":2,"width":g.columns,"height":g.rows]) }
        else { try line(["version":3,"term":["cols":g.columns,"rows":g.rows]] as [String:Any]) }
        var last = 0, previous:Recording.Frame?
        for i in frames.indices {
            try await update(i)
            let f = try frame(i), grid = f.geometry, stamp = frames[i].ms
            func event(_ code:String,_ text:String) throws {
                try line([Double(version == 2 ? stamp : stamp-last)/1000,code,text] as [Any])
                last = stamp
            }
            if let old = previous,old.geometry.columns != grid.columns || old.geometry.rows != grid.rows {
                try event("r","\(grid.columns)x\(grid.rows)")
                previous = nil
            }
            var output = "\u{1b}[?25l"
            for r in f.lines.indices where previous?.lines[r] != f.lines[r] {
                output += "\u{1b}[\(r+1);1H"+Asciicast.ansi(f.lines[r])
            }
            output += "\u{1b}[0m\u{1b}[\(grid.y+1);\(grid.x+1)H"
            if options.cursor && !grid.hidden && !options.masked.contains(grid.y) { output += "\u{1b}[?25h" }
            try event("o",output)
            if film.events[frames[i].index].marks.bookmark { try event("m","Bookmark") }
            previous = f
        }
        return out
    }
}
