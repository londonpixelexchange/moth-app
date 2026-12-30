// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

/// Recognise seven-bit controls across PTY chunks without retaining plain text.
private struct ControlReader {
    enum State { case idle, escape, intermediate, csi, string }
    var state = State.idle
    var bytes:[UInt8] = []
    var escaped = false
    var truncated = false
    mutating func read(_ data:ArraySlice<UInt8>,emit:(String)->Void) {
        for b in data {
            if state == .idle {
                if b == 27 { state = .escape; bytes = [27] }
                continue
            }
            if b == 24 || b == 26 { self = ControlReader(); continue }
            if state != .string && b == 27 {
                self = ControlReader()
                state = .escape
                bytes = [27]
                continue
            }
            if bytes.count < 192 { bytes.append(b) } else { truncated = true }
            switch state {
            case .idle: continue
            case .escape:
                if b == 91 { state = .csi; continue }
                if [93,80,88,94,95].contains(b) { state = .string; continue }
                if (32...47).contains(b) { state = .intermediate; continue }
            case .intermediate:
                if (32...47).contains(b) { continue }
            case .csi:
                if b < 64 { continue }
            case .string:
                let done = (escaped && b == 92) || (bytes[1] == 93 && b == 7)
                escaped = b == 27
                if !done { continue }
            }
            emit(describe(b))
            self = ControlReader()
        }
    }
    private func describe(_ final:UInt8) -> String {
        let raw = "ESC "+String(decoding:bytes.dropFirst().map { (32...126).contains($0) ? $0 : 46 },as:UTF8.self)+(truncated ? "…" : "")
        let label:String
        switch state {
        case .csi:
            let names:[UInt8:String] = [65:localized("Cursor up"),66:localized("Cursor down"),67:localized("Cursor right"),68:localized("Cursor left"),71:localized("Cursor column"),
                72:localized("Cursor position"),102:localized("Cursor position"),74:localized("Erase display"),75:localized("Erase line"),104:localized("Set mode"),108:localized("Reset mode"),
                109:localized("SGR · text attributes"),110:localized("Device status query"),82:localized("Cursor report"),99:localized("Device attributes"),
                114:localized("Scrolling region"),116:localized("Window operation"),126:localized("Key or paste boundary")]
            let params = String(decoding:bytes.dropFirst(2).dropLast().filter { (48...63).contains($0) },as:UTF8.self)
            label = "CSI · "+(names[final] ?? localized("Control"))+" "+params
        case .string:
            switch bytes[1] {
            case 93:
                let code = String(decoding:bytes.dropFirst(2).prefix { (48...57).contains($0) },as:UTF8.self)
                let names = ["0":localized("Title"),"2":localized("Title"),"4":localized("Palette"),"7":localized("Directory"),"8":localized("Hyperlink"),"52":localized("Clipboard"),"133":localized("Shell integration")]
                label = "OSC "+code+" · "+(names[code] ?? localized("Operating system command"))
            case 80: label = localized("DCS · Device control string")
            case 95: label = localized("APC · Application command")
            case 94: label = localized("PM · Privacy message")
            default: label = localized("SOS · String")
            }
        default:
            label = "ESC · "+([55:localized("Save cursor"),56:localized("Restore cursor"),68:localized("Index"),77:localized("Reverse index"),99:localized("Reset")][Int(final)] ?? localized("Escape"))
        }
        return label+"    "+raw
    }
}

final class ProtocolInspector:NSWindowController,NSWindowDelegate,NSSearchFieldDelegate {
    private weak var source:ShellView?
    private var readers = [ControlReader(),ControlReader()]
    private var start = ProcessInfo.processInfo.systemUptime
    private var pending = false
    private(set) var entries:[String] = []
    private let search = NSSearchField()
    private let pause = NSButton()
    private let text = NSTextView()
    private let direction = NSPopUpButton()
    private var paused = false
    init() {
        let w = NSWindow(contentRect:NSRect(x:0,y:0,width:840,height:440),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
        super.init(window:w)
        w.delegate = self
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width:560,height:260)
        w.title = localized("Protocol Inspector")
        w.center()
        search.placeholderString = localized("Filter sequences")
        search.delegate = self
        direction.addItems(withTitles:[localized("Both directions"),localized("Incoming"),localized("Outgoing")])
        direction.target = self
        direction.action = #selector(refresh)
        pause.title = localized("Pause")
        pause.bezelStyle = .rounded
        pause.target = self
        pause.action = #selector(toggle)
        let controls = NSStackView(views:[search,direction,pause,NSButton(title:localized("Terminal queries"),target:self,action:#selector(showQueries)),NSButton(title:localized("Clear Trace"),target:self,action:#selector(clear))])
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        text.isEditable = false
        text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize:12,weight:.regular)
        text.textContainerInset = NSSize(width:8,height:8)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        let stack = NSStackView(views:[controls,scroll])
        stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top:12,left:12,bottom:12,right:12)
        w.contentView = stack
        controls.widthAnchor.constraint(equalTo:stack.widthAnchor,constant:-24).isActive = true
        scroll.widthAnchor.constraint(equalTo:controls.widthAnchor).isActive = true
        w.setContentSize(NSSize(width:840,height:440))
    }
    required init?(coder:NSCoder) { fatalError() }
    func attach(_ view:ShellView) {
        source?.inspector = nil
        clear()
        source = view
        view.inspector = self
        paused = false
        pause.title = localized("Pause")
        window?.title = localized("Protocol Inspector · Live")
        showWindow(nil)
    }
    func windowWillClose(_ notification:Notification) {
        source?.inspector = nil
        source = nil
        clear()
        search.stringValue = ""
    }
    @objc private func showQueries() {
        guard let totals = source?.getTerminal().queryCounts, let window else { return }
        let alert = NSAlert()
        alert.messageText = localized("Terminal queries")
        let rows: [(String,String,UInt64)] = [
            (localized("Screen checksum"),localized("Blocked"),totals.blockedChecksums),
            (localized("Pixel dimensions"),localized("Blocked"),totals.blockedPixels),
            (localized("Pixel dimensions"),localized("Allowed"),totals.allowedPixels),
            (localized("Colours"),localized("Standardised"),totals.standardisedColours),
            (localized("Colours"),localized("Allowed"),totals.allowedColours),
            (localized("Cursor position"),localized("Allowed"),totals.cursorPositions)
        ]
        alert.informativeText = rows.map { "\($0.0) · \($0.1)  \($0.2)" }.joined(separator:"\n")
        alert.beginSheetModal(for:window)
    }
    @objc func clear() {
        readers = [ControlReader(),ControlReader()]
        entries.removeAll()
        start = ProcessInfo.processInfo.systemUptime
        text.string = ""
    }
    @objc func toggle() {
        paused.toggle()
        readers = [ControlReader(),ControlReader()]
        pause.title = paused ? localized("Resume") : localized("Pause")
        window?.title = paused ? localized("Protocol Inspector · Paused") : localized("Protocol Inspector · Live")
    }
    func receive(_ bytes:ArraySlice<UInt8>,outgoing:Bool) {
        guard !paused else { return }
        let time = ProcessInfo.processInfo.systemUptime-start
        readers[outgoing ? 1 : 0].read(bytes) { entry in
            if entries.count >= 1000 { entries.removeFirst(100) }
            entries.append((outgoing ? "OUT " : "IN  ")+String(format:"%9.3f  ",time)+entry)
            if !pending {
                pending = true
                DispatchQueue.main.asyncAfter(deadline:.now()+0.15) { [weak self] in self?.pending = false; self?.refresh() }
            }
        }
    }
    func controlTextDidChange(_ obj:Notification) { refresh() }
    @objc private func refresh() {
        let prefix = ["","IN ","OUT "][direction.indexOfSelectedItem]
        let query = search.stringValue
        let visible = entries.filter { $0.hasPrefix(prefix) && (query.isEmpty || $0.localizedCaseInsensitiveContains(query)) }
        text.string = visible.joined(separator:"\n")
        text.scrollToEndOfDocument(nil)
    }
}

extension App {
    @objc func inspectProtocol(_ sender:Any?) {
        guard let t = active?.workspace.active?.terminal else { return }
        if t.inspector != nil { protocolInspector.showWindow(nil); return }
        let alert = NSAlert()
        alert.messageText = localized("Inspect terminal control sequences?")
        alert.informativeText = localized("Incoming and outgoing controls can contain private paths, clipboard contents or input. This replaces any previous trace. Closing the inspector clears its in-memory history.")
        alert.addButton(withTitle:localized("Cancel"))
        alert.addButton(withTitle:localized("Start Inspecting"))
        if alert.runModal() == .alertSecondButtonReturn { protocolInspector.attach(t) }
    }
}
