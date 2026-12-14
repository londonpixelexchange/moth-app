// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftTerm

/// Timers are installed only while an overlay is present.
final class SessionMap: NSView {
    weak var source: ShellView?
    var matches: [Int] = [] { didSet { needsDisplay = true } }
    private var timer: Timer?
    private var previous: [Int] = []
    var matchRows: [Int] {
        guard let term = source?.getTerminal() else { return [] }
        let top = term.historyTop, rows = term.historyRows
        return matches.compactMap { (top..<(top+rows)).contains($0) ? $0-top : nil }
    }
    override var isFlipped: Bool { true }
    override func viewDidMoveToWindow() {
        timer?.invalidate()
        guard window != nil else { return }
        toolTip = localized("Prompt · grey    Command · blue    Failed · red    Find · yellow")
        setAccessibilityLabel(localized("Scrollback overview"))
        let t = Timer(timeInterval:0.12,repeats:true) { [weak self] _ in
            guard let self,let term = self.source?.getTerminal() else { return }
            let next = [term.historyRows,term.buffer.yDisp,term.rows,term.historyTop,term.semanticRevision]
            if self.previous != next { self.previous = next; self.needsDisplay = true }
        }
        timer = t
        RunLoop.main.add(t,forMode:.common)
    }
    override func draw(_ dirtyRect:NSRect) {
        guard let terminal = source?.getTerminal(),!terminal.isCurrentBufferAlternate else { return }
        let unit = bounds.height/CGFloat(max(1,terminal.historyRows))
        NSColor.labelColor.withAlphaComponent(0.06).setFill()
        bounds.fill()
        let height = max(5,CGFloat(terminal.rows)*unit)
        let viewport = NSRect(x:0,y:min(bounds.height-height,CGFloat(terminal.buffer.yDisp)*unit),width:bounds.width,height:height)
        NSColor.controlAccentColor.withAlphaComponent(0.27).setFill()
        NSBezierPath(roundedRect:viewport,xRadius:3,yRadius:3).fill()
        var ticks = Set<Int>()
        for mark in terminal.semanticRows {
            let y = Int(CGFloat(mark.row)*unit)
            let priority = mark.failed ? 2 : mark.prompt ? 0 : 1
            if ticks.insert(y*4+priority).inserted {
                (mark.failed ? NSColor.systemRed : mark.prompt ? .secondaryLabelColor : .systemBlue).setFill()
                NSRect(x:mark.prompt ? 1:5,y:CGFloat(y),width:mark.prompt ? 3:7,height:mark.failed ? 3:2).fill()
            }
        }
        NSColor.systemYellow.setFill()
        for row in matchRows where ticks.insert(Int(CGFloat(row)*unit)*4+3).inserted {
            NSRect(x:13,y:floor(CGFloat(row)*unit),width:4,height:2).fill()
        }
    }
    override func mouseDown(with event:NSEvent) { navigate(convert(event.locationInWindow,from:nil).y) }
    override func mouseDragged(with event:NSEvent) { mouseDown(with:event) }
    func navigate(_ y:CGFloat) {
        guard let source else { return }
        let t = source.getTerminal()
        guard !t.isCurrentBufferAlternate,t.historyRows > t.rows else { return }
        let target = y/max(1,bounds.height)*CGFloat(t.historyRows)-CGFloat(t.rows)/2
        source.scroll(toPosition:min(1,max(0,target/CGFloat(t.historyRows-t.rows))))
        needsDisplay = true
    }
}

final class RenderHUD: NSView {
    weak var source: ShellView?
    var received = 0
    private var timer: Timer?
    private var stamp = CACurrentMediaTime()
    private var rows: [(String, String)] = []
    private let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
    private var labelWidth: CGFloat = 0
    private var valueWidth: CGFloat = 0
    private var lineHeight: CGFloat = 16
    var summary: String { rows.map { $0.0 + " " + $0.1 }.joined(separator: "\n") }
    override var intrinsicContentSize: NSSize {
        NSSize(width: max(192, labelWidth + valueWidth + 36), height: CGFloat(rows.count) * lineHeight + 40)
    }
    private var samples: [Double] = []
    override func hitTest(_ point:NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        timer?.invalidate()
        guard window != nil else { return }
        stamp = CACurrentMediaTime()
        let t = Timer(timeInterval:0.5,repeats:true) { [weak self] _ in self?.sample() }
        timer = t
        RunLoop.main.add(t,forMode:.common)
        sample()
    }
    func sample() {
        guard let source else { return }
        let now = CACurrentMediaTime()
        let rate = Double(received)/max(0.001,now-stamp)/1024
        received = 0
        stamp = now
        let gpu = source.usesGPU && source.gpuRenderedFrames > 0
        let elapsed = gpu ? source.gpuLastDeviceSeconds : source.nativeFrameTime
        func ms(_ seconds:Double?) -> String { seconds.map { String(format:"%.2f ms",$0*1000) } ?? "—" }
        func percent(_ rate:Double?) -> String { rate.map { String(format:"%.1f%%",$0*100) } ?? "—" }
        let queue = source.gpuFrameQueueStatistics
        let age = queue["lastCompletionAgeNanoseconds"].flatMap { $0 > 0 ? Double($0)/1e9 : nil }
        let count = gpu ? String(source.gpuRenderedFrames) : String(source.nativeFrames)
        rows = [
            (gpu ? localized("METAL") : localized("NATIVE"), localized("{0} frames", values: [count])),
            (gpu ? localized("Device") : localized("CPU draw"), ms(elapsed)),
            (localized("PTY"), String(format: localized("%.1f KiB/s"), rate)),
            (localized("Changed cells"), localized("{0} cells", values: [String(source.changedCells)]))
        ]
        if gpu {
            rows += [
                (localized("Submit"), ms(source.gpuLastSubmissionSeconds)),
                (localized("Completion"), ms(age)),
                (localized("Glyph hits"), percent(source.glyphHitRate)),
                (localized("Shape hits"), percent(source.shapeHitRate)),
                (localized("Atlas"), String(format: localized("%.1f MiB"), Double(source.gpuAtlasBytes)/1048576))
            ]
        }
        func size(_ text: String) -> NSSize { (text as NSString).size(withAttributes: [.font: font]) }
        labelWidth = ceil(rows.map { size($0.0).width }.max() ?? 0)
        valueWidth = ceil(rows.map { size($0.1).width }.max() ?? 0)
        lineHeight = max(16, ceil(rows.map { max(size($0.0).height, size($0.1).height) }.max() ?? 0))
        invalidateIntrinsicContentSize()
        samples.append(elapsed ?? 0)
        if samples.count > 48 { samples.removeFirst() }
        needsDisplay = true
    }
    override func draw(_ dirtyRect:NSRect) {
        let height = intrinsicContentSize.height
        let rect = CGRect(x:0,y:bounds.height-height,width:bounds.width,height:height)
        NSColor.black.withAlphaComponent(0.83).setFill()
        NSBezierPath(roundedRect:rect,xRadius:10,yRadius:10).fill()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white, .paragraphStyle: paragraph]
        let available = max(0, bounds.width - 36)
        let left = min(labelWidth, max(available * 0.45, available - valueWidth))
        for (index, row) in rows.enumerated() {
            let y = rect.maxY - 9 - CGFloat(index + 1) * lineHeight
            (row.0 as NSString).draw(in: NSRect(x: 12, y: y, width: left, height: lineHeight), withAttributes: attributes)
            (row.1 as NSString).draw(in: NSRect(x: 24 + left, y: y, width: available - left, height: lineHeight), withAttributes: attributes)
        }
        NSColor.systemMint.setFill()
        for (i,s) in samples.enumerated() {
            NSRect(x:12+CGFloat(i)*3.5,y:rect.minY+9,width:2.5,height:min(19,max(1,s*1000))).fill()
        }
    }
}
