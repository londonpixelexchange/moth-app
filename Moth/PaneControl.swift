// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit
import Darwin

/// Local, same-user control of the live UI. PTY brokers keep their separate protocol.
enum PaneControl {
    static var coldTestConfiguration: String? {
        guard ProcessInfo.processInfo.environment["MOTH_PANE_CONTROL_COLD_TEST"] == "1",let config = ProcessInfo.processInfo.environment["MOTH_CONFIG_PATH"] else { return nil }
        let path = URL(fileURLWithPath:config).standardizedFileURL.path
        guard path.hasPrefix("/tmp/moth-control-test-") || path.hasPrefix("/private/tmp/moth-control-test-") else { return nil }
        return path
    }
    static var socketPath: String {
        if let root = RecoveryHostFixture.root { return root.appendingPathComponent("control.sock").path }
        if CommandLine.arguments.contains("--self-test"),let path = ProcessInfo.processInfo.environment["MOTH_TEST_CONTROL_SOCKET"] { return path }
        if let config = coldTestConfiguration {
            // Keep the cold-launch validation host away from normal app state.
            let canonical = URL(fileURLWithPath:config).standardizedFileURL.path
            let hash = canonical.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
            return "/tmp/\(Configuration.storageName)-control-\(getuid())/\(String(hash,radix:16)).sock"
        }
        return "/tmp/\(Configuration.storageName)-control-\(getuid())/control.sock"
    }
    static let limit = 1024 * 1024
    struct Request: Codable {
        var command: String
        var pane: String?
        var tab: String?
        var text: String?
        var submit: Bool?
        var enabled: Bool?
        var name: String?
        var axis: String?
        var direction: String?
        var width: Double?
        var height: Double?
        var keys: [String]?
        var directory: String?
        var session: String?
    }
    static func receive(_ fd: Int32) throws -> Data {
        var pointer: UnsafeMutableRawPointer?, count: UInt32 = 0
        guard moth_control_receive(fd,&pointer,&count) == 0,let pointer else { throw Configuration.invalid("The control connection ended or timed out.") }
        defer { free(pointer) }; return Data(bytes:pointer,count:Int(count))
    }
    static func exchange(_ request: Request,path: String,completion: Bool = false) throws -> [String:Any] {
        let fd = moth_control_connect(path)
        guard fd >= 0 else { throw Configuration.invalid("Cannot connect to Moth at \(path). Launch Moth first, or select its socket with --socket.") }
        defer { Darwin.close(fd) }
        if completion {
            var timeout = timeval(tv_sec:0,tv_usec:200000)
            guard setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size)) == 0,
                  setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size)) == 0 else { throw Configuration.invalid("Completion timed out.") }
        }
        let data = try JSONEncoder().encode(request)
        guard data.count <= limit,data.withUnsafeBytes({ moth_session_send(fd,UInt8(ascii:"Q"),$0.baseAddress,UInt32(data.count)) }) == 0 else { throw Configuration.invalid("Could not send the control request (maximum 1 MiB).") }
        let reply = try JSONSerialization.jsonObject(with:receive(fd)) as? [String:Any] ?? [:]
        guard reply["ok"] as? Bool == true else { throw Configuration.invalid(reply["error"] as? String ?? "Invalid control response.") }
        return reply
    }
    static let usage = """
    Usage: moth <directory> | moth <command> [options]
      . | DIRECTORY                      Open a new window in that directory
      list-sessions                      List explicitly detached sessions
      detach-pane [--pane ID] [--name NAME]
      attach-session --session ID        Reattach in a new window
      end-session --session ID           End a detached shell and its jobs
      list-panes                         Print pane IDs, tab IDs, titles and sizes as JSON
      list-layouts                       Print saved layout names as JSON
      restore-layout --name NAME          Open fresh sessions; return their pane IDs
      send-text --pane ID [--submit] -- TEXT
      send-keys --pane ID -- Enter C-c    Named control keys (Enter, Tab, Escape,
                                         Backspace, C-a through C-z)
      get-text --pane ID                 Read terminal text as JSON
      broadcast --tab ID --on|--off       Broadcast input within one tab
      split-pane --pane ID --direction right|down
      focus-pane --pane ID
      resize-pane --pane ID [--width-percent N] [--height-percent N]
      equal-panes --tab ID [--axis both|width|height]
      completions zsh|bash               Print shell completion setup
    Control commands accept --socket PATH. Pane commands default to $MOTH_PANE_ID.
    Tab commands may use --pane ID to select that pane's tab.
    Resizing uses the nearest split on each axis, with percentages between 5 and 95.
    Minimum pane sizes still apply. IDs remain valid while their sessions exist.
    """
    static let commands = Set(commandOptions.keys)
    static let commandOptions: [String:Set<String>] = [
            "list-sessions":[],"detach-pane":["--pane","--name"],"attach-session":["--session"],"end-session":["--session"],
            "list-panes":[],"list-layouts":[],"restore-layout":["--name"],
            "send-text":["--pane","--submit"],"send-keys":["--pane"],"get-text":["--pane"],
            "broadcast":["--tab","--pane","--on","--off"],"split-pane":["--pane","--direction"],
            "focus-pane":["--pane"],"resize-pane":["--pane","--width-percent","--height-percent"],
            "equal-panes":["--tab","--pane","--axis"]]
    static func parse(_ arguments: [String],environment: [String:String]) throws -> (Request,String) {
        guard let command = arguments.first, let allowed = commandOptions[command] else { throw Configuration.invalid(usage) }
        var request = Request(command:command), path = environment["MOTH_SOCKET"] ?? socketPath
        var options: [String:String] = [:], flags = Set<String>(), positional: [String] = []
        var index = 1
        while index < arguments.count {
            let value = arguments[index]
            if value == "--" { positional = Array(arguments.dropFirst(index+1)); break }
            if ["--submit","--on","--off"].contains(value) {
                guard flags.insert(value).inserted else { throw Configuration.invalid("Repeated option: \(value)") }
            } else {
                guard ["--socket","--pane","--tab","--session","--name","--axis","--direction","--width-percent","--height-percent"].contains(value),index+1 < arguments.count,options[value] == nil else { throw Configuration.invalid("Unknown, repeated or incomplete option: \(value)\n\(usage)") }
                index += 1; options[value] = arguments[index]
            }
            index += 1
        }
        guard Set(options.keys).union(flags).subtracting(["--socket"]).isSubset(of:allowed) else { throw Configuration.invalid("An option does not apply to \(command).") }
        if let socket = options["--socket"] { path = socket }
        request.pane = options["--pane"] ?? environment["MOTH_PANE_ID"]
        request.session = options["--session"]
        request.tab = options["--tab"]; request.name = options["--name"]; request.axis = options["--axis"]; request.direction = options["--direction"]
        if command == "send-text" { guard positional.count == 1 else { throw Configuration.invalid("Use -- followed by one quoted text argument.") }; request.text = positional[0]; request.submit = flags.contains("--submit") }
        else if command == "send-keys" { guard !positional.isEmpty else { throw Configuration.invalid("Use -- followed by named keys.") }; request.keys = positional }
        else if !positional.isEmpty { throw Configuration.invalid("Unexpected positional arguments.") }
        if command == "broadcast" { guard flags.contains("--on") != flags.contains("--off") else { throw Configuration.invalid("Choose either --on or --off.") }; request.enabled = flags.contains("--on") }
        for (option,key) in [("--width-percent",0),("--height-percent",1)] {
            if let value = options[option] { guard let number = Double(value),number.isFinite,(5...95).contains(number) else { throw Configuration.invalid("\(option) must be between 5 and 95.") }; if key == 0 { request.width = number/100 } else { request.height = number/100 } }
        }
        return (request,path)
    }
    static func validatedDirectory(_ path: String,relativeTo currentDirectory: String = FileManager.default.currentDirectoryPath) throws -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath:expanded,relativeTo:URL(fileURLWithPath:currentDirectory,isDirectory:true)).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard !path.isEmpty,FileManager.default.fileExists(atPath:url.path,isDirectory:&isDirectory),isDirectory.boolValue,access(url.path,R_OK | X_OK) == 0 else { throw Configuration.invalid("Not an accessible directory: \(path)") }
        return url.path
    }
    static func directoryRequest(_ arguments: [String],environment: [String:String]) throws -> (Request,String) {
        var directory: String?,path = environment["MOTH_SOCKET"] ?? socketPath,index = 0,options = true
        while index < arguments.count {
            let argument = arguments[index]
            if options && argument == "--" { options = false }
            else if options && argument == "--socket" {
                guard index+1 < arguments.count else { throw Configuration.invalid("Missing socket path.") }
                index += 1; path = arguments[index]
            } else {
                guard directory == nil,!(options && argument.hasPrefix("--")) else { throw Configuration.invalid("Use moth DIRECTORY to open one directory, or moth --help for commands.") }
                directory = argument
            }
            index += 1
        }
        guard let directory else { throw Configuration.invalid("Choose a directory to open.") }
        return (Request(command:"open-window",directory:try validatedDirectory(directory)),path)
    }
    static func ensureApplicationRunning(path: String) throws {
        let probe = moth_control_connect(path)
        if probe >= 0 { Darwin.close(probe); return }
        let failure = errno
        guard path == socketPath,(failure == ENOENT || failure == ECONNREFUSED) else { throw Configuration.invalid("Cannot connect to Moth at \(path).") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath:"/usr/bin/open")
        var size: UInt32 = 0; _ = _NSGetExecutablePath(nil,&size)
        var buffer = [CChar](repeating:0,count:Int(size))
        guard _NSGetExecutablePath(&buffer,&size) == 0 else { throw Configuration.invalid("Cannot locate the Moth application.") }
        let executable = URL(fileURLWithPath:String(cString:buffer)).resolvingSymlinksInPath()
        let bundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard bundle.pathExtension == "app" else { throw Configuration.invalid("Cannot locate the Moth application bundle.") }
        var arguments = ["-n",bundle.path]
        if let config = coldTestConfiguration {
            arguments += ["--env","MOTH_CONFIG_PATH="+config,"--env","MOTH_PANE_CONTROL_COLD_TEST=1","--args","--self-test","--cli-launch","--pane-control-cold-host"]
        } else { arguments += ["--args","--cli-launch"] }
        process.arguments = arguments
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Configuration.invalid("Moth could not be launched.") }
        let deadline = ProcessInfo.processInfo.systemUptime+15
        repeat {
            let fd = moth_control_connect(path)
            if fd >= 0 { Darwin.close(fd); return }
            Thread.sleep(forTimeInterval:0.05)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw Configuration.invalid("Moth is still starting. Finish any startup dialogs, then run the command again.")
    }
    static func runCLIIfRequested() {
        let args = Array(CommandLine.arguments.dropFirst())
        let installedTool = URL(fileURLWithPath:CommandLine.arguments[0]).lastPathComponent == "moth"
        if installedTool && args.isEmpty { print(usage); exit(0) }
        if args.first == "completions" {
            guard args.count == 2,let script = MothShellCompletions.script(for:args[1]) else { fputs("Moth: Use moth completions zsh or bash.\n",stderr); exit(1) }
            print(script); exit(0)
        }
        if args.first == "__complete" {
            if args.count == 4 {
                let path = args[3].isEmpty ? ProcessInfo.processInfo.environment["MOTH_SOCKET"] ?? socketPath : args[3]
                for (value,description) in MothShellCompletions.candidates(args[1],command:args[2],path:path) {
                    guard !value.isEmpty,value.rangeOfCharacter(from:CharacterSet.controlCharacters.union(.newlines)) == nil else { continue }
                    let clean = description.unicodeScalars.map { CharacterSet.controlCharacters.union(.newlines).contains($0) ? " " : String($0) }.joined()
                    print(value+"\t"+clean)
                }
            }
            exit(0)
        }
        guard let first = args.first,installedTool || commands.contains(first) || first == "--help" || first == "--" || first == "--socket" || (!first.hasPrefix("-") && !first.hasPrefix("plugin://")) else { return }
        if first == "--help" { print(usage); exit(0) }
        do {
            let environment = ProcessInfo.processInfo.environment
            let (request,path) = try commands.contains(first) ? parse(args,environment:environment) : directoryRequest(args,environment:environment)
            if ["open-window","list-sessions","attach-session","end-session"].contains(request.command) { try ensureApplicationRunning(path:path) }
            let reply = try exchange(request,path:path)
            let output = try JSONSerialization.data(withJSONObject:reply,options:[.prettyPrinted,.sortedKeys])
            FileHandle.standardOutput.write(output); print(); exit(0)
        } catch { fputs("Moth: \(error.localizedDescription)\n",stderr); exit(1) }
    }
    static func keyBytes(_ keys: [String]) throws -> [UInt8] {
        try keys.flatMap { key -> [UInt8] in
            switch key {
            case "Enter": return [13]
            case "Tab": return [9]
            case "Escape": return [27]
            case "Backspace": return [127]
            default:
                let bytes = Array(key.lowercased().utf8)
                guard bytes.count == 3,bytes[0] == 99,bytes[1] == 45,(97...122).contains(bytes[2]) else { throw Configuration.invalid("Unknown key \(key). Use Enter, Tab, Escape, Backspace or C-a through C-z.") }
                return [bytes[2]-96]
            }
        }
    }
}

final class PaneControlServer {
    private var source: DispatchSourceRead?
    private let path: String
    init(path: String,handler: @escaping (PaneControl.Request) throws -> [String:Any]) throws {
        self.path = path
        let directory = URL(fileURLWithPath:path).deletingLastPathComponent()
        var info = stat()
        if lstat(directory.path,&info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR,info.st_uid == getuid() else { throw Configuration.invalid("The control socket folder must belong to your account and cannot be a symlink.") }
        }
        try SessionRecovery.privateDirectory(directory)
        let listener = moth_control_listen(path)
        guard listener >= 0 else { throw Configuration.invalid("Could not open Moth's control socket at \(path): \(String(cString:strerror(errno)))") }
        let queue = DispatchQueue(label:"dev.getmoth.control"), slots = DispatchSemaphore(value:4)
        let source = DispatchSource.makeReadSource(fileDescriptor:listener,queue:queue)
        source.setEventHandler {
            while true {
                let fd = moth_control_accept(listener)
                guard fd >= 0 else { break }
                guard slots.wait(timeout:.now()) == .success else { Darwin.close(fd); continue }
                DispatchQueue.global(qos:.userInitiated).async {
                    defer { Darwin.close(fd); slots.signal() }
                    var reply: [String:Any]
                    do {
                        let request = try JSONDecoder().decode(PaneControl.Request.self,from:PaneControl.receive(fd))
                        reply = try DispatchQueue.main.sync { try handler(request) }; reply["ok"] = true
                    } catch { reply = ["ok":false,"error":error.localizedDescription] }
                    if let data = try? JSONSerialization.data(withJSONObject:reply,options:[.sortedKeys]),data.count <= PaneControl.limit { _ = data.withUnsafeBytes { moth_session_send(fd,UInt8(ascii:"R"),$0.baseAddress,UInt32(data.count)) } }
                }
            }
        }
        source.setCancelHandler { Darwin.close(listener); unlink(path) }
        self.source = source; source.resume()
    }
    func stop() { source?.cancel(); source = nil }
    deinit { stop() }
}

extension App {
    func paneDescriptions(in selectedWindow: TerminalWindowController? = nil) -> [[String:Any]] {
        windows.enumerated().flatMap { windowIndex,window in
            window.workspaces.enumerated().flatMap { tabIndex,tab in
                tab.orderedPanes.enumerated().compactMap { paneIndex,pane -> [String:Any]? in
                    guard selectedWindow == nil || selectedWindow === window else { return nil }
                    return ["id":pane.id.uuidString,"tab":tab.id.uuidString,"window":windowIndex+1,"tabIndex":tabIndex+1,"paneIndex":paneIndex+1,"title":pane.title,"columns":pane.terminal.getTerminal().cols,"rows":pane.terminal.getTerminal().rows,"active":window.workspace === tab && tab.active === pane,"available":tab.inputPanes.contains(where: { $0 === pane }),"atPrompt":pane.terminal.getTerminal().shellState == .input,"broadcasting":tab.broadcastingInput]
                }
            }
        }
    }
    func handlePaneControl(_ request: PaneControl.Request) throws -> [String:Any] {
        if request.command == "open-window" {
            guard let directory = request.directory else { throw Configuration.invalid("Missing directory.") }
            let validated = try PaneControl.validatedDirectory(directory)
            openWindow(profileID:profile(config.defaultProfileID)?.id,directory:validated)
            return ["panes":paneDescriptions(in:windows.last),"directory":validated,"appPID":getpid(),"socket":PaneControl.socketPath]
        }
        if request.command == "list-sessions" {
            return ["sessions":try DetachedSessionStore.load().map { ["id":$0.id,"name":$0.name,"detachedAt":$0.detachedAt.timeIntervalSince1970] as [String:Any] }]
        }
        if request.command == "attach-session" { let controller = try attachSession(DetachedSessionStore.entry(request.session)); return ["panes":paneDescriptions(in:controller)] }
        if request.command == "end-session" { try DetachedSessionStore.end(DetachedSessionStore.entry(request.session)); buildMenu(); return [:] }
        if request.command == "list-panes" { return ["panes":paneDescriptions()] }
        if request.command == "list-layouts" { return ["layouts":try WindowLayoutStore.load().map { ["id":$0.id.uuidString,"name":$0.name,"panes":$0.paneCount] as [String:Any] }] }
        if request.command == "restore-layout" {
            guard let name = request.name,let layout = try WindowLayoutStore.load().first(where: { $0.name == name }) else { throw Configuration.invalid("No saved layout has that name.") }
            try layout.validate(); openSavedLayout(layout)
            return ["panes":paneDescriptions(in:windows.last)]
        }
        let owners = windows.flatMap { window in window.workspaces.map { (window,$0) } }
        let match = owners.first { _,tab in tab.orderedPanes.contains { $0.id.uuidString.caseInsensitiveCompare(request.pane ?? "") == .orderedSame } }
        if ["broadcast","equal-panes"].contains(request.command) {
            let owner = request.tab.flatMap { id in owners.first { $0.1.id.uuidString.caseInsensitiveCompare(id) == .orderedSame } } ?? (request.tab == nil ? match : nil)
            guard let (_,tab) = owner else { throw Configuration.invalid("Select an existing tab with --tab ID or --pane ID.") }
            if request.command == "broadcast" {
                guard let enabled = request.enabled,!enabled || tab.inputPanes.count > 1 else { throw Configuration.invalid("Broadcasting needs at least two live panes.") }
                tab.setBroadcastingInput(enabled)
            } else { try tab.equalPanes(axis:request.axis ?? "both") }
            return ["panes":paneDescriptions().filter { $0["tab"] as? String == tab.id.uuidString }]
        }
        guard let (window,tab) = match,let pane = tab.orderedPanes.first(where: { $0.id.uuidString.caseInsensitiveCompare(request.pane ?? "") == .orderedSame }) else { throw Configuration.invalid("No pane matches that ID. Run list-panes for current IDs.") }
        if tab !== window.workspace { tab.root.frame = window.workspace.root.frame; tab.root.layoutSubtreeIfNeeded(); tab.applyRestoredGeometry() }
        switch request.command {
        case "detach-pane":
            let entry = try detachSession(pane,in:window,workspace:tab,name:request.name)
            return ["session":entry.id,"name":entry.name]
        case "get-text":
            let bytes = Array(pane.terminal.getTerminal().exportPlainText().utf8)
            return ["text":String(decoding:bytes.suffix(65536),as:UTF8.self),"truncated":bytes.count > 65536]
        case "send-text","send-keys":
            guard tab.inputPanes.contains(where: { $0 === pane }) else { throw Configuration.invalid("The pane is exited, restoring or unavailable.") }
            if request.command == "send-text" { guard let text = request.text else { throw Configuration.invalid("Missing text.") }; guard pane.terminal.sendPaneText(text,submit:request.submit == true) else { throw Configuration.invalid(pane.terminal.lastEncodingError ?? "The pane cannot accept text.") } }
            else { let bytes = try PaneControl.keyBytes(request.keys ?? []); pane.terminal.receivePaneInput(bytes[...]) }
        case "focus-pane":
            window.index = window.workspaces.firstIndex(where: { $0 === tab })!; window.showWorkspace()
            tab.active = pane; tab.highlight(); window.presentAndFocus(); window.window?.makeFirstResponder(pane.terminal); window.refreshFooter()
        case "split-pane":
            guard request.direction == "right" || request.direction == "down" else { throw Configuration.invalid("Direction must be right or down.") }
            let previous = tab.panes.count; tab.active = pane; tab.split(vertical:request.direction == "right",config:window.config)
            guard tab.panes.count > previous else { throw Configuration.invalid("The pane cannot split further at this size.") }
            window.refreshFooter()
        case "resize-pane": try tab.resizePane(pane,width:request.width,height:request.height)
        default: throw Configuration.invalid("Unknown control command.")
        }
        return ["panes":paneDescriptions().filter { $0["tab"] as? String == tab.id.uuidString }]
    }
}

/// Install a link to this app without replacing unrelated command-line tools.
enum CommandLineToolInstaller {
    static var canInstall: Bool {
        #if MOTH_DEVELOPMENT
        return false
        #else
        return !CommandLine.arguments.contains("--self-test") && !Bundle.main.bundleURL.pathComponents.contains("DerivedData")
        #endif
    }
    static let directory = URL(fileURLWithPath:"/usr/local/bin",isDirectory:true)
    static func quote(_ value: String) -> String { "'"+value.replacingOccurrences(of:"'",with:"'\\''")+"'" }
    static func script(executable: URL,directory: URL) -> String {
        let destination = directory.appendingPathComponent("moth")
        return """
        set -eu
        source=\(quote(executable.path))
        destination=\(quote(destination.path))
        if [ -L "$destination" ]; then
            previous=$(/usr/bin/readlink "$destination")
            if [ "$previous" = "$source" ]; then exit 0; fi
            case "$previous" in
                */Contents/MacOS/Moth) ;;
                *) printf '%s\\n' 'A different tool already exists at the destination. It has not been replaced.' >&2; exit 73 ;;
            esac
        elif [ -e "$destination" ]; then
            printf '%s\\n' 'A file or directory already exists at the destination. It has not been replaced.' >&2
            exit 73
        fi
        /bin/mkdir -p \(quote(directory.path)) || exit 77
        if [ -L "$destination" ]; then
            /bin/rm "$destination" || exit 77
        fi
        /bin/ln -s "$source" "$destination" || exit 77
        """
    }
    static func install(executable: URL,directory: URL = directory,authorize: (String) throws -> Void) throws {
        guard FileManager.default.isExecutableFile(atPath:executable.path) else { throw Configuration.invalid("The Moth executable could not be found in this app.") }
        let command = script(executable:executable,directory:directory)
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath:"/bin/sh"); process.arguments = ["-c",command]
        process.environment = ["PATH":"/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardOutput = FileHandle.nullDevice; process.standardError = errors
        try process.run()
        let diagnostic = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus == 77 { try authorize(command) }
        else if process.terminationStatus != 0 { throw Configuration.invalid(String(decoding:diagnostic,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)) }
    }
    static func authorize(_ command: String) throws {
        // Quote an AppleScript string as well as the shell arguments inside it.
        let literal = command.replacingOccurrences(of:"\\",with:"\\\\").replacingOccurrences(of:"\"",with:"\\\"").replacingOccurrences(of:"\n",with:"\\n")
        guard let script = NSAppleScript(source:"do shell script \""+literal+"\" with administrator privileges") else { throw Configuration.invalid("The command-line installer could not be started.") }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        if let error { throw NSError(domain:NSOSStatusErrorDomain,code:(error[NSAppleScript.errorNumber] as? Int) ?? -1,userInfo:[NSLocalizedDescriptionKey:(error[NSAppleScript.errorMessage] as? String) ?? localized("The command-line tool could not be installed.")]) }
    }
}

extension App {
    @objc func installCommandLineTool(_ sender: Any?) {
        guard CommandLineToolInstaller.canInstall, let executable = Bundle.main.executableURL else { return }
        let alert = NSAlert(); alert.messageText = localized("Install Command Line Tool?")
        alert.informativeText = localized("Install moth in /usr/local/bin, linked to this app:\n{0}\n\nmacOS may ask for an administrator password. Existing tools from other applications will be preserved.", values: ["\(Bundle.main.bundlePath)"])
        alert.addButton(withTitle:localized("Install")); alert.addButton(withTitle:localized("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try CommandLineToolInstaller.install(executable:executable,authorize:CommandLineToolInstaller.authorize)
            let success = NSAlert(); success.messageText = localized("Command Line Tool Installed")
            success.informativeText = localized("You can now run moth --help from your terminal.\n\nIf you use a custom PATH, make sure it includes /usr/local/bin.")
            success.addButton(withTitle:"OK"); success.runModal()
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == -128 { return }
        catch { showError(error) }
    }
}

/// Completion queries only inspect the running app; they never launch it.
enum MothShellCompletions {
    static func script(for shell: String) -> String? {
        switch shell { case "zsh":return zsh;case "bash":return bash;default:return nil }
    }
    static func candidates(_ kind: String,command: String,path: String) -> [(String,String)] {
        switch kind {
        case "commands":return (PaneControl.commands.union(["completions"])).sorted().map { ($0,$0.replacingOccurrences(of:"-",with:" ")) }
        case "options":return (PaneControl.commandOptions[command] ?? []).union(["--socket"]).union(["send-text","send-keys"].contains(command) ? ["--"]:[]).sorted().map { ($0,"") }
        case "top-options":return [("--help","Show help"),("--socket","Control socket path")]
        case "directions":return [("right","Split to the right"),("down","Split below")]
        case "axes":return [("both","Balance both axes"),("width","Balance widths"),("height","Balance heights")]
        case "shells":return [("zsh",""),("bash","")]
        case "percentages":return [25,33,50,67,75].map { (String($0),"") }
        case "keys":return ["Enter","Tab","Escape","Backspace"].map { ($0,"") }+(97...122).map { ("C-"+String(UnicodeScalar($0)!),"") }
        case "panes","tabs","sessions","layouts":
            let query = kind == "sessions" ? "list-sessions" : kind == "layouts" ? "list-layouts" : "list-panes"
            guard let reply = try? PaneControl.exchange(PaneControl.Request(command:query),path:path,completion:true),let rows = reply[query.replacingOccurrences(of:"list-",with:"")] as? [[String:Any]] else { return [] }
            var seen = Set<String>()
            return rows.compactMap { row in
                let value = row[kind == "tabs" ? "tab" : kind == "layouts" ? "name" : "id"] as? String ?? ""
                guard seen.insert(value).inserted else { return nil }
                let title = row["title"] as? String ?? row["name"] as? String ?? ""
                return (value,title)
            }
        default:return []
        }
    }
    static let zsh = #"""
    #compdef moth
    _moth_candidates() {
      local kind=$1 command=$2 value description cli=${MOTH_CLI:-moth}
      local -a values descriptions
      while IFS=$'\t' read -r value description; do
        [[ -n $value ]] || continue
        if [[ $kind == options && ${words[(Ie)$value]} -gt 0 ]]; then continue; fi
        values+=("$value"); descriptions+=("$description")
      done < <("$cli" __complete "$kind" "$command" "$_moth_socket" 2>/dev/null)
      (( ${#values} )) && compadd -d descriptions -a values
    }
    _moth() {
      local command=${words[2]} previous=${words[CURRENT-1]} _moth_socket='' index
      for (( index=2; index<CURRENT; index++ )); do
        [[ ${words[index]} == --socket ]] && (( index+1 < CURRENT )) && _moth_socket=${words[index+1]}
      done
      if (( CURRENT == 2 )); then
        if [[ $PREFIX == -* ]]; then _moth_candidates top-options ''; else _moth_candidates commands ''; _files -/; fi
        return
      fi
      if [[ $command == completions ]]; then _moth_candidates shells ''; return; fi
      if [[ ${words[(Ie)--]} -gt 0 && ${words[(Ie)--]} -lt CURRENT ]]; then
        if [[ $command == send-keys ]]; then _moth_candidates keys ''; elif [[ $command == -- ]]; then _files -/; fi
        return
      fi
      case $previous in
        --pane) _moth_candidates panes '';return ;;
        --tab) _moth_candidates tabs '';return ;;
        --session) _moth_candidates sessions '';return ;;
        --name) [[ $command == restore-layout ]] && _moth_candidates layouts '';return ;;
        --direction) _moth_candidates directions '';return ;;
        --axis) _moth_candidates axes '';return ;;
        --width-percent|--height-percent) _moth_candidates percentages '';return ;;
        --socket) _files;return ;;
      esac
      if [[ $command == -* || $command == */* ]]; then _files -/; else _moth_candidates options "$command"; fi
    }
    if ! (( $+functions[compdef] )); then autoload -Uz compinit; compinit -D -i; fi
    compdef _moth moth "${MOTH_CLI:-moth}"
    """#
    static let bash = #"""
    _moth_complete() {
      local current=${COMP_WORDS[COMP_CWORD]} previous=${COMP_WORDS[COMP_CWORD-1]} command=${COMP_WORDS[1]}
      local cli=${MOTH_CLI:-moth} socket='' kind=options index value description word used separator=0
      COMPREPLY=()
      for (( index=1;index<COMP_CWORD;index++ )); do
        [[ ${COMP_WORDS[index]} == --socket ]] && (( index+1 < COMP_CWORD )) && socket=${COMP_WORDS[index+1]}
        [[ ${COMP_WORDS[index]} == -- ]] && separator=1
      done
      if (( COMP_CWORD == 1 )); then
        kind=commands; [[ $current == -* ]] && kind=top-options
      elif [[ $command == completions ]]; then kind=shells
      elif (( separator )); then
        if [[ $command == send-keys ]]; then kind=keys; elif [[ $command == -- ]]; then kind=directories;else return;fi
      else
        case $previous in
          --pane) kind=panes ;; --tab) kind=tabs ;; --session) kind=sessions ;;
          --direction) kind=directions ;; --axis) kind=axes ;;
          --width-percent|--height-percent) kind=percentages ;; --socket) kind=files ;;
          --name) [[ $command == restore-layout ]] && kind=layouts || return ;;
        esac
        [[ $command == -* || $command == */* ]] && kind=directories
      fi
      if [[ $kind == files || $kind == directories || $kind == commands ]]; then
        while IFS= read -r value; do COMPREPLY+=("$value");done < <(compgen -d -- "$current")
        [[ $kind == files ]] && while IFS= read -r value;do COMPREPLY+=("$value");done < <(compgen -f -- "$current")
        [[ $kind != commands ]] && return
      fi
      while IFS=$'\t' read -r value description; do
        [[ $value == "$current"* ]] || continue
        used=0
        if [[ $kind == options ]];then for word in "${COMP_WORDS[@]}";do [[ $word == "$value" ]] && used=1;done;fi
        (( used )) || COMPREPLY+=("$value")
      done < <("$cli" __complete "$kind" "$command" "$socket" 2>/dev/null)
    }
    complete -o filenames -F _moth_complete moth "${MOTH_CLI:-moth}"
    """#
}
