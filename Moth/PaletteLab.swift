// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

/// Linear-light previews. Simulation is advisory and never changes the palette.
final class PaletteLab: NSView {
    static let linearSpace = NSColorSpace(cgColorSpace:CGColorSpace(name:CGColorSpace.linearSRGB)!)!
    static let modes = [localized("Original"),localized("Protanopia"),localized("Deuteranopia"),localized("Tritanopia"),localized("Greyscale")]
    // Full-severity Machado, Oliveira and Fernandes colour vision matrices.
    static let matrices: [[SIMD3<Double>]] = [
        [],
        [[0.152286,1.052583,-0.204868],[0.114503,0.786281,0.099216],[-0.003882,-0.048116,1.051998]],
        [[0.367322,0.860646,-0.227968],[0.280085,0.672501,0.047413],[-0.011820,0.042940,0.968881]],
        [[1.255528,-0.076749,-0.178779],[-0.078411,0.930809,0.147602],[0.004733,0.691367,0.303900]],
        Array(repeating:[0.2126,0.7152,0.0722],count:3)
    ]
    static func simulate(_ color:NSColor,mode:Int) -> NSColor {
        guard mode > 0, matrices.indices.contains(mode),let c = color.usingColorSpace(linearSpace) else { return color }
        let input = SIMD3<Double>(c.redComponent,c.greenComponent,c.blueComponent)
        let output = matrices[mode].map { min(1,max(0,($0*input).sum())) }
        return NSColor(colorSpace:linearSpace,components:output.map { CGFloat($0) }+[1],count:4)
    }
    static func contrast(_ a:NSColor,_ b:NSColor) -> Double {
        func light(_ color:NSColor) -> Double {
            let c = color.usingColorSpace(linearSpace) ?? .black
            return 0.2126*c.redComponent+0.7152*c.greenComponent+0.0722*c.blueComponent
        }
        let x = light(a),y = light(b)
        return (max(x,y)+0.05)/(min(x,y)+0.05)
    }
    var mode = 0 { didSet { needsDisplay = true } }
    private var paper = NSColor.black
    private var inks: [NSColor] = []
    func refresh(_ config:Configuration) {
        paper = config.background.style == "solid" ? config.background.paint.resolved(config.colors.0)[0] : config.colors.0
        inks = config.resolvedANSIColors.map(NSColor.hex)
        needsDisplay = true
    }
    override func draw(_ dirtyRect:NSRect) {
        let bg = Self.simulate(paper,mode:mode)
        bg.setFill()
        NSBezierPath(roundedRect:bounds,xRadius:8,yRadius:8).fill()
        let width = bounds.width/8
        var labels: [String] = []
        for (i,ink) in inks.enumerated() {
            let fg = Self.simulate(ink,mode:mode)
            let ratio = Self.contrast(fg,bg)
            let x = CGFloat(i%8)*width, y = CGFloat(1-i/8)*50
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            ("Aa" as NSString).draw(in:NSRect(x:x,y:y+20,width:width,height:25),withAttributes:[.font:NSFont.monospacedSystemFont(ofSize:17,weight:.medium),.paragraphStyle:style,.foregroundColor:fg])
            let label = String(format:"%.1f:1",ratio)
            labels.append("ANSI \(i) \(label)")
            let neutral:NSColor = Self.contrast(.white,bg) > Self.contrast(.black,bg) ? .white : .black
            (label as NSString).draw(in:NSRect(x:x,y:y+5,width:width,height:15),withAttributes:[.font:NSFont.monospacedDigitSystemFont(ofSize:11,weight:ratio < 4.5 ? .bold : .regular),.paragraphStyle:style,.foregroundColor:neutral])
        }
        setAccessibilityLabel(labels.joined(separator:", "))
    }
}
