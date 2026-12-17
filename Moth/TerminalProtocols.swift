// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import UniformTypeIdentifiers

private func encoded(_ value: String) -> String { Data(value.utf8).base64EncodedString() }

private func decoded(_ value: String, padded: Bool = true) -> Data? {
    var input = value
    if !padded { input += String(repeating:"=", count:(4-input.utf8.count%4)%4) }
    guard let data = Data(base64Encoded:input), data.base64EncodedString() == input else { return nil }
    return data
}

private func fields(_ text: Substring) -> [String:String] {
    var result: [String:String] = [:]
    for pair in text.split(separator:":") {
        guard let i = pair.firstIndex(of:"=") else { continue }
        result[String(pair[..<i])] = String(pair[pair.index(after:i)...])
    }
    return result
}

private let token = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.+-".utf8)

struct ProgramStatus {
    private struct Record {
        let id, state, app, title, message, kind, progress: String
    }
    private var records: [Record] = []
    static let capabilities = "?:states=idle,working,done,blocked,error:kinds=permission,question,auth"

    mutating func prompt() { records.removeAll { ["working","blocked"].contains($0.state) } }

    mutating func receive(_ text: String) {
        // Reserve the OSC introducer, selector, separator and two-byte ST.
        guard text.utf8.count <= 4096-9 else { return }
        var values: [String:String] = [:]
        for pair in text.split(separator:":") {
            guard let i = pair.firstIndex(of:"=") else { continue }
            let key = pair[..<i], value = pair[pair.index(after:i)...]
            guard key.utf8.count <= 16 else { return }
            switch key {
            case "id":
                let parts = value.split(separator:"/",omittingEmptySubsequences:false)
                guard value.utf8.count <= 128, parts.count <= 8,
                      parts.allSatisfy({ (1...32).contains($0.utf8.count) && $0.utf8.allSatisfy(token.contains) }) else { return }
            case "app" where value.utf8.count > 32, "msg" where value.utf8.count > 2732,
                 "title" where value.utf8.count > 256: return
            default: break
            }
            if value.utf8.allSatisfy({ token.contains($0) || [44,47,61].contains($0) }) {
                values[String(key)] = String(value)
            }
        }
        guard let state = values["state"], ["working","blocked","idle","done","error","clear"].contains(state) else { return }
        let id = values["id"] ?? ""
        func label(_ key: String, limit: Int) -> String? {
            guard let raw = values[key] else { return "" }
            guard raw.utf8.count <= (limit+2)/3*4, let bytes = decoded(raw,padded:false), bytes.count <= limit,
                  let string = String(data:bytes,encoding:.utf8),
                  !string.unicodeScalars.contains(where:{ CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) else { return nil }
            return string
        }
        guard let title = label("title",limit:192), let message = label("msg",limit:2048) else { return }
        records.removeAll { $0.id == id || (state == "clear" && (id.isEmpty || $0.id.hasPrefix(id+"/"))) }
        guard state != "clear" else { return }
        let app = values["app"] ?? "", kind = values["kind"] ?? ""
        var progress = ""
        if ["working","blocked"].contains(state), let raw = values["progress"], raw.allSatisfy(\.isNumber),
           let n = Int(raw), n <= 100 { progress = "\(n)%" }
        records.append(Record(id:id,state:state,
            app:app.utf8.allSatisfy(token.contains) ? app : "",
            title:title,message:message,
            kind:state == "blocked" && ["permission","question","auth"].contains(kind) ? kind : "",progress:progress))
        if records.count > 64 { records.removeFirst() }
    }

    var summary: String? {
        let icons = ["blocked":"?","error":"✗","working":"◷","done":"✓","idle":"○"]
        for state in ["blocked","error","working","done","idle"] {
            guard let r = records.last(where: { $0.state == state }) else { continue }
            let parent = records.filter { !$0.app.isEmpty && ($0.id.isEmpty || r.id.hasPrefix($0.id+"/")) }
                .max { $0.id.count < $1.id.count }
            let app = r.app.isEmpty ? parent?.app ?? "" : r.app
            let detail = [app,r.title,r.message].filter { !$0.isEmpty }.joined(separator:" · ")
            let reason: String
            switch r.kind {
            case "permission": reason = localized("Permission required")
            case "question": reason = localized("Question")
            case "auth": reason = localized("Authentication required")
            default: reason = ""
            }
            return [icons[state]!,reason,r.progress,String((detail.isEmpty ? r.id : detail).prefix(80))]
                .filter { !$0.isEmpty }.joined(separator:" ")
        }
        return nil
    }
}

// Keep native file references distinct from arbitrary bytes supplied by a program.
private enum TransferTypes {
    static let limit = 64 * 1024 * 1024
    static let known: [String:NSPasteboard.PasteboardType] = [
        "text/plain":.string, "text/html":.html, "text/rtf":.rtf,
        "image/png":.png, "image/tiff":.tiff, "text/uri-list":.fileURL
    ]
    // AppKit requires a UTI. Encode arbitrary MIME names reversibly without
    // granting native URL semantics to bytes supplied by a terminal program.
    private static let prefix = "dev.getmoth.mime."
    private static func opaque(_ mime: String) -> NSPasteboard.PasteboardType {
        .init(prefix + mime.utf8.map { String(format:"%02x",$0) }.joined())
    }
    private static func original(_ type: String) -> String? {
        guard type.hasPrefix(prefix), type.utf8.count <= prefix.utf8.count + 510 else { return nil }
        let hex = Array(type.dropFirst(prefix.count).utf8)
        guard hex.count.isMultiple(of:2) else { return nil }
        var bytes: [UInt8] = []
        for i in stride(from:0,to:hex.count,by:2) {
            guard let byte = UInt8(String(decoding:hex[i...i+1],as:UTF8.self),radix:16) else { return nil }
            bytes.append(byte)
        }
        let name = String(decoding:bytes,as:UTF8.self)
        return valid(name) ? name : nil
    }
    static func type(_ mime: String) -> NSPasteboard.PasteboardType {
        if mime == "text/uri-list" || mime == "application/octet-stream" { return opaque(mime) }
        if let type = known[mime] { return type }
        if let uti = UTType(mimeType:mime), !uti.isDynamic, uti.conforms(to:.data),
           !uti.conforms(to:.url), uti.preferredMIMEType == mime { return .init(uti.identifier) }
        return opaque(mime)
    }
    static func available(_ board: NSPasteboard) -> [String:NSPasteboard.PasteboardType] {
        var result: [String:NSPasteboard.PasteboardType] = [:]
        for type in board.types ?? [] {
            if let name = known.first(where:{ $0.value == type })?.key { result[name] = type }
            else if let name = original(type.rawValue) { result[name] = type }
            else if valid(type.rawValue) { result[type.rawValue] = type }
            else if let mime = UTType(type.rawValue)?.preferredMIMEType, valid(mime), known[mime] == nil { result[mime] = type }
        }
        return result
    }
    static func valid(_ mime: String) -> Bool {
        let parts = mime.split(separator:"/",omittingEmptySubsequences:false)
        return mime.utf8.count <= 255 && parts.count == 2 && parts.allSatisfy {
            !$0.isEmpty && $0.utf8.allSatisfy { token.contains($0) || [33,35,36,37,38,39,94,96,124,126].contains($0) }
        }
    }
    static func data(_ board: NSPasteboard, _ type: NSPasteboard.PasteboardType) -> Data? {
        if type == .fileURL {
            let urls = ShellView.fileURLs(from:board)
            return Data(urls.map { $0.absoluteString+"\r\n" }.joined().utf8)
        }
        if type == .string { return board.string(forType:type).map { Data($0.utf8) } }
        return board.data(forType:type)
    }
}

private final class ClipboardWrite {
    let suffix: String
    var chunks: [String:String] = [:]
    var aliases: [String:String] = [:]
    var size = 0
    init(_ suffix: String) { self.suffix = suffix }

    func finish(_ board: NSPasteboard) -> String {
        var contents: [String:Data] = [:]
        var remaining = TransferTypes.limit
        for (mime,raw) in chunks {
            guard let bytes = decoded(raw) else { return "EINVAL" }
            remaining -= bytes.count
            guard remaining >= 0 else { return "EFBIG" }
            contents[mime] = bytes
        }
        for (alias,target) in aliases {
            guard let bytes = contents[target], chunks[alias] == nil else { return "EINVAL" }
            remaining -= bytes.count
            guard remaining >= 0 else { return "EFBIG" }
            contents[alias] = bytes
        }
        let item = NSPasteboardItem()
        for (mime,data) in contents {
            guard item.setData(data,forType:TransferTypes.type(mime)) else { return "EIO" }
        }
        board.clearContents()
        return contents.isEmpty || board.writeObjects([item]) ? "DONE" : "EIO"
    }
}

final class TerminalProtocols: NSObject, NSDraggingSource {
    private weak var view: ShellView?
    private var status = ProgramStatus()
    private var write: ClipboardWrite?
    private var pasteGrant: (password:String, change:Int, deadline:TimeInterval)?
    private var generation = 0
    private var titleUpdateScheduled = false
    var pasteboard: NSPasteboard = .general
    var summary: String? { status.summary }

    func install(_ view: ShellView) {
        self.view = view
        let terminal = view.getTerminal()
        terminal.supportsPasteEvents = true
        terminal.pasteEventsDisabled = { [weak self] in self?.pasteGrant = nil }
        terminal.hostReset = { [weak self] in self?.reset() }
        terminal.promptStarted = { [weak self] in self?.reset(prompt:true) }
        for code in [72,5522,7501] {
            terminal.registerOscHandler(code:code) { [weak self] bytes in
                self?.receive(code,bytes)
            }
        }
    }

    func reset(prompt: Bool = false) {
        generation &+= 1
        write = nil
        pasteGrant = nil
        disableDrops()
        offerID = nil
        activeDrag = nil
        cancelOffer()
        let old = summary
        if prompt { status.prompt() } else { status = ProgramStatus() }
        if old != summary { refreshTitle() }
    }

    private func refreshTitle() {
        guard !titleUpdateScheduled, view?.replayingSession == false else { return }
        titleUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.titleUpdateScheduled = false
            guard let view = self.view, !view.replayingSession else { return }
            (view.superview as? Pane)?.changed?()
        }
    }

    private func send(_ code: Int, _ body: String) {
        guard let view, !view.replayingSession, !view.sessionEnded else { return }
        view.getTerminal().sendResponse(text:"\u{1b}]\(code);\(body)\u{1b}\\")
    }

    private func receive(_ code: Int, _ bytes: ArraySlice<UInt8>) {
        guard let view, !view.replayingSession, !view.sessionEnded, !view.suppressSessionReplies else { return }
        guard bytes.count <= (code == 7501 ? 4096 : 16384), let text = String(bytes:bytes,encoding:.utf8) else {
            if code == 5522 { finishWrite("EINVAL") }
            if code == 72 { pending = nil }
            return
        }
        if code == 7501 {
            if text == "?" { send(code,ProgramStatus.capabilities); return }
            let old = summary
            status.receive(text)
            if old != summary { refreshTitle() }
            return
        }
        let pieces = text.split(separator:";",maxSplits:1,omittingEmptySubsequences:false)
        let meta = fields(pieces[0]), data = pieces.count > 1 ? String(pieces[1]) : ""
        if code == 5522 { clipboard(meta,data) }
        else if !meta.isEmpty || pending != nil { drag(meta,data) }
    }

    private func finishWrite(_ response: String) {
        guard let current = write else { return }
        write = nil
        send(5522,"type=write:status="+response+current.suffix)
    }

    private func clipboard(_ meta: [String:String], _ data: String) {
        guard let view, meta["status"] == nil else { return }
        guard !view.readOnly else { write = nil; pasteGrant = nil; return }
        let id = String(decoding:(meta["id"] ?? "").utf8.filter(token.contains),as:UTF8.self)
        guard id.utf8.count <= 256 else { finishWrite("EINVAL"); return }
        let suffix = id.isEmpty ? "" : ":id="+id
        let unavailable = meta["loc"] == "primary"
        let validName = ["name","pw"].allSatisfy { key in
            guard let raw = meta[key] else { return true }
            return decoded(raw).flatMap { String(data:$0,encoding:.utf8) } != nil
        }
        switch meta["type"] {
        case "read":
            guard validName, let bytes = decoded(data.isEmpty ? meta["mime"] ?? "" : data),
                  let list = String(data:bytes,encoding:.utf8), !list.isEmpty else { return }
            if unavailable { send(5522,"type=read:status=ENOSYS"+suffix); return }
            if list == "." { read(["."],suffix); return }
            let names = list.split(separator:" ").map(String.init)
            guard !names.isEmpty, names.count <= 128, names.allSatisfy(TransferTypes.valid) else { return }
            if let grant = pasteGrant, meta["pw"] == grant.password,
               meta["name"] == encoded("Paste event"), grant.deadline >= ProcessInfo.processInfo.systemUptime,
               grant.change == pasteboard.changeCount {
                pasteGrant = nil
                read(names,suffix)
            } else { requestRead(names,suffix) }
        case "write":
            write = ClipboardWrite(suffix)
            if unavailable { finishWrite("ENOSYS") }
            else if !view.advanced.allowRemoteClipboard { finishWrite("EPERM") }
            else if !validName || !data.isEmpty { finishWrite("EINVAL") }
        case "wdata","walias":
            guard let write else { return }
            guard suffix.isEmpty || suffix == write.suffix else { finishWrite("EINVAL"); return }
            guard view.advanced.allowRemoteClipboard else { finishWrite("EPERM"); return }
            if meta["type"] == "wdata", meta["mime"] == nil, data.isEmpty {
                finishWrite(write.finish(pasteboard))
                return
            }
            guard let bytes = decoded(meta["mime"] ?? ""), let mime = String(data:bytes,encoding:.utf8),
                  TransferTypes.valid(mime) else { finishWrite("EINVAL"); return }
            write.size += data.utf8.count
            guard write.size <= (TransferTypes.limit+2)/3*4+512, write.chunks.count+write.aliases.count <= 128 else {
                finishWrite("EFBIG"); return
            }
            if meta["type"] == "walias" {
                guard let bytes = decoded(data), let list = String(data:bytes,encoding:.utf8), !list.isEmpty else {
                    finishWrite("EINVAL"); return
                }
                for alias in list.split(separator:" ").map(String.init) {
                    guard TransferTypes.valid(alias), write.aliases.count < 128 else { finishWrite("EINVAL"); return }
                    write.aliases[alias] = mime
                }
            } else {
                guard data.utf8.count <= 5464 else { finishWrite("EINVAL"); return }
                write.chunks[mime,default:""].append(data)
            }
        default: finishWrite("EINVAL")
        }
    }

    private func requestRead(_ names: [String], _ suffix: String) {
        guard let view, let window = view.window, window.isKeyWindow, window.firstResponder === view,
              !view.isHiddenOrHasHiddenAncestor, !view.readOnly else {
            send(5522,"type=read:status=EPERM"+suffix); return
        }
        guard window.attachedSheet == nil else { send(5522,"type=read:status=EBUSY"+suffix); return }
        let formats = names.joined(separator:", ")
        guard formats.utf8.count <= 512 else { send(5522,"type=read:status=EINVAL"+suffix); return }
        let alert = NSAlert()
        alert.messageText = localized("Clipboard")+" → "+localized("Shell")+" (OSC 5522)"
        alert.informativeText = formats
        alert.addButton(withTitle:localized("Cancel"))
        alert.addButton(withTitle:localized("Paste"))
        let current = generation, change = pasteboard.changeCount
        alert.beginSheetModal(for:window) { [weak self,weak window] response in
            guard let self, self.generation == current else { return }
            guard response == .alertSecondButtonReturn, let view = self.view, view.window === window,
                  !view.isHiddenOrHasHiddenAncestor, !view.readOnly, !view.replayingSession,
                  change == self.pasteboard.changeCount else {
                self.send(5522,"type=read:status=EPERM"+suffix); return
            }
            self.read(names,suffix)
        }
    }

    func paste() {
        guard let view, view.getTerminal().pasteEvents, !view.replayingSession, !view.readOnly, !view.sessionEnded else { return }
        let password = encoded(UUID().uuidString)
        pasteGrant = (password,pasteboard.changeCount,ProcessInfo.processInfo.systemUptime+30)
        read(["."],":pw="+password)
    }

    private func read(_ names: [String], _ suffix: String) {
        let types = TransferTypes.available(pasteboard)
        send(5522,"type=read:status=OK"+suffix)
        var seen = Set<String>(), remaining = TransferTypes.limit
        for name in names where seen.insert(name).inserted {
            let bytes: Data
            if name == "." { bytes = Data(types.keys.sorted().joined(separator:" ").utf8) }
            else if let type = types[name], let data = TransferTypes.data(pasteboard,type) { bytes = data }
            else { continue }
            guard bytes.count <= remaining else { continue }
            remaining -= bytes.count
            let header = "type=read:status=DATA:mime="+encoded(name)+suffix+";"
            for start in stride(from:0,to:max(1,bytes.count),by:4096) {
                send(5522,header+bytes[start..<min(bytes.count,start+4096)].base64EncodedString())
            }
        }
        send(5522,"type=read:status=DONE"+suffix)
    }

    // A hover exposes formats and coordinates only. Capture bytes synchronously
    // during performDragOperation, while the drag pasteboard is still valid.
    private var dropID: String?
    private var hovering = false
    private var accepted = false
    private var offered: [String] = []
    private var dropped: [Data?]?
    private var pending: ([String:String],String)?
    var acceptsDrops: Bool { dropID != nil }

    private func disableDrops() {
        if dropID != nil {
            view?.unregisterDraggedTypes()
            view?.registerForDraggedTypes([.fileURL,.mothTab,.mothPane])
        }
        dropID = nil
        pending = nil
        clearDrop()
    }

    private func clearDrop() {
        hovering = false
        accepted = false
        offered = []
        dropped = nil
    }

    private func drag(_ metadata: [String:String], _ payload: String) {
        guard payload.utf8.count <= 4096 else { pending = nil; return }
        if metadata["i"] != nil && metadata["i"].flatMap(UInt32.init) == nil { return }
        let id = metadata["i"].flatMap(UInt32.init).map { ":i=\($0)" } ?? ""
        if metadata["t"] == "q" { send(72,"t=q"+id+";"); return }
        var meta = metadata, data = payload
        if let first = pending?.0 {
            guard metadata["i"] == nil || metadata["i"] == first["i"],
                  metadata["t"] == nil || metadata["t"] == first["t"] else {
                pending = nil
                return
            }
            meta = first
            pending?.1.append(payload)
            let maximum = first["t"] == "p" ? (TransferTypes.limit+2)/3*4 : 16384
            if (pending?.1.utf8.count ?? 0) > maximum {
                pending = nil
                offerError("EFBIG")
                return
            }
            if metadata["m"] == "1" { return }
            data = pending?.1 ?? ""
            pending = nil
        } else if metadata["m"] == "1" {
            if metadata["t"] == "p", offerEvent == nil { offerError("EPERM"); return }
            pending = (meta,data)
            return
        }
        let route = meta["i"].flatMap(UInt32.init).map { ":i=\($0)" } ?? ""
        if let dropID, !route.isEmpty, route != dropID, ["m","r","A"].contains(meta["t"]) {
            if meta["t"] == "r" { send(72,"t=R"+route+";EPERM") }
            return
        }
        switch meta["t"] ?? "a" {
        case "a":
            disableDrops()
            guard data.utf8.count <= 16384 else { return }
            dropID = route
            var types = Array(TransferTypes.known.values)
            if meta["x"] != "1" {
                types += data.split(separator:" ").prefix(128).map(String.init).filter(TransferTypes.valid).map(TransferTypes.type)
            }
            view?.registerForDraggedTypes(types+[.mothTab,.mothPane])
        case "A": disableDrops()
        case "m":
            guard hovering else { return }
            let requested = data.split(separator:" ").map(String.init)
            accepted = meta["o"] == "1" && (requested.isEmpty || requested.contains(where:offered.contains))
        case "r":
            if meta["x"] == nil && meta["Y"] == nil { clearDrop(); return }
            let index = meta["x"].flatMap(Int32.init).map(Int.init) ?? 0
            let suffix = ":x=\(index)"+(dropID ?? route)
            guard let dropped else { send(72,"t=R"+suffix+";EPERM"); return }
            guard meta["y"] == nil, meta["Y"] == nil else {
                send(72,"t=R"+suffix+";ENOSYS"); clearDrop(); return
            }
            guard index > 0, index <= dropped.count, let bytes = dropped[index-1] else {
                send(72,"t=R"+suffix+";EINVAL"); clearDrop(); return
            }
            for start in stride(from:0,to:bytes.count,by:3072) {
                send(72,"t=r"+suffix+":m=1;"+bytes[start..<min(start+3072,bytes.count)].base64EncodedString())
            }
            send(72,"t=r"+suffix+":m=0;")
        default: handleOffer(meta,data,route)
        }
    }

    private func location(_ point: NSPoint) -> String {
        guard let view else { return "" }
        let local = view.convert(point,from:nil)
        let x = max(0,local.x), y = max(0,view.bounds.height-local.y)
        let cell = view.terminalCellSize, scale = view.window?.backingScaleFactor ?? 1
        let col = min(view.getTerminal().cols-1,Int(x/max(1,cell.width)))
        let row = min(view.getTerminal().rows-1,Int(y/max(1,cell.height)))
        return ":x=\(col):y=\(row):X=\(Int(x*scale)):Y=\(Int(y*scale))"
    }

    func hover(_ board: NSPasteboard, at point: NSPoint, copy: Bool) -> NSDragOperation {
        guard let dropID, view?.readOnly == false, view?.replayingSession == false else { return [] }
        let names = TransferTypes.available(board).keys.sorted()
        guard names.count <= 128, names.joined(separator:" ").utf8.count <= 4096 else { exit(); return [] }
        if !hovering { clearDrop(); hovering = true }
        let changed = offered != names
        if changed { accepted = false; offered = names }
        let list = changed ? names.joined(separator:" ") : ""
        send(72,"t=m"+dropID+location(point)+(copy ? ":o=1;" : ":o=0;")+list)
        return accepted && copy && !names.isEmpty ? .copy : []
    }

    func exit() {
        if hovering, let dropID {
            send(72,"t=m"+dropID+":x=-1:y=-1;")
            clearDrop()
        }
    }

    func drop(_ board: NSPasteboard, at point: NSPoint) -> Bool {
        guard let dropID, hovering, accepted, view?.readOnly == false else { return false }
        let types = TransferTypes.available(board)
        guard offered == types.keys.sorted(), !offered.isEmpty else { exit(); return false }
        var remaining = TransferTypes.limit
        dropped = offered.map { name in
            guard let type = types[name], let bytes = TransferTypes.data(board,type), bytes.count <= remaining else { return nil }
            remaining -= bytes.count
            return bytes
        }
        hovering = false
        send(72,"t=M"+dropID+location(point)+":o=1;"+offered.joined(separator:" "))
        return true
    }

    private var offerID: String?
    private var gesture: NSEvent?
    private var offerEvent: NSEvent?
    private var offerTypes: [String] = []
    private var offerData: [Int:Data] = [:]
    private weak var activeDrag: NSDraggingSession?

    func mouseDown(_ event: NSEvent) {
        cancelOffer()
        guard let view, offerID != nil, !view.readOnly, !view.replayingSession, !view.sessionEnded,
              event.type == .leftMouseDown, event.window === view.window, event.clickCount == 1,
              event.modifierFlags.intersection([.command,.option,.control,.shift]).isEmpty else { return }
        gesture = event
    }

    func mouseDragged(_ event: NSEvent) {
        guard let start = gesture, let offerID, event.type == .leftMouseDragged, event.window === start.window else { return }
        let a = start.locationInWindow, b = event.locationInWindow
        guard hypot(a.x-b.x,a.y-b.y) >= 4 else { return }
        gesture = nil
        offerEvent = event
        send(72,"t=o"+offerID+location(a))
    }

    func cancelOffer() {
        if pending?.0["t"] == "p" { pending = nil }
        gesture = nil
        offerEvent = nil
        offerTypes = []
        offerData = [:]
    }

    private func offerError(_ error: String) {
        send(72,"t=E"+(offerID ?? "")+";"+error)
        cancelOffer()
    }

    private func handleOffer(_ meta: [String:String], _ data: String, _ route: String) {
        let x = Int(meta["x"] ?? "0") ?? 0
        if meta["t"] == "o", x == 1 || x == 2 {
            cancelOffer()
            offerID = x == 1 ? route : nil
            return
        }
        guard let type = meta["t"], ["o","p","P","E","e"].contains(type) else { return }
        if !route.isEmpty && route != offerID { send(72,"t=E"+route+";EPERM"); return }
        if type == "E" {
            if meta["y"] == "-1" { cancelOffer() }
            return
        }
        guard let view, let event = offerEvent, let offerID, let window = view.window, event.window === window, window.isKeyWindow,
              !view.isHiddenOrHasHiddenAncestor, !view.readOnly, !view.sessionEnded,
              NSEvent.pressedMouseButtons & 1 != 0 else { offerError("EPERM"); return }
        switch type {
        case "o":
            guard data.utf8.count <= 16384 else { offerError("EFBIG"); return }
            let names = data.split(separator:" ").map(String.init)
            guard ["1","3"].contains(meta["o"]), (1...128).contains(names.count),
                  names.allSatisfy(TransferTypes.valid) else { offerError("EINVAL"); return }
            offerTypes = names
            offerData = [:]
        case "p":
            if x < 0 { return } // Use a native drag badge.
            guard offerTypes.indices.contains(x), let bytes = decoded(data,padded:false) else { offerError("EINVAL"); return }
            guard offerData.values.reduce(bytes.count,{ $0+$1.count }) <= TransferTypes.limit else { offerError("EFBIG"); return }
            offerData[x,default:Data()].append(bytes)
        case "P" where x == -1:
            let item = NSPasteboardItem()
            for (index,bytes) in offerData {
                guard item.setData(bytes,forType:TransferTypes.type(offerTypes[index])) else { offerError("EIO"); return }
            }
            guard !item.types.isEmpty else { offerError("ENOSYS"); return }
            let drag = NSDraggingItem(pasteboardWriter:item)
            let point = view.convert(event.locationInWindow,from:nil)
            drag.setDraggingFrame(NSRect(origin:point,size:NSSize(width:32,height:32)),
                                  contents:NSImage(systemSymbolName:"doc.on.doc",accessibilityDescription:nil))
            activeDrag = view.beginDraggingSession(with:[drag],event:event,source:self)
            cancelOffer()
            send(72,"t=E"+offerID+";OK")
        default: offerError("EINVAL")
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard session === activeDrag, let offerID else { return }
        activeDrag = nil
        if operation == .copy { send(72,"t=e"+offerID+":x=3") }
        send(72,"t=e"+offerID+":x=4:y="+(operation == .copy ? "0" : "1"))
    }
}
