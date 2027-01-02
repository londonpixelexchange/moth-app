// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit
import SwiftTerm
import Darwin

/// Owns the connection and an optional input lease. The independent helper
/// owns the shell, PTY output reader and recovery journal.
final class SessionConnection {
    /// Every operation pins this immutable owner before dropping the state
    /// lock. Retiring a connection cannot close/reuse an in-flight descriptor.
    private final class SocketHandle {
        let fd: Int32
        init?(adopting fd: Int32) {
            let flags = fcntl(fd,F_GETFD)
            let ioFlags = fcntl(fd,F_GETFL)
            var one: Int32 = 1
            guard flags >= 0,ioFlags >= 0,fcntl(fd,F_SETFD,flags | FD_CLOEXEC) == 0,
                  fcntl(fd,F_SETFL,ioFlags | O_NONBLOCK) == 0,
                  setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                Darwin.close(fd);return nil
            }
            self.fd = fd
        }
        deinit { Darwin.close(fd) }
    }
    private final class InputHandle {
        let fd: Int32
        init?(adopting fd: Int32) {
            let flags = fcntl(fd,F_GETFL)
            guard isatty(fd) == 1,flags >= 0,flags & O_NONBLOCK != 0,
                  fcntl(fd,F_SETFD,FD_CLOEXEC) == 0 else { Darwin.close(fd);return nil }
            self.fd = fd
        }
        deinit { Darwin.close(fd) }
    }
    private struct WriteFrame {
        let type: UInt8
        let data: Data
        var wireOffset: UInt32 = 0
        var acknowledgement: UInt64? {
            guard type == UInt8(ascii:"A"),data.count == 8 else { return nil }
            return data.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
    }
    let id: String
    private let socket: String
    private let writes: DispatchQueue
    private let writeGroup = DispatchGroup()
    private let lock = NSLock()
    private var descriptor: SocketHandle?
    private var inputDescriptor: InputHandle?
    private let directInputEnabled: Bool
    private var inputOrderVersion: UInt64 = 0
    private var inputHandoffPending = false
    private var directInputWrites: UInt64 = 0
    private var connected = true
    private var acceptingWrites = true
    private var readerStarted = false
    private var deliveryGeneration: UInt64 = 0
    private var pendingWrites: [WriteFrame?] = []
    private var pendingWriteHead = 0
    private var writerRunning = false
    private var writerKickPending = false
    private var writerKickVersion: UInt64 = 0
    private var scheduledWriteDrains: UInt64 = 0
    private var mergedAcknowledgements: UInt64 = 0
    var received: ((UInt8,Data) -> Void)?
    var receivedOutput: ((UInt8,ArraySlice<UInt8>) -> Void)?
    init(id: String, socket: String) throws {
        self.id = id; self.socket = socket
        directInputEnabled = true
        writes = DispatchQueue(label:"dev.getmoth.session.input")
        let fd = moth_session_connect(socket)
        guard fd >= 0 else { throw Configuration.invalid(localized("This session is no longer available. Its helper may have ended, or the Mac may have restarted.")) }
        guard let handle = SocketHandle(adopting:fd) else { throw Configuration.invalid(localized("The session connection could not be configured.")) }
        descriptor = handle
    }
    /// The recovery probe supplies a socketpair instead of starting a helper.
    fileprivate init(probeDescriptor: Int32,writeQueue: DispatchQueue = DispatchQueue(label:"dev.getmoth.session.input"),directInputEnabled: Bool = false) {
        id = UUID().uuidString; socket = ""; writes = writeQueue
        self.directInputEnabled = directInputEnabled
        descriptor = SocketHandle(adopting:probeDescriptor)
        precondition(descriptor != nil)
    }
    func start() {
        lock.lock()
        guard !readerStarted else { lock.unlock(); return }
        readerStarted = true
        let generation = deliveryGeneration, handle = descriptor, canRead = connected
        lock.unlock()
        DispatchQueue.global(qos:.userInitiated).async { [self] in
            // Two deliveries overlap socket reads and parsing while bounding
            // normal queued output to 512 KiB, or two legal 1 MiB frames.
            let slots = DispatchSemaphore(value:2)
            if canRead,let handle {
                while true {
                    slots.wait()
                    guard self.deliveryIsCurrent(generation),let (type,body,input) = Self.readArrayDelivery(from:handle.fd,waitForBytes:true) else { slots.signal(); break }
                    DispatchQueue.main.async { [self] in
                        defer { slots.signal() }
                        // Never hold the lock through a callback: it can send,
                        // stop the helper, or detach this very connection.
                        if self.deliveryIsCurrent(generation) {
                            if type == UInt8(ascii:"F"),body.count == 8,let input {
                                self.acceptInput(input,nonce:body.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
                                return
                            }
                            if (type == UInt8(ascii:"O") || type == UInt8(ascii:"P")),let output = self.receivedOutput {
                                output(type,body[...])
                            } else { self.received?(type,Data(body)) }
                        }
                    }
                }
            }
            // Natural EOF must preserve every queued tail/control callback.
            // Explicit detach instead invalidates their captured generation.
            slots.wait(); slots.wait(); slots.signal(); slots.signal()
            // Match existing EOF semantics: queued terminal output survives,
            // pending writes do not delay disconnect behind a blocked peer.
            let (retired,wasConnected) = retire(invalidateDeliveries:false)
            if let retired { shutdown(retired.fd,SHUT_RDWR) }
            if wasConnected {
                DispatchQueue.main.async { [self] in
                    if self.deliveryIsCurrent(generation) { self.received?(UInt8(ascii:"D"),Data()) }
                }
            }
        }
    }
    private func deliveryIsCurrent(_ generation: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generation == deliveryGeneration
    }
    fileprivate static func readDelivery(from fd: Int32,waitForBytes: Bool = false) -> (UInt8,Data)? {
        guard let (type,bytes,_) = readArrayDelivery(from:fd,waitForBytes:waitForBytes) else { return nil }
        return (type,Data(bytes))
    }
    private static func readArrayDelivery(from fd: Int32,waitForBytes: Bool) -> (UInt8,[UInt8],InputHandle?)? {
        func readExactly(_ count: Int) -> [UInt8]? {
            var complete = false
            let data = [UInt8](unsafeUninitializedCapacity:count) { buffer,initialized in
                initialized = 0
                var offset = 0
                while offset < count {
                    let n = Darwin.read(fd,buffer.baseAddress!.advanced(by:offset),count-offset)
                    if n < 0 && errno == EINTR { continue }
                    if n < 0,(errno == EAGAIN || errno == EWOULDBLOCK),waitForBytes {
                        var event = pollfd(fd:fd,events:Int16(POLLIN),revents:0)
                        var ready: Int32
                        repeat { ready = poll(&event,1,-1) } while ready < 0 && errno == EINTR
                        if ready > 0 { continue }
                    }
                    guard n > 0 else { return };offset += n
                }
                initialized = count;complete = true
            }
            return complete ? data:nil
        }
        var header = [UInt8](repeating:0,count:5),passed: Int32 = -1
        guard header.withUnsafeMutableBufferPointer({ moth_session_receive_header(fd,$0.baseAddress,&passed,waitForBytes ? 1:0) }) == 0 else { return nil }
        let input = passed >= 0 ? InputHandle(adopting:passed):nil
        guard passed < 0 || input != nil else { return nil }
        let type = header[0], count = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        guard count <= 1024*1024,var body = count == 0 ? [] : readExactly(count) else { return nil }
        // Acknowledgements are cumulative. Consecutive output frames can share
        // one delivery using the last sequence, without changing the journal.
        // A larger first frame remains valid under the existing protocol limit.
        let batchLimit = 256*1024
        if type == UInt8(ascii:"O"),body.count >= 8,body.count < batchLimit {
            for _ in 1..<64 {
                // A full broker packet already occupies 255 KiB. Deliver it
                // immediately instead of probing the socket for a tiny tail.
                if batchLimit-body.count < 1024 { break }
                // Never wait for another frame: peek without consuming, then
                // check that its entire body is already queued. There is only
                // one reader, and detach shuts down rather than closing the fd.
                let peeked = header.withUnsafeMutableBytes { recv(fd,$0.baseAddress,5,MSG_PEEK | MSG_DONTWAIT) }
                guard peeked == 5,header[0] == UInt8(ascii:"O") else { break }
                let nextCount = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
                guard nextCount >= 8,nextCount <= batchLimit-body.count+8 else { break }
                let available = PseudoTerminalHelpers.availableBytes(fd:fd)
                guard available.status == 0,Int(available.size) >= nextCount+5 else { break }
                // If shutdown interrupts this read, retain all output already
                // gathered before the normal loop observes the disconnected fd.
                guard let frame = readExactly(nextCount+5) else { break }
                body.replaceSubrange(0..<8,with:frame[5..<13])
                body.append(contentsOf:frame.dropFirst(13))
            }
        }
        return (type,body,type == UInt8(ascii:"F") ? input:nil)
    }
    func send(_ type: UInt8, _ data: Data = Data()) {
        if type == UInt8(ascii:"I"),data.count > 65536 {
            for offset in stride(from:0,to:data.count,by:65536) { send(type,Data(data[offset..<min(offset+65536,data.count)])) }; return
        }
        var frame = WriteFrame(type:type,data:data)
        var activation: (SocketHandle,UInt64)?
        var deferred: UInt64?
        lock.lock()
        guard connected,acceptingWrites,descriptor != nil else { lock.unlock();return }
        let ordered = type == UInt8(ascii:"I") || type == UInt8(ascii:"R")
        if ordered { inputOrderVersion &+= 1 }
        var attemptedDirect = false
        if type == UInt8(ascii:"I"),data.count <= 4096,let inputDescriptor {
            // A live grant proves no earlier input/resize is queued. ACKs
            // only advance the output replay frontier, so need not delay input.
            attemptedDirect = true
            let sent = data.withUnsafeBytes { Darwin.write(inputDescriptor.fd,$0.baseAddress,$0.count) }
            if sent == data.count { directInputWrites &+= 1;lock.unlock();return }
            if sent > 0 { frame = WriteFrame(type:type,data:Data(data.dropFirst(sent))) }
        }
        if type == UInt8(ascii:"I"),data.count <= 4096,!writerRunning,
           !attemptedDirect,pendingWriteHead == pendingWrites.count,let descriptor {
            let sent = data.withUnsafeBytes { moth_session_try_send(descriptor.fd,type,$0.baseAddress,UInt32(data.count)) }
            if sent == data.count+5 { lock.unlock();return }
            frame.wireOffset = UInt32(max(0,sent))
        }
        if type != UInt8(ascii:"A") { inputDescriptor = nil }
        if let sequence = frame.acknowledgement,pendingWriteHead < pendingWrites.count,
           let last = pendingWrites.last!,let previous = last.acknowledgement {
            // ACKs are cumulative. Never modify the active frame or cross an
            // input/resize/control boundary, even for a lower repeated value.
            if sequence > previous { pendingWrites[pendingWrites.count-1] = frame }
            mergedAcknowledgements &+= 1
        } else { pendingWrites.append(frame) }
        if ordered,directInputEnabled,!inputHandoffPending { requestInputLocked() }
        if !writerRunning {
            if frame.acknowledgement != nil {
                if !writerKickPending {
                    writerKickPending = true;writerKickVersion &+= 1
                    deferred = writerKickVersion
                }
            } else { activation = activateWriterLocked() }
        }
        lock.unlock()
        if let activation { launchWriter(activation.0,generation:activation.1) }
        if let deferred {
            // Two already-queued output callbacks can combine their ACKs.
            // Trickle ACKs wait one main turn, never a timer or polling gap.
            DispatchQueue.main.async { [self] in activateDeferredWriter(deferred) }
        }
    }
    /// Queue the barrier behind every preceding input/resize frame. Older
    /// helpers ignore this optional request and retain the ordinary path.
    private func requestInputLocked() {
        var nonce = inputOrderVersion.bigEndian
        pendingWrites.append(WriteFrame(type:UInt8(ascii:"F"),data:withUnsafeBytes(of:&nonce) { Data($0) }))
        inputHandoffPending = true
    }
    private func acceptInput(_ input: InputHandle,nonce: UInt64) {
        lock.lock()
        guard connected,acceptingWrites,inputHandoffPending else { lock.unlock();return }
        inputHandoffPending = false
        var activation: (SocketHandle,UInt64)?
        if nonce == inputOrderVersion { inputDescriptor = input }
        else {
            requestInputLocked()
            if !writerRunning { activation = activateWriterLocked() }
        }
        lock.unlock()
        if let activation { launchWriter(activation.0,generation:activation.1) }
    }
    /// Called with lock held; dispatch and socket I/O happen after unlocking.
    private func activateWriterLocked() -> (SocketHandle,UInt64)? {
        guard connected,acceptingWrites,!writerRunning,pendingWriteHead < pendingWrites.count,
              let descriptor else { return nil }
        writerKickPending = false;writerKickVersion &+= 1
        writerRunning = true;scheduledWriteDrains &+= 1;writeGroup.enter()
        return (descriptor,deliveryGeneration)
    }
    private func activateDeferredWriter(_ version: UInt64) {
        lock.lock()
        let activation = writerKickPending && writerKickVersion == version ? activateWriterLocked():nil
        lock.unlock()
        if let activation { launchWriter(activation.0,generation:activation.1) }
    }
    private func launchWriter(_ handle: SocketHandle,generation: UInt64) {
        writes.async { [self,handle] in drainWrites(handle,generation:generation) }
    }
    private func drainWrites(_ handle: SocketHandle,generation: UInt64) {
        defer { writeGroup.leave() }
        while true {
            lock.lock()
            guard connected,acceptingWrites,generation == deliveryGeneration,
                  pendingWriteHead < pendingWrites.count,let frame = pendingWrites[pendingWriteHead] else {
                writerRunning = false
                lock.unlock();return
            }
            pendingWrites[pendingWriteHead] = nil;pendingWriteHead += 1
            if pendingWriteHead == pendingWrites.count {
                // Reuse short input and ACK queues, but release paste backlogs.
                pendingWrites.removeAll(keepingCapacity:pendingWrites.capacity <= 256)
                pendingWriteHead = 0
            } else if pendingWriteHead >= 256,pendingWriteHead >= pendingWrites.count/2 {
                pendingWrites.removeFirst(pendingWriteHead);pendingWriteHead = 0
            }
            lock.unlock()
            let result = frame.data.withUnsafeBytes { moth_session_send_from(handle.fd,frame.type,$0.baseAddress,UInt32(frame.data.count),frame.wireOffset) }
            if result != 0 {
                lock.lock()
                acceptingWrites = false;writerRunning = false
                let discarded = discardPendingWritesLocked()
                lock.unlock()
                withExtendedLifetime(discarded) {}
                // Preserve the old write-failure behavior: peer output/tail
                // can still arrive and must precede the eventual disconnect.
                shutdown(handle.fd,SHUT_WR)
                return
            }
        }
    }
    private func discardPendingWritesLocked() -> [WriteFrame?] {
        let discarded = pendingWrites
        pendingWrites = [];pendingWriteHead = 0
        writerKickPending = false;writerKickVersion &+= 1
        return discarded
    }
    private func retire(invalidateDeliveries: Bool) -> (SocketHandle?,Bool) {
        lock.lock()
        if invalidateDeliveries { deliveryGeneration &+= 1 }
        let wasConnected = connected,retired = descriptor,retiredInput = inputDescriptor
        connected = false;acceptingWrites = false;descriptor = nil
        inputDescriptor = nil;inputHandoffPending = false
        let discarded = discardPendingWritesLocked()
        lock.unlock()
        withExtendedLifetime((discarded,retiredInput)) {}
        return (retired,wasConnected)
    }
    fileprivate var writeProbeState: (pending: Int,active: Bool,drains: UInt64,merged: UInt64) {
        lock.lock();defer { lock.unlock() }
        return (pendingWrites.count-pendingWriteHead,writerRunning,scheduledWriteDrains,mergedAcknowledgements)
    }
    fileprivate var inputProbeState: (direct: Bool,writes: UInt64,pending: Bool) {
        lock.lock();defer { lock.unlock() }
        return (inputDescriptor != nil,directInputWrites,inputHandoffPending)
    }
    fileprivate func waitForWriteDrain(timeout: DispatchTime) -> Bool {
        writeGroup.wait(timeout:timeout) == .success
    }
    func end() {
        // The five-byte stop request must be sent before AppKit is allowed to quit.
        // A separate local control connection never waits for terminal-output replay.
        if moth_session_end(socket) == 0 || errno == ENOENT || errno == ECONNREFUSED { SessionRecovery.removeRecord(id) }
        detach()
    }
    func drainInputBeforeDetaching() -> Bool { waitForWriteDrain(timeout:.now()+2) }
    func detach() {
        let (retired,_) = retire(invalidateDeliveries:true)
        if let retired { shutdown(retired.fd,SHUT_RDWR) }
    }
    // SocketHandle closes only after reader, active drain and shutdown pins
    // retire, including a detached connection which was never started.
}

enum SessionRecovery {
    static var runtimeEnabled = true
    private static var ownershipFD: Int32 = -1
    // The comparison runner supplies a fresh config folder for each trial.
    // Exercise the ordinary broker without restoring or checkpointing sessions.
    static var externalBenchmarkRecovery: Bool {
        CommandLine.arguments.contains("--external-benchmark") &&
        CommandLine.arguments.contains("--benchmark-session-recovery") &&
        ProcessInfo.processInfo.environment["MOTH_CONFIG_PATH"] != nil
    }
    static var enabled: Bool {
        RecoveryHostFixture.root != nil || externalBenchmarkRecovery || (CommandLine.arguments.contains("--detached-session-host") && PaneControl.coldTestConfiguration != nil) || (runtimeEnabled &&
        !CommandLine.arguments.contains("--self-test") && !CommandLine.arguments.contains("--external-benchmark") && !SiteScreenshots.enabled && !MothBenchmark.enabled && !CommandLine.arguments.contains("--vector-reference")
        )
    }
    static func claimOwnership() throws {
        try privateDirectory(directory)
        let fd = Darwin.open(directory.appendingPathComponent("owner.lock").path,O_CREAT|O_RDWR|O_CLOEXEC|O_NOFOLLOW,0o600)
        guard fd >= 0 else { throw Configuration.invalid(localized("Moth could not lock its session recovery folder.")) }
        guard flock(fd,LOCK_EX|LOCK_NB) == 0 else { Darwin.close(fd); throw Configuration.invalid(localized("Another copy of Moth is already managing these sessions. Use that copy, or quit it before opening this one.")) }
        ownershipFD = fd
    }
    static var directory: URL { Configuration.url.deletingLastPathComponent().appendingPathComponent("Sessions",isDirectory:true) }
    private static var lastSavedData: Data?
    static var manifestURL: URL { directory.appendingPathComponent("recovery.json") }
    struct Record: Codable { var id: String; var socket: String }
    struct Window: Codable { var layout: SavedWindowLayout; var x: Double; var y: Double }
    struct Document: Codable { var version = 1; var windows: [Window]; var resumeAfterUpdate: Bool? = nil }
    static func privateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let attrs = try FileManager.default.attributesOfItem(atPath:url.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,(attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { throw Configuration.invalid(localized("Session recovery requires a private folder owned by your account.")) }
        if (attrs[.posixPermissions] as? NSNumber)?.intValue != 0o700 { try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:url.path) }
    }
    static func recordURL(_ id: String) throws -> URL {
        guard UUID(uuidString:id) != nil else { throw Configuration.invalid(localized("Invalid recovery session identifier.")) }
        return directory.appendingPathComponent(id+".json")
    }
    static func connect(_ id: String) throws -> SessionConnection {
        let url = try recordURL(id)
        let data = try Data(contentsOf:url); guard data.count < 4096 else { throw Configuration.invalid(localized("Invalid session record.")) }
        let record = try JSONDecoder().decode(Record.self,from:data)
        guard record.id == id,URL(fileURLWithPath:record.socket).lastPathComponent == id else { throw Configuration.invalid(localized("Invalid session endpoint.")) }
        return try SessionConnection(id:id,socket:record.socket)
    }
    static func launch(shell: String,args: [String],environment: [String:String],directory cwd: String,rows: Int,cols: Int,pixelWidth: UInt16 = 0,pixelHeight: UInt16 = 0,id: String = UUID().uuidString) throws -> SessionConnection {
        try privateDirectory(directory)
        // Darwin's Unix socket path limit is 104 bytes. Keep sockets outside long config paths.
        let sockets = URL(fileURLWithPath:"/tmp/\(Configuration.storageName)-sessions-\(getuid())",isDirectory:true)
        try privateDirectory(sockets)
        let socket = sockets.appendingPathComponent(id).path
        let record = Record(id:id,socket:socket)
        let url = try recordURL(id)
        try JSONEncoder().encode(record).write(to:url,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
        let helper = Process(); helper.executableURL = Bundle.main.url(forAuxiliaryExecutable:"MothSessionBroker") ?? Bundle.main.executableURL
        helper.arguments = ["--session-broker",socket,String(rows),String(cols),"--pixels",String(pixelWidth),String(pixelHeight),shell]+args
        helper.environment = environment; helper.currentDirectoryURL = URL(fileURLWithPath:cwd)
        helper.standardInput = FileHandle.nullDevice; helper.standardOutput = FileHandle.nullDevice; helper.standardError = FileHandle.nullDevice
        do { try helper.run() } catch { try? FileManager.default.removeItem(at:url); throw error }
        // The helper only binds a socket and opens a PTY before becoming available.
        // A short startup wait never waits for a shell prompt or shell startup scripts.
        let deadline = ProcessInfo.processInfo.systemUptime+2
        repeat {
            if let connection = try? connect(id) { return connection }
            if !helper.isRunning { break }; usleep(5000)
        } while ProcessInfo.processInfo.systemUptime < deadline
        helper.terminate(); try? FileManager.default.removeItem(at:url)
        throw Configuration.invalid(localized("Moth could not start the session helper. No replacement shell was started."))
    }
    static func removeRecord(_ id: String) { if let url = try? recordURL(id) { try? FileManager.default.removeItem(at:url) } }
    static func load() throws -> Document? {
        let data = FileManager.default.fileExists(atPath:manifestURL.path) ? try Data(contentsOf:manifestURL) : try JSONEncoder().encode(Document(windows:[]))
        guard data.count < 2*1024*1024 else { throw Configuration.invalid(localized("Session recovery data exceeds its size limit.")) }
        var document = try JSONDecoder().decode(Document.self,from:data)
        guard document.version == 1,document.windows.count <= 32 else { throw Configuration.invalid(localized("Unsupported session recovery document.")) }
        var identifiers = Set<String>()
        for window in document.windows {
            try window.layout.validate()
            guard window.x.isFinite,window.y.isFinite else { throw Configuration.invalid(localized("Invalid recovered window position.")) }
            for tab in window.layout.tabs {
                guard let sessions = tab.sessions,sessions.count == tab.root.paneCount else { throw Configuration.invalid(localized("Incomplete recovered session layout.")) }
                for id in sessions { guard UUID(uuidString:id) != nil,identifiers.insert(id).inserted else { throw Configuration.invalid(localized("Invalid or duplicate recovered session.")) } }
            }
        }
        let detached = Set(try DetachedSessionStore.load().map(\.id))
        document.windows = DetachedSessionStore.excluding(detached,from:document.windows)
        let records = (try? FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil)) ?? []
        for url in records.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where UUID(uuidString:url.deletingPathExtension().lastPathComponent) != nil {
            guard document.windows.count < 32,let data = try? Data(contentsOf:url),data.count < 4096,let record = try? JSONDecoder().decode(Record.self,from:data),record.id == url.deletingPathExtension().lastPathComponent,!identifiers.contains(record.id),!detached.contains(record.id),URL(fileURLWithPath:record.socket).lastPathComponent == record.id else { continue }
            guard FileManager.default.fileExists(atPath:record.socket) else { removeRecord(record.id); continue }
            let tab = SavedTab(root:.pane,activePane:0,sessions:[record.id])
            let layout = SavedWindowLayout(name:"Recovered Session",tabs:[tab],activeTab:0,width:1120,height:740)
            document.windows.append(Window(layout:layout,x:120,y:100)); identifiers.insert(record.id)
        }
        return document.windows.isEmpty ? nil : document
    }
    static func save(_ windows: [TerminalWindowController],resumeAfterUpdate: Bool = false) throws {
        try privateDirectory(directory)
        var snapshots: [Window] = []
        for window in windows where !window.workspaces.isEmpty {
            guard window.workspaces.flatMap(\.panes).contains(where: { $0.terminal.session != nil && $0.terminal.process.running }) else { continue }
            var layout = try SavedWindowLayout.capture(window,name:"Recovered Window")
            layout.id = window.recoveryID
            for (i,workspace) in window.workspaces.enumerated() {
                let ids = workspace.orderedPanes.map { $0.terminal.session?.id ?? $0.unavailableRecoveryID }
                layout.tabs[i].sessions = ids
            }
            let origin = (window.window as? DropDownWindow)?.restingFrame?.origin ?? window.window?.frame.origin ?? .zero
            snapshots.append(Window(layout:layout,x:Double(origin.x),y:Double(origin.y)))
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Document(windows:snapshots,resumeAfterUpdate:resumeAfterUpdate ? true:nil))
        guard data != lastSavedData else { return }
        try data.write(to:manifestURL,options:.atomic)
        lastSavedData = nil
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:manifestURL.path)
        lastSavedData = data
    }
    static func discard(_ document: Document) {
        for window in document.windows { for tab in window.layout.tabs { for id in tab.sessions ?? [] {
            if let url = try? recordURL(id),let data = try? Data(contentsOf:url),let record = try? JSONDecoder().decode(Record.self,from:data),record.id == id,URL(fileURLWithPath:record.socket).lastPathComponent == id { if moth_session_end(record.socket) == 0 || errno == ENOENT || errno == ECONNREFUSED { removeRecord(id) } }
        } } }
        try? FileManager.default.removeItem(at:manifestURL)
    }
    /// Called before AppKit starts. Helpers never open windows or read GUI preferences.
    static func runHelperIfRequested() {
        let args = CommandLine.arguments
        guard args.count >= 6,args[1] == "--session-broker",let rows = Int32(args[3]),let cols = Int32(args[4]),(2...1000).contains(rows),(2...1000).contains(cols) else { return }
        let pixels = args[5] == "--pixels"
        let first = pixels ? 8 : 5
        guard args.count > first, let width = UInt16(pixels ? args[6] : "0"),
              let height = UInt16(pixels ? args[7] : "0") else { return }
        let strings = Array(args.dropFirst(first))
        let pointers = strings.map { strdup($0) }+[nil]
        let result = pointers.withUnsafeBufferPointer { moth_session_broker(args[2],rows,cols,width,height,args[first],$0.baseAddress) }
        for pointer in pointers { free(pointer) }; exit(result)
    }
}

extension ShellView {
    func beginSession(_ connection: SessionConnection,restoring:Bool = true) {
        session = connection; replayingSession = true; sessionEnded = false; readOnly = restoring
        acceptsInputDuringSessionStartup = !restoring
        if restoring { recoveryPresentationChanged?(.restoring) }
        process.attachExternal(shellPID:0,send:{ [weak connection] bytes in connection?.send(UInt8(ascii:"I"),Data(bytes)) },resize:{ [weak self,weak connection] rows,cols in
            guard let self,!self.replayingSession else { return }
            let size = self.getWindowSize()
            var values = [UInt32(rows).bigEndian,UInt32(cols).bigEndian,UInt32(size.ws_xpixel).bigEndian,UInt32(size.ws_ypixel).bigEndian]
            let data = values.withUnsafeMutableBytes { Data($0) }; connection?.send(UInt8(ascii:"R"),data)
        },terminate:{ [weak connection] in connection?.end() })
        // The socket reader owns these bytes through the main-thread callback.
        // Feed a slice directly instead of copying a Data payload into an array.
        let output: (UInt8,ArraySlice<UInt8>) -> Void = { [weak self,weak connection] type,bytes in
            guard let self,let connection,bytes.count >= 8 else { return }
            self.suppressSessionReplies = type == UInt8(ascii:"P")
            self.process.receiveExternal(data:bytes.dropFirst(8))
            self.suppressSessionReplies = false
            if self.replayingSession { self.replayAcknowledgement = Data(bytes.prefix(8)) }
            else if type == UInt8(ascii:"O") { connection.send(UInt8(ascii:"A"),Data(bytes.prefix(8))) }
        }
        connection.receivedOutput = output
        connection.received = { [weak self,weak connection] type,data in
            guard let self,let connection else { return }
            func value(_ offset: Int) -> Int { data.dropFirst(offset).prefix(4).reduce(0) { ($0 << 8) | Int($1) } }
            switch type {
            case UInt8(ascii:"H"):
                guard data.count == 20 else { return }
                self.process.updateExternalPID(Int32(truncatingIfNeeded:value(0)))
                self.getTerminal().resize(cols:value(12),rows:value(8))
                self.recoveryHistoryTruncated = value(16) != 0
            case UInt8(ascii:"O"),UInt8(ascii:"P"):
                output(type,Array(data)[...])
            case UInt8(ascii:"R"):
                if data.count == 8 || data.count == 16 { self.getTerminal().resize(cols:value(4),rows:value(0)) }
            case UInt8(ascii:"E"):
                self.replayingSession = false; self.readOnly = false; self.acceptsInputDuringSessionStartup = false
                if !self.replayResponses.isEmpty { self.process.send(data:self.replayResponses[...]); self.replayResponses.removeAll() }
                if self.replayAcknowledgement.count == 8 { connection.send(UInt8(ascii:"A"),self.replayAcknowledgement); self.replayAcknowledgement = Data() }
                self.setFrameSize(self.frame.size); self.needsDisplay = true
                let size = self.getWindowSize(); self.process.resize(rows:Int(size.ws_row),cols:Int(size.ws_col))
                self.recoveryPresentationChanged?(.ready)
                if self.recoveryHistoryTruncated { self.toolTip = localized("This session kept running. Its oldest output exceeded the 64 MB recovery buffer. Full-screen programs may need to redraw (Ctrl+L).") }
            case UInt8(ascii:"X"):
                guard data.count == 4 else { return }; self.sessionEnded = true
                self.process.externalExited(Int32(truncatingIfNeeded:value(0)))
                SessionRecovery.removeRecord(connection.id); connection.detach()
            case UInt8(ascii:"D"):
                guard !self.sessionEnded else { return }
                self.toolTip = localized("The session helper disconnected. Reopen Moth to try recovering this session.")
                self.readOnly = true; self.acceptsInputDuringSessionStartup = false
                self.recoveryPresentationChanged?(.disconnected)
                self.processDelegate?.setTerminalTitle(source:self,title:localized("Disconnected"))
            default: break
            }
        }
        connection.start()
    }
}

extension App {
    func restoreSessions() -> Bool {
        guard SessionRecovery.enabled else { return false }
        do {
            guard let document = try SessionRecovery.load(),!document.windows.isEmpty else { return false }
            let alert = NSAlert(); alert.messageText = localized("Recover your terminal sessions?")
            alert.informativeText = localized("Moth found sessions from a previous run. Recover reconnects to the original processes where they are still available. It does not rerun commands. End Sessions terminates those shells and jobs.")
            alert.addButton(withTitle:localized("Recover Sessions")); alert.addButton(withTitle:localized("End Sessions"))
            if document.resumeAfterUpdate != true && RecoveryHostFixture.root == nil && alert.runModal() != .alertFirstButtonReturn { SessionRecovery.discard(document); return false }
            for entry in document.windows {
                let controller = TerminalWindowController(application:self,savedLayout:entry.layout)
                windows.append(controller); controller.window?.setFrameOrigin(NSPoint(x:entry.x,y:entry.y)); if let window = controller.window { window.setFrame(window.constrainFrameRect(window.frame,to:nil),display:false) }
                controller.presentAndFocus()
            }
            if document.resumeAfterUpdate == true,!windows.isEmpty {
                // Consume the planned-update intent so a later crash still
                // uses the ordinary recovery confirmation.
                do { try SessionRecovery.save(windows) } catch { recoveryError = error }
            }
            return !windows.isEmpty
        } catch { showError(error); return false }
    }
    func prepareToKeepSessions(resumeAfterUpdate: Bool = false) throws {
        guard !windows.flatMap(\.workspaces).flatMap(\.panes).contains(where: { $0.terminal.process.running && $0.terminal.session == nil }) else { throw Configuration.invalid(localized("Some running panes were started with session recovery disabled. Close them before quitting with sessions kept.")) }
        try SessionRecovery.save(windows,resumeAfterUpdate:resumeAfterUpdate)
        keepingSessions = true
        recoveryTimer?.invalidate()
        windows.flatMap(\.workspaces).flatMap(\.panes).forEach { $0.terminal.session?.detach() }
    }
    @objc func quitKeepingSessions(_ sender: Any?) {
        do { try prepareToKeepSessions() } catch { showError(error); return }
        NSApp.terminate(nil)
    }
    func startRecoveryCheckpoints() {
        guard SessionRecovery.enabled else { return }
        startRecoveryCheckpoints { try SessionRecovery.save($0) }
    }
    fileprivate func startRecoveryCheckpoints(_ write: @escaping ([TerminalWindowController]) throws -> Void) {
        guard recoveryCheckpointWriter == nil else { return }
        recoveryCheckpointWriter = write
        NotificationCenter.default.addObserver(self,selector:#selector(recoverySplitResized(_:)),
                                               name:NSSplitView.didResizeSubviewsNotification,object:nil)
        saveRecoveryCheckpoint()
    }
    @objc private func recoverySplitResized(_ notification: Notification) {
        // A divider can move without changing the terminal's column count.
        if notification.object is TerminalSplitView { scheduleRecoveryCheckpoint() }
    }
    func scheduleRecoveryCheckpoint() {
        guard recoveryCheckpointWriter != nil,recoveryTimer == nil,!keepingSessions,!shuttingDown else { return }
        // Keep the first deadline even during a continuous drag. With a
        // clean layout no timer, filesystem checks or encoding are needed.
        let timer = Timer(timeInterval:1,repeats:false) { [weak self] _ in
            self?.saveRecoveryCheckpoint()
        }
        recoveryTimer = timer
        RunLoop.main.add(timer,forMode:.common)
    }
    func saveRecoveryCheckpoint() {
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        guard !keepingSessions,!shuttingDown else { return }
        do {
            if let write = recoveryCheckpointWriter { try write(windows) }
            else if SessionRecovery.enabled { try SessionRecovery.save(windows) }
            recoveryError = nil
        } catch {
            recoveryError = error
            scheduleRecoveryCheckpoint()
        }
    }
}

/// Socket-pair checks use the production connection, including real blocked
/// writes and descriptor retirement. They never start a shell or change config.
fileprivate enum SessionWritePumpProbe {
    private struct Fixture {
        let connection: SessionConnection
        let client: Int32
        let peer: Int32
        init?(queue: DispatchQueue? = nil,smallBuffer: Bool = false,directInput: Bool = false) {
            var sockets: [Int32] = [-1,-1]
            guard socketpair(AF_UNIX,SOCK_STREAM,0,&sockets) == 0 else { return nil }
            var one: Int32 = 1,timeout = timeval(tv_sec:1,tv_usec:0)
            for fd in sockets {
                guard setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,socklen_t(MemoryLayout<Int32>.size)) == 0,
                      setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size)) == 0,
                      setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                    sockets.forEach { Darwin.close($0) };return nil
                }
            }
            if smallBuffer {
                var capacity: Int32 = 4096
                guard setsockopt(sockets[0],SOL_SOCKET,SO_SNDBUF,&capacity,socklen_t(MemoryLayout<Int32>.size)) == 0,
                      setsockopt(sockets[1],SOL_SOCKET,SO_RCVBUF,&capacity,socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                    sockets.forEach { Darwin.close($0) };return nil
                }
            }
            client = sockets[0];peer = sockets[1]
            connection = SessionConnection(probeDescriptor:client,writeQueue:queue ?? DispatchQueue(label:"dev.getmoth.session.probe-write"),directInputEnabled:directInput)
        }
        func close() {
            connection.detach()
            DispatchQueue.main.sync { connection.received = nil;connection.receivedOutput = nil }
            Darwin.close(peer)
        }
    }
    private final class Trace {
        private let lock = NSLock()
        private var types: [UInt8] = []
        private var bytes = Data()
        let disconnected = DispatchSemaphore(value:0)
        func append(_ type: UInt8,_ body: Data) {
            lock.lock();types.append(type)
            if type == UInt8(ascii:"O") { bytes.append(contentsOf:body.dropFirst(8)) }
            lock.unlock()
        }
        func matches(_ expectedTypes: [UInt8],_ expectedBytes: Data) -> Bool {
            lock.lock();defer { lock.unlock() }
            return types == expectedTypes && bytes == expectedBytes
        }
    }
    private static func ack(_ sequence: UInt64) -> Data {
        var value = sequence.bigEndian
        return withUnsafeBytes(of:&value) { Data($0) }
    }
    private static func send(_ fd: Int32,_ type: UInt8,_ body: Data) -> Bool {
        body.withUnsafeBytes { moth_session_send(fd,type,$0.baseAddress,UInt32(body.count)) } == 0
    }
    private static func matches(_ fd: Int32,_ type: UInt8,_ body: Data) -> Bool {
        guard let actual = SessionConnection.readDelivery(from:fd) else { return false }
        return actual.0 == type && actual.1 == body
    }
    private static func waitUntil(timeout: Double,_ condition: () -> Bool) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime+timeout
        repeat {
            if condition() { return true }
            Thread.sleep(forTimeInterval:0.001)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }
    private static func observe(_ fixture: Fixture) -> Trace {
        let trace = Trace(),connection = fixture.connection
        DispatchQueue.main.sync {
            connection.receivedOutput = { type,bytes in trace.append(type,Data(bytes)) }
            connection.received = { type,body in
                trace.append(type,body)
                if type == UInt8(ascii:"D") {
                    connection.received = nil;connection.receivedOutput = nil;trace.disconnected.signal()
                }
            }
        }
        connection.start();return trace
    }
    static func run(completion: @escaping ([String:Bool]) -> Void) {
        DispatchQueue.global(qos:.userInitiated).async {
            var checks: [String:Bool] = [:]
            directInputChecks(&checks)
            inlineInputChecks(&checks)
            ackAndOrderChecks(&checks)
            blockedWriteChecks(&checks)
            leaseAndReuseChecks(&checks)
            eofAndFailureChecks(&checks)
            let result = checks
            DispatchQueue.main.async { completion(result) }
        }
    }
    private static func directInputChecks(_ checks: inout [String:Bool]) {
        checks["sessionDirectInputBypassesBlockedACK"] = false
        checks["sessionDirectInputRejectsStaleGrant"] = false
        checks["sessionDirectInputResumesAfterOrderedBarrier"] = false
        var master: Int32 = -1,slave: Int32 = -1
        guard openpty(&master,&slave,nil,nil,nil) == 0 else { return }
        defer { Darwin.close(master);Darwin.close(slave) }
        var attributes = termios()
        guard tcgetattr(slave,&attributes) == 0 else { return }
        cfmakeraw(&attributes)
        guard tcsetattr(slave,TCSANOW,&attributes) == 0,
              fcntl(master,F_SETFL,O_NONBLOCK) == 0,fcntl(slave,F_SETFL,O_NONBLOCK) == 0 else { return }
        let queue = DispatchQueue(label:"dev.getmoth.session.probe-direct"),gate = DispatchSemaphore(value:0),entered = DispatchSemaphore(value:0)
        guard let fixture = Fixture(queue:queue,directInput:true) else { return }
        defer { gate.signal();fixture.close();queue.sync {} }
        let connection = fixture.connection,r = UInt8(ascii:"R"),f = UInt8(ascii:"F"),i = UInt8(ascii:"I"),a = UInt8(ascii:"A")
        let size = Data([0,0,0,31,0,0,0,93])
        connection.send(r,size)
        guard matches(fixture.peer,r,size),matches(fixture.peer,f,ack(1)),connection.waitForWriteDrain(timeout:.now()+1) else { return }
        connection.start()
        guard moth_session_send_input_handoff(fixture.peer,master,UInt64(1).bigEndian) == 0,
              waitUntil(timeout:1,{ connection.inputProbeState.direct }) else { return }
        queue.async { entered.signal();gate.wait() }
        guard entered.wait(timeout:.now()+1) == .success else { return }
        connection.send(a,ack(7))
        guard waitUntil(timeout:1,{ connection.writeProbeState.active }) else { return }
        connection.send(i,Data([120]))
        var byte: UInt8 = 0
        checks["sessionDirectInputBypassesBlockedACK"] = Darwin.read(slave,&byte,1) == 1 && byte == 120 && connection.inputProbeState.direct && connection.inputProbeState.writes == 1
        connection.send(r,size);connection.send(i,Data([121]))
        gate.signal()
        guard matches(fixture.peer,a,ack(7)),matches(fixture.peer,r,size),matches(fixture.peer,f,ack(3)),matches(fixture.peer,i,Data([121])),
              moth_session_send_input_handoff(fixture.peer,master,UInt64(3).bigEndian) == 0,
              matches(fixture.peer,f,ack(4)) else { return }
        checks["sessionDirectInputRejectsStaleGrant"] = !connection.inputProbeState.direct
        byte = 121
        guard Darwin.write(master,&byte,1) == 1,moth_session_send_input_handoff(fixture.peer,master,UInt64(4).bigEndian) == 0,
              waitUntil(timeout:1,{ connection.inputProbeState.direct }) else { return }
        connection.send(i,Data([122]))
        var bytes = [UInt8](repeating:0,count:2)
        let read = bytes.withUnsafeMutableBytes { Darwin.read(slave,$0.baseAddress,2) }
        checks["sessionDirectInputResumesAfterOrderedBarrier"] = read == 2 && bytes == [121,122] && connection.inputProbeState.writes == 2
    }
    private static func inlineInputChecks(_ checks: inout [String:Bool]) {
        let input = UInt8(ascii:"I")
        checks["sessionSmallInputAvoidsWriterHop"] = false
        checks["sessionPartialInlineInputPreservesFramingAndFIFO"] = false
        do {
            let queue = DispatchQueue(label:"dev.getmoth.session.probe-inline"),gate = DispatchSemaphore(value:0)
            queue.async { gate.wait() }
            defer { gate.signal();queue.sync {} }
            if let fixture = Fixture(queue:queue) {
                defer { fixture.close() }
                let body = Data("immediate-input".utf8)
                fixture.connection.send(input,body)
                checks["sessionSmallInputAvoidsWriterHop"] = matches(fixture.peer,input,body) && fixture.connection.writeProbeState.drains == 0
            }
        }
        do {
            let queue = DispatchQueue(label:"dev.getmoth.session.probe-inline-partial"),gate = DispatchSemaphore(value:0)
            queue.async { gate.wait() }
            guard let fixture = Fixture(queue:queue,smallBuffer:true) else { gate.signal();return }
            defer { fixture.close() }
            let body = Data(repeating:65,count:4096),tail = Data("ordered-tail".utf8)
            fixture.connection.send(input,body)
            let available = PseudoTerminalHelpers.availableBytes(fd:fixture.peer).size
            fixture.connection.send(input,tail)
            gate.signal()
            let exact = matches(fixture.peer,input,body) && matches(fixture.peer,input,tail)
            checks["sessionPartialInlineInputPreservesFramingAndFIFO"] = available > 0 && available < body.count+5 && exact &&
                fixture.connection.waitForWriteDrain(timeout:.now()+1)
            queue.sync {}
        }
    }
    private static func ackAndOrderChecks(_ checks: inout [String:Bool]) {
        let a = UInt8(ascii:"A"),i = UInt8(ascii:"I"),r = UInt8(ascii:"R")
        checks["sessionACKsMergeMaxOnOneMainTurn"] = false
        checks["sessionWriteFIFOStopsACKMergeAtControls"] = false
        checks["sessionTrickleACKActivatesWithoutTimer"] = false
        let queue = DispatchQueue(label:"dev.getmoth.session.probe-held"),gate = DispatchSemaphore(value:0)
        queue.async { gate.wait() }
        if let fixture = Fixture(queue:queue) {
            defer { fixture.close() }
            DispatchQueue.main.sync {
                fixture.connection.send(a,ack(1));fixture.connection.send(a,ack(3));fixture.connection.send(a,ack(2))
                fixture.connection.send(i,Data("input".utf8))
                fixture.connection.send(a,ack(4));fixture.connection.send(a,ack(6))
                fixture.connection.send(r,Data(repeating:0,count:8))
                fixture.connection.send(a,ack(5));fixture.connection.send(a,Data(repeating:7,count:7))
                fixture.connection.send(a,ack(8));fixture.connection.send(a,ack(7))
            }
            let state = fixture.connection.writeProbeState
            gate.signal()
            let first = matches(fixture.peer,a,ack(3))
            checks["sessionWriteFIFOStopsACKMergeAtControls"] = first && state.drains == 1 && state.merged == 4 &&
                matches(fixture.peer,i,Data("input".utf8)) && matches(fixture.peer,a,ack(6)) &&
                matches(fixture.peer,r,Data(repeating:0,count:8)) && matches(fixture.peer,a,ack(5)) &&
                matches(fixture.peer,a,Data(repeating:7,count:7)) && matches(fixture.peer,a,ack(8)) &&
                fixture.connection.waitForWriteDrain(timeout:.now()+1)
        } else { gate.signal() }
        if let fixture = Fixture() {
            defer { fixture.close() }
            let before = DispatchQueue.main.sync {
                fixture.connection.send(a,ack(1));fixture.connection.send(a,ack(3));fixture.connection.send(a,ack(2))
                return fixture.connection.writeProbeState
            }
            DispatchQueue.main.sync {}
            checks["sessionACKsMergeMaxOnOneMainTurn"] = before.drains == 0 && !before.active && before.pending == 1 && before.merged == 2 &&
                matches(fixture.peer,a,ack(3)) && fixture.connection.waitForWriteDrain(timeout:.now()+1) &&
                fixture.connection.writeProbeState.drains == 1 && PseudoTerminalHelpers.availableBytes(fd:fixture.peer).size == 0
        }
        if let fixture = Fixture() {
            defer { fixture.close() }
            DispatchQueue.main.sync { fixture.connection.send(a,ack(9)) }
            // Retire the preceding deferred Main activation before observing
            // its writer group; pending kicks are not active drains yet.
            DispatchQueue.main.sync {}
            checks["sessionTrickleACKActivatesWithoutTimer"] = matches(fixture.peer,a,ack(9)) &&
                fixture.connection.waitForWriteDrain(timeout:.now()+1) && fixture.connection.writeProbeState.drains == 1
        }
    }
    private static func blockedWriteChecks(_ checks: inout [String:Bool]) {
        checks["sessionBlockedWriteLeavesStateResponsive"] = false
        checks["sessionDetachInterruptsBlockedWrite"] = false
        guard let fixture = Fixture(smallBuffer:true) else { return }
        defer { fixture.close() }
        fixture.connection.send(UInt8(ascii:"I"),Data(repeating:65,count:1024*1024))
        guard waitUntil(timeout:1,{ PseudoTerminalHelpers.availableBytes(fd:fixture.peer).size > 0 }) else { return }
        let responsive = DispatchSemaphore(value:0)
        DispatchQueue.global().async {
            fixture.connection.send(UInt8(ascii:"R"),Data(repeating:0,count:8))
            _ = fixture.connection.writeProbeState;responsive.signal()
        }
        let stateReady = responsive.wait(timeout:.now()+0.25) == .success
        checks["sessionBlockedWriteLeavesStateResponsive"] = stateReady
        let detached = DispatchSemaphore(value:0)
        DispatchQueue.global().async { fixture.connection.detach();detached.signal() }
        let detachReady = detached.wait(timeout:.now()+0.25) == .success
        checks["sessionDetachInterruptsBlockedWrite"] = stateReady && detachReady &&
            fixture.connection.waitForWriteDrain(timeout:.now()+1)
        // Bound a failing fixture too, without relying on the connection's lock.
        shutdown(fixture.peer,SHUT_RDWR)
        if !stateReady { _ = responsive.wait(timeout:.now()+1) }
        if !detachReady { _ = detached.wait(timeout:.now()+1) }
    }
    private static func leaseAndReuseChecks(_ checks: inout [String:Bool]) {
        checks["sessionSocketLeaseSurvivesRetirementUntilDrain"] = false
        checks["sessionNeverStartedDetachClosesDescriptor"] = false
        checks["sessionRetiredACKKickCannotCloseReusedDescriptor"] = false
        let queue = DispatchQueue(label:"dev.getmoth.session.probe-lease"),gate = DispatchSemaphore(value:0)
        queue.async { gate.wait() }
        if let fixture = Fixture(queue:queue) {
            // Exceed the inline-send limit to exercise an outstanding drain.
            fixture.connection.send(UInt8(ascii:"I"),Data(repeating:65,count:8192))
            fixture.connection.detach()
            let pinned = fcntl(fixture.client,F_GETFD) >= 0
            gate.signal()
            let finished = fixture.connection.waitForWriteDrain(timeout:.now()+1)
            queue.sync {} // The outer drain closure has now released its pin.
            checks["sessionSocketLeaseSurvivesRetirementUntilDrain"] = pinned && finished && fcntl(fixture.client,F_GETFD) == -1 && errno == EBADF
            fixture.close()
        } else { gate.signal() }
        guard let fixture = Fixture() else { return }
        defer { fixture.close() }
        var pairs: [[Int32]] = [],replacement: [Int32]?
        DispatchQueue.main.sync {
            fixture.connection.send(UInt8(ascii:"A"),ack(1))
            fixture.connection.detach()
            checks["sessionNeverStartedDetachClosesDescriptor"] = fcntl(fixture.client,F_GETFD) == -1 && errno == EBADF
            // Reuse only a descriptor actually returned to this fixture. Never
            // dup2 over a number another app thread may have acquired.
            for _ in 0..<32 {
                var pair: [Int32] = [-1,-1]
                guard socketpair(AF_UNIX,SOCK_STREAM,0,&pair) == 0 else { break }
                var one: Int32 = 1,timeout = timeval(tv_sec:0,tv_usec:200000)
                for fd in pair {
                    _ = setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,socklen_t(MemoryLayout<Int32>.size))
                    _ = setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
                }
                pairs.append(pair)
                if pair.contains(fixture.client) { replacement = pair;break }
            }
        }
        DispatchQueue.main.sync {} // Executes the stale ACK kick first.
        if let replacement,fcntl(replacement[0],F_GETFD) >= 0,fcntl(replacement[1],F_GETFD) >= 0 {
            let sentinel = Data("descriptor-reuse".utf8)
            let written = sentinel.withUnsafeBytes { Darwin.write(replacement[1],$0.baseAddress,sentinel.count) }
            var bytes = Data(count:sentinel.count)
            let read = bytes.withUnsafeMutableBytes { Darwin.read(replacement[0],$0.baseAddress,sentinel.count) }
            checks["sessionRetiredACKKickCannotCloseReusedDescriptor"] = written == sentinel.count && read == sentinel.count && bytes == sentinel
        }
        pairs.flatMap { $0 }.forEach { Darwin.close($0) }
    }
    private static func eofAndFailureChecks(_ checks: inout [String:Bool]) {
        checks["sessionNaturalEOFTailDoesNotWaitForBlockedWrite"] = false
        checks["sessionWriteFailureRetainsInboundTail"] = false
        let o = UInt8(ascii:"O"),x = UInt8(ascii:"X"),d = UInt8(ascii:"D")
        let bytes = Data("exact-tail".utf8),body = ack(1)+bytes,exit = Data([0,0,0,7])
        if let fixture = Fixture(smallBuffer:true) {
            defer { fixture.close() }
            fixture.connection.send(UInt8(ascii:"I"),Data(repeating:65,count:1024*1024))
            let blocked = waitUntil(timeout:1,{ PseudoTerminalHelpers.availableBytes(fd:fixture.peer).size > 0 })
            let trace = observe(fixture)
            let sent = send(fixture.peer,o,body) && send(fixture.peer,x,exit)
            shutdown(fixture.peer,SHUT_WR)
            checks["sessionNaturalEOFTailDoesNotWaitForBlockedWrite"] = blocked && sent &&
                trace.disconnected.wait(timeout:.now()+0.5) == .success && trace.matches([o,x,d],bytes)
            shutdown(fixture.peer,SHUT_RDWR)
            _ = fixture.connection.waitForWriteDrain(timeout:.now()+1)
        }
        if let fixture = Fixture() {
            defer { fixture.close() }
            let trace = observe(fixture)
            shutdown(fixture.peer,SHUT_RD)
            fixture.connection.send(UInt8(ascii:"I"),Data("write-fails".utf8))
            let failed = fixture.connection.waitForWriteDrain(timeout:.now()+1)
            let sent = send(fixture.peer,o,body) && send(fixture.peer,x,exit)
            shutdown(fixture.peer,SHUT_WR)
            checks["sessionWriteFailureRetainsInboundTail"] = failed && sent &&
                trace.disconnected.wait(timeout:.now()+1) == .success && trace.matches([o,x,d],bytes)
        }
    }
}

/// Integration probe for the real AppKit client and terminal core. Only used by --self-test.
final class SessionRecoveryProbe {
    var results: [String:Bool] = [:]
    var finished = false
    private var probeWindows: [NSWindow] = []
    private func mount(_ pane: Pane) {
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:800,height:500),styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false; window.contentView = pane; pane.layoutSubtreeIfNeeded(); probeWindows.append(window)
    }
    private var first: Pane?
    private var recovered: Pane?
    private var id: String?
    private var originalPID: Int32 = 0
    private var replayBellCount = 0
    private var firstHadOutput = false
    private var config = Configuration()
    private static let names = ["recoveryClientStartsRealPTY","recoveryKeepsOriginalProcess","recoveryReplaysOutputAndAttributes","recoveryReplaysSixelImages","recoveryDoesNotReplayBells","recoveryAcceptsInputAndResize","recoveryRetainsRealExitStatus","recoveryBulkOutputIsExact","recoveryBulkTailPrecedesExit","recoveryBulkSequencesIncrease","recoveryLayoutRoundTripsSessions","namedLayoutsDoNotAttachRecoverySessions"]
    static func start() -> SessionRecoveryProbe {
        let probe = SessionRecoveryProbe(); names.forEach { probe.results[$0] = false }; DispatchQueue.main.async { probe.run() }; return probe
    }
    private func waitUntil(timeout: Double,condition: @escaping () -> Bool,completion: @escaping (Bool) -> Void) {
        let deadline = ProcessInfo.processInfo.systemUptime+timeout
        func poll() { if condition() { completion(true) } else if ProcessInfo.processInfo.systemUptime >= deadline { completion(false) } else { DispatchQueue.main.asyncAfter(deadline:.now()+0.03) { poll() } } }
        poll()
    }
    private func text(_ pane: Pane) -> String { pane.terminal.getTerminal().exportPlainText() }
    private func run() {
        checkpointChecks()
        frameDeliveryChecks()
        SessionWritePumpProbe.run { checks in
            self.results.merge(checks) { _,new in new }
            self.deliveryLifecycleChecks { self.runPTY() }
        }
    }
    private func checkpointChecks() {
        // Drive the one-shot timer directly. No shell or manifest is needed.
        let app = App()
        let tab = SavedTab(root:.split(vertical:true,fraction:0.5,first:.pane,second:.pane),activePane:0)
        let workspace = Workspace(config:config,startProcesses:false,saved:tab)
        let controller = TerminalWindowController(application:app,adopting:workspace)
        app.windows = [controller]
        defer {
            app.shuttingDown = true
            app.recoveryTimer?.invalidate()
            controller.window?.close()
        }
        var attempts = 0,activePane = -1
        var failNext = false
        app.startRecoveryCheckpoints { windows in
            attempts += 1
            if failNext { failNext = false; throw CocoaError(.fileWriteUnknown) }
            activePane = try windows[0].workspaces[0].savedTab().activePane
        }
        results["recoveryCleanLayoutHasNoTimer"] = attempts == 1 && activePane == 0 && app.recoveryTimer == nil
        workspace.active = workspace.panes[1]
        let pending = app.recoveryTimer
        controller.profileID = "test-profile"
        controller.windowDidMove(Notification(name:NSWindow.didMoveNotification))
        results["recoveryChangesShareFirstDeadline"] = pending != nil && app.recoveryTimer === pending && attempts == 1
        pending?.fire()
        results["recoveryCheckpointUsesLatestLayout"] = attempts == 2 && activePane == 1 && app.recoveryTimer == nil

        failNext = true
        NotificationCenter.default.post(name:NSSplitView.didResizeSubviewsNotification,object:workspace.root.subviews.first)
        app.recoveryTimer?.fire()
        results["recoveryDividerFailureSchedulesRetry"] = attempts == 3 && app.recoveryError != nil && app.recoveryTimer != nil
        app.recoveryTimer?.fire()
        results["recoveryRetryReturnsToIdle"] = attempts == 4 && app.recoveryError == nil && app.recoveryTimer == nil

        workspace.panes[1].onExit?()
        let exit = app.recoveryTimer
        app.saveRecoveryCheckpoint()
        results["recoveryImmediateSaveCancelsPendingExit"] = exit?.isValid == false && attempts == 5 && app.recoveryTimer == nil
        app.keepingSessions = true
        workspace.active = workspace.panes[0]
        app.saveRecoveryCheckpoint()
        results["recoveryShutdownDoesNotReplaceExplicitSave"] = attempts == 5 && app.recoveryTimer == nil
    }
    private func runPTY() {
        config.closeOnExit = false; config.advanced.loginShell = false
        let pane = Pane(config:config,start:false); mount(pane); first = pane
        // This fixture accepts a tiny fixed command vocabulary, never user commands.
        let image = "\u{1b}Pq\"1;1;4;6#0;2;100;0;0!4~\u{1b}\\".utf8.map { String(format:"\\%03o",Int($0)) }.joined()
        let bulk = "/usr/bin/awk 'BEGIN { for(i=0;i<8192;i++) printf \"%08d abcdefg\\n\", i }'; printf RECOVERY_BULK_FINAL"
        let script = "stty -echo; printf 'READY:%s\\n' $$; sleep 0.4; printf '\\033[31mOFFLINE_RED\\033[0m\\007\\n'; printf '\(image)'; while IFS= read -r line; do case \"$line\" in size) printf 'SIZE:'; stty size;; quit) \(bulk); exit 7;; esac; done"
        do {
            let connection = try SessionRecovery.launch(shell:"/bin/sh",args:["-c",script],environment:ShellEnvironment.session(),directory:FileManager.default.temporaryDirectory.path,rows:24,cols:80)
            id = connection.id; pane.terminal.beginSession(connection)
            self.waitUntil(timeout:4,condition:{ self.text(pane).contains("READY:") && !pane.terminal.replayingSession }) { ready in
                self.results["recoveryClientStartsRealPTY"] = ready && pane.terminal.process.shellPid > 0
                guard ready else { print("Recovery ready timeout:",self.text(pane),"replaying:",pane.terminal.replayingSession,"pid:",pane.terminal.process.shellPid); self.stop(); return }
                self.originalPID = pane.terminal.process.shellPid; self.firstHadOutput = self.text(pane).contains("OFFLINE_RED")
                connection.detach()
                DispatchQueue.main.asyncAfter(deadline:.now()+0.65) { self.reattach() }
            }
        } catch { print("Recovery probe:",error); stop() }
    }
    private func frameDeliveryChecks() {
        func wire(_ type: UInt8,_ body: Data) -> Data {
            var result = Data([type]), count = UInt32(body.count).bigEndian
            withUnsafeBytes(of:&count) { result.append(contentsOf:$0) }
            result.append(body); return result
        }
        func output(_ sequence: UInt64,_ bytes: Data) -> Data {
            var value = sequence.bigEndian
            var body = withUnsafeBytes(of:&value) { Data($0) }
            body.append(bytes); return body
        }
        func writeAll(_ fd: Int32,_ bytes: Data) -> Bool {
            var offset = 0
            while offset < bytes.count {
                let n = bytes.withUnsafeBytes { Darwin.write(fd,$0.baseAddress!.advanced(by:offset),bytes.count-offset) }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }; offset += n
            }
            return true
        }
        func withFrames(_ bytes: Data,_ check: (Int32,Int32) -> Bool) -> Bool {
            var sockets: [Int32] = [-1,-1]
            guard socketpair(AF_UNIX,SOCK_STREAM,0,&sockets) == 0 else { return false }
            defer { sockets.forEach { Darwin.close($0) } }
            var capacity: Int32 = 512*1024, timeout = timeval(tv_sec:0,tv_usec:200000)
            // Preload complete fixtures deterministically; timeouts turn an
            // accidental attempt to gather a partial frame into a failed check.
            guard setsockopt(sockets[1],SOL_SOCKET,SO_SNDBUF,&capacity,socklen_t(MemoryLayout<Int32>.size)) == 0,
                  setsockopt(sockets[0],SOL_SOCKET,SO_RCVBUF,&capacity,socklen_t(MemoryLayout<Int32>.size)) == 0 else { return false }
            for fd in sockets {
                guard setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size)) == 0,
                      setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size)) == 0 else { return false }
            }
            guard writeAll(sockets[1],bytes) else { return false }
            return check(sockets[0],sockets[1])
        }
        func matches(_ fd: Int32,_ type: UInt8,_ body: Data) -> Bool {
            guard let actual = SessionConnection.readDelivery(from:fd) else { return false }
            return actual.0 == type && actual.1 == body
        }
        let o = UInt8(ascii:"O"), x = UInt8(ascii:"X")
        let first = output(1,Data([0xf0,0x9f])), second = output(2,Data([0x98,0x80]))
        results["sessionReadyOutputFramesCoalesceWithFinalSequence"] = withFrames(wire(o,first)+wire(o,second)) { fd,_ in
            matches(fd,o,output(2,Data([0xf0,0x9f,0x98,0x80])))
        }
        results["sessionTrickleDoesNotWaitForAnotherFrame"] = withFrames(wire(o,first)) { fd,_ in matches(fd,o,first) }
        let next = wire(o,second)
        results["sessionPartialNextHeaderRemainsUnread"] = withFrames(wire(o,first)+next.prefix(3)) { fd,_ in
            matches(fd,o,first) && PseudoTerminalHelpers.availableBytes(fd:fd).size == 3
        }
        results["sessionPartialNextBodyRemainsUnread"] = withFrames(wire(o,first)+next.dropLast()) { fd,_ in
            matches(fd,o,first) && PseudoTerminalHelpers.availableBytes(fd:fd).size == next.count-1
        }
        results["sessionOutputDoesNotCrossControlOrReplayFrames"] = ["H","R","P","E","X","Q"].allSatisfy { name in
            let type = name.utf8.first!, body = type == UInt8(ascii:"P") ? output(9,Data("replay".utf8)) : Data("control".utf8)
            return withFrames(wire(o,first)+wire(type,body)+wire(o,second)) { fd,_ in
                matches(fd,o,first) && matches(fd,type,body) && matches(fd,o,second)
            }
        }
        let hundred = Data(repeating:65,count:100*1024), eighty = Data(repeating:66,count:80*1024)
        results["sessionCombinedDeliveryStaysWithin256KiB"] = withFrames(wire(o,output(1,hundred))+wire(o,output(2,hundred))+wire(o,output(3,eighty))) { fd,_ in
            matches(fd,o,output(2,hundred+hundred)) && matches(fd,o,output(3,eighty))
        }
        let large = output(4,Data(repeating:67,count:300*1024))
        results["sessionFirstLargeLegalFrameRemainsWhole"] = withFrames(wire(o,large)+wire(o,second)) { fd,_ in matches(fd,o,large) && matches(fd,o,second) }
        var many = Data()
        for sequence in 1...100 { many.append(wire(o,output(UInt64(sequence),Data([65])))) }
        results["sessionOutputGatherHasFiniteFrameBudget"] = withFrames(many) { fd,_ in
            matches(fd,o,output(64,Data(repeating:65,count:64))) && matches(fd,o,output(100,Data(repeating:65,count:36)))
        }
        let malformed = Data(repeating:0,count:7)
        results["sessionMalformedOutputPrefixIsNotMerged"] = withFrames(wire(o,first)+wire(o,malformed)+wire(o,second)) { fd,_ in
            matches(fd,o,first) && matches(fd,o,malformed) && matches(fd,o,second)
        }
        results["sessionGatheredTailPrecedesExitAndEOF"] = withFrames(wire(o,first)+wire(o,second)+wire(x,Data([0,0,0,7]))) { fd,writer in
            shutdown(writer,SHUT_WR)
            return matches(fd,o,output(2,Data([0xf0,0x9f,0x98,0x80]))) && matches(fd,x,Data([0,0,0,7])) && SessionConnection.readDelivery(from:fd) == nil
        }
        results["sessionOversizedFrameStillRejected"] = withFrames(Data([o,0,16,0,1])) { fd,_ in SessionConnection.readDelivery(from:fd) == nil }
    }
    private func deliveryLifecycleChecks(completion: @escaping () -> Void) {
        let names = ["sessionReadAheadStopsAtByteBudget","sessionQueuedTailSurvivesNaturalEOF","sessionReadAheadPreservesControlThenDisconnectOrder","sessionDetachSuppressesQueuedDeliveries","sessionCallbackCanSendAndDetachWithoutDeadlock"]
        names.forEach { results[$0] = false }
        func wire(_ type: UInt8,_ body: Data) -> Data {
            var data = Data([type]), count = UInt32(body.count).bigEndian
            withUnsafeBytes(of:&count) { data.append(contentsOf:$0) }; data.append(body); return data
        }
        func output(_ sequence: UInt64,_ bytes: Data) -> Data {
            var value = sequence.bigEndian
            var data = withUnsafeBytes(of:&value) { Data($0) }; data.append(bytes); return data
        }
        func fixture(_ data: Data) -> (SessionConnection,Int32,Int32)? {
            var sockets: [Int32] = [-1,-1], capacity: Int32 = 512*1024
            var timeout = timeval(tv_sec:0,tv_usec:200000)
            guard socketpair(AF_UNIX,SOCK_STREAM,0,&sockets) == 0 else { return nil }
            guard setsockopt(sockets[1],SOL_SOCKET,SO_SNDBUF,&capacity,socklen_t(MemoryLayout<Int32>.size)) == 0,
                  setsockopt(sockets[0],SOL_SOCKET,SO_RCVBUF,&capacity,socklen_t(MemoryLayout<Int32>.size)) == 0,
                  setsockopt(sockets[1],SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size)) == 0 else { sockets.forEach { Darwin.close($0) }; return nil }
            var offset = 0
            while offset < data.count {
                let count = data.withUnsafeBytes { Darwin.write(sockets[1],$0.baseAddress!.advanced(by:offset),data.count-offset) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { sockets.forEach { Darwin.close($0) }; return nil }; offset += count
            }
            return (SessionConnection(probeDescriptor:sockets[0]),sockets[0],sockets[1])
        }
        func readerConsumed(_ fd: Int32,leaving count: Int) -> Bool {
            // Deliberately hold the main queue until the reader has filled its
            // byte budget; later controls must stay in the socket. This wait exists
            // only in the probe, never in production gathering or scheduling.
            let deadline = ProcessInfo.processInfo.systemUptime+1
            repeat {
                let available = PseudoTerminalHelpers.availableBytes(fd:fd)
                if available.status == 0,available.size == count { return true }
                Thread.sleep(forTimeInterval:0.001)
            } while ProcessInfo.processInfo.systemUptime < deadline
            return false
        }
        let o = UInt8(ascii:"O"), r = UInt8(ascii:"R"), x = UInt8(ascii:"X"), d = UInt8(ascii:"D")
        let payload = Data(repeating:65,count:50000)
        var outputFrames = Data(),expectedOutput = Data(),expectedFirstOutput = Data()
        for sequence in 1...9 {
            let bytes = Data(repeating:UInt8(64+sequence),count:payload.count)
            outputFrames.append(wire(o,output(UInt64(sequence),bytes)));expectedOutput.append(bytes)
            if sequence <= 5 { expectedFirstOutput.append(bytes) }
        }
        // Five frames (250 KiB) and then four (200 KiB) fill the two
        // outstanding deliveries. The resize and exit must remain unread.
        let resize = wire(r,Data(repeating:0,count:8)), exit = wire(x,Data([0,0,0,7]))
        func callbackDetachCheck() {
            guard let (connection,_,writer) = fixture(wire(o,output(1,Data("prompt".utf8)))) else { completion(); return }
            var delivered = 0
            connection.received = { type,_ in
                guard type == o else { return }
                delivered += 1
                connection.send(UInt8(ascii:"I"),Data("reply".utf8)); connection.detach()
                DispatchQueue.main.async {
                    self.results["sessionCallbackCanSendAndDetachWithoutDeadlock"] = delivered == 1
                    connection.received = nil; Darwin.close(writer); completion()
                }
            }
            connection.start()
        }
        func explicitDetachCheck() {
            guard let (connection,reader,writer) = fixture(outputFrames) else { callbackDetachCheck(); return }
            var callbacks = 0
            connection.received = { _,_ in callbacks += 1 }
            connection.start()
            let queued = readerConsumed(reader,leaving:0)
            connection.detach()
            DispatchQueue.main.async {
                self.results["sessionDetachSuppressesQueuedDeliveries"] = queued && callbacks == 0
                connection.received = nil; Darwin.close(writer); callbackDetachCheck()
            }
        }
        guard let (connection,reader,writer) = fixture(outputFrames+resize+exit) else { explicitDetachCheck(); return }
        var types: [UInt8] = [], captured = Data(),retainedOutput: ArraySlice<UInt8>?
        let receive: (UInt8,Data) -> Void = { type,body in
            types.append(type)
            if type == o { captured.append(contentsOf:body.dropFirst(8)) }
            if type == d {
                self.results["sessionQueuedTailSurvivesNaturalEOF"] = captured == expectedOutput
                self.results["sessionReadAheadPreservesControlThenDisconnectOrder"] = types == [o,o,r,x,d]
                self.results["sessionOutputSliceOwnsBytesAcrossLaterReads"] = retainedOutput.map { Data($0.dropFirst(8)) == expectedFirstOutput } ?? false
                connection.received = nil;connection.receivedOutput = nil; Darwin.close(writer); explicitDetachCheck()
            }
        }
        connection.received = receive
        connection.receivedOutput = { type,body in
            if retainedOutput == nil { retainedOutput = body }
            receive(type,Data(body))
        }
        shutdown(writer,SHUT_WR)
        connection.start()
        results["sessionReadAheadStopsAtByteBudget"] = readerConsumed(reader,leaving:resize.count+exit.count)
    }
    private func reattach() {
        guard let id else { return }
        do {
            let pane = Pane(config:config,start:false); mount(pane); recovered = pane
            pane.terminal.onBell = { [weak self] in self?.replayBellCount += 1 }
            pane.terminal.beginSession(try SessionRecovery.connect(id))
            self.results["recoveryHidesIntermediateReplay"] = pane.terminal.isHidden && !pane.recoveryIndicator.isHidden && pane.terminal.readOnly && !pane.terminal.acceptsFirstResponder
            self.waitUntil(timeout:4,condition:{ !pane.terminal.replayingSession && self.text(pane).contains("OFFLINE_RED") }) { ready in
                self.results["recoveryRevealsReadyInput"] = ready && !pane.terminal.isHidden && pane.recoveryIndicator.isHidden && !pane.terminal.readOnly && pane.terminal.acceptsFirstResponder
                self.results["recoveryKeepsOriginalProcess"] = ready && pane.terminal.process.shellPid == self.originalPID && pane.terminal.process.running
                var red = false
                for row in 0..<pane.terminal.getTerminal().rows { for col in 0..<pane.terminal.getTerminal().cols { if pane.terminal.getTerminal().getCharData(col:col,row:row)?.attribute.fg == .ansi256(code:1) { red = true } } }
                self.results["recoveryReplaysOutputAndAttributes"] = ready && self.text(pane).contains("READY:\(self.originalPID)") && red
                self.results["recoveryReplaysSixelImages"] = pane.terminal.getTerminal().buffer.hasAnyImages
                self.results["recoveryDoesNotReplayBells"] = self.replayBellCount == 0
                pane.terminal.process.resize(rows:31,cols:93); pane.terminal.send(txt:"size\r")
                self.waitUntil(timeout:3,condition:{ self.text(pane).contains("SIZE:31 93") }) { resized in
                    self.results["recoveryAcceptsInputAndResize"] = resized
                    let expected = Data(((0..<8192).map { String(format:"%08d abcdefg\r\n",$0) }.joined()+"RECOVERY_BULK_FINAL").utf8)
                    var captured = Data(), bytesAtExit: Data?
                    var lastSequence: UInt64?, increasingSequences = true
                    let connection = pane.terminal.session
                    let receive = connection?.received
                    let receiveOutput = connection?.receivedOutput
                    connection?.receivedOutput = { type,bytes in
                        if type == UInt8(ascii:"O"),bytes.count >= 8 {
                            let sequence = bytes.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                            if let lastSequence,sequence <= lastSequence { increasingSequences = false }
                            lastSequence = sequence;captured.append(contentsOf:bytes.dropFirst(8))
                        }
                        receiveOutput?(type,bytes)
                    }
                    connection?.received = { type,data in
                        if type == UInt8(ascii:"O"),data.count >= 8 {
                            let sequence = data.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                            if let lastSequence,sequence <= lastSequence { increasingSequences = false }
                            lastSequence = sequence
                            captured.append(contentsOf:data.dropFirst(8))
                        } else if type == UInt8(ascii:"X") { bytesAtExit = captured }
                        receive?(type,data)
                    }
                    pane.terminal.send(txt:"quit\r")
                    self.waitUntil(timeout:5,condition:{ pane.ended }) { ended in
                        self.results["recoveryRetainsRealExitStatus"] = ended && !pane.terminal.process.running && pane.title == "Exited · 7"
                        self.results["recoveryBulkOutputIsExact"] = expected.count > 65536 && captured == expected
                        self.results["recoveryBulkTailPrecedesExit"] = ended && bytesAtExit == expected
                        self.results["recoveryBulkSequencesIncrease"] = lastSequence != nil && increasingSequences
                        self.checkLayout(); self.stop()
                    }
                }
            }
        } catch { print("Recovery reconnect probe:",error); stop() }
    }
    private func checkLayout() {
        do {
            let tab = SavedTab(root:.split(vertical:true,fraction:0.4,first:.pane,second:.pane),activePane:1,sessions:[UUID().uuidString,UUID().uuidString])
            let layout = SavedWindowLayout(name:"Recovery Fixture",tabs:[tab],activeTab:0,width:900,height:600)
            let data = try JSONEncoder().encode(layout), again = try JSONDecoder().decode(SavedWindowLayout.self,from:data)
            results["recoveryLayoutRoundTripsSessions"] = again.tabs[0].sessions == tab.sessions && again.tabs[0].activePane == 1
            let url = SessionRecovery.directory.appendingPathComponent("named-layout-test.json")
            try WindowLayoutStore.save(layout,to:url)
            results["namedLayoutsDoNotAttachRecoverySessions"] = try WindowLayoutStore.load(from:url).first?.tabs.first?.sessions == nil
        } catch { print("Recovery layout probe:",error) }
    }
    func stop() { finished = true; if recovered == nil { first?.stop() } else { first?.terminal.session?.detach() }; recovered?.stop(); if recovered == nil,let id,let connection = try? SessionRecovery.connect(id) { connection.send(UInt8(ascii:"T")); connection.start() }; if let id { SessionRecovery.removeRecord(id) }; first = nil; recovered = nil; probeWindows.forEach { $0.close() }; probeWindows.removeAll() }
}

/// Explicit, isolated crash/relaunch fixture. It cannot select the user's config folder.
enum RecoveryHostFixture {
    static var root: URL? {
        guard CommandLine.arguments.contains("--recovery-test-host"),let path = ProcessInfo.processInfo.environment["MOTH_RECOVERY_TEST_ROOT"] else { return nil }
        let url = URL(fileURLWithPath:path).standardizedFileURL.resolvingSymlinksInPath()
        guard url.path.hasPrefix("/private/tmp/moth-recovery-host-") || url.path.hasPrefix("/tmp/moth-recovery-host-") else { return nil }
        return url
    }
    static func run(_ app: App) {
        guard let root else { return }
        if ProcessInfo.processInfo.environment["MOTH_RECOVERY_TEST_FOCUS"] == "1" { NewWindowFocusChecks(app:app,root:root).run();return }
        try? Data("Fixture started: \(app.windows.count) windows".utf8).write(to:root.appendingPathComponent("diagnostics.txt"))
        let expectedURL = root.appendingPathComponent("expected.json")
        if !FileManager.default.fileExists(atPath:expectedURL.path) {
            guard let first = app.active else { exit(3) }
            first.content.layoutSubtreeIfNeeded(); first.workspace.split(vertical:true,config:first.config)
            first.workspace.root.layoutSubtreeIfNeeded(); first.workspace.split(vertical:false,config:first.config)
            if ProcessInfo.processInfo.environment["MOTH_RECOVERY_TEST_PANES"]=="9" {
                first.window?.setContentSize(NSSize(width:1500,height:1000));first.content.layoutSubtreeIfNeeded()
                while first.workspace.panes.count<9 {
                    first.workspace.root.layoutSubtreeIfNeeded()
                    let candidates=first.workspace.panes.filter{$0.bounds.width>=420 || $0.bounds.height>=280}
                    guard let pane=candidates.max(by:{$0.bounds.width*$0.bounds.height < $1.bounds.width*$1.bounds.height}) else { exit(9) }
                    first.workspace.active=pane
                    let vertical=pane.bounds.width>=420 && (pane.bounds.height<280 || pane.bounds.width/420 >= pane.bounds.height/280)
                    first.workspace.split(vertical:vertical,config:first.config)
                }
            }
            let expectedPaneCount=first.workspace.panes.count+2
            first.newTab(nil); first.selectTab(at:0); app.newWindow(nil)
            let panes = app.windows.flatMap(\.workspaces).flatMap(\.orderedPanes)
            wait(deadline:ProcessInfo.processInfo.systemUptime+8,condition:{ panes.allSatisfy { $0.terminal.process.shellPid > 0 && !$0.terminal.replayingSession && $0.terminal.getTerminal().exportPlainText().contains("moth-test$") } }) { ready in
                guard ready,panes.count == expectedPaneCount else {
                    let report = panes.map { "pid=\($0.terminal.process.shellPid) replay=\($0.terminal.replayingSession) text=\($0.terminal.getTerminal().exportPlainText())" }.joined(separator:"\n")
                    try? Data("Pane count=\(panes.count) ready=\(ready)\n\(report)".utf8).write(to:root.appendingPathComponent("diagnostics.txt")); exit(4)
                }
                for pane in panes { pane.terminal.send(txt:"stty -echo; printf 'RECOVERY_READY:%s\\n' $$; sleep 2; printf 'RECOVERY_AFTER_DISCONNECT\\n'\r") }
                wait(deadline:ProcessInfo.processInfo.systemUptime+5,condition:{ panes.allSatisfy { $0.terminal.getTerminal().exportPlainText().contains("RECOVERY_READY:\($0.terminal.process.shellPid)") } }) { ready in
                    guard ready else { exit(5) }
                    do {
                        if ProcessInfo.processInfo.environment["MOTH_RECOVERY_TEST_MAXIMIZED"]=="1" { first.workspace.toggleMaximizePane() }
                        try SessionRecovery.save(app.windows)
                        let json: [String:Any] = ["app":getpid(),"splitPanes":first.workspace.panes.count,"shells":panes.map { $0.terminal.process.shellPid },"sessions":panes.compactMap { $0.terminal.session?.id },"paneIDs":panes.map { $0.id.uuidString }]
                        try JSONSerialization.data(withJSONObject:json,options:[.sortedKeys]).write(to:expectedURL,options:.atomic)
                        if ProcessInfo.processInfo.environment["MOTH_RECOVERY_TEST_UPDATE"] == "1" {
                            app.updateWillRelaunch()
                            app.updateRelaunchPrompt = { _ in app.updateCycleDidFinish(); return .alertFirstButtonReturn }
                            let abortedUpdateReply = app.applicationShouldTerminate(NSApp)
                            app.updateWillRelaunch()
                            var offeredKeep = false
                            app.updateRelaunchPrompt = { alert in
                                offeredKeep = alert.buttons.map(\.title) == ["Keep Sessions & Relaunch","End Sessions & Relaunch","Cancel"]
                                return .alertThirdButtonReturn
                            }
                            let reply = app.applicationShouldTerminate(NSApp)
                            let cancelled: [String:Bool] = [
                                "updateOffersSessionPreservation":offeredKeep,
                                "abortedUpdateDoesNotQuitOrDetach":abortedUpdateReply == .terminateCancel && !app.keepingSessions && !app.shuttingDown,
                                "cancelUpdateLeavesAppOpen":reply == .terminateCancel && !app.keepingSessions && !app.shuttingDown,
                                "cancelUpdateKeepsSessionsConnected":panes.allSatisfy { $0.terminal.process.running && $0.terminal.session != nil && !$0.terminal.readOnly },
                                "cancelUpdateDoesNotSetAutomaticRecoveryIntent":try SessionRecovery.load()?.resumeAfterUpdate != true
                            ]
                            try JSONSerialization.data(withJSONObject:cancelled,options:[.sortedKeys]).write(to:root.appendingPathComponent("update-cancel-results.json"),options:.atomic)
                            guard cancelled.values.allSatisfy({ $0 }) else { exit(8) }
                            app.updateRelaunchPrompt = { _ in .alertFirstButtonReturn }
                            NSApp.terminate(nil)
                        }
                    } catch { print(error); exit(6) }
                }
            }
        } else {
            let panes = app.windows.flatMap(\.workspaces).flatMap(\.orderedPanes)
            wait(deadline:ProcessInfo.processInfo.systemUptime+8,condition:{ panes.allSatisfy { !$0.terminal.replayingSession && $0.terminal.getTerminal().exportPlainText().contains("RECOVERY_AFTER_DISCONNECT") } }) { ready in
                do {
                    let expected = try JSONSerialization.jsonObject(with:Data(contentsOf:expectedURL)) as! [String:Any]
                    let pids = (expected["shells"] as! [NSNumber]).map(\.int32Value)
                    var checks: [String:Bool] = [
                        "fullAppRelaunchKeepsPaneControlIDs":panes.map { $0.id.uuidString } == expected["paneIDs"] as? [String],
                        "fullAppRelaunchKeepsOriginalShells":ready && panes.map { $0.terminal.process.shellPid } == pids,
                        "fullAppRelaunchKeepsTabsAndNestedSplits":app.windows.count == 2 && app.windows[0].workspaces.count == 2 && app.windows[0].workspaces[0].panes.count == (expected["splitPanes"] as? Int ?? 3) && app.windows[0].index == 0,
                        "fullAppRelaunchKeepsTerminalHistory":ready && panes.allSatisfy { $0.terminal.getTerminal().exportPlainText().contains("RECOVERY_READY:\($0.terminal.process.shellPid)") },
                        "fullAppRelaunchDoesNotDuplicateSessions":panes.compactMap { $0.terminal.session?.id } == expected["sessions"] as? [String],
                        "fullAppRelaunchRevealsReadyPanes":ready && panes.allSatisfy { !$0.terminal.isHidden && $0.recoveryIndicator.isHidden && !$0.terminal.readOnly },
                        "fullAppRelaunchFocusesRecoveredPane":app.active.map { $0.window?.firstResponder === $0.workspace.active.terminal } ?? false
                    ]
                    if ProcessInfo.processInfo.environment["MOTH_RECOVERY_TEST_UPDATE"] == "1" {
                        checks["plannedUpdateRecoveryIntentIsConsumed"] = try SessionRecovery.load()?.resumeAfterUpdate != true
                        app.updateWillRelaunch()
                        app.updateRelaunchPrompt = { _ in .alertSecondButtonReturn }
                    }
                    let keeping = FileManager.default.fileExists(atPath:root.appendingPathComponent("keep-request").path)
                    try JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent(keeping ? "kept-results.json" : "results.json"),options:.atomic)
                    if keeping { try FileManager.default.removeItem(at:root.appendingPathComponent("keep-request")); app.quitKeepingSessions(nil); return }
                } catch { print(error); exit(7) }
                NSApp.terminate(nil)
            }
        }
    }
    private static func wait(deadline: Double,condition: @escaping () -> Bool,completion: @escaping (Bool) -> Void) {
        if condition() { completion(true) } else if ProcessInfo.processInfo.systemUptime >= deadline { completion(false) } else { DispatchQueue.main.asyncAfter(deadline:.now()+0.05) { wait(deadline:deadline,condition:condition,completion:completion) } }
    }
}

/// Uses real session helpers and native window key delivery, never the user's data.
private final class NewWindowFocusChecks {
    let app:App;let root:URL
    var checks:[String:Bool]=[:]
    init(app:App,root:URL){self.app=app;self.root=root}
    func wait(_ condition:@escaping ()->Bool,_ done:@escaping (Bool)->Void){
        let deadline=ProcessInfo.processInfo.systemUptime+4
        func poll(){if condition(){done(true)}else if ProcessInfo.processInfo.systemUptime>=deadline{done(false)}else{DispatchQueue.main.asyncAfter(deadline:.now()+0.01){poll()}}}
        poll()
    }
    func finish(){
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("focus-results.json"),options:.atomic)
        app.config.closeConfirmation.enabled=false
        NSApp.terminate(nil)
    }
    func type(_ text:String,in controller:TerminalWindowController){
        for character in text {
            let value=String(character),code:UInt16=character=="\r" ? 36:0
            let event=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:controller.window!.windowNumber,context:nil,characters:value,charactersIgnoringModifiers:value,isARepeat:false,keyCode:code)!
            NSApp.sendEvent(event)
        }
    }
    func run(){
        wait({NSApp.isActive && self.app.windows.last?.window?.isKeyWindow==true}){ [self] active in
            checks["initialLaunchFocusesWithoutClick"] = active && app.windows.last?.window?.firstResponder === app.windows.last?.workspace.active.terminal
            open(0)
        }
    }
    func open(_ index:Int){
        guard index<3 else {finish();return}
        let prior=app.windows.last!
        let event=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:0,windowNumber:prior.window!.windowNumber,context:nil,characters:"n",charactersIgnoringModifiers:"n",isARepeat:false,keyCode:45)!
        let count=app.windows.count
        checks["commandNCreatesWindow_\(index)"]=NSApp.mainMenu?.performKeyEquivalent(with:event)==true && app.windows.count==count+1
        guard app.windows.count==count+1 else{finish();return}
        let target=app.windows.last!,terminal=app.windows.last!.workspace.active.terminal
        checks["helperStartupAcceptsInputImmediately_\(index)"] = terminal.session != nil && !terminal.readOnly && terminal.acceptsFirstResponder && !terminal.isHidden
        type("printf '\\nFOCUS_INPUT_\(index)\\n'\r",in:target)
        wait({terminal.getTerminal().exportPlainText().components(separatedBy:"\n").contains("FOCUS_INPUT_\(index)")}){ [self] typed in
            checks["firstKeystrokesReachNewShell_\(index)"]=typed
            checks["newWindowRetainsNativeFocus_\(index)"]=target.window?.isKeyWindow==true && target.window?.firstResponder === terminal && terminal.hasFocus
            open(index+1)
        }
    }
}

/// Explicitly detached sessions are kept separate from automatic crash recovery.
enum DetachedSessionStore {
    struct Entry: Codable {
        var id: String
        var name: String
        var profileID: String?
        var detachedAt: Date
    }
    static var url: URL { SessionRecovery.directory.appendingPathComponent("detached.json") }
    static func load() throws -> [Entry] {
        guard FileManager.default.fileExists(atPath:url.path) else { return [] }
        let data = try Data(contentsOf:url)
        guard data.count <= 1024*1024 else { throw Configuration.invalid(localized("The detached session list is too large.")) }
        let entries = try JSONDecoder().decode([Entry].self,from:data)
        guard entries.count <= 1000,Set(entries.map(\.id)).count == entries.count,entries.allSatisfy({ UUID(uuidString:$0.id) != nil && !$0.name.isEmpty && $0.name.count <= 120 }) else { throw Configuration.invalid(localized("The detached session list is invalid.")) }
        return entries
    }
    static func write(_ entries: [Entry]) throws {
        guard entries.count <= 1000 else { throw Configuration.invalid(localized("The detached session limit has been reached.")) }
        try SessionRecovery.privateDirectory(SessionRecovery.directory)
        try JSONEncoder().encode(entries).write(to:url,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
    }
    static func add(_ entry: Entry) throws {
        var entries = try load()
        guard !entries.contains(where: { $0.id == entry.id }) else { throw Configuration.invalid(localized("This session is already detached.")) }
        entries.append(entry); try write(entries)
    }
    static func remove(_ id: String) throws { try write(load().filter { $0.id != id }) }
    static func entry(_ id: String?) throws -> Entry {
        guard let id,let entry = try load().first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else { throw Configuration.invalid(localized("No detached session matches that ID. Run list-sessions for available sessions.")) }
        return entry
    }
    static func excluding(_ ids: Set<String>,from windows: [SessionRecovery.Window]) -> [SessionRecovery.Window] {
        windows.compactMap { window in
            var window = window,kept: [Int] = [],tabs: [SavedTab] = []
            for (index,tab) in window.layout.tabs.enumerated() {
                if let tab = tab.removingSessions(ids) { kept.append(index); tabs.append(tab) }
            }
            guard !tabs.isEmpty else { return nil }
            window.layout.activeTab = kept.firstIndex(of:window.layout.activeTab) ?? min(kept.filter { $0 < window.layout.activeTab }.count,kept.count-1)
            window.layout.tabs = tabs; return window
        }
    }
    static func end(_ entry: Entry) throws {
        let recordURL = try SessionRecovery.recordURL(entry.id)
        if FileManager.default.fileExists(atPath:recordURL.path) {
            let record = try JSONDecoder().decode(SessionRecovery.Record.self,from:Data(contentsOf:recordURL))
            guard record.id == entry.id,URL(fileURLWithPath:record.socket).lastPathComponent == entry.id else { throw Configuration.invalid(localized("Invalid session endpoint.")) }
            guard moth_session_end(record.socket) == 0 || errno == ENOENT || errno == ECONNREFUSED else { throw Configuration.invalid(localized("The session could not be ended.")) }
            SessionRecovery.removeRecord(entry.id)
        }
        try remove(entry.id)
    }
}

extension SavedTab {
    func removingSessions(_ excluded: Set<String>) -> SavedTab? {
        guard let sessions else { return self }
        var index = 0,kept: [Int] = []
        func prune(_ node: SavedSplit) -> SavedSplit? {
            switch node {
            case let .split(vertical,fraction,a,b):
                let first = prune(a),second = prune(b)
                if let first,let second { return .split(vertical:vertical,fraction:fraction,first:first,second:second) }
                return first ?? second
            default:
                let current = index; index += 1
                guard current < sessions.count,!excluded.contains(sessions[current]) else { return nil }
                kept.append(current); return node
            }
        }
        guard let root = prune(root) else { return nil }
        let active = kept.firstIndex(of:activePane) ?? min(kept.filter { $0 < activePane }.count,kept.count-1)
        return SavedTab(root:root,activePane:active,sessions:kept.map { sessions[$0] })
    }
}

extension App {
    func detachSession(_ pane: Pane,in window: TerminalWindowController,workspace: Workspace,name: String? = nil) throws -> DetachedSessionStore.Entry {
        guard let connection = pane.terminal.session,workspace.inputPanes.contains(where: { $0 === pane }) else { throw Configuration.invalid(localized("This session cannot be detached. Enable session persistence in Advanced settings before creating the session.")) }
        let title = (name ?? pane.title).trimmingCharacters(in:.whitespacesAndNewlines)
        guard !title.isEmpty,title.count <= 120 else { throw Configuration.invalid(localized("Choose a session name between 1 and 120 characters.")) }
        guard connection.drainInputBeforeDetaching() else { throw Configuration.invalid(localized("Input is still being sent to this session. Try detaching again shortly.")) }
        let entry = DetachedSessionStore.Entry(id:connection.id,name:title,profileID:window.profileID,detachedAt:Date())
        try DetachedSessionStore.add(entry)
        pane.releaseSessionConnection()
        window.removeSession(pane,from:workspace)
        saveRecoveryCheckpoint(); buildMenu()
        return entry
    }
    func attachSession(_ entry: DetachedSessionStore.Entry) throws -> TerminalWindowController {
        guard !windows.flatMap(\.workspaces).flatMap(\.panes).contains(where: { $0.terminal.session?.id == entry.id }) else { throw Configuration.invalid(localized("This session is already attached.")) }
        let layout = SavedWindowLayout(profileID:entry.profileID,name:entry.name,tabs:[SavedTab(root:.pane,activePane:0,sessions:[entry.id])],activeTab:0,width:1120,height:740)
        let controller = TerminalWindowController(application:self,savedLayout:layout)
        guard let pane = controller.workspaces.first?.panes.first,pane.terminal.session != nil else { controller.window?.close(); throw Configuration.invalid(localized("This detached session is no longer available. Its helper may have ended, or the Mac may have restarted.")) }
        do { try DetachedSessionStore.remove(entry.id) }
        catch { pane.releaseSessionConnection(); controller.window?.close(); throw error }
        windows.append(controller); controller.presentAndFocus()
        saveRecoveryCheckpoint(); buildMenu(); return controller
    }
    @objc func detachCurrentSession(_ sender: Any?) {
        guard let window = active,let pane = window.workspace.active else { return }
        do { _ = try detachSession(pane,in:window,workspace:window.workspace) } catch { showError(error) }
    }
    @objc func reattachDetachedSession(_ sender: NSMenuItem) {
        do { _ = try attachSession(DetachedSessionStore.entry(sender.representedObject as? String)) } catch { showError(error) }
    }
    @objc func endDetachedSession(_ sender: NSMenuItem) {
        do {
            let entry = try DetachedSessionStore.entry(sender.representedObject as? String)
            guard confirm(localized("End detached session?"),detail:localized("The shell and jobs in “{0}” will be terminated.", values: ["\(entry.name)"]),button:localized("End Session")) else { return }
            try DetachedSessionStore.end(entry); buildMenu()
        } catch { showError(error) }
    }
    @objc func showDetachedSessionError(_ sender: Any?) { do { _ = try DetachedSessionStore.load() } catch { showError(error) } }
    func appendDetachedSessionMenu(to shell: NSMenu) {
        let item = NSMenuItem(title:localized("Detached Sessions"),action:nil,keyEquivalent:"")
        let menu = NSMenu(title:item.title); item.submenu = menu; shell.addItem(item)
        do {
            let entries = try DetachedSessionStore.load()
            if entries.isEmpty { let empty = NSMenuItem(title:localized("No Detached Sessions"),action:nil,keyEquivalent:""); empty.isEnabled = false; menu.addItem(empty) }
            for entry in entries {
                let item = NSMenuItem(title:entry.name+" · "+entry.id.prefix(8),action:nil,keyEquivalent:"")
                let actions = NSMenu(title:entry.name); item.submenu = actions; menu.addItem(item)
                for (title,selector) in [("Reattach in New Window",#selector(reattachDetachedSession(_:))),("End Session…",#selector(endDetachedSession(_:)))] {
                    let action = NSMenuItem(title:localized(title),action:selector,keyEquivalent:""); action.target = self; action.representedObject = entry.id; actions.addItem(action)
                }
            }
        } catch { let action = NSMenuItem(title:localized("Couldn’t Read Detached Sessions…"),action:#selector(showDetachedSessionError(_:)),keyEquivalent:""); action.target = self; menu.addItem(action) }
    }
}
