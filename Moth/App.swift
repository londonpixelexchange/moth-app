// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit
import SwiftTerm
import UserNotifications
import Carbon

/// English source strings also serve as the fallback for untranslated controls.
func localized(_ source: String) -> String {
    Bundle.main.localizedString(forKey: source, value: source, table: nil)
}

/// Substitute in one pass so braces in user content remain literal.
func localized(_ source: String, values: [String]) -> String {
    let template = localized(source)
    let tokens = try! NSRegularExpression(pattern: #"\{([0-9]+)\}"#)
    let result = NSMutableString(string: template)
    for match in tokens.matches(in: template, range: NSRange(location: 0, length: result.length)).reversed() {
        let digits = (template as NSString).substring(with: match.range(at: 1))
        if let index = Int(digits), values.indices.contains(index) {
            result.replaceCharacters(in: match.range, with: values[index])
        }
    }
    return result as String
}

func mothWebsite(_ path: String) -> URL {
    let language = Bundle.main.preferredLocalizations.first ?? "en-GB"
    let prefix = ["en-GB", "Base"].contains(language) ? "" : language.lowercased() + "/"
    return URL(string: "https://getmoth.dev/" + prefix + path)!
}

@main
final class App: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    lazy var dropDownController = DropDownController(application:self)
    @objc func toggleDropDown(_ sender: Any?) { dropDownController.toggle() }
    var keepingSessions = false
    var updateRelaunchPending = false
    var updateRelaunchPrompt: (NSAlert)->NSApplication.ModalResponse = { $0.runModal() }
    var shuttingDown = false
    var paneControlServer: PaneControlServer?
    var recoveryTimer: Timer?
    var recoveryCheckpointWriter: (([TerminalWindowController]) throws -> Void)?
    var recoveryError: Error?
    lazy var timeTravel = TimeTravel(app:self)
    lazy var protocolInspector = ProtocolInspector()
    lazy var glyphInspector = GlyphInspector()
    @objc func toggleMap(_ sender:Any?) {
        guard let controller = active else { return }
        controller.workspace.active.toggleMap()
        controller.refreshSearch(preserveMatch:true)
    }
    @objc func toggleHUD(_ sender:Any?) { active?.workspace.active?.toggleHUD() }
    @objc func inspectCursorGlyph(_ sender:Any?) {
        guard let controller = active,let cell = controller.workspace.active.terminal.inspectCell() else { return }
        glyphInspector.inspect(cell,features:controller.config.typography.features)
    }
    var config = Configuration()
    var profiles: [TerminalProfile] = []
    var profileDirectory = ProfileStore.directory
    var profileError: Error?
    private var profilesWatcher: ProfilesWatcher?
    var appearancePanel: AppearancePanel?
    var layoutChooser: WindowLayoutChooser?
    var aboutWindow: AboutWindowController?
    var releaseNotesWindow: ReleaseNotesWindowController?
    lazy var crashReporter = CrashReporter(stateURL: Configuration.url.deletingLastPathComponent().appendingPathComponent("crash-reports.json"))
    @objc func reviewCrashReport(_ sender: Any?) { crashReporter.check(automatically: false) }
    private(set) var manualWindows: [ManualWindowController] = []
    let updateChecker = UpdateChecker()
    weak var lastTerminalWindow: TerminalWindowController?
    private(set) var bellCount = 0
    func recordBell(appIsActive: Bool = NSApp.isActive) {
        guard !appIsActive else { clearBellBadge(nil); return }
        bellCount = bellCount == Int.max ? Int.max : bellCount + 1
        NSApp.dockTile.badgeLabel = String(bellCount)
    }
    @objc func clearBellBadge(_ sender: Any?) { bellCount = 0; NSApp.dockTile.badgeLabel = nil }
    func applicationDidBecomeActive(_ notification: Notification) {
        clearBellBadge(nil); updateSecureInput()
        let keyController = NSApp.keyWindow?.windowController as? TerminalWindowController
        keyController?.clearActiveTabBell()
        (keyController ?? windows.last(where: { $0.pendingInitialFocus }))?.finishInitialFocus()
    }
    func applicationDidResignActive(_ notification: Notification) { updateSecureInput() }
    func applicationWillTerminate(_ notification: Notification) { shuttingDown = true; paneControlServer?.stop(); recoveryTimer?.invalidate(); appearancePanel?.flushAudioEdits(); if let fullscreenKeyMonitor { NSEvent.removeMonitor(fullscreenKeyMonitor) }; secureKeyboardEntry = false; updateSecureInput(); macroPlayer.stop(); MacroRecorder.shared.cancel() }
    @objc func resetTerminal(_ sender: Any?) {
        guard let pane = active?.workspace.active else { return }
        pane.terminal.getTerminal().resetFromHost()
        pane.terminal.feed(text: "")
        pane.apply(active?.config ?? config)
        pane.terminal.needsDisplay = true
        active?.refreshSearch()
    }
    @objc func showDocumentation(_ sender: Any?) { NSWorkspace.shared.open(mothWebsite("docs/")) }

    @objc func showReleaseNotes(_ sender: Any?) {
        if releaseNotesWindow == nil { releaseNotesWindow = ReleaseNotesWindowController() }
        releaseNotesWindow?.showWindow(nil)
        releaseNotesWindow?.window?.makeKeyAndOrderFront(nil)
    }

    @objc func showSettings(_ sender: Any?) {
        if appearancePanel == nil { appearancePanel = AppearancePanel(application: self) }
        appearancePanel?.selectProfile(active?.profileID); appearancePanel?.refresh(); appearancePanel?.showWindow(nil); appearancePanel?.window?.makeKeyAndOrderFront(nil)
    }

    var windows: [TerminalWindowController] = [] {
        didSet { scheduleRecoveryCheckpoint() }
    }
    var watcher: ConfigWatcher?
    private var systemAppearanceObserver: NSKeyValueObservation?
    var configError: Error?
    let macroPlayer = MacroPlayer()
    var secureKeyboardEntry = false
    var ownsSecureInput = false
    private var fullscreenKeyMonitor: Any?
    var active: TerminalWindowController? {
        if let controller = NSApp.keyWindow?.windowController as? TerminalWindowController,controller.application === self { return controller }
        if let lastTerminalWindow,windows.contains(where: { $0 === lastTerminalWindow }) { return lastTerminalWindow }
        return windows.last
    }
    static func main() {
        SessionRecovery.runHelperIfRequested()
        PaneControl.runCLIIfRequested()
        if CommandLine.arguments.contains("--recovery-test-host"),RecoveryHostFixture.root == nil { fputs("Recovery test requires its isolated temporary folder.\n",stderr); exit(2) }
        MothBenchmark.mainStarted = ProcessInfo.processInfo.systemUptime
        // The app language may differ from the system language.
        if Bundle.main.preferredLocalizations.first == "ar" {
            let defaults = UserDefaults.standard
            var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            arguments["AppleTextDirection"] = true
            arguments["NSForceRightToLeftWritingDirection"] = true
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        }
        let app = NSApplication.shared, delegate = App()
        app.delegate = delegate; app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        Configuration.registerFonts()
        if let icon = Bundle.main.url(forResource: "Moth", withExtension: "icns"), let image = NSImage(contentsOf: icon) { NSApp.applicationIconImage = image }

        SiteScreenshots.prepare()
        MothBenchmark.prepare()
        do {
            config = try Configuration.expandFile()
        } catch { configError = error }
        updateChecker.onStateChange = { [weak self] in self?.appearancePanel?.refreshUpdateStatus() }
        reloadProfiles(); buildMenu()
        profilesWatcher = ProfilesWatcher(directory:profileDirectory)
        profilesWatcher?.changed = { [weak self] in guard let self else { return }; self.reloadProfiles(); self.appearancePanel?.applyPendingAudioEdits(to:&self.config); self.applyAppearance(); self.buildMenu() }
        fullscreenKeyMonitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] event in
            if (event.window?.windowController as? AppearancePanel)?.captureShortcutEvent(event) == true { return nil }
            guard Self.isFullscreenShortcut(event) else { return event }
            if !event.isARepeat { self?.toggleNativeFullScreen(nil) }; return nil
        }
        systemAppearanceObserver = NSApp.observe(\.effectiveAppearance,options:[.new]) { [weak self] _,_ in
            DispatchQueue.main.async { guard let self,self.config.theme == "system" || self.windows.contains(where: { $0.config.theme == "system" }) else { return }; self.applyAppearance(); self.buildMenu() }
        }
        let settingsSection = CommandLine.arguments.first(where: { $0.hasPrefix("--settings-section=") }).map { String($0.dropFirst("--settings-section=".count)) }
        let reviewing = SiteScreenshots.enabled || MothBenchmark.enabled || CommandLine.arguments.contains("--external-benchmark") || settingsSection != nil || CommandLine.arguments.contains("--appearance") || CommandLine.arguments.contains("--customise-background") || (CommandLine.arguments.contains("--self-test") && RecoveryHostFixture.root == nil) || CommandLine.arguments.contains("--about") || CommandLine.arguments.contains("--settings") || CommandLine.arguments.contains("--keyboard-sounds")
        if reviewing { SessionRecovery.runtimeEnabled = false }
        #if !MOTH_DEVELOPMENT
        if !reviewing, !CommandLine.arguments.contains("--self-test"), !CommandLine.arguments.contains("--recovery-test-host") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.crashReporter.check(automatically: true)
            }
        }
        #endif
        if !reviewing {
            do { try SessionRecovery.claimOwnership() } catch { SessionRecovery.runtimeEnabled = false; showError(error); NSApp.terminate(nil); return }
        }
        if !reviewing {
            do { paneControlServer = try PaneControlServer(path:PaneControl.socketPath) { [weak self] request in
                guard let self else { throw Configuration.invalid(localized("Moth is closing.")) }; return try self.handlePaneControl(request)
            } } catch { showError(error) }
        }
        if !reviewing,restoreSessions() { }
        else if CommandLine.arguments.contains("--cli-launch") { }
        else if !reviewing,config.showLayoutsOnLaunch,(try? WindowLayoutStore.load().isEmpty) == false { showSavedLayouts(nil) } else { newWindow(nil) }
        if CommandLine.arguments.contains("--appearance") || CommandLine.arguments.contains("--settings") { showSettings(nil) }
        if let settingsSection { showSettings(nil); let section = settingsSection == "Background" ? "Window" : settingsSection; if appearancePanel?.pages[section] != nil { appearancePanel?.tabs.selectTabViewItem(withIdentifier:section) }; if settingsSection == "Background" { appearancePanel?.selectWindowSection(0) } }
        if CommandLine.arguments.contains("--keyboard-sounds") { showSettings(nil); appearancePanel?.tabs.selectTabViewItem(withIdentifier:"Keyboard Sounds") }
        if CommandLine.arguments.contains("--customise-background") { showSettings(nil); appearancePanel?.tabs.selectTabViewItem(withIdentifier:"Window"); appearancePanel?.selectWindowSection(0) }
        if CommandLine.arguments.contains("--about") { showAboutWindow(nil) }
        watcher = ConfigWatcher(url: Configuration.url)
        watcher?.changed = { [weak self] in self?.readConfiguration(showError: false) }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(accessibilityChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        if CommandLine.arguments.contains("--self-test") { SelfTest.run(app: self) }
        if MothBenchmark.enabled { MothBenchmark.run(self) }
        if CommandLine.arguments.contains("--external-benchmark") {
            // Isolate the app's configuration and lifecycle only. The external
            // workload uses the ordinary PTY/parser/renderer, with no timing hooks.
            DispatchQueue.main.asyncAfter(deadline:.now()+0.3) { [weak self] in
                guard let host = self?.active,let window = host.window,let content = window.contentView else { return }
                let view = host.workspace.active.terminal,previous = view.bounds.size
                view.resize(cols:100,rows:30)
                let desired = view.getOptimalFrameSize().size,current = content.bounds.size
                window.setContentSize(NSSize(width:current.width+desired.width-previous.width,height:current.height+desired.height-previous.height))
                content.layoutSubtreeIfNeeded()
            }
        }
        if SiteScreenshots.enabled { SiteScreenshots.run(self) }
        if !reviewing {
            updateChecker.enableInstallation(willRelaunch:{ [weak self] in self?.updateWillRelaunch() },
                                             cycleFinished:{ [weak self] in self?.updateCycleDidFinish() })
            startRecoveryCheckpoints()
        }
        if !reviewing,RecoveryHostFixture.root == nil,config.updates.checkAtLaunch {
            DispatchQueue.main.asyncAfter(deadline:.now()+2) { [weak self] in
                guard let self,!self.shuttingDown,self.config.updates.checkAtLaunch else { return }
                self.updateChecker.check(manual:false)
            }
        }
        if !reviewing { dropDownController.configure(config.dropDown) }
        RecoveryHostFixture.run(self)
    }
    @objc func accessibilityChanged() { applyAppearance() }
    @objc func newWindow(_ sender: Any?) { openWindow(profileID:profile(config.defaultProfileID)?.id) }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { if !flag { newWindow(nil) }; return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if keepingSessions { shuttingDown = true; return .terminateNow }
        if updateRelaunchPending {
            guard confirmUpdateRelaunchSessions() else { return .terminateCancel }
            if keepingSessions { shuttingDown = true; return .terminateNow }
        }
        let programs = Array(Set(windows.flatMap(\.confirmationPrograms))).sorted()
        if !updateRelaunchPending && !programs.isEmpty && !confirm(localized("Quit Moth?"), detail: localized("Running programs: {0}. Closing will end their sessions.", values: ["\(programs.joined(separator: ", "))"]), button: localized("Quit")) { return .terminateCancel }
        shuttingDown = true; recoveryTimer?.invalidate(); windows.forEach { $0.stop() }
        if SessionRecovery.enabled { try? FileManager.default.removeItem(at:SessionRecovery.manifestURL) }
        return .terminateNow
    }
    func updateWillRelaunch() { updateRelaunchPending = true }
    func updateCycleDidFinish() { updateRelaunchPending = false }
    static func updateSessionAlert(canKeepSessions: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = localized("Keep your sessions while updating?")
        if canKeepSessions {
            alert.informativeText = localized("Moth will install the update and relaunch. Keep Sessions preserves your windows, tabs, splits and running programs. End Sessions closes them before relaunching.")
            alert.addButton(withTitle:localized("Keep Sessions & Relaunch"))
            alert.addButton(withTitle:localized("End Sessions & Relaunch"))
            alert.addButton(withTitle:localized("Cancel")).keyEquivalent = "\u{1b}"
        } else {
            alert.messageText = localized("Some sessions cannot be kept during this update")
            alert.informativeText = localized("Some running panes cannot be preserved because session recovery is unavailable for them. Cancel to leave them running, or end all sessions to install the update and relaunch.")
            alert.addButton(withTitle:localized("Cancel")).keyEquivalent = "\r"
            alert.addButton(withTitle:localized("End Sessions & Relaunch"))
        }
        alert.buttons[1].hasDestructiveAction = true
        return alert
    }
    private func confirmUpdateRelaunchSessions() -> Bool {
        let running = windows.flatMap(\.workspaces).flatMap(\.panes).filter { $0.terminal.process.running }
        guard !running.isEmpty else { return true }
        let canKeep = SessionRecovery.enabled && running.allSatisfy { $0.terminal.session != nil }
        let response = updateRelaunchPrompt(Self.updateSessionAlert(canKeepSessions:canKeep))
        // A modal prompt can process an updater failure/cancellation callback.
        guard updateRelaunchPending else { return false }
        if response == .alertSecondButtonReturn { return true }
        guard canKeep,response == .alertFirstButtonReturn else { return false }
        do { try prepareToKeepSessions(resumeAfterUpdate:true); return true }
        catch { showError(error); return false }
    }
    func confirm(_ title: String, detail: String, button: String) -> Bool {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = detail
        alert.addButton(withTitle: button); alert.addButton(withTitle: localized("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
    @objc func newTab(_ sender: Any?) { if let active { active.newTab(nil) } else { newWindow(nil) } }
    @objc func splitRight(_ sender: Any?) { active?.workspace.split(vertical: true, config: active?.config ?? config) }
    @objc func splitDown(_ sender: Any?) { active?.workspace.split(vertical: false, config: active?.config ?? config) }
    static func isFullscreenShortcut(_ event: NSEvent) -> Bool {
        event.charactersIgnoringModifiers?.lowercased() == "f" && event.modifierFlags.intersection([.command,.control,.shift,.option]) == [.command,.control]
    }
    @objc func toggleNativeFullScreen(_ sender: Any?) { NSApp.keyWindow?.toggleFullScreen(sender) }
    @objc func toggleMaximizePane(_ sender: Any?) { active?.workspace.toggleMaximizePane() }
    @objc func nextPane(_ sender: Any?) { active?.nextPane() }
    @objc func nextTab(_ sender: Any?) { active?.nextTab() }
    @objc func selectTabNumber(_ sender: NSMenuItem) { active?.selectTab(at: sender.tag) }
    @objc func toggleBroadcastInput(_ sender: Any?) {
        guard let workspace = active?.workspace else { return }
        workspace.setBroadcastingInput(!workspace.broadcastingInput)
    }
    @objc func sendTextToPane(_ sender: Any?) {
        guard let controller = active else { return }
        let workspace = controller.workspace
        let destinations = windows.enumerated().flatMap { windowIndex,window in
            window.workspaces.enumerated().flatMap { tabIndex,tab in
                tab.orderedPanes.enumerated().filter { _,pane in tab.inputPanes.contains(where: { $0 === pane }) }.map { paneIndex,pane in
                    (pane,localized("Window {0} · Tab {1} · Pane {2} — {3} · {4}", values: ["\(windowIndex+1)", "\(tabIndex+1)", "\(paneIndex+1)", "\(pane.title)", "\(pane.id.uuidString.prefix(8))"]))
                }
            }
        }
        guard !destinations.isEmpty else { return }
        let alert = NSAlert(); alert.messageText = localized("Send Text to Pane")
        alert.informativeText = localized("Send text to a terminal without changing focus. Pane numbers follow their position in the layout.")
        alert.addButton(withTitle:localized("Send")); alert.addButton(withTitle:localized("Cancel"))
        let content = NSView(frame:NSRect(x:0,y:0,width:480,height:220))
        let target = NSPopUpButton(frame:NSRect(x:0,y:188,width:480,height:26))
        target.addItem(withTitle:localized("All live panes in the current tab"))
        target.setAccessibilityLabel(localized("Destination pane"))
        for (_,title) in destinations { target.addItem(withTitle:title) }
        if let index = destinations.firstIndex(where: { $0.0 !== workspace.active }) { target.selectItem(at:index+1) }
        else { target.selectItem(at:1) }
        let scroll = NSScrollView(frame:NSRect(x:0,y:36,width:480,height:142)); scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        let text = NSTextView(frame:scroll.bounds); text.isRichText = false; text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
        text.setAccessibilityLabel(localized("Text to send"))
        text.autoresizingMask = [.width]; text.isVerticallyResizable = true; scroll.documentView = text
        let submit = NSButton(checkboxWithTitle:localized("Send Return after text"),target:nil,action:nil); submit.frame = NSRect(x:0,y:0,width:480,height:24)
        content.addSubview(target); content.addSubview(scroll); content.addSubview(submit); alert.accessoryView = content
        alert.window.initialFirstResponder = text
        guard alert.runModal() == .alertFirstButtonReturn,!text.string.isEmpty else { return }
        let panes = target.indexOfSelectedItem == 0 ? workspace.inputPanes : [destinations[target.indexOfSelectedItem-1].0]
        // Recheck membership: panes can exit or close while the dialog is open.
        let live = windows.flatMap(\.workspaces).flatMap(\.inputPanes)
        for pane in panes where live.contains(where: { $0 === pane }) { pane.terminal.sendPaneText(text.string,submit:submit.state == .on) }
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(saveMetalPreset(_:)) { return active?.workspace.active?.terminal.terminalEffect != nil }
        if menuItem.action == #selector(editShader(_:)) {
            let enabled = active?.workspace.active?.terminal.usesGPU == true
            menuItem.toolTip = enabled ? localized("Write a Metal fragment for the active pane") : localized("Enable Metal in Settings → Advanced")
            return enabled
        }
        if menuItem.action == #selector(loadMetalPreset(_:)) { return active?.workspace.active?.terminal.usesGPU == true }
        if menuItem.action == #selector(selectEffect(_:)) || menuItem.action == #selector(effectStrength(_:)) { return validateEffect(menuItem) }
        if menuItem.action == #selector(toggleMap(_:)) || menuItem.action == #selector(toggleHUD(_:)) {
            guard let pane = active?.workspace.active else { return false }
            let enabled = menuItem.action == #selector(toggleMap(_:)) ? pane.sessionMap != nil : pane.terminal.hud != nil
            menuItem.state = enabled ? .on : .off
            return true
        }
        if menuItem.action == #selector(detachCurrentSession(_:)) {
            guard let workspace = active?.workspace,let pane = workspace.active else { return false }
            return pane.terminal.session != nil && workspace.inputPanes.contains(where: { $0 === pane })
        }
        if menuItem.action == #selector(toggleBroadcastInput(_:)) {
            menuItem.state = active?.workspace.broadcastingInput == true ? .on : .off
            return (active?.workspace.inputPanes.count ?? 0) > 1
        }
        if menuItem.action == #selector(sendTextToPane(_:)) { return windows.flatMap(\.workspaces).contains { !$0.inputPanes.isEmpty } }
        if menuItem.action == #selector(checkForUpdates(_:)) {
            menuItem.title = localized(updateChecker.isChecking ? "Checking for Updates…":"Check for Updates…")
            return !updateChecker.isChecking
        }
        if menuItem.action == #selector(toggleMaximizePane(_:)) {
            menuItem.title=localized(active?.workspace.isPaneMaximized == true ? "Restore Split Layout":"Maximise Pane")
            return (active?.workspace.panes.count ?? 0)>1
        }
        if menuItem.action == #selector(changeTheme(_:)) {
            menuItem.state = (menuItem.representedObject as? String) == (active?.config ?? config).theme ? .on : .off
        }
        if menuItem.action == #selector(changeTextEncoding(_:)) { menuItem.state = (menuItem.representedObject as? String) == active?.config.textEncoding ? .on : .off; return active != nil }
        if menuItem.action == #selector(assignWindowProfile(_:)) { menuItem.state = (menuItem.representedObject as? String) == active?.profileID ? .on : .off; return active != nil }
        if menuItem.action == #selector(selectTabNumber(_:)) {
            guard let active, active.workspaces.indices.contains(menuItem.tag) else { menuItem.state = .off; return false }
            menuItem.state = active.index == menuItem.tag ? .on : .off
        }
        if menuItem.action == #selector(exportTerminalArt(_:)) {
            guard let terminal = active?.workspace.active?.terminal else { return false }
            return menuItem.tag != 1 || !(terminal.getSelection() ?? "").isEmpty
        }
        if menuItem.action == #selector(saveSelectedText(_:)) { return !(active?.workspace.active.terminal.getSelection() ?? "").isEmpty }
        if menuItem.action == #selector(saveScrollback(_:)) || menuItem.action == #selector(printScrollback(_:)) { return active != nil }
        if menuItem.action == #selector(runMacro(_:)) { return active != nil && MacroRecorder.shared.source == nil }
        return true
    }
    private var currentManual: ManualPageController? {
        (NSApp.keyWindow?.windowController as? ManualWindowController)?.viewer ?? active?.workspace.active?.terminal.presentedManual
    }
    @discardableResult func showManualWindow(_ reference: ManualReference,viewer: ManualPageController? = nil) -> ManualWindowController {
        if viewer == nil,let existing = manualWindows.last {
            existing.viewer.open(reference); existing.showWindow(nil); existing.window?.makeKeyAndOrderFront(nil); return existing
        }
        let controller = ManualWindowController(reference,viewer:viewer)
        controller.onClose = { [weak self,weak controller] in self?.manualWindows.removeAll { $0 === controller } }
        manualWindows.append(controller); controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
        return controller
    }
    @objc func openManualPage(_ sender: Any?) { active?.workspace.active?.terminal.openManualSelection(sender) }
    @objc func find(_ sender: Any?) {
        if let settings = NSApp.keyWindow?.windowController as? AppearancePanel { settings.search.focus() }
        else if let manual = currentManual { manual.focusSearch() }
        else { active?.showFind() }
    }
    @objc func findNext(_ sender: Any?) { if let manual = currentManual { manual.find() } else { active?.stepFind(1) } }
    @objc func findPrevious(_ sender: Any?) { if let manual = currentManual { manual.find(backwards:true) } else { active?.stepFind(-1) } }
    @objc func moveTabLeft(_ sender: Any?) { active?.moveActiveTab(by: -1) }
    @objc func moveTabRight(_ sender: Any?) { active?.moveActiveTab(by: 1) }
    @objc func closePane(_ sender: Any?) {
        if let window = NSApp.keyWindow, !(window.windowController is TerminalWindowController) { window.performClose(sender) }
        else { active?.closePane() }
    }
    @objc func reloadConfig(_ sender: Any?) { readConfiguration(showError: true) }
    func readConfiguration(showError: Bool) {
        do { config = try Configuration.load(); reloadProfiles(); appearancePanel?.applyPendingAudioEdits(to:&config); configError = nil; applyAppearance() }
        catch { configError = error; windows.forEach { $0.refreshFooter() }; appearancePanel?.refresh(); if showError { self.showError(error) } }
        buildMenu()
    }
    func applyAppearance() { dropDownController.configure(config.dropDown); KeyboardSoundPlayer.shared.update((active?.config ?? config).keyboardSound); if !config.bell.badge { clearBellBadge(nil) }; windows.forEach { $0.applyAppearance() }; appearancePanel?.refresh() }
    @objc func editConfig(_ sender: Any?) {
        do {
            if FileManager.default.fileExists(atPath: Configuration.url.path) { _ = try? Configuration.expandFile() }
            else { try Configuration.expandFile() }
            NSWorkspace.shared.open(Configuration.url)
        } catch { showError(error) }
    }
    @objc func showConfigError(_ sender: Any?) { if let configError { showError(configError) } }
    @objc func changeTheme(_ sender: NSMenuItem) { changeActiveSettings { $0.theme = sender.representedObject as! String; $0.palette = nil } }
    @objc func zoomIn(_ sender: Any?) { guard let active else { return }; active.zoomFontSize = min(32,active.config.fontSize+1); active.applyAppearance() }
    @objc func zoomOut(_ sender: Any?) { guard let active else { return }; active.zoomFontSize = max(9,active.config.fontSize-1); active.applyAppearance() }
    @objc func toggleKeyboardSounds(_ sender: Any?) {
        changeActiveSettings { $0.keyboardSound.enabled.toggle() }
        if !(active?.config ?? config).keyboardSound.enabled { KeyboardSoundPlayer.shared.stop() }
    }
    @objc func selectBellMode(_ sender: NSMenuItem) { changeActiveSettings { $0.bell.mode = sender.representedObject as! String } }
    @objc func selectBellStyle(_ sender: NSMenuItem) { changeActiveSettings { $0.bell.style = sender.representedObject as! String } }
    @objc func previewBell(_ sender: Any?) { active?.workspace.active.terminal.feed(text: "\u{7}") }
    @objc func selectBackground(_ sender: NSMenuItem) {
        changeActiveSettings { $0.background.style = sender.representedObject as! String }
    }
    @objc func selectCursorShape(_ sender: NSMenuItem) {
        changeActiveSettings { $0.cursor.shape = sender.representedObject as! String }
    }
    @objc func selectCursorAnimation(_ sender: NSMenuItem) {
        changeActiveSettings { $0.cursor.animation = sender.representedObject as! String }
    }
    @objc func toggleStatus(_ sender: Any?) { changeActiveSettings { $0.window.showStatusBar.toggle() } }
    @objc func toggleTabs(_ sender: Any?) { changeActiveSettings { $0.window.showTabBar.toggle() } }
    func persistAppearance() {
        applyAppearance(); buildMenu()
        do { try Configuration.save(config) } catch { showError(error) }
    }
    @objc func demo(_ sender: Any?) {
        newTab(nil)
        if let script = Bundle.main.url(forResource: "showcase", withExtension: "sh") {
            active?.workspace.active.terminal.send(txt: "/bin/bash '\(script.path.replacingOccurrences(of: "'", with: "'\\''"))'\r")
        }
    }
    func showError(_ error: Error) { NSAlert(error: error).runModal() }
    func buildMenu() {
        let main = NSMenu()
        func menu(_ title: String) -> NSMenu { let item = NSMenuItem(); item.title = localized(title); let sub = NSMenu(title: localized(title)); item.submenu = sub; main.addItem(item); return sub }
        func item(_ menu: NSMenu, _ title: String, _ selector: Selector, _ key: String = "", _ flags: NSEvent.ModifierFlags = .command, action: String? = nil, target: AnyObject? = nil, localize: Bool = true) {
            let shortcut = action.flatMap { config.keybindings[$0] }.flatMap(Configuration.shortcut)
            let modifiers = shortcut?.1 ?? flags
            let equivalent = shortcut?.0 ?? key
            // AppKit represents shifted letters with uppercase key equivalents.
            let item = NSMenuItem(title: localize ? localized(title) : title, action: selector, keyEquivalent: modifiers.contains(.shift) ? equivalent.uppercased() : equivalent)
            item.keyEquivalentModifierMask = modifiers; item.target = target ?? self
            menu.addItem(item)
        }
        let app = menu("Moth")
        item(app, "About Moth", #selector(showAboutWindow(_:)))
        item(app, "Check for Updates…", #selector(checkForUpdates(_:)))
        item(app,"Install Command Line Tool…",#selector(installCommandLineTool(_:)))
        app.addItem(.separator()); item(app, "Settings…", #selector(showSettings(_:)), ",")
        item(app, "Edit Configuration…", #selector(editConfig(_:)))
        item(app, "Reload Configuration", #selector(reloadConfig(_:)), action: "reloadConfig")
        app.addItem(.separator()); item(app, "Hide Moth", #selector(NSApplication.hide(_:)), "h", target: NSApp)
        item(app,"Toggle Drop-down Terminal",#selector(toggleDropDown(_:)))
        item(app,"Quit and Keep Sessions",#selector(quitKeepingSessions(_:)))
        item(app, "Quit Moth", #selector(NSApplication.terminate(_:)), "q", target: NSApp)
        item(app,"Secure Keyboard Entry",#selector(toggleSecureKeyboardEntry(_:)))
        app.items.last?.state = secureKeyboardEntry ? .on : .off
        let file = menu("File")
        item(file,"Start Recording",#selector(TimeTravel.start),target:timeTravel)
        item(file,"Start Diagnostic Recording…",#selector(TimeTravel.startDiagnostic),target:timeTravel)
        item(file,"Save Diagnostic Trace…",#selector(TimeTravel.saveDiagnostic),target:timeTravel)
        item(file,"Stop Recording",#selector(TimeTravel.stop),target:timeTravel)
        item(file,"Time Travel…",#selector(TimeTravel.review),target:timeTravel)
        item(file,"Open Recording…",#selector(TimeTravel.openFile),target:timeTravel)
        item(file,"Save Recording…",#selector(TimeTravel.save),target:timeTravel)
        item(file,"Discard Recording…",#selector(TimeTravel.discard),target:timeTravel)
        file.addItem(.separator())
        item(file,"Export Selection…",#selector(exportTerminalArt(_:)))
        file.items.last?.tag = 1
        item(file,"Export Visible Screen…",#selector(exportTerminalArt(_:)))
        item(file,"Load Typography Preset…",#selector(loadTypePreset(_:)))
        item(file,"Save Typography Preset…",#selector(saveTypePreset(_:)))
        item(file,"Font Proof Sheet…",#selector(proofSheet(_:)))
        file.addItem(.separator())
        item(file,"Save Scrollback…",#selector(saveScrollback(_:)),"s")
        item(file,"Save Selected Text…",#selector(saveSelectedText(_:)))
        file.addItem(.separator()); item(file,"Page Setup…",#selector(pageSetup(_:)),"p",[.command,.shift])
        item(file,"Print…",#selector(printScrollback(_:)),"p")
        let shell = menu("Shell")
        item(shell, "New Window", #selector(newWindow(_:)), action: "newWindow")
        item(shell, "New Tab", #selector(newTab(_:)), action: "newTab")
        item(shell, "Split Right", #selector(splitRight(_:)), action: "splitRight")
        item(shell, "Split Down", #selector(splitDown(_:)), action: "splitDown")
        shell.addItem(.separator())
        item(shell,"Send Text to Pane…",#selector(sendTextToPane(_:)))
        item(shell,"Broadcast Input to Tab",#selector(toggleBroadcastInput(_:)))
        shell.addItem(.separator())
        item(shell,"Detach Session",#selector(detachCurrentSession(_:)))
        shell.items.last?.toolTip = localized("Keep this pane’s shell and jobs running. Available for sessions created with session persistence enabled in Advanced settings.")
        appendDetachedSessionMenu(to:shell)
        shell.addItem(.separator()); item(shell, "Reset Terminal", #selector(resetTerminal(_:)), action: "resetTerminal")
        item(shell, "Close Pane", #selector(closePane(_:)), action: "closePane")
        let edit = menu("Edit")
        // nil targets follow the responder chain to the focused terminal.
        for (title, selector, key) in [("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")] {
            let entry = NSMenuItem(title: localized(title), action: selector, keyEquivalent: key); edit.addItem(entry)
        }
        edit.addItem(.separator())
        item(edit,"Open Manual Page",#selector(openManualPage(_:)),action:"openManualPage")
        item(edit, "Find…", #selector(find(_:)), "f")
        item(edit, "Find Next", #selector(findNext(_:)), "g")
        item(edit, "Find Previous", #selector(findPrevious(_:)), "g", [.command, .shift])
        let current = active?.config ?? config
        let view = menu("View")
        item(view,"Maximise Pane",#selector(toggleMaximizePane(_:)),action:"toggleMaximizePane")
        item(view, "Next Pane", #selector(nextPane(_:)), action: "nextPane")
        item(view, "Next Tab", #selector(nextTab(_:)), action: "nextTab")
        let tabsItem = NSMenuItem(title: localized("Select Tab"), action: nil, keyEquivalent: "")
        let tabsMenu = NSMenu(title: localized("Select Tab")); tabsItem.submenu = tabsMenu; view.addItem(tabsItem)
        for number in 1...9 {
            item(tabsMenu, String(format:localized("Tab %d"),number), #selector(selectTabNumber(_:)), action: "selectTab\(number)")
            tabsMenu.items.last?.tag = number-1
        }
        item(view, "Move Tab Left", #selector(moveTabLeft(_:)), "[", [.command, .control, .shift])
        item(view, "Move Tab Right", #selector(moveTabRight(_:)), "]", [.command, .control, .shift])
        item(view, "Increase Font Size", #selector(zoomIn(_:)), "+")
        item(view, "Decrease Font Size", #selector(zoomOut(_:)), "-")
        view.addItem(.separator())
        let fullscreen = FullscreenMenuItem(title:localized("Toggle Full Screen"),action:#selector(toggleNativeFullScreen(_:)),keyEquivalent:"f")
        fullscreen.target = self; fullscreen.allowsAutomaticKeyEquivalentLocalization = false; fullscreen.keyEquivalentModifierMask = [.command,.control]; view.addItem(fullscreen)
        addEffects(to:view)
        item(view,"Scrollback Minimap",#selector(toggleMap(_:)))
        item(view,"Protocol Inspector…",#selector(inspectProtocol(_:)))
        item(view,"Renderer HUD",#selector(toggleHUD(_:)))
        item(view,"Inspect Glyph at Cursor",#selector(inspectCursorGlyph(_:)))
        item(view, "Settings…", #selector(showSettings(_:)))
        view.addItem(.separator())
        let cursorItem = NSMenuItem(title: localized("Cursor"), action: nil, keyEquivalent: "")
        let cursorMenu = NSMenu(title: localized("Cursor")); cursorItem.submenu = cursorMenu; view.addItem(cursorItem)
        for shape in ["block", "underline", "bar"] {
            let entry = NSMenuItem(title: localized(shape.capitalized), action: #selector(selectCursorShape(_:)), keyEquivalent: "")
            entry.representedObject = shape; entry.target = self; entry.state = current.cursor.shape == shape ? .on : .off
            cursorMenu.addItem(entry)
        }
        cursorMenu.addItem(.separator())
        for (animation, title) in [("breathe", "Breathe"), ("blink", "Blink"), ("noblink", "No Blink")] {
            let entry = NSMenuItem(title: localized(title), action: #selector(selectCursorAnimation(_:)), keyEquivalent: "")
            entry.representedObject = animation; entry.target = self; entry.state = current.cursor.animation == animation ? .on : .off
            cursorMenu.addItem(entry)
        }
        view.addItem(.separator())
        item(view,"Keyboard Sounds",#selector(toggleKeyboardSounds(_:)),action:"toggleKeyboardSounds")
        view.items.last?.state = current.keyboardSound.enabled ? .on : .off
        let bellItem = NSMenuItem(title: localized("Bell"), action: nil, keyEquivalent: "")
        let bellMenu = NSMenu(title: localized("Bell")); bellItem.submenu = bellMenu; view.addItem(bellItem)
        for (mode,title) in [("visual","Visual"),("sound","Sound"),("both","Visual and Sound"),("off","Off")] {
            let entry = NSMenuItem(title: localized(title), action: #selector(selectBellMode(_:)), keyEquivalent: "")
            entry.target = self; entry.representedObject = mode; entry.state = current.bell.mode == mode ? .on : .off
            bellMenu.addItem(entry)
        }
        bellMenu.addItem(.separator())
        let effectItem = NSMenuItem(title: localized("Visual Effect"), action: nil, keyEquivalent: "")
        let effectMenu = NSMenu(title: localized("Visual Effect")); effectItem.submenu = effectMenu; bellMenu.addItem(effectItem)
        for (style,title) in [("border","Pane Border"),("flash","Soft Pane Flash"),("window-border","Window Border")] {
            let entry = NSMenuItem(title: localized(title), action: #selector(selectBellStyle(_:)), keyEquivalent: "")
            entry.target = self; entry.representedObject = style; entry.state = current.bell.style == style ? .on : .off
            effectMenu.addItem(entry)
        }
        bellMenu.addItem(.separator()); item(bellMenu, "Clear Bell Badge", #selector(clearBellBadge(_:)))
        item(bellMenu, "Preview Bell", #selector(previewBell(_:)))
        view.addItem(.separator())
        item(view, "Show Status Bar", #selector(toggleStatus(_:)))
        view.items.last?.state = current.window.showStatusBar ? .on : .off
        item(view, "Show Tab Bar", #selector(toggleTabs(_:)))
        view.items.last?.state = current.window.showTabBar ? .on : .off
        let macrosMenu = menu("Macros")
        item(macrosMenu,"Manage Macros…",#selector(showMacros(_:)))
        item(macrosMenu,MacroRecorder.shared.source == nil ? "Start Recording" : "Stop Recording…",#selector(toggleMacroRecording(_:)))
        item(macrosMenu,"Stop Playback",#selector(stopMacro(_:))); macrosMenu.addItem(.separator())
        for name in config.macros.keys.sorted() {
            let macro = config.macros[name]!, key = Configuration.shortcut(macro.shortcut)
            item(macrosMenu,name,#selector(runMacro(_:)),key?.0 ?? "",key?.1 ?? .command,localize:false)
            macrosMenu.items.last?.representedObject = name
        }
        let windowsMenu = menu("Window")
        let newProfileItem = NSMenuItem(title:localized("New Window with Profile"),action:nil,keyEquivalent:"")
        let newProfileMenu = NSMenu(title:localized("New Window with Profile")); newProfileItem.submenu = newProfileMenu; windowsMenu.addItem(newProfileItem)
        let assignItem = NSMenuItem(title:localized("Window Profile"),action:nil,keyEquivalent:"")
        let assignMenu = NSMenu(title:localized("Window Profile")); assignItem.submenu = assignMenu; windowsMenu.addItem(assignItem)
        for (name,id) in [(localized("Default"),Optional<String>.none)]+profiles.map({ ($0.name,Optional($0.id)) }) {
            item(newProfileMenu,name,#selector(newProfileWindow(_:)),localize:false); newProfileMenu.items.last?.representedObject = id
            item(assignMenu,name,#selector(assignWindowProfile(_:)),localize:false); assignMenu.items.last?.representedObject = id
        }
        item(windowsMenu,"Manage Profiles…",#selector(showProfiles(_:)))
        let encodingItem = NSMenuItem(title:localized("Text Encoding"),action:nil,keyEquivalent:"")
        let encodingMenu = NSMenu(title:localized("Text Encoding")); encodingItem.submenu = encodingMenu; windowsMenu.addItem(encodingItem)
        for encoding in TerminalTextEncoding.available(active?.config ?? config) { item(encodingMenu,encoding.title+(config.enabledEncodings.contains(encoding.id) ? "" : " (current)"),#selector(changeTextEncoding(_:))); encodingMenu.items.last?.representedObject = encoding.id }
        windowsMenu.addItem(.separator())
        item(windowsMenu, "Saved Layouts…", #selector(showSavedLayouts(_:)), action:"openLayouts")
        item(windowsMenu, "Save Window Layout…", #selector(saveWindowLayout(_:)))
        windowsMenu.addItem(.separator())
        item(windowsMenu, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        windowsMenu.items.last?.target = nil
        item(windowsMenu, "Zoom", #selector(NSWindow.performZoom(_:)))
        windowsMenu.items.last?.target = nil
        item(windowsMenu, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)), target: NSApp)
        NSApp.windowsMenu = windowsMenu
        if configError != nil { app.addItem(.separator()); item(app, "Configuration Error…", #selector(showConfigError(_:))) }
        let help = menu("Help")
        item(help, "Documentation", #selector(showDocumentation(_:)))
        item(help, "What’s New?", #selector(showReleaseNotes(_:)))
        item(help, "Review Crash Report…", #selector(reviewCrashReport(_:)))
        NSApp.mainMenu = main
    }
}

final class TerminalWindowController: NSWindowController, NSWindowDelegate {
    unowned let application: App
    var profileID: String? {
        didSet { if profileID != oldValue { application.scheduleRecoveryCheckpoint() } }
    }
    var profileSnapshot: TerminalProfile?
    var zoomFontSize: Double?
    private var configuredFontName: String?
    private var configuredFontSize: Double?
    var baseConfiguration: Configuration {
        if let found = application.profile(profileID) { profileSnapshot = found }
        return profileID == nil ? application.config : profileSnapshot?.applying(to:application.config) ?? application.config
    }
    var config: Configuration {
        var result = baseConfiguration
        if let zoomFontSize { result.fontSize = zoomFontSize }; return result
    }
    var workspaces: [Workspace] = [] {
        didSet { application.scheduleRecoveryCheckpoint() }
    }
    var index = 0 {
        didSet { if index != oldValue { application.scheduleRecoveryCheckpoint() } }
    }
    var pendingInitialFocus = false
    private var initialFocusRetry:DispatchWorkItem?
    private var initialFocusAttempts=0
    let content = FlowBackgroundView(frame: .zero)
    let footer = NSView()
    let tabBar = TerminalTabBar()
    var tabs: TabStrip { tabBar.strip }
    let findBar = FindBar(frame: .zero)
    private var findHeight: NSLayoutConstraint!
    private var searchTimer: Timer?
    private var searchDebounce: DispatchWorkItem?
    private weak var searchPane: Pane?
    private var searchVersion: UInt64?
    private(set) var searchMatches: [TerminalSearchMatch] = []
    private(set) var searchIndex = -1
    private var searchTruncated = false
    private var searchError: String?
    let stage = NSView()
    let status = NSTextField(labelWithString: "")
    var footerHeight: NSLayoutConstraint!
    private var tabSignature = ""
    private var chromeConstraints: [NSLayoutConstraint] = []
    private var chromePosition: String?
    private let titlebarChrome = NSTitlebarAccessoryViewController()
    private let titlebarChromeHost = NSView()
    var workspace: Workspace { workspaces[index] }
    var confirmationPrograms: [String] { Array(Set(workspaces.flatMap(\.panes).flatMap { $0.closeWarningPrograms(config.closeConfirmation) })).sorted() }
    let recoveryID = UUID()
    var runningCount: Int { workspaces.flatMap(\.panes).filter { $0.terminal.process.running }.count }
    init(application: App, savedLayout: SavedWindowLayout? = nil, profileID: String? = nil, adopting: Workspace? = nil, template: TerminalWindowController? = nil,initialDirectory: String? = nil) {
        self.application = application
        self.profileSnapshot = template?.profileSnapshot ?? application.profile(profileID ?? savedLayout?.profileID)
        self.profileID = template?.profileID ?? self.profileSnapshot?.id
        self.zoomFontSize = template?.zoomFontSize
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Moth"; window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true; window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 560, height: 360); window.delegate = self
        window.contentView = content
        tabs.controller = self
        findBar.isHidden = true
        findBar.changed = { [weak self] in self?.scheduleSearch() }
        findBar.step = { [weak self] direction in self?.stepFind(direction) }
        findBar.dismissed = { [weak self] in self?.hideFind() }
        status.font = .systemFont(ofSize: 10); status.textColor = .secondaryLabelColor
        status.alignment = .right; status.lineBreakMode = .byTruncatingMiddle
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        footer.wantsLayer = true
        for view in [stage, footer, findBar] { view.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(view) }
        for view in [tabBar, status] { view.translatesAutoresizingMaskIntoConstraints = false; footer.addSubview(view) }
        footerHeight = footer.heightAnchor.constraint(equalToConstant: 28)
        findHeight = findBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            findBar.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor), findBar.leadingAnchor.constraint(equalTo: content.leadingAnchor), findBar.trailingAnchor.constraint(equalTo: content.trailingAnchor), findHeight,
            stage.topAnchor.constraint(equalTo: findBar.bottomAnchor), stage.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 1), stage.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -1),
            footerHeight,
            tabBar.leadingAnchor.constraint(equalTo:footer.leadingAnchor,constant:10),tabBar.topAnchor.constraint(equalTo:footer.topAnchor),tabBar.bottomAnchor.constraint(equalTo:footer.bottomAnchor),tabBar.trailingAnchor.constraint(equalTo:status.leadingAnchor,constant:-10),
            status.widthAnchor.constraint(lessThanOrEqualTo:footer.widthAnchor,multiplier:0.3),
            status.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -12), status.centerYAnchor.constraint(equalTo: footer.centerYAnchor), status.widthAnchor.constraint(lessThanOrEqualToConstant: 380)
        ])
        if let adopting {
            if let size = template?.window?.contentView?.bounds.size { window.setContentSize(size) }
            addWorkspace(adopting); showWorkspace()
        } else if let savedLayout {
            for tab in savedLayout.tabs { addWorkspace(Workspace(config:config,saved:tab)) }
            index = savedLayout.activeTab
            let minimum = savedLayout.tabs.map { $0.root.minimumSize }.reduce(NSSize(width:560,height:360)) { NSSize(width:max($0.width,$1.width+2),height:max($0.height,$1.height+60)) }
            window.minSize = minimum; window.setContentSize(NSSize(width:max(minimum.width,savedLayout.width),height:max(minimum.height,savedLayout.height)))
            window.title = "Moth — "+savedLayout.name; showWorkspace()
        } else if let initialDirectory {
            var launchConfig = config; launchConfig.advanced.workingDirectory = initialDirectory
            addWorkspace(Workspace(config:launchConfig)); showWorkspace()
        } else { newTab(nil) }
        applyAppearance(updatePanes:adopting == nil)
        if let adopting { adopting.panes.forEach { $0.applyForTransfer(config) } }
    }
    required init?(coder: NSCoder) { fatalError() }
    func presentAndFocus() {
        guard let window,!workspaces.isEmpty else { return }
        pendingInitialFocus = true; window.initialFirstResponder = workspace.active.terminal
        showWindow(nil); content.layoutSubtreeIfNeeded()
        NSApp.activate(ignoringOtherApps:true); window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(workspace.active.terminal)
        DispatchQueue.main.async { [weak self] in self?.finishInitialFocus() }
    }
    func finishInitialFocus(retrying:Bool = false) {
        initialFocusRetry?.cancel();initialFocusRetry=nil
        guard pendingInitialFocus,application.windows.contains(where:{$0 === self}),let window,window.isVisible,!workspaces.isEmpty else { return }
        if !retrying { initialFocusAttempts=40 }
        let terminal=workspace.active.terminal
        if NSApp.isActive,window.isKeyWindow,NSApp.keyWindow === window,!terminal.readOnly,!terminal.isHidden {
            content.layoutSubtreeIfNeeded()
            if window.firstResponder === terminal,!terminal.hasFocus { window.makeFirstResponder(nil) }
            if window.makeFirstResponder(terminal),window.firstResponder === terminal,terminal.hasFocus {
                pendingInitialFocus=false;return
            }
        }
        guard initialFocusAttempts>0 else { return };initialFocusAttempts-=1
        let retry=DispatchWorkItem { [weak self] in self?.finishInitialFocus(retrying:true) }
        initialFocusRetry=retry;DispatchQueue.main.asyncAfter(deadline:.now()+0.025,execute:retry)
    }
    func applyAppearance(updatePanes: Bool = true) {
        let base = baseConfiguration
        if let configuredFontName,configuredFontName != base.fontName || configuredFontSize != base.fontSize { zoomFontSize = nil }
        configuredFontName = base.fontName; configuredFontSize = base.fontSize
        window?.appearance = NSAppearance(named: config.selectedTheme.light ? .aqua : .darkAqua)
        window?.isOpaque = config.windowBackgroundOpacity == 1
        window?.backgroundColor = config.windowBackgroundOpacity == 1 ? config.colors.0 : .clear
        window?.alphaValue = 1
        applyWindowGlass()
        content.apply(config)
        footer.layer?.backgroundColor = config.colors.0.withAlphaComponent(0.25).cgColor
        if updatePanes { for ws in workspaces { for pane in ws.panes { pane.apply(config) } } }
        refreshFooter()
    }
    private func placeChrome(height: CGFloat) {
        guard let window else { return }
        let position = config.window.chromePosition
        if chromePosition != position {
            chromePosition = position
            NSLayoutConstraint.deactivate(chromeConstraints); chromeConstraints = []
            if let index = window.titlebarAccessoryViewControllers.firstIndex(where: { $0 === titlebarChrome }) { window.removeTitlebarAccessoryViewController(at:index) }
            footer.removeFromSuperview()
            if position == "titlebar" {
                titlebarChromeHost.frame = NSRect(x:0,y:0,width:window.frame.width,height:height)
                titlebarChromeHost.autoresizingMask = [.width]
                titlebarChrome.view = titlebarChromeHost; titlebarChrome.layoutAttribute = .bottom
                titlebarChromeHost.addSubview(footer)
                chromeConstraints = [footer.leadingAnchor.constraint(equalTo:titlebarChromeHost.leadingAnchor),footer.trailingAnchor.constraint(equalTo:titlebarChromeHost.trailingAnchor),footer.topAnchor.constraint(equalTo:titlebarChromeHost.topAnchor),footer.bottomAnchor.constraint(equalTo:titlebarChromeHost.bottomAnchor),stage.bottomAnchor.constraint(equalTo:content.bottomAnchor,constant:-1)]
                NSLayoutConstraint.activate(chromeConstraints); window.addTitlebarAccessoryViewController(titlebarChrome)
            } else {
                content.addSubview(footer)
                chromeConstraints = [footer.leadingAnchor.constraint(equalTo:content.leadingAnchor,constant:1),footer.trailingAnchor.constraint(equalTo:content.trailingAnchor,constant:-1),footer.bottomAnchor.constraint(equalTo:content.bottomAnchor,constant:-1),stage.bottomAnchor.constraint(equalTo:footer.topAnchor)]
                NSLayoutConstraint.activate(chromeConstraints)
            }
        }
        if position == "titlebar" {
            titlebarChrome.fullScreenMinHeight = height
            titlebarChromeHost.isHidden = height == 0
            if titlebarChromeHost.frame.height != height { titlebarChromeHost.setFrameSize(NSSize(width:window.frame.width,height:height)) }
        }
    }
    func fitMinimumSize() {
        guard let window else { return }
        let size = workspaces.map(\.minimumSize).reduce(NSSize(width:560,height:360)) {
            NSSize(width:max($0.width,$1.width+2),height:max($0.height,$1.height+60))
        }
        window.minSize = size
        if window.frame.width < size.width || window.frame.height < size.height {
            var frame = window.frame; frame.size.width = max(frame.width,size.width); frame.size.height = max(frame.height,size.height)
            window.setFrame(frame,display:false)
        }
    }
    func refreshFooter() {
        guard !workspaces.isEmpty else { return }
        fitMinimumSize()
        let showTabs = config.window.showTabBar && workspaces.count > 1
        let broadcasting = workspace.broadcastingInput
        tabBar.isHidden = !showTabs; status.isHidden = !config.window.showStatusBar && !broadcasting
        let showFooter = showTabs || config.window.showStatusBar || broadcasting
        footer.isHidden = !showFooter; footerHeight.constant = showFooter ? 28 : 0
        placeChrome(height:showFooter ? 28 : 0)
        let error = application.configError ?? application.profileError ?? application.recoveryError
        status.stringValue = !config.window.showStatusBar ? "" : error == nil ? "\(workspace.title)   ·   \(workspace.active.dimensions.stringValue)" : (application.recoveryError != nil && application.configError == nil && application.profileError == nil ? localized("Session recovery unavailable") : localized("Configuration error · using last valid settings"))
        if MacroRecorder.shared.source === workspace.active.terminal { status.stringValue = localized("● Recording macro · Stop from the Macros menu") }
        if broadcasting { status.stringValue = localized("● Broadcasting input to {0} panes", values: ["\(workspace.inputPanes.count)"]) }
        status.textColor = broadcasting ? .systemOrange : .secondaryLabelColor
        status.toolTip = broadcasting ? localized("Input goes to every live pane in this tab. Turn off Shell → Broadcast Input to Tab to stop.") : error?.localizedDescription ?? workspace.title
        window?.title = workspace.title+(profileSnapshot.map { " — "+$0.name } ?? "")
        if !findBar.isHidden && searchPane !== workspace.active { refreshSearch() }
        let signature = "\(index):" + workspaces.map { "\($0.id):\($0.title)" }.joined(separator: "|")
        guard signature != tabSignature else { return }
        tabSignature = signature
        tabBar.prepareForReload()
        for view in tabs.arrangedSubviews { tabs.removeArrangedSubview(view); view.removeFromSuperview() }
        for (i, ws) in workspaces.enumerated() {
            let button = TerminalTabButton(title: "\(i+1)  \(ws.title)", target: self, action: #selector(selectTab(_:)))
            button.workspaceID = ws.id; button.sourceController = self
            button.toolTip = localized("{0} · Drag to reorder or move to another window", values: ["\(ws.title)"])
            button.tag = i; button.isBordered = false; button.state = i == index ? .on : .off
            button.font = .systemFont(ofSize: 11, weight: i == index ? .medium : .regular)
            button.lineBreakMode = .byTruncatingMiddle; button.setAccessibilityLabel(localized("Tab {0}: {1}", values: ["\(i+1)", "\(ws.title)"]))
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let item = TerminalTabItem(button:button)
            item.hasPendingBell = ws.hasPendingBell
            tabs.addArrangedSubview(item)
        }
        tabBar.tabsChanged(selected:workspace.id)
    }
    @objc func selectTabFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,let index = workspaces.firstIndex(where: { $0.id == id }) else { return }
        selectTab(at:index)
    }
    func newTab(_ sender: Any?) {
        guard workspaces.count < 12 else { NSSound.beep(); return }
        let directory = workspaces.indices.contains(index) ? workspace.active.localWorkingDirectory : nil
        addWorkspace(Workspace(config:config,inheritedDirectory:directory)); index = workspaces.count-1; showWorkspace()
    }
    func clearActiveTabBell() {
        guard workspaces.indices.contains(index), workspace.hasPendingBell else { return }
        updateTabBell(workspace)
    }
    private func updateTabBell(_ ws: Workspace) {
        if workspaces.indices.contains(index), workspace === ws, ws.root.superview === stage,
           NSApp.isActive, let window, window.isKeyWindow, window.isVisible, !window.isMiniaturized {
            for pane in ws.panes { pane.hasPendingBell = false }
        }
        tabBar.buttons.first { $0.workspaceID == ws.id }?.hasPendingBell = ws.hasPendingBell
    }
    private func addWorkspace(_ ws: Workspace) {
        ws.bell = { [weak application] in application?.recordBell() }
        ws.pendingBellChanged = { [weak self] ws in self?.updateTabBell(ws) }
        ws.notification = { [weak application] pane, title, body in
            guard let application else { return }
            TerminalNotifications.shared.deliver(title:title,body:body,pane:pane,application:application)
        }
        ws.closeRequested = { [weak self,weak ws] pane in
            guard let self,let ws,let index = self.workspaces.firstIndex(where: { $0 === ws }) else { return }
            self.index = index; ws.active = pane; ws.highlight(); self.window?.makeFirstResponder(pane.terminal); self.closePane()
        }
        ws.sessionEnded = { [weak self,weak ws] pane in guard let self,let ws,self.config.closeOnExit,pane.ended else { return }; self.removeSession(pane,from:ws) }
        ws.recoveryChanged = { [weak self] in self?.application.scheduleRecoveryCheckpoint() }
        ws.changed = { [weak self] in self?.refreshFooter() }
        workspaces.append(ws)
    }
    @objc func selectTab(_ sender: NSButton) { selectTab(at: sender.tag) }
    func selectTab(at newIndex: Int) {
        guard workspaces.indices.contains(newIndex) else { return }
        index = newIndex; showWorkspace()
    }
    func showWorkspace() {
        fitMinimumSize()
        stage.subviews.forEach { $0.removeFromSuperview() }
        workspace.mount(workspace.root, in: stage)
        clearActiveTabBell()
        stage.layoutSubtreeIfNeeded(); workspace.applyRestoredGeometry(); refreshFooter()
        window?.initialFirstResponder = workspace.active.terminal
        window?.makeFirstResponder(workspace.active.terminal)
    }
    func nextPane() {
        let panes = workspace.orderedPanes, i = panes.firstIndex(of: workspace.active) ?? 0
        workspace.focusPane(panes[(i+1)%panes.count])
    }
    func nextTab() { index = (index+1)%workspaces.count; showWorkspace() }
    func closePane() {
        let programs = workspace.active.closeWarningPrograms(config.closeConfirmation)
        guard programs.isEmpty || application.confirm(localized("Close this shell session?"), detail: localized("Running programs: {0}. The session will end.", values: ["\(programs.joined(separator: ", "))"]), button: localized("Close Session")) else { return }
        removeSession(workspace.active,from:workspace)
    }
    func removeSession(_ pane: Pane,from ws: Workspace) {
        guard let removedIndex = workspaces.firstIndex(where: { $0 === ws }),ws.panes.contains(where: { $0 === pane }) else { return }
        if ws.panes.count > 1 { ws.close(pane); refreshFooter(); return }
        let selected = workspace
        ws.stop(); workspaces.remove(at:removedIndex)
        if workspaces.isEmpty { window?.close() }
        else if selected === ws { index = min(removedIndex,workspaces.count-1); showWorkspace() }
        else { index = workspaces.firstIndex(where: { $0 === selected }) ?? 0; refreshFooter() }
    }
    @discardableResult
    func moveTab(id: UUID, toInsertionIndex destination: Int) -> Bool {
        guard let source = workspaces.firstIndex(where: { $0.id == id }), (0...workspaces.count).contains(destination) else { return false }
        let selected = workspace
        let moved = workspaces.remove(at: source)
        workspaces.insert(moved, at: destination > source ? destination-1 : destination)
        index = workspaces.firstIndex(where: { $0 === selected })!
        refreshFooter()
        return true
    }
    /// Transfers ownership of the existing view tree, without ending or recreating a PTY.
    private func takeWorkspace(_ id: UUID) -> Workspace? {
        guard let source = workspaces.firstIndex(where: { $0.id == id }) else { return nil }
        let selected = workspace,removed = workspaces.remove(at:source)
        removed.root.removeFromSuperview()
        if !workspaces.isEmpty {
            index = workspaces.firstIndex(where: { $0 === selected }) ?? min(source,workspaces.count-1)
            showWorkspace()
        } else { index = 0; hideFind() }
        return removed
    }
    func canReceiveTab(_ id: UUID) -> Bool {
        guard let source = application.owner(ofTab:id) else { return false }
        return source === self || workspaces.count < 12
    }
    @discardableResult func receiveTab(_ id: UUID,at insertion: Int? = nil) -> Bool {
        guard canReceiveTab(id),let source = application.owner(ofTab:id) else { return false }
        let destination = insertion ?? workspaces.count
        guard (0...workspaces.count).contains(destination) else { return false }
        if source === self { return moveTab(id:id,toInsertionIndex:destination) }
        guard let moved = source.takeWorkspace(id) else { return false }
        addWorkspace(moved)
        workspaces.removeLast(); workspaces.insert(moved,at:destination); index = destination
        moved.panes.forEach { $0.applyForTransfer(config) }
        showWorkspace(); window?.makeKeyAndOrderFront(nil)
        if source.workspaces.isEmpty { source.window?.close() }
        application.checkpointTransferredSessions()
        return true
    }
    @discardableResult func detachTab(_ id: UUID,at point: NSPoint) -> TerminalWindowController? {
        guard let moved = takeWorkspace(id) else { return nil }
        let controller = TerminalWindowController(application:application,adopting:moved,template:self)
        application.windows.append(controller)
        if let window = controller.window {
            let screen = NSScreen.screens.first { $0.visibleFrame.contains(point) } ?? NSScreen.main
            let area = screen?.visibleFrame ?? window.frame
            window.setFrameOrigin(NSPoint(x:max(area.minX,min(point.x-80,area.maxX-window.frame.width)),y:max(area.minY,min(point.y-window.frame.height+20,area.maxY-window.frame.height))))
            controller.presentAndFocus()
        }
        if workspaces.isEmpty { window?.close() }
        application.checkpointTransferredSessions()
        return controller
    }
    func closeTab(_ id: UUID) {
        guard let ws = workspaces.first(where: { $0.id == id }) else { return }
        let programs = Array(Set(ws.panes.flatMap { $0.closeWarningPrograms(config.closeConfirmation) })).sorted()
        guard programs.isEmpty || application.confirm(localized("Close this tab?"),detail:localized("Running programs: {0}. Their sessions will end.", values: [programs.joined(separator: ", ")]),button:localized("Close Tab")) else { return }
        guard let removed = takeWorkspace(id) else { return }; removed.stop()
        if workspaces.isEmpty { window?.close() }
        application.checkpointTransferredSessions()
    }
    func moveActiveTab(by offset: Int) {
        let target = index+offset
        guard workspaces.indices.contains(target) else { return }
        _ = moveTab(id: workspace.id, toInsertionIndex: target > index ? target+1 : target)
    }
    func showFind() {
        pendingInitialFocus = false
        findHeight.isActive = false; findBar.isHidden = false
        content.layoutSubtreeIfNeeded()
        refreshSearch(); window?.makeFirstResponder(findBar.field)
        if searchTimer == nil {
            let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
                guard let self, !self.findBar.isHidden else { return }
                if self.searchPane !== self.workspace.active || self.searchVersion != self.workspace.active.terminal.getTerminal().searchContentVersion { self.refreshSearch(preserveMatch: true) }
            }
            RunLoop.main.add(timer, forMode: .common); searchTimer = timer
        }
    }
    func hideFind() {
        searchPane?.sessionMap?.matches = []
        searchDebounce?.cancel(); searchTimer?.invalidate(); searchTimer = nil
        findBar.isHidden = true; findHeight.isActive = true
        content.layoutSubtreeIfNeeded(); if !workspaces.isEmpty { pendingInitialFocus = workspace.active.terminal.replayingSession; window?.makeFirstResponder(workspace.active.terminal) }
    }
    private func scheduleSearch() {
        searchVersion = nil
        searchDebounce?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.refreshSearch() }
        searchDebounce = item; DispatchQueue.main.asyncAfter(deadline: .now()+0.15, execute: item)
    }
    func refreshSearch(preserveMatch: Bool = false) {
        guard !findBar.isHidden else { return }
        let pane = workspace.active!, terminal = pane.terminal.getTerminal()
        let old = preserveMatch && searchPane === pane && searchMatches.indices.contains(searchIndex) ? searchMatches[searchIndex] : nil
        let result = terminal.find(findBar.field.stringValue,caseSensitive:findBar.matchCase.state == .on,regularExpression:findBar.regex.state == .on)
        if searchPane !== pane { searchPane?.sessionMap?.matches = [] }
        pane.sessionMap?.matches = result.matches.map(\.startRow)
        searchPane = pane; searchVersion = terminal.searchContentVersion
        searchMatches = result.matches; searchTruncated = result.truncated; searchError = result.error
        searchIndex = old.flatMap { searchMatches.firstIndex(of: $0) } ?? (searchMatches.isEmpty ? -1 : 0)
        revealFind()
        findBar.count.textColor = result.error == nil ? .secondaryLabelColor : .systemRed
        findBar.count.toolTip = result.error ?? (result.truncated ? localized("Search stopped at its result or time limit; these are partial results.") : nil)
    }
    func stepFind(_ direction: Int) {
        if findBar.isHidden { showFind() }
        searchDebounce?.cancel()
        if searchVersion != workspace.active.terminal.getTerminal().searchContentVersion || searchPane !== workspace.active { refreshSearch(preserveMatch: true) }
        guard !searchMatches.isEmpty else { return }
        searchIndex = (searchIndex + direction + searchMatches.count) % searchMatches.count
        revealFind()
    }
    private func revealFind() {
        if searchMatches.indices.contains(searchIndex) { _ = searchPane?.terminal.revealSearchMatch(searchMatches[searchIndex]) }
        if searchError != nil { findBar.resultText = localized("Invalid regex"); return }
        findBar.resultText = findBar.field.stringValue.isEmpty ? "" : searchMatches.isEmpty ? (searchTruncated ? localized("Search limit reached") : localized("No matches")) : "\(searchIndex+1) / \(searchMatches.count)\(searchTruncated ? "+" : "")"
    }
    func stop() { searchDebounce?.cancel(); searchTimer?.invalidate(); searchTimer = nil; workspaces.forEach { $0.stop() } }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let programs = confirmationPrograms
        guard programs.isEmpty || application.confirm(localized("Close this window?"), detail: localized("Running programs: {0}. Their sessions will end.", values: ["\(programs.joined(separator: ", "))"]), button: localized("Close Window")) else { return false }
        stop(); return true
    }
    func windowDidMove(_ notification: Notification) { application.scheduleRecoveryCheckpoint() }
    func windowDidResize(_ notification: Notification) { application.scheduleRecoveryCheckpoint() }
    func windowWillClose(_ notification: Notification) { if !application.keepingSessions { stop() }; application.windows.removeAll { $0 === self }; application.saveRecoveryCheckpoint() }
    func windowDidBecomeKey(_ notification: Notification) { clearActiveTabBell(); finishInitialFocus(); application.lastTerminalWindow = self; KeyboardSoundPlayer.shared.update(config.keyboardSound); application.buildMenu(); content.layoutSubtreeIfNeeded(); if !workspaces.isEmpty { workspace.applyRestoredGeometry() }; refreshFooter() }
    func windowDidEnterFullScreen(_ notification: Notification) { content.needsLayout = true }
    func windowDidExitFullScreen(_ notification: Notification) { content.needsLayout = true }
    func windowDidMiniaturize(_ notification: Notification) { content.pauseMotion(true) }
    func windowDidDeminiaturize(_ notification: Notification) { content.pauseMotion(false); clearActiveTabBell() }
}

enum ThemePreview {
    static func preview(_ config: Configuration, motion: Bool, time: Double = 4) -> NSImage {
        let size = NSSize(width: 280, height: 176), scale: CGFloat = 2
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width*scale), pixelsHigh: Int(size.height*scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
        let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.current = graphics
        let context = graphics.cgContext; context.scaleBy(x: scale, y: scale)
        let rect = NSRect(origin: .zero, size: size)
        if config.theme == "system" {
            for (index,name) in ["moth-dark","moth-light"].enumerated() {
                var half = Configuration(); half.theme = name; half.background.style = "solid"
                context.saveGState(); context.clip(to:CGRect(x:CGFloat(index)*size.width/2,y:0,width:size.width/2,height:size.height))
                preview(half,motion:false).draw(in:rect); context.restoreGState()
            }
            bitmap.size = size; let image = NSImage(size:size); image.addRepresentation(bitmap); return image
        }
        let base = CAGradientLayer(); base.frame = rect
        (config.background.style == "solid" ? config.background.paint : Configuration.Paint()).apply(to: base, fallback: config.colors.0); base.render(in: context)
        if motion, config.background.style != "solid", let cg = FlowBackgroundView.render(config: config, size: NSSize(width: size.width*scale, height: size.height*scale), time: time) {
            context.saveGState(); context.setAlpha(CGFloat(config.backgroundFieldOpacity)); context.draw(cg, in: rect); context.restoreGState()
        }
        // Quiet window chrome gives scale without covering the colour field.
        NSColor.black.withAlphaComponent(0.10).setFill(); NSRect(x: 0, y: 151, width: size.width, height: 25).fill()
        for (index, hex) in ["FF6159", "FFBD2E", "28C840"].enumerated() {
            NSColor.hex(hex).withAlphaComponent(0.85).setFill()
            NSBezierPath(ovalIn: NSRect(x: 13+index*12, y: 160, width: 7, height: 7)).fill()
        }
        let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .medium)
        func text(_ value: String, x: CGFloat, y: CGFloat, color: NSColor) {
            (value as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: font, .foregroundColor: color])
        }
        text("~/projects", x: 19, y: 112, color: config.colors.1.withAlphaComponent(0.72))
        text("❯", x: 19, y: 85, color: config.colors.2)
        text("moth", x: 38, y: 85, color: config.colors.1)
        if !motion {
            for (index, color) in [config.colors.1, config.colors.2, config.colors.1.withAlphaComponent(0.35)].enumerated() {
                color.setFill(); NSBezierPath(roundedRect: NSRect(x: 19+index*51, y: 30, width: 39, height: 8), xRadius: 4, yRadius: 4).fill()
            }
        } else {
            config.colors.2.withAlphaComponent(0.9).setFill(); NSRect(x: 78, y: 85, width: 7, height: 17).fill()
        }
        bitmap.size = size
        let image = NSImage(size: size); image.addRepresentation(bitmap); return image
    }

}

final class AppearancePreviewButton: NSButton {
    override var isFlipped: Bool { false }
    override var intrinsicContentSize: NSSize { NSSize(width: 150, height: 136) }
    private var tracking: NSTrackingArea?
    private var hovering = false
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let next = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(next); tracking = next
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 2, dy: 2) }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 12, yRadius: 12).fill() }
    override func draw(_ dirtyRect: NSRect) {
        let selected = state == .on
        let card = bounds.insetBy(dx: 3, dy: 3)
        let shape = NSBezierPath(roundedRect: card, xRadius: 12, yRadius: 12)
        (hovering ? NSColor.controlBackgroundColor : NSColor.controlBackgroundColor.withAlphaComponent(0.65)).setFill(); shape.fill()
        let picture = NSRect(x: card.minX+5, y: card.minY+34, width: card.width-10, height: card.height-39)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: picture, xRadius: 8, yRadius: 8).addClip()
        if let image, image.size.width > 0, image.size.height > 0 {
            let scale = min(picture.width/image.size.width,picture.height/image.size.height)
            let size = NSSize(width:image.size.width*scale,height:image.size.height*scale)
            let destination = NSRect(x:picture.midX-size.width/2,y:picture.midY-size.height/2,width:size.width,height:size.height)
            image.draw(in:destination,from:.zero,operation:.sourceOver,fraction:1,respectFlipped:true,hints:[.interpolation:NSImageInterpolation.high])
        }
        NSGraphicsContext.restoreGraphicsState()
        let titleRect = NSRect(x: card.minX+12, y: card.minY+9, width: card.width-42, height: 17)
        (title as NSString).draw(in: titleRect, withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor])
        if selected {
            NSColor.controlAccentColor.setFill()
            let check = NSRect(x: card.maxX-28, y: card.minY+9, width: 16, height: 16)
            NSBezierPath(ovalIn: check).fill()
            let tick = NSBezierPath(); tick.move(to: NSPoint(x: check.minX+4, y: check.minY+8)); tick.line(to: NSPoint(x: check.minX+7, y: check.minY+5)); tick.line(to: NSPoint(x: check.minX+12, y: check.minY+11)); tick.lineWidth = 1.7; tick.lineCapStyle = .round; tick.lineJoinStyle = .round; NSColor.white.setStroke(); tick.stroke()
        }
        (selected ? NSColor.controlAccentColor : NSColor.separatorColor.withAlphaComponent(hovering ? 0.8 : 0.45)).setStroke()
        shape.lineWidth = selected ? 2 : 0.75; shape.stroke()
    }
}

final class DirectionWheel: NSSlider {
    static func wrap(_ angle: Double) -> Double { let value = angle.truncatingRemainder(dividingBy:360); return value < 0 ? value+360 : value }
    func rotate(by degrees: Double) {
        doubleValue = Self.wrap(doubleValue+degrees)
        if let action { _ = sendAction(action,to:target) }
    }
    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.scrollingDeltaX
        rotate(by:Double(delta)*(event.hasPreciseScrollingDeltas ? 1 : 5))
    }
    override func keyDown(with event: NSEvent) {
        let step: Double = event.modifierFlags.contains(.shift) ? 15 : 1
        switch event.keyCode { case 123,125: rotate(by:-step); case 124,126: rotate(by:step); default: super.keyDown(with:event) }
    }
}

final class PaintControls: NSStackView {
    var changed: ((Configuration.Paint) -> Void)?
    private var paint = Configuration.Paint()
    let type = NSPopUpButton()
    let firstWell = NSColorWell()
    let secondWell = NSColorWell()
    private let extraWells = (0..<4).map { _ in NSColorWell() }
    private var wells: [NSColorWell] { [firstWell, secondWell] + extraWells }
    private var count = 2
    private let colourRow = NSStackView()
    private let add = NSButton(title: "+",target:nil,action:nil)
    private let remove = NSButton(title: "−",target:nil,action:nil)
    let angle = DirectionWheel(value:90,minValue:0,maxValue:360,target:nil,action:nil)
    let angleRow = NSStackView()
    let angleValue = NSTextField(labelWithString:"90°")
    override init(frame: NSRect) { super.init(frame:frame) }
    convenience init(title: String) {
        self.init(frame:.zero); orientation = .vertical; alignment = .leading; spacing = 8
        func row(_ text: String) -> NSStackView {
            let label = NSTextField(labelWithString:text), controls = NSStackView()
            let line = NSStackView(views:[label,NSView(),controls]); line.spacing = 16; line.alignment = .centerY
            controls.spacing = 8; controls.alignment = .centerY; controls.widthAnchor.constraint(equalToConstant:300).isActive = true
            line.heightAnchor.constraint(greaterThanOrEqualToConstant:30).isActive = true
            addArrangedSubview(line); line.widthAnchor.constraint(equalTo:widthAnchor).isActive = true; return controls
        }
        let header = row(title); type.addItems(withTitles:[localized("Single colour"),localized("Gradient")]); type.target = self; type.action = #selector(edited(_:)); header.addArrangedSubview(type)
        header.addArrangedSubview(NSView()); header.addArrangedSubview(NSButton(title:localized("Reset colours"),target:self,action:#selector(inherit(_:))))
        let colours = row(localized("Colours")); colourRow.orientation = .horizontal; colourRow.spacing = 6; colourRow.setContentHuggingPriority(.required,for:.horizontal); colours.addArrangedSubview(colourRow)
        for (i,well) in wells.enumerated() {
            if #available(macOS 14.0,*) { well.supportsAlpha = false }
            well.widthAnchor.constraint(equalToConstant:32).isActive = true; well.target = self; well.action = #selector(edited(_:)); well.setAccessibilityLabel("\(title) colour \(i+1)"); colourRow.addArrangedSubview(well)
        }
        for button in [add,remove] { button.target = self; button.action = #selector(changeCount(_:)); button.widthAnchor.constraint(equalToConstant:24).isActive = true; colours.addArrangedSubview(button) }
        add.toolTip = localized("Add gradient colour (up to six)"); remove.toolTip = localized("Remove last gradient colour (at least two)"); colours.addArrangedSubview(NSView())
        let direction = row(localized("Direction")); angleRow.orientation = .horizontal; angleRow.spacing = 10; direction.addArrangedSubview(angleRow)
        angle.sliderType = .circular; angle.isContinuous = true; angle.widthAnchor.constraint(equalToConstant:48).isActive = true; angle.heightAnchor.constraint(equalToConstant:48).isActive = true
        angle.toolTip = localized("Turn or scroll to change direction; wraps at 360°.")
        angle.target = self; angle.action = #selector(edited(_:)); angle.setAccessibilityLabel(localized("{0} gradient direction", values: ["\(title)"]))
        angleRow.addArrangedSubview(angle); angleRow.addArrangedSubview(angleValue); angleValue.widthAnchor.constraint(equalToConstant:45).isActive = true; angleRow.addArrangedSubview(NSView())
    }
    required init?(coder: NSCoder) { fatalError() }
    func update(_ value: Configuration.Paint, fallback: NSColor, second: NSColor) {
        paint = value; type.selectItem(at:value.type == "linear" ? 1 : 0)
        count = max(2,value.colors.count)
        for (i,well) in wells.enumerated() { well.color = i < value.colors.count ? NSColor.hex(value.colors[i]) : i == 0 ? fallback : second; well.isHidden = i > 0 && (value.type == "solid" || i >= count) }
        add.isHidden = value.type == "solid"; remove.isHidden = value.type == "solid"; add.isEnabled = count < 6; remove.isEnabled = count > 2
        angleRow.superview?.superview?.isHidden = value.type != "linear"; angle.doubleValue = value.angle; angleValue.stringValue = "\(Int(value.angle.rounded()) % 360)°"
    }
    @objc func edited(_ sender: Any?) {
        func hex(_ color: NSColor) -> String { let c = color.usingColorSpace(.sRGB)!; return String(format:"%02X%02X%02X",Int((c.redComponent*255).rounded()),Int((c.greenComponent*255).rounded()),Int((c.blueComponent*255).rounded())) }
        paint.type = type.indexOfSelectedItem == 1 ? "linear" : "solid"
        paint.colors = wells.prefix(count).map { hex($0.color) }
        if (sender as AnyObject?) === angle { paint.angle = DirectionWheel.wrap(angle.doubleValue) }
        changed?(paint)
    }
    @objc func changeCount(_ sender: NSButton) {
        if sender === add && count < 6 { wells[count].color = wells[count-1].color; count += 1 }
        else if sender === remove && count > 2 { count -= 1 }
        edited(sender)
    }
    @objc func inherit(_ sender: Any?) { changed?(Configuration.Paint()) }
}

final class AppearanceDocumentView: NSView { override var isFlipped: Bool { true } }

/// Controls for the single animated colour field.
final class AnimatedBackgroundControls: NSStackView {
    var changed: (([String], [Double], Double, Double) -> Void)?
    var reset: (() -> Void)?
    let strength = NSSlider(value: 0.22, minValue: 0, maxValue: 1, target: nil, action: nil)
    let speed = NSSlider(value: 0.5, minValue: 0.05, maxValue: 3, target: nil, action: nil)
    let strengthValue = NSTextField(labelWithString: "22%")
    let speedValue = NSTextField(labelWithString: "0.5×")
    let colourRow = NSStackView()
    let addColour = NSButton(title: "+", target: nil, action: nil)
    let removeColour = NSButton(title: "−", target: nil, action: nil)
    private(set) var wells: [NSColorWell] = []
    private var colorCount = 3
    private var pending: DispatchWorkItem?
    private var mode = "flow"
    override init(frame: NSRect) {
        super.init(frame: frame); orientation = .vertical; alignment = .leading; spacing = 12
        func row(_ title: String) -> NSStackView {
            let controls = NSStackView(); controls.spacing = 8; controls.alignment = .centerY
            let label = NSTextField(labelWithString:title)
            let line = NSStackView(views:[label,NSView(),controls]); line.spacing = 16; line.alignment = .centerY
            controls.widthAnchor.constraint(equalToConstant:300).isActive = true
            line.heightAnchor.constraint(greaterThanOrEqualToConstant:30).isActive = true
            addArrangedSubview(line); line.widthAnchor.constraint(equalTo:widthAnchor).isActive = true; return controls
        }
        let colours = row(localized("Colours")); colourRow.orientation = .horizontal; colourRow.spacing = 6; colourRow.setContentHuggingPriority(.required, for: .horizontal); colours.addArrangedSubview(colourRow)
        for index in 0..<6 {
            let well = NSColorWell()
            if #available(macOS 14.0, *) { well.supportsAlpha = true }
            well.widthAnchor.constraint(equalToConstant: 32).isActive = true; well.target = self; well.action = #selector(edited(_:))
            well.isContinuous = true
            well.setAccessibilityLabel(localized("Animation colour {0}", values: ["\(index+1)"])); colourRow.addArrangedSubview(well); wells.append(well)
        }
        for button in [addColour, removeColour] { button.target = self; button.action = #selector(changeColourCount(_:)); colours.addArrangedSubview(button); button.widthAnchor.constraint(equalToConstant: 24).isActive = true }
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal); colours.addArrangedSubview(spacer)
        addColour.toolTip = localized("Add a colour (up to six)"); addColour.setAccessibilityLabel(localized("Add animation colour"))
        removeColour.toolTip = localized("Remove the last colour (at least two)"); removeColour.setAccessibilityLabel(localized("Remove last animation colour"))
        for (title, slider, value) in [(localized("Strength"), strength, strengthValue), (localized("Speed"), speed, speedValue)] {
            let line = row(title); slider.target = self; slider.action = #selector(edited(_:)); slider.isContinuous = true
            slider.setAccessibilityLabel(localized("Background {0}", values: ["\(title.lowercased())"]))
            line.addArrangedSubview(slider); line.addArrangedSubview(value)
            value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular); value.alignment = .right
            value.widthAnchor.constraint(equalToConstant: 50).isActive = true
        }
        addArrangedSubview(NSButton(title: localized("Reset to Defaults"), target: self, action: #selector(resetDefaults(_:))))
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { pending?.cancel() }
    func update(_ background: Configuration.Background) {
        mode = background.style
        let colors = background.resolvedColors; colorCount = colors.count
        for index in wells.indices { wells[index].isHidden = index >= colorCount; if index < colorCount { wells[index].color = NSColor.hex(colors[index]).withAlphaComponent(CGFloat(background.resolvedOpacities[index])) } }
        strength.doubleValue = background.intensity; speed.doubleValue = background.speed; updateValues()
        addColour.isEnabled = colorCount < 6; removeColour.isEnabled = colorCount > 2
    }
    private func updateValues() {
        strengthValue.stringValue = "\(Int((strength.doubleValue*100).rounded()))%"
        speedValue.stringValue = String(format: "%.2g×", speed.doubleValue)
    }
    @objc func edited(_ sender: Any?) {
        updateValues(); pending?.cancel()
        let colours = wells.prefix(colorCount).map { well -> String in
            let c = well.color.usingColorSpace(.sRGB)!
            return String(format: "%02X%02X%02X", Int((c.redComponent*255).rounded()), Int((c.greenComponent*255).rounded()), Int((c.blueComponent*255).rounded()))
        }
        let opacities = wells.prefix(colorCount).map { Double($0.color.alphaComponent) }
        let strength = strength.doubleValue, speed = speed.doubleValue, mode = mode
        let next = DispatchWorkItem { [weak self] in guard let self, self.mode == mode else { return }; self.changed?(colours, opacities, strength, speed) }
        pending = next; DispatchQueue.main.asyncAfter(deadline: .now()+0.06, execute: next)
    }
    @objc func changeColourCount(_ sender: NSButton) {
        if sender === addColour && colorCount < 6 { wells[colorCount].color = wells[colorCount-1].color; colorCount += 1 }
        else if sender === removeColour && colorCount > 2 { colorCount -= 1 }
        for i in wells.indices { wells[i].isHidden = i >= colorCount }
        addColour.isEnabled = colorCount < 6; removeColour.isEnabled = colorCount > 2; edited(sender)
    }
    @objc func resetDefaults(_ sender: Any?) { pending?.cancel(); reset?() }
}

/// A read-only miniature terminal, using the same renderer and glyph grid as real sessions.
final class TerminalPreviewView: FlowBackgroundView {
    let terminalPane = Pane(config: Configuration(), start: false)
    let chrome = NSView()
    private let shellTitle = NSTextField(labelWithString: "")
    let infoBar = NSView()
    private var infoPlacement: NSLayoutConstraint!
    private var infoHeight: NSLayoutConstraint!
    private var terminalTopInset: NSLayoutConstraint!
    private var terminalBottomInset: NSLayoutConstraint!
    private let glyphImage = NSImageView()
    private var glyphsDirty = true
    private var glyphSize = NSSize.zero
    override init(frame: NSRect) {
        super.init(frame: frame)
        chrome.wantsLayer = true
        for child in [chrome, infoBar, terminalPane] { child.translatesAutoresizingMaskIntoConstraints = false; addSubview(child) }
        terminalTopInset = terminalPane.topAnchor.constraint(equalTo:chrome.bottomAnchor)
        terminalBottomInset = terminalPane.bottomAnchor.constraint(equalTo:bottomAnchor)
        infoHeight = infoBar.heightAnchor.constraint(equalToConstant:28)
        infoPlacement = infoBar.bottomAnchor.constraint(equalTo:bottomAnchor)
        NSLayoutConstraint.activate([
            chrome.leadingAnchor.constraint(equalTo: leadingAnchor), chrome.trailingAnchor.constraint(equalTo: trailingAnchor), chrome.topAnchor.constraint(equalTo: topAnchor), chrome.heightAnchor.constraint(equalToConstant: 28),
            terminalPane.leadingAnchor.constraint(equalTo: leadingAnchor), terminalPane.trailingAnchor.constraint(equalTo: trailingAnchor), terminalTopInset, terminalBottomInset,
            infoBar.leadingAnchor.constraint(equalTo:leadingAnchor),infoBar.trailingAnchor.constraint(equalTo:trailingAnchor),infoHeight,infoPlacement
        ])
        for (index, kind) in [NSWindow.ButtonType.closeButton,.miniaturizeButton,.zoomButton].enumerated() {
            guard let light = NSWindow.standardWindowButton(kind,for:[.titled,.closable,.miniaturizable,.resizable]) else { continue }
            light.translatesAutoresizingMaskIntoConstraints = false; chrome.addSubview(light)
            NSLayoutConstraint.activate([light.widthAnchor.constraint(equalToConstant:14),light.heightAnchor.constraint(equalToConstant:16),light.leadingAnchor.constraint(equalTo:chrome.leadingAnchor,constant:8+CGFloat(index)*23),light.topAnchor.constraint(equalTo:chrome.topAnchor,constant:8)])
        }
        shellTitle.font = .systemFont(ofSize:10); shellTitle.translatesAutoresizingMaskIntoConstraints = false; infoBar.addSubview(shellTitle)
        NSLayoutConstraint.activate([shellTitle.trailingAnchor.constraint(equalTo:infoBar.trailingAnchor,constant:-12),shellTitle.centerYAnchor.constraint(equalTo:infoBar.centerYAnchor)])
        terminalPane.terminal.readOnly = true
        terminalPane.terminal.caretViewTracksFocus = false
        // A transparent snapshot uses the real terminal renderer while avoiding a
        // second live terminal layer competing with the animated preview surface.
        terminalPane.terminal.isHidden = true
        terminalPane.onTypefaceFrame = { [weak self] in
            self?.glyphsDirty = true
            self?.needsLayout = true
        }
        glyphImage.imageScaling = .scaleAxesIndependently; glyphImage.translatesAutoresizingMaskIntoConstraints = false; addSubview(glyphImage)
        NSLayoutConstraint.activate([glyphImage.leadingAnchor.constraint(equalTo:terminalPane.terminal.leadingAnchor),glyphImage.trailingAnchor.constraint(equalTo:terminalPane.terminal.trailingAnchor),glyphImage.topAnchor.constraint(equalTo:terminalPane.terminal.topAnchor),glyphImage.bottomAnchor.constraint(equalTo:terminalPane.terminal.bottomAnchor)])
        setAccessibilityLabel(localized("Terminal preview"))
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout(); terminalPane.layoutSubtreeIfNeeded()
        renderGlyphs()
    }
    private func renderGlyphs() {
        let terminal = terminalPane.terminal, size = terminal.bounds.size
        guard size.width > 0,size.height > 0,glyphsDirty || size != glyphSize else { return }
        glyphsDirty = false; glyphSize = size
        let scale = window?.backingScaleFactor ?? 2
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:Int(size.width*scale),pixelsHigh:Int(size.height*scale),bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),let context = NSGraphicsContext(bitmapImageRep:bitmap) else { return }
        memset(bitmap.bitmapData!,0,bitmap.bytesPerRow*bitmap.pixelsHigh)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        context.cgContext.scaleBy(x:scale,y:scale); terminal.draw(terminal.bounds)
        NSGraphicsContext.restoreGraphicsState()
        if let image = bitmap.cgImage { glyphImage.image = NSImage(cgImage:image,size:size) }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func apply(_ configuration: Configuration) {
        var config = configuration; config.scrollback = 0; config.advanced.logDirectory = ""
        super.apply(config); terminalPane.apply(config)
        appearance = NSAppearance(named:config.selectedTheme.light ? .aqua : .darkAqua)
        chrome.layer?.backgroundColor = NSColor.clear.cgColor
        shellTitle.textColor = config.colors.1.withAlphaComponent(0.6)
        let hasInfo = config.window.showStatusBar
        let atTop = config.window.chromePosition == "titlebar"
        infoPlacement.isActive = false
        infoPlacement = atTop ? infoBar.topAnchor.constraint(equalTo:chrome.bottomAnchor) : infoBar.bottomAnchor.constraint(equalTo:bottomAnchor)
        infoPlacement.isActive = true; infoHeight.constant = hasInfo ? 28 : 0; infoBar.isHidden = !hasInfo
        terminalTopInset.constant = hasInfo && atTop ? 28 : 0
        terminalBottomInset.constant = hasInfo && !atTop ? -28 : 0
        shellTitle.stringValue = "moth:~   ·   \(terminalPane.terminal.getTerminal().cols) × \(terminalPane.terminal.getTerminal().rows)"
        let rgb = config.colors.2.usingColorSpace(.sRGB)!
        let prompt = "\u{1b}[38;2;\(Int(rgb.redComponent*255));\(Int(rgb.greenComponent*255));\(Int(rgb.blueComponent*255))m$\u{1b}[0m"
        terminalPane.terminal.getTerminal().resetFromHost()
        let normal = (0..<8).map { "\u{1b}[\(30+$0)m██ \u{1b}[0m" }.joined()
        let bright = (0..<8).map { "\u{1b}[\(90+$0)m██ \u{1b}[0m" }.joined()
        let styles = "\u{1b}[1mBold\u{1b}[0m  \u{1b}[3mItalic\u{1b}[0m  \u{1b}[1;3mBoth\u{1b}[0m  \u{1b}[2mFaint\u{1b}[0m  \u{1b}[2;3mFaint italic\u{1b}[0m"
        terminalPane.terminal.feed(text:"\(prompt) echo \"Hello, Moth.\"\r\nHello, Moth.\r\n->  !=  ===  0O  1lI\r\n\(styles)\r\n\(normal)\r\n\(bright)")
        glyphsDirty = true; needsLayout = true; renderGlyphs()
    }
}

/// Native OSC 777 notifications. Permission is requested only after the user opts in.
final class TerminalNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = TerminalNotifications()
    weak var application: App?
    private var lastDelivery: [UUID:TimeInterval] = [:]
    func deliver(title: String,body: String,pane: UUID,application: App) {
        guard !CommandLine.arguments.contains("--self-test") else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - (lastDelivery[pane] ?? -.infinity) >= 1 else { return }
        lastDelivery = lastDelivery.filter { now - $0.value < 60 }; lastDelivery[pane] = now
        self.application = application
        let center = UNUserNotificationCenter.current(); center.delegate = self
        let content = UNMutableNotificationContent()
        content.title = String(title.prefix(256)); content.body = String(body.prefix(4096))
        content.userInfo = ["pane":pane.uuidString]
        center.requestAuthorization(options:[.alert,.sound]) { allowed,_ in
            guard allowed else { return }
            center.add(UNNotificationRequest(identifier:pane.uuidString,content:content,trigger:nil))
        }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,didReceive response: UNNotificationResponse,withCompletionHandler completion: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["pane"] as? String
        DispatchQueue.main.async { [weak self] in
            defer { completion() }
            guard let app = self?.application, let id, let paneID = UUID(uuidString:id) else { return }
            self?.focus(paneID, in:app)
        }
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

/// Carbon hot keys work across applications without an Accessibility permission.
final class DropDownController {
    unowned let application: App
    private var hotkey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var configured: String?
    private(set) var hotkeyRegistered = false
    private(set) var controller: TerminalWindowController?
    private var previousApplication: NSRunningApplication?
    private var generation = 0
    private var shown = false
    init(application: App) { self.application = application }
    deinit { if let hotkey { UnregisterEventHotKey(hotkey) }; if let handler { RemoveEventHandler(handler) } }
    static let keyCodes: [String:UInt32] = ["`":50,"a":0,"s":1,"d":2,"f":3,"h":4,"g":5,"z":6,"x":7,"c":8,"v":9,"b":11,"q":12,"w":13,"e":14,"r":15,"y":16,"t":17,"1":18,"2":19,"3":20,"4":21,"6":22,"5":23,"=":24,"9":25,"7":26,"-":27,"8":28,"0":29,"]":30,"o":31,"u":32,"[":33,"i":34,"p":35,"l":37,"j":38,"'":39,"k":40,";":41,"\\":42,",":43,"/":44,"n":45,"m":46,".":47," ":49,"\r":36]
    func configure(_ config: Configuration.DropDown) {
        let value = config.enabled ? config.shortcut : nil
        guard configured != value else { return }
        configured = value; hotkeyRegistered = false
        if let hotkey { UnregisterEventHotKey(hotkey); self.hotkey = nil }
        guard config.enabled else { hide(); return }
        guard let (key,flags) = Configuration.shortcut(config.shortcut), let code = Self.keyCodes[key] else { application.showError(Configuration.invalid(localized("Choose a letter, number, punctuation, Space or Return for the drop-down shortcut."))); return }
        if handler == nil {
            var type = EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _,_,pointer in
                guard let pointer else { return OSStatus(eventNotHandledErr) }
                let owner = Unmanaged<DropDownController>.fromOpaque(pointer).takeUnretainedValue()
                owner.toggle(); return noErr
            },1,&type,Unmanaged.passUnretained(self).toOpaque(),&handler)
        }
        var modifiers = UInt32(cmdKey)
        if flags.contains(.control) { modifiers |= UInt32(controlKey) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey) }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        let result = RegisterEventHotKey(code,modifiers,EventHotKeyID(signature:0x4d4f5448,id:1),GetApplicationEventTarget(),0,&hotkey)
        hotkeyRegistered = result == noErr
        if result != noErr { application.showError(Configuration.invalid(localized("The drop-down shortcut is unavailable. Choose another shortcut in Settings."))) }
    }
    func toggle() {
        if controller?.window?.isVisible != true { shown = false }
        if shown { hide(); return }
        if controller == nil || !application.windows.contains(where:{$0 === controller}) {
            let created = TerminalWindowController(application:application)
            application.windows.append(created); controller = created
        }
        guard let controller,let window = controller.window else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApplication = NSWorkspace.shared.frontmostApplication }
        let screen = NSScreen.screens.first(where:{ NSMouseInRect(NSEvent.mouseLocation,$0.frame,false) }) ?? NSScreen.main
        guard let screen else { return }
        let visible = screen.visibleFrame
        let target = NSRect(x:visible.minX,y:visible.maxY-visible.height*application.config.dropDown.height,width:visible.width,height:visible.height*application.config.dropDown.height)
        window.level = .floating; window.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        generation += 1; shown = true
        controller.workspaces.flatMap(\.panes).forEach { $0.terminal.invalidateRendererVisibility() }
        window.setFrame(target.offsetBy(dx:0,dy:target.height),display:false)
        controller.presentAndFocus()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            window.animator().setFrame(target,display:true)
        }
    }
    func hide() {
        guard shown,let controller,let window = controller.window else { return }
        controller.workspaces.flatMap(\.panes).forEach { $0.terminal.invalidateRendererVisibility() }
        shown = false; generation += 1; let token = generation
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            window.animator().setFrame(window.frame.offsetBy(dx:0,dy:window.frame.height),display:true)
        } completionHandler: { [weak self,weak window] in
            guard let self,self.generation == token else { return }
            window?.orderOut(nil)
            self.previousApplication?.activate(options:[]); self.previousApplication = nil
        }
    }
}
