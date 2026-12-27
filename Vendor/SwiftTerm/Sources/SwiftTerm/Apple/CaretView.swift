//
//  File.swift
//  
//
//  Created by Miguel de Icaza on 4/16/23.
//

import Foundation
import CoreText

extension CaretView {
    func drawCursor (in context: CGContext, hasFocus: Bool) {
        guard let ctline else {
            return
        }
        guard let terminal else {
            return
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: [bounds])
        context.clear(bounds)
        
        #if os(macOS) || os(iOS) || os(visionOS)
        func rounded(_ rect: CGRect) -> CGPath {
            let radius = min(cornerRadius, min(rect.width,rect.height)/2)
            return CGPath(roundedRect:rect,cornerWidth:radius,cornerHeight:radius,transform:nil)
        }
        #else
        let thickness: CGFloat = 2
        #endif
        if !hasFocus {
            context.setStrokeColor(bgColor)
            context.setLineWidth(3)
            #if os(macOS) || os(iOS) || os(visionOS)
            if cornerRadius > 0 {
                context.addPath(rounded(bounds))
                context.strokePath()
                return
            }
            #endif
            context.stroke(bounds)
            return
        }
        context.setFillColor(bgColor)
        let region: CGRect
        switch style {
        case .blinkBar, .steadyBar:
            region = CGRect (x: 0, y: 0, width: min(thickness,bounds.width), height: bounds.height)
        case .blinkBlock, .steadyBlock:
            region = bounds
        case .blinkUnderline, .steadyUnderline:
            region = CGRect (x: 0, y: 0, width: bounds.width, height: min(thickness,bounds.height))
        }
        #if os(macOS) || os(iOS) || os(visionOS)
        if cornerRadius > 0 { context.addPath(rounded(region)); context.clip() }
        fillPaint(in: context, region: region)
        #else
        context.fill([region])
        #endif

        let lineDescent = CTFontGetDescent(terminal.fontSet.normal)
        let lineLeading = CTFontGetLeading(terminal.fontSet.normal)
        var yOffset = ceil(lineDescent+lineLeading)
        #if os(macOS)
        let naturalHeight = ceil(CTFontGetAscent(terminal.fontSet.normal)+lineDescent+lineLeading)
        yOffset += floor((bounds.height-naturalHeight)/2)
        #endif
        
        guard style == .steadyBlock || style  == .blinkBlock else {
            return
        }
        #if os(macOS)
        context.setShouldAntialias(terminal.antialiasText)
        context.setAllowsAntialiasing(terminal.antialiasText)
        context.setShouldSmoothFonts(terminal.antialiasText)
        context.setAllowsFontSmoothing(terminal.antialiasText)
        #endif
        let buffer = terminal.terminal.displayBuffer
        switch buffer.lines[buffer.yBase+buffer.y].renderMode {
        case .single: break
        case .doubleWidth: context.scaleBy(x:2,y:1)
        case .doubledTop:
            context.translateBy(x:0,y:-bounds.height); context.scaleBy(x:2,y:2)
        case .doubledDown: context.scaleBy(x:2,y:2)
        }
        let caretFG = caretTextColor ?? terminal.nativeForegroundColor
        context.setFillColor(caretFG.cgColor)
        let row = buffer.yBase+buffer.y,line = buffer.lines[row],cell = line[buffer.x]
        if let glyph = terminal.terminal.protocolGlyphs[UInt32(bitPattern:cell.code)] {
            let blank = buffer.x+1 < buffer.cols && [0,32].contains(line[buffer.x+1].code)
            let width = max(1,Int(cell.width)) > 1 ? Int(cell.width):(glyph.width == 2 && blank ? 2:1)
            glyph.draw(in:context,span:CGRect(x:0,y:0,width:bounds.width*CGFloat(width),height:bounds.height),baseline:yOffset)
            return
        }
        if let bidi = terminal.bidiLayout(line:line,cols:buffer.cols) {
            // Draw the original shaped row through the cursor clip. Re-shaping
            // just one Arabic character would lose its joining context.
            let info = terminal.buildAttributedString(row:row,line:line,cols:buffer.cols)
            context.translateBy(x:-CGFloat(bidi.visual(buffer.x))*terminal.cellDimension.width,y:yOffset)
            for segment in info.segments { for run in segment.runs {
                run.glyphs.withUnsafeBufferPointer { glyphs in run.positions.withUnsafeBufferPointer { positions in
                    if !glyphs.isEmpty { CTFontDrawGlyphs(run.font,glyphs.baseAddress!,positions.baseAddress!,glyphs.count,context) }
                } }
            } }
            return
        }
        for run in CTLineGetGlyphRuns(ctline) as? [CTRun] ?? [] {
            let runGlyphsCount = CTRunGetGlyphCount(run)
            let runAttributes = CTRunGetAttributes(run) as? [NSAttributedString.Key: Any] ?? [:]
            let runFont = runAttributes[.font] as! TTFont

            let runGlyphs = [CGGlyph](unsafeUninitializedCapacity: runGlyphsCount) { (bufferPointer, count) in
                CTRunGetGlyphs(run, CFRange(), bufferPointer.baseAddress!)
                count = runGlyphsCount
            }

            var positions = runGlyphs.enumerated().map { (i: Int, glyph: CGGlyph) -> CGPoint in
                CGPoint(x: 0, y: yOffset)
            }
            CTFontDrawGlyphs(runFont, runGlyphs, &positions, positions.count, context)
        }
    }
}
