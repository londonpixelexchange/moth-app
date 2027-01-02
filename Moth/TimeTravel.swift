// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftTerm
import UniformTypeIdentifiers

private final class HistoryCanvas: NSView {
    var surface: ScreenPlayback?
    var frameData: Recording.Frame? { didSet { needsDisplay = true } }
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event:NSEvent) {
        guard let player = window?.windowController as? TimeTravel else { return }
        switch event.keyCode {
        case 49: player.togglePlayback()
        case 123: player.step(-1)
        case 124: player.step(1)
        case 53: player.returnToLive()
        default: break
        }
    }
    override func draw(_ dirtyRect:NSRect) {
        NSColor.underPageBackgroundColor.setFill()
        bounds.fill()
        guard let frameData,let surface,let context = NSGraphicsContext.current?.cgContext else { return }
        do { try surface.draw(frameData.geometry,lines:frameData.lines,in:context,bounds:bounds) }
        catch { (localized("Unable to draw this frame") as NSString).draw(at:NSPoint(x:14,y:14),withAttributes:[.foregroundColor:NSColor.white]) }
    }
}

final class CommandHistory:NSObject,NSTableViewDataSource,NSTableViewDelegate {
    let scroll = NSScrollView(frame:NSRect(x:0,y:0,width:530,height:300))
    let table = NSTableView()
    private let commands:[Recording.Command]
    private let maximum:Int
    init(_ commands:[Recording.Command]) {
        self.commands = commands
        maximum = max(1,commands.compactMap(\.elapsed).max() ?? 0)
        super.init()
        var graphWidth: CGFloat = 238
        for (title,width) in [("Start",86),("Exit",64),("Duration",92),("Relative duration",238)] {
            let column = NSTableColumn(identifier:NSUserInterfaceItemIdentifier(title))
            column.title = localized(title)
            let heading = ceil(column.headerCell.cellSize.width) + 16
            column.minWidth = heading
            if title == "Relative duration" {
                column.width = max(heading, graphWidth)
                column.resizingMask = .autoresizingMask
            } else {
                column.width = max(heading, CGFloat(width))
                graphWidth -= column.width - CGFloat(width)
            }
            table.addTableColumn(column)
        }
        table.rowHeight = 23
        table.allowsEmptySelection = false
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = self
        table.delegate = self
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        table.reloadData()
    }
    func activity(duration:Int) -> NSView {
        let count = min(40,max(1,duration+1))
        var bins = Array(repeating:[Int](),count:count)
        for (row,command) in commands.enumerated() {
            bins[command.start*count/(duration+1)].append(row)
        }
        let peak = max(1,bins.map(\.count).max() ?? 0)
        let strip = NSStackView()
        strip.spacing = 2
        strip.distribution = .fillEqually
        for (i,rows) in bins.enumerated() {
            let failures = rows.filter { (commands[$0].status ?? 0) != 0 }.count
            let tile = NSButton(title:"",target:self,action:#selector(selectBin))
            tile.isBordered = false
            tile.isEnabled = !rows.isEmpty
            tile.tag = rows.first ?? 0
            tile.wantsLayer = true
            tile.layer?.cornerRadius = 3
            let colour:NSColor = rows.isEmpty ? .separatorColor : failures > 0 ? .systemRed : .systemTeal
            tile.layer?.backgroundColor = colour.withAlphaComponent(0.16+0.84*sqrt(CGFloat(rows.count)/CGFloat(peak))).cgColor
            let start = (i*(duration+1)+count-1)/count
            let label = String(format:localized("%.3f s · %d starts · %d failed"),Double(start)/1000,rows.count,failures)
            tile.toolTip = label
            tile.setAccessibilityLabel(label)
            strip.addArrangedSubview(tile)
            tile.heightAnchor.constraint(equalToConstant:22).isActive = true
        }
        let stack = NSStackView(views:[NSTextField(labelWithString:localized("Command starts over time · Red indicates failures")),strip,scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        strip.widthAnchor.constraint(equalToConstant:530).isActive = true
        scroll.widthAnchor.constraint(equalToConstant:530).isActive = true
        scroll.heightAnchor.constraint(equalToConstant:300).isActive = true
        stack.setFrameSize(stack.fittingSize)
        return stack
    }
    @objc private func selectBin(_ sender:NSButton) {
        guard commands.indices.contains(sender.tag) else { return }
        select(commands[sender.tag].index)
    }
    func select(_ index:Int) {
        let row = commands.lastIndex { $0.index <= index } ?? 0
        table.selectRowIndexes(IndexSet(integer:row),byExtendingSelection:false)
        table.scrollRowToVisible(row)
    }
    func numberOfRows(in tableView:NSTableView) -> Int { commands.count }
    func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row:Int) -> NSView? {
        let c = commands[row],failed = (c.status ?? 0) != 0
        let text:String
        switch tableColumn?.identifier.rawValue {
        case "Start": text = String(format:"%02d:%02d.%03d",c.start/60000,c.start/1000%60,c.start%1000)
        case "Exit": text = c.status.map { String($0) } ?? "—"
        case "Duration": text = c.elapsed.map { String(format:"%.3f s",Double($0)/1000) } ?? "—"
        default:
            let bar = NSLevelIndicator()
            bar.levelIndicatorStyle = .continuousCapacity
            bar.maxValue = Double(maximum)
            bar.doubleValue = Double(c.elapsed ?? 0)
            bar.fillColor = failed ? .systemRed : .systemTeal
            bar.isEditable = false
            return bar
        }
        let field = NSTextField(labelWithString:text)
        field.font = .monospacedDigitSystemFont(ofSize:12,weight:.regular)
        return field
    }
}

private final class HistoryMarks:NSView {
    weak var film:Recording?
    var duration = 0
    var jump:((Int)->Void)?
    private func x(_ ms:Int) -> CGFloat {
        7 + max(0,bounds.width-14)*CGFloat(ms)/CGFloat(max(1,duration))
    }
    override func draw(_ dirtyRect:NSRect) {
        guard let film else { return }
        var pixels = [Int:Int]()
        let colors:[NSColor] = [.secondaryLabelColor,.systemTeal,.systemGreen,.systemBlue,.systemRed,.systemOrange]
        for i in film.marked {
            let event = film.events[i], m = event.marks
            let rank = m.bookmark ? 5 : m.failed ? 4 : m.command ? 3 : m.completion ? 2 : m.directory ? 1 : 0
            let column = Int(x(event.ms))
            pixels[column] = max(pixels[column] ?? 0,rank)
        }
        for (column,rank) in pixels {
            colors[rank].setFill()
            NSBezierPath(roundedRect:NSRect(x:column-1,y:0,width:3,height:rank >= 3 ? 10 : 6),xRadius:1,yRadius:1).fill()
        }
    }
    override func mouseDown(with event:NSEvent) {
        guard let film else { return }
        let p = convert(event.locationInWindow,from:nil).x
        func distance(_ i:Int) -> CGFloat { abs(x(film.events[i].ms)-p) }
        if let i = film.marked.min(by:{ distance($0) < distance($1) }),distance(i) <= 9 { jump?(i) }
    }
}

final class TimeTravel: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    weak var app: App?
    private weak var source: ShellView?
    private var capture: ScreenCapture?
    private var started: TimeInterval = 0
    private var clock: Timer?
    private(set) var film = Recording()
    private(set) var trace:OutputTrace?
    private let canvas = HistoryCanvas()
    private let markers = HistoryMarks()
    private let position = NSSlider(value:0,minValue:0,maxValue:1,target:nil,action:nil)
    private let elapsed = NSTextField(labelWithString:"")
    private let rangeLabel = NSTextField(labelWithString:"")
    private let state = NSTextField(labelWithString:"")
    private let play = NSButton()
    private let speeds = NSPopUpButton()
    private let rates = [0.25,0.5,1,2,4,8]
    private var playing = false
    private var lastTick: TimeInterval = 0
    private var time = 0.0
    private(set) var index = -1
    private var lower = 0
    private var upper: Int?
    private var unsaved = false
    private lazy var indicator = NSPanel(contentRect:NSRect(x:0,y:0,width:286,height:40),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
    private let counter = NSTextField(labelWithString:"")
    var recording: Bool { capture != nil }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var milliseconds: Int { Int((now-started)*1000) }
    private var total: Int { recording ? max(milliseconds,film.duration) : film.duration }
    private var last: Int { upper ?? film.events.count-1 }
    private static func stamp(_ ms:Int) -> String {
        String(format:"%02d:%02d.%01d",ms/60000,(ms/1000)%60,(ms/100)%10)
    }
    init(app:App) {
        self.app = app
        super.init(window:nil)
    }
    private(set) var prepared = false
    private func prepareWindow() {
        prepared = true
        let w = NSWindow(contentRect:NSRect(x:0,y:0,width:900,height:580),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
        window = w
        w.title = localized("Time Travel — Recorded History")
        w.minSize = NSSize(width:760,height:360)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        func button(_ label:String,_ action:Selector) -> NSButton { NSButton(title:label,target:self,action:action) }
        func symbol(_ name:String,_ label:String,_ action:Selector) -> NSButton {
            let b = NSButton(image:NSImage(systemSymbolName:name,accessibilityDescription:label)!,target:self,action:action)
            b.toolTip = label
            b.setAccessibilityLabel(label)
            return b
        }
        let status = NSStackView(views:[state,NSView(),button(localized("Markers"),#selector(markMenu(_:))),button(localized("Export…"),#selector(exportClip)),button(localized("Return to Live"),#selector(returnToLive))])
        state.font = .systemFont(ofSize:13,weight:.medium)
        play.title = localized("Play")
        play.target = self
        play.action = #selector(togglePlayback)
        play.bezelStyle = .rounded
        play.widthAnchor.constraint(equalToConstant:68).isActive = true
        speeds.addItems(withTitles:["0.25×","0.5×","1×","2×","4×","8×"])
        speeds.selectItem(at:2)
        speeds.setAccessibilityLabel(localized("Playback speed"))
        position.isContinuous = true
        position.target = self
        position.action = #selector(scrub)
        position.setAccessibilityLabel(localized("Recording position"))
        elapsed.font = .monospacedDigitSystemFont(ofSize:12,weight:.regular)
        rangeLabel.textColor = .secondaryLabelColor
        rangeLabel.font = .monospacedDigitSystemFont(ofSize:11,weight:.regular)
        markers.jump = { [weak self] i in self?.seek(i) }
        markers.toolTip = localized("Click a mark to jump. Orange bookmarks, red failures, blue commands, green completions, teal directory changes and grey prompts.")
        markers.heightAnchor.constraint(equalToConstant:11).isActive = true
        let track = NSStackView(views:[markers,position])
        markers.widthAnchor.constraint(equalTo:position.widthAnchor).isActive = true
        track.orientation = .vertical
        track.spacing = 1
        let timeline = NSStackView(views:[track,elapsed])
        let controls = NSStackView(views:[
            symbol("backward.end.fill",localized("Go to Start"),#selector(firstFrame)),
            symbol("chevron.left",localized("Previous change"),#selector(previous)),play,
            symbol("chevron.right",localized("Next change"),#selector(next)),
            symbol("forward.end.fill",localized("End"),#selector(lastFrame)),speeds,NSView(),
            button(localized("Set In"),#selector(markIn)),button(localized("Set Out"),#selector(markOut)),
            button(localized("Clear Selection"),#selector(clearRange)),button(localized("Save…"),#selector(save))])
        let root = w.contentView!
        root.wantsLayer = true
        let stack = NSStackView(views:[status,canvas,timeline,controls,rangeLabel])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        for v in [status,canvas,timeline,controls] { v.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:16),
            stack.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-16),
            stack.topAnchor.constraint(equalTo:root.topAnchor,constant:10),
            stack.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-12)
        ])
        indicator.isFloatingPanel = true
        indicator.isMovableByWindowBackground = true
        indicator.isReleasedWhenClosed = false
        indicator.hasShadow = true
        indicator.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        indicator.isOpaque = false
        indicator.backgroundColor = .clear
        let strip = NSStackView(views:[counter,button(localized("Review"),#selector(review)),button(localized("Stop"),#selector(stop))])
        strip.wantsLayer = true
        strip.layer?.cornerRadius = 10
        strip.layer?.backgroundColor = NSColor(white:0.12,alpha:0.96).cgColor
        strip.edgeInsets = NSEdgeInsets(top:5,left:12,bottom:5,right:10)
        strip.appearance = NSAppearance(named:.darkAqua)
        counter.textColor = .systemRed
        counter.font = .monospacedDigitSystemFont(ofSize:12,weight:.semibold)
        indicator.contentView = strip
        indicator.setContentSize(NSSize(width:286,height:40))
    }
    required init?(coder:NSCoder) { fatalError() }
    func validateMenuItem(_ item:NSMenuItem) -> Bool {
        switch item.action {
        case #selector(saveDiagnostic): return !recording && trace != nil
        case #selector(start), #selector(startDiagnostic): return !recording && app?.active != nil
        case #selector(stop): return recording
        case #selector(openFile): return !recording
        case #selector(discard): return !recording && !film.events.isEmpty
        default: return !film.events.isEmpty
        }
    }
    private func mayReplace() -> Bool {
        guard !recording else { return false }
        if !unsaved { return true }
        let warning = NSAlert()
        warning.messageText = localized("Discard the unsaved recording?")
        warning.addButton(withTitle:localized("Cancel"))
        warning.addButton(withTitle:localized("Discard"))
        return warning.runModal() == .alertSecondButtonReturn
    }
    @objc func discard() {
        guard mayReplace() else { return }
        close()
        film = Recording()
        trace = nil
        canvas.frameData = nil
        canvas.surface = nil
        source = nil
        unsaved = false
    }
    @objc func start() {
        guard let terminal = app?.active?.workspace.active?.terminal,mayReplace() else { return }
        do { try begin(terminal) } catch { app?.showError(error) }
    }
    @objc func startDiagnostic() {
        guard let terminal = app?.active?.workspace.active?.terminal,mayReplace() else { return }
        let warning = NSAlert()
        warning.messageText = localized("Record raw terminal output?")
        warning.informativeText = localized("This captures concealed text, echoed input and control sequences that may contain secrets. Parser checkpoints also retain scrollback in memory. Only Save Diagnostic Trace writes the raw output to disk.")
        warning.addButton(withTitle:localized("Cancel"))
        warning.addButton(withTitle:localized("Record Output"))
        guard warning.runModal() == .alertSecondButtonReturn else { return }
        do { try begin(terminal,diagnostic:true) } catch { app?.showError(error) }
    }
    func begin(_ terminal:ShellView,diagnostic:Bool = false) throws {
        guard !recording else { return }
        let reader = ScreenCapture(), fresh = Recording(captureState:true)
        try fresh.capture(terminal,using:reader,ms:0)
        if !prepared { prepareWindow() } else { close() }
        source = terminal
        film = fresh
        trace = diagnostic ? OutputTrace() : nil
        if let trace {
            trace.commit(terminal.getTerminal(),film:fresh)
            terminal.diagnosticOutput = { [weak self] in self?.receive($0,raw:true) }
            terminal.getTerminal().historyInput = { [weak self] in self?.receive($0,raw:false) }
        }
        capture = reader
        started = now
        unsaved = true
        reset(font:terminal.font)
        terminal.getTerminal().historyBoundary = { [weak fresh] in fresh?.note($0) }
        terminal.getTerminal().screenChanged = { [weak self] in self?.record() }
        if let frame = terminal.window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            indicator.setFrameTopLeftPoint(NSPoint(x:frame.maxX-indicator.frame.width-16,y:frame.maxY-16))
        }
        indicator.orderFront(nil)
        tick()
        schedule()
    }
    private func receive(_ data:ArraySlice<UInt8>,raw:Bool) {
        do { try trace?.receive(data,raw:raw) } catch { finish(error) }
    }
    private func record() {
        guard let source,let capture else { return }
        do {
            try film.capture(source,using:capture,ms:milliseconds,force:trace?.pending == true)
            trace?.commit(source.getTerminal(),film:film)
        }
        catch { finish(error) }
    }
    private func finish(_ error:Error?) {
        source?.diagnosticOutput = nil
        source?.getTerminal().historyInput = nil
        source?.getTerminal().historyBoundary = nil
        source?.getTerminal().screenChanged = nil
        capture = nil
        indicator.orderOut(nil)
        schedule()
        if window?.isVisible == true { updateLabels() }
        if let error { DispatchQueue.main.async { [weak self] in self?.app?.showError(error) } }
    }
    @objc func stop() {
        guard let capture else { return }
        do {
            if let source {
                try film.capture(source,using:capture,ms:milliseconds,force:true)
                trace?.commit(source.getTerminal(),film:film)
            }
            finish(nil)
        } catch { finish(error) }
        review()
    }
    private func reset(font:NSFont) {
        playing = false
        play.title = localized("Play")
        window?.title = trace == nil ? localized("Time Travel") : localized("Time Travel · Diagnostic Recording")
        canvas.surface = ScreenPlayback(font:font)
        markers.film = film
        markers.needsDisplay = true
        lower = 0
        upper = nil
        index = -1
        seek(0)
    }
    @objc func review() {
        guard !film.events.isEmpty else { return }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(canvas)
        tick()
        schedule()
    }
    @objc func returnToLive() {
        close()
        source?.window?.makeKeyAndOrderFront(nil)
        if let source { source.window?.makeFirstResponder(source) }
    }
    func windowWillClose(_ notification:Notification) {
        pause()
    }
    private func schedule() {
        clock?.invalidate()
        guard recording || playing else { clock = nil; return }
        let timer = Timer(timeInterval:playing ? 1/30.0 : 0.1,repeats:true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer,forMode:.common)
        clock = timer
    }
    private func tick() {
        if recording {
            if source == nil { finish(nil); return }
            if source?.sessionEnded == true { stop(); return }
            if milliseconds > Recording.durationLimit { finish(ScreenHistoryError.limit) }
            counter.stringValue = (trace == nil ? "● REC  " : "● RAW  ")+Self.stamp(total)
        }
        guard window?.isVisible == true else { return }
        if playing {
            let stamp = now
            time += (stamp-lastTick)*1000*rates[speeds.indexOfSelectedItem]
            lastTick = stamp
            let end = upper == nil ? total : film.events[last].ms
            time = min(time,Double(end))
            display(min(last,film.index(at:Int(time))))
            if time >= Double(end) { pause() }
        }
        updateLabels()
    }
    private func display(_ i:Int) {
        guard index != i,let frame = film.frame(i) else { return }
        canvas.frameData = frame
        index = i
    }
    private func updateLabels() {
        guard film.events.indices.contains(index) else { return }
        let g = film.events[index].geometry
        state.stringValue = (recording ? localized("History   •   Recording continues") : localized("Recorded history")) +
            "     \(g.columns) × \(g.rows)"+(g.alternate ? localized("   ·   Alternate screen") : "")
        if markers.duration != total {
            markers.duration = total
            markers.needsDisplay = true
        }
        position.maxValue = Double(max(1,total))
        position.doubleValue = time
        elapsed.stringValue = Self.stamp(Int(time))+" / "+Self.stamp(total)
        let range = lower == 0 && upper == nil ? localized("Entire recording") : localized("Selection   ")+Self.stamp(film.events[lower].ms)+" – "+Self.stamp(film.events[last].ms)
        let m = film.events[index].marks
        var labels:[String] = []
        if m.bookmark { labels.append(localized("Bookmark")) }
        if m.prompt { labels.append(localized("Prompt")) }
        if m.directory { labels.append(localized("Directory change")) }
        if m.command { labels.append(localized("Command")) }
        if m.completion {
            labels.append(m.status.map { localized("Exit {0}", values: ["\($0)"]) } ?? localized("Finished"))
            if let start = film.marked.last(where:{ $0 <= index && film.events[$0].marks.command }) {
                labels.append(Self.stamp(film.events[index].ms-film.events[start].ms))
            }
        }
        let detail = labels.isEmpty ? "" : "   ·   "+labels.joined(separator:" · ")
        rangeLabel.stringValue = range+detail+"     ·     "+ByteCountFormatter.string(fromByteCount:Int64(film.bytes),countStyle:.file)+" total"
    }
    private func pause() {
        playing = false
        play.title = localized("Play")
        schedule()
    }
    private func seek(_ i:Int) {
        pause()
        display(i)
        time = Double(film.events[i].ms)
        updateLabels()
    }
    @objc private func firstFrame() { seek(0) }
    @objc private func lastFrame() { seek(film.events.count-1) }
    @objc private func previous() { step(-1) }
    @objc private func next() { step(1) }
    func step(_ delta:Int) { seek(min(film.events.count-1,max(0,index+delta))) }
    @objc private func scrub() {
        pause()
        time = min(Double(total),position.doubleValue)
        display(film.index(at:Int(time)))
        updateLabels()
    }
    @objc func togglePlayback() {
        if playing { pause(); return }
        if index < lower || index >= last { seek(lower) }
        playing = true
        play.title = localized("Pause")
        lastTick = now
        schedule()
    }
    @objc private func markIn() {
        lower = index
        if last < lower { upper = nil }
        updateLabels()
    }
    @objc private func markOut() {
        upper = index
        if lower > last { lower = 0 }
        updateLabels()
    }
    @objc private func clearRange() { lower = 0; upper = nil; updateLabels() }
    func destination(_ tag:Int) -> Int? {
        func match(_ i:Int) -> Bool {
            let m = film.events[i].marks
            switch abs(tag) {
            case 1: return m.command
            case 2: return m.failed
            case 3: return m.bookmark
            case 4: return m.prompt
            default: return m.directory
            }
        }
        return tag < 0 ? film.marked.last { $0 < index && match($0) } : film.marked.first { $0 > index && match($0) }
    }
    @objc private func markMenu(_ button:NSButton) {
        pause()
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ label:String,_ tag:Int) {
            let entry = menu.addItem(withTitle:label,action:#selector(useMark(_:)),keyEquivalent:"")
            entry.target = self
            entry.tag = tag
            entry.isEnabled = tag == 0 || destination(tag) != nil
        }
        item(film.events[index].marks.bookmark ? localized("Remove Bookmark") : localized("Add Bookmark"),0)
        for (i,label) in [localized("Command"),localized("Failure"),localized("Bookmark"),localized("Prompt"),localized("Directory Change")].enumerated() {
            menu.addItem(.separator())
            item(localized("Previous ")+label,-i-1)
            item(localized("Next ")+label,i+1)
        }
        menu.addItem(.separator())
        let summary = menu.addItem(withTitle:localized("Command History…"),action:#selector(commandHistory),keyEquivalent:"")
        summary.target = self
        summary.isEnabled = film.marked.contains { film.events[$0].marks.command }
        let details = menu.addItem(withTitle:localized("Terminal State…"),action:#selector(terminalState),keyEquivalent:"")
        details.target = self
        details.isEnabled = !film.events[index].registers.isEmpty
        if trace != nil {
            menu.addItem(withTitle:localized("Inspect Raw Output…"),action:#selector(inspectOutput),keyEquivalent:"").target = self
        }
        menu.popUp(positioning:nil,at:NSPoint(x:0,y:button.bounds.height),in:button)
    }
    @objc private func terminalState() {
        let event = film.events[index], r = event.registers
        guard r.count == 13 else { return }
        let names = [localized("Application cursor"),localized("Application keypad"),localized("Origin"),localized("Margins"),localized("Insert"),localized("Wrap"),
                     localized("Reverse wrap"),localized("Bracketed paste"),localized("Cursor blink"),localized("Line feed"),localized("Reverse video"),
                     localized("Saved origin"),localized("Saved margins"),localized("Saved wrap"),localized("Saved reverse wrap")]
        let modes = names.indices.filter { r[0] & (1 << $0) != 0 }.map { names[$0] }
        let parser = [localized("Ground"),localized("Escape"),localized("Escape intermediate"),localized("CSI entry"),localized("CSI parameters"),localized("CSI intermediate"),
                      localized("CSI ignore"),localized("Control string"),"OSC","APC",localized("DCS entry"),localized("DCS parameters"),localized("DCS ignore"),
                      localized("DCS intermediate"),localized("DCS passthrough")]
        func cell(_ i:Int) -> String { "\(Int(r[i])+1), \(Int(r[i+1])+1)" }
        let alert = NSAlert()
        alert.messageText = localized("Terminal State · ")+Self.stamp(event.ms)
        alert.informativeText = """
        Main cursor   \(cell(9))
        Alternate cursor   \(cell(11))
        Saved cursor   \(cell(7))
        Scroll rows   \(Int(r[3])+1)–\(Int(r[4])+1)
        Margin columns   \(Int(r[5])+1)–\(Int(r[6])+1)
        Parser   \(parser[Int(r[1])])
        Pending decoder bytes   \(r[2])

        \(modes.isEmpty ? "No active modes" : modes.joined(separator:" · "))
        """
        alert.runModal()
    }
    @objc private func commandHistory() {
        let commands = film.commands()
        guard !commands.isEmpty else { return }
        let list = CommandHistory(commands)
        defer { withExtendedLifetime(list) {} }
        let panel = NSAlert()
        panel.messageText = localized("Command History")
        let failures = commands.filter { ($0.status ?? 0) != 0 }.count
        let successes = commands.filter { $0.status == 0 }.count
        panel.informativeText = localized("Starts: {0} · Succeeded: {1} · Failed: {2} · Unknown: {3}",
            values: [commands.count, successes, failures, commands.count-successes-failures].map { String($0) })
        panel.accessoryView = list.activity(duration:film.duration)
        panel.addButton(withTitle:localized("Jump to Start"))
        panel.addButton(withTitle:localized("Cancel"))
        list.select(index)
        if panel.runModal() == .alertFirstButtonReturn,commands.indices.contains(list.table.selectedRow) {
            seek(commands[list.table.selectedRow].index)
        }
    }
    @objc func useMark(_ item:NSMenuItem) {
        if item.tag != 0 {
            if let i = destination(item.tag) { seek(i) }
            return
        }
        do {
            try film.toggleBookmark(index)
            unsaved = true
            markers.needsDisplay = true
            updateLabels()
        } catch { app?.showError(error) }
    }
    private var exportTask:Task<Void,Never>?
    @objc private func exportClip() {
        guard exportTask == nil,let window,let surface = canvas.surface else { return }
        pause()
        do {
            let clip = try Recording(data:film.encoded(from:lower,through:last))
            let panel = NSAlert()
            panel.messageText = localized("Export Recording")
            panel.informativeText = localized("{0} at {1}. Check the entire selection for secrets. Masked rows are counted from the top of each frame. Text can scroll into other rows. Matching spans rows and masks prefixes at the cursor or before spaces. Review images separately. Native copies preserve timing and cursor state.", values: ["\(Self.stamp(clip.duration))", "\(speeds.titleOfSelectedItem ?? "1×")"])
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            func line(_ label:String,_ control:NSControl) {
                let name = NSTextField(labelWithString:label)
                name.widthAnchor.constraint(equalToConstant:116).isActive = true
                control.widthAnchor.constraint(equalToConstant:210).isActive = true
                control.setAccessibilityLabel(label)
                stack.addArrangedSubview(NSStackView(views:[name,control]))
            }
            func menu(_ label:String,_ values:[String],_ selected:Int = 0) -> NSPopUpButton {
                let p = NSPopUpButton()
                p.addItems(withTitles:values)
                p.selectItem(at:selected)
                line(label,p)
                return p
            }
            func check(_ label:String,_ initial:Bool = true) -> NSButton {
                let b = NSButton(checkboxWithTitle:label,target:nil,action:nil)
                b.state = initial ? .on : .off
                stack.addArrangedSubview(b)
                return b
            }
            let format = menu(localized("Format"),[localized("Animated SVG"),"GIF","MP4 · H.264",localized("HTML player"),"Asciicast v2","Asciicast v3",localized("Moth · original timing")])
            let scale = menu(localized("GIF / MP4 scale"),["1×","2×","3×"])
            let rate = menu(localized("GIF / MP4 limit"),["10 fps","20 fps","30 fps"],1)
            let activeEffect = source?.terminalEffect
            let effects = TerminalEffect.Preset.allCases
            let effect = menu(localized("GIF / MP4 effect"),[localized("Off")]+effects.map(\.rawValue)+(activeEffect == nil ? [] : [localized("Current pane")]))
            let padding = menu(localized("Padding"),["0 pt","8 pt","16 pt","24 pt","32 pt"],2)
            let mask = NSTextField()
            mask.placeholderString = localized("Optional, e.g. 1, 4-6")
            line(localized("Mask rows"),mask)
            let literal = NSSecureTextField()
            literal.placeholderString = localized("Text, including line wraps")
            line(localized("Mask text"),literal)
            let strip = check(localized("Remove inline graphics"),false)
            let loop = check(localized("Loop SVG, GIF or HTML"))
            let cursor = check(localized("Show cursor"))
            let chrome = check(localized("Include window chrome"))
            let shorten = check(localized("Limit idle gaps to 1.5 seconds"),false)
            stack.frame.size = stack.fittingSize
            panel.accessoryView = stack
            panel.addButton(withTitle:localized("Continue…"))
            panel.addButton(withTitle:localized("Cancel"))
            guard panel.runModal() == .alertFirstButtonReturn else { return }
            var options = Movie.Options()
            options.format = Movie.Format.allCases[format.indexOfSelectedItem]
            options.speed = rates[speeds.indexOfSelectedItem]
            options.scale = scale.indexOfSelectedItem+1
            options.fps = (rate.indexOfSelectedItem+1)*10
            options.padding = CGFloat(padding.indexOfSelectedItem*8)
            options.masked = try Movie.mask(mask.stringValue)
            if options.format == .gif || options.format == .mp4 {
                let selection = effect.indexOfSelectedItem
                if selection > effects.count {
                    options.effect = activeEffect
                    options.strength = source?.effectStrength ?? 0.8
                } else if selection > 0 { options.effect = try TerminalEffect(effects[selection-1]) }
            }
            options.literal = literal.stringValue
            options.stripGraphics = strip.state == .on
            options.cursor = cursor.state == .on
            options.chrome = chrome.state == .on
            options.loop = loop.state == .on
            options.shortenIdle = shorten.state == .on
            let job = try Movie(clip,font:surface.font,options:options)
            let save = NSSavePanel()
            let ext = options.format.suffix
            save.nameFieldStringValue = "Recording."+ext
            save.allowedContentTypes = [UTType(filenameExtension:ext) ?? .data]
            guard save.runModal() == .OK,let url = save.url else { return }
            let sheet = NSAlert()
            sheet.messageText = localized("Exporting {0}", values: ["\(url.lastPathComponent)"])
            let bar = NSProgressIndicator(frame:NSRect(x:0,y:0,width:300,height:20))
            bar.isIndeterminate = false
            bar.maxValue = 1
            sheet.accessoryView = bar
            sheet.addButton(withTitle:localized("Cancel"))
            job.progress = { bar.doubleValue = $0 }
            exportTask = Task { @MainActor in
                defer { self.exportTask = nil }
                do {
                    try await job.write(to:url)
                    window.endSheet(sheet.window,returnCode:.OK)
                } catch {
                    if sheet.window.sheetParent != nil { window.endSheet(sheet.window,returnCode:.abort) }
                    if !(error is CancellationError) { self.app?.showError(error) }
                }
            }
            let task = exportTask
            sheet.beginSheetModal(for:window) { if $0 == .alertFirstButtonReturn { task?.cancel() } }
        } catch { app?.showError(error) }
    }
    @objc private func inspectOutput() {
        pause()
        guard let trace,trace.packets.indices.contains(index) else { return }
        let packet = trace.packets[index]
        let alert = NSAlert()
        alert.messageText = localized("Output at {0} · {1} bytes", values: ["\(Self.stamp(film.events[index].ms))", "\(packet.count)"])
        var info = packet.count > 4096 ? localized("Showing the first 4,096 bytes.") : localized("Hexadecimal bytes before character decoding.")
        if let parser = trace.resume(at:index,film:film) {
            info += parser.historyRegisters == film.events[index].registers
                ? localized(" Restored parser registers match the recording.")
                : localized(" Restored parser registers differ from the recording.")
        }
        alert.informativeText = info
        let scroll = NSScrollView(frame:NSRect(x:0,y:0,width:430,height:220))
        scroll.hasVerticalScroller = true
        let view = NSTextView(frame:scroll.contentView.bounds)
        view.isEditable = false
        view.font = .monospacedSystemFont(ofSize:12,weight:.regular)
        view.string = stride(from:0,to:min(4096,packet.count),by:16).map { i in
            packet.dropFirst(i).prefix(16).map { String(format:"%02X",$0) }.joined(separator:" ")
        }.joined(separator:"\n")
        scroll.documentView = view
        alert.accessoryView = scroll
        alert.runModal()
    }
    @objc func saveDiagnostic() {
        guard !recording,let trace else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Diagnostic.mothtrace"
        panel.allowedContentTypes = [UTType(filenameExtension:"mothtrace") ?? .data]
        panel.message = localized("Includes the entire recording and all raw output, even hidden text and secrets. Trimming and masking do not apply.")
        guard panel.runModal() == .OK,let url = panel.url else { return }
        do {
            try Recording.writePrivate(trace.archive(film),to:url)
            unsaved = false
        } catch { app?.showError(error) }
    }
    @objc func save() {
        pause()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Recording.mothrec"
        panel.allowedContentTypes = [UTType(filenameExtension:"mothrec") ?? .data]
        panel.message = localized("The selected range includes visible terminal text, which may contain secrets.")
        guard panel.runModal() == .OK,let url = panel.url else { return }
        do {
            try film.save(url,from:lower,through:last)
            if trace == nil && !recording && lower == 0 && last == film.events.count-1 { unsaved = false }
        } catch { app?.showError(error) }
    }
    @objc func openFile() {
        guard !recording else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["mothrec","mothtrace","cast","asciicast"].compactMap { UTType(filenameExtension:$0) }
        guard panel.runModal() == .OK,let url = panel.url else { return }
        openRecording(at:url)
    }
    func openRecording(at url:URL) {
        guard !recording else {
            review()
            NSSound.beep()
            return
        }
        do {
            let loaded:Recording
            var imported:OutputTrace?
            if url.pathExtension.lowercased() == "mothrec" { loaded = try Recording(url:url) }
            else {
                guard try url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else { throw ScreenHistoryError.invalid }
                let file = try FileHandle(forReadingFrom:url)
                defer { try? file.close() }
                if url.pathExtension.lowercased() == "mothtrace" {
                    (loaded,imported) = try OutputTrace.open(file.read(upToCount:OutputTrace.archiveLimit+1) ?? Data())
                } else {
                    loaded = try Asciicast.read(file.read(upToCount:Recording.limit+1) ?? Data())
                }
            }
            guard mayReplace() else { return }
            if !prepared { prepareWindow() }
            film = loaded
            trace = imported
            source = nil
            unsaved = false
            reset(font:app?.active?.workspace.active.terminal.font ?? NSFont.monospacedSystemFont(ofSize:14,weight:.regular))
            review()
        } catch { app?.showError(error) }
    }
}
