// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftTerm
import CoreText
import UniformTypeIdentifiers

/// Shared, bottom-up paths keep SVG, PDF and PNG independent of font installation.
struct PrintArtwork {
    enum Layer {
        case fill(CGPath,NSColor)
        case bitmap(CGImage,CGRect)
    }
    let size: CGSize
    var layers: [Layer] = []
    mutating func rect(_ r:CGRect,_ color:NSColor,_ radius:CGFloat = 0) {
        layers.append(.fill(CGPath(roundedRect:r,cornerWidth:radius,cornerHeight:radius,transform:nil),color))
    }
    mutating func glyph(_ id:CGGlyph,_ font:NSFont,_ p:CGPoint,_ ink:NSColor) {
        var transform = CGAffineTransform(translationX:p.x,y:p.y)
        if !CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs),let outline = CTFontCreatePathForGlyph(font,id,&transform) {
            layers.append(.fill(outline,ink))
        } else {
            var g = id
            let box = CTFontGetBoundingRectsForGlyphs(font,.horizontal,&g,nil,1)
            guard !box.isEmpty else { return }
            let r = box.integral.insetBy(dx:-1,dy:-1)
            guard !r.isEmpty,r.width < 512,r.height < 512,
                  let ctx = CGContext(data:nil,width:Int(r.width*3),height:Int(r.height*3),bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.scaleBy(x:3,y:3)
            ctx.translateBy(x:-r.minX,y:-r.minY)
            ctx.setFillColor(ink.cgColor)
            var point = CGPoint.zero
            CTFontDrawGlyphs(font,&g,&point,1,ctx)
            if let image = ctx.makeImage() { layers.append(.bitmap(image,r.offsetBy(dx:p.x,dy:p.y))) }
        }
    }
    static func terminal(_ content:TerminalArtwork,padding:CGFloat,chrome:Bool) -> PrintArtwork {
        let bar:CGFloat = chrome ? 32 : 0
        let size = CGSize(width:content.size.width+2*padding,height:content.size.height+2*padding+bar)
        var art = PrintArtwork(size:size)
        art.rect(CGRect(origin:.zero,size:size),content.paper,chrome ? min(12,padding) : 0)
        if chrome {
            for (i,color) in [0xff5f57,0xfebb2e,0x28c840].enumerated() where CGFloat(i*18+24) <= size.width {
                art.rect(CGRect(x:12+i*18,y:Int(size.height)-22,width:11,height:11),.hex(color),5.5)
            }
        }
        for row in content.rows {
            for (box,color) in row.fills { art.rect(box.offsetBy(dx:padding,dy:padding),color) }
            if let bitmap = row.custom { art.layers.append(.bitmap(bitmap,row.bounds.offsetBy(dx:padding,dy:padding))) }
            for g in row.glyphs {
                art.glyph(g.id,g.font,CGPoint(x:g.origin.x+padding,y:g.origin.y+padding),g.color)
            }
            for (box,color) in row.decorations { art.rect(box.offsetBy(dx:padding,dy:padding),color) }
        }
        return art
    }
    func draw(_ ctx:CGContext) {
        for layer in layers {
            switch layer {
            case let .fill(path,color):
                ctx.setFillColor(color.cgColor)
                ctx.addPath(path)
                ctx.fillPath()
            case let .bitmap(image,rect): ctx.draw(image,in:rect)
            }
        }
    }
    func data(_ format:String,scale:Int = 2) throws -> Data {
        let error = Configuration.invalid(localized("This artwork is too large. Reduce the scale or choose a smaller region."))
        if format == "svg" { return try svg() }
        if format == "pdf" {
            let data = NSMutableData()
            var bounds = CGRect(origin:.zero,size:size)
            guard let consumer = CGDataConsumer(data:data),let ctx = CGContext(consumer:consumer,mediaBox:&bounds,nil) else { throw error }
            ctx.beginPDFPage(nil)
            draw(ctx)
            ctx.endPDFPage()
            ctx.closePDF()
            return data as Data
        }
        let w = Int(ceil(size.width*CGFloat(scale))),h = Int(ceil(size.height*CGFloat(scale)))
        guard w > 0,h > 0,w*h <= 64_000_000,
              let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { throw error }
        ctx.scaleBy(x:CGFloat(scale),y:CGFloat(scale))
        draw(ctx)
        guard let image = ctx.makeImage(),let png = NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]) else { throw error }
        return png
    }
    private func svg() throws -> Data {
        var xml = "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" viewBox=\"0 0 \(size.width) \(size.height)\" width=\"\(size.width)\" height=\"\(size.height)\"><g transform=\"translate(0 \(size.height)) scale(1 -1)\">"
        xml += try svgFragment()
        return Data((xml+"</g></svg>").utf8)
    }
    func svgFragment() throws -> String {
        var xml = ""
        func point(_ p:CGPoint) -> String { "\(Double((p.x*1000).rounded())/1000) \(Double((p.y*1000).rounded())/1000)" }
        for layer in layers {
            switch layer {
            case let .fill(path,color):
                if path.isEmpty { continue }
                let c = color.usingColorSpace(.sRGB) ?? .black
                let hex = String(format:"#%02X%02X%02X",Int(round(255*c.redComponent)),Int(round(255*c.greenComponent)),Int(round(255*c.blueComponent)))
                xml += "<path fill=\"\(hex)\" fill-opacity=\"\(c.alphaComponent)\" d=\""
                path.applyWithBlock { e in
                    let pts = e.pointee.points
                    switch e.pointee.type {
                    case .moveToPoint: xml += "M"+point(pts[0])
                    case .addLineToPoint: xml += "L"+point(pts[0])
                    case .addCurveToPoint: xml += "C"+point(pts[0])+" "+point(pts[1])+" "+point(pts[2])
                    case .addQuadCurveToPoint: xml += "Q"+point(pts[0])+" "+point(pts[1])
                    case .closeSubpath: xml += "Z"
                    @unknown default: break
                    }
                }
                xml += "\"/>"
            case let .bitmap(image,r):
                guard let bytes = NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]) else { throw Configuration.invalid(localized("Unable to encode an image.")) }
                xml += "<image width=\"\(r.width)\" height=\"\(r.height)\" transform=\"translate(\(r.minX) \(r.maxY)) scale(1 -1)\" xlink:href=\"data:image/png;base64,\(bytes.base64EncodedString())\"/>"
            }
            if xml.utf8.count > 64*1024*1024 { throw Configuration.invalid(localized("Choose a smaller region for SVG.")) }
        }
        return xml
    }
}

extension PrintArtwork {
    mutating func text(_ value:String,font:NSFont,ink:NSColor,x:CGFloat,y:CGFloat,limit:CGFloat) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string:value,attributes:[.font:font]))
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0,let attributes = CTRunGetAttributes(run) as? [NSAttributedString.Key:Any],
                  let face = attributes[.font] as? NSFont else { continue }
            var ids = [CGGlyph](repeating:0,count:count)
            var positions = [CGPoint](repeating:.zero,count:count)
            CTRunGetGlyphs(run,CFRange(),&ids)
            CTRunGetPositions(run,CFRange(),&positions)
            for i in ids.indices where positions[i].x+face.pointSize <= limit {
                glyph(ids[i],face,CGPoint(x:x+positions[i].x,y:y+positions[i].y),ink)
            }
        }
    }

    static func proof(_ face:NSFont) -> PrintArtwork {
        let base = CTFontCreateCopyWithAttributes(face,19,nil,nil) as NSFont
        let label = NSFont.systemFont(ofSize:12,weight:.semibold)
        var rows: [(String,String,NSFont)] = []
        func sample(_ title:String,_ value:String,_ chosen:NSFont? = nil) {
            rows.append((title,value,chosen ?? base))
        }
        sample(localized("Capitals"),"ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        sample(localized("Lowercase"),"abcdefghijklmnopqrstuvwxyz")
        sample(localized("Figures · disambiguation"),"0123456789   0Oo  1Il|  5Ss  2Zz  8B")
        sample(localized("Punctuation"),"! \" # $ % & ' ( ) * + , - . / : ; < = > ?")
        sample(localized("Programming"),"@ [ \\ ] ^ _ \u{60} { | } ~  0xA0  f(x) -> x + 1")
        sample(localized("Box drawing"),"┌───┬───┐ ┏━━━┳━━━┓ ╔═══╦═══╗ ─┼─ ╳ ╭─╮")
        sample(localized("Blocks · quadrants"),"░▒▓█ ▏▎▍▌▋▊▉█ ▁▂▃▄▅▆▇█ ▘▝▖▗▚▞")
        sample(localized("Braille"),"⠁⠃⠇⠏⠟⠿⡿⣿  ⣀⣤⣶⣿⣷⣦⣄  ⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")
        sample(localized("Combining marks"),"a\u{301}  e\u{308}  o\u{302}\u{301}  n\u{303}  x\u{323}  Z\u{30c}  a\u{30a}  A\u{304}")
        sample(localized("Greek · Cyrillic"),"ΑΒΓΔΕΖΗΘ Ωαβγπσ  ДЖИЙЛЯ бжзый")
        sample(localized("Symbols · multilingual"),"← ↑ → ↓ ↔ ∑ ∞ ≠ ≤ ≥ √  中文  한글  العربية")
        let test = "Aa Qg 0123   ->  =>  !=  <=  ===  ++  ::"
        func featured(_ tags:[String],_ enabled:Int) -> NSFont {
            let settings = tags.map { [kCTFontOpenTypeFeatureTag as String:$0,kCTFontOpenTypeFeatureValue as String:enabled] as [String:Any] }
            return NSFont(descriptor:base.fontDescriptor.addingAttributes([.featureSettings:settings]),size:19) ?? base
        }
        for i in 0...1 { sample(i == 0 ? localized("Ligatures off") : localized("Ligatures on"),test,featured(["liga","calt"],i)) }
        let axes = FontTypography.axes(base)
        func variation(_ dict:[String:Double]) -> NSFont? {
            var values = CTFontCopyVariation(base) as? [NSNumber:NSNumber] ?? [:]
            for axis in axes { if let v = dict[axis.tag] { values[axis.id] = NSNumber(value:v) } }
            return NSFont(descriptor:base.fontDescriptor.addingAttributes([.variation:values]),size:19)
        }
        if axes.isEmpty {
            for (name,trait) in [(localized("Bold"),NSFontTraitMask.boldFontMask),(localized("Italic"),.italicFontMask)] {
                let instance = NSFontManager.shared.convert(base,toHaveTrait:trait)
                if instance.fontName != base.fontName { sample(name,test,instance) }
            }
        }
        for axis in axes.prefix(8) {
            for v in [axis.range.lowerBound,axis.defaultValue,axis.range.upperBound] {
                if let font = variation([axis.tag:v]) { sample(axis.tag+"   "+String(format:"%g",v),test,font) }
            }
        }
        for instance in FontTypography.namedInstances(base).prefix(32) {
            if let font = variation(instance.values) { sample(instance.name,test,font) }
        }
        for tag in FontTypography.supportedTags(base).filter({ $0.hasPrefix("ss") || $0.hasPrefix("cv") || ["zero","salt"].contains($0) }).prefix(40) {
            sample(localized("Feature  ")+tag,"0O1Il   aefgjkltvy   AGJMQRY   {} & @",featured([tag],1))
        }
        let height = CGFloat(120+rows.count*55)
        var doc = PrintArtwork(size:CGSize(width:1100,height:height))
        for side in 0...1 {
            let x = CGFloat(side)*550
            let ink = NSColor.hex(side == 0 ? 0x181825:0xf3f2f7)
            doc.rect(CGRect(x:x,y:0,width:550,height:height),NSColor.hex(side == 0 ? 0xf3f2f7:0x181825))
            doc.text(face.displayName ?? face.fontName,font:NSFont.systemFont(ofSize:24,weight:.semibold),ink:ink,x:x+26,y:height-45,limit:500)
            doc.text(localized("19 pt   ·   System fallback for missing characters"),font:label,ink:ink.withAlphaComponent(0.7),x:x+26,y:height-67,limit:500)
            for (i,row) in rows.enumerated() {
                let y = height-CGFloat(105+i*55)
                doc.text(row.0,font:label,ink:ink.withAlphaComponent(0.68),x:x+26,y:y,limit:500)
                doc.text(row.1,font:row.2,ink:ink,x:x+26,y:y-24,limit:500)
            }
        }
        return doc
    }
}

extension App {
    @objc func exportTerminalArt(_ sender:NSMenuItem) {
        guard let terminal = active?.workspace.active?.terminal else { return }
        do {
            let snapshot = try terminal.artwork(selectionOnly:sender.tag == 1)
            exportArtwork(content:snapshot,font:terminal.font)
        } catch { showError(error) }
    }
    @objc func proofSheet(_ sender:Any?) {
        exportArtwork(content:nil,font:active?.workspace.active.terminal.font ?? FontTypography.font(config))
    }
    private func exportArtwork(content:TerminalArtwork?,font:NSFont) {
        let panel = NSAlert()
        panel.messageText = content == nil ? localized("Font Proof Sheet") : localized("Export Terminal")
        let options = NSStackView()
        options.orientation = .vertical
        options.alignment = .leading
        options.spacing = 10
        func line(_ title:String,_ control:NSView) {
            let name = NSTextField(labelWithString:title)
            name.widthAnchor.constraint(equalToConstant:100).isActive = true
            control.widthAnchor.constraint(equalToConstant:240).isActive = true
            options.addArrangedSubview(NSStackView(views:[name,control]))
        }
        let format = NSPopUpButton()
        format.addItems(withTitles:[localized("Vector PDF"),"SVG","PNG · 1×","PNG · 2×","PNG · 3×","PNG · 4×"])
        let face = NSComboBox()
        let padding = NSPopUpButton()
        padding.addItems(withTitles:["0 pt","8 pt","16 pt","24 pt","32 pt","48 pt","64 pt"])
        padding.selectItem(at:3)
        let chrome = NSButton(checkboxWithTitle:localized("Include window chrome"),target:nil,action:nil)
        if content == nil {
            face.addItems(withObjectValues:NSFontManager.shared.availableFonts.sorted())
            face.completes = true
            face.stringValue = font.fontName
            line(localized("Typeface"),face)
        }
        line(localized("Format"),format)
        if content != nil { line(localized("Padding"),padding); options.addArrangedSubview(chrome) }
        options.frame.size = options.fittingSize
        panel.accessoryView = options
        panel.addButton(withTitle:localized("Continue…"))
        panel.addButton(withTitle:localized("Cancel"))
        guard panel.runModal() == .alertFirstButtonReturn else { return }
        let type = format.indexOfSelectedItem
        let ext = type == 0 ? "pdf" : type == 1 ? "svg" : "png"
        let chosen = face.stringValue == font.fontName ? font : NSFont(name:face.stringValue,size:19)
        if content == nil && chosen == nil { showError(Configuration.invalid(localized("Choose an installed font by its PostScript name."))); return }
        let save = NSSavePanel()
        save.allowedContentTypes = [UTType(filenameExtension:ext) ?? .data]
        save.nameFieldStringValue = (content == nil ? "Font Proof" : "Terminal")+"."+ext
        guard save.runModal() == .OK,let url = save.url else { return }
        do {
            let art: PrintArtwork
            if let content {
                art = .terminal(content,padding:[0,8,16,24,32,48,64][padding.indexOfSelectedItem],chrome:chrome.state == .on)
            } else { art = .proof(chosen!) }
            try art.data(ext,scale:max(1,type-1)).write(to:url,options:.atomic)
        } catch { showError(error) }
    }
}
