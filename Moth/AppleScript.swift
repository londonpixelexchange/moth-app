// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit

/// Script objects resolve live IDs on each access, so a closed tab cannot send
/// input to a different session that subsequently occupies the same index.
@objc(MothScriptTab) final class MothScriptTab: NSObject {
    weak var host: TerminalWindowController?
    let identifier: UUID
    init(host: TerminalWindowController, tab: Workspace) { self.host = host; identifier = tab.id }
    var workspace: Workspace? { host?.workspaces.first { $0.id == identifier } }
    @objc var id: String { identifier.uuidString }
    @objc var name: String { workspace?.active?.title ?? "" }
    @objc var contents: String { workspace?.active?.terminal.getTerminal().exportPlainText() ?? "" }
    @objc var busy: Bool { workspace?.active?.terminal.getTerminal().shellState != .input }
    @objc var panes: [MothScriptPane] { workspace?.orderedPanes.map { MothScriptPane(tab:self,pane:$0) } ?? [] }
    @objc var selectedPane: MothScriptPane? { workspace?.active.map { MothScriptPane(tab:self,pane:$0) } }
    override var objectSpecifier: NSScriptObjectSpecifier? {
        guard let window = host?.window,let description = window.classDescription as? NSScriptClassDescription else { return nil }
        return NSUniqueIDSpecifier(containerClassDescription:description,containerSpecifier:window.objectSpecifier,key:"scriptTabs",uniqueID:id)
    }
}

@objc(MothScriptPane) final class MothScriptPane: NSObject {
    let tab: MothScriptTab
    let identifier: UUID
    init(tab: MothScriptTab,pane: Pane) { self.tab = tab; identifier = pane.id }
    var pane: Pane? { tab.workspace?.orderedPanes.first { $0.id == identifier } }
    @objc var id: String { identifier.uuidString }
    @objc var name: String { pane?.title ?? "" }
    @objc var contents: String { pane?.terminal.getTerminal().exportPlainText() ?? "" }
    @objc var busy: Bool { pane?.terminal.getTerminal().shellState != .input }
    override var objectSpecifier: NSScriptObjectSpecifier? {
        guard let description = tab.classDescription as? NSScriptClassDescription else { return nil }
        return NSUniqueIDSpecifier(containerClassDescription:description,containerSpecifier:tab.objectSpecifier,key:"panes",uniqueID:id)
    }
}

extension NSWindow {
    @objc var scriptTabs: [MothScriptTab] {
        guard let host = windowController as? TerminalWindowController else { return [] }
        return host.workspaces.map { MothScriptTab(host:host,tab:$0) }
    }
    @objc var scriptSelectedTab: MothScriptTab? {
        get {
            guard let host = windowController as? TerminalWindowController else { return nil }
            return MothScriptTab(host:host,tab:host.workspace)
        }
        set {
            guard let host = windowController as? TerminalWindowController,let tab = newValue,tab.host === host,
                  let index = host.workspaces.firstIndex(where: { $0.id == tab.identifier }) else { return }
            host.index = index; host.showWorkspace()
        }
    }
}

@objc(MothDoScriptCommand) final class MothDoScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let app = NSApp.delegate as? App else { return nil }
        let target = evaluatedArguments?["Target"]
        let tab: MothScriptTab
        let pane: Pane?
        if let selected = target as? MothScriptPane { tab = selected.tab; pane = selected.pane }
        else if let selected = target as? MothScriptTab { tab = selected; pane = selected.workspace?.active }
        else if let window = target as? NSWindow,let selected = window.scriptSelectedTab { tab = selected; pane = selected.workspace?.active }
        else if target == nil {
            app.newWindow(nil)
            guard let host = app.windows.last else { return fail("A terminal window could not be opened.") }
            tab = MothScriptTab(host:host,tab:host.workspace); pane = host.workspace.active
        } else { return fail("Choose an existing terminal window, tab or pane.") }
        guard let pane,let workspace = tab.workspace,workspace.inputPanes.contains(where: { $0 === pane }) else {
            return fail("The terminal session is closed or unavailable.")
        }
        if let text = directParameter as? String,!text.isEmpty {
            // A script targets exactly one PTY, even when broadcasting is enabled.
            guard pane.terminal.sendPaneText(text,submit:true) else { return fail(pane.terminal.lastEncodingError ?? "The session cannot accept text.") }
        }
        return tab
    }
    private func fail(_ message: String) -> Any? { scriptErrorNumber = -1728; scriptErrorString = message; return nil }
}

/// Execute the public terminology in the isolated GUI harness. Self-directed
/// events also work on machines without an automation grant to a test runner.
enum MothAppleScriptChecks {
    static func run(_ app: App) {
        var checks: [String:Bool] = [:]
        func evaluate(_ body: String) -> NSAppleEventDescriptor? {
            let source = "tell application id \""+Bundle.main.bundleIdentifier!+"\"\n"+body+"\nend tell"
            var error: NSDictionary?
            let result = NSAppleScript(source:source)?.executeAndReturnError(&error)
            if let error { print("AppleScript error:",error); return nil }
            return result
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.3) {
            let host = app.active!
            host.workspace.split(vertical:true,config:host.config)
            let target = host.workspace.orderedPanes[0],other = host.workspace.orderedPanes[1]
            checks["appleScriptWindowCount"] = evaluate("count windows")?.int32Value == Int32(app.windows.count)
            checks["appleScriptTabCount"] = evaluate("count tabs of window 1")?.int32Value == 1
            checks["appleScriptPaneID"] = evaluate("id of pane 1 of tab 1 of window 1")?.stringValue == target.id.uuidString
            checks["appleScriptPaneCount"] = evaluate("count panes of tab 1 of window 1")?.int32Value == 2
            checks["appleScriptStablePaneID"] = evaluate("id of pane id \""+target.id.uuidString+"\" of tab 1 of window 1")?.stringValue == target.id.uuidString
            host.workspace.setBroadcastingInput(true)
            checks["appleScriptTargetedInputReturnsTab"] = evaluate("set sessionTab to do script \"printf 'TARGET_%s\\\\n' ONLY\" in pane 1 of tab 1 of window 1\nreturn id of sessionTab")?.stringValue == host.workspace.id.uuidString
            let before = app.windows.count
            checks["appleScriptDoScriptReturnsTab"] = evaluate("set sessionTab to do script \"printf 'APPLESCRIPT_%s\\\\n' READY\"\nreturn id of sessionTab")?.stringValue == app.windows.last?.workspace.id.uuidString
            checks["appleScriptDoScriptOpensWindow"] = app.windows.count == before+1
            DispatchQueue.main.asyncAfter(deadline:.now()+1) {
                checks["appleScriptTargetedInputReachesPane"] = target.terminal.getTerminal().exportPlainText().contains("TARGET_ONLY")
                checks["appleScriptTargetedInputBypassesBroadcast"] = !other.terminal.getTerminal().exportPlainText().contains("TARGET_ONLY")
                checks["appleScriptContentsFromRealPTY"] = evaluate("contents of selected tab of window 1")?.stringValue?.contains("APPLESCRIPT_READY") == true
                let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!
                try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output))
                print(checks); app.windows.forEach { $0.stop() }; exit(checks.values.allSatisfy { $0 } ? 0:1)
            }
        }
    }
}
