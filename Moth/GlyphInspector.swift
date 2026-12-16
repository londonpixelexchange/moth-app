// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import CoreText
import SwiftTerm
import SwiftUI

private final class GlyphProof: NSView {
    var guides = Set(ProofGuide.allCases) { didSet { needsDisplay = true } }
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
        if guides.contains(.grid) {
            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.stroke(CGRect(x:0,y:0,width:w,height:c.size.height))
        }
        if c.span.count > 1 && guides.contains(.grid) {
            for i in 1..<c.span.count {
                let x = CGFloat(i)*c.size.width
                line(CGPoint(x:x,y:0),CGPoint(x:x,y:c.size.height),.systemBlue)
            }
        }
        ctx.translateBy(x:0,y:c.baseline)
        let font = c.glyphs.first?.font ?? c.font
        for y in [CTFontGetAscent(font),-CTFontGetDescent(font),0] {
            guard guides.contains(y == 0 ? .baseline : .metrics) else { continue }
            line(CGPoint(x:-12/scale,y:y),CGPoint(x:w+12/scale,y:y),y == 0 ? .systemOrange : .systemTeal)
        }
        ctx.textMatrix = .identity
        for g in c.glyphs {
            var id = g.id, p = g.position
            p.x -= CGFloat(c.span.lowerBound)*c.size.width
            ctx.setFillColor(c.foreground.cgColor)
            CTFontDrawGlyphs(g.font,&id,&p,1,ctx)
            if guides.contains(.ink) {
                ctx.setStrokeColor(NSColor.systemPink.cgColor)
                ctx.stroke(g.box.offsetBy(dx:p.x,dy:p.y))
            }
            guard guides.contains(.advance) else { continue }
            let y = -c.baseline-8/scale
            line(CGPoint(x:p.x,y:y),CGPoint(x:p.x+g.advance,y:y),.systemGreen)
            for x in [p.x,p.x+g.advance] {
                line(CGPoint(x:x,y:y-4/scale),CGPoint(x:x,y:y+4/scale),.systemGreen)
            }
        }
    }
}

struct GlyphForms {
    let stored: String
    let nfc: String
    let nfd: String

    init(_ text: String) {
        stored = text
        nfc = text.precomposedStringWithCanonicalMapping
        nfd = text.decomposedStringWithCanonicalMapping
    }

    func isStored(_ text: String) -> Bool { stored.utf8.elementsEqual(text.utf8) }

    static func code(_ scalar: Unicode.Scalar) -> String {
        String(format:"U+%04X",scalar.value)
    }

    static func scalars(_ text: String) -> [String] {
        text.unicodeScalars.map { code($0)+" "+($0.properties.name ?? "Unnamed") }
    }

    var json: [String:[String:Any]] {
        ["nfc":nfc, "nfd":nfd].mapValues { ["text":$0, "unicode":Self.scalars($0)] }
    }

    static func copy(_ text: String, to board: NSPasteboard = .general) {
        board.clearContents()
        board.setString(text,forType:.string)
    }
}

private enum ProofGuide: String, CaseIterable {
    case grid = "Cell", baseline = "Baseline", metrics = "Ascent / descent", ink = "Ink", advance = "Advance"

    var colour: NSColor {
        switch self {
        case .grid: return .systemBlue
        case .baseline: return .systemOrange
        case .metrics: return .systemTeal
        case .ink: return .systemPink
        case .advance: return .systemGreen
        }
    }
}

private final class ProofSettings: ObservableObject {
    @Published var guides = Set(ProofGuide.allCases)
    @Published var expanded = false
}

private struct ProofCanvas: NSViewRepresentable {
    let cell: InspectedCell
    let guides: Set<ProofGuide>

    func makeNSView(context: Context) -> GlyphProof { GlyphProof() }
    func updateNSView(_ view: GlyphProof, context: Context) {
        view.cell = cell
        view.guides = guides
    }
}

// Draw the mark and its reference circle separately. Shaping them together
// can select incompatible fallback fonts or place the mark outside the row.
struct ScalarPreview: View {
    let scalar: Unicode.Scalar
    let fonts: [NSFont]

    var outline: CGPath? {
        let units = Array(String(scalar).utf16)
        var glyphs = [CGGlyph](repeating:0,count:units.count)
        for font in fonts + [NSFont.systemFont(ofSize:20)] {
            let face = CTFontCreateForString(font,String(scalar) as CFString,CFRange(location:0,length:units.count))
            if CTFontGetGlyphsForCharacters(face,units,&glyphs,units.count),
               let id = glyphs.first, id != 0,
               let path = CTFontCreatePathForGlyph(face,id,nil), !path.boundingBoxOfPath.isEmpty {
                return path
            }
        }
        return nil
    }

    var body: some View {
        Group {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark:
                Canvas { context, size in
                    guard let path = outline else { return }
                    let box = path.boundingBoxOfPath
                    guard box.width > 0, box.height > 0 else { return }
                    let right = scalar.value == 0x3099 || scalar.value == 0x309A
                    let below = scalar.properties.canonicalCombiningClass == .below
                    let centre = CGPoint(x:right ? 10 : 13, y:below ? 10 : 16)
                    let circle = CGRect(x:centre.x-6.5,y:centre.y-6.5,width:13,height:13)
                    context.stroke(Path(ellipseIn:circle),with:.color(.secondary),
                                   style:StrokeStyle(lineWidth:1.3,lineCap:.round,dash:[0.6,3.1]))
                    context.translateBy(x:right ? 19 : 13,y:below ? 21 : 5)
                    let scale = min(13/box.width,7/box.height)
                    context.scaleBy(x:scale,y:-scale)
                    context.translateBy(x:-box.midX,y:-box.midY)
                    context.fill(Path(path),with:.foreground)
                }
            default:
                Text(verbatim:String(scalar)).font(.system(size:17))
            }
        }
        .frame(width:26,height:26).clipped().accessibilityHidden(true)
    }
}

private struct InspectorContent: View {
    let cell: InspectedCell
    let forms: GlyphForms
    let bytes: String
    let json: String
    let details: String
    @ObservedObject var settings: ProofSettings

    private func guide(_ key: ProofGuide) -> some View {
        let enabled = settings.guides.contains(key)
        return Button {
            if enabled { settings.guides.remove(key) } else { settings.guides.insert(key) }
        } label: {
            HStack(spacing:5) {
                Rectangle().fill(Color(nsColor:key.colour)).frame(width:11,height:2)
                Text(localized(key.rawValue)).strikethrough(!enabled)
            }.font(.system(size:11)).opacity(enabled ? 1 : 0.6)
        }.buttonStyle(.plain).accessibilityAddTraits(enabled ? .isSelected : [])
    }

    private var proof: some View {
        VStack(spacing:12) {
            Text(forms.stored.unicodeScalars.map(GlyphForms.code).joined(separator:" "))
                .font(.system(size:11,design:.monospaced)).lineLimit(2)
                .frame(maxWidth:.infinity,alignment:.leading).padding([.horizontal,.top],14)
            ProofCanvas(cell:cell,guides:settings.guides)
            ViewThatFits(in:.horizontal) {
                HStack(spacing:14) { guide(.grid); guide(.baseline); guide(.metrics) }.fixedSize()
                VStack(spacing:10) {
                    HStack(spacing:14) { guide(.grid); guide(.baseline) }
                    guide(.metrics)
                }
            }.padding(.horizontal,8)
            HStack(spacing:14) { guide(.ink); guide(.advance) }.padding(.bottom,18)
        }
        .foregroundStyle(Color(nsColor:cell.foreground))
        .background(Color(nsColor:cell.background.withAlphaComponent(1)))
    }

    private func section(_ title: String, _ text: String) -> some View {
        VStack(alignment:.leading,spacing:6) {
            Divider().padding(.bottom,4)
            let heading = HStack {
                Text(title).fontWeight(.semibold)
                if forms.isStored(text) {
                    Label(localized("In cell"),systemImage:"checkmark").foregroundStyle(Color.accentColor)
                        .font(.system(size:11))
                }
            }
            let copy = Button(localized("Copy text")) { GlyphForms.copy(text) }.buttonStyle(.link)
            ViewThatFits(in:.horizontal) {
                HStack { heading.fixedSize(); Spacer(); copy.fixedSize() }
                VStack(alignment:.leading,spacing:4) { heading; copy }
            }
            ForEach(Array(text.unicodeScalars.enumerated()),id:\.offset) { _, scalar in
                HStack(spacing:8) {
                    ScalarPreview(scalar:scalar,fonts:cell.glyphs.map(\.font) + [cell.font])
                    Text(GlyphForms.code(scalar)).monospaced().frame(minWidth:60,alignment:.leading)
                    Text(scalar.properties.name?.capitalized ?? "Unnamed").fixedSize(horizontal:false,vertical:true)
                }.textSelection(.enabled)
            }
        }
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack(alignment:.firstTextBaseline) {
            Text(key).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospaced().textSelection(.enabled)
        }
    }

    private var report: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:10) {
                Text(forms.nfc.unicodeScalars.count == 1
                     ? forms.nfc.unicodeScalars.first?.properties.name?.capitalized ?? "Unnamed"
                     : forms.stored)
                    .font(.system(size:16,weight:.semibold)).textSelection(.enabled)
                Text("UTF-8  "+bytes).font(.system(size:11,design:.monospaced))
                    .foregroundStyle(.secondary).textSelection(.enabled)
                if !forms.isStored(forms.nfc) && !forms.isStored(forms.nfd) {
                    section(localized("Original"),forms.stored)
                }
                if forms.nfc.utf8.elementsEqual(forms.nfd.utf8) {
                    section("NFC = NFD",forms.nfc)
                } else {
                    section(localized("Composed")+" · NFC",forms.nfc)
                    section(localized("Decomposed")+" · NFD",forms.nfd)
                }
                Divider()
                ForEach(Array(cell.glyphs.enumerated()),id:\.offset) { _, glyph in
                    Text(localized("\nGlyph {0}   ",values:[String(glyph.id)]).trimmingCharacters(in:.whitespacesAndNewlines))
                        .foregroundStyle(.secondary).fontWeight(.semibold)
                    row(localized(glyph.font.fontName == cell.font.fontName ? "Font" : "Fallback"),
                        glyph.font.displayName ?? glyph.font.fontName)
                    row(localized("Advance"),String(format:"%.2f pt",glyph.advance))
                }
                row(localized("Cell"),"\(cell.column+1), \(cell.row+1)  ·  \(cell.width) × 1")
                DisclosureGroup(localized("More details"),isExpanded:$settings.expanded) {
                    Text(details).monospaced().textSelection(.enabled)
                        .frame(maxWidth:.infinity,alignment:.leading).padding(.top,6)
                }
            }.font(.system(size:12)).padding(18)
        }.background(Color(nsColor:.textBackgroundColor))
    }

    var body: some View {
        VStack(spacing:0) {
            GeometryReader { geometry in
                HStack(spacing:0) {
                    proof.frame(width:geometry.size.width*0.42)
                    report
                }
            }
            Divider()
            HStack {
                Text(cell.font.displayName ?? cell.font.fontName).foregroundStyle(.secondary)
                Spacer()
                Button(localized("Copy JSON")) { GlyphForms.copy(json) }
            }.padding(.horizontal,14).padding(.vertical,10)
        }.background(Color(nsColor:.windowBackgroundColor))
    }
}

final class GlyphInspector: NSWindowController {
    private(set) var json = ""
    private let settings = ProofSettings()

    init() {
        let panel = NSPanel(contentRect: NSRect(x:0,y:0,width:704,height:504),
                            styleMask:[.titled,.closable,.resizable,.utilityWindow],backing:.buffered,defer:false)
        super.init(window:panel)
        panel.title = localized("Glyph Inspector")
        panel.isReleasedWhenClosed = false
        panel.contentMinSize = NSSize(width:600,height:360)
        panel.center()
    }

    required init?(coder:NSCoder) { fatalError() }

    func inspect(_ cell:InspectedCell, features:[String:Int]) {
        let forms = GlyphForms(cell.character)
        func colour(_ c:NSColor) -> String {
            guard let rgb = c.usingColorSpace(.sRGB) else { return "Unknown" }
            return String(format:"#%02X%02X%02X",Int(round(rgb.redComponent*255)),Int(round(rgb.greenComponent*255)),Int(round(rgb.blueComponent*255)))
        }
        let flags: [(CharacterStyle,String)] = [(.bold,"bold"),(.italic,"italic"),(.dim,"faint"),(.underline,"underline"),(.blink,"blink"),(.crossedOut,"strikethrough"),(.inverse,"inverse"),(.invisible,"invisible")]
        let attrs = flags.filter { cell.style.contains($0.0) }.map(\.1)
        let scalars = GlyphForms.scalars(cell.character)
        let bytes = cell.character.utf8.map { String(format:"%02X",$0) }.joined(separator:" ")
        let colours = [colour(cell.foreground),colour(cell.background)]
        let glyphs: [[String:Any]] = cell.glyphs.map { g in
            let axes = Dictionary(uniqueKeysWithValues:FontTypography.axes(g.font).map { ($0.tag,$0.current) })
            return ["id":Int(g.id),"font":g.font.fontName,"fallback":g.font.fontName != cell.font.fontName,
                    "variation":axes,"advance":g.advance,"bounds":[g.box.minX,g.box.minY,g.box.width,g.box.height],
                    "bearings":[g.box.minX,g.advance-g.box.maxX],"position":[g.position.x,g.position.y]]
        }
        let data:[String:Any] = ["grapheme":cell.character,"unicode":scalars,"normalization":forms.json,"utf8":bytes,"width":cell.width,
            "row":cell.row,"column":cell.column,"visualColumns":Array(cell.span),"requested":cell.font.fontName,
            "size":cell.font.pointSize,"baseline":cell.baseline,"foreground":colours[0],"background":colours[1],
            "attributes":attrs,"configuredFeatures":features,"glyphs":glyphs]
        json = (try? String(decoding:JSONSerialization.data(withJSONObject:data,options:[.prettyPrinted,.sortedKeys]),as:UTF8.self)) ?? ""
        var lines = [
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
        let content = InspectorContent(cell:cell, forms:forms, bytes:bytes, json:json,
                                       details:lines.joined(separator:"\n"), settings:settings)
        let host = NSHostingView(rootView:content)
        host.sizingOptions = []
        window?.contentView = host
        showWindow(nil)
    }
}
