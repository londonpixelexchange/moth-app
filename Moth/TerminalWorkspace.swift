// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit
import CoreText
import SwiftTerm
import QuartzCore
import Metal
import ImageIO
import simd
import Darwin

/// Preserve divider proportions when the window or an ancestor pane resizes.
class TerminalSplitView: NSSplitView {
    private var adjustingDivider = false

    // AppKit lays out the subtree synchronously for each divider drag step.
    // Nested splits can briefly assign a minimum width during that pass.
    override func layoutSubtreeIfNeeded() {
        TerminalView.withDeferredGridResizes {
            super.layoutSubtreeIfNeeded()
        }
    }

    // Each split has exactly one divider. Draw it with the view, using the
    // current pane edges even if a resize invalidated an older position.
    override func drawDivider(in rect: NSRect) {
        let panes = arrangedSubviews
        guard panes.count == 2 else { return }
        let first = panes[0].frame, second = panes[1].frame
        let gap = isVertical
            ? NSRect(x:first.maxX, y:bounds.minY, width:second.minX-first.maxX, height:bounds.height)
            : NSRect(x:bounds.minX, y:first.maxY, width:bounds.width, height:second.minY-first.maxY)
        guard gap.size.width > 0, gap.size.height > 0,
              (isVertical ? gap.width : gap.height) <= dividerThickness else { return }
        dividerColor.setFill()
        gap.fill()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        // setPosition can synchronously resize this same split while AppKit
        // resolves constraints. Child splits still need their own adjustment.
        guard !adjustingDivider else {
            super.resizeSubviews(withOldSize:oldSize)
            return
        }
        adjustingDivider = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer {
            CATransaction.commit()
            adjustingDivider = false
        }
        let oldLength = (isVertical ? oldSize.width : oldSize.height) - dividerThickness
        let first = arrangedSubviews.first?.frame ?? .zero
        let firstLength = isVertical ? first.width : first.height
        super.resizeSubviews(withOldSize:oldSize)
        let length = (isVertical ? bounds.width : bounds.height) - dividerThickness
        guard arrangedSubviews.count == 2, length != oldLength, length > 0,
              firstLength > 0, firstLength < oldLength else { return }
        positionDivider(fraction:firstLength / oldLength)
    }
}

private extension NSSplitView {
    static func minimumSize(of view: NSView, placeholder: NSView? = nil, replacement: Pane? = nil) -> NSSize {
        if view === placeholder, let pane = replacement { return pane.minimumPaneSize }
        if let pane = view as? Pane { return pane.minimumPaneSize }
        guard let split = view as? NSSplitView, split.arrangedSubviews.count == 2 else {
            return NSSize(width:200, height:130)
        }
        let a = minimumSize(of:split.arrangedSubviews[0], placeholder:placeholder, replacement:replacement)
        let b = minimumSize(of:split.arrangedSubviews[1], placeholder:placeholder, replacement:replacement)
        return split.isVertical
            ? NSSize(width:a.width + b.width + split.dividerThickness, height:max(a.height,b.height))
            : NSSize(width:max(a.width,b.width), height:a.height + b.height + split.dividerThickness)
    }

    // A proportional shrink can put several dividers past their limits at
    // once. Resolve those limits before asking AppKit to lay out the subtree.
    func positionDivider(fraction: CGFloat) {
        let children = arrangedSubviews
        guard children.count == 2 else { return }
        let length = (isVertical ? bounds.width : bounds.height) - dividerThickness
        let a = Self.minimumSize(of:children[0]), b = Self.minimumSize(of:children[1])
        let first = isVertical ? a.width : a.height
        let second = isVertical ? b.width : b.height
        guard length >= first + second else { return }
        setPosition(min(length - second, max(first, length * fraction)), ofDividerAt:0)
    }
}

/// Let AppKit track the press and create the drag image just as it does for
/// selected plain text. The terminal remains the visible view and key responder.
final class TerminalDragTextView: NSTextView {
    weak var terminal: ShellView?
    private(set) var started = false
    private var payload: String?
    var onReselect: ((NSEvent) -> Void)?

    // NSTextView can track a new selection inside its own mouseDown loop.
    // Mirror those movements immediately using the terminal's cell geometry.
    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if stillSelecting, let event = NSApp.currentEvent, event.type == .leftMouseDragged, event.window === window {
            onReselect?(event)
        }
    }

    override var acceptsFirstResponder: Bool { false }
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }
    override func writeSelection(to board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let text = payload ?? terminal?.getSelection(), !text.isEmpty else { return false }
        return board.setString(text, forType: type)
    }

    override func dragSelection(with event: NSEvent, offset: NSSize, slideBack: Bool) -> Bool {
        guard let text = terminal?.getSelection(), !text.isEmpty else { return false }
        payload = text
        started = super.dragSelection(with: event, offset: offset, slideBack: slideBack)
        return started
    }

    override func pressureChange(with event: NSEvent) {
        terminal?.pressureChange(with: event)
    }
}

class ShellView: LocalProcessTerminalView {
    let protocols = TerminalProtocols()
    weak var inspector:ProtocolInspector?
    weak var hud: RenderHUD?
    var session: SessionConnection?
    enum RecoveryPresentation { case restoring, ready, disconnected }
    var recoveryPresentationChanged: ((RecoveryPresentation)->Void)?
    var acceptsInputDuringSessionStartup = false
    var replayingSession = false
    var suppressSessionReplies = false
    var replayAcknowledgement = Data()
    var replayResponses: [UInt8] = []
    var recoveryHistoryTruncated = false
    var sessionEnded = false
    var readOnly = false
    var alwaysRepeatHeldKeys: Bool {
        get { !pressAndHoldShowsAccentMenu }
        set { pressAndHoldShowsAccentMenu = !newValue }
    }
    override func selectedRange() -> NSRange {
        // AppKit needs a valid insertion point to offer its press-and-hold menu.
        // Forced repeats bypass the input context instead of hiding the caret.
        let selection = super.selectedRange()
        if selection.location != NSNotFound { return selection }
        let terminal = getTerminal()
        return NSRange(location:terminal.buffer.y * terminal.cols + terminal.buffer.x,length:0)
    }
    var advanced = Configuration.Advanced()
    override func getWindowSize() -> winsize {
        var size = super.getWindowSize()
        if advanced.limitFingerprinting { size.ws_xpixel = 0; size.ws_ypixel = 0 }
        return size
    }
    var userInput: ((ArraySlice<UInt8>) -> Void)?
    var userPaste: ((String,Bool) -> Void)?
    private var forwardingInput = false
    private var userInputDepth = 0
    private var encodingInputDepth = 0
    private var transcoder = TerminalTranscoder("UTF-8")
    private(set) var lastEncodingError: String?
    var textEncoding: String { transcoder.id }
    func configureTextEncoding(_ id: String) {
        guard id != transcoder.id else { return }
        let tail = transcoder.decode([],final:true); if !tail.isEmpty { feed(byteArray:tail[...]) }
        transcoder = TerminalTranscoder(id); lastEncodingError = nil; toolTip = nil
    }
    var diagnosticOutput:((ArraySlice<UInt8>)->Void)?
    override func dataReceived(slice: ArraySlice<UInt8>) {
        diagnosticOutput?(slice)
        inspector?.receive(slice,outgoing:false)
        hud?.received += slice.count
        if MothBenchmark.enabled { MothBenchmark.recordReceivedBytes(slice.count) }
        if transcoder.id == "UTF-8" { super.dataReceived(slice:slice); return }
        let decoded = transcoder.decode(slice)
        if !decoded.isEmpty { super.dataReceived(slice:decoded[...]) }
        else if diagnosticOutput != nil { getTerminal().screenChanged?() }
    }
    override func processTerminated(_ source: LocalProcess,exitCode: Int32?) {
        let tail = transcoder.decode([],final:true); if !tail.isEmpty { feed(byteArray:tail[...]) }
        super.processTerminated(source,exitCode:exitCode)
    }
    func sendUserText(_ text: String) {
        encodingInputDepth += 1; defer { encodingInputDepth -= 1 }; send(txt:text)
    }
    /// Forward pre-transcoding input once; each destination applies its own encoding.
    func receivePaneInput(_ data: ArraySlice<UInt8>) {
        guard !readOnly,!sessionEnded,process.running,!replayingSession else { return }
        // A source's bracketed paste delimiters apply only to destinations that opted in.
        if !getTerminal().bracketedPasteMode && (Array(data) == Array("\u{1b}[200~".utf8) || Array(data) == Array("\u{1b}[201~".utf8)) { return }
        forwardingInput = true; encodingInputDepth += 1
        defer { forwardingInput = false; encodingInputDepth -= 1 }
        send(source:self,data:data)
    }
    /// One-off sends behave like paste, with an optional Return outside the paste envelope.
    @discardableResult func sendPaneText(_ text: String,submit: Bool) -> Bool {
        guard !readOnly,!sessionEnded,process.running,!replayingSession else { return false }
        guard transcoder.encode(Array(text.utf8)[...]) != nil else {
            lastEncodingError = localized("This text cannot be represented in {0}. Choose UTF-8 to send it.", values: ["\(TerminalTextEncoding.title(transcoder.id))"]); toolTip = lastEncodingError; NSSound.beep(); return false
        }
        forwardingInput = true
        defer { forwardingInput = false }
        let bracket = getTerminal().bracketedPasteMode
        if bracket { sendUserText("\u{1b}[200~") }
        sendUserText(text.replacingOccurrences(of:"\r\n",with:"\r").replacingOccurrences(of:"\n",with:"\r"))
        if bracket { sendUserText("\u{1b}[201~") }
        if submit { sendUserText("\r") }
        return true
    }
    func sendUserPaste(_ text: String,submit: Bool = false) {
        guard !readOnly,!sessionEnded,process.running,!replayingSession else { return }
        if sendPaneText(text,submit:submit) { userPaste?(text,submit) }
    }
    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard !suppressSessionReplies else { return }
        if replayingSession && !(acceptsInputDuringSessionStartup && (userInputDepth > 0 || encodingInputDepth > 0)) {
            // Historical queries that were not answered before disconnection are
            // replied to once replay has finished, without filling the IPC write queue.
            if replayResponses.count+data.count <= 65536 { replayResponses.append(contentsOf:data) }
            return
        }
        if userInputDepth > 0 { MacroRecorder.shared.capture(data,source:self) }
        if !forwardingInput && (userInputDepth > 0 || encodingInputDepth > 0) { userInput?(data) }
        inspector?.receive(data,outgoing:true)
        if transcoder.id == "UTF-8" { super.send(source:source,data:data); return }
        if userInputDepth > 0 || encodingInputDepth > 0 {
            guard let encoded = transcoder.encode(data) else { lastEncodingError = localized("This text cannot be represented in {0}. Choose UTF-8 to send it.", values: ["\(TerminalTextEncoding.title(transcoder.id))"]); toolTip = lastEncodingError; NSSound.beep(); return }
            lastEncodingError = nil; toolTip = nil; super.send(source:source,data:encoded[...])
        } else { super.send(source:source,data:data) }
    }
    override func insertText(_ string: Any,replacementRange: NSRange) {
        guard !readOnly else { return }; userInputDepth += 1; defer { userInputDepth -= 1 }
        super.insertText(string,replacementRange:replacementRange)
    }
    override func paste(_ sender: Any) {
        guard !readOnly else { return }
        if getTerminal().pasteEvents { protocols.paste(); return }
        // Route paste as text so every destination uses its own bracketed paste mode.
        let text = NSPasteboard.general.string(forType:.string) ?? ""
        userInputDepth += 1; forwardingInput = true
        defer { userInputDepth -= 1; forwardingInput = false }
        super.paste(sender); userPaste?(text,false)
    }
    func trackSelection(_ source: TerminalDragTextView, event: NSEvent) -> Bool {
        source.mouseDown(with: event)
        return source.started
    }

    private func trackSelectedText(with event: NSEvent) {
        guard let layout = visibleSelectionLayout(), !layout.text.isEmpty else {
            super.mouseDown(with: event)
            return
        }
        let source = TerminalDragTextView(frame: layout.frame)
        source.terminal = self
        source.isEditable = false
        source.isRichText = false
        source.alphaValue = 0
        source.textContainer?.lineFragmentPadding = 0
        source.textContainer?.widthTracksTextView = false
        source.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        source.string = layout.text
        source.font = font
        source.textColor = nativeForegroundColor
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = layout.lineHeight
        style.maximumLineHeight = layout.lineHeight
        let all = NSRange(location: 0, length: source.string.utf16.count)
        source.textStorage?.addAttribute(.paragraphStyle, value: style.copy(), range: all)
        if layout.indent > 0 {
            style.firstLineHeadIndent = layout.indent
            let first = (source.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
            source.textStorage?.addAttribute(.paragraphStyle, value: style, range: first)
        }
        addSubview(source)
        defer { source.removeFromSuperview() }
        source.setSelectedRange(all)
        var reselecting = false
        source.onReselect = { movement in
            guard !self.didForceLookup else { return }
            if !reselecting {
                super.mouseDown(with: event)
                reselecting = true
            }
            super.mouseDragged(with: movement)
        }
        defer { source.onReselect = nil }
        guard !trackSelection(source, event: event), !didForceLookup else { return }
        if !reselecting { super.mouseDown(with: event) }
        guard let next = NSApp.currentEvent, next.window === window else { return }
        if next.type == .leftMouseDragged { super.mouseDragged(with: next) }
        if next.type == .leftMouseUp {
            if reselecting || source.selectedRange().length > 0 && next.locationInWindow != event.locationInWindow {
                super.mouseDragged(with: next)
            }
            mouseUp(with: next)
        }
    }

    override func mouseUp(with event: NSEvent) {
        protocols.cancelOffer()
        defer { didForceLookup = false }
        if let pending = commandManual {
            commandManual = nil
            let point = convert(event.locationInWindow,from:nil)
            if !commandManualDragged,hypot(point.x-pending.point.x,point.y-pending.point.y) < 4,event.modifierFlags.contains(.command) { showManual(pending.reference,at:point) }
            return
        }
        super.mouseUp(with:event)
        if !readOnly,advanced.copyOnSelect,!(getSelection() ?? "").isEmpty { copy(self) }
    }
    override var acceptsFirstResponder: Bool { !readOnly && super.acceptsFirstResponder }
    var lookup = Configuration.Lookup()
    private var parsedManualShortcut = Configuration.shortcut("cmd+ctrl+m")
    var manualShortcut = "cmd+ctrl+m" { didSet { parsedManualShortcut = Configuration.shortcut(manualShortcut) } }
    private var manualPopover: NSPopover?
    var presentedManual: ManualPageController? { manualPopover?.isShown == true ? manualPopover?.contentViewController as? ManualPageController : nil }
    private var commandManualDragged = false
    private var commandManual: (reference: ManualReference, point: NSPoint)?
    private var didForceLookup = false
    private func isManualShortcut(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command),let (key,flags) = parsedManualShortcut else { return false }
        return event.modifierFlags.intersection([.command,.control,.option,.shift]) == flags && event.charactersIgnoringModifiers?.lowercased() == key
    }
    @objc func openManualSelection(_ sender: Any?) {
        guard let selection = getSelection(),let reference = ManualReference(selection) else { return }
        showManual(reference)
    }
    func showManual(_ reference: ManualReference,at point: NSPoint? = nil) {
        guard let owner = contextOwner else { return }
        if lookup.manualPresentation == "window" {
            owner.0.application.showManualWindow(reference); return
        }
        manualPopover?.close()
        let controller = ManualPageController(reference)
        let popover = NSPopover(); popover.behavior = .semitransient; popover.contentViewController = controller
        let available = window?.contentView?.bounds.size ?? NSSize(width:800,height:600)
        popover.contentSize = NSSize(width:min(760,max(320,available.width-40)),height:min(560,max(240,available.height-60)))
        controller.onOpenWindow = { [weak self,weak controller,weak popover] _ in
            guard let self,let controller,let owner = self.contextOwner else { return }
            popover?.animates = false; popover?.close(); popover?.contentViewController = nil
            self.manualPopover = nil
            owner.0.application.showManualWindow(controller.reference,viewer:controller)
        }
        manualPopover = popover
        let origin = point ?? definitionTarget()?.baselineOrigin ?? NSPoint(x:bounds.midX,y:bounds.midY)
        popover.show(relativeTo:NSRect(origin:origin,size:NSSize(width:1,height:1)),of:self,preferredEdge:.maxY)
    }
    func performLookupGesture(at point: NSPoint) {
        guard lookup.forceClickAction != "off",let target = definitionTarget(at:point) else { return }
        if lookup.forceClickAction == "manual" {
            if let reference = ManualReference(target.text.string) { showManual(reference,at:point) }
        } else { showDefinition(for:target.text,at:target.baselineOrigin) }
    }
    override func pressureChange(with event: NSEvent) {
        guard event.stage >= 2,!didForceLookup,lookup.forceClickAction != "off" else { return }
        didForceLookup = true; performLookupGesture(at:convert(event.locationInWindow,from:nil))
    }
    // Deliver the activating click so it can choose a split pane immediately.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        didForceLookup = false; commandManual = nil; commandManualDragged = false
        if event.clickCount == 1, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           canDragSelection(at: convert(event.locationInWindow, from: nil)) {
            trackSelectedText(with: event)
            return
        }
        if lookup.commandClickManual,event.modifierFlags.intersection([.command,.control,.option,.shift]) == .command,link(at:event) == nil {
            let point = convert(event.locationInWindow,from:nil)
            if let target = definitionTarget(at:point),let reference = ManualReference(target.text.string) { commandManual = (reference,point); return }
        }
        protocols.mouseDown(event)
        super.mouseDown(with:event)
    }
    override func mouseDragged(with event: NSEvent) {
        if let pending = commandManual {
            let point = convert(event.locationInWindow,from:nil)
            if hypot(point.x-pending.point.x,point.y-pending.point.y) >= 4 { commandManualDragged = true }
            return
        }
        protocols.mouseDragged(event)
        super.mouseDragged(with:event)
    }
    var keyboardSound = Configuration.KeyboardSound()
    private func isDefinitionShortcut(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command,.control,.option,.shift]) == [.command,.control] && event.charactersIgnoringModifiers?.lowercased() == "d"
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self {
            if isDefinitionShortcut(event) { lookUpSelection(nil); return true }
            if isManualShortcut(event) { openManualSelection(nil); return true }
        }
        return super.performKeyEquivalent(with:event)
    }
    override func quickLook(with event: NSEvent) {
        if !didForceLookup { performLookupGesture(at:convert(event.locationInWindow,from:nil)) }
    }
    @objc func lookUpSelection(_ sender: Any?) { presentDefinition() }
    private func presentDefinition(at point: NSPoint? = nil) {
        guard let target = definitionTarget(at:point) else { return }
        showDefinition(for:target.text,at:target.baselineOrigin)
    }
    override func keyUp(with event: NSEvent) {
        guard !readOnly else { return }
        userInputDepth += 1; defer { userInputDepth -= 1 }
        super.keyUp(with:event)
    }
    override func keyDown(with event: NSEvent) {
        // Handle Look Up before SwiftTerm clears the selection or encodes Control-D.
        if isDefinitionShortcut(event) { lookUpSelection(nil); return }
        if isManualShortcut(event) { openManualSelection(nil); return }
        guard !readOnly else { return }
        if KeyboardSoundPlayer.shouldPlay(event) { KeyboardSoundPlayer.shared.play(keyboardSound) }
        userInputDepth += 1; defer { userInputDepth -= 1 }
        super.keyDown(with:event)
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        protocols.install(self)
        getTerminal().registerOscHandler(code:99) { [weak self] in self?.receiveNotice($0) }
        getTerminal().coalescesScreenUpdates = true
        // The inherited output scroll callback is empty in Moth.
        notifyScrollChanges = false
        coalesceOutputCallbacks = true
        pressAndHoldShowsAccentMenu = true
        getTerminal().allowsApplicationColumnModeChanges = false
        fontVariantResolver = FontTypography.styledFont
        wantsLayer = true
        registerForDraggedTypes(ShellView.defaultDropTypes)
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        protocols.install(self)
        getTerminal().registerOscHandler(code:99) { [weak self] in self?.receiveNotice($0) }
        getTerminal().coalescesScreenUpdates = true
        notifyScrollChanges = false
        coalesceOutputCallbacks = true
        pressAndHoldShowsAccentMenu = true
        getTerminal().allowsApplicationColumnModeChanges = false
        fontVariantResolver = FontTypography.styledFont
        wantsLayer = true
        registerForDraggedTypes(ShellView.defaultDropTypes)
    }
    static let defaultDropTypes: [NSPasteboard.PasteboardType] = [.fileURL, .string, .mothTab, .mothPane]
    static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [NSURL] ?? []
        return objects.map { $0 as URL }.filter(\.isFileURL)
    }
    static func quotePath(_ path: String) -> String {
        // Never send literal terminal control keys, even if they occur in a filename.
        if path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) {
            let escaped = path.unicodeScalars.map { scalar -> String in
                switch scalar.value {
                case 0...31, 127: return String(format: "\\x%02x", scalar.value)
                case 39: return "\\'"
                case 92: return "\\\\"
                default: return String(scalar)
                }
            }.joined()
            return "$'" + escaped + "'"
        }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    func dropText(from pasteboard: NSPasteboard) -> String? {
        // Finder can offer both a file URL and its display name as text.
        guard pasteboard.availableType(from: [.fileURL]) != nil else {
            return advanced.pasteDroppedText ? pasteboard.string(forType: .string) : nil
        }
        let urls = Self.fileURLs(from: pasteboard)
        guard !urls.isEmpty else { return nil }
        var text = ""
        for url in urls {
            if advanced.pasteDroppedText, url.pathExtension.lowercased() == "textclipping" {
                guard let contents = Self.textClippingContents(at: url) else { return nil }
                text += contents
            } else {
                text += Self.quotePath(url.path) + " "
            }
        }
        return text
    }
    private static func textClippingContents(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let representations = plist["UTI-Data"] as? [String: Any] else { return nil }
        let encodings: [(String, String.Encoding)] = [
            ("public.utf8-plain-text", .utf8),
            ("public.utf16-external-plain-text", .utf16),
            ("public.utf16-plain-text", .utf16BigEndian),
            ("com.apple.traditional-mac-plain-text", .macOSRoman)
        ]
        for (type, encoding) in encodings {
            if let text = representations[type] as? String { return text }
            if let data = representations[type] as? Data, let text = String(data: data, encoding: encoding) { return text }
        }
        let rtf = (representations["public.rtf"] as? Data) ?? (representations["public.rtf"] as? String)?.data(using: .utf8)
        guard let rtf else { return nil }
        return (try? NSAttributedString(data: rtf, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil))?.string
    }
    @discardableResult
    func insertDrop(from pasteboard: NSPasteboard) -> Bool {
        guard !readOnly,let text = dropText(from:pasteboard) else { return false }
        userInputDepth += 1; forwardingInput = true
        defer { userInputDepth -= 1; forwardingInput = false }
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        if getTerminal().bracketedPasteMode { send(txt: "\u{1b}[200~") }
        send(txt: text)
        if getTerminal().bracketedPasteMode { send(txt: "\u{1b}[201~") }
        userPaste?(text,false)
        return true
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if sender.draggingPasteboard.availableType(from:[.mothPane]) != nil { return (superview as? Pane)?.paneDragOperation(sender) ?? [] }
        if sender.draggingPasteboard.availableType(from:[.mothTab]) != nil { return (window?.windowController as? TerminalWindowController)?.tabDropOperation(sender.draggingPasteboard) ?? [] }
        if protocols.acceptsDrops {
            return protocols.hover(sender.draggingPasteboard,at:sender.draggingLocation,copy:sender.draggingSourceOperationMask.contains(.copy))
        }
        guard !readOnly, sender.draggingSourceOperationMask.contains(.copy) else { return [] }
        let types: [NSPasteboard.PasteboardType] = advanced.pasteDroppedText ? [.fileURL, .string] : [.fileURL]
        return sender.draggingPasteboard.availableType(from: types) != nil ? .copy : []
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { !draggingEntered(sender).isEmpty }
    override func draggingExited(_ sender: NSDraggingInfo?) { protocols.exit(); (superview as? Pane)?.clearDropPreview() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if sender.draggingPasteboard.availableType(from:[.mothPane]) != nil { return (superview as? Pane)?.acceptPaneDrop(sender) ?? false }
        if sender.draggingPasteboard.availableType(from:[.mothTab]) != nil { return (window?.windowController as? TerminalWindowController)?.acceptTabDrop(sender.draggingPasteboard) ?? false }
        if protocols.acceptsDrops {
            return sender.draggingSourceOperationMask.contains(.copy) && protocols.drop(sender.draggingPasteboard,at:sender.draggingLocation)
        }
        return insertDrop(from:sender.draggingPasteboard)
    }

    @objc private func copyLastCommandOutput(_ sender: Any?) {
        guard let output = getTerminal().lastCommandOutput() else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(output,forType:.string)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeKeyAndOrderFront(nil); window?.makeFirstResponder(self)
        let menu = NSMenu(); menu.autoenablesItems = false
        func add(_ title: String,_ action: Selector,enabled: Bool = true,value: Any? = nil) {
            let item = NSMenuItem(title:title,action:action,keyEquivalent:""); item.target = self; item.isEnabled = enabled; item.representedObject = value; menu.addItem(item)
        }
        if let link = link(at:event) {
            add(localized("Open Link"),#selector(openContextLink(_:)),value:link.link)
            add(localized("Copy Link"),#selector(copyContextLink(_:)),value:link.link); menu.addItem(.separator())
        }
        let definition = definitionTarget(at:convert(event.locationInWindow,from:nil))
        if let cell = inspectCell(at:convert(event.locationInWindow,from:nil)) {
            add(localized("Inspect Glyph"),#selector(inspectContextGlyph(_:)),value:cell)
        }
        add(localized("Look Up"),#selector(lookUpSelection(_:)),enabled:definition != nil)
        add(localized("Open Manual Page"),#selector(openManualSelection(_:)),enabled:definition.flatMap { ManualReference($0.text.string) } != nil)
        menu.addItem(.separator())
        add(localized("Copy Last Command Output"),#selector(copyLastCommandOutput(_:)),enabled:getTerminal().lastCommandOutput() != nil)
        add(localized("Copy"),#selector(copy(_:)),enabled:!(getSelection() ?? "").isEmpty)
        add(localized("Paste"),#selector(paste(_:)),enabled:!readOnly && (getTerminal().pasteEvents || NSPasteboard.general.string(forType:.string) != nil))
        add(localized("Select All"),#selector(selectAll(_:))); menu.addItem(.separator())
        let owner = contextOwner
        add(localized("Split Pane Right"),#selector(contextSplitRight),enabled:owner.map { $0.1.panes.count < Workspace.maximumPanes && $0.2.bounds.width >= 420 } ?? false)
        add(localized("Split Pane Below"),#selector(contextSplitBelow),enabled:owner.map { $0.1.panes.count < Workspace.maximumPanes && $0.2.bounds.height >= 280 } ?? false)
        add(owner?.1.isPaneMaximized == true ? localized("Restore Split Layout"):localized("Maximise Pane"),#selector(contextMaximizePane),enabled:owner.map{$0.1.panes.count>1} ?? false)
        add(localized("Move Pane to New Window"),#selector(contextDetachPane),enabled:owner != nil)
        add(localized("Close Pane"),#selector(contextClosePane),enabled:owner != nil)
        return menu
    }
    @objc private func inspectContextGlyph(_ item:NSMenuItem) {
        guard let cell = item.representedObject as? InspectedCell,let owner = contextOwner?.0 else { return }
        owner.application.glyphInspector.inspect(cell,features:owner.config.typography.features)
    }
    private var contextOwner: (TerminalWindowController,Workspace,Pane)? {
        guard let pane = superview as? Pane,let controller = window?.windowController as? TerminalWindowController else { return nil }
        return controller.application.owner(ofPane:pane.id)
    }
    @objc private func openContextLink(_ item: NSMenuItem) { if let link = item.representedObject as? String { requestOpenLink(source:self,link:link,params:[:]) } }
    @objc private func copyContextLink(_ item: NSMenuItem) { if let link = item.representedObject as? String { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(link,forType:.string) } }
    @objc private func contextSplitRight() { if let (controller,workspace,pane) = contextOwner { workspace.active = pane; workspace.split(vertical:true,config:controller.config) } }
    @objc private func contextSplitBelow() { if let (controller,workspace,pane) = contextOwner { workspace.active = pane; workspace.split(vertical:false,config:controller.config) } }
    @objc private func contextMaximizePane() { if let (_,workspace,pane)=contextOwner { workspace.active=pane;workspace.toggleMaximizePane() } }
    @objc private func contextDetachPane() { if let (controller,_,pane) = contextOwner { _ = controller.application.detachPane(pane.id,at:NSEvent.mouseLocation) } }
    @objc private func contextClosePane() { (superview as? Pane)?.onClose?() }

    var onBell: (() -> Void)?
    var notificationHandler: ((TerminalNotice)->Void)?
    private var notices = NoticeDecoder()
    var allowsDesktopNotifications = false {
        didSet { if !allowsDesktopNotifications { notices = NoticeDecoder() } }
    }

    private func receiveNotice(_ bytes: ArraySlice<UInt8>) {
        guard !replayingSession, !readOnly, allowsDesktopNotifications,
              var notice = notices.receive(bytes, reply: { getTerminal().sendResponse(text:$0) }) else { return }
        if notice.close { notificationHandler?(notice); return }
        switch notice.occasion {
        case "always": break
        case "unfocused": if window?.isKeyWindow == true && window?.firstResponder === self { return }
        case "invisible": if window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor { return }
        default: return
        }
        if notice.title.isEmpty { notice.title = notice.body; notice.body = "" }
        if !notice.title.isEmpty { notificationHandler?(notice) }
    }

    override func notify(source: Terminal,title: String,body: String) {
        guard !replayingSession, !readOnly, allowsDesktopNotifications else { return }
        notificationHandler?(TerminalNotice(title:title,body:body))
    }
    override func bell(source: Terminal) { if !replayingSession { onBell?() } }

    var focused: (() -> Void)?
    override func becomeFirstResponder() -> Bool {
        guard !readOnly else { return false }
        let result = super.becomeFirstResponder()
        if result { focused?() }
        return result
    }
    // Remote terminal content must not silently replace the system clipboard (OSC 52).
    override func clipboardCopy(source: TerminalView, content: Data) {
        guard !replayingSession,advanced.allowRemoteClipboard,content.count <= 1048576,let string = String(data:content,encoding:.utf8) else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(string,forType:.string)
    }
}

enum ShellEnvironment {
    static func session(inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = inherited
        // GUI launchers and build tools use NO_COLOR for their own logs. A new
        // interactive terminal must advertise its own capabilities instead.
        env.removeValue(forKey: "NO_COLOR")
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Moth"
        env["TERM_PROGRAM_VERSION"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.4.1"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        return env
    }
}

/// A temporary decorative layer; it never participates in keyboard or mouse input.
final class BellPulseLayer: CALayer {
    private var generation = 0
    override init() { super.init(); opacity = 0; zPosition = 1000 }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { super.init(coder: coder) }
    func stopPulse() {
        generation &+= 1; removeAllAnimations()
        CATransaction.begin(); CATransaction.setDisableActions(true); opacity = 0; CATransaction.commit()
    }
    func pulse(peak: Float, duration: Double) {
        stopPulse(); let token = generation
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            CATransaction.begin(); CATransaction.setDisableActions(true); opacity = peak; CATransaction.commit()
        } else {
            let animation = CABasicAnimation(keyPath: "opacity"); animation.fromValue = peak; animation.toValue = 0
            animation.duration = duration; animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            add(animation, forKey: "visualBell")
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+duration) { [weak self] in
            guard let self, self.generation == token else { return }; self.stopPulse()
        }
    }
}

final class Pane: NSView, LocalProcessTerminalViewDelegate {
    let id: UUID
    let dragHandle = PaneDragHandle()
    let dropPreview = CALayer()
    let unavailableRecoveryID = UUID().uuidString
    let terminal = ShellView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
    let label = NSTextField(labelWithString: "zsh")
    let dimensions = NSTextField(labelWithString: "")
    var changed: (() -> Void)?
    var title = "Shell"
    var displayTitle: String {
        guard let status = terminal.protocols.summary else { return title }
        return status+" · "+title
    }
    var ended = false
    var onFocus: (() -> Void)?
    var onBell: ((Pane, Bool) -> Void)?
    var hasPendingBell = false
    var onClose: (() -> Void)?
    var onExit: (() -> Void)?
    private var stopping = false
    let closeButton = NSButton()
    let recoveryIndicator = NSStackView()
    let recoveryMessage = NSTextField(labelWithString:localized("Restoring session…"))
    private let recoverySpinner = NSProgressIndicator()
    private var terminalTop: NSLayoutConstraint!
    private var terminalLeading: NSLayoutConstraint!
    private var terminalTrailing: NSLayoutConstraint!
    private var terminalBottom: NSLayoutConstraint!
    private var minimumWidth: NSLayoutConstraint!
    private var minimumHeight: NSLayoutConstraint!
    private var terminalPadding: CGFloat = 10
    private(set) var minimumPaneSize = NSSize(width:200,height:130)
    private var closeCenterX: NSLayoutConstraint!
    private var geometryObservers: [NSObjectProtocol] = []
    private var appliedANSI: [String]?
    private var appliedForeground: NSColor?
    private var appliedBackground: NSColor?
    private var appliedHistory: Int?
    private var logDirectory: String?
    private let logSession = UUID().uuidString
    let bellLayer = BellPulseLayer()
    private var bellConfig = Configuration.Bell()
    private var lastBell = -Double.infinity
    private(set) var bellSound: NSSound?
    override func layout() {
        super.layout()
        alignCloseControl()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        bellLayer.frame = bounds.width > 6 && bounds.height > 6 ? bounds.insetBy(dx: 3, dy: 3) : .zero; CATransaction.commit()
    }
    private func alignCloseControl() {
        guard Thread.isMainThread else { DispatchQueue.main.async { [weak self] in self?.alignCloseControl() }; return }
        guard closeCenterX != nil,let scroller = terminal.subviews.first(where: { $0 is NSScroller }) else { return }
        let center = scroller.convert(scroller.bounds,to:self).midX
        if abs(closeCenterX.constant-center) > 0.1 { closeCenterX.constant = center; needsLayout = true }
    }
    deinit { geometryObservers.forEach { NotificationCenter.default.removeObserver($0) } }
    private func ringBell() {
        guard Thread.isMainThread else { DispatchQueue.main.async { [weak self] in self?.ringBell() }; return }
        guard bellConfig.mode != "off" else { return }
        onBell?(self, bellConfig.badge)
        guard CACurrentMediaTime()-lastBell >= 0.2 else { return }
        lastBell = CACurrentMediaTime()
        if ["sound","both"].contains(bellConfig.mode) {
            bellSound?.stop()
            bellSound = BellSounds.sound(for:bellConfig.sound)
            bellSound?.volume = Float(bellConfig.volume); bellSound?.play()
        }
        if ["visual","both"].contains(bellConfig.mode) {
            if bellConfig.style == "window-border", let background = window?.mothBackgroundView {
                bellLayer.stopPulse()
                background.ringWindowBell(bellConfig, color: bellLayer.borderColor ?? terminal.caretColor.cgColor)
            } else {
                bellLayer.pulse(peak: Float(bellConfig.intensity * (bellConfig.style == "flash" ? 0.18 : 1)), duration: bellConfig.duration)
            }
        }
    }
    let isScript: Bool
    init(config: Configuration, start: Bool = true, recovering: String? = nil, script: URL? = nil) {
        isScript = script != nil
        id = recovering.flatMap(UUID.init(uuidString:)) ?? UUID()
        super.init(frame: .zero)
        wantsLayer = true
        registerForDraggedTypes(ShellView.defaultDropTypes)
        terminal.translatesAutoresizingMaskIntoConstraints = false
        addSubview(terminal)
        terminal.effectsFillSuperview = true
        if #available(macOS 14.0, *) { terminal.clipsToBounds = false }
        terminal.layer?.masksToBounds = false
        closeButton.image = NSImage(systemSymbolName:"xmark",accessibilityDescription:localized("Close pane"))
        closeButton.isBordered = false; closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self; closeButton.action = #selector(closeThisPane(_:)); closeButton.toolTip = localized("Close Pane (⌘W)"); closeButton.isHidden = true
        closeButton.translatesAutoresizingMaskIntoConstraints = false; addSubview(closeButton)
        dragHandle.paneID = id; dragHandle.image = NSImage(systemSymbolName:"line.3.horizontal",accessibilityDescription:localized("Move pane"))
        dragHandle.isBordered = false; dragHandle.contentTintColor = .secondaryLabelColor
        dragHandle.toolTip = localized("Drag to move pane. Drop at an edge to split, or in the centre to swap.")
        dragHandle.setAccessibilityLabel(localized("Move pane")); dragHandle.translatesAutoresizingMaskIntoConstraints = false; addSubview(dragHandle)
        dropPreview.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
        dropPreview.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.7).cgColor
        dropPreview.borderWidth = 1; dropPreview.cornerRadius = 5; dropPreview.isHidden = true; dropPreview.zPosition = 100
        layer?.addSublayer(dropPreview)
        terminalTop = terminal.topAnchor.constraint(equalTo:topAnchor,constant:10)
        terminalLeading = terminal.leadingAnchor.constraint(equalTo:leadingAnchor,constant:10)
        terminalTrailing = terminal.trailingAnchor.constraint(equalTo:trailingAnchor,constant:-10)
        terminalBottom = terminal.bottomAnchor.constraint(equalTo:bottomAnchor,constant:-10)
        minimumWidth = widthAnchor.constraint(greaterThanOrEqualToConstant:200)
        minimumHeight = heightAnchor.constraint(greaterThanOrEqualToConstant:130)
        closeCenterX = closeButton.centerXAnchor.constraint(equalTo:leadingAnchor,constant:bounds.width-20)
        NSLayoutConstraint.activate([
            dragHandle.trailingAnchor.constraint(equalTo:closeButton.leadingAnchor,constant:-6),dragHandle.centerYAnchor.constraint(equalTo:closeButton.centerYAnchor),dragHandle.widthAnchor.constraint(equalToConstant:16),dragHandle.heightAnchor.constraint(equalToConstant:16),
            closeCenterX, closeButton.topAnchor.constraint(equalTo:topAnchor,constant:4),closeButton.widthAnchor.constraint(equalToConstant:16),closeButton.heightAnchor.constraint(equalToConstant:16),
            terminalLeading, terminalTrailing, terminalTop, terminalBottom,
            minimumWidth, minimumHeight
        ])
        for view in [terminal] + terminal.subviews.filter({ $0 is NSScroller }) {
            view.postsFrameChangedNotifications = true
            geometryObservers.append(NotificationCenter.default.addObserver(forName:NSView.frameDidChangeNotification,object:view,queue:nil) { [weak self] _ in self?.alignCloseControl() })
        }
        bellLayer.opacity = 0; bellLayer.borderWidth = 3; bellLayer.cornerRadius = 6
        layer?.addSublayer(bellLayer)
        terminal.usesGPU = config.advanced.gpuAcceleration
        terminal.allowsDesktopNotifications = config.bell.desktopNotifications
        terminal.onBell = { [weak self] in self?.ringBell() }
        recoverySpinner.style = .spinning; recoverySpinner.controlSize = .small
        recoveryMessage.font = .systemFont(ofSize:13); recoveryMessage.textColor = .secondaryLabelColor
        recoveryIndicator.orientation = .horizontal; recoveryIndicator.alignment = .centerY; recoveryIndicator.spacing = 8
        recoveryIndicator.addArrangedSubview(recoverySpinner); recoveryIndicator.addArrangedSubview(recoveryMessage)
        recoveryIndicator.translatesAutoresizingMaskIntoConstraints = false; recoveryIndicator.isHidden = true; addSubview(recoveryIndicator)
        NSLayoutConstraint.activate([recoveryIndicator.centerXAnchor.constraint(equalTo:centerXAnchor),recoveryIndicator.centerYAnchor.constraint(equalTo:centerYAnchor),recoveryIndicator.leadingAnchor.constraint(greaterThanOrEqualTo:leadingAnchor,constant:16),recoveryIndicator.trailingAnchor.constraint(lessThanOrEqualTo:trailingAnchor,constant:-16)])
        terminal.recoveryPresentationChanged = { [weak self] state in
            guard let self else { return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            switch state {
            case .restoring:
                terminal.isHidden = true; recoveryIndicator.isHidden = false
                recoveryMessage.stringValue = localized("Restoring session…"); recoverySpinner.isHidden = false; recoverySpinner.startAnimation(nil)
            case .ready:
                recoverySpinner.stopAnimation(nil); recoveryIndicator.isHidden = true; terminal.isHidden = false
            case .disconnected:
                terminal.isHidden = true; recoveryIndicator.isHidden = false
                recoveryMessage.stringValue = localized("Session disconnected"); recoverySpinner.stopAnimation(nil); recoverySpinner.isHidden = true
            }
            CATransaction.commit()
            if case .ready = state { changed?(); if NSApp.isActive { (window?.windowController as? TerminalWindowController)?.finishInitialFocus() } }
        }
        terminal.processDelegate = self
        terminal.focused = { [weak self] in self?.onFocus?() }
        apply(config)
        if start {
            var env = ShellEnvironment.session(); env.merge(config.advanced.environment) { _,override in override }
            env["MOTH_PANE_ID"] = id.uuidString
            env["MOTH_SOCKET"] = PaneControl.socketPath
            env["MOTH_CLI"] = Bundle.main.executablePath
            // Pass the absolute path as one argument, never as shell source or simulated input.
            let executable = script == nil ? config.shell : "/bin/sh"
            let arguments = script.map { ["-c", #""$1""#, "moth", $0.path] }
                ?? ShellIntegration.launch(shell:config.shell,login:config.advanced.loginShell,environment:&env,enabled:config.advanced.shellIntegration)
            // Each session inherits the user's environment, never a hard-coded minimal PATH.
            let cwd = script?.deletingLastPathComponent().path ?? ProcessInspector.usableDirectory(config.advanced.workingDirectory) ?? FileManager.default.homeDirectoryForCurrentUser.path
            if recovering != nil || (script == nil && SessionRecovery.enabled && config.advanced.sessionRecovery) {
                do {
                    let connection: SessionConnection
                    if let recovering { connection = try SessionRecovery.connect(recovering) }
                    else { let size = terminal.getWindowSize(); connection = try SessionRecovery.launch(shell:executable,args:arguments,environment:env,directory:cwd,rows:Int(size.ws_row),cols:Int(size.ws_col),pixelWidth:size.ws_xpixel,pixelHeight:size.ws_ypixel,id:id.uuidString) }
                    terminal.beginSession(connection,restoring:recovering != nil)
                } catch {
                    if let recovering { SessionRecovery.removeRecord(recovering) }
                    ended = true; title = localized("Session unavailable"); terminal.readOnly = true
                    terminal.feed(text:"Session unavailable\r\n\r\n"+error.localizedDescription+"\r\n\r\nNo commands were rerun. Close this pane and open a new session to continue.")
                }
            } else {
                terminal.startProcess(executable: executable, args: arguments, environment: env.map { "\($0.key)=\($0.value)" }, currentDirectory:cwd)
            }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    private var transitionFonts: [NSFont] = []
    var onTypefaceFrame:(()->Void)?
    func prepareProfileTransition(from previous:Configuration,to destination:Configuration) {
        transitionFonts = destination.typography.morphProfiles && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? FontTypography.transition(from:previous,to:destination) : []
    }
    private func displayTypeface(_ font:NSFont) {
        terminal.font = font
        // A fixed grid can keep exactly the same bounds at every weight.
        // Invalidate explicitly even when no resize or PTY output follows.
        terminal.needsDisplay = true
        onTypefaceFrame?()
    }
    private var morphTimer: Timer?
    private func applyTypeface(_ target:NSFont) {
        morphTimer?.invalidate()
        morphTimer = nil
        let frames = transitionFonts
        transitionFonts.removeAll()
        if frames.isEmpty {
            if terminal.font.pointSize != target.pointSize || !terminal.font.fontDescriptor.isEqual(target.fontDescriptor)
                || (CTFontCopyVariation(terminal.font) as NSDictionary?) != (CTFontCopyVariation(target) as NSDictionary?) {
                displayTypeface(target)
            }
            return
        }
        let start = CACurrentMediaTime()
        let timer = Timer(timeInterval:0.02,repeats:true) { [weak self] timer in
            guard let self,self.morphTimer === timer else { timer.invalidate(); return }
            let i = Int((CACurrentMediaTime()-start)/0.02)
            if !frames.indices.contains(i) || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                timer.invalidate()
                self.morphTimer = nil
                self.displayTypeface(target)
            } else { self.displayTypeface(frames[i]) }
        }
        timer.fireDate = Date()
        morphTimer = timer
        RunLoop.main.add(timer,forMode:.common)
    }
    func apply(_ config: Configuration) {
        let (bg, fg, accent) = config.colors
        let shortcut = (config.keybindings["closePane"] ?? "").replacingOccurrences(of:"cmd+",with:"⌘").replacingOccurrences(of:"shift+",with:"⇧").replacingOccurrences(of:"alt+",with:"⌥").replacingOccurrences(of:"ctrl+",with:"⌃").uppercased()
        closeButton.toolTip = shortcut.isEmpty ? localized("Close Pane") : localized("Close Pane ({0})", values: ["\(shortcut)"])
        bellLayer.stopPulse()
        (window?.mothBackgroundView)?.windowBellLayer.stopPulse()
        terminal.keyboardSound = config.keyboardSound
        let privacyChanged = terminal.advanced.limitFingerprinting != config.advanced.limitFingerprinting
        terminal.advanced = config.advanced
        let core = terminal.getTerminal()
        core.limitFingerprinting = config.advanced.limitFingerprinting
        if privacyChanged && terminal.process.running {
            terminal.process.resize(rows:core.rows,cols:core.cols)
        }
        terminal.getTerminal().allowDoubleSizeLines = config.advanced.allowDoubleSizeLines
        terminal.configureTextEncoding(config.textEncoding)
        if logDirectory != config.advanced.logDirectory {
            logDirectory = config.advanced.logDirectory
            if config.advanced.logDirectory.isEmpty { terminal.setHostLogging(directory:nil) }
            else {
                let directory = URL(fileURLWithPath:config.advanced.logDirectory).appendingPathComponent("Moth-"+logSession)
                do { try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true); terminal.setHostLogging(directory:directory.path) }
                catch { terminal.setHostLogging(directory:nil); print("Moth output logging:",error.localizedDescription) }
            }
        }
        bellConfig = config.bell
        terminal.usesGPU = config.advanced.gpuAcceleration
        terminal.allowsDesktopNotifications = config.bell.desktopNotifications
        bellLayer.borderWidth = config.bell.style == "flash" ? 0 : config.bell.thickness
        bellLayer.backgroundColor = config.bell.style == "flash" ? (config.bell.color.isEmpty ? accent : NSColor.hex(config.bell.color)).cgColor : NSColor.clear.cgColor
        bellLayer.borderColor = (config.bell.color.isEmpty ? accent : NSColor.hex(config.bell.color)).cgColor
        if config.bell.mode == "off" {
            bellSound?.stop(); bellSound = nil
        }
        layer?.backgroundColor = NSColor.clear.cgColor
        let transparent = (config.background.style != "solid" || !config.background.paint.colors.isEmpty || config.windowBackgroundOpacity < 1) && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let background = transparent ? bg.withAlphaComponent(0) : bg
        // Reapplying unrelated settings must preserve application OSC colours.
        if appliedBackground != background {
            terminal.nativeBackgroundColor = background
            appliedBackground = background
        }
        terminal.layer?.backgroundColor = terminal.nativeBackgroundColor.cgColor
        let ansi = config.resolvedANSIColors
        if appliedANSI != ansi {
            terminal.installColors(ansi.map { value in
                let rgb = Int(value,radix:16)!
                return SwiftTerm.Color(red:UInt16(((rgb >> 16) & 255)*257),green:UInt16(((rgb >> 8) & 255)*257),blue:UInt16((rgb & 255)*257))
            })
            appliedANSI = ansi
        }
        if appliedForeground != fg {
            terminal.nativeForegroundColor = fg
            appliedForeground = fg
        }
        terminal.caretColor = config.cursor.paint.resolved(accent)[0]
        terminal.configureCursorPaint(type: config.cursor.paint.type, colors: config.cursor.paint.resolved(accent), angle: config.cursor.paint.angle)
        terminal.caretTextColor = bg
        terminal.selectedTextBackgroundColor = accent.withAlphaComponent(0.25)
        terminal.springCursor = config.cursor.springMotion
        if terminal.customBlockGlyphs != config.typography.proceduralGlyphs { terminal.customBlockGlyphs = config.typography.proceduralGlyphs }
        applyTypeface(FontTypography.font(config))
        terminal.brightenBold = config.typography.brightenBold
        terminal.faintColour = config.typography.faintColour
        terminal.configureUnicodeFonts((try? FontTypography.rangeFonts(config)) ?? [])
        terminal.configureStyleFonts((try? FontTypography.styleFonts(config)) ?? [:])
        terminal.configureMetrics(pixelAligned:config.typography.pixelAligned,horizontalPadding:config.typography.horizontalPadding,
                                  verticalPadding:config.typography.verticalPadding,
                                  baselineShift:config.typography.baselineShift,
                                  underlineWeight:config.typography.underlineWeight,
                                  underlineShift:config.typography.underlineShift,
                                  curlAmplitude:config.typography.curlAmplitude,
                                  curlCycles:config.typography.curlCycles,
                                  strikeWeight:config.typography.strikeWeight,
                                  strikeShift:config.typography.strikeShift)
        terminal.configureTypography(lineHeight:config.typography.lineHeight,characterSpacing:config.typography.characterSpacing,ligatures:config.typography.ligatures,useBold:config.typography.useBold,useItalic:config.typography.useItalic,antialias:config.typography.antialias)
        terminal.configureCursor(shape: config.cursor.shape, animation: config.cursor.animation, period: config.cursor.period, cornerRadius: config.cursor.cornerRadius, thickness: config.cursor.thickness)
        terminal.getTerminal().setAlternateScreenScrollback(config.alternateScreenScrollback)
        terminal.optionAsMetaKey = config.optionAsMeta
        terminal.alwaysRepeatHeldKeys = config.alwaysRepeatHeldKeys
        terminal.lookup = config.lookup; terminal.manualShortcut = config.keybindings["openManualPage"] ?? ""
        terminal.pressureConfiguration = NSPressureConfiguration(pressureBehavior:config.lookup.forceClickAction == "off" ? .primaryDefault : .primaryDeepClick)
        if appliedHistory != config.scrollback { terminal.getTerminal().changeHistorySize(config.scrollback); appliedHistory = config.scrollback }
        terminalPadding = CGFloat(config.window.padding); updateTerminalPadding()
        terminal.needsDisplay = true
    }
    private(set) var sessionMap: SessionMap?
    func toggleMap() {
        if let sessionMap {
            sessionMap.removeFromSuperview()
            self.sessionMap = nil
        } else {
            let map = SessionMap()
            map.source = terminal
            sessionMap = map
            addSubview(map)
            map.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                map.topAnchor.constraint(equalTo:terminal.topAnchor),
                map.bottomAnchor.constraint(equalTo:terminal.bottomAnchor),
                map.leadingAnchor.constraint(equalTo:terminal.trailingAnchor,constant:2),
                map.widthAnchor.constraint(equalToConstant:18)
            ])
        }
        updateTerminalPadding()
    }
    func toggleHUD() {
        if let hud = terminal.hud {
            hud.removeFromSuperview()
            terminal.hud = nil
            terminal.measuresFrames = false
        } else {
            let hud = RenderHUD()
            hud.source = terminal
            terminal.hud = hud
            terminal.measuresFrames = true
            addSubview(hud)
            hud.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                hud.trailingAnchor.constraint(equalTo:terminal.trailingAnchor,constant:-12),
                hud.topAnchor.constraint(equalTo:terminal.topAnchor,constant:10),
                hud.widthAnchor.constraint(lessThanOrEqualTo:terminal.widthAnchor)
            ])
            terminal.needsDisplay = true
        }
    }
    private func updateTerminalPadding() {
        guard terminalTop != nil else { return }
        terminalLeading.constant = terminalPadding; terminalTrailing.constant = -terminalPadding - (sessionMap == nil ? 0 : 20)
        terminalBottom.constant = -terminalPadding
        terminalTop.constant = closeButton.isHidden ? terminalPadding : max(24,terminalPadding)
        let rows = max(1,terminal.getTerminal().rows)
        let cellHeight = terminal.getOptimalFrameSize().height/CGFloat(rows)
        minimumPaneSize = NSSize(width:max(200,terminalPadding*2+64),height:max(130,terminalTop.constant+terminalPadding+max(32,cellHeight)))
        minimumWidth.constant = minimumPaneSize.width; minimumHeight.constant = minimumPaneSize.height
        needsLayout = true
    }
    func applyForTransfer(_ config: Configuration) {
        var config = config
        // Adopting a window's appearance must not shrink the existing history.
        config.scrollback = max(config.scrollback,appliedHistory ?? config.scrollback)
        apply(config)
    }
    @objc func closeThisPane(_ sender: Any?) { onClose?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(terminal) }

    func showSplitControl(_ visible: Bool) { closeButton.isHidden = !visible; dragHandle.isHidden = !visible; updateTerminalPadding() }
    func setActive(_ active: Bool) { label.textColor = active ? terminal.caretColor : .secondaryLabelColor; label.stringValue = "\(active ? "●" : "○")  \(displayTitle)" }
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) { dimensions.stringValue = "\(newCols) × \(newRows)"; if !terminal.replayingSession { changed?() } }
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        // Late OSC title messages must not replace a retained session’s exit status.
        guard !ended else { return }; self.title = String(title.prefix(120)); if !terminal.replayingSession { changed?() }
    }
    var localWorkingDirectory: String? {
        guard !ended,terminal.process.running else { return nil }
        return ProcessInspector.workingDirectory(of:terminal.process.shellPid)
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        // Remote OSC 7 paths must not become local launch directories.
    }
    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard Thread.isMainThread else { DispatchQueue.main.async { [weak self] in self?.processTerminated(source:source,exitCode:exitCode) }; return }
        guard !ended else { return }
        ended = true
        terminal.protocols.reset(prompt:true)
        title = exitCode.map { localized("Exited · {0}", values: [String($0)]) } ?? localized("Exited · Unknown status")
        changed?()
        // Defer removal until the PTY delegate has finished updating its state.
        DispatchQueue.main.async { [weak self] in guard let self,!self.stopping else { return }; self.onExit?() }
    }
    override func menu(for event: NSEvent) -> NSMenu? { terminal.menu(for:event) }
    override func draggingExited(_ sender: NSDraggingInfo?) { terminal.protocols.exit(); clearDropPreview() }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { terminal.draggingEntered(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { terminal.draggingUpdated(sender) }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { terminal.prepareForDragOperation(sender) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { terminal.performDragOperation(sender) }
    func closeWarningPrograms(_ policy: Configuration.CloseConfirmation) -> [String] {
        guard policy.enabled, terminal.process.running else { return [] }
        return ProcessInspector.assess(shellPID: terminal.process.shellPid, foregroundGroup: tcgetpgrp(terminal.process.childfd)).requiringConfirmation(policy)
    }
    func releaseSessionConnection() {
        stopping = true
        terminal.session?.detach(); terminal.session = nil
        terminal.process.externalExited(nil)
    }
    func stop() { stopping = true; if terminal.process.running { terminal.terminate() } }
}

final class Workspace {
    static let maximumPanes = 9
    let id = UUID()
    let root = NSView()
    // Terminal titles and dimensions also trigger changed, but neither is
    // part of the recovery manifest.
    var recoveryChanged: (() -> Void)?
    var panes: [Pane] = [] {
        didSet {
            recoveryChanged?()
            // A split can move between tabs without either tab changing title.
            if oldValue.contains(where: \.hasPendingBell) || hasPendingBell { pendingBellChanged?(self) }
        }
    }
    var active: Pane! {
        didSet { if active !== oldValue { recoveryChanged?() } }
    }
    private(set) var broadcastingInput = false
    var inputPanes: [Pane] { orderedPanes.filter { !$0.ended && !$0.terminal.readOnly && !$0.terminal.sessionEnded && $0.terminal.process.running && !$0.terminal.replayingSession } }
    func setBroadcastingInput(_ enabled: Bool) {
        broadcastingInput = enabled && inputPanes.count > 1
        highlight(); changed?()
    }
    func broadcast(_ data: ArraySlice<UInt8>,from source: Pane) {
        guard broadcastingInput,source === active,inputPanes.contains(where: { $0 === source }) else { return }
        for pane in inputPanes where pane !== source { pane.terminal.receivePaneInput(data) }
    }
    var changed: (() -> Void)?
    var bell: (() -> Void)?
    var pendingBellChanged: ((Workspace) -> Void)?
    var hasPendingBell: Bool { panes.contains(where: \.hasPendingBell) }
    var notification: ((UUID, TerminalNotice) -> Void)?
    var closeRequested: ((Pane) -> Void)?
    var sessionEnded: ((Pane) -> Void)?
    private let startProcesses: Bool
    private var restoredFractions: [ObjectIdentifier:Double] = [:]
    private var recoveringSessions: [String] = []
    private var maximizedLayout: NSView?
    private var maximizedPlaceholder: NSView?
    private var maximizedPane: Pane?
    private var maximizedFractions: [ObjectIdentifier:Double] = [:]
    var isPaneMaximized: Bool { maximizedPane != nil }
    var orderedPanes: [Pane] {
        func leaves(_ view: NSView) -> [Pane] {
            if view === maximizedPlaceholder,let pane = maximizedPane { return [pane] }
            if let pane = view as? Pane { return [pane] }; return view.subviews.flatMap(leaves)
        }
        if let maximizedLayout { return leaves(maximizedLayout) }
        return root.subviews.flatMap(leaves)
    }
    var title: String { active?.displayTitle ?? "Shell" }
    init(config: Configuration, startProcesses: Bool = true, saved: SavedTab? = nil, inheritedDirectory: String? = nil, adopting: Pane? = nil) {
        self.startProcesses = startProcesses
        if let adopting { panes.append(adopting); bind(adopting); mount(adopting,in:root); active = adopting }
        else if let saved = saved?.removingManualPanes() {
            recoveringSessions = saved.sessions ?? []
            let view = restoredView(saved.root,config:config); mount(view,in:root)
            active = panes[min(saved.activePane,panes.count-1)]
        } else { let pane = makePane(config,directory:inheritedDirectory); mount(pane,in:root); active = pane }
        highlight()
    }
    private func restoredView(_ node: SavedSplit,config: Configuration) -> NSView {
        switch node {
        case .pane:return makePane(config)
        case .manual:return makePane(config) // Old preview layouts are normalised before restoration.
        case let .split(vertical,fraction,first,second):
            let split = TerminalSplitView(); split.isVertical = vertical; split.dividerStyle = .thin
            for child in [first,second] { let view = restoredView(child,config:config); view.translatesAutoresizingMaskIntoConstraints = true; split.addArrangedSubview(view) }
            restoredFractions[ObjectIdentifier(split)] = fraction; return split
        }
    }
    func applyRestoredGeometry() {
        guard !restoredFractions.isEmpty,root.bounds.width > 0,root.bounds.height > 0 else { return }
        root.layoutSubtreeIfNeeded()
        func fit(_ view: NSView) {
            if let split = view as? NSSplitView {
                split.adjustSubviews()
                if let fraction = restoredFractions[ObjectIdentifier(split)] { let length = (split.isVertical ? split.bounds.width : split.bounds.height)-split.dividerThickness; split.setPosition(length*fraction,ofDividerAt:0) }
            }
            for child in view.subviews { fit(child) }
        }
        fit(root); restoredFractions.removeAll(); root.layoutSubtreeIfNeeded()
    }
    var minimumSize: NSSize { (maximizedLayout ?? root.subviews.first).map { NSSplitView.minimumSize(of:$0, placeholder:maximizedPlaceholder, replacement:maximizedPane) } ?? NSSize(width:200,height:130) }
    private func position(_ split: NSSplitView,fraction: Double) {
        split.positionDivider(fraction:fraction)
        split.layoutSubtreeIfNeeded()
    }
    func resizePane(_ pane: Pane,width: Double?,height: Double?) throws {
        guard panes.contains(where: { $0 === pane }),width != nil || height != nil else { throw Configuration.invalid(localized("Choose --width-percent or --height-percent.")) }
        for fraction in [width,height].compactMap({ $0 }) { guard fraction.isFinite,(0.05...0.95).contains(fraction) else { throw Configuration.invalid(localized("Pane percentages must be between 5 and 95.")) } }
        restoreSplitLayout(); root.layoutSubtreeIfNeeded(); applyRestoredGeometry()
        func enclosing(vertical: Bool) -> (NSSplitView,Bool)? {
            var child: NSView = pane
            while let parent = child.superview, parent !== root {
                if let split = parent as? NSSplitView,split.isVertical == vertical,split.arrangedSubviews.count == 2 { return (split,split.arrangedSubviews[0] === child) }
                child = parent
            }
            return nil
        }
        let horizontal = width == nil ? nil : enclosing(vertical:true),vertical = height == nil ? nil : enclosing(vertical:false)
        guard width == nil || horizontal != nil,height == nil || vertical != nil else { throw Configuration.invalid(localized("This pane has no split on the requested axis.")) }
        if let width,let (split,first) = horizontal { position(split,fraction:first ? width : 1-width) }
        if let height,let (split,first) = vertical { position(split,fraction:first ? height : 1-height) }
        changed?()
    }
    func equalPanes(axis: String = "both") throws {
        guard ["both","width","height"].contains(axis) else { throw Configuration.invalid(localized("Axis must be both, width or height.")) }
        restoreSplitLayout(); root.layoutSubtreeIfNeeded(); applyRestoredGeometry()
        func weight(_ view: NSView,vertical: Bool) -> Double {
            guard let split = view as? NSSplitView,split.arrangedSubviews.count == 2 else { return 1 }
            let a = weight(split.arrangedSubviews[0],vertical:vertical),b = weight(split.arrangedSubviews[1],vertical:vertical)
            return split.isVertical == vertical ? a+b : max(a,b)
        }
        func balance(_ view: NSView) {
            guard let split = view as? NSSplitView,split.arrangedSubviews.count == 2 else { return }
            if axis == "both" || (axis == "width") == split.isVertical {
                let a = weight(split.arrangedSubviews[0],vertical:split.isVertical),b = weight(split.arrangedSubviews[1],vertical:split.isVertical)
                position(split,fraction:a/(a+b))
            }
            split.arrangedSubviews.forEach(balance)
        }
        root.subviews.forEach(balance); changed?()
    }
    func savedTab() throws -> SavedTab {
        var leaves: [Pane] = []
        func capture(_ view: NSView) throws -> SavedSplit {
            if view === maximizedPlaceholder,let pane = maximizedPane { leaves.append(pane);return .pane }
            if let pane = view as? Pane { leaves.append(pane); return .pane }
            guard let split = view as? NSSplitView,split.arrangedSubviews.count == 2 else { throw Configuration.invalid(localized("Cannot save an incomplete split layout.")) }
            let length = (split.isVertical ? split.bounds.width : split.bounds.height)-split.dividerThickness
            let size = split.isVertical ? split.arrangedSubviews[0].frame.width : split.arrangedSubviews[0].frame.height
            let fraction=maximizedFractions[ObjectIdentifier(split)] ?? restoredFractions[ObjectIdentifier(split)] ?? Double(size/max(1,length))
            return .split(vertical:split.isVertical,fraction:max(0.05,min(0.95,fraction)),first:try capture(split.arrangedSubviews[0]),second:try capture(split.arrangedSubviews[1]))
        }
        guard let view = maximizedLayout ?? root.subviews.first else { throw Configuration.invalid(localized("Cannot save an empty tab.")) }
        let node = try capture(view); return SavedTab(root:node,activePane:leaves.firstIndex(where: { $0 === active }) ?? 0)
    }
    func makePane(_ config: Configuration,directory: String? = nil) -> Pane {
        var launchConfig = config
        if config.advanced.inheritWorkingDirectory,let directory = ProcessInspector.usableDirectory(directory) { launchConfig.advanced.workingDirectory = directory }
        let recovering = recoveringSessions.isEmpty ? nil : recoveringSessions.removeFirst()
        let pane = Pane(config:launchConfig,start:startProcesses,recovering:recovering)
        panes.append(pane); bind(pane)
        return pane
    }
    func bind(_ pane: Pane) {
        pane.terminal.userInput = { [weak self,weak pane] data in
            guard let self,let pane else { return }; self.broadcast(data,from:pane)
        }
        pane.terminal.userPaste = { [weak self,weak pane] text,submit in
            guard let self,let pane,self.broadcastingInput,pane === self.active,self.inputPanes.contains(where: { $0 === pane }) else { return }
            for target in self.inputPanes where target !== pane { target.terminal.sendPaneText(text,submit:submit) }
        }
        pane.onFocus = { [weak self, weak pane] in guard let self, let pane else { return }; self.active = pane; self.highlight(); self.changed?() }
        pane.onBell = { [weak self] pane, badge in
            guard let self else { return }
            if badge { self.bell?() }
            guard !pane.hasPendingBell else { return }
            pane.hasPendingBell = true
            self.pendingBellChanged?(self)
        }
        // Background tabs and splits hidden by a maximised pane have no window.
        pane.terminal.notificationHandler = { [weak self, id = pane.id] notice in
            self?.notification?(id, notice)
        }
        pane.onClose = { [weak self, weak pane] in guard let pane else { return }; self?.closeRequested?(pane) }
        pane.onExit = { [weak self,weak pane] in
            guard let pane else { return }
            self?.recoveryChanged?()
            self?.sessionEnded?(pane)
        }
        pane.changed = { [weak self] in self?.highlight(); self?.changed?() }
    }
    func mount(_ view: NSView, in host: NSView) {
        host.addSubview(view); view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: host.leadingAnchor), view.trailingAnchor.constraint(equalTo: host.trailingAnchor), view.topAnchor.constraint(equalTo: host.topAnchor), view.bottomAnchor.constraint(equalTo: host.bottomAnchor)])
    }
    func splitSize(of pane:Pane)->NSSize {
        if pane === maximizedPane,let placeholder=maximizedPlaceholder { return placeholder.frame.size }
        return pane.bounds.size
    }
    func toggleMaximizePane() {
        if isPaneMaximized { restoreSplitLayout() } else if let active { maximizePane(active) }
    }
    private func maximizePane(_ pane:Pane) {
        guard panes.count > 1,panes.contains(where:{$0 === pane}),let layout=root.subviews.first else { return }
        applyRestoredGeometry();root.layoutSubtreeIfNeeded()
        func remember(_ view:NSView) {
            if let split=view as? NSSplitView,split.arrangedSubviews.count==2 {
                let length=(split.isVertical ? split.bounds.width:split.bounds.height)-split.dividerThickness
                let first=split.arrangedSubviews[0].frame.size
                maximizedFractions[ObjectIdentifier(split)]=Double((split.isVertical ? first.width:first.height)/max(1,length))
            }
            view.subviews.forEach(remember)
        }
        remember(layout)
        let placeholder=NSView(frame:pane.frame)
        Self.replaceSlot(pane,with:placeholder)
        layout.removeFromSuperview()
        maximizedLayout=layout;maximizedPlaceholder=placeholder;maximizedPane=pane
        active=pane;mount(pane,in:root);root.layoutSubtreeIfNeeded();highlight()
        pane.window?.makeFirstResponder(pane.terminal);changed?()
    }
    func restoreSplitLayout() {
        guard let layout=maximizedLayout,let placeholder=maximizedPlaceholder,let pane=maximizedPane else { return }
        pane.removeFromSuperview();Self.replaceSlot(placeholder,with:pane)
        maximizedLayout=nil;maximizedPlaceholder=nil;maximizedPane=nil
        restoredFractions.merge(maximizedFractions) { _,saved in saved };maximizedFractions.removeAll()
        mount(layout,in:root);root.layoutSubtreeIfNeeded();applyRestoredGeometry();highlight()
        active?.window?.makeFirstResponder(active.terminal);changed?()
    }
    func focusPane(_ pane:Pane) {
        guard panes.contains(where:{$0 === pane}) else { return }
        let keepMaximized=isPaneMaximized
        if keepMaximized { restoreSplitLayout() }
        active=pane
        if keepMaximized { maximizePane(pane) } else { highlight();pane.window?.makeFirstResponder(pane.terminal);changed?() }
    }
    func split(vertical: Bool, config: Configuration) {
        restoreSplitLayout()
        guard panes.count < Self.maximumPanes, let old = active, let parent = old.superview else { NSSound.beep(); return }
        // Replace a leaf with a nested split, preserving the existing PTY and scrollback.
        guard vertical ? old.bounds.width >= 420 : old.bounds.height >= 280 else { NSSound.beep(); return }
        // AppKit may drop the responder while reparenting without calling its
        // resignation hook. Clear focus while the old terminal is still attached.
        old.window?.makeFirstResponder(nil)
        let split = TerminalSplitView(frame:old.frame); split.isVertical = vertical; split.dividerStyle = .thin
        if let parentSplit = parent as? NSSplitView {
            let frames = parentSplit.arrangedSubviews.map { ($0,$0.frame) }
            let index = parentSplit.arrangedSubviews.firstIndex(of:old)!
            old.removeFromSuperview(); split.translatesAutoresizingMaskIntoConstraints = true
            parentSplit.insertArrangedSubview(split,at:index)
            for (view,frame) in frames where view !== old { view.frame = frame }
            split.frame = frames[index].1
        } else { old.removeFromSuperview(); mount(split,in:parent) }
        let next = makePane(config,directory:old.localWorkingDirectory)
        old.translatesAutoresizingMaskIntoConstraints = true
        next.translatesAutoresizingMaskIntoConstraints = true
        split.addArrangedSubview(old); split.addArrangedSubview(next)
        root.layoutSubtreeIfNeeded()
        (parent as? NSSplitView)?.adjustSubviews()
        split.adjustSubviews()
        split.setPosition((vertical ? split.bounds.width : split.bounds.height) / 2, ofDividerAt: 0)
        active = next; highlight(); next.window?.makeFirstResponder(next.terminal)
    }
    func closeActive() { if let active { close(active) } }
    func close(_ closing: Pane) { if detach(closing) { closing.stop() } }
    @discardableResult func detach(_ closing: Pane) -> Bool {
        restoreSplitLayout()
        guard panes.count > 1, let index = panes.firstIndex(of:closing) else { return false }
        let wasActive = closing === active
        var container = closing.superview as? NSSplitView
        closing.removeFromSuperview(); panes.removeAll { $0 === closing }; closing.terminal.userInput = nil; closing.terminal.userPaste = nil
        while let split = container,split.arrangedSubviews.count < 2 {
            guard let parent = split.superview else { break }
            let replacedFrame = split.frame
            let sibling = split.arrangedSubviews.first
            let parentSplit = parent as? NSSplitView
            let frames = parentSplit?.arrangedSubviews.map { ($0,$0.frame) } ?? []
            let insertion = parentSplit?.arrangedSubviews.firstIndex(of:split) ?? 0
            sibling?.removeFromSuperview(); split.removeFromSuperview()
            if let sibling {
                if let parentSplit {
                    sibling.translatesAutoresizingMaskIntoConstraints = true; sibling.frame = replacedFrame
                    parentSplit.insertArrangedSubview(sibling,at:insertion)
                    for (view,frame) in frames where view !== split { view.frame = frame }
                    sibling.frame = replacedFrame
                }
                else { mount(sibling,in:parent) }
            }
            container = parentSplit
        }
        if wasActive { active = panes[min(index,panes.count-1)] }; highlight()
        root.layoutSubtreeIfNeeded()
        func fit(_ view: NSView) { if let split = view as? NSSplitView { split.adjustSubviews() }; for child in view.subviews { fit(child) } }
        fit(root); root.layoutSubtreeIfNeeded()
        if wasActive { active.window?.makeFirstResponder(active.terminal) }; changed?(); return true
    }
    func highlight() {
        if inputPanes.count < 2 { broadcastingInput = false }
        for pane in panes { pane.setActive(pane === active); pane.showSplitControl(panes.count > 1) } }
    func stop() { panes.forEach { $0.stop() } }
}

private final class WindowFrostView: NSVisualEffectView {
    // Decorative glass must not intercept shell input, file drops or window controls.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A continuous, domain-warped colour field, rendered by native Metal.
/// Bounded-resolution frames are produced away from terminal input and drawing.
class FlowBackgroundView: NSView {
    let windowBellLayer = BellPulseLayer()
    private let field = CALayer()
    private let metalField = CAMetalLayer()
    private(set) var presentedFrames = 0
    var onFramePresented: ((MTLTexture,Double)->Void)?
    private let backdrop = CALayer()
    let pictureLayer = CALayer()
    private final class Picture: NSObject { let image: CGImage; init(_ image: CGImage) { self.image = image } }
    private static let pictures: NSCache<NSString,Picture> = { let cache = NSCache<NSString,Picture>(); cache.countLimit = 4; cache.totalCostLimit = 128*1024*1024; return cache }()
    static func loadBackgroundImage(_ path: String) -> CGImage? {
        guard !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath:(path as NSString).expandingTildeInPath).resolvingSymlinksInPath()
        guard let attributes = try? FileManager.default.attributesOfItem(atPath:url.path) else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path):\(modified):\(attributes[.size] ?? "")" as NSString
        if let cached = pictures.object(forKey:key) { return cached.image }
        guard let source = CGImageSourceCreateWithURL(url as CFURL,nil),let image = CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:4096,kCGImageSourceShouldCacheImmediately:true] as CFDictionary) else { return nil }
        pictures.setObject(Picture(image),forKey:key,cost:image.width*image.height*4); return image
    }
    let tint = CAGradientLayer()
    let borderPaintLayer = CAGradientLayer()
    private let borderMask = CALayer()
    let frost: NSVisualEffectView = WindowFrostView()
    let glassTintLayer = CALayer()
    let backgroundSurface = BackgroundTintSurface()
    var backgroundOpacity: Float { backdrop.opacity }
    var backdropIsOnTintSurface: Bool { backdrop.superlayer === backgroundSurface.layer }
    private var config = Configuration()
    private lazy var fieldSettings: [SIMD4<Float>] = Self.settings(config:config,time:0)
    private var reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    private var reducedTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    private var timer: Timer?
    private var paused = false
    private var systemSleeping = false
    private var screensSleeping = false
    private var sessionInactive = false
    private var activityObservers:[(NotificationCenter,NSObjectProtocol)] = []
    private var windowObservers:[NSObjectProtocol] = []
    private var inFlight = false
    private var revision = 0
    private var elapsed: Double = 0
    private var lastTick = CACurrentMediaTime()
    private static let queue = DispatchQueue(label: "dev.getmoth.Moth.background", qos: .utility)
    private static let device = MTLCreateSystemDefaultDevice()
    private static let commands = device?.makeCommandQueue()
    // Original field shader: no stacked lens silhouettes, radial spot centres,
    // or repeating stripe masks. Two smooth warps refract a broad colour volume.
    private static let pipeline: MTLComputePipelineState? = {
        guard let device else { return nil }
        do {
            let library = try device.makeLibrary(source: shader, options: nil)
            guard let function = library.makeFunction(name: "mothField") else { return nil }
            return try device.makeComputePipelineState(function: function)
        } catch { NSLog("Moth background shader: %@", error.localizedDescription); return nil }
    }()
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void mothField(texture2d<float, access::write> image [[texture(0)]],
                          constant float4 *settings [[buffer(0)]], uint2 pixel [[thread_position_in_grid]]) {
        if (pixel.x >= image.get_width() || pixel.y >= image.get_height()) return;
        float2 size = float2(image.get_width(), image.get_height());
        // Keep native image coordinates increasing upward for Fire advection.
        float2 coord = float2(pixel.x, size.y - float(pixel.y)) + 0.5;
        float t = settings[0].x, seed = settings[0].w;
        float4 alpha = settings[7];
        float4 a = float4(settings[1].xyz * alpha.x, alpha.x);
        float4 b = float4(settings[2].xyz * alpha.y, alpha.y);
        float4 c = float4(settings[3].xyz * alpha.z, alpha.z);
        float2 uv = coord / size;
        float2 p = (uv - 0.5) * float2(size.x / size.y, 1.0);
        float2 q = p;
        float drift = t * 0.17;
        float2 bend = float2(
            sin(q.y * 2.2 + drift + seed) + 0.37 * cos(q.x * 1.7 - q.y * 1.1 - drift),
            cos(q.x * 1.6 - drift * 0.8) + 0.32 * sin(q.y * 2.1 + drift));
        float2 r = q + bend * 0.58;
        float refraction = sin(r.x * 1.8 + r.y * 1.1 + seed + drift)
                         + 0.45 * cos(r.y * 2.5 - r.x * 0.7 - drift * 0.6);
        float pool = 0.5 + 0.5 * sin(refraction * 1.45 + r.y * 0.6);
        float light = 0.5 + 0.5 * cos(r.x * 1.15 - r.y * 1.4 + refraction * 0.65 + seed);
        float4 color = mix(a, b, smoothstep(0.08, 0.92, pool));
        color = mix(color, c, smoothstep(0.12, 0.97, light) * 0.82);
        color = mix(color, float4(settings[4].xyz * alpha.w, alpha.w), settings[4].w * (0.5 + 0.5 * sin(refraction + r.x)) * 0.6);
        color = mix(color, float4(settings[5].xyz * settings[8].x, settings[8].x), settings[5].w * (0.5 + 0.5 * cos(refraction - r.y)) * 0.6);
        color = mix(color, float4(settings[6].xyz * settings[8].y, settings[8].y), settings[6].w * (0.5 + 0.5 * sin(r.x - r.y)) * 0.6);
        color.rgb *= 0.52 + light * 0.48;
        // Sub-byte stationary dither prevents quantisation contours in dark fields.
        float dither = fract(sin(dot(coord, float2(12.9898, 78.233))) * 43758.5453) - 0.5;
        image.write(float4(color.rgb + (dither / 255.0) * color.a, color.a), pixel);
    }
    """
    override init(frame: NSRect) {
        super.init(frame: frame); wantsLayer = true
        registerForDraggedTypes([.mothTab])
        frost.blendingMode = .behindWindow; frost.material = .underWindowBackground
        frost.state = .active; frost.autoresizingMask = [.width, .height]
        frost.isHidden = true; frost.wantsLayer = true
        addSubview(frost, positioned: .below, relativeTo: nil)
        backgroundSurface.wantsLayer = true; backgroundSurface.autoresizingMask = [.width,.height]
        addSubview(backgroundSurface,positioned:.above,relativeTo:frost)
        backgroundSurface.layer?.addSublayer(glassTintLayer)
        backgroundSurface.layer?.addSublayer(backdrop); backdrop.addSublayer(tint); backdrop.addSublayer(pictureLayer); backdrop.addSublayer(field)
        backdrop.masksToBounds = true
        layer?.addSublayer(borderPaintLayer); borderPaintLayer.mask = borderMask; borderPaintLayer.zPosition = 999
        layer?.addSublayer(windowBellLayer)
        field.contentsGravity = .resize; field.magnificationFilter = .linear
        metalField.device = Self.device; metalField.pixelFormat = .bgra8Unorm
        metalField.framebufferOnly = false; metalField.maximumDrawableCount = 2
        metalField.allowsNextDrawableTimeout = true; metalField.isOpaque = true
        metalField.colorspace = CGColorSpace(name:CGColorSpace.sRGB)
        metalField.isHidden = true; field.addSublayer(metalField)
        observeActivity()
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { (window?.windowController as? TerminalWindowController)?.tabDropOperation(sender.draggingPasteboard) ?? [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { (window?.windowController as? TerminalWindowController)?.acceptTabDrop(sender.draggingPasteboard) ?? false }
    required init?(coder: NSCoder) { fatalError() }
    deinit {
        timer?.invalidate()
        activityObservers.forEach{$0.0.removeObserver($0.1)}
        windowObservers.forEach{NotificationCenter.default.removeObserver($0)}
    }
    private func observeActivity() {
        let appCenter=NotificationCenter.default
        for name in [NSApplication.didHideNotification,NSApplication.didUnhideNotification] {
            let token=appCenter.addObserver(forName:name,object:nil,queue:.main){[weak self] _ in self?.updateTimer()}
            activityObservers.append((appCenter,token))
        }
        let workspace=NSWorkspace.shared.notificationCenter
        func observe(_ name:Notification.Name,_ change:@escaping (FlowBackgroundView)->Void) {
            let token=workspace.addObserver(forName:name,object:nil,queue:.main){[weak self] _ in
                guard let self else{return};change(self);self.updateTimer()
            }
            activityObservers.append((workspace,token))
        }
        observe(NSWorkspace.accessibilityDisplayOptionsDidChangeNotification) {
            $0.reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            $0.reducedTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        }
        observe(NSWorkspace.willSleepNotification){$0.systemSleeping=true}
        observe(NSWorkspace.didWakeNotification){$0.systemSleeping=false}
        observe(NSWorkspace.screensDidSleepNotification){$0.screensSleeping=true}
        observe(NSWorkspace.screensDidWakeNotification){$0.screensSleeping=false}
        observe(NSWorkspace.sessionDidResignActiveNotification){$0.sessionInactive=true}
        observe(NSWorkspace.sessionDidBecomeActiveNotification){$0.sessionInactive=false}
    }
    private var motionActivityAllowed:Bool {
        guard !systemSleeping,!screensSleeping,!sessionInactive,!NSApp.isHidden,!isHiddenOrHasHiddenAncestor,
              let window,window.isVisible,!window.isMiniaturized else{return false}
        return window.occlusionState.contains(.visible)
    }
    private var visibleField: Bool { config.background.style == "flow" && !reducedTransparency }
    private var moving: Bool { visibleField && config.background.animated && !reducedMotion && !paused }
    func apply(_ config: Configuration) {
        self.config = config; revision += 1
        reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        reducedTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        fieldSettings = Self.settings(config:config,time:0)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer?.backgroundColor = NSColor.clear.cgColor
        // With Liquid Glass, opacity controls the base tint while Strength
        // controls the animated overlay independently of desktop transparency.
        let fieldParent = config.window.liquidGlass ? backgroundSurface.layer : backdrop
        if field.superlayer !== fieldParent {
            field.removeFromSuperlayer()
            fieldParent?.addSublayer(field)
        }
        backdrop.opacity = Float(config.windowBackgroundOpacity)
        (config.background.style == "solid" ? config.background.paint : Configuration.Paint()).apply(to: tint, fallback: config.colors.0)
        config.window.borderPaint.apply(to: borderPaintLayer, fallback: NSColor.hex(config.window.borderColor))
        frost.isHidden = !config.usesFrosting
        frost.alphaValue = CGFloat(config.window.glassIntensity)
        glassTintLayer.backgroundColor = NSColor.hex(config.window.glassTintColor).cgColor
        glassTintLayer.opacity = reducedTransparency ? 0 : Float(config.window.glassTintStrength)
        glassTintLayer.frame = bounds
        frost.frame = bounds; glassTintLayer.frame = bounds; backgroundSurface.frame = bounds; backgroundSurface.layer?.frame = bounds; backgroundSurface.layer?.bounds = CGRect(origin:.zero,size:bounds.size); backdrop.frame = bounds; tint.frame = backdrop.bounds
        layer?.borderColor = NSColor.clear.cgColor
        layer?.borderWidth = 0; layer?.masksToBounds = true
        pictureLayer.contents = config.background.style == "image" ? Self.loadBackgroundImage(config.background.imagePath) : nil
        pictureLayer.contentsGravity = config.background.imageScale == "fit" ? .resizeAspect : .resizeAspectFill
        pictureLayer.opacity = Float(config.background.imageOpacity); pictureLayer.frame = backdrop.bounds
        metalField.isOpaque = config.background.resolvedOpacities.allSatisfy { $0 == 1 }
        field.opacity = Float(config.backgroundFieldOpacity)
        field.isHidden = !visibleField
        updateCornerGeometry(); layoutWindowBell(); field.frame = backdrop.bounds
        layoutMetalField()
        CATransaction.commit()
        // One synchronous bounded frame also supports static backgrounds and snapshots.
        setFrame(visibleField ? Self.render(config: config, size: bounds.size, time: elapsed) : nil)
        updateTimer()
    }
    private static func settings(config:Configuration,time:Double) -> [SIMD4<Float>] {
        let palette = config.background.resolvedColors
        let colors = (0..<6).map { index -> SIMD4<Float> in
            let color = NSColor.hex(palette[index % palette.count]).usingColorSpace(.sRGB)!
            return SIMD4(Float(color.redComponent), Float(color.greenComponent), Float(color.blueComponent), index < palette.count ? 1 : 0)
        }
        let alpha = config.background.resolvedOpacities
        let opacity = (0..<6).map { Float(alpha[$0 % alpha.count]) }
        return [SIMD4<Float>(Float(time), 0, 0, 0.7)] + colors + [SIMD4<Float>(opacity[0],opacity[1],opacity[2],opacity[3]), SIMD4<Float>(opacity[4],opacity[5],0,0)]
    }
    private func layoutMetalField() {
        metalField.frame = field.bounds
        let scale = min(1,640/max(1,max(bounds.width,bounds.height)))
        let size = CGSize(width:max(32,Int(bounds.width*scale)),height:max(32,Int(bounds.height*scale)))
        if metalField.drawableSize != size { revision += 1; metalField.drawableSize = size }
    }
    static func render(config: Configuration, size: CGSize, time: Double) -> CGImage? {
        guard size.width > 0, size.height > 0, let device, let pipeline, let commands else { return nil }
        let scale = min(1, 640 / max(size.width, size.height))
        let width = max(32, Int(size.width*scale)), height = max(32, Int(size.height*scale))
        var settings = Self.settings(config:config,time:time)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderWrite]; descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let texture = device.makeTexture(descriptor: descriptor), let command = commands.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(pipeline); encoder.setTexture(texture, index: 0)
        encoder.setBytes(&settings, length: MemoryLayout<SIMD4<Float>>.stride * settings.count, index: 0)
        let group = MTLSize(width: pipeline.threadExecutionWidth, height: max(1, pipeline.maxTotalThreadsPerThreadgroup / pipeline.threadExecutionWidth), depth: 1)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: group)
        encoder.endEncoding()
        if !device.hasUnifiedMemory, let blit = command.makeBlitCommandEncoder() { blit.synchronize(resource: texture); blit.endEncoding() }
        command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else { return nil }
        if MothBenchmark.enabled { MothBenchmark.recordGPU(seconds:command.gpuEndTime-command.gpuStartTime) }
        var bytes = Data(count: width*height*4)
        bytes.withUnsafeMutableBytes { buffer in texture.getBytes(buffer.baseAddress!, bytesPerRow: width*4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width*4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
    private func updateTimer() {
        guard moving,motionActivityAllowed else {
            if timer != nil { revision += 1 }
            timer?.invalidate();timer=nil;lastTick=CACurrentMediaTime();return
        }
        guard timer == nil else{return}
        lastTick=CACurrentMediaTime()
        let next = Timer(timeInterval: 1.0/20, repeats: true) { [weak self] _ in self?.tick() }
        next.tolerance = 0.012; RunLoop.main.add(next, forMode: .common); timer = next
    }
    private func tick() {
        guard moving,motionActivityAllowed else{updateTimer();return}
        let now = CACurrentMediaTime()
        elapsed += min(0.2, now-lastTick) * config.background.speed; lastTick = now
        guard moving, !inFlight, window?.isVisible == true, !bounds.isEmpty else { return }
        inFlight = true
        let revision = revision, time = elapsed, metalLayer = metalField
        var uniforms = fieldSettings
        uniforms[0].x = Float(time)
        let prepared = uniforms
        Self.queue.async { [weak self] in
            autoreleasepool {
                guard let pipeline = Self.pipeline,let commands = Self.commands,
                      let drawable = metalLayer.nextDrawable(),let command = commands.makeCommandBuffer(),
                      let encoder = command.makeComputeCommandEncoder() else {
                    DispatchQueue.main.async { self?.inFlight = false }; return
                }
                var settings = prepared
                encoder.setComputePipelineState(pipeline); encoder.setTexture(drawable.texture,index:0)
                encoder.setBytes(&settings,length:MemoryLayout<SIMD4<Float>>.stride*settings.count,index:0)
                let group = MTLSize(width:pipeline.threadExecutionWidth,height:max(1,pipeline.maxTotalThreadsPerThreadgroup/pipeline.threadExecutionWidth),depth:1)
                encoder.dispatchThreads(MTLSize(width:drawable.texture.width,height:drawable.texture.height,depth:1),threadsPerThreadgroup:group)
                encoder.endEncoding()
                command.addCompletedHandler { [weak self] command in
                    if MothBenchmark.enabled,command.status == .completed { MothBenchmark.recordGPU(seconds:command.gpuEndTime-command.gpuStartTime) }
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }; self.inFlight = false
                        guard command.status == .completed,self.revision == revision,self.moving,self.motionActivityAllowed else { return }
                        if self.metalField.isHidden {
                            CATransaction.begin(); CATransaction.setDisableActions(true)
                            self.metalField.isHidden = false
                            CATransaction.commit()
                        }
                        drawable.present(); self.presentedFrames += 1
                        self.onFramePresented?(drawable.texture,time)
                    }
                }
                command.commit()
            }
        }
    }

    override func layout() {
        super.layout()
        // The border and its mask must follow the window without implicit animations.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateCornerGeometry()
        layoutWindowBell()
        frost.frame = bounds
        glassTintLayer.frame = bounds
        backgroundSurface.frame = bounds
        backgroundSurface.layer?.frame = bounds
        backgroundSurface.layer?.bounds = CGRect(origin:.zero,size:bounds.size)
        backdrop.frame = bounds
        tint.frame = backdrop.bounds
        field.frame = backdrop.bounds
        pictureLayer.frame = backdrop.bounds
        layoutMetalField()
        CATransaction.commit()
        if visibleField, field.contents == nil { setFrame(Self.render(config: config, size: bounds.size, time: elapsed)) }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach{NotificationCenter.default.removeObserver($0)};windowObservers.removeAll()
        if let window {
            for name in [NSWindow.didChangeOcclusionStateNotification,NSWindow.didMiniaturizeNotification,NSWindow.didDeminiaturizeNotification,NSWindow.didExposeNotification] {
                windowObservers.append(NotificationCenter.default.addObserver(forName:name,object:window,queue:.main){[weak self] _ in self?.updateTimer()})
            }
        }
        updateCornerGeometry();updateTimer()
    }
    override func viewDidHide(){super.viewDidHide();updateTimer()}
    override func viewDidUnhide(){super.viewDidUnhide();updateTimer()}
    private func layoutWindowBell() {
        borderPaintLayer.frame = bounds
        borderPaintLayer.isHidden = !config.window.showBorder || config.window.borderWidth == 0
        let width = CGFloat(config.window.borderWidth)
        borderMask.frame = bounds; borderMask.backgroundColor = nil
        borderMask.borderColor = NSColor.white.cgColor; borderMask.borderWidth = width
        borderMask.cornerRadius = layer?.cornerRadius ?? 0; borderMask.cornerCurve = layer?.cornerCurve ?? .continuous

        windowBellLayer.frame = bounds.width > 6 && bounds.height > 6 ? bounds.insetBy(dx: 3, dy: 3) : .zero
        windowBellLayer.cornerRadius = max(0, (layer?.cornerRadius ?? 0)-3)
    }
    func ringWindowBell(_ bell: Configuration.Bell, color: CGColor) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        windowBellLayer.borderColor = color; windowBellLayer.borderWidth = bell.thickness
        layoutWindowBell(); CATransaction.commit()
        windowBellLayer.pulse(peak: Float(bell.intensity), duration: bell.duration)
    }
    private func updateCornerGeometry() {
        guard let layer else { return }
        if window?.styleMask.contains(.fullScreen) == true { layer.cornerRadius = 0; return }
        var parent = superview
        while let view = parent {
            if let native = view.layer, native.cornerRadius > 0, view.bounds.width >= bounds.width { layer.cornerRadius = native.cornerRadius; layer.cornerCurve = native.cornerCurve; return }
            parent = view.superview
        }
        let radius: CGFloat
        if #available(macOS 26, *) { radius = 16 } else { radius = 10 }
        layer.cornerRadius = min(radius, min(bounds.width, bounds.height)/2); layer.cornerCurve = .circular
    }
    var animationCount: Int { moving && timer != nil ? 1 : 0 }
    private(set) var frameImage: CGImage?
    private func setFrame(_ image: CGImage?) { frameImage = image; field.contents = image; metalField.isHidden = true }
    func pauseMotion(_ paused: Bool) { self.paused = paused; updateTimer() }
}


extension Configuration.Paint {
    func apply(to layer: CAGradientLayer, fallback: NSColor) {
        let palette = resolved(fallback)
        layer.colors = (type == "solid" ? [palette[0], palette[0]] : palette).map { $0.cgColor }
        layer.type = .axial
        let radians = angle * .pi/180
        layer.startPoint = CGPoint(x: 0.5-cos(radians)/2, y: 0.5-sin(radians)/2)
        layer.endPoint = CGPoint(x: 0.5+cos(radians)/2, y: 0.5+sin(radians)/2)
    }
}

final class BackgroundTintSurface: NSView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }

/// Installs private startup wrappers; never edits the user's shell configuration.
enum ShellIntegration {
    static func launch(shell: String,login: Bool,environment: inout [String:String],enabled: Bool) -> [String] {
        let fallback = login ? ["-l"] : []
        guard enabled else { return fallback }
        let name = URL(fileURLWithPath:shell).lastPathComponent
        guard ["zsh","bash","fish"].contains(name) else { return fallback }
        let root = Configuration.url.deletingLastPathComponent().appendingPathComponent("ShellIntegration",isDirectory:true)
        do {
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            func write(_ name: String,_ text: String) throws {
                let file = root.appendingPathComponent(name)
                if (try? String(contentsOf:file)) != text { try text.write(to:file,atomically:true,encoding:.utf8) }
            }
            if name == "zsh" {
                try write("moth-completion.zsh",MothShellCompletions.zsh)
                try write(".zshenv",#"""
                typeset -g MOTH_ORIGINAL_ZDOTDIR=${ZDOTDIR:-$HOME}
                typeset -g MOTH_INTEGRATION_DIR=$ZDOTDIR
                # MOTH_USER_ZDOTDIR distinguishes the wrapper directory from the user's.
                ZDOTDIR=$MOTH_USER_ZDOTDIR
                [[ -r $ZDOTDIR/.zshenv ]] && source "$ZDOTDIR/.zshenv"
                MOTH_ORIGINAL_ZDOTDIR=${ZDOTDIR:-$HOME}
                ZDOTDIR=$MOTH_INTEGRATION_DIR
                """#)
                try write(".zprofile",#"""
                ZDOTDIR=$MOTH_ORIGINAL_ZDOTDIR
                [[ -r $ZDOTDIR/.zprofile ]] && source "$ZDOTDIR/.zprofile"
                MOTH_ORIGINAL_ZDOTDIR=${ZDOTDIR:-$HOME}
                ZDOTDIR=$MOTH_INTEGRATION_DIR
                """#)
                try write(".zshrc",#"""
                # /etc/zshrc runs before this wrapper and derives HISTFILE from
                # the temporary ZDOTDIR. Restore only that default; the user's
                # configuration below can still choose a different history file.
                if [[ $HISTFILE == "$MOTH_INTEGRATION_DIR/.zsh_history" ]]; then
                  HISTFILE=$MOTH_ORIGINAL_ZDOTDIR/.zsh_history
                fi
                ZDOTDIR=$MOTH_ORIGINAL_ZDOTDIR
                [[ -r $ZDOTDIR/.zshrc ]] && source "$ZDOTDIR/.zshrc"
                if [[ -o interactive ]]; then
                  autoload -Uz add-zsh-hook
                  _moth_precmd() {
                    local result=$?
                    [[ ${_moth_command_running:-0} == 1 ]] && printf '\e]133;D;%d\a' "$result"
                    _moth_command_running=0
                    printf '\e]7;file://%s%s\a' "$HOST" "${PWD// /%20}"
                    printf '\e]133;A\a'
                    [[ $PROMPT != *']133;B'* ]] && PROMPT+=$'%{\e]133;B\a%}'
                  }
                  _moth_preexec() { _moth_command_running=1; printf '\e]133;C\a'; }
                  add-zsh-hook precmd _moth_precmd
                  add-zsh-hook preexec _moth_preexec
                  [[ -r $MOTH_INTEGRATION_DIR/moth-completion.zsh ]] && source "$MOTH_INTEGRATION_DIR/moth-completion.zsh"
                fi
                unset MOTH_INTEGRATION_DIR MOTH_ORIGINAL_ZDOTDIR MOTH_USER_ZDOTDIR
                """#)
                environment["MOTH_USER_ZDOTDIR"] = environment["ZDOTDIR"] ?? environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
                environment["ZDOTDIR"] = root.path
                return fallback
            }
            if name == "fish" {
                try write("moth.fish",#"""
                if status is-interactive
                  function _moth_prompt --on-event fish_prompt
                    set -l result $status
                    if set -q _moth_running
                      printf '\e]133;D;%d\a' $result
                      set -e _moth_running
                    end
                    printf '\e]7;file://%s%s\a\e]133;A\a' $hostname (string escape --style=url $PWD | string replace -a '%2F' '/')
                  end
                  function _moth_preexec --on-event fish_preexec
                    set -g _moth_running 1
                    printf '\e]133;C\a'
                  end
                  if functions -q fish_prompt
                    functions -c fish_prompt _moth_user_prompt
                    function fish_prompt
                      _moth_user_prompt
                      printf '\e]133;B\a'
                    end
                  end
                end
                """#)
                return fallback + ["-C","source '" + root.appendingPathComponent("moth.fish").path.replacingOccurrences(of:"'",with:"'\\''") + "'"]
            }
            try write("moth-completion.bash",MothShellCompletions.bash)
            environment["MOTH_BASH_COMPLETION"] = root.appendingPathComponent("moth-completion.bash").path
            try write("moth.bash",#"""
            if [[ $MOTH_LOGIN_SHELL == 1 ]]; then
              shopt -s login_shell
              [[ -r /etc/profile ]] && source /etc/profile
              for _moth_profile in "$HOME/.bash_profile" "$HOME/.bash_login" "$HOME/.profile"; do
                if [[ -r $_moth_profile ]]; then source "$_moth_profile"; break; fi
              done
            elif [[ -r $HOME/.bashrc ]]; then source "$HOME/.bashrc"; fi
            [[ -r ${MOTH_BASH_COMPLETION:-} ]] && source "$MOTH_BASH_COMPLETION"
            unset MOTH_BASH_COMPLETION
            _moth_prompt() {
              local result=$?
              [[ $_moth_running == 1 ]] && printf '\e]133;D;%d\a' "$result"
              _moth_running=0
              printf '\e]7;file://%s%s\a\e]133;A\a' "${HOSTNAME:-localhost}" "${PWD// /%20}"
              return "$result"
            }
            _moth_debug() {
              if [[ $_moth_at_prompt == 1 ]]; then
                _moth_at_prompt=0; _moth_running=1; printf '\e]133;C\a'
              fi
            }
            _moth_saved_prompt_command=${PROMPT_COMMAND:-:}
            PROMPT_COMMAND='_moth_prompt; eval "$_moth_saved_prompt_command"; _moth_at_prompt=1'
            PS1+='\[\e]133;B\a\]'
            # Preserve existing DEBUG traps rather than replacing user instrumentation.
            if [[ -z $(trap -p DEBUG) ]]; then trap _moth_debug DEBUG; fi
            unset MOTH_LOGIN_SHELL _moth_profile
            """#)
            environment["MOTH_LOGIN_SHELL"] = login ? "1" : "0"
            return ["--noprofile","--rcfile",root.appendingPathComponent("moth.bash").path,"-i"]
        } catch { return fallback }
    }
}
