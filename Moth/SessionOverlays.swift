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
        toolTip = "Prompt · grey    Command · blue    Failed · red    Find · yellow"
        setAccessibilityLabel("Scrollback overview")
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
    private(set) var summary = ""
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
        var rows = [gpu ? "METAL   \(source.gpuRenderedFrames) frames" : "NATIVE  \(source.nativeFrames) frames",
                    (gpu ? "Device      " : "CPU draw    ")+ms(elapsed),
                    String(format:"PTY         %.1f KiB/s",rate),
                    "Changed     \(source.changedCells) cells"]
        if gpu {
            rows += ["Submit      "+ms(source.gpuLastSubmissionSeconds),
                     "Completion  "+ms(age),"Glyph hits  "+percent(source.glyphHitRate),
                     "Shape hits  "+percent(source.shapeHitRate),
                     String(format:"Atlas       %.1f MiB",Double(source.gpuAtlasBytes)/1048576)]
        }
        summary = rows.joined(separator:"\n")
        samples.append(elapsed ?? 0)
        if samples.count > 48 { samples.removeFirst() }
        needsDisplay = true
    }
    override func draw(_ dirtyRect:NSRect) {
        let height: CGFloat = summary.contains("METAL") ? 178 : 102
        let rect = CGRect(x:0,y:bounds.height-height,width:bounds.width,height:height)
        NSColor.black.withAlphaComponent(0.83).setFill()
        NSBezierPath(roundedRect:rect,xRadius:10,yRadius:10).fill()
        (summary as NSString).draw(in:rect.insetBy(dx:12,dy:9),withAttributes:[.font:NSFont.monospacedSystemFont(ofSize:11,weight:.medium),.foregroundColor:NSColor.white])
        NSColor.systemMint.setFill()
        for (i,s) in samples.enumerated() {
            NSRect(x:12+CGFloat(i)*3.5,y:rect.minY+9,width:2.5,height:min(19,max(1,s*1000))).fill()
        }
    }
}
