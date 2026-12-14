// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit

/// Index labels and configuration keys only. Never index editable values.
struct SettingsDestination {
    let id: String
    let title: String
    let section: String
    let segment: Int?
    let path: String
    let target: String
    let symbol: String
    private let sectionKey: String
    private let label: String
    private let key: String
    private let terms: [String]

    init(id: String, title: String, section: String, symbol: String, segment: Int? = nil,
         group: String = "", keywords: String = "", prerequisite: (String,String)? = nil) {
        self.id = id
        self.title = localized(title)
        self.section = section
        self.symbol = symbol
        self.segment = segment
        target = prerequisite?.0 ?? id
        path = id.hasPrefix("section.") ? localized("Settings") : [section,group,prerequisite?.1 ?? ""].map(localized).filter { !$0.isEmpty }.joined(separator:"  ›  ")
        sectionKey = Self.normalise(localized(section))
        label = Self.normalise(localized(title))
        key = Self.normalise(id)
        let spaced = id.replacingOccurrences(of:"([a-z])([A-Z])",with:"$1 $2",options:.regularExpression)
        terms = Self.normalise([title,section,group,id,spaced,keywords,localized(title),localized(section),localized(group)].joined(separator:" ")).components(separatedBy:" ")
    }

    static func normalise(_ string: String) -> String {
        string.folding(options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],locale:Locale(identifier:"en_GB"))
            .replacingOccurrences(of:"colour",with:"color")
            .split(whereSeparator:{ !$0.isLetter && !$0.isNumber }).joined(separator:" ")
    }

    // One substitution, skipped character or pair of transposed letters.
    private static func near(_ a: String, _ b: String) -> Bool {
        guard abs(a.utf8.count-b.utf8.count) <= 1 else { return false }
        let first = a.utf8, second = b.utf8
        let skip = zip(first,second).prefix(while: ==).count
        let x = first.dropFirst(skip), y = second.dropFirst(skip)
        if x.count != y.count { return x.count > y.count ? x.dropFirst().elementsEqual(y) : y.dropFirst().elementsEqual(x) }
        return x.dropFirst().elementsEqual(y.dropFirst()) ||
            (x.prefix(2).elementsEqual(y.prefix(2).reversed()) && x.dropFirst(2).elementsEqual(y.dropFirst(2)))
    }

    func score(_ query: String, words: [String]) -> Int? {
        if query == label || query == key { return 10000 }
        let labelWords = label.components(separatedBy:" ")
        var value = label.hasPrefix(query) ? 90 : label.contains(query) ? 35 : 0
        if query == sectionKey { value += 150 }
        if words.allSatisfy(labelWords.contains) { value += 70 }
        for word in words {
            if terms.contains(word) { value += 40 }
            else if terms.contains(where:{ $0.hasPrefix(word) }) { value += 24 }
            else if word.count >= 3 && terms.contains(where:{ $0.contains(word) }) { value += 12 }
            else if word.count >= 5 && terms.contains(where:{ Self.near(word,$0) }) { value += 1 }
            else { return nil }
            if label.contains(word) { value += 10 }
        }
        return value
    }
}

private final class SearchResultRow: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect:bounds.insetBy(dx:1,dy:1),xRadius:7,yRadius:7)
        NSColor.labelColor.withAlphaComponent(0.10).setFill()
        path.fill()
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            NSColor.labelColor.setStroke()
            path.stroke()
        }
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

private final class SettingsHighlight: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect:bounds.insetBy(dx:1,dy:1),xRadius:7,yRadius:7)
        NSColor.controlAccentColor.withAlphaComponent(0.10).setFill()
        shape.fill()
        NSColor.controlAccentColor.setStroke()
        shape.lineWidth = 1.5
        shape.stroke()
    }
}

final class SidebarSearchBar: NSView {
    final class Input: NSSearchField {
        private weak var styledEditor: NSTextView?
        private var originalSelection: [NSAttributedString.Key: Any]?

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { styleSelection() }
            superview?.needsDisplay = true
            return accepted
        }

        func styleSelection() {
            guard let editor = currentEditor() as? NSTextView else { return }
            if styledEditor !== editor {
                styledEditor = editor
                originalSelection = editor.selectedTextAttributes
            }
            editor.selectedTextAttributes = [
                .backgroundColor: NSColor.labelColor.withAlphaComponent(0.2),
                .foregroundColor: NSColor.labelColor
            ]
        }

        override func textDidEndEditing(_ notification: Notification) {
            // AppKit shares the field editor with other controls in this window.
            if let originalSelection { styledEditor?.selectedTextAttributes = originalSelection }
            styledEditor = nil
            originalSelection = nil
            super.textDidEndEditing(notification)
            superview?.needsDisplay = true
        }
    }

    let input = Input()

    override init(frame: NSRect) {
        super.init(frame: frame)
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setAccessibilityElement(false)
        addSubview(icon)
        (input.cell as? NSSearchFieldCell)?.searchButtonCell = nil
        input.isBezeled = false
        input.isBordered = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.font = .systemFont(ofSize: 13, weight: .medium)
        input.translatesAutoresizingMaskIntoConstraints = false
        addSubview(input)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 15),
            input.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            input.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            input.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(input)
    }

    override func draw(_ dirtyRect: NSRect) {
        let focused = input.currentEditor() != nil
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9)
        let fill = focused ? NSColor.textBackgroundColor.withAlphaComponent(0.65)
                           : NSColor.labelColor.withAlphaComponent(0.06)
        fill.setFill()
        path.fill()
        path.lineWidth = focused ? 1.25 : 0.5
        (focused ? NSColor.labelColor.withAlphaComponent(0.55) : NSColor.separatorColor).setStroke()
        path.stroke()
    }
}

final class SettingsSearch: NSObject, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let bar = SidebarSearchBar(frame: .zero)
    var field: NSSearchField { bar.input }
    let table = NSTableView()
    private let panel = NSVisualEffectView()
    private let scroll = NSScrollView()
    private let summary = NSTextField(labelWithString:"")
    private let hint = NSTextField(labelWithString:localized("↑ ↓  Navigate     ↩  Show"))
    private var height: NSLayoutConstraint!
    private var index: [SettingsDestination]?
    private(set) var matches: [SettingsDestination] = []
    private weak var highlight: NSView?
    var destinations: () -> [SettingsDestination] = { [] }
    var reveal: (SettingsDestination) -> Void = { _ in }

    func install(in root: NSView) {
        field.placeholderString = localized("Search settings")
        field.setAccessibilityLabel(localized("Search settings"))
        field.toolTip = localized("Search settings (⌘F)")
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.maximumRecents = 0
        panel.material = .popover
        panel.blendingMode = .withinWindow
        panel.state = .active
        panel.wantsLayer = true
        let mask = NSImage(size:NSSize(width:26,height:26),flipped:false) { bounds in
            NSColor.black.setFill()
            NSBezierPath(roundedRect:bounds,xRadius:12,yRadius:12).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top:12,left:12,bottom:12,right:12)
        mask.resizingMode = .stretch
        panel.maskImage = mask
        panel.layer?.cornerRadius = 12
        panel.layer?.borderWidth = 0.5
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 16
        shadow.shadowOffset = NSSize(width:0,height:-5)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
        panel.shadow = shadow
        panel.isHidden = true
        panel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(panel)
        table.headerView = nil
        table.style = .fullWidth
        table.backgroundColor = .clear
        table.rowHeight = 47
        table.intercellSpacing = .zero
        let column = NSTableColumn(identifier:NSUserInterfaceItemIdentifier("result"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.action = #selector(click)
        table.setAccessibilityLabel(localized("Matching settings"))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = table
        for label in [summary,hint] {
            label.textColor = .secondaryLabelColor
            label.font = .systemFont(ofSize:11,weight:.medium)
        }
        for view in [scroll,summary,hint] {
            view.translatesAutoresizingMaskIntoConstraints = false
            panel.addSubview(view)
        }
        height = scroll.heightAnchor.constraint(equalToConstant:0)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo:bar.leadingAnchor),
            panel.topAnchor.constraint(equalTo:bar.bottomAnchor,constant:6),
            panel.widthAnchor.constraint(equalToConstant:390),
            scroll.topAnchor.constraint(equalTo:panel.topAnchor,constant:8),
            scroll.leadingAnchor.constraint(equalTo:panel.leadingAnchor,constant:8),
            scroll.trailingAnchor.constraint(equalTo:panel.trailingAnchor,constant:-8),height,
            summary.leadingAnchor.constraint(equalTo:panel.leadingAnchor,constant:16),
            summary.topAnchor.constraint(equalTo:scroll.bottomAnchor,constant:8),
            summary.bottomAnchor.constraint(equalTo:panel.bottomAnchor,constant:-12),
            hint.centerYAnchor.constraint(equalTo:summary.centerYAnchor),
            hint.trailingAnchor.constraint(equalTo:panel.trailingAnchor,constant:-16)
        ])
    }

    func invalidate() {
        index = nil
        if !panel.isHidden { update() }
    }
    func focus() {
        field.window?.makeFirstResponder(field)
        field.selectText(nil)
        update()
    }
    func dismiss() {
        field.stringValue = ""
        matches.removeAll()
        panel.isHidden = true
        highlight?.removeFromSuperview()
    }
    func outsideClick(_ event: NSEvent) {
        guard !panel.isHidden, event.window === field.window else { return }
        let point = event.locationInWindow
        if !bar.bounds.contains(bar.convert(point,from:nil)) && !panel.bounds.contains(panel.convert(point,from:nil)) { dismiss() }
    }
    func controlTextDidChange(_ notification: Notification) { update() }
    func controlTextDidEndEditing(_ notification: Notification) {
        let movement = notification.userInfo?["NSTextMovement"] as? Int
        if movement == NSTextMovement.tab.rawValue || movement == NSTextMovement.backtab.rawValue { dismiss() }
    }
    func update() {
        bar.input.styleSelection()
        highlight?.removeFromSuperview()
        let query = SettingsDestination.normalise(String(field.stringValue.prefix(160)))
        guard !query.isEmpty else { matches.removeAll(); panel.isHidden = true; return }
        if index == nil { index = destinations() }
        let words = query.components(separatedBy:" ")
        let ranked: [(SettingsDestination,Int)] = (index ?? []).compactMap { entry in
            guard let score = entry.score(query,words:words) else { return nil }
            return (entry,score)
        }
        matches = ranked.sorted { a,b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.0.title.count != b.0.title.count { return a.0.title.count < b.0.title.count }
            return a.0.id < b.0.id
        }.map(\.0)
        summary.stringValue = matches.isEmpty ? localized("No matching settings. Try a shorter search.") :
            String(format:localized("Results (%d)"),matches.count)
        hint.isHidden = matches.isEmpty
        height.constant = CGFloat(min(7,matches.count)) * table.rowHeight
        panel.layer?.borderColor = NSColor.separatorColor.cgColor
        panel.isHidden = false
        table.reloadData()
        panel.superview?.layoutSubtreeIfNeeded()
        table.sizeLastColumnToFit()
        if !matches.isEmpty { select(0) }
    }
    private func select(_ row: Int) {
        guard matches.indices.contains(row) else { return }
        table.selectRowIndexes(IndexSet(integer:row),byExtendingSelection:false)
        table.scrollRowToVisible(row)
        NSAccessibility.post(element:field,notification:.announcementRequested,userInfo:[
            .announcement:matches[row].title+", "+matches[row].path,
            .priority:NSAccessibilityPriorityLevel.medium.rawValue])
    }
    func control(_ control: NSControl,textView: NSTextView,doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText(), !panel.isHidden else { return false }
        switch selector {
        case #selector(NSResponder.moveDown(_:)): select(table.selectedRow+1)
        case #selector(NSResponder.moveUp(_:)): select(table.selectedRow-1)
        case #selector(NSResponder.insertNewline(_:)): open(table.selectedRow)
        case #selector(NSResponder.cancelOperation(_:)): dismiss()
        default: return false
        }
        return true
    }
    @objc private func click() { open(table.clickedRow) }
    func open(_ row: Int) {
        guard matches.indices.contains(row) else { return }
        let match = matches[row]
        dismiss()
        field.window?.makeFirstResponder(nil)
        reveal(match)
    }
    func mark(_ target: NSView, in scroll: NSScrollView) {
        guard let document = scroll.documentView else { return }
        let rect = target.convert(target.bounds,to:document)
        let clip = scroll.contentView
        let y = rect.height > clip.bounds.height ? rect.minY-12 : rect.midY-clip.bounds.height/2
        clip.scroll(to:CGPoint(x:0,y:max(0,min(y,document.bounds.height-clip.bounds.height))))
        scroll.reflectScrolledClipView(clip)
        let ring = SettingsHighlight(frame:rect.insetBy(dx:-5,dy:-4))
        ring.setAccessibilityElement(false)
        document.addSubview(ring)
        highlight = ring
        DispatchQueue.main.asyncAfter(deadline:.now()+2) { [weak ring] in ring?.removeFromSuperview() }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { matches.count }
    func tableView(_ tableView: NSTableView,rowViewForRow row: Int) -> NSTableRowView? { SearchResultRow() }
    func tableView(_ tableView: NSTableView,viewFor tableColumn: NSTableColumn?,row: Int) -> NSView? {
        guard matches.indices.contains(row) else { return nil }
        let match = matches[row]
        let cell = NSTableCellView()
        let image = NSImageView()
        image.image = match.section == "Cursor" ? AppearancePanel.terminalCursorIcon() : NSImage(systemSymbolName:match.symbol,accessibilityDescription:nil)
        image.contentTintColor = .secondaryLabelColor
        let title = NSTextField(labelWithString:match.title)
        let emphasis = NSMutableAttributedString(string:match.title,attributes:[.font:NSFont.systemFont(ofSize:13)])
        for token in field.stringValue.prefix(160).split(whereSeparator:{ !$0.isLetter && !$0.isNumber }) {
            let range = (match.title as NSString).range(of:String(token),options:[.caseInsensitive,.diacriticInsensitive])
            if range.location != NSNotFound { emphasis.addAttribute(.font,value:NSFont.systemFont(ofSize:13,weight:.semibold),range:range) }
        }
        title.attributedStringValue = emphasis
        let path = NSTextField(labelWithString:match.path)
        path.font = .systemFont(ofSize:11)
        path.textColor = .secondaryLabelColor
        cell.imageView = image
        cell.textField = title
        cell.toolTip = match.title+" — "+match.path
        cell.setAccessibilityLabel(match.title+", "+match.path)
        for view in [image,title,path] {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
        }
        for label in [title,path] {
            label.lineBreakMode = .byTruncatingTail
            label.leadingAnchor.constraint(equalTo:cell.leadingAnchor,constant:43).isActive = true
            label.trailingAnchor.constraint(equalTo:cell.trailingAnchor,constant:-10).isActive = true
        }
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo:cell.leadingAnchor,constant:12),
            image.centerYAnchor.constraint(equalTo:cell.centerYAnchor),
            image.widthAnchor.constraint(equalToConstant:19),image.heightAnchor.constraint(equalToConstant:19),
            title.topAnchor.constraint(equalTo:cell.topAnchor,constant:7),
            path.topAnchor.constraint(equalTo:title.bottomAnchor,constant:2)
        ])
        return cell
    }
}
