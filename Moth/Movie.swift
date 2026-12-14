// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import AVFoundation
import ImageIO
import SwiftTerm
import UniformTypeIdentifiers

/// Each job owns a rebased recording and a detached rendering surface.
@MainActor final class Movie {
    enum Format:String,CaseIterable { case svg, gif, mp4, html, cast, cast3, mothrec
        var suffix:String { self == .cast3 ? "cast" : rawValue }
    }
    struct Options {
        var format:Format = .svg
        var speed = 1.0
        var fps = 20
        var scale = 1
        var loop = true
        var cursor = true
        var chrome = true
        var padding:CGFloat = 16
        var shortenIdle = false
        var masked = IndexSet()
        var literal = ""
        var stripGraphics = false
        var effect:TerminalEffect?
        var strength:Float = 0.8
    }
    let options:Options
    let film:Recording
    let surface:ScreenPlayback
    let size:CGSize
    let frames:[(index:Int,ms:Int)]
    let duration:Int
    let border:PrintArtwork
    var progress:(Double)->Void = { _ in }
    var top:CGFloat { size.height-options.padding-(options.chrome ? 32 : 0) }
    static let limit = Configuration.invalid(localized("Choose a shorter range, smaller grid or lower output scale."))
    init(_ film:Recording,font:NSFont,options:Options) throws {
        self.options = options
        let mask = Recording.Redaction(rows:options.masked,literal:options.literal,stripGraphics:options.stripGraphics)
        self.film = mask.enabled ? try Recording(data:film.encoded(redaction:mask)) : film
        surface = ScreenPlayback(font:font)
        guard !film.events.isEmpty,options.speed > 0,options.fps > 0 else { throw ScreenHistoryError.invalid }
        let cell = surface.cellSize
        let raster = options.format == .gif || options.format == .mp4
        let step = raster ? 1000.0/Double(options.fps) : 1
        var time = 0, previous = 0, cols = 0, rows = 0
        var samples:[(index:Int,ms:Int)] = []
        for (i,event) in film.events.enumerated() {
            cols = max(cols,event.geometry.columns)
            rows = max(rows,event.geometry.rows)
            time += min(event.ms-previous,options.shortenIdle ? 1500 : Int.max)
            previous = event.ms
            let stamp = Int((Double(time)/options.speed).rounded())
            if options.format == .cast || options.format == .cast3 {
                samples.append((i,stamp))
                continue
            }
            let gap = Int(ceil(step))
            if samples.last?.ms == stamp {
                samples[samples.count-1] = (i,stamp)
            } else if let last = samples.last,stamp < last.ms+gap {
                // Keep the latest fast change for the next slot, even before a long idle gap.
                if samples.count > 1 && stamp < last.ms {
                    samples[samples.count-1] = (i,last.ms)
                } else { samples.append((i,last.ms+gap)) }
            } else {
                if options.format == .gif {
                    while let last = samples.last,stamp-last.ms > 600_000 {
                        samples.append((last.index,last.ms+600_000))
                    }
                }
                samples.append((i,stamp))
            }
        }
        frames = samples
        duration = samples.last!.ms+500
        let w = CGFloat(cols)*cell.width+options.padding*2
        let h = CGFloat(rows)*cell.height+options.padding*2+(options.chrome ? 32 : 0)
        size = CGSize(width:ceil(w/2)*2,height:ceil(h/2)*2)
        guard size.width <= 16000,size.height <= 16000 else { throw Self.limit }
        var art = PrintArtwork(size:size)
        art.rect(CGRect(origin:.zero,size:size),.hex(0x191a1e))
        if options.chrome {
            for (i,color) in [0xff5f57,0xfebb2e,0x28c840].enumerated() where CGFloat(i*18+24) <= size.width {
                art.rect(CGRect(x:12+i*18,y:Int(size.height)-22,width:11,height:11),.hex(color),5.5)
            }
        }
        border = art
    }
    static func mask(_ text:String) throws -> IndexSet {
        if text.trimmingCharacters(in:.whitespaces).isEmpty { return [] }
        var result = IndexSet()
        for part in text.components(separatedBy:",") {
            let ends = part.components(separatedBy:"-").map { $0.trimmingCharacters(in:.whitespaces) }
            guard ends.count <= 2,let a = Int(ends[0]),let b = Int(ends.last!),a >= 1,b >= a,b <= 250 else {
                throw Configuration.invalid(localized("Use row numbers from 1 to 250, for example 1, 4-6."))
            }
            result.insert(integersIn:(a-1)..<b)
        }
        return result
    }
    func frame(_ i:Int) throws -> Recording.Frame {
        guard let frame = film.frame(frames[i].index) else { throw ScreenHistoryError.invalid }
        return frame
    }
    func update(_ i:Int) async throws {
        try Task.checkCancellation()
        progress(Double(i)/Double(frames.count))
        if i % 4 == 0 { try await Task.sleep(nanoseconds:1_000_000) }
    }
    func write(to url:URL) async throws {
        let dir = url.deletingLastPathComponent().appendingPathComponent("."+UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:dir) }
        let temp = dir.appendingPathComponent("clip."+options.format.rawValue)
        switch options.format {
        case .mothrec: try film.encoded().write(to:temp)
        case .cast,.cast3: try await cast(version:options.format == .cast ? 2 : 3).write(to:temp)
        case .svg,.html: try await vector().write(to:temp)
        case .gif,.mp4: try await raster(temp)
        }
        try Task.checkCancellation()
        guard chmod(temp.path,0o600) == 0,rename(temp.path,url.path) == 0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno)) }
        progress(1)
    }
}

extension Movie {
    private struct Glyph:Hashable {
        let font:NSFont
        let number:CGGlyph
        let ink:NSColor
    }
    private func vector() async throws -> Data {
        var glyphs:[Glyph:Int] = [:], rows:[Data:Int] = [:]
        var definitions = "", body = "", cursors = ""
        let cell = surface.cellSize
        let repeatCount = options.loop && options.format == .svg ? "indefinite" : "1"
        func interval(_ start:Int,_ end:Int,_ content:String) -> String {
            let initial = start == 0 ? "visible" : "hidden"
            guard start != 0 || end != duration else { return content }
            let values = (start == 0 ? "" : "hidden;")+"visible;"+(end == duration ? "visible" : "hidden")
            let times = (start == 0 ? "" : "0;\(Double(start)/Double(duration));") + (start == 0 ? "0;" : "") + "\(Double(end)/Double(duration))"
            return "<g visibility=\"\(initial)\"><animate attributeName=\"visibility\" values=\"\(values)\" keyTimes=\"\(times)\" calcMode=\"discrete\" dur=\"\(duration)ms\" repeatCount=\"\(repeatCount)\" fill=\"freeze\"/>\(content)</g>"
        }
        func define(_ row:TerminalArtwork.Row,_ id:Int) throws {
            var art = PrintArtwork(size:row.bounds.size)
            let dy = -row.bounds.minY
            for (box,color) in row.fills { art.rect(box.offsetBy(dx:0,dy:dy),color) }
            if let image = row.underlay { art.layers.append(.bitmap(image,CGRect(origin:.zero,size:row.bounds.size))) }
            if let image = row.custom { art.layers.append(.bitmap(image,CGRect(origin:.zero,size:row.bounds.size))) }
            var line = try art.svgFragment()
            for g in row.glyphs {
                let key = Glyph(font:g.font,number:g.id,ink:g.color)
                let n = glyphs[key] ?? glyphs.count
                if glyphs[key] == nil {
                    var shape = PrintArtwork(size:cell)
                    shape.glyph(g.id,g.font,.zero,g.color)
                    glyphs[key] = n
                    definitions += "<g id=\"g\(n)\">\(try shape.svgFragment())</g>"
                }
                line += "<use xlink:href=\"#g\(n)\" x=\"\(g.origin.x)\" y=\"\(g.origin.y+dy)\"/>"
            }
            art.layers.removeAll()
            for (box,color) in row.decorations { art.rect(box.offsetBy(dx:0,dy:dy),color) }
            if let image = row.overlay { art.layers.append(.bitmap(image,CGRect(origin:.zero,size:row.bounds.size))) }
            definitions += "<g id=\"r\(id)\">\(line)\(try art.svgFragment())</g>"
        }
        var active:[Int:(id:Int,start:Int)] = [:]
        var previous:[Data] = []
        for i in frames.indices {
            try await update(i)
            guard definitions.utf8.count + body.utf8.count + cursors.utf8.count < 64*1024*1024 else { throw Self.limit }
            try autoreleasepool {
                let frame = try self.frame(i), g = frame.geometry, ms = frames[i].ms
                var artwork:TerminalArtwork?
                for r in 0..<max(previous.count,frame.lines.count) {
                    if r < previous.count,r < frame.lines.count,previous[r] == frame.lines[r] { continue }
                    if let old = active.removeValue(forKey:r) {
                        body += interval(old.start,ms,"<use xlink:href=\"#r\(old.id)\" x=\"\(options.padding)\" y=\"\(top-CGFloat(r+1)*cell.height)\"/>")
                    }
                    guard r < frame.lines.count else { continue }
                    let data = frame.lines[r], id = rows[data] ?? rows.count
                    if rows[data] == nil {
                        if artwork == nil { artwork = try surface.artwork(g,lines:frame.lines) }
                        guard let artwork,artwork.rows.indices.contains(r) else { throw ScreenHistoryError.invalid }
                        try define(artwork.rows[r],id)
                        rows[data] = id
                    }
                    active[r] = (id,ms)
                    guard definitions.utf8.count + body.utf8.count < 64*1024*1024 else { throw Self.limit }
                }
                previous = frame.lines
                if options.cursor && !g.hidden && !options.masked.contains(g.y) {
                    let end = i+1 < frames.count ? frames[i+1].ms : duration
                    cursors += interval(ms,end,"<rect x=\"\(options.padding+CGFloat(g.x)*cell.width)\" y=\"\(top-CGFloat(g.y+1)*cell.height)\" width=\"\(cell.width)\" height=\"\(cell.height)\" fill=\"white\"/>")
                }
            }
        }
        for r in active.keys.sorted() {
            let old = active[r]!
            body += interval(old.start,duration,"<use xlink:href=\"#r\(old.id)\" x=\"\(options.padding)\" y=\"\(top-CGFloat(r+1)*cell.height)\"/>")
        }
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 \(size.width) \(size.height)" width="\(size.width)" height="\(size.height)">
        <defs>\(definitions)</defs>
        <g transform="translate(0 \(size.height)) scale(1 -1)">\(try border.svgFragment())\(body)<g style="mix-blend-mode:difference">\(cursors)</g></g></svg>
        """
        if options.format == .svg { return Data(svg.utf8) }
        // The document contains only generated drawing instructions and numeric timing.
        var ticks = ""
        for sample in frames {
            let m = film.events[sample.index].marks
            guard m.bookmark || m.command || m.failed else { continue }
            let label = m.bookmark ? "Bookmark" : m.failed ? "Failure" : "Command"
            ticks += "<option value=\"\(sample.ms)\" label=\"\(label)\"></option>"
        }
        let page = """
        <!doctype html><meta charset="utf-8"><title>Moth recording</title>
        <style>body{background:#131418;color:white;font:14px system-ui;margin:4vh auto;width:94vw}svg{width:100%;height:82vh}footer{display:flex;align-items:center;gap:1em}input{flex:1}button{width:6em}</style>
        \(svg)
        <datalist id="marks">\(ticks)</datalist>
        <footer><button>Play</button><input list="marks" aria-label="Position" type="range" min="0" max="\(duration)" value="0"><output></output><select aria-label="Speed"><option value="0.5">0.5×</option><option selected value="1">1×</option><option value="2">2×</option><option value="4">4×</option></select><button>Full screen</button></footer>
        <script>
        const s=document.querySelector('svg'),[play,full]=document.querySelectorAll('button'),slider=document.querySelector('input'),label=document.querySelector('output');
        const speed=document.querySelector('select');
        let playing=false,t=0,last=0,timer=0;
        s.pauseAnimations();
        function tick(now){
          if(playing){
            t+=(now-last)*Number(speed.value);last=now;
            if(t>=+slider.max){if(\(options.loop)){t%=+slider.max}else{t=+slider.max;playing=false}}
          }
          s.setCurrentTime(t/1000);slider.value=t;label.textContent=(t/1000).toFixed(1)+' / '+(slider.max/1000).toFixed(1)+' s';
          play.textContent=playing?'Pause':'Play';
          if(playing)timer=requestAnimationFrame(tick);
        }
        play.onclick=()=>{cancelAnimationFrame(timer);playing=!playing;if(playing && t>=+slider.max)t=0;last=performance.now();tick(last)};
        slider.oninput=()=>{cancelAnimationFrame(timer);playing=false;t=Number(slider.value);tick()};
        full.onclick=()=>document.fullscreenElement?document.exitFullscreen():document.documentElement.requestFullscreen();
        tick();
        </script>
        """
        return Data(page.utf8)
    }
}

extension Movie {
    private func raster(_ url:URL) async throws {
        let scale = CGFloat(options.scale)
        let w = Int(size.width*scale), h = Int(size.height*scale)
        let gif = options.format == .gif
        guard w > 0,h > 0,w <= 8192,h <= 8192,w*h <= 16_000_000,
              !gif || w*h*frames.count <= 100_000_000 else { throw Self.limit }
        let failed = Configuration.invalid(localized("The movie encoder could not write this recording. Try a smaller output scale."))
        let space = CGColorSpace(name:CGColorSpace.sRGB)!
        let inset = Int(options.padding*scale)
        let topInset = Int((options.padding+(options.chrome ? 32 : 0))*scale)
        let processing = try options.effect.map { try RecordedEffect(effect:$0,width:w-2*inset,height:h-inset-topInset) }
        let ink:CGContext?
        if options.effect?.usesTextInk == true {
            guard let mask = CGContext(data:nil,width:w-2*inset,height:h-inset-topInset,bitsPerComponent:8,bytesPerRow:0,
                                       space:space,bitmapInfo:CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else { throw Self.limit }
            ink = mask
        } else { ink = nil }
        func draw(_ context:CGContext,_ i:Int) throws {
            let frame = try self.frame(i), g = frame.geometry
            context.scaleBy(x:scale,y:scale)
            border.draw(context)
            let width = CGFloat(g.columns)*surface.cellSize.width
            let height = CGFloat(g.rows)*surface.cellSize.height
            try surface.draw(g,lines:frame.lines,in:context,bounds:CGRect(x:options.padding,y:top-height,width:width,height:height),
                             cursor:options.cursor && !options.masked.contains(g.y))
            if let processing,let data = context.data {
                context.flush()
                let p = CGPoint(x:CGFloat(g.x)*surface.cellSize.width*scale,y:CGFloat(g.y)*surface.cellSize.height*scale)
                if let ink {
                    ink.clear(CGRect(x:0,y:0,width:ink.width,height:ink.height))
                    ink.saveGState()
                    ink.scaleBy(x:scale,y:scale)
                    try surface.draw(g,lines:frame.lines,in:ink,bounds:CGRect(x:0,y:CGFloat(ink.height)/scale-height,width:width,height:height),inkOnly:true)
                    ink.restoreGState()
                }
                try processing.process(data.advanced(by:topInset*context.bytesPerRow+inset*4),stride:context.bytesPerRow,
                    seconds:Double(frames[i].ms)/1000,strength:options.strength,cursor:p,textInk:ink)
            }
        }
        if gif {
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL,UTType.gif.identifier as CFString,frames.count,nil) else { throw failed }
            if options.loop { CGImageDestinationSetProperties(dest,[kCGImagePropertyGIFDictionary:[kCGImagePropertyGIFLoopCount:0]] as CFDictionary) }
            for i in frames.indices {
                try await update(i)
                try autoreleasepool {
                    guard let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,space:space,bitmapInfo:CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else { throw failed }
                    try draw(ctx,i)
                    guard let image = ctx.makeImage() else { throw failed }
                    let end = i+1 < frames.count ? frames[i+1].ms : duration
                    let delay = Double(end-frames[i].ms)/1000
                    CGImageDestinationAddImage(dest,image,[kCGImagePropertyGIFDictionary:[kCGImagePropertyGIFDelayTime:delay,kCGImagePropertyGIFUnclampedDelayTime:delay]] as CFDictionary)
                }
            }
            guard CGImageDestinationFinalize(dest) else { throw failed }
            return
        }
        let writer = try AVAssetWriter(outputURL:url,fileType:.mp4)
        let input = AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:w,AVVideoHeightKey:h])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String:w,kCVPixelBufferHeightKey as String:h,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String:true])
        guard writer.canAdd(input) else { throw failed }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? failed }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime:.zero)
        guard let pool = adaptor.pixelBufferPool else { throw failed }
        for i in frames.indices {
            try await update(i)
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? failed }
                try await Task.sleep(nanoseconds:5_000_000)
            }
            try autoreleasepool {
                var buffer:CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil,pool,&buffer) == kCVReturnSuccess,let buffer else { throw failed }
                do {
                    guard CVPixelBufferLockBaseAddress(buffer,[]) == kCVReturnSuccess else { throw failed }
                    defer { CVPixelBufferUnlockBaseAddress(buffer,[]) }
                    let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
                    guard let ctx = CGContext(data:CVPixelBufferGetBaseAddress(buffer),width:w,height:h,bitsPerComponent:8,bytesPerRow:CVPixelBufferGetBytesPerRow(buffer),space:space,bitmapInfo:info) else { throw failed }
                    try draw(ctx,i)
                }
                guard adaptor.append(buffer,withPresentationTime:CMTime(value:Int64(frames[i].ms),timescale:1000)) else { throw writer.error ?? failed }
            }
        }
        writer.endSession(atSourceTime:CMTime(value:Int64(duration),timescale:1000))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? failed }
    }
}
