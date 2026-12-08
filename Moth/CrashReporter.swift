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
                        alert.messageText = "No recent Moth crash report"
                        alert.informativeText = "No readable Moth crash report was found from the last seven days. macOS may take a moment to finish writing a new report."
                        alert.runModal()
                    }
                    return
                }
                self.presenting = true
                defer { self.presenting = false }
                if automatically {
                    let alert = NSAlert()
                    alert.messageText = "Moth quit unexpectedly"
                    alert.informativeText = "You can review a diagnostic report and prepare an email to support@getmoth.dev. Nothing is sent automatically."
                    alert.addButton(withTitle: "Review Report…")
                    alert.addButton(withTitle: "Not Now")
                    alert.addButton(withTitle: "Don’t Ask Again for This Crash")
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
        let alert = NSAlert()
        alert.messageText = "Review Crash Report"
        alert.informativeText = "This report contains app and system versions, the crashed stack and the Moth binary identifier. Terminal output, settings and machine identifiers are omitted. Review or edit the text before preparing an email to support@getmoth.dev; you send it yourself."
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 320))
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: scroll.bounds)
        text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        text.string = report.text
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        scroll.documentView = text
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Prepare Email…")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Save Report…")
        let response = alert.runModal()
        if response == .alertThirdButtonReturn {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Moth Crash Report.txt"
            if panel.runModal() == .OK, let url = panel.url {
                do { try text.string.write(to: url, atomically: true, encoding: .utf8); acknowledge(report) }
                catch { NSAlert(error: error).runModal() }
            }
        } else if response == .alertFirstButtonReturn {
            guard let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: [text.string]) else {
                let error = NSAlert()
                error.messageText = "Email is unavailable"
                error.informativeText = "Use Save Report to save a copy, then attach it to an email to support@getmoth.dev."
                error.runModal()
                return
            }
            service.recipients = ["support@getmoth.dev"]
            service.subject = "Moth crash report"
            emailService = service
            service.perform(withItems: [text.string])
            // Preparing a draft does not confirm that an email was sent.
            acknowledge(report)
        }
    }
}
