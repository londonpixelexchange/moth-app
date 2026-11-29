// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
#if canImport(CoreGraphics)
import CoreGraphics

/// A bounded, unhinted TrueType outline. The terminal owns registrations,
/// never a process-global font or a persistent font installation.
struct ProtocolGlyph {
    struct Failure: Error { let reason: String }
    let path: CGPath
    let extent: CGRect
    let declaredExtent: Bool
    let upm: CGFloat
    let width: Int
    let size: String
    let horizontal: String
    let vertical: String
    let padding: [CGFloat]
    let pointCount: Int

    static func placement(_ fields: [String:String]) throws -> (CGFloat,Int,String,[String],[CGFloat]) {
        func integer(_ key: String,_ fallback: Int,_ range: ClosedRange<Int>) throws -> Int {
            guard let value = Int(fields[key] ?? String(fallback)),range.contains(value) else { throw Failure(reason:"malformed_payload") }
            return value
        }
        let upm = try integer("upm",1000,1...16384)
        let width = try integer("width",1,1...2)
        _ = try integer("aw",upm,1...65535); _ = try integer("lh",upm,1...65535)
        _ = try integer("ymin",0,-32768...32767)
        let size = fields["size"] ?? "contain",align = (fields["align"] ?? "center,center").components(separatedBy:",")
        let values = (fields["pad"] ?? "0,0,0,0").components(separatedBy:",")
        guard ["height","advance","contain","cover","stretch"].contains(size),align.count == 2,
              ["start","center","end"].contains(align[0]),["start","center","end","baseline"].contains(align[1]),values.count == 4 else { throw Failure(reason:"malformed_payload") }
        var pad: [CGFloat] = []
        for value in values {
            guard let number = Double(value),number.isFinite,(0...1).contains(number) else { throw Failure(reason:"malformed_payload") }
            pad.append(CGFloat(number))
        }
        if pad[0]+pad[2] >= 1 || pad[1]+pad[3] >= 1 { pad = [0,0,0,0] }
        return (CGFloat(upm),width,size,align,pad)
    }

    init(payload: String,fields: [String:String]) throws {
        let placement = try Self.placement(fields)
        upm = placement.0; width = placement.1; size = placement.2; let align = placement.3; padding = placement.4
        horizontal = align[0]; vertical = align[1]
        // The encoded length check precedes decoding or inspecting the data.
        guard payload.utf8.count <= 43692 else { throw Failure(reason:"payload_too_large") }
        guard let decoded = Data(base64Encoded:payload) else { throw Failure(reason:"malformed_payload") }
        guard decoded.count <= 32768 else { throw Failure(reason:"payload_too_large") }
        let bytes = Array(decoded); var cursor = 0
        func byte() throws -> Int {
            guard cursor < bytes.count else { throw Failure(reason:"malformed_payload") }
            defer { cursor += 1 }; return Int(bytes[cursor])
        }
        func word() throws -> Int { let high = try byte(); return try high*256+byte() }
        func signed() throws -> Int { let value = try word(); return value >= 32768 ? value-65536:value }
        let contours = try signed()
        guard contours >= 0 else { throw Failure(reason:"composite_unsupported") }
        for _ in 0..<4 { _ = try signed() } // Untrusted header bounds are never used.
        guard contours <= 5461 else { throw Failure(reason:"outline_too_large") }
        var ends: [Int] = [],previous = -1
        for _ in 0..<contours {
            let end = try word()
            guard end > previous else { throw Failure(reason:"malformed_payload") }
            guard end < 5461 else { throw Failure(reason:"outline_too_large") }
            ends.append(end); previous = end
        }
        pointCount = (ends.last ?? -1)+1
        let instructions = try word()
        guard instructions == 0 else { throw Failure(reason:"hinting_unsupported") }
        var flags: [Int] = []
        while flags.count < pointCount {
            let flag = try byte(),repeatCount = flag & 8 != 0 ? try byte():0
            guard flag & 0xC0 == 0,repeatCount+1 <= pointCount-flags.count else { throw Failure(reason:"malformed_payload") }
            flags.append(contentsOf:repeatElement(flag,count:repeatCount+1))
        }
        func coordinates(short: Int,same: Int) throws -> [CGFloat] {
            var result: [CGFloat] = [],value = 0
            for flag in flags {
                let delta: Int
                if flag & short != 0 { let amount = try byte(); delta = flag & same != 0 ? amount : -amount }
                else { delta = flag & same != 0 ? 0 : try signed() }
                value += delta
                guard (-32768...32767).contains(value) else { throw Failure(reason:"malformed_payload") }
                result.append(CGFloat(value))
            }
            return result
        }
        let xs = try coordinates(short:2,same:16),ys = try coordinates(short:4,same:32)
        // Up to three zero bytes may pad an OpenType record to a word boundary.
        guard bytes.count-cursor <= 3,bytes[cursor...].allSatisfy({ $0 == 0 }) else { throw Failure(reason:"malformed_payload") }
        let outline = CGMutablePath(); var first = 0
        for last in ends {
            let points = (first...last).map { CGPoint(x:xs[$0],y:ys[$0]) }
            let on = (first...last).map { flags[$0] & 1 != 0 }
            let count = points.count
            func midpoint(_ a: CGPoint,_ b: CGPoint) -> CGPoint { CGPoint(x:(a.x+b.x)/2,y:(a.y+b.y)/2) }
            let start: CGPoint; var walk: [Int]
            if on[0] { start = points[0]; walk = Array(1..<count) }
            else if on[count-1] { start = points[count-1]; walk = Array(0..<(count-1)) }
            else { start = midpoint(points[count-1],points[0]); walk = Array(0..<count) }
            outline.move(to:start); var control: CGPoint?
            for index in walk {
                let point = points[index]
                if on[index] {
                    if let pending = control { outline.addQuadCurve(to:point,control:pending); control = nil }
                    else { outline.addLine(to:point) }
                } else {
                    if let pending = control { outline.addQuadCurve(to:midpoint(pending,point),control:pending) }
                    control = point
                }
            }
            if let pending = control { outline.addQuadCurve(to:start,control:pending) }
            outline.closeSubpath(); first = last+1
        }
        path = outline.copy()!
        declaredExtent = fields["aw"] != nil || fields["lh"] != nil || fields["ymin"] != nil
        if declaredExtent {
            extent = CGRect(x:0,y:Int(fields["ymin"] ?? "0")!,width:Int(fields["aw"] ?? String(Int(upm)))!,height:Int(fields["lh"] ?? String(Int(upm)))!)
        } else { extent = outline.isEmpty ? CGRect(x:0,y:0,width:upm,height:upm):outline.boundingBox }
    }

    func draw(in context: CGContext,span: CGRect,baseline: CGFloat) {
        guard !path.isEmpty else { return }
        let effective = CGRect(x:span.minX+span.width*padding[3],y:span.minY+span.height*padding[2],
                               width:span.width*(1-padding[1]-padding[3]),height:span.height*(1-padding[0]-padding[2]))
        let w = max(extent.width,1),h = max(extent.height,1)
        var sx = effective.width/w,sy = effective.height/h
        switch size {
        case "height": sx = sy
        case "advance": sy = sx
        case "cover": sx = max(sx,sy); sy = sx
        case "stretch": break
        default:
            sx = min(sx,sy)
            if !declaredExtent { sx = min(sx,min(effective.width,effective.height)/upm) }
            sy = sx
        }
        func align(_ value: String,_ remaining: CGFloat) -> CGFloat { value == "start" ? 0:value == "end" ? remaining:remaining/2 }
        let x = effective.minX+align(horizontal,effective.width-w*sx)-extent.minX*sx
        let y = vertical == "baseline" ? baseline:effective.minY+align(vertical,effective.height-h*sy)-extent.minY*sy
        context.saveGState(); context.clip(to:span)
        context.translateBy(x:x,y:y); context.scaleBy(x:sx,y:sy)
        context.addPath(path); context.fillPath(using:.winding); context.restoreGState()
    }
}

extension Terminal {
    func handleGlyphProtocol(_ data: ArraySlice<UInt8>) {
        guard data.starts(with:Array("5a1;".utf8)),let message = String(bytes:data.dropFirst(4),encoding:.utf8) else { return }
        var parts = message.components(separatedBy:";"); guard let verb = parts.first else { return }; parts.removeFirst()
        let payload = verb == "r" ? parts.popLast():nil
        var fields: [String:String] = [:],valid = true
        for part in parts {
            guard let separator = part.firstIndex(of:"=") else { valid = false; continue }
            let key = String(part[..<separator]),value = String(part[part.index(after:separator)...])
            if fields.updateValue(value,forKey:key) != nil { valid = false }
        }
        func scalar(_ text: String?) -> UInt32? {
            guard let text,!text.isEmpty,text.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),let value = UInt32(text,radix:16),UnicodeScalar(value) != nil else { return nil }
            return value
        }
        let cp = scalar(fields["cp"]),echo = cp.map { ";cp="+String($0,radix:16) } ?? ""
        let replyLevel = Int(fields["reply"] ?? "1") ?? 1
        func reply(_ result: String,success: Bool = false) {
            if ["r","c"].contains(verb),(replyLevel == 0 || replyLevel == 2 && success) { return }
            sendResponse(cc.APC,"25a1;"+verb+echo+";"+result,cc.ST)
        }
        func changed() {
            // Registrations apply to all existing text. Invalidate scrollback as
            // well as the visible rows, including immutable Metal row drafts.
            for buffer in [normalBuffer,altBuffer] {
                for index in 0..<buffer.lines.count { buffer.lines[index].invalidateGlyphRendering() }
            }
            refresh(startRow:0,endRow:rows-1)
        }
        switch verb {
        case "s": sendResponse(cc.APC,"25a1;s;fmt=glyf",cc.ST)
        case "q":
            guard valid else { reply("reason=malformed_query"); return }
            if let grapheme = fields["grapheme"] {
                let values = grapheme.components(separatedBy:",")
                guard cp == nil,fields["cp"] == nil,(1...32).contains(values.count),values.allSatisfy({ scalar($0) != nil }) else { reply("reason=malformed_query"); return }
                sendResponse(cc.APC,"25a1;q;grapheme="+values.compactMap { scalar($0).map { String($0,radix:16) } }.joined(separator:",")+";reason=unsupported",cc.ST)
            } else if let cp {
                // A font query may return unknown rather than performing font
                // fallback synchronously in the PTY input handler.
                let now = ProcessInfo.processInfo.systemUptime
                if now-protocolGlyphQueryWindow >= 1 { protocolGlyphQueryWindow = now; protocolGlyphQueryCount = 0 }
                protocolGlyphQueryCount += 1
                guard protocolGlyphQueryCount <= 128,let coverage = protocolGlyphSystemCoverage else { reply("reason=unknown"); return }
                var sources: [String] = []
                if coverage(cp) { sources.append("system") }
                if protocolGlyphs[cp] != nil { sources.append("glossary") }
                reply("status="+sources.joined(separator:","))
            } else { reply("reason=malformed_query") }
        case "r","c":
            guard (verb == "c" && fields["cp"] == nil) || cp.map({ (0x100000...0x1003ff).contains($0) }) == true else { reply("status=1;reason=out_of_namespace"); return }
            if verb == "c" {
                guard valid else { reply("status=1;reason=malformed_payload"); return }
                if let cp { protocolGlyphs.removeValue(forKey:cp) } else { protocolGlyphs.removeAll() }
                changed(); reply("status=0",success:true); return
            }
            guard fields["fmt"] == nil || fields["fmt"] == "glyf" else { reply("status=1;reason=unsupported_format"); return }
            do {
                guard valid,let payload,let cp else { throw ProtocolGlyph.Failure(reason:"malformed_payload") }
                let glyph = try ProtocolGlyph(payload:payload,fields:fields)
                let retainedPoints = protocolGlyphs.reduce(0) { $0+($1.key == cp ? 0:$1.value.pointCount) }
                guard retainedPoints+glyph.pointCount <= 1_398_101 else { throw ProtocolGlyph.Failure(reason:"no_space") }
                protocolGlyphs[cp] = glyph; changed(); reply("status=0",success:true)
            } catch let failure as ProtocolGlyph.Failure { reply("status=1;reason="+failure.reason) }
            catch { reply("status=1;reason=malformed_payload") }
        default: break
        }
    }
}
#endif
