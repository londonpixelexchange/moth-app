// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit
import ImageIO
import UserNotifications

struct TerminalNotice {
    var id = ""
    var title = ""
    var body = ""
    var focus = true
    var report = false
    var reportClose = false
    var close = false
    var occasion = "always"
    var sound = false

    var buttons: [String] = []
    var icon: Data?
    var symbol: String?

    func metadata(pane: UUID) -> [String:Any] {
        ["pane":pane.uuidString, "id":id, "focus":focus, "report":report,
         "reportClose":reportClose, "buttonCount":buttons.count]
    }

    func response(closed: Bool, button: Int? = nil) -> String? {
        guard closed ? reportClose : report else { return nil }
        if let button, closed || !(1...4).contains(button) { return nil }
        return "\u{1b}]99;i=" + (id.isEmpty ? "0" : id) + (closed ? ":p=close" : "") + ";" + (button.map(String.init) ?? "") + "\u{1b}\\"
    }
}

/// Native OSC 99 and 777 notifications. Permission is requested only after the user opts in.
final class TerminalNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = TerminalNotifications()
    weak var application: App?
    private var lastDelivery: [UUID:TimeInterval] = [:]
    private var pending = [String:UUID]()
    private var categories = [(labels:[String],category:UNNotificationCategory)]()

    func category(for labels: [String]) -> UNNotificationCategory {
        if let index = categories.firstIndex(where:{ $0.labels == labels }) {
            let existing = categories.remove(at:index)
            categories.append(existing)
            return existing.category
        }
        let actions = labels.enumerated().map { index,label in
            UNNotificationAction(identifier:"terminal.button.\(index+1)",title:label,options:[])
        }
        let category = UNNotificationCategory(identifier:labels.isEmpty ? "terminal" : UUID().uuidString,
            actions:actions,intentIdentifiers:[],options:[.customDismissAction])
        if categories.count >= 64 { categories.removeFirst() }
        categories.append((labels,category))
        return category
    }

    static func buttonIndex(_ identifier: String, count: Int) -> Int? {
        guard (1...4).contains(count) else { return nil }
        return (1...count).first { identifier == "terminal.button.\($0)" }
    }

    func deliver(_ notice: TerminalNotice,pane: UUID,application: App) {
        guard !CommandLine.arguments.contains("--self-test") else { return }
        let center = UNUserNotificationCenter.current()
        let identifier = pane.uuidString + "." + (notice.id.isEmpty ? UUID().uuidString : notice.id)
        if notice.close {
            pending[identifier] = nil
            center.removePendingNotificationRequests(withIdentifiers:[identifier])
            center.removeDeliveredNotifications(withIdentifiers:[identifier])
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - (lastDelivery[pane] ?? -.infinity) >= 1 else { return }
        lastDelivery = lastDelivery.filter { now - $0.value < 60 }; lastDelivery[pane] = now
        self.application = application
        center.delegate = self
        let content = UNMutableNotificationContent()
        content.title = String(notice.title.prefix(256)); content.body = String(notice.body.prefix(4096))
        if notice.sound { content.sound = .default }
        content.userInfo = notice.metadata(pane:pane)
        let token = UUID()
        pending[identifier] = token
        center.requestAuthorization(options:[.alert,.sound]) { [weak self] allowed,_ in
            DispatchQueue.main.async {
                guard let self, self.pending[identifier] == token else { return }
                self.pending[identifier] = nil
                guard allowed, let (_,_,source) = application.owner(ofPane:pane),
                      source.terminal.allowsDesktopNotifications else { return }
                content.categoryIdentifier = self.category(for:notice.buttons).identifier
                center.setNotificationCategories(Set(self.categories.map { $0.category }))
                let attachment = NoticeImage.attach(notice,to:content)
                center.add(UNNotificationRequest(identifier:identifier,content:content,trigger:nil)) { _ in
                    if let attachment { try? FileManager.default.removeItem(at:attachment) }
                }
            }
        }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,didReceive response: UNNotificationResponse,withCompletionHandler completion: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            defer { completion() }
            guard let self, let app = self.application else { return }
            self.handle(response.actionIdentifier,info:response.notification.request.content.userInfo,in:app)
        }
    }

    func handle(_ action: String, info: [AnyHashable:Any], in app: App) {
        guard let id = info["pane"] as? String, let paneID = UUID(uuidString:id),
              let (_,_,pane) = app.owner(ofPane:paneID), pane.terminal.allowsDesktopNotifications,
              !pane.terminal.readOnly, !pane.terminal.replayingSession, !pane.terminal.sessionEnded else { return }
        let closed = action == UNNotificationDismissActionIdentifier
        let button = Self.buttonIndex(action,count:info["buttonCount"] as? Int ?? 0)
        guard closed || button != nil || action == UNNotificationDefaultActionIdentifier else { return }
        let notice = TerminalNotice(id:info["id"] as? String ?? "",focus:info["focus"] as? Bool ?? true,
                                    report:info["report"] as? Bool ?? false,reportClose:info["reportClose"] as? Bool ?? false)
        if !closed && notice.focus { focus(paneID, in:app) }
        if let reply = notice.response(closed:closed,button:button) { pane.terminal.getTerminal().sendResponse(text:reply) }
    }
    func focus(_ paneID: UUID, in app: App) {
        guard let (window, workspace, pane) = app.owner(ofPane:paneID),
              let index = window.workspaces.firstIndex(where: { $0 === workspace }) else { return }
        window.selectTab(at:index)
        if workspace.active !== pane { workspace.focusPane(pane) }
        window.presentAndFocus()
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,willPresent notification: UNNotification,withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) { completion([.banner,.list]) }
}

/// One pane owns both its unfinished messages and its icon cache.
struct NoticeDecoder {
    private static let symbols = [
        "error":"xmark.octagon.fill", "warning":"exclamationmark.triangle.fill",
        "warn":"exclamationmark.triangle.fill", "info":"info.circle.fill",
        "question":"questionmark.circle.fill", "help":"questionmark.circle.fill",
        "file-manager":"folder.fill", "system-monitor":"waveform.path.ecg", "text-editor":"doc.text.fill"
    ]
    private static let limits = ["title":4096, "body":16384, "buttons":2048, "icon":1_048_576]

    // A sender can split the bytes before encoding or split the Base64 stream.
    // Decode complete quartets only, and wait for the last chunk to decode UTF-8.
    private struct Payload {
        var data = Data()
        var tail = Data()
        mutating func append(_ bytes: ArraySlice<UInt8>, encoded: Bool, limit: Int) -> Bool {
            if encoded {
                guard bytes.count <= 4096 else { return false }
                tail.append(contentsOf:bytes)
                let count = tail.count - tail.count % 4
                if count > 0 {
                    guard let chunk = Data(base64Encoded:tail.prefix(count)) else { return false }
                    data.append(chunk)
                    tail = Data(tail.dropFirst(count))
                }
            } else {
                guard bytes.count <= 2048, tail.isEmpty else { return false }
                data.append(contentsOf:bytes)
            }
            return data.count <= limit
        }
    }

    private struct Partial {
        var notice: TerminalNotice
        var fields = [String:Payload]()
        var cacheKey: String?
        func string(_ key: String) -> String? {
            guard let field = fields[key] else { return "" }
            guard field.tail.isEmpty else { return nil }
            return String(data:field.data,encoding:.utf8)
        }
    }
    private var pending = [String:Partial]()
    private var icons = [(id:String,data:Data)]()

    private func validID(_ value: String) -> Bool {
        value.count <= 128 && value.allSatisfy { $0.isLetter || $0.isNumber || "-_.+".contains($0) }
    }

    mutating func receive(_ bytes: ArraySlice<UInt8>, reply: (String)->Void) -> TerminalNotice? {
        guard let separator = bytes.firstIndex(of:59), separator - bytes.startIndex <= 2048,
              let metadata = String(bytes:bytes[..<separator],encoding:.ascii) else { return nil }
        var keys = [String:String]()
        var symbol: String?
        for item in metadata.split(separator:":") {
            let pair = item.split(separator:"=",maxSplits:1,omittingEmptySubsequences:false)
            guard pair.count == 2, pair[0].count == 1 else { return nil }
            keys[String(pair[0])] = String(pair[1])
            if pair[0] == "n", symbol == nil, let data = Data(base64Encoded:String(pair[1])) {
                symbol = Self.symbols[String(decoding:data,as:UTF8.self)]
            }
        }
        let id = keys["i"] ?? "", kind = keys["p"] ?? "title"
        guard validID(id) else { return nil }
        if kind == "?" {
            let capabilities = "a=focus,report:c=1:o=always,unfocused,invisible:p=title,body,close,icon,buttons:s=system,silent"
            reply("\u{1b}]99;i=" + id + ":p=?;" + capabilities + "\u{1b}\\")
            return nil
        }
        if kind == "close" {
            pending[id] = nil
            return id.isEmpty ? nil : TerminalNotice(id:id,close:true)
        }
        guard let limit = Self.limits[kind] else { return nil }
        var partial = pending.removeValue(forKey:id) ?? Partial(notice:TerminalNotice(id:id))
        let encoded = keys["e"] == "1"
        guard (kind != "icon" || encoded),
              partial.fields[kind,default:Payload()].append(bytes[(separator+1)...],encoded:encoded,limit:limit) else { return nil }
        if let key = keys["g"], !key.isEmpty, validID(key) { partial.cacheKey = key }
        if partial.notice.symbol == nil { partial.notice.symbol = symbol }
        if let actions = keys["a"] {
            for action in actions.split(separator:",") {
                switch action {
                case "focus", "-focus": partial.notice.focus = action == "focus"
                case "report", "-report": partial.notice.report = action == "report"
                default: break
                }
            }
        }
        if let close = keys["c"] { partial.notice.reportClose = close == "1" }
        if let occasion = keys["o"] { partial.notice.occasion = occasion }
        if let sound = keys["s"], let data = Data(base64Encoded:sound) {
            partial.notice.sound = String(decoding:data,as:UTF8.self) == "system"
        }
        if keys["d"] == "0" {
            if pending.count < 16 { pending[id] = partial }
            return nil
        }
        guard let title = partial.string("title"), let body = partial.string("body") else { return nil }
        var notice = partial.notice
        notice.title = title
        notice.body = body
        if let labels = partial.string("buttons"), !labels.isEmpty {
            // Preserve original indices. Never renumber a later button past an empty label.
            for label in labels.split(separator:"\u{2028}",omittingEmptySubsequences:false).prefix(4) {
                let clean = label.trimmingCharacters(in:.whitespacesAndNewlines)
                guard !clean.isEmpty, clean.rangeOfCharacter(from:.controlCharacters) == nil else { break }
                notice.buttons.append(String(clean.prefix(80)))
            }
        }
        if let payload = partial.fields["icon"] {
            if payload.tail.isEmpty, NoticeImage.source(payload.data) != nil { notice.icon = payload.data }
        } else if let key = partial.cacheKey, let index = icons.firstIndex(where:{ $0.id == key }) {
            notice.icon = icons[index].data
        }
        if let key = partial.cacheKey, let data = notice.icon {
            icons.removeAll { $0.id == key }
            icons.append((key,data))
            while icons.count > 32 || icons.reduce(0,{ $0 + $1.data.count }) > 4_194_304 { icons.removeFirst() }
        }
        return notice
    }
}

enum NoticeImage {
    static func source(_ data: Data) -> CGImageSource? {
        guard data.count <= 1_048_576,
              let source = CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?, ["public.png","public.jpeg","com.compuserve.gif"].contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...2048).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...2048).contains(height)
        else { return nil }
        return source
    }

    static func png(_ notice: TerminalNotice) -> Data? {
        if let symbol = notice.symbol, let image = NSImage(systemSymbolName:symbol,accessibilityDescription:nil)?
            .withSymbolConfiguration(.init(pointSize:96,weight:.medium).applying(.init(paletteColors:[.systemBlue]))),
           let cg = image.cgImage(forProposedRect:nil,context:nil,hints:nil) {
            return NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:])
        }
        guard let data = notice.icon, let source = source(data),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:256
              ] as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage:thumbnail).representation(using:.png,properties:[:])
    }

    // The notification service takes ownership of the attachment asynchronously.
    static func attach(_ notice: TerminalNotice, to content: UNMutableNotificationContent) -> URL? {
        guard let data = png(notice) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        do { try data.write(to:url,options:.withoutOverwriting) }
        catch { return nil }
        do {
            content.attachments = [try UNNotificationAttachment(identifier:"icon",url:url)]
            // In a one-line banner macOS can draw the thumbnail below the rounded edge.
            // Give the attachment a two-line layout without inventing a message.
            if content.body.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
               !content.title.isEmpty {
                content.body = content.title
                content.title = localized("Notification")
            }
            return url
        } catch {
            try? FileManager.default.removeItem(at:url)
            return nil
        }
    }
}
