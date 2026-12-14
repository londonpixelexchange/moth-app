// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import CoreText
import SwiftTerm

private final class GlyphProof: NSView {
    var cell: InspectedCell? { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        guard let c = cell,let ctx = NSGraphicsContext.current?.cgContext else { return }
        c.background.withAlphaComponent(1).setFill()
        bounds.fill()
        let w = c.size.width * CGFloat(c.span.count)
        let scale = min((bounds.width-72)/w,(bounds.height-40)/c.size.height)
        guard scale > 0 else { return }
        ctx.translateBy(x:(bounds.width-w*scale)/2,y:(bounds.height-c.size.height*scale)/2)
        ctx.scaleBy(x:scale,y:scale)
        ctx.setLineWidth(1/scale)
        func line(_ a:CGPoint,_ b:CGPoint,_ colour:NSColor) {
            ctx.setStrokeColor(colour.cgColor)
            ctx.move(to:a); ctx.addLine(to:b); ctx.strokePath()
        }
        for i in 0...c.span.count {
            let x = CGFloat(i)*c.size.width
            line(CGPoint(x:x,y:0),CGPoint(x:x,y:c.size.height),.systemBlue)
        }
        ctx.stroke(CGRect(x:0,y:0,width:w,height:c.size.height))
        ctx.translateBy(x:0,y:c.baseline)
        let font = c.glyphs.first?.font ?? c.font
        for y in [CTFontGetAscent(font),-CTFontGetDescent(font),0] {
            line(CGPoint(x:-12/scale,y:y),CGPoint(x:w+12/scale,y:y),y == 0 ? .systemOrange : .systemTeal)
        }
        ctx.textMatrix = .identity
        for g in c.glyphs {
            var id = g.id, p = g.position
            p.x -= CGFloat(c.span.lowerBound)*c.size.width
            ctx.setFillColor(c.foreground.cgColor)
            CTFontDrawGlyphs(g.font,&id,&p,1,ctx)
            ctx.setStrokeColor(NSColor.systemPink.cgColor)
            ctx.stroke(g.box.offsetBy(dx:p.x,dy:p.y))
            let y = -c.baseline-8/scale
            line(CGPoint(x:p.x,y:y),CGPoint(x:p.x+g.advance,y:y),.systemGreen)
            for x in [p.x,p.x+g.advance] {
                line(CGPoint(x:x,y:y-4/scale),CGPoint(x:x,y:y+4/scale),.systemGreen)
            }
        }
    }
}

final class GlyphInspector: NSWindowController {
    private let proof = GlyphProof()
    private let report = NSTextView()
    private(set) var json = ""
    init() {
        let panel = NSPanel(contentRect:NSRect(x:0,y:0,width:530,height:600),styleMask:[.titled,.closable,.resizable,.utilityWindow],backing:.buffered,defer:false)
        super.init(window:panel)
        panel.title = localized("Glyph Inspector")
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width:480,height:510)
        panel.center()
        let root = panel.contentView!
        let legend = NSTextField(labelWithString:localized("Blue grid    Orange baseline    Teal ascent/descent    Pink ink    Green advance"))
        legend.font = .systemFont(ofSize:11)
        legend.textColor = .secondaryLabelColor
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        report.isEditable = false
        report.isVerticallyResizable = true
        report.autoresizingMask = [.width]
        report.textContainer?.widthTracksTextView = true
        report.textContainerInset = NSSize(width:10,height:10)
        report.font = .monospacedSystemFont(ofSize:12,weight:.regular)
        scroll.documentView = report
        let copy = NSButton(title:localized("Copy JSON"),target:self,action:#selector(copyJSON))
        let stack = NSStackView(views:[proof,legend,scroll,copy])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:14),
            stack.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-14),
            stack.topAnchor.constraint(equalTo:root.topAnchor,constant:14),
            stack.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-14),
            proof.widthAnchor.constraint(equalTo:stack.widthAnchor),
            proof.heightAnchor.constraint(equalToConstant:206),
            scroll.widthAnchor.constraint(equalTo:stack.widthAnchor)
        ])
    }
    required init?(coder:NSCoder) { fatalError() }
    @objc private func copyJSON() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(json,forType:.string)
    }
    func inspect(_ cell:InspectedCell, features:[String:Int]) {
        proof.cell = cell
        func colour(_ c:NSColor) -> String {
            guard let rgb = c.usingColorSpace(.sRGB) else { return "Unknown" }
            return String(format:"#%02X%02X%02X",Int(round(rgb.redComponent*255)),Int(round(rgb.greenComponent*255)),Int(round(rgb.blueComponent*255)))
        }
        let flags: [(CharacterStyle,String)] = [(.bold,"bold"),(.italic,"italic"),(.dim,"faint"),(.underline,"underline"),(.blink,"blink"),(.crossedOut,"strikethrough"),(.inverse,"inverse"),(.invisible,"invisible")]
        let attrs = flags.filter { cell.style.contains($0.0) }.map(\.1)
        let scalars = cell.character.unicodeScalars.map { String(format:"U+%04X",$0.value)+" "+($0.properties.name ?? "Unnamed") }
        let bytes = cell.character.utf8.map { String(format:"%02X",$0) }.joined(separator:" ")
        let colours = [colour(cell.foreground),colour(cell.background)]
        let glyphs: [[String:Any]] = cell.glyphs.map { g in
            let axes = Dictionary(uniqueKeysWithValues:FontTypography.axes(g.font).map { ($0.tag,$0.current) })
            return ["id":Int(g.id),"font":g.font.fontName,"fallback":g.font.fontName != cell.font.fontName,
                    "variation":axes,"advance":g.advance,"bounds":[g.box.minX,g.box.minY,g.box.width,g.box.height],
                    "bearings":[g.box.minX,g.advance-g.box.maxX],"position":[g.position.x,g.position.y]]
        }
        let data:[String:Any] = ["grapheme":cell.character,"unicode":scalars,"utf8":bytes,"width":cell.width,
            "row":cell.row,"column":cell.column,"visualColumns":Array(cell.span),"requested":cell.font.fontName,
            "size":cell.font.pointSize,"baseline":cell.baseline,"foreground":colours[0],"background":colours[1],
            "attributes":attrs,"configuredFeatures":features,"glyphs":glyphs]
        json = (try? String(decoding:JSONSerialization.data(withJSONObject:data,options:[.prettyPrinted,.sortedKeys]),as:UTF8.self)) ?? ""
        var lines = [cell.character+"   "+scalars.joined(separator:" · "),"UTF-8  "+bytes,
            localized("Cell  {0}, {1}    Width  {2}    Cluster  {3}–{4}", values: ["\(cell.column+1)", "\(cell.row+1)", "\(cell.width)", "\(cell.span.lowerBound+1)", "\(cell.span.upperBound)"]),
            localized("Requested  {0}  {1} pt", values: ["\(cell.font.fontName)", "\(cell.font.pointSize)"]),
            localized("Baseline  {0} pt from bottom", values: ["\(cell.baseline)"]), localized("Ink / paper  ")+colours.joined(separator:" / "),
            "ANSI  "+(attrs.isEmpty ? "normal" : attrs.joined(separator:", ")),
            localized("Configured features  ")+(features.isEmpty ? "defaults" : features.keys.sorted().map { "\($0)=\(features[$0]!)" }.joined(separator:"  "))]
        if glyphs.isEmpty { lines.append(localized("No font glyph in the prepared text runs.")) }
        for g in cell.glyphs {
            lines.append(localized("\nGlyph {0}   ", values: ["\(g.id)"])+g.font.fontName+(g.font.fontName != cell.font.fontName ? "  (fallback)" : ""))
            lines.append(String(format:localized("Advance %.2f    Bearings %.2f / %.2f"),g.advance,g.box.minX,g.advance-g.box.maxX))
            lines.append(String(format:localized("Ink  x %.2f  y %.2f  w %.2f  h %.2f"),g.box.minX,g.box.minY,g.box.width,g.box.height))
            let axes = FontTypography.axes(g.font)
            if !axes.isEmpty { lines.append(axes.map { "\($0.tag) \($0.current)" }.joined(separator:"   ")) }
        }
        report.string = lines.joined(separator:"\n")
        report.scrollToBeginningOfDocument(nil)
        showWindow(nil)
    }
}
