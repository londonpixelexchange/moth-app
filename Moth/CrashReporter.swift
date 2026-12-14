// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit

struct CrashReport {
    let id: String
    let text: String

    // Export selected diagnostic fields rather than the raw system report,
    // which contains local paths, machine identifiers and register contents.
    static func parse(_ data: Data) -> CrashReport? {
        guard data.count <= 8 * 1024 * 1024,
              let newline = data.firstIndex(of: 10),
              let header = (try? JSONSerialization.jsonObject(with: data[..<newline])) as? [String: Any],
              header["bundleID"] as? String == "dev.getmoth.Moth",
              let body = (try? JSONSerialization.jsonObject(with: data[data.index(after: newline)...])) as? [String: Any],
              let id = body["incident"] as? String, UUID(uuidString: id) != nil else { return nil }
        func field(_ value: Any?) -> String {
            guard let value = value as? String else { return "Unknown" }
            return String(value.prefix(1024))
                .replacingOccurrences(of: #"(?:/[^\s,;\"<>]+)+"#, with: "[path]", options: .regularExpression)
                .replacingOccurrences(of: #"[\x00-\x1f\x7f]"#, with: " ", options: .regularExpression)
        }
        let exception = body["exception"] as? [String: Any] ?? [:]
        var lines = ["Moth crash report", "",
                     "Version: \(field(header["app_version"])) (\(field(header["build_version"])))",
                     "System: \(field(header["os_version"]))",
                     "Architecture: \(field(body["cpuType"]))",
                     "Exception: \(field(exception["type"])) / \(field(exception["signal"]))", ""]
        let images = body["usedImages"] as? [[String: Any]] ?? []
        let threads = body["threads"] as? [[String: Any]] ?? []
        // The faulting stack and binary UUIDs are sufficient for symbolication.
        if let thread = threads.first(where: { $0["triggered"] as? Bool == true }) {
            lines.append("Crashed thread:")
            for frame in (thread["frames"] as? [[String: Any]] ?? []).prefix(100) {
                let index = frame["imageIndex"] as? Int ?? -1
                let image = images.indices.contains(index) ? images[index] : [:]
                let offset = (frame["imageOffset"] as? NSNumber)?.stringValue ?? "?"
                lines.append("\(field(image["name"])) + \(offset): \(field(frame["symbol"]))")
            }
        }
        lines.append("\nMoth binary:")
        for image in images where image["CFBundleIdentifier"] as? String == "dev.getmoth.Moth" || image["name"] as? String == "Moth" {
            lines.append("\(field(image["uuid"])) (\(field(image["arch"])))")
        }
        return CrashReport(id: id, text: lines.joined(separator: "\n"))
    }

    static func latest(in directory: URL, since: Date, excluding: Set<String>) -> CrashReport? {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        let candidates = files.compactMap { url -> (URL, Date)? in
            guard url.lastPathComponent.hasPrefix("Moth-"), url.pathExtension == "ips",
                  let info = try? url.resourceValues(forKeys: keys), info.isRegularFile == true, info.isSymbolicLink != true,
                  let size = info.fileSize, size <= 8 * 1024 * 1024,
                  let date = info.contentModificationDate, date >= since else { return nil }
            return (url, date)
        }.sorted { $0.1 > $1.1 }
        for (url, _) in candidates.prefix(50) {
            if let data = try? Data(contentsOf: url), let report = parse(data), !excluding.contains(report.id) { return report }
        }
        return nil
    }
}

final class CrashReporter {
    private let directory: URL
    private let stateURL: URL
    private var acknowledged: Set<String>
    private var emailService: NSSharingService?
    private var scanning = false
    private var presenting = false

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports"),
         stateURL: URL) {
        self.directory = directory
        self.stateURL = stateURL
        acknowledged = Set((try? JSONDecoder().decode([String].self, from: Data(contentsOf: stateURL))) ?? [])
    }

    func check(automatically: Bool) {
        guard !scanning, !presenting else { return }
        scanning = true
        let directory = directory, excluded = automatically ? acknowledged : []
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let report = CrashReport.latest(in: directory, since: Date().addingTimeInterval(-7 * 86400), excluding: excluded)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scanning = false
                guard !self.presenting else { return }
                guard let report else {
                    if !automatically {
                        let alert = NSAlert()
                        alert.messageText = localized("No recent Moth crash report")
                        alert.informativeText = localized("No readable Moth crash report was found from the last seven days. macOS may take a moment to finish writing a new report.")
                        alert.runModal()
                    }
                    return
                }
                self.presenting = true
                defer { self.presenting = false }
                if automatically {
                    let alert = NSAlert()
                    alert.messageText = localized("Moth quit unexpectedly")
                    alert.informativeText = localized("A diagnostic report is available for review. Sharing it with Moth Support is optional.")
                    alert.addButton(withTitle: localized("Review Report…"))
                    alert.addButton(withTitle: localized("Not Now"))
                    alert.addButton(withTitle: localized("Don’t Ask Again for This Crash"))
                    let response = alert.runModal()
                    if response == .alertSecondButtonReturn { return }
                    if response == .alertThirdButtonReturn { self.acknowledge(report); return }
                }
                self.review(report)
            }
        }
    }

    private func acknowledge(_ report: CrashReport) {
        acknowledged.insert(report.id)
        // A bounded history avoids growing a settings file indefinitely.
        if acknowledged.count > 100 { acknowledged = [report.id] }
        do {
            try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Array(acknowledged).sorted()).write(to: stateURL, options: .atomic)
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    private func review(_ report: CrashReport) {
        let window = CrashReviewPanel(report: report)
        window.center()
        defer { window.orderOut(nil) }
        while true {
            switch NSApp.runModal(for: window) {
            case .cancel:
                return
            case .OK:
                if prepareEmail(window.reportText) {
                    acknowledge(report)
                    return
                }
            case .saveReport:
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "Moth Crash Report.txt"
                guard panel.runModal() == .OK, let url = panel.url else { continue }
                do {
                    try window.reportText.write(to: url, atomically: true, encoding: .utf8)
                    acknowledge(report)
                    return
                } catch {
                    NSAlert(error: error).runModal()
                }
            default:
                return
            }
        }
    }

    private func prepareEmail(_ text: String) -> Bool {
        guard let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: [text]) else {
            let error = NSAlert()
            error.messageText = localized("Email is unavailable")
            error.informativeText = localized("Use Save Report to save a copy, then attach it to an email to support@getmoth.dev.")
            error.runModal()
            return false
        }
        service.recipients = ["support@getmoth.dev"]
        service.subject = "Moth crash report"
        emailService = service
        service.perform(withItems: [text])
        return true
    }
}

private extension NSApplication.ModalResponse {
    static let saveReport = NSApplication.ModalResponse(rawValue: 101)
}

final class CrashReviewPanel: NSPanel {
    let comments = NSTextView(frame: NSRect(x: 0, y: 0, width: 590, height: 82))
    var reportText: String {
        let notes = comments.string.trimmingCharacters(in: .whitespacesAndNewlines)
        return notes.isEmpty ? editor.string : notes + "\n\n" + editor.string
    }

    let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 590, height: 310))

    init(report: CrashReport) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 650, height: 620),
                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        title = localized("Crash Report")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        contentMinSize = NSSize(width: 560, height: 470)
        guard let root = contentView else { return }

        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        let heading = NSTextField(labelWithString: localized("Review Crash Report"))
        heading.font = .systemFont(ofSize: 21, weight: .semibold)
        let subtitle = NSTextField(labelWithString: localized("Email drafts are addressed to support@getmoth.dev."))
        subtitle.textColor = .secondaryLabelColor
        let labels = NSStackView(views: [heading, subtitle])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 4
        let header = NSStackView(views: [icon, labels])
        header.spacing = 12
        header.alignment = .centerY

        let prompt = NSTextField(labelWithString: localized("What happened before the crash?"))
        prompt.font = .systemFont(ofSize: 13, weight: .semibold)
        let optional = NSTextField(labelWithString: localized("Optional"))
        optional.font = .systemFont(ofSize: 12)
        optional.textColor = .secondaryLabelColor
        let question = NSStackView(views: [prompt, NSView(), optional])
        question.alignment = .firstBaseline
        let notes = NSScrollView()
        notes.hasVerticalScroller = true
        notes.autohidesScrollers = true
        notes.wantsLayer = true
        notes.layer?.cornerRadius = 10
        notes.layer?.masksToBounds = true
        comments.isRichText = false
        comments.font = .systemFont(ofSize: 13)
        comments.allowsUndo = true
        comments.textContainerInset = NSSize(width: 10, height: 10)
        comments.isVerticallyResizable = true
        comments.isHorizontallyResizable = false
        comments.autoresizingMask = [.width]
        comments.textContainer?.widthTracksTextView = true
        comments.setAccessibilityLabel(localized("What happened before the crash? Optional"))
        notes.documentView = comments

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 12
        scroll.layer?.masksToBounds = true
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        editor.textContainerInset = NSSize(width: 12, height: 14)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.setAccessibilityLabel(localized("Crash report text"))
        editor.string = report.text
        scroll.documentView = editor

        let shield = NSImageView()
        shield.image = NSImage(systemSymbolName: "lock", accessibilityDescription: nil)
        shield.contentTintColor = .secondaryLabelColor
        let note = NSTextField(wrappingLabelWithString:
            localized("Diagnostics exclude terminal output, settings and machine identifiers."))
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        let privacy = NSStackView(views: [shield, note])
        privacy.alignment = .top
        privacy.spacing = 7

        let save = NSButton(title: localized("Save Report…"), target: self, action: #selector(saveReport))
        let cancel = NSButton(title: localized("Cancel"), target: self, action: #selector(cancelOperation(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let draft = NSButton(title: localized("Prepare Email…"), target: self, action: #selector(draftEmail))
        draft.image = NSImage(systemSymbolName: "envelope", accessibilityDescription: nil)
        draft.imagePosition = .imageLeading
        draft.keyEquivalent = "\r"
        draft.keyEquivalentModifierMask = .command
        let actions = NSStackView(views: [save, NSView(), cancel, draft])
        actions.spacing = 10
        for view in [header, question, notes, scroll, privacy, actions] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24).isActive = true
            view.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24).isActive = true
        }
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 54),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            question.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 18),
            notes.topAnchor.constraint(equalTo: question.bottomAnchor, constant: 7),
            notes.heightAnchor.constraint(equalToConstant: 82),
            scroll.topAnchor.constraint(equalTo: notes.bottomAnchor, constant: 14),
            privacy.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 14),
            actions.topAnchor.constraint(equalTo: privacy.bottomAnchor, constant: 18),
            actions.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20)
        ])
        initialFirstResponder = comments
    }

    override func cancelOperation(_ sender: Any?) { NSApp.stopModal(withCode: .cancel) }
    override func performClose(_ sender: Any?) { cancelOperation(sender) }
    @objc private func saveReport() { NSApp.stopModal(withCode: .saveReport) }
    @objc private func draftEmail() { NSApp.stopModal(withCode: .OK) }
}
