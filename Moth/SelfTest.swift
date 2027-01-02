// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit
import AVFoundation
import WebKit
import SwiftTerm
import CoreText
import TOMLKit
import Darwin
import Metal
import UserNotifications

// In-process integration checks exercise the exact app binary and vendored core.
// Run Moth.app/Contents/MacOS/Moth --self-test. Results are written to the supplied path.
enum SelfTest {
    private static func glyphSequenceChecks(_ app: App, into checks: inout [String:Bool]) {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); app.glyphInspector.close() }
        let kana = "\u{30AB}\u{3099}"
        // Both orderings are multi-scalar keys and compare equal as Characters.
        let ordered = "a\u{323}\u{301}", reversed = "a\u{301}\u{323}"
        for (order, samples) in [["ガ",kana,ordered,reversed], [kana,"ガ",reversed,ordered]].enumerated() {
            let pane = Pane(config:Configuration(),start:false)
            let view = pane.terminal
            for sample in samples {
                for scalar in sample.unicodeScalars { view.feed(text:String(scalar)) }
            }
            for (i,column) in [1,3,5,6].enumerated() {
                let key = "glyphSequence\(order)_\(column)"
                view.feed(text:"\u{1b}[\(column)G")
                guard let cell = view.inspectCell() else { checks[key] = false; continue }
                checks[key] = cell.character.utf8.elementsEqual(samples[i].utf8)
                if column == 3 {
                    view.feed(text:"\u{1b}[4G")
                    checks["glyphWideSequence\(order)"] = view.inspectCell()?.character.utf8.elementsEqual(samples[i].utf8) == true
                }
                if samples[i].utf8.elementsEqual(kana.utf8) {
                    checks["glyphDakutenOutline"] = ScalarPreview(scalar:"\u{3099}",fonts:cell.glyphs.map(\.font)).outline != nil
                    app.glyphInspector.inspect(cell,features:[:])
                    let json = try? JSONSerialization.jsonObject(with:Data(app.glyphInspector.json.utf8)) as? [String:Any]
                    let forms = json?["normalization"] as? [String:[String:Any]]
                    checks["glyphOriginalJSON"] = (json?["grapheme"] as? String)?.utf8.elementsEqual(kana.utf8) == true
                        && json?["utf8"] as? String == "E3 82 AB E3 82 99"
                        && (forms?["nfc"]?["text"] as? String)?.utf8.elementsEqual("ガ".utf8) == true
                        && (forms?["nfd"]?["text"] as? String)?.utf8.elementsEqual(kana.utf8) == true
                }
            }
        }
        let angstrom = GlyphForms("\u{212B}")
        checks["glyphThirdRepresentation"] = !angstrom.isStored(angstrom.nfc) && !angstrom.isStored(angstrom.nfd)
        for (i,text) in [GlyphForms(kana).nfc,GlyphForms("ガ").nfd,angstrom.stored].enumerated() {
            GlyphForms.copy(text,to:board)
            checks["glyphCopy\(i)"] = board.string(forType:.string)?.utf8.elementsEqual(["ガ",kana,"\u{212B}"][i].utf8) == true
        }
        if let root = app.glyphInspector.window?.contentView, let path = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] {
            root.layoutSubtreeIfNeeded()
            if let bitmap = root.bitmapImageRepForCachingDisplay(in:root.bounds) {
                root.cacheDisplay(in:root.bounds,to:bitmap)
                try? bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:path).deletingLastPathComponent().appendingPathComponent("GlyphKana.png"))
            }
        }
    }

    private static func previewCrashReport(_ app: App) {
        guard Bundle.main.bundleIdentifier?.hasPrefix("dev.getmoth.Moth.validation.") == true,
              ProcessInfo.processInfo.environment["MOTH_CONFIG_PATH"] != nil else { exit(2) }
        let root = Configuration.url.deletingLastPathComponent()
        let fixture = """
        {"bundleID":"dev.getmoth.Moth","app_version":"Preview","build_version":"1","os_version":"Simulated crash"}
        {"incident":"\(UUID().uuidString)","cpuType":"ARM-64","exception":{"type":"EXC_CRASH","signal":"SIGABRT"},
         "threads":[{"triggered":true,"frames":[{"imageIndex":0,"imageOffset":4096,"symbol":"exampleCrash()"},{"imageIndex":0,"imageOffset":8192,"symbol":"main"}]}],
         "usedImages":[{"name":"Moth","uuid":"\(UUID().uuidString)","arch":"arm64"}]}
        """
        do {
            try fixture.write(to: root.appendingPathComponent("Moth-preview.ips"), atomically: true, encoding: .utf8)
        } catch {
            fputs("Could not create preview report: \(error)\n", stderr)
            exit(2)
        }
        app.crashReporter = CrashReporter(directory: root, stateURL: root.appendingPathComponent("crash-reports.json"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            app.crashReporter.check(automatically: true)
        }
        if CommandLine.arguments.contains("--check-crash-preview") {
            var reviewed = false
            let deadline = Date().addingTimeInterval(12)
            let poll = Timer(timeInterval: 0.2, repeats: true) { timer in
                if Date() > deadline {
                    print("Crash preview timed out", reviewed, NSApp.modalWindow?.title ?? "no modal window")
                    exit(1)
                }
                guard let root = NSApp.modalWindow?.contentView else { return }
                func descendants(_ view: NSView) -> [NSView] {
                    [view] + view.subviews.flatMap(descendants)
                }
                let views = descendants(root)
                let buttons = views.compactMap { $0 as? NSButton }
                if !reviewed, let button = buttons.first(where: { $0.title == "Review Report…" }) {
                    reviewed = true
                    button.performClick(nil)
                } else if reviewed, let window = NSApp.modalWindow as? CrashReviewPanel {
                    print("Review panel opened", buttons.map(\.title))
                    timer.invalidate()
                    let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
                    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                        root.window?.appearance = NSAppearance(named: appearance)
                        root.layoutSubtreeIfNeeded()
                        guard let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { exit(1) }
                        root.cacheDisplay(in: root.bounds, to: bitmap)
                        let file = output.deletingLastPathComponent().appendingPathComponent(appearance.rawValue + ".png")
                        try? bitmap.representation(using: .png, properties: [:])?.write(to: file)
                    }
                    let editor = window.editor
                    let original = window.reportText
                    window.comments.string = "   "
                    let blank = window.reportText == original
                    window.comments.string = "While resizing"
                    window.setContentSize(window.contentMinSize)
                    root.layoutSubtreeIfNeeded()
                    editor.insertText("Test edit", replacementRange: NSRange(location: 0, length: 0))
                    let checks = ["automaticPrompt": true, "reviewSample": original.contains("exampleCrash()"),
                                  "commentsFirst": window.reportText == "While resizing\n\n" + editor.string,
                                  "emptyComments": blank,
                                  "editable": editor.string.hasPrefix("Test edit"),
                                  "actionsFit": ["Cancel", "Save Report…", "Prepare Email…"].allSatisfy { title in
                                      buttons.contains { $0.title == title && root.bounds.contains($0.convert($0.bounds, to: root)) }
                                  }]
                    window.cancelOperation(nil)
                    try? JSONSerialization.data(withJSONObject: checks).write(to: output)
                    app.windows.forEach { $0.stop() }
                    exit(0)
                }
            }
            RunLoop.main.add(poll, forMode: .common)
        }
    }

    private static func checkLocalizedLayout(_ panel: AppearancePanel, checks: inout [String:Bool]) {
        func snapshot(_ view: NSView, _ name: String, area: NSRect? = nil) {
            guard CommandLine.arguments.contains("--capture-layout"),
                  let path = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] else { return }
            view.window?.displayIfNeeded()
            let bounds = area ?? view.bounds
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
            view.cacheDisplay(in: bounds, to: bitmap)
            let url = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(name + ".png")
            try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
        }

        panel.window?.contentView?.layoutSubtreeIfNeeded()
        let nav = panel.navigation
        checks["sidebarLabelsFit"] = (0..<nav.numberOfRows).allSatisfy { row in
            nav.scrollRowToVisible(row)
            nav.layoutSubtreeIfNeeded()
            guard let cell = nav.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
                  let label = cell.textField else { return false }
            cell.layoutSubtreeIfNeeded()
            return label.frame.width >= label.intrinsicContentSize.width
        }
        if let root = panel.window?.contentView, nav.numberOfRows > 12 {
            nav.scrollRowToVisible(12)
            snapshot(root, "Sidebar", area: root.convert(nav.rect(ofRow: 10).union(nav.rect(ofRow: 12)), from: nav))
        }

        let fixture = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 110),
                               styleMask: [.titled], backing: .buffered, defer: false)
        defer { fixture.orderOut(nil) }
        let host = fixture.contentView!
        fixture.orderFront(nil)
        let bar = FindBar(frame: .zero)
        bar.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                                     bar.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                                     bar.topAnchor.constraint(equalTo: host.topAnchor)])
        bar.resultText = "2 / 12"
        for width in [720, 420, 520, 560, 720] {
            fixture.setContentSize(NSSize(width: width, height: 110))
            host.layoutSubtreeIfNeeded()
            let controls = bar.subviews
            let fits = controls.allSatisfy { view in
                bar.bounds.contains(view.frame) && !controls.contains { $0 !== view && $0.frame.intersects(view.frame) }
            }
            let key = "findLayout.\(width)"
            checks[key] = (checks[key] ?? true) && fits && bar.frame.height == bar.intrinsicContentSize.height &&
                bar.field.frame.width >= 120 && bar.count.frame.width >= bar.count.intrinsicContentSize.width &&
                bar.matchCase.frame.width >= bar.matchCase.intrinsicContentSize.width &&
                bar.regex.frame.width >= bar.regex.intrinsicContentSize.width
            snapshot(bar, "Find-\(width)")
        }
        bar.removeFromSuperview()
        let history = CommandHistory([Recording.Command(index: 0, start: 1200, elapsed: 320, status: 0),
                                      Recording.Command(index: 1, start: 2540, elapsed: 115, status: 1)])
        fixture.setContentSize(NSSize(width: 530, height: 90))
        history.scroll.frame = host.bounds
        host.addSubview(history.scroll)
        host.layoutSubtreeIfNeeded()
        checks["historyHeadingsFit"] = history.table.tableColumns.allSatisfy { $0.width >= $0.headerCell.cellSize.width + 12 }
        snapshot(host, "History")
    }

    private static func settingsSearchChecks(_ app: App) {
        var checks: [String:Bool] = [:]
        let original = try? Data(contentsOf:Configuration.url)
        app.config.advanced.environment["TEST_SEARCH"] = "privateSearchSentinel"
        let panel = AppearancePanel(application:app)
        app.appearancePanel = panel
        panel.showWindow(nil)
        panel.window?.makeKeyAndOrderFront(nil)
        panel.window?.setContentSize(NSSize(width:960,height:710))
        let search = panel.search
        func query(_ value: String) -> [String] {
            search.field.stringValue = value
            search.update()
            return search.matches.map(\.id)
        }
        func capture(_ name: String) {
            guard let root = panel.window?.contentView else { return }
            root.layoutSubtreeIfNeeded()
            guard let bitmap = root.bitmapImageRepForCachingDisplay(in:root.bounds) else { return }
            root.cacheDisplay(in:root.bounds,to:bitmap)
            let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
            try? bitmap.representation(using:.png,properties:[:])?.write(to:output.deletingLastPathComponent().appendingPathComponent(name+".png"))
        }
        if let index = CommandLine.arguments.firstIndex(of:"--check-language"),
           CommandLine.arguments.indices.contains(index+1) {
            let language = CommandLine.arguments[index+1]
            if let window = panel.window {
                if let screen = window.screen ?? NSScreen.main {
                    checks["settingsFitScreen"] = window.minSize.width <= screen.visibleFrame.width
                } else {
                    checks["settingsFitScreen"] = false
                }
                window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: true)
            }
            checkLocalizedLayout(panel, checks: &checks)
            if CommandLine.arguments.contains("--capture-layout") {
                let originalTab = panel.tabs.selectedTabViewItem
                for (index, tab) in panel.tabs.tabViewItems.enumerated() {
                    panel.tabs.selectTabViewItem(tab)
                    capture("Settings-\(index)")
                }
                if let originalTab { panel.tabs.selectTabViewItem(originalTab) }
            }
            checks["preferredLanguage"] = Bundle.main.preferredLocalizations.first == language
            if language == "ar" {
                checks["arabicLayout"] = panel.navigation.userInterfaceLayoutDirection == .rightToLeft
                let mixed = "مشروع /tmp/project-01"
                let prompt = localized("Delete {0}?", values: [mixed])
                checks["arabicMixedText"] = prompt.contains(mixed) && !prompt.contains("{0}") &&
                    prompt.unicodeScalars.contains { (0x0621...0x064A).contains($0.value) }
            }
            checks["translatedMenu"] = NSApp.mainMenu?.items.contains { $0.title == localized("File") } == true
            checks["settingsTitle"] = panel.window?.title == localized("Settings")
            checks["translatedSearch"] = query(localized("Colours")).first == "section.Colours"
            let prefix = language == "en-GB" ? "/" : "/" + language.lowercased() + "/"
            checks["manualLanguage"] = mothWebsite("docs/").path == prefix + "docs"
            checks["releaseNotesLanguage"] = MothReleaseNotes.historyURL.path == prefix + "docs/changelog"
            let name = "Project {1} $3"
            checks["preserveUserText"] = localized("Delete {0}?",values:[name]).contains(name)
            checks["configurationFallback"] = localized("missing.setting.identifier") == "missing.setting.identifier"
            checks["translatedSettingsControl"] = (panel.fields["window.showStatusBar"] as? NSButton)?.title == localized("Show status bar")
            let programs = "vim, ssh, project-{0}"
            let warning = localized("Running programs: {0}. Their sessions will end.", values: [programs])
            checks["programWarning"] = warning.contains(programs) && warning != programs &&
                (language != "th" || warning.contains(programs + " "))
            checks["tabNumber"] = String(format:localized("Tab %d"),3).contains("3")
            let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
            try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
            panel.close()
            app.windows.forEach { $0.stop() }
            exit(checks.values.allSatisfy { $0 } ? 0 : 1)
        }
        let savedCursor = app.config.cursor
        panel.tabs.selectTabViewItem(withIdentifier:"Cursor")
        for shape in ["block","bar","underline","block"] {
            app.config.cursor.shape = shape
            panel.refresh()
            let block = shape == "block"
            checks["cursorControls."+shape] = (panel.fields["cursor.cornerRadius"] as? NSTextField)?.isEnabled == block &&
                panel.numericSteppers["cursor.cornerRadius"]?.isEnabled == block &&
                (panel.fields["cursor.thickness"] as? NSTextField)?.isEnabled == !block &&
                panel.numericSteppers["cursor.thickness"]?.isEnabled == !block
            capture("Cursor-"+shape)
        }
        app.config.cursor = savedCursor
        panel.tabs.selectTabViewItem(withIdentifier:"Theme")
        panel.refresh()
        app.find(nil)
        checks["findFocusesSettings"] = search.field.currentEditor() != nil
        checks["allSections"] = Set(search.destinations().filter { !$0.id.hasPrefix("section.") }.map(\.section)) == Set(panel.pages.keys)
        checks["noValuesIndexed"] = query("privateSearchSentinel").isEmpty
        checks["spellingVariants"] = query("cursor color") == query("cursor colour") && !search.matches.isEmpty
        checks["typo"] = query("ligatueres").contains("typography.ligatures")
        checks["reorderedWords"] = query("height line").first == "typography.lineHeight"
        checks["exactKey"] = query("advanced.gpuAcceleration").first == "advanced.gpuAcceleration"
        checks["findCustomShaders"] = query("custom shader").contains("advanced.gpuAcceleration")
        checks["findDesktopNotifications"] = query("osc 777").first == "bell.desktopNotifications"
        checks["alias"] = query("transparency").first == "window.opacity"
        checks["option"] = query("blink").first == "cursor.animation"
        checks["shortcut"] = query("split right").first == "keybindings.splitRight"
        checks["font"] = query("Wumpus").first == "bundledFonts"
        checks["noMatches"] = query("zzzzqx").isEmpty
        search.open(0)
        checks["noMatchLeavesSelection"] = panel.tabs.selectedTabViewItem?.identifier as? String == "Theme"
        panel.window?.appearance = NSAppearance(named:.aqua)
        _ = query("window")
        checks["sectionRanking"] = search.matches.prefix(7).allSatisfy { $0.section == "Window" } && search.matches.count >= 7
        capture("Light")
        let text = NSTextView()
        _ = search.control(search.field,textView:text,doCommandBy:#selector(NSResponder.moveDown(_:)))
        checks["downSelectsSecond"] = search.table.selectedRow == 1
        _ = search.control(search.field,textView:text,doCommandBy:#selector(NSResponder.cancelOperation(_:)))
        checks["escapeClears"] = search.matches.isEmpty && search.field.stringValue.isEmpty
        panel.window?.appearance = NSAppearance(named:.darkAqua)
        _ = query("cursor")
        capture("Dark")
        _ = query("tab bar")
        if let row = search.matches.firstIndex(where:{ $0.id == "window.showTabBar" }) { search.open(row) }
        checks["revealsFrame"] = panel.tabs.selectedTabViewItem?.identifier as? String == "Window" && panel.windowSections.selectedSegment == 2
        capture("Revealed")
        checks["hiddenPrerequisite"] = query("picture sizing").first == "background.imageScale" && search.matches.first?.target == "background.imagePath"
        _ = query("glass style")
        _ = search.control(search.field,textView:text,doCommandBy:#selector(NSResponder.insertNewline(_:)))
        checks["returnRevealsGlass"] = panel.windowSections.selectedSegment == 1
        _ = query("remote clipboard")
        search.open(0)
        if let target = panel.fields["advanced.allowRemoteClipboard"],let scroll = panel.scrollViews["Advanced"] {
            checks["scrollsToSetting"] = panel.tabs.selectedTabViewItem?.identifier as? String == "Advanced" && scroll.contentView.bounds.contains(target.convert(target.bounds,to:scroll.contentView))
        }
        app.config.fontName = "WumpusMonoProVF"
        panel.refresh()
        checks["newAxesIndexed"] = query("wght").first == "axis.wght"
        app.config.fontName = Configuration.defaultFontName
        panel.refresh()
        checks["staleAxesRemoved"] = !search.matches.contains { $0.id == "axis.wght" }
        search.dismiss()
        panel.tabs.selectTabViewItem(withIdentifier:"Colours")
        if let choice = panel.fields["palette.simulation"] as? NSPopUpButton {
            choice.selectItem(at:2)
            _ = choice.sendAction(choice.action,to:choice.target)
            panel.fields["ansiColors"]?.scrollToVisible(NSRect(x:0,y:0,width:10,height:10))
        }
        capture("Palette")
        panel.tabs.selectTabViewItem(withIdentifier:"Font")
        capture("Font")
        let previousProfiles = app.profiles
        var vf = Configuration()
        vf.fontName = "WumpusMonoProVF"
        let key = vf.fontName+"/wght"
        vf.typography.variations[key] = 300
        let light = TerminalProfile(name:"Light",configuration:vf)
        vf.typography.variations[key] = 700
        vf.typography.morphProfiles = true
        let heavy = TerminalProfile(name:"Heavy",configuration:vf)
        app.profiles = [light,heavy]
        func weight(_ view:TerminalView) -> Double? {
            FontTypography.axes(view.font).first(where:{$0.tag == "wght"})?.current
        }
        panel.selectProfile(light.id)
        let preview = panel.livePreview.terminalPane.terminal
        checks["lightPreview"] = weight(preview) == 300
        panel.selectProfile(heavy.id)
        RunLoop.current.run(until:Date().addingTimeInterval(0.4))
        checks["heavyPreview"] = weight(preview) == 700 && (panel.fields["axis.wght"] as? NSSlider)?.doubleValue == 700
        panel.selectProfile(light.id)
        checks["returnPreview"] = weight(preview) == 300
        panel.selectProfile(nil)
        app.profiles = previousProfiles
        panel.refresh()
        // Find routes by key window. Re-establish that precondition after
        // changing appearances and rendering offscreen during app launch.
        panel.window?.makeKeyAndOrderFront(nil)
        checks["settingsKeyForFind"] = NSApp.keyWindow === panel.window
        app.find(nil)
        if let editor = search.field.currentEditor() as? NSTextView {
            editor.insertText("scrollback",replacementRange:editor.selectedRange())
            checks["typingSearchesImmediately"] = search.matches.first?.id == "scrollback"
            let enter = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:panel.window!.windowNumber,context:nil,characters:"\r",charactersIgnoringModifiers:"\r",isARepeat:false,keyCode:36)!
            panel.window?.sendEvent(enter)
            checks["nativeReturnOpensResult"] = panel.tabs.selectedTabViewItem?.identifier as? String == "Shell"
        } else { checks["nativeSearchEditor"] = false }
        checks["searchNeverSavedSettings"] = original != nil && original == (try? Data(contentsOf:Configuration.url))
        panel.close()
        let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        app.windows.forEach { $0.stop() }
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    private static func profileRecording() throws {
        let view = TerminalView(frame:NSRect(x:0,y:0,width:800,height:480))
        let terminal = view.getTerminal()
        terminal.resize(cols:100,rows:30)
        let ticks = (0..<1000).map { "\r\u{1b}[32mProgress \($0)\u{1b}[0m" }
        for text in ticks.prefix(50) { view.feed(text:text) }
        func now() -> Double { ProcessInfo.processInfo.systemUptime*1000 }
        let t0 = now()
        for text in ticks { view.feed(text:text) }
        let t1 = now()
        let film = Recording(), reader = ScreenCapture()
        try film.capture(view,using:reader,ms:0)
        let t2 = now()
        for (i,text) in ticks.enumerated() {
            view.feed(text:text)
            try film.capture(view,using:reader,ms:i+1)
        }
        let elapsed = now()-t2
        var seeks: [Double] = []
        var rows = 0
        for i in 0..<1000 {
            let start = now()
            rows += film.frame(film.index(at:i*137%1000))?.lines.count ?? 0
            seeks.append(now()-start)
        }
        guard rows == 30_000 else { throw ScreenHistoryError.invalid }
        print(String(format:"1000 batches in ms, feed %.3f, feed with capture %.3f, grid seek p95 %.4f, %d bytes",t1-t0,elapsed,seeks.sorted()[949],film.bytes))
    }
    private static func stressHistory() throws {
        let terminal = TerminalView(frame:NSRect(x:0,y:0,width:1024,height:600))
        terminal.getTerminal().resize(cols:132,rows:40)
        let recording = Recording(captureState:true), reader = ScreenCapture()
        func now() -> Double { ProcessInfo.processInfo.systemUptime*1000 }
        let start = now()
        try recording.capture(terminal,using:reader,ms:0)
        for n in 1...6000 {
            if n % 100 == 0 { terminal.feed(text:"\r\n") }
            terminal.feed(text:"\r\u{1b}[36mTask \(n) 界 ▓▓▓▓▓▓\u{1b}[0m")
            try recording.capture(terminal,using:reader,ms:n*20)
        }
        let captured = now()
        let data = try recording.encoded()
        let encoded = now()
        let reopened = try Recording(data:data)
        let decoded = now()
        var samples:[Double] = []
        for i in 0..<2000 {
            let index = (i*1399)%recording.events.count
            let begin = now()
            let frame = reopened.frame(reopened.index(at:recording.events[index].ms))
            samples.append(now()-begin)
            guard frame == recording.frame(index) else { throw ScreenHistoryError.invalid }
        }
        print(String(format:"132x40, 6000 updates, %.2f ms capture, %.2f ms encode, %.2f ms decode, %.4f ms seek p95, %d bytes",captured-start,encoded-captured,decoded-encoded,samples.sorted()[1899],data.count))
    }
    private static func recordingChecks(_ app:App) {
        let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
        var checks: [String:Bool] = [:]
        do {
            let source = TerminalView(frame:NSRect(x:0,y:0,width:480,height:260))
            let terminal = source.getTerminal()
            terminal.resize(cols:32,rows:8)
            source.feed(text:"Initial state")
            let film = Recording(), reader = ScreenCapture()
            var expected: [Recording.Frame] = []
            func snap() throws {
                let (grid,lines) = try ScreenCapture().read(source)
                try film.capture(source,using:reader,ms:expected.count*10,force:true)
                expected.append(Recording.Frame(geometry:grid,lines:lines))
            }
            try snap()
            var failed = false
            terminal.screenChanged = { do { try snap() } catch { failed = true } }
            defer { terminal.screenChanged = nil }
            source.feed(text:"\r\n\u{1b}[3")
            source.feed(text:"1mred\u{1b}[0m ")
            let bytes = Array("界".utf8)
            source.feed(byteArray:bytes.prefix(1))
            source.feed(byteArray:bytes.dropFirst())
            source.feed(text:"e\u{301}")
            source.feed(text:"\u{1b}[?1049h\u{1b}[2J\u{1b}[HAlternate screen")
            checks["alternateScreen"] = expected.last?.geometry.alternate == true
            terminal.resize(cols:40,rows:10)
            source.feed(text:"\u{1b}[?25l\u{1b}[3;4Hnew position")
            checks["resizedHiddenCursor"] = expected.last?.geometry.columns == 40 && expected.last?.geometry.hidden == true
            source.feed(text:"\u{1b}[?25h\u{1b}[?1049l")
            for i in 0..<245 { source.feed(text:"\rProgress \(i)") }
            checks["hook"] = !failed && expected.count >= 255
            checks["liveSeparation"] = film.frame(0) == expected[0] && film.frame(0) != expected.last
            let raw = try film.encoded()
            let loaded = try Recording(data:raw)
            checks["allFramesBackwards"] = expected.indices.reversed().allSatisfy { loaded.frame($0) == expected[$0] }
            checks["boundedSeek"] = loaded.events.indices.allSatisfy { $0-loaded.events[$0].checkpoint < 120 && loaded.index(at:$0*10+5) == $0 }
            checks["rowDeltas"] = loaded.events.last?.changes.count == 1
            let part = try Recording(data:film.encoded(from:4,through:130))
            checks["trim"] = part.frame(0) == expected[4] && part.frame(126) == expected[130] && part.duration == 1260
            let url = output.deletingLastPathComponent().appendingPathComponent(UUID().uuidString+".mothrec")
            defer { try? FileManager.default.removeItem(at:url) }
            try film.save(url,from:0,through:film.events.count-1)
            let file = try Recording(url:url)
            let mode = try FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions] as? Int
            checks["privateFile"] = mode == 0o600 && file.frame(1) == expected[1]
            for (name,index) in [("version",7),("time",8),("grid",13),("flags",20),("row",23),("length",28),("width",29)] {
                var bad = raw
                bad[index] = 255
                checks["reject_"+name] = (try? Recording(data:bad)) == nil
            }
            checks["truncated"] = (try? Recording(data:raw.dropLast())) == nil
            checks["durationLimit"] = (try? film.capture(source,using:reader,ms:Recording.durationLimit+1)) == nil
            let surface = ScreenPlayback(font:source.font)
            let bitmap = makeBitmap(for:source)
            let context = NSGraphicsContext(bitmapImageRep:bitmap)!.cgContext
            for i in [0,6,7,9,5] {
                let frame = loaded.frame(i)!
                try surface.draw(frame.geometry,lines:frame.lines,in:context,bounds:CGRect(x:0,y:0,width:bitmap.pixelsWide,height:bitmap.pixelsHigh))
            }
            let reference = Data(bytes:bitmap.bitmapData!,count:bitmap.bytesPerRow*bitmap.pixelsHigh)
            context.textMatrix = CGAffineTransform(scaleX:1,y:-1)
            context.textPosition = CGPoint(x:240,y:0)
            let repeatFrame = loaded.frame(5)!
            try surface.draw(repeatFrame.geometry,lines:repeatFrame.lines,in:context,bounds:CGRect(x:0,y:0,width:bitmap.pixelsWide,height:bitmap.pixelsHigh))
            checks["independentTextMatrix"] = reference == Data(bytes:bitmap.bitmapData!,count:bitmap.bytesPerRow*bitmap.pixelsHigh)
            let pane = Pane(config:Configuration(),start:false)
            let shell = pane.terminal
            shell.getTerminal().resize(cols:72,rows:20)
            shell.feed(text:"$ printf 'Hello, Moth.'\r\nHello, Moth.\r\n\u{1b}[32m❯\u{1b}[0m ")
            let history = app.timeTravel
            checks["lazyHistory"] = !history.prepared && history.window == nil
            app.application(NSApp, open: [url])
            checks["openRecordingDocument"] = history.window?.isVisible == true && history.index == 0 &&
                history.film.frame(1) == expected[1] && !history.recording && history.trace == nil
            history.close()
            try history.begin(shell)
            shell.feed(text:"first change")
            history.review()
            shell.feed(text:"\r\nsecond change")
            checks["historyWhileRecording"] = history.index == 0 && history.film.events.count == 3 && history.recording
            history.step(1)
            checks["stepForward"] = history.index == 1
            if let root = history.window?.contentView {
                root.layoutSubtreeIfNeeded()
                if let bitmap = root.bitmapImageRepForCachingDisplay(in:root.bounds) {
                    root.cacheDisplay(in:root.bounds,to:bitmap)
                    try bitmap.representation(using:.png,properties:[:])?.write(to:output.deletingLastPathComponent().appendingPathComponent("History.png"))
                }
            }
            history.useMark(NSMenuItem())
            shell.feed(text:"\u{1b}]133;A\u{7}$ \u{1b}]133;B\u{7}false")
            shell.feed(text:"\u{1b}]133;C\u{7}")
            shell.feed(text:"\u{1b}]133;D;17\u{7}")
            shell.feed(text:"\u{1b}]7;file:///example-directory\u{7}")
            checks["shellBoundaries"] = history.destination(1) == 4 && history.destination(2) == 5 && history.destination(4) == 3 && history.destination(5) == 6
            let jump = NSMenuItem()
            jump.tag = 2
            history.useMark(jump)
            checks["failureJump"] = history.index == 5 && history.destination(-1) == 4 && history.destination(-3) == 1
            let marked = try history.film.encoded()
            let reopened = try Recording(data:marked)
            let commands = reopened.commands()
            let chart = CommandHistory(commands)
            let activity = chart.activity(duration:reopened.duration)
            checks["commandActivity"] = activity.fittingSize.width >= 530 && activity.fittingSize.height > 300
            checks["commandSummary"] = commands.count == 1 && commands.first?.index == 4 && commands.first?.status == 17 && commands.first?.elapsed == reopened.events[5].ms-reopened.events[4].ms
            checks["markerFormat"] = raw[7] == 1 && marked[7] == 4 && reopened.events[5].marks.status == 17 && reopened.bytes == marked.count
            checks["noDirectoryPayload"] = marked.range(of:Data("example-directory".utf8)) == nil
            checks["stateRoundTrip"] = reopened.events.map(\.registers) == history.film.events.map(\.registers) && reopened.events.first?.registers.count == 13
            let cropped = try Recording(data:reopened.encoded(from:1,through:5))
            checks["trimMarks"] = cropped.marked == [0,2,3,4] && cropped.events[0].marks.bookmark && cropped.events[4].marks.failed
            try cropped.toggleBookmark(0)
            checks["removeBookmark"] = cropped.marked == [2,3,4]
            var badMarks = try reopened.encoded(from:1)
            badMarks[23] = 32
            checks["invalidMarker"] = (try? Recording(data:badMarks)) == nil
            history.step(-history.index)
            history.returnToLive()
            checks["returnToLive"] = history.index == 0 && history.window?.isVisible == false && history.recording
            history.stop()
            let frozenCount = history.film.events.count
            shell.feed(text:"after recording")
            checks["stopped"] = !history.recording && history.film.events.count == frozenCount && shell.getTerminal().screenChanged == nil && shell.getTerminal().historyBoundary == nil
            history.close()
            checks["ordinaryNoTrace"] = history.trace == nil && shell.diagnosticOutput == nil
            let probe = TerminalView(frame:source.frame).getTerminal()
            probe.feed(text:"\u{1b}[2;9r\u{1b}[4;3H\u{1b}7\u{1b}[?1049h\u{1b}[?2004h\u{1b}[3")
            guard let csi = probe.historyCheckpoint() else { throw ScreenHistoryError.invalid }
            let copy = csi()
            copy.feed(text:"1mA")
            probe.feed(text:"1mA")
            checks["resumeCSI"] = copy.historyRegisters == probe.historyRegisters && copy.currentAttribute == probe.currentAttribute
            copy.feed(text:"\u{1b}[?1049l\u{1b}8")
            probe.feed(text:"\u{1b}[?1049l\u{1b}8")
            checks["resumeBuffers"] = copy.historyRegisters == probe.historyRegisters && !copy.isCurrentBufferAlternate
            probe.feed(text:"\u{1b}[HX")
            probe.feed(byteArray:[0xcc])
            guard let unicode = probe.historyCheckpoint() else { throw ScreenHistoryError.invalid }
            let combined = unicode()
            combined.feed(byteArray:[0x81])
            checks["resumeCombining"] = combined.getCharacter(col:0,row:0) == "X\u{301}" && unicode().getCharacter(col:0,row:0) == "X"
            probe.feed(byteArray:[0x81])
            probe.feed(text:"\u{1b}]4;1;rgb:ff/")
            let palette = probe.historyCheckpoint()?()
            palette?.feed(text:"00/00\u{7}Y")
            checks["resumeOSC"] = palette?.getCharacter(col:1,row:0) == "Y" && palette?.historyRegisters[1] != probe.historyRegisters[1]
            probe.feed(text:"00/00\u{7}\u{1b}Pq#1!3~")
            let deferred = probe.historyCheckpoint() == nil
            probe.feed(text:"\u{1b}\\")
            checks["deferredDCS"] = deferred && probe.historyCheckpoint() != nil
            let diagnostic = Pane(config:Configuration(),start:false)
            let host = diagnostic.terminal
            try history.begin(host,diagnostic:true)
            let secret = Data("\u{1b}]7;file:///hidden-payload\u{7}".utf8)
            host.dataReceived(slice:Array(secret)[...])
            host.dataReceived(slice:[0xe7,0x95][...])
            host.dataReceived(slice:[0x8c][...])
            host.getTerminal().resize(cols:65,rows:18)
            history.stop()
            guard let outputTrace = history.trace else { throw ScreenHistoryError.invalid }
            let native = try history.film.encoded()
            let diagnosticData = try outputTrace.archive(history.film)
            let (visual,openedTrace) = try OutputTrace.open(diagnosticData)
            checks["tracePrivacy"] = native.range(of:Data("hidden-payload".utf8)) == nil && openedTrace.packets[1] == secret
            checks["tracePassive"] = openedTrace.resume(at:3,film:visual) == nil && visual.events.count == openedTrace.packets.count
            checks["traceReplay"] = outputTrace.resume(at:3,film:history.film)?.getCharacter(col:0,row:0) == "界" && outputTrace.resume(at:4,film:history.film)?.cols == 65
            checks["traceBounds"] = (try? OutputTrace.open(diagnosticData.dropLast())) == nil && (try? OutputTrace.open(diagnosticData+Data([0]))) == nil
            checks["traceStopped"] = host.diagnosticOutput == nil && host.getTerminal().historyInput == nil
            history.close()
            let privacy = TerminalView(frame:source.frame)
            privacy.feed(text:"\u{1b}[8mZ\u{1b}[0m")
            let concealed = try ScreenCapture().read(privacy).1
            privacy.feed(text:"\r\u{1b}[8m \u{1b}[0m")
            checks["concealedTextOmitted"] = try ScreenCapture().read(privacy).1 == concealed
            let trace = app.protocolInspector
            trace.attach(shell)
            func incoming(_ text:String) { trace.receive(Array(text.utf8)[...],outgoing:false) }
            incoming("plain secret\u{1b}[38;2;")
            trace.receive(Array("\u{1b}[2;4R".utf8)[...],outgoing:true)
            incoming("5;6;7m\u{1b}]133;A\u{7}\u{1b}P"+String(repeating:"x",count:400)+"\u{1b}")
            incoming("\\")
            checks["traceSplit"] = trace.entries.count == 4 && trace.entries[0].contains("OUT") && trace.entries[0].contains("Cursor report") && trace.entries[1].contains("SGR") && trace.entries[2].contains("Shell integration") && trace.entries[3].contains("…")
            checks["traceNoPlainText"] = !trace.entries.joined().contains("plain secret")
            trace.toggle()
            incoming("\u{1b}[1A")
            checks["tracePaused"] = trace.entries.count == 4
            trace.toggle()
            incoming(String(repeating:"\u{1b}[2J",count:1100))
            checks["traceBound"] = (900...1000).contains(trace.entries.count)
            trace.close()
            checks["traceDetached"] = shell.inspector == nil && trace.entries.isEmpty
            let stateView = TerminalView(frame:NSRect(x:0,y:0,width:480,height:260))
            let stateFilm = Recording(captureState:true), stateReader = ScreenCapture()
            try stateFilm.capture(stateView,using:stateReader,ms:0)
            stateView.feed(text:"\u{1b}[2;5r\u{1b}[?2004h\u{1b}[3;4H\u{1b}7\u{1b}[38;")
            try stateFilm.capture(stateView,using:stateReader,ms:100)
            stateView.feed(text:"5;100m")
            try stateFilm.capture(stateView,using:stateReader,ms:15500)
            let savedState = try Recording(data:stateFilm.encoded())
            let r = savedState.events[1].registers
            checks["modeCapture"] = r[0] & 128 != 0 && r[3] == 1 && r[4] == 4 && r[7] == 3 && r[8] == 2
            checks["partialParserState"] = r[1] != 0 && savedState.events.last?.registers[1] == 0
            checks["timedCheckpoint"] = savedState.events.last?.checkpoint == 2
            try profileRecording()
            try stressHistory()
            checks["longHistory"] = true
            checks["isolatedDrawing"] = film.events.count == expected.count && film.frame(expected.count-1) == expected.last
            try bitmap.representation(using:.png,properties:[:])?.write(to:output.deletingLastPathComponent().appendingPathComponent("Replay.png"))
        } catch { checks["recording"] = false; print(error.localizedDescription) }
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    static func artworkChecks() {
        let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
        let folder = output.deletingLastPathComponent()
        var checks: [String:Bool] = [:]
        do {
            var config = Configuration()
            config.fontName = "WumpusMonoProVF"
            config.typography.variations["WumpusMonoProVF/wght"] = 544
            var base = Configuration()
            base.typography.variations["Other/wght"] = 412
            base.advanced.environment["DEMO"] = "unchanged"
            let saved = try JSONEncoder().encode(TypePreset(config))
            let imported = try JSONDecoder().decode(TypePreset.self,from:saved)
            let applied = try imported.applying(to:base)
            checks["typePreset"] = applied.typography.variations["WumpusMonoProVF/wght"] == 544 && applied.typography.variations["Other/wght"] == 412 && applied.advanced.environment == base.advanced.environment
            checks["onlyType"] = try JSONSerialization.jsonObject(with:saved) as? [String:Any] != nil && !String(decoding:saved,as:UTF8.self).contains("environment")
            var bad = imported
            bad.typography.characterSpacing = -40
            checks["presetValidation"] = (try? bad.applying(to:base)) == nil
            let pane = Pane(config:config,start:false)
            let t = pane.terminal
            t.getTerminal().resize(cols:46,rows:6)
            t.feed(text:"$ printf 'Hello, Moth.'\r\n\u{1b}[32mHello, Moth.\u{1b}[0m  ┌──┐  你好  😀\r\n\u{1b}[1;4;38;2;190;30;110mProof\u{1b}[0m · e\u{301} · 012345 · ->  ⠋⠙⠹")
            let screen = try t.artwork(selectionOnly:false)
            checks["emptySelectionRejected"] = (try? t.artwork(selectionOnly:true)) == nil
            if let match = t.getTerminal().find("Proof").matches.first,t.revealSearchMatch(match) {
                let region = try t.artwork(selectionOnly:true)
                checks["partialSelection"] = region.rows.count == 1 && region.rows[0].glyphs.count == 5 && abs(region.size.width-screen.size.width*5/46) < 0.01
            } else { checks["partialSelection"] = false }
            let before = t.getSelection()
            config.typography.variations["WumpusMonoProVF/wght"] = 600
            t.font = FontTypography.font(config)
            checks["variationPreservesSelection"] = before == "Proof" && t.getSelection() == before
            t.selectAll()
            let selected = try t.artwork(selectionOnly:true)
            checks["selectionCaptured"] = !selected.rows.isEmpty && selected.rows.first?.glyphs.isEmpty == false
            let drawing = PrintArtwork.terminal(screen,padding:24,chrome:true)
            checks["paddingAndChrome"] = drawing.size.width == screen.size.width+48 && drawing.size.height == screen.size.height+80
            let svg = try drawing.data("svg"),pdf = try drawing.data("pdf"),png = try drawing.data("png",scale:3)
            let xml = String(decoding:svg,as:UTF8.self)
            checks["vectorSVG"] = XMLParser(data:svg).parse() && xml.contains("<path") && xml.contains("#BE1E6E") && !xml.contains("<script")
            checks["vectorPDF"] = CGPDFDocument(CGDataProvider(data:pdf as CFData)!)?.numberOfPages == 1
            checks["pngScale"] = NSBitmapImageRep(data:png)?.pixelsWide == Int(ceil(3*drawing.size.width))
            for (ext,data) in [("png",png),("pdf",pdf),("svg",svg)] { try data.write(to:folder.appendingPathComponent("Terminal."+ext)) }
            let sheet = PrintArtwork.proof(t.font)
            let proof = try sheet.data("png",scale:1)
            try proof.write(to:folder.appendingPathComponent("Proof.png"))
            checks["proofSheet"] = sheet.size.height > 1200 && sheet.layers.count > 800
        } catch { checks["artwork"] = false; print(error.localizedDescription) }
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
    static func effectChecks() {
        let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
        var checks: [String:Bool] = [:]
        let pane = Pane(config:Configuration(),start:false)
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:480,height:240),styleMask:[.titled],backing:.buffered,defer:false)
        window.contentView = pane
        window.makeKeyAndOrderFront(nil)
        pane.layoutSubtreeIfNeeded()
        let t = pane.terminal
        t.usesGPU = true
        t.feed(text:"\u{1b}[32mMoth\u{1b}[0m   1234567890\r\nHello, Metal.  ──┬──\r\n\u{1b}[1;31mBright red\u{1b}[0m")
        func frame(_ name:String) -> Data? {
            guard let image = t.gpuFrameImage(offscreen:true) else { return nil }
            let data = NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])
            try? data?.write(to:output.deletingLastPathComponent().appendingPathComponent(name+".png"))
            return image.dataProvider?.data as Data?
        }
        func measure(_ label:String) {
            for _ in 0..<5 { _ = t.renderGPUFrame(waitForCompletion:true,offscreen:true) }
            var times: [Double] = []
            for _ in 0..<60 {
                let start = CACurrentMediaTime()
                if t.renderGPUFrame(waitForCompletion:true,offscreen:true) { times.append(1000*(CACurrentMediaTime()-start)) }
            }
            if times.count == 60 { print(label,String(format:"%.4f ms median offscreen",times.sorted()[30])) }
        }
        var light = Configuration()
        light.fontName = "WumpusMonoProVF"
        light.advanced.gpuAcceleration = true
        let weightKey = light.fontName+"/wght"
        light.typography.variations[weightKey] = 300
        var heavy = light
        heavy.typography.variations[weightKey] = 700
        heavy.typography.morphProfiles = true
        pane.apply(light)
        let thin = frame("Light")
        pane.apply(heavy)
        let thick = frame("Heavy")
        checks["profileWeightPixels"] = thin != nil && thick != nil && thin != thick
        pane.apply(light)
        var painted:[Double] = []
        pane.onTypefaceFrame = {
            if let weight = FontTypography.axes(t.font).first(where:{$0.tag == "wght"})?.current {
                painted.append(weight)
            }
        }
        pane.prepareProfileTransition(from:light,to:heavy)
        pane.apply(heavy)
        RunLoop.current.run(until:Date().addingTimeInterval(0.35))
        checks["animatedWeightSettles"] = painted.last == 700 && frame("Settled") == thick
        checks["profileTransitionFrames"] = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || painted.contains { $0 > 300 && $0 < 700 }
        pane.prepareProfileTransition(from:heavy,to:light)
        pane.apply(light)
        pane.prepareProfileTransition(from:light,to:heavy)
        pane.apply(heavy)
        pane.apply(light)
        RunLoop.current.run(until:Date().addingTimeInterval(0.25))
        checks["interruptedWeightSettles"] = painted.last == 300 && frame("Returned") == thin
        pane.onTypefaceFrame = nil
        pane.apply(Configuration())
        t.usesGPU = true
        let initial = frame("Normal")
        measure("Normal")
        pane.toggleHUD()
        pane.toggleMap()
        pane.layoutSubtreeIfNeeded()
        t.feed(text:"\r\n\u{1b}]133;A\u{7}$ \u{1b}]133;B\u{7}false\u{1b}]133;C\u{7}\r\n\u{1b}]133;D;1\u{7}")
        let _ = t.renderGPUFrame(waitForCompletion:true,offscreen:true)
        t.hud?.sample()
        checks["gpuMetrics"] = t.glyphHitRate != nil && t.hud?.summary.contains(localized("Glyph hits")) == true
        if let root = window.contentView,let rep = root.bitmapImageRepForCachingDisplay(in:root.bounds) {
            root.cacheDisplay(in:root.bounds,to:rep)
            try? rep.representation(using:.png,properties:[:])?.write(to:output.deletingLastPathComponent().appendingPathComponent("Overlays.png"))
        }
        pane.toggleMap()
        pane.toggleHUD()
        pane.layoutSubtreeIfNeeded()
        t.feed(text:"\u{1b}[3;1H\u{1b}[1;31mBright red\u{1b}[0m")
        checks["metalAvailable"] = initial != nil
        let passthrough = try? TerminalEffect(name:"Reference",body:"return color;",usesHistory:false)
        for effect in TerminalEffect.Preset.allCases {
            do {
                t.terminalEffect = try TerminalEffect(effect)
                // Test visibility against a transparent pane, where multiplying
                // empty pixels by a tint leaves the underlying background intact.
                if let shader = t.terminalEffect, [.grain,.lines,.bloom,.fringe].contains(effect) {
                    let surface = try RecordedEffect(effect:shader,width:64,height:32)
                    var pixels = [UInt8](repeating:0,count:64*32*4)
                    for y in 0..<32 {
                        for x in 28..<36 {
                            for c in 0..<4 { pixels[(y*64+x)*4+c] = 255 }
                        }
                    }
                    try pixels.withUnsafeMutableBytes {
                        try surface.process($0.baseAddress!,stride:256,seconds:0,strength:0.8,cursor:.zero)
                    }
                    switch effect {
                    case .grain,.lines:
                        let shaded = (0..<32*20).filter { pixels[(($0/20)*64+$0%20)*4+3] >= 12 }
                        checks["paneCoverage."+effect.rawValue] = shaded.count > 100
                    case .bloom:
                        checks["visibleHalo"] = pixels[25*4+3] > 15
                    case .fringe:
                        checks["visibleFringe"] = pixels[26*4+2] > 100 && pixels[37*4] > 100
                    default: break
                    }
                }
                if effect == .crt { measure("Soft CRT") }
                let first = frame(effect.rawValue)
                if effect == .phosphor {
                    // The first output after a pause should still leave a trail.
                    Thread.sleep(forTimeInterval:0.5)
                    t.feed(text:"\r\u{1b}[2K")
                    let after = frame("Persistence")
                    RunLoop.current.run(until:Date().addingTimeInterval(0.9))
                    let settled = frame("SettledPersistence")
                    t.terminalEffect = passthrough
                    let clean = frame("NoPersistence")
                    let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    checks[effect.rawValue] = first != nil && after != nil && (reduced ? clean == after : clean != after) && clean != first
                    checks["persistenceClears"] = settled != nil && clean == settled
                    t.feed(text:"\u{1b}[1;31mBright red\u{1b}[0m")
                } else {
                    t.terminalEffect = passthrough
                    checks[effect.rawValue] = first != nil && first != frame("Clean")
                }
            } catch { checks[effect.rawValue] = false; print(error.localizedDescription) }
        }
        t.terminalEffect = passthrough
        let before = frame("Before")
        do {
            let editor = ShaderEditor(effect:nil)
            editor.present(on:window) { _ in }
            RunLoop.current.run(until:Date().addingTimeInterval(0.35))
            defer { editor.cancelEditing() }
            let root = editor.panel.contentView!
            root.layoutSubtreeIfNeeded()
            let button = editor.examplesButton
            checks["exampleHitArea"] = [0.08,0.5,0.92].allSatisfy { fraction in
                let point = button.convert(NSPoint(x:button.bounds.width*fraction,y:button.bounds.midY),to:root)
                return root.hitTest(point) === button
            }
            func editorImage(_ name:String) {
                root.layoutSubtreeIfNeeded()
                guard let rep = root.bitmapImageRepForCachingDisplay(in:root.bounds) else { return }
                root.cacheDisplay(in:root.bounds,to:rep)
                try? rep.representation(using:.png,properties:[:])?.write(to:output.deletingLastPathComponent().appendingPathComponent(name+".png"))
            }
            editorImage("ShaderEditor")
            let sample = try editor.compile()
            t.terminalEffect = sample
            checks["editorExample"] = frame("Desaturated") != before
            let choices = editor.choices
            choices.update()
            checks["sheetExamplesEnabled"] = window.attachedSheet === editor.panel &&
                choices.numberOfItems == ShaderEditor.examples.count && choices.items.allSatisfy { $0.isEnabled }
            editor.source.string = ""
            for (index,example) in ShaderEditor.examples.enumerated() {
                guard let item = choices.item(at:index),item.isEnabled else {
                    checks["shaderExample."+example.title] = false
                    continue
                }
                choices.performActionForItem(at:index)
                RunLoop.current.run(until:Date().addingTimeInterval(0.1))
                checks["loaded."+example.title] = editor.source.string == example.body
                guard editor.source.string == example.body else { continue }
                t.terminalEffect = try editor.compile()
                let pixels = frame(example.title)
                checks["shaderExample."+example.title] = editor.source.string == example.body && pixels != nil && pixels != before
            }
            t.terminalEffect = sample
            editor.source.string = "return invalidFragment;"
            editor.applyShader()
            editorImage("ShaderError")
            editor.cancelEditing()
            RunLoop.current.run(until:Date().addingTimeInterval(0.35))
            checks["editorRejectsInvalid"] = (try? editor.compile()) == nil && editor.source.string == "return invalidFragment;" && t.terminalEffect === sample
            editor.source.string = "return float4(color.bgr,color.a);"
            t.terminalEffect = try editor.compile()
            checks["editorReopensSource"] = ShaderEditor(effect:t.terminalEffect).source.string == editor.source.string
            let encoded = try JSONEncoder().encode(MetalPreset(t.terminalEffect!,strength:0.5))
            let preset = try JSONDecoder().decode(MetalPreset.self,from:encoded)
            checks["shaderConsent"] = (try? preset.makeEffect(allowSource:false)) == nil
            t.terminalEffect = try preset.makeEffect(allowSource:true)
            checks["shaderSaved"] = preset.strength == 0.5 && t.terminalEffect?.fragmentBody == "return float4(color.bgr,color.a);"
            let builtin = MetalPreset(try TerminalEffect(.bloom),strength:0.8)
            let restored = try builtin.makeEffect(allowSource:false)
            checks["builtinSaved"] = builtin.source == nil && restored.name == "Bloom"
            let custom = frame("Local")
            checks["custom"] = custom != nil && custom != before
            window.setContentSize(NSSize(width:620,height:360))
            pane.layoutSubtreeIfNeeded()
            checks["resize"] = frame("Resized") != nil
            let width = Int(pane.bounds.width*window.backingScaleFactor)
            let height = Int(pane.bounds.height*window.backingScaleFactor)
            t.terminalEffect = try TerminalEffect(name:"Full pane",body:"return float4(1,0,0,1);")
            let red = t.gpuFrameImage(offscreen:true)
            checks["fullPane"] = red?.width == width && red?.height == height && t.layer?.masksToBounds == false
            if let red,let bytes = red.dataProvider?.data as Data? {
                let end = (height-1)*red.bytesPerRow
                checks["shaderCorners"] = [0,(width-1)*4,end,end+(width-1)*4].allSatisfy {
                    $0+3 < bytes.count && bytes[$0+2] == 255 && bytes[$0+3] == 255
                }
            }
            t.getTerminal().resetFromHost()
            t.feed(text:"https://example.org")
            t.terminalEffect = try TerminalEffect(.lines)
            let cleanLink = frame("Link")
            func command(_ pressed:Bool,_ x:CGFloat) {
                let location = t.convert(NSPoint(x:x,y:t.bounds.height-7),to:nil)
                let event = NSEvent.keyEvent(with:.flagsChanged,location:location,modifierFlags:pressed ? [.command] : [],timestamp:0,windowNumber:window.windowNumber,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:55)!
                t.flagsChanged(with:event)
            }
            command(true,400)
            checks["commandKeepsMetal"] = t.wantsUpdateLayer && cleanLink != nil && frame("Command") == cleanLink
            command(true,18)
            let hovered = frame("Hovered")
            checks["metalLinkUnderline"] = !t.hoveredLinkRanges.isEmpty && hovered != nil && hovered != cleanLink
            command(false,18)
            checks["metalLinkRelease"] = t.hoveredLinkRanges.isEmpty && frame("Released") == cleanLink
            t.getTerminal().resetFromHost()
            t.nativeForegroundColor = NSColor(srgbRed:0.12,green:0.10,blue:0.17,alpha:1)
            t.nativeBackgroundColor = NSColor(srgbRed:0.62,green:0.68,blue:0.74,alpha:0)
            t.feed(text:"\u{1b}[7m%CPU\u{1b}[0m    TIME\r\nServer  48.1")
            t.terminalEffect = passthrough
            let dark = frame("DarkInk")
            for example in ShaderEditor.examples where ["Spectrum","Amber Monitor"].contains(example.title) {
                t.terminalEffect = try TerminalEffect(name:"Local shader",body:example.body)
                let tinted = frame("Dark"+example.title)
                // Check both the inverse heading and the ordinary second row.
                if let tinted,let dark,let surface = t.gpuFrameImage(offscreen:true) {
                    let inset = Int((pane.bounds.maxY-t.frame.maxY)*window.backingScaleFactor)
                    let h = Int(t.getOptimalFrameSize().height*window.backingScaleFactor/CGFloat(t.getTerminal().rows))
                    func changed(_ row:Int) -> Bool {
                        let a = (inset+row*h)*surface.bytesPerRow
                        let b = a+h*surface.bytesPerRow
                        return a >= 0 && a < b && b <= min(tinted.count,dark.count) && tinted[a..<b] != dark[a..<b]
                    }
                    checks["darkInk."+example.title] = changed(0) && changed(1)
                } else { checks["darkInk."+example.title] = false }
            }
            for (label,paper,ink) in [("Light",0.94,0.09),("Dark",0.09,0.94)] {
                t.getTerminal().resetFromHost()
                t.nativeForegroundColor = NSColor(srgbRed:ink,green:ink,blue:ink,alpha:1)
                t.nativeBackgroundColor = NSColor(srgbRed:paper,green:paper,blue:paper,alpha:1)
                t.feed(text:"\u{1b}[7m%CPU\u{1b}[0m     TIME\r\nServer   48.1\r\n└─ Files   12\r\n\u{1b}[48;2;21;78;132m            \u{1b}[0m")
                t.terminalEffect = passthrough
                guard let plain = frame(label+"Plain"),let image = t.gpuFrameImage(offscreen:true) else { throw ScreenHistoryError.invalid }
                let inset = Int((pane.bounds.maxY-t.frame.maxY)*window.backingScaleFactor)
                let h = Int(t.getOptimalFrameSize().height*window.backingScaleFactor/CGFloat(t.getTerminal().rows))
                for example in ShaderEditor.examples where ["Spectrum","Amber Monitor","Monochrome"].contains(example.title) {
                    let key = label+example.title
                    t.terminalEffect = try TerminalEffect(name:"Local shader",body:example.body)
                    guard let changed = frame(key),plain.count == changed.count else { throw ScreenHistoryError.invalid }
                    var clean = true
                    var rows = Set<Int>()
                    for y in 0..<image.height {
                        for x in 0..<image.width {
                            let i = y*image.bytesPerRow+x*4
                            let delta = (0..<4).map { abs(Int(plain[i+$0])-Int(changed[i+$0])) }.max() ?? 0
                            if delta <= 1 { continue }
                            if y < inset || y >= inset+3*h || x > image.width/2 { clean = false }
                            if delta > 20 { rows.insert((y-inset)/h) }
                        }
                    }
                    checks["unchangedPaper."+key] = clean
                    if example.title != "Monochrome" { checks["tintedRows."+key] = rows == Set([0,1,2]) }
                }
            }
            t.terminalEffect = nil
            checks["disable"] = frame("Disabled") != nil
        } catch { print(error.localizedDescription); checks["custom"] = false }
        checks["badShaderRejected"] = (try? TerminalEffect(name:"invalid",body:"return not_a_value;")) == nil
        window.orderOut(nil)
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
    @MainActor private static func movieChecks() async {
        let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
        let folder = output.deletingLastPathComponent()
        var checks:[String:Bool] = [:]
        do {
            let view = TerminalView(frame:NSRect(x:0,y:0,width:480,height:260))
            view.getTerminal().resize(cols:36,rows:8)
            let film = Recording(), reader = ScreenCapture()
            func snap(_ ms:Int,_ text:String) throws {
                view.feed(text:text)
                try film.capture(view,using:reader,ms:ms,force:true)
            }
            try snap(0,"Before trim")
            try snap(200,"\u{1b}[2J\u{1b}[HPrivate\r\n\u{1b}[36mMoth\u{1b}[0m   •   Replay\r\n")
            try snap(800,"Preparing…")
            try snap(810,"\r\u{1b}[32mComplete! \u{1b}[0m")
            view.getTerminal().resize(cols:40,rows:10)
            try snap(5400,"\r\nReady")
            let clip = try Recording(data:film.encoded(from:1))
            var options = Movie.Options()
            options.masked = try Movie.mask("1, 6-7")
            checks["maskRanges"] = options.masked == IndexSet([0,5,6])
            checks["invalidMask"] = ["0","1-","3-2","1,,2","251"].allSatisfy { (try? Movie.mask($0)) == nil }
            options.shortenIdle = true
            options.speed = 2
            for format in Movie.Format.allCases {
                options.format = format
                let job = try Movie(clip,font:view.font,options:options)
                let url = folder.appendingPathComponent("Replay."+format.rawValue)
                let frame = try job.frame(0)
                checks["maskBeforeRendering"] = frame.lines[0] != clip.frame(0)?.lines[0] && frame.lines[1] == clip.frame(0)?.lines[1]
                var done = 0.0
                job.progress = { done = $0 }
                try await job.write(to:url)
                checks[format.rawValue+"Progress"] = done == 1 && job.duration == 1555
                let mode = try FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions] as? Int
                checks[format.rawValue+"Permissions"] = mode == 0o600
                switch format {
                case .mothrec:
                    let native = try Recording(url:url)
                    checks["nativeMask"] = native.frame(0) == frame && native.duration == clip.duration
                case .cast,.cast3:
                    let bytes = try Data(contentsOf:url)
                    let decoded = try Asciicast.read(bytes)
                    checks[format.rawValue+"Timing"] = decoded.duration == 1055 && decoded.events.last?.geometry.columns == 40
                    checks[format.rawValue+"Grid"] = try decoded.frame(decoded.events.count-1)?.lines == job.frame(job.frames.count-1).lines
                    checks[format.rawValue+"Privacy"] = !String(decoding:bytes,as:UTF8.self).contains("Private")
                case .svg:
                    let xml = try String(contentsOf:url,encoding:.utf8)
                    checks["validXML"] = XMLParser(data:Data(xml.utf8)).parse()
                    checks["vector"] = xml.contains("<use") && xml.contains("<animate") && xml.contains("<path") && !xml.contains("<script") && !xml.contains("<text")
                    checks["timing"] = job.frames.map(\.ms) == [0,300,305,1055]
                case .gif:
                    let src = CGImageSourceCreateWithURL(url as CFURL,nil)!
                    checks["gifFrames"] = CGImageSourceGetCount(src) == 4 && CGImageSourceCreateImageAtIndex(src,3,nil) != nil
                    checks["gifTiming"] = job.frames.map(\.ms) == [0,300,350,1055]
                case .mp4:
                    let asset = AVURLAsset(url:url)
                    let duration = try await asset.load(.duration)
                    checks["mp4Time"] = abs(duration.seconds-1.555) < 0.02
                    let image = try await AVAssetImageGenerator(asset:asset).image(at:.zero).image
                    checks["mp4Frame"] = image.width == Int(job.size.width) && image.height == Int(job.size.height)
                case .html:
                    let html = try String(contentsOf:url,encoding:.utf8)
                    // Only the generated replay should be readable by this test page.
                    let configuration = WKWebViewConfiguration()
                    configuration.websiteDataStore = .nonPersistent()
                    let web = WKWebView(frame:NSRect(x:0,y:0,width:640,height:420),configuration:configuration)
                    web.loadFileURL(url,allowingReadAccessTo:url)
                    for _ in 0..<100 {
                        try await Task.sleep(nanoseconds:50_000_000)
                        if !web.isLoading { break }
                    }
                    let result = try await web.evaluateJavaScript("""
                    (function(){
                      const slider=document.querySelector('input');
                      function visible(t){
                        slider.value=t;slider.dispatchEvent(new Event('input'));
                        return Array.from(document.querySelectorAll('svg g[visibility]')).map(e=>getComputedStyle(e).visibility).join(',');
                      }
                      const first=visible(0),last=visible(1300);
                      return first!==last && first===visible(0) && document.querySelector('button').textContent==='Play';
                    })()
                    """)
                    checks["webKitSeek"] = result as? Bool == true
                    checks["standalone"] = html.contains("setCurrentTime") && !html.contains("<script src") && !html.contains("Private")
                }
            }
            var fx = Movie.Options()
            fx.effect = try TerminalEffect(.lines)
            fx.format = .gif
            let fxURL = folder.appendingPathComponent("Scanlines.gif")
            try await Movie(clip,font:view.font,options:fx).write(to:fxURL)
            fx.effect = nil
            let plain = folder.appendingPathComponent("Plain.gif")
            try await Movie(clip,font:view.font,options:fx).write(to:plain)
            func firstPixels(_ url:URL) -> Data? {
                guard let source = CGImageSourceCreateWithURL(url as CFURL,nil),
                      let image = CGImageSourceCreateImageAtIndex(source,0,nil) else { return nil }
                return image.dataProvider?.data as Data?
            }
            checks["effectPixels"] = firstPixels(fxURL) != nil && firstPixels(fxURL) != firstPixels(plain)
            let spectrum = ShaderEditor.examples.first { $0.title == "Spectrum" }!
            fx.effect = try TerminalEffect(name:"Local shader",body:spectrum.body)
            let inkURL = folder.appendingPathComponent("Spectrum.gif")
            try await Movie(clip,font:view.font,options:fx).write(to:inkURL)
            checks["textInkExport"] = firstPixels(inkURL) != nil && firstPixels(inkURL) != firstPixels(plain)
            fx.format = .mp4
            fx.effect = try TerminalEffect(.phosphor)
            let movie = folder.appendingPathComponent("Phosphor.mp4")
            try await Movie(clip,font:view.font,options:fx).write(to:movie)
            let movieTime = try await AVURLAsset(url:movie).load(.duration)
            checks["effectVideo"] = abs(movieTime.seconds-5.7) < 0.02
            let layered = TerminalView(frame:NSRect(x:0,y:0,width:640,height:400))
            layered.feed(text:"\u{1b}_Ga=T,f=32,s=1,v=1,c=2,r=1,i=12,p=1,z=-2,C=1,q=2;/wAA/w==\u{1b}\\TEXT\r")
            layered.feed(text:"\u{1b}_Ga=T,f=32,s=1,v=1,c=1,r=1,i=13,p=1,z=2,C=1,q=2;AAD//w==\u{1b}\\")
            layered.feed(text:"\r\n\u{1b}_Ga=T,U=1,f=32,s=1,v=1,c=1,r=1,i=42,p=1,q=2;AP8A/w==\u{1b}\\\u{1b}[38;5;42m\u{10EEEE}\u{0305}\u{0305}")
            let layers = Recording()
            try layers.capture(layered,using:ScreenCapture(),ms:0)
            let layerData = try layers.encoded()
            let layerCopy = try Recording(data:layerData)
            let layerFrame = layerCopy.frame(0)!
            let scene = try ScreenPlayback(font:view.font).artwork(layerFrame.geometry,lines:layerFrame.lines)
            var oldLayers = layerData
            oldLayers[7] = 4
            checks["layerVersion"] = (try? Recording(data:oldLayers)) == nil
            checks["layerRoundTrip"] = layerData[7] == 5 && layerFrame == layers.frame(0)
            checks["kittyLayers"] = scene.rows[0].underlay != nil && scene.rows[0].overlay != nil
            checks["kittyPlaceholder"] = scene.rows[1].overlay != nil
            try await Movie(layerCopy,font:view.font,options:Movie.Options()).write(to:folder.appendingPathComponent("Layers.svg"))
            let graphics = TerminalView(frame:NSRect(x:0,y:0,width:640,height:400))
            graphics.feed(text:"\u{1b}Pq\"1;1;240;60#0;2;65;72;100#1;2;55;85;70#2;2;100;70;45" + String(repeating:"#0!80~#1!80~#2!80~-",count:10) + "\u{1b}\\\r\nEND")
            let images = Recording()
            try images.capture(graphics,using:ScreenCapture(),ms:0)
            let archive = try images.encoded()
            let restored = try Recording(data:archive)
            checks["imageFormat"] = archive[7] == 3 && restored.frame(0) == images.frame(0)
            let imageFrame = restored.frame(0)!
            let replay = ScreenPlayback(font:view.font)
            let drawing = try replay.artwork(imageFrame.geometry,lines:imageFrame.lines)
            checks["imageOverlay"] = drawing.rows.contains { $0.overlay != nil }
            let sample = folder.appendingPathComponent("Graphics.svg")
            try await Movie(restored,font:view.font,options:Movie.Options()).write(to:sample)
            checks["imageSVG"] = try String(contentsOf:sample,encoding:.utf8).contains("data:image/png")
            let stripped = try Recording(data:images.encoded(redaction:.init(stripGraphics:true)))
            checks["stripImages"] = stripped.frame(0)!.lines.allSatisfy { ScreenCapture.graphicOffset($0) == nil }
            let maskSource = TerminalView(frame:NSRect(x:0,y:0,width:480,height:260))
            maskSource.feed(text:"prefix 界\u{1b}[32mABABA\u{1b}[0m suffix")
            let sensitive = Recording()
            try sensitive.capture(maskSource,using:ScreenCapture(),ms:0)
            let masked = try Recording(data:sensitive.encoded(redaction:.init(literal:"ABA")))
            let maskedRow = Asciicast.ansi(masked.frame(0)!.lines[0])
            checks["overlappingMask"] = !maskedRow.contains("AB") && maskedRow.contains("prefix") && maskedRow.contains("suffix")
            let wide = try Recording(data:sensitive.encoded(redaction:.init(literal:"界A")))
            checks["wideMixedStyleMask"] = !Asciicast.ansi(wide.frame(0)!.lines[0]).contains("界") && wide.frame(0)?.geometry == sensitive.frame(0)?.geometry
            let wrapped = TerminalView(frame:NSRect(x:0,y:0,width:380,height:150))
            wrapped.getTerminal().resize(cols:8,rows:4)
            let typing = Recording(), typingReader = ScreenCapture()
            wrapped.feed(text:"keep: ")
            for (n,c) in "secret".enumerated() {
                wrapped.feed(text:String(c))
                try typing.capture(wrapped,using:typingReader,ms:n*10)
            }
            let safe = try Recording(data:typing.encoded(redaction:.init(literal:"secret")))
            checks["maskedWhileTyping"] = safe.events.indices.allSatisfy { i in
                let lines = safe.frame(i)!.lines
                return Asciicast.ansi(lines[0]).contains("keep:") && !Asciicast.ansi(lines[0]).contains("s") && !Asciicast.ansi(lines[1]).contains("c")
            }
            let exact = try Recording(data:typing.encoded(redaction:.init(literal:"secret",typedPrefixes:false)))
            checks["wrapUnchangedRow"] = Asciicast.ansi(exact.frame(2)!.lines[0]).contains("se") && !Asciicast.ansi(exact.frame(5)!.lines[0]).contains("se")
            var legacy = archive
            legacy[7] = 1
            checks["noImageInLegacy"] = (try? Recording(data:legacy)) == nil
            let fixture = #"{"version":3,"term":{"cols":32,"rows":4}}"#+"\n"
            let messages = [#"[0.25,"o","\u001b[3"]"#,#"[0.1,"i","sensitive"]"#,#"[0.1,"o","1mOK\u001b]52;c;ignored\u0007"]"#,#"[0.1,"m","one"]"#]
            let parsed = try Asciicast.read(Data((fixture+messages.joined(separator:"\n")).utf8))
            let outputRow = Asciicast.ansi(parsed.frame(parsed.events.count-1)!.lines[0])
            checks["castFilter"] = parsed.duration == 550 && outputRow.contains("OK") && !outputRow.contains("ignored") && !outputRow.contains("sensitive") && parsed.events.last?.marks.bookmark == true
            checks["castInvalid"] = (try? Asciicast.read(Data((fixture + #"[0,"r","1000000x1"]"#).utf8))) == nil
            let target = folder.appendingPathComponent("existing.svg")
            let original = Data("original".utf8)
            try original.write(to:target)
            let cancelled = Task { @MainActor in try await Movie(clip,font:view.font,options:options).write(to:target) }
            cancelled.cancel()
            do { try await cancelled.value; checks["cancel"] = false }
            catch is CancellationError { checks["cancel"] = try Data(contentsOf:target) == original }
        } catch { checks["export"] = false; print(error) }
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
    static func styleCoordinates(_ initial:Configuration,checks:inout [String:Bool]) throws {
        var config = initial
        for (n,style) in FontTypography.styles.enumerated() {
            let prefix = config.fontName+"/"+style+"/"
            config.typography.variations[prefix+"wght"] = Double(210+n*70)
            config.typography.variations[prefix+"ital"] = style.lowercased().contains("italic") ? 1 : 0
        }
        try config.validate()
        let pane = Pane(config:config,start:false)
        let terminal = pane.terminal
        terminal.getTerminal().resize(cols:40,rows:6)
        terminal.feed(text:"\u{1b}[1mX\u{1b}[0;3mX\u{1b}[0;1;3mX\u{1b}[0;2mX\u{1b}[0;2;3mX\u{1b}[0mX")
        let row = try terminal.artwork(selectionOnly:false).rows[0]
        let values = row.glyphs.prefix(6).map { glyph in FontTypography.axes(glyph.font).first { $0.tag == "wght" }?.current ?? -1 }
        checks["independentStyles"] = values == [210,280,350,420,490,556]
        let saved = try JSONEncoder().encode(TypePreset(config))
        let preset = try JSONDecoder().decode(TypePreset.self,from:saved)
        checks["presetStyles"] = try preset.applying(to:Configuration()).typography.variations == config.typography.variations
        config.typography.variations[config.fontName+"/faint/wght"] = 710
        checks["invalidStyle"] = (try? config.validate()) == nil
        terminal.configureStyleFonts([:])
        checks["clearStyles"] = terminal.fontVariants["faint"] == nil && terminal.getTerminal().cols == 40
    }
    static func run(app: App) {
        if CommandLine.arguments.contains("--movie-only") { Task { @MainActor in await movieChecks() }; return }
        if CommandLine.arguments.contains("--effects-only") { effectChecks(); return }
        if CommandLine.arguments.contains("--artwork-only") { artworkChecks(); return }
        if CommandLine.arguments.contains("--recording-only") { recordingChecks(app); return }
        setbuf(stdout,nil)
        // Benchmark controllers supply their own workloads and completion
        // checks; allow them to reuse the isolated self-test launch mode.
        if SiteScreenshots.enabled || MothBenchmark.enabled || CommandLine.arguments.contains("--external-benchmark") || RecoveryHostFixture.root != nil { return }
        if CommandLine.arguments.contains("--settings-search-only") { settingsSearchChecks(app); return }
        if CommandLine.arguments.contains("--check-crash-preview") || CommandLine.arguments.contains("--preview-crash") {
            previewCrashReport(app)
            return
        }
        if CommandLine.arguments.contains("--manual-review") {
            if CommandLine.arguments.contains("--panes-only") {
                app.openSavedLayout(SavedWindowLayout(name:"Six panes", tabs:[sixPaneTab(left:0.366, middle:0.41)], activeTab:0, width:1360, height:714))
                return
            }
            app.active?.newTab(nil)
            return
        }
        if CommandLine.arguments.contains("--file-drop-only") {
            var checks: [String: Bool] = [:]; fileDropChecks(into: &checks)
            let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!
            try! JSONSerialization.data(withJSONObject: checks, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: output))
            print(checks); app.windows.forEach { $0.stop() }; exit(checks.values.allSatisfy { $0 } ? 0 : 1)
        }
        if CommandLine.arguments.contains("--macro-persistence-only") {
            var checks: [String:Bool] = [:]; macroDeletionChecks(into:&checks)
            let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!
            try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output))
            print(checks); app.windows.forEach { $0.stop() }; exit(checks.values.allSatisfy { $0 } ? 0:1)
        }
        if CommandLine.arguments.contains("--pane-control-cold-host") || CommandLine.arguments.contains("--detached-session-host") {
            guard let config = PaneControl.coldTestConfiguration else { exit(2) }
            do {
                app.paneControlServer = try PaneControlServer(path:PaneControl.socketPath) { [weak app] request in
                    guard let app else { throw Configuration.invalid("Test host ended.") }
                    if CommandLine.arguments.contains("--detached-session-host"),request.command == "test-quit" { DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { NSApp.terminate(nil) }; return [:] }
                    var response = try app.handlePaneControl(request)
                    if CommandLine.arguments.contains("--detached-session-host"),request.command == "list-sessions" { response["testRecoveryIDs"] = try SessionRecovery.load()?.windows.flatMap { $0.layout.tabs.flatMap { $0.sessions ?? [] } } ?? [] }
                    return response
                }
                try JSONSerialization.data(withJSONObject:["pid":getpid()]).write(to:URL(fileURLWithPath:config).deletingLastPathComponent().appendingPathComponent("host.json"))
            } catch { print(error); exit(2) }
            return
        }
        if CommandLine.arguments.contains("--pane-control-host") {
            guard let path = ProcessInfo.processInfo.environment["MOTH_TEST_CONTROL_SOCKET"],Configuration.url.path.hasPrefix(URL(fileURLWithPath:path).deletingLastPathComponent().path+"/") else { exit(2) }
            do {
                guard let window = app.active else { exit(2) }
                window.workspace.split(vertical:true,config:window.config)
                window.workspace.split(vertical:false,config:window.config)
                try WindowLayoutStore.save(SavedWindowLayout.capture(window,name:"Control Fixture"))
                app.paneControlServer = try PaneControlServer(path:path) { [weak app] request in
                    guard let app else { throw Configuration.invalid("Test host ended.") }; return try app.handlePaneControl(request)
                }
                try JSONSerialization.data(withJSONObject:["pid":getpid()]).write(to:URL(fileURLWithPath:path).deletingLastPathComponent().appendingPathComponent("host.json"))
            } catch { print(error); exit(2) }
            return
        }
        if CommandLine.arguments.contains("--window-appearance-only") { WindowAppearanceChecks(app).run(); return }
        if CommandLine.arguments.contains("--liquid-glass-motion-only") { WindowGlassMotionChecks(app).run(); return }
        if CommandLine.arguments.contains("--liquid-glass-only") { WindowGlassChecks.run(app); return }
        if CommandLine.arguments.contains("--applescript-only") { MothAppleScriptChecks.run(app); return }
        if CommandLine.arguments.contains("--drop-down-only") {
            Task { @MainActor in await FeatureIntegrationChecks(app).previewDropDown() }
            return
        }
        if CommandLine.arguments.contains("--protocols-only") {
            var checks: [String:Bool] = [:]
            terminalProtocolChecks(&checks)
            let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!
            try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output))
            app.windows.forEach { $0.stop() }
            exit(checks.values.allSatisfy { $0 } ? 0 : 1)
        }
        if CommandLine.arguments.contains("--features-only") { FeatureIntegrationChecks(app).run(); return }
        if CommandLine.arguments.contains("--renderer-queue-only") { TerminalRendererQueueChecks(app).run(); return }
        if CommandLine.arguments.contains("--glyphs-only") {
            var checks: [String:Bool] = [:]
            glyphSequenceChecks(app,into:&checks)
            let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!
            try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output))
            app.windows.forEach { $0.stop() }
            exit(checks.values.allSatisfy { $0 } ? 0 : 1)
        }
        if CommandLine.arguments.contains("--focus-only") {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.5) {
                var checks: [String:Bool] = [:];activationClickChecks(app:app,into:&checks)
                let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!
                try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output))
                print(checks);app.windows.forEach { $0.stop() };exit(checks.values.allSatisfy { $0 } ? 0:1)
            }
            return
        }
        if CommandLine.arguments.contains("--gloam-only") { LiveAnimationChecks(app).run();return }
        if CommandLine.arguments.contains("--animation-only") { AnimatedColourChecks.run(app);return }
        if CommandLine.arguments.contains("--command-files-only") {
            commandFileChecks(app)
            return
        }
        if CommandLine.arguments.contains("--keyboard-only") {
            var checks: [String:Bool] = [:];keyboardInputChecks(into:&checks)
            HeldKeyPTYChecks.run(app) { live in
                checks.merge(live) { _,new in new }
                let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!
                try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output))
                print(checks);app.windows.forEach { $0.stop() };exit(checks.values.allSatisfy { $0 } ? 0:1)
            }
            return
        }
        if CommandLine.arguments.contains("--resize-only") { ResizeWindowChecks(app).run();return }
        if CommandLine.arguments.contains("--manuals-only") { ManualViewerChecks(app).run();return }
        if CommandLine.arguments.contains("--metal-only") { MetalPresentationChecks(app).run();return }
        if CommandLine.arguments.contains("--lifecycle-only") { BackgroundLifecycleChecks(app).run();return }
        if CommandLine.arguments.contains("--panes-only") {
            var checks:[String:Bool]=[:];splitGeometryChecks(into:&checks);paneMaximizationChecks(into:&checks)
            navigationShortcutChecks(app.active!, into: &checks)
            livePaneMaximizationChecks { live in
                checks.merge(live){_,new in new}
                let output=ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-pane-results.json"
                try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output))
                print(checks);app.windows.forEach{$0.stop()};exit(checks.values.allSatisfy{$0} ? 0:1)
            }
            return
        }
        if CommandLine.arguments.contains("--transfers-only") { TabTransferChecks(app).run(); return }
        if CommandLine.arguments.contains("--updates-only") { UpdateAndPromptChecks.run(app); return }
        if CommandLine.arguments.contains("--vt-only") { VTCompatibilityChecks.run(app); return }
        if CommandLine.arguments.contains("--fonts-only") { FullFontFamilyChecks.run(app); return }
        if CommandLine.arguments.contains("--pictures-only") { BackgroundPictureChecks.run(app); return }
        if CommandLine.arguments.contains("--blink-only") { TextBlinkChecks(app).run(); return }
        if CommandLine.arguments.contains("--pointer-only") { PointerChecks.run(app); return }
        if CommandLine.arguments.contains("--osc-only") { LinkOpeningChecks.protocols(app); return }
        if CommandLine.arguments.contains("--links-only") { LinkOpeningChecks.run(app); return }
        if CommandLine.arguments.contains("--tabs-only") { TabOverflowChecks.run(app); return }
        if CommandLine.arguments.contains("--directory-only") { DirectoryInheritanceChecks.run(app); return }
        if CommandLine.arguments.contains("--recovery-only") {
            let probe = SessionRecoveryProbe.start()
            func finish() {
                guard probe.finished else { DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { finish() }; return }
                let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-recovery-results.json"
                try! JSONSerialization.data(withJSONObject:probe.results,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output))
                print(probe.results); app.windows.forEach { $0.stop() }; exit(probe.results.values.allSatisfy { $0 } ? 0 : 1)
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { finish() }; return
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+45) { print("Self-test timed out"); app.windows.forEach { $0.stop() }; exit(2) }
        var checks: [String: Bool] = [:]
        let host = app.active!
        let outputFolder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-test-results.json").deletingLastPathComponent()
        try! Data(Configuration.document(Configuration()).utf8).write(to: outputFolder.appendingPathComponent("config.example.toml"))
        var minimal = Configuration(); minimal.window.showStatusBar = false; minimal.window.showTabBar = false; minimal.window.borderWidth = 0; minimal.window.showBorder = false; minimal.background.style = "solid"; minimal.cursor.shape = "bar"; minimal.cursor.animation = "noblink"
        try! Data(Configuration.document(minimal).utf8).write(to: outputFolder.appendingPathComponent("config.minimal.example.toml"))
        checks["bundledNerdFont"] = NSFont(name: app.config.fontName, size: 14) != nil
        let terminal = host.workspace.active.terminal
        terminal.send(txt: "printf '\\nMoth_PTY_OK\\n'; test -t 0 && echo Moth_IS_TTY; stty size\r")
        app.splitRight(nil); app.splitDown(nil)
        checks["nestedSplits"] = host.workspace.panes.count == 3
        host.workspace.closeActive()
        checks["closeSplit"] = host.workspace.panes.count == 2
        app.newTab(nil); checks["independentTabs"] = host.workspaces.count == 2
        let command1 = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: host.window!.windowNumber, context: nil, characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18)!
        let command2 = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: host.window!.windowNumber, context: nil, characters: "2", charactersIgnoringModifiers: "2", isARepeat: false, keyCode: 19)!
        checks["command1SelectsFirstTab"] = NSApp.mainMenu?.performKeyEquivalent(with: command1) == true && host.index == 0
        checks["command2SelectsSecondTab"] = NSApp.mainMenu?.performKeyEquivalent(with: command2) == true && host.index == 1
        host.selectTab(at: 8)
        checks["missingTabDoesNotChangeSelection"] = host.index == 1
        host.index = 0; host.showWorkspace()
        host.window!.setContentSize(NSSize(width: 1000, height: 650)); host.window!.contentView?.layoutSubtreeIfNeeded()
        let colors = Pane(config: app.config, start: false)
        colors.terminal.feed(text: "\u{1b}[31mRED\u{1b}[0m\r\n\u{1b}[38;2;12;34;56mTRUE\u{1b}[0m")
        checks["ansiText"] = colors.terminal.getTerminal().getLine(row: 0)?.translateToString(trimRight: true).contains("RED") == true
        checks["truecolorAttribute"] = colors.terminal.getTerminal().getCharData(col: 0, row: 1)?.attribute.fg == .trueColor(red: 12, green: 34, blue: 56)
        checks["truecolorText"] = colors.terminal.getTerminal().getLine(row: 1)?.translateToString(trimRight: true).contains("TRUE") == true
        let history = Pane(config: app.config, start: false)
        history.terminal.feed(text: "HISTORY_START\r\n" + (0..<80).map { "line \($0)\r\n" }.joined())
        checks["scrollbackPreserved"] = history.terminal.getTerminal().getScrollInvariantLine(row: 0)?.translateToString(trimRight: true).contains("HISTORY_START") == true
        colors.terminal.feed(text: "\u{1b}[?1049hALT\u{1b}[?1049l")
        checks["alternateScreenRestored"] = colors.terminal.getTerminal().getLine(row: 0)?.translateToString(trimRight: true).contains("RED") == true
        // Preserve every pasteboard representation around the copy/paste integration check.
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item in item.types.compactMap { type in item.data(forType: type).map { (type, $0) } } }
        colors.terminal.selectAll(nil); colors.terminal.copy(self)
        checks["selectionCopy"] = board.string(forType: .string)?.contains("RED") == true
        board.clearContents(); board.setString("printf '\\nMoth_PASTE_OK\\n'", forType: .string)
        terminal.paste(self); terminal.send(txt: "\r")
        board.clearContents()
        let restored = saved.map { entries -> NSPasteboardItem in let item = NSPasteboardItem(); entries.forEach { item.setData($0.1, forType: $0.0) }; return item }
        board.writeObjects(restored)
        DispatchQueue.main.asyncAfter(deadline: .now()+0.5) {
            terminal.send(txt: "printf 'Moth_SIZE='; stty size\r")
        }
        // Exercise Sixel through the real AppKit image renderer, then sample its pixels.
        let graphics = Pane(config: Configuration(), start: false)
        let graphicsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        graphicsWindow.contentView = graphics
        graphicsWindow.orderFront(nil); graphicsWindow.contentView?.layoutSubtreeIfNeeded()
        graphics.terminal.feed(text: "\u{1b}Pq\"1;1;240;60#0;2;65;72;100#1;2;55;85;70#2;2;100;70;45" + String(repeating: "#0!80~#1!80~#2!80~-", count: 10) + "\u{1b}\\\r\nAFTER_IMAGE")
        checks["sixelAttached"] = graphics.terminal.getTerminal().buffer.hasAnyImages
        if let bitmap = graphics.terminal.bitmapImageRepForCachingDisplay(in: graphics.terminal.bounds) {
            graphics.terminal.cacheDisplay(in: graphics.terminal.bounds, to: bitmap)
            if let png = bitmap.representation(using: .png, properties: [:]) {
                let resultPath = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-test-results.json"
                try? png.write(to: URL(fileURLWithPath: resultPath).deletingLastPathComponent().appendingPathComponent("SixelProbe.png"))
            }
            var found = false
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                    if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.redComponent > 0.85, color.redComponent - color.greenComponent > 0.1, color.greenComponent - color.blueComponent > 0.1 { found = true; break }
                }
                if found { break }
            }
            checks["sixelRenderedPixels"] = found
        } else { checks["sixelRenderedPixels"] = false }
        for width in [360.0, 900.0, 420.0, 640.0] {
            graphicsWindow.setContentSize(NSSize(width: width, height: 400)); graphics.layoutSubtreeIfNeeded()
        }
        if let bitmap = graphics.terminal.bitmapImageRepForCachingDisplay(in: graphics.terminal.bounds) {
            graphics.terminal.cacheDisplay(in: graphics.terminal.bounds, to: bitmap)
            var found = false
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 3) { for x in stride(from: 0, to: bitmap.pixelsWide, by: 3) {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.redComponent > 0.85, color.redComponent-color.greenComponent > 0.1, color.greenComponent-color.blueComponent > 0.1 { found = true }
            } }
            checks["sixelSurvivesRepeatedWindowResize"] = found && graphics.terminal.getTerminal().buffer.hasAnyImages
        } else { checks["sixelSurvivesRepeatedWindowResize"] = false }
        graphicsWindow.orderOut(nil)
        checks["configRoundTrip"] = (try? JSONDecoder().decode(Configuration.self, from: JSONEncoder().encode(app.config)))?.fontName == app.config.fontName
        checks["invalidShortcutRejected"] = Configuration.shortcut("bogus+t") == nil
        checks["powerlineCellAlignment"] = powerlineCellAlignment()
        checks["transparentRedrawMatchesFreshFrame"] = transparentRedrawMatchesFreshFrame()
        checks["textRunsStayOnGrid"] = textRunsStayOnGrid()
        checks["boxDrawingUsesSameGridAsText"] = boxDrawingUsesSameGridAsText()
        fileDropChecks(into: &checks)
        definitionChecks(into: &checks)
        manualChecks(into: &checks)
        alternateHistoryChecks(into: &checks)
        wheelChecks(into: &checks)
        appearanceFeatureChecks(app: app, into: &checks)
        bellChecks(into: &checks)
        encodingChecks(into:&checks)
        inverseVideoChecks(into:&checks)
        typographyChecks(app:app,into:&checks)
        preferenceResetChecks(into:&checks)
        let chromeSaved = app.config
        let chromePIDs = host.workspaces.flatMap(\.panes).map { $0.terminal.process.shellPid }
        app.config.window.chromePosition = "titlebar"; app.applyAppearance()
        checks["tabsMoveIntoNativeTitlebar"] = host.window!.titlebarAccessoryViewControllers.contains { host.footer.isDescendant(of:$0.view) }
        app.config = chromeSaved; app.applyAppearance()
        checks["movingChromeBackPreservesSessions"] = host.footer.superview === host.content && chromePIDs == host.workspaces.flatMap(\.panes).map { $0.terminal.process.shellPid }
        checks["helpMenuOffersDocumentation"] = NSApp.mainMenu?.items.first(where:{$0.title == "Help"})?.submenu?.items.contains(where:{$0.action == #selector(App.showDocumentation(_:)) && $0.title == "Documentation"}) == true
        let identity=MothBuild.identity
        checks["buildIdentityRecordsGitCommit"] = identity.map { (40...64).contains($0.commit.count) && $0.commit.allSatisfy({$0.isHexDigit}) && $0.commit.hasPrefix($0.shortCommit) && $0.shortCommit.count>=7 } ?? false
        checks["visibleBuildUsesCommitHash"] = MothBuild.identifier.hasPrefix(identity?.shortCommit ?? "missing")
        checks["internalBuildRemainsNumeric"] = Int(Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "") != nil
        let releaseNotes = try? MothReleaseNotes.load()
        checks["bundledReleaseNotesIncludePublicRelease"] = releaseNotes?.contains { $0.version == "0.27.0" && $0.status == "released" && !$0.sections.isEmpty } == true
        checks["releaseNoteStatusesAreValid"] = releaseNotes?.allSatisfy { ["released","unreleased"].contains($0.status) } == true
        checks["helpMenuOffersReleaseNotes"] = NSApp.mainMenu?.items.first(where:{$0.title == "Help"})?.submenu?.items.contains(where:{$0.action == #selector(App.showReleaseNotes(_:)) && $0.title == "What’s New?"}) == true
        let notesWindow = ReleaseNotesWindowController()
        checks["releaseNotesWindowHasReadableContent"] = notesWindow.textView.string.contains(Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "missing") && notesWindow.textView.string.contains("0.27.0")
        checks["unreleasedLabelMatchesReleaseMetadata"] = notesWindow.textView.string.contains("Unreleased") == (releaseNotes?.contains(where:{$0.status == "unreleased"}) == true)
        keyboardInputChecks(into:&checks)
        keyboardSoundChecks(app:app,into:&checks)
        developmentChecks(app:app,into:&checks)
        windowGlassChecks(into: &checks)
        windowPaddingChecks(into: &checks)
        glyphSequenceChecks(app,into:&checks)
        let proofPane = Pane(config:Configuration(),start:false)
        let proof = proofPane.terminal
        proof.feed(text:"\u{1b}[1mA\u{1b}[0m界e\u{301}\r")
        if let cell = proof.inspectCell() {
            checks["inspectedGlyph"] = cell.character == "A" && cell.style.contains(.bold) && cell.glyphs.first?.id != nil
            app.glyphInspector.inspect(cell,features:["zero":1])
            let data = try? JSONSerialization.jsonObject(with:Data(app.glyphInspector.json.utf8)) as? [String:Any]
            checks["glyphJSON"] = data?["grapheme"] as? String == "A" && (data?["glyphs"] as? [[String:Any]])?.count == 1
            if let root = app.glyphInspector.window?.contentView {
                root.layoutSubtreeIfNeeded()
                if let bitmap = root.bitmapImageRepForCachingDisplay(in:root.bounds),let path = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] {
                    root.cacheDisplay(in:root.bounds,to:bitmap)
                    try? bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:path).deletingLastPathComponent().appendingPathComponent("Glyph.png"))
                }
            }
            app.glyphInspector.close()
        } else { checks["inspectedGlyph"] = false }
        proof.feed(text:"\u{1b}[3G")
        checks["wideGlyphContinuation"] = proof.inspectCell()?.width == 2 && proof.inspectCell()?.column == 1
        proof.feed(text:"\u{1b}[4G")
        checks["combinedGlyph"] = proof.inspectCell()?.character == "é"
        proofPane.toggleMap()
        proof.feed(text:"\r\n\u{1b}]133;A\u{7}$ \u{1b}]133;B\u{7}false\u{1b}]133;C\u{7}\r\n\u{1b}]133;D;1\u{7}")
        let marks = proof.getTerminal().semanticRows
        checks["semanticMap"] = marks.contains(where:{$0.prompt}) && marks.contains(where:{$0.failed})
        proof.feed(text:String(repeating:"line\r\n",count:200))
        proofPane.sessionMap?.navigate(0)
        checks["minimapScroll"] = proof.scrollPosition == 0 && proof.getTerminal().historyRows > 200
        let core = proof.getTerminal()
        core.changeHistorySize(20)
        proof.feed(text:String(repeating:"more\r\n",count:100)+"visible match")
        proofPane.sessionMap?.matches = core.find("visible match").matches.map(\.startRow)
        checks["findMarkerAfterTrim"] = core.historyTop > 0 && proofPane.sessionMap?.matchRows == [core.historyRows-1]
        proofPane.toggleHUD()
        proof.dataReceived(slice:[65,66,67][...])
        checks["hudCountsInput"] = proof.hud?.received == 3 && proof.measuresFrames
        proof.hud?.sample()
        checks["hudSummary"] = proof.hud?.summary.contains(localized("PTY")) == true
        proofPane.toggleHUD()
        proofPane.toggleMap()
        checks["overlaysRemoved"] = proofPane.sessionMap == nil && proof.hud == nil && !proof.measuresFrames
        checks["contrastExtremes"] = abs(PaletteLab.contrast(.white,.black)-21) < 0.001 && PaletteLab.contrast(.red,.red) == 1
        checks["simulationModes"] = (1...4).allSatisfy { PaletteLab.simulate(.green,mode:$0).usingColorSpace(.sRGB)!.greenComponent < 0.99 }
        var from = Configuration()
        from.fontName = "WumpusMonoProVF"
        var to = from
        to.typography.variations[from.fontName+"/wght"] = 650
        let tween = FontTypography.transition(from:from,to:to)
        let weights = tween.compactMap { FontTypography.axes($0).first(where:{$0.tag == "wght"})?.current }
        checks["variableProfileMorph"] = weights.count == 7 && weights == weights.sorted() && Set(weights).count == 7
        checks["noStaticMorph"] = FontTypography.transition(from:Configuration(),to:to).isEmpty
        to.cursor.springMotion = true
        to.typography.proceduralGlyphs = false
        proofPane.apply(to)
        checks["rendererPreferences"] = proof.springCursor && !proof.customBlockGlyphs
        proofPane.apply(from)
        checks["immediateAndProceduralDefaults"] = !proof.springCursor && proof.customBlockGlyphs
        cursorChecks(into: &checks)
        configurationExpansionChecks(into: &checks)
        closePolicyChecks(into: &checks)
        themeCatalogueChecks(app: app, into: &checks)
        for style in Configuration.backgroundStyles {
            var preset = app.config; preset.background.style = style
            do { try preset.validate(); let view = FlowBackgroundView(frame: NSRect(x: 0, y: 0, width: 320, height: 180)); view.apply(preset); view.layoutSubtreeIfNeeded(); let pane = Pane(config: preset, start: false); let expectedAlpha: CGFloat = style == "solid" || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0; checks["background_\(style)"] = view.layer != nil && pane.terminal.nativeBackgroundColor.alphaComponent == expectedAlpha && (style != "flow" || view.frameImage != nil) } catch { checks["background_\(style)"] = false }
        }
        backgroundGallery()
        let fireWindow = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 360,height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        let fireView = FlowBackgroundView(frame: .zero)
        var fireConfig = Configuration(); fireConfig.background.style = "flow"; fireConfig.background.speed = 3
        fireWindow.contentView = fireView; fireView.apply(fireConfig); fireWindow.orderFront(nil)
        var firstFireSample: Int?
        DispatchQueue.main.asyncAfter(deadline: .now()+0.5) { firstFireSample = fireView.presentedFrames }
        DispatchQueue.main.asyncAfter(deadline: .now()+1.2) {
            let later = fireView.presentedFrames
            checks["flowFieldAnimatesOnScreen"] = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency || !fireWindow.occlusionState.contains(.visible) || (firstFireSample != nil && later > firstFireSample!)
            fireWindow.orderOut(nil)
        }
        let job = Process(); job.executableURL = URL(fileURLWithPath: "/bin/zsh"); job.arguments = ["-c", "sleep 30 & wait"]
        try! job.run()
        DispatchQueue.main.asyncAfter(deadline: .now()+0.3) {
            let assessment = ProcessInspector.assess(shellPID: job.processIdentifier)
            checks["backgroundJobsStillRequireConfirmation"] = assessment.requiringConfirmation(Configuration.CloseConfirmation()).contains("sleep")
            for program in assessment.programs { kill(program.pid, SIGTERM) }
            if job.isRunning { job.terminate() }
        }
        let tmuxScroll = startTmuxScrollCheck()
        let screenChecks = startGNUScreenChecks()
        let liveMonitor = startMonitorCheck()
        let htopMonitor = startMonitorCheck(program: "htop")
        let cleanEnvironment = ShellEnvironment.session(inherited: ["NO_COLOR": "1", "TERM": "dumb", "COLORTERM": "", "PATH": "/test/path"])
        checks["sessionsAdvertiseColourCapabilities"] = cleanEnvironment["NO_COLOR"] == nil && cleanEnvironment["TERM"] == "xterm-256color" && cleanEnvironment["COLORTERM"] == "truecolor" && cleanEnvironment["PATH"] == "/test/path"
        let originalFont = app.config.fontSize
        let commandN = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: host.window!.windowNumber, context: nil, characters: "n", charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45)!
        checks["newWindowShortcut"] = NSApp.mainMenu?.performKeyEquivalent(with: commandN) == true
        let second = app.active!
        checks["newWindowIndependentPTY"] = app.windows.count == 2 && second.workspace.active.terminal.process.shellPid != host.workspace.active.terminal.process.shellPid
        checks["nativeAnimatedBackground"] = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency || (host.window?.occlusionState.contains(.visible) == true ? host.content.animationCount > 0:host.content.animationCount == 0)
        checks["minimalTitlebar"] = host.window!.toolbar == nil && host.window!.titleVisibility == .hidden
        checks["noPaneHeaders"] = host.workspace.panes.allSatisfy { $0.label.superview == nil && $0.dimensions.superview == nil }
        NSApp.mainMenu?.performKeyEquivalent(with: command2)
        checks["tabShortcutsStayInActiveWindow"] = host.index == 0 && second.index == 0
        host.window!.makeKeyAndOrderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now()+0.1) {
            var config = app.config; config.fontSize = originalFont + 1
            config.window.showStatusBar = false; config.window.showTabBar = false
            config.window.borderColor = "AA55CC"
            config.window.opacity = 0.65; config.window.frosted = true
            config.bell.mode = "off"
            config.cursor.shape = "bar"; config.cursor.animation = "noblink"
            try! Configuration.save(config)
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+0.8) {
            checks["appearancePanelReflectsFileReload"] = (app.appearancePanel?.fields["fontSize"] as? NSTextField)?.doubleValue == originalFont+1 && (app.appearancePanel?.fields["cursor.shape"] as? NSPopUpButton)?.titleOfSelectedItem == "Bar"
            checks["liveReloadAtomicSave"] = app.config.fontSize == originalFont + 1 && host.workspace.active.terminal.font.pointSize == originalFont + 1 && second.workspace.active.terminal.font.pointSize == originalFont + 1
            if checks["liveReloadAtomicSave"] == false { print("Reload diagnostic:",app.config.fontSize,originalFont+1,"disk:",String(describing:try? Configuration.load().fontSize),"error:",String(describing:app.configError)) }
            for controller in [host,second] { controller.workspace.active.terminal.feed(text: "\u{7}") }
            checks["bellPreferencesReloadAcrossWindows"] = [host,second].allSatisfy { $0.workspace.active.bellLayer.animation(forKey: "visualBell") == nil && $0.workspace.active.bellSound == nil }
            checks["cursorReloadsAcrossWindows"] = [host, second].allSatisfy { $0.workspace.active.terminal.getTerminal().options.cursorStyle == .steadyBar }
            checks["footerCanBeHidden"] = host.footer.isHidden && host.footerHeight.constant == 0
            checks["liveBorderColour"] = (host.content.borderPaintLayer.colors as? [CGColor])?.first == NSColor.hex("AA55CC").cgColor
            checks["windowGlassReloadsAcrossWindows"] = [host, second].allSatisfy { $0.window?.alphaValue == 1 && $0.window?.isOpaque == (app.config.windowBackgroundOpacity == 1) && abs(Double($0.content.backgroundOpacity)-Double(app.config.windowBackgroundOpacity)) < 0.001 && $0.content.frost.isHidden == !app.config.usesFrosting }
            try! Data("{ invalid".utf8).write(to: Configuration.url, options: .atomic)
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+1.5) {
            checks["appearancePanelShowsFileErrors"] = app.appearancePanel?.errorLabel.isHidden == false
            checks["invalidReloadKeepsLastGood"] = app.config.fontSize == originalFont + 1 && app.configError != nil
            var config = app.config; config.fontSize = originalFont + 2; config.background.animated = false
            let text = try! Configuration.document(config)
            try! Data(text.utf8).write(to: Configuration.url)
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+2.2) {
            checks["appearancePanelClearsFileErrors"] = app.appearancePanel?.errorLabel.isHidden == true
            checks["liveReloadInPlaceSave"] = app.config.fontSize == originalFont + 2 && app.configError == nil
            checks["backgroundMotionCanStop"] = host.content.animationCount == 0
            terminal.send(txt: "printf 'Moth_SIZE='; stty size\r")
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+3.2) {
            // Avoid racing main-queue PTY exit delivery against synchronous
            // process inspection and the timed settings reload fixtures.
            let fullScreenChecks = startFullScreenChecks()
            fullScreenChecks.whenFinished {
            let text = (0..<500).compactMap { terminal.getTerminal().getScrollInvariantLine(row: $0)?.translateToString(trimRight: true) }.joined(separator: "\n")
            checks["realPTYOutput"] = text.contains("Moth_PTY_OK") && text.contains("Moth_IS_TTY")
            checks["pasteIntoPTY"] = text.contains("Moth_PASTE_OK")
            checks["resize"] = text.contains("Moth_SIZE=\(terminal.getTerminal().rows) \(terminal.getTerminal().cols)")
            if let monitor = liveMonitor {
                let text = (0..<monitor.1.terminal.getTerminal().rows).compactMap { monitor.1.terminal.getTerminal().getLine(row: $0)?.translateToString(trimRight: true) }.joined(separator: "\n")
                checks["btmLivePTY"] = monitor.1.terminal.process.running && text.contains("CPU") && text.contains("Processes")
                checks["btmProducesColours"] = colourCount(monitor.1) > 2
                if let view = monitor.0.contentView { capturePreview(view, name: "BtmPreview.png") }
                monitor.1.stop(); monitor.0.orderOut(nil)
            }
            if let monitor = htopMonitor {
                checks["htopProducesColours"] = monitor.1.terminal.process.running && colourCount(monitor.1) > 2
                if let view = monitor.0.contentView { capturePreview(view, name: "HtopPreview.png") }
                monitor.1.stop(); monitor.0.orderOut(nil)
            }
            checks.merge(fullScreenChecks.results) { _, new in new }; fullScreenChecks.stop()
            checks.merge(screenChecks.results) { _, new in new }; screenChecks.stop()
            if let tmuxScroll { checks.merge(tmuxScroll.results) { _, new in new }; tmuxScroll.stop() }
            let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-test-results.json"
            app.config = Configuration(); try! Configuration.save(app.config); app.applyAppearance()
            app.newWindow(nil)
            let preview = app.active!
            runningCursorChecks(app: app, controller: preview) { motionChecks in
                checks.merge(motionChecks) { _, new in new }
                preview.content.layoutSubtreeIfNeeded()
                preview.content.layer?.displayIfNeeded()
                let size = preview.content.bounds.size, scale: CGFloat = 2
                if let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width*scale), pixelsHigh: Int(size.height*scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0), let context = NSGraphicsContext(bitmapImageRep: bitmap) {
                    context.cgContext.scaleBy(x: scale, y: scale)
                    preview.content.layer?.render(in: context.cgContext)
                    if let png = bitmap.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: output).deletingLastPathComponent().appendingPathComponent("WindowPreview.png")) }
                }
                resetShortcutChecks(app: app, into: &checks)
                navigationChecks(app: app, into: &checks)
                activationClickChecks(app:app,into:&checks)
                paneClosingChecks(app:app,into:&checks)
                splitGeometryChecks(into:&checks)
                paneMaximizationChecks(into:&checks)
                savedLayoutChecks(app:app,into:&checks)
                profileChecks { profileResults in
                checks.merge(profileResults) { _,new in new }
                encodingPTYChecks { encodingResults in
                checks.merge(encodingResults) { _,new in new }
                sessionExitChecks { exitChecks in
                checks.merge(exitChecks) { _,new in new }
                macroPTYChecks { macroChecks in
                checks.merge(macroChecks) { _,new in new }
                runPlainMoshChecks { moshChecks in
                    checks.merge(moshChecks) { _, new in new }
                    let data = try! JSONSerialization.data(withJSONObject: checks, options: [.prettyPrinted, .sortedKeys])
                    try! data.write(to: URL(fileURLWithPath: output))
                    app.windows.forEach { $0.stop() }
                    exit(checks.values.allSatisfy { $0 } ? 0 : 1)
                }
                }
                }
                }
                }
            }
            }
        }
    }
    static func waitFor(_ condition: @escaping ()->Bool,timeout: Double = 2,_ completion: @escaping (Bool)->Void) {
        let deadline = ProcessInfo.processInfo.systemUptime+timeout
        func poll() { if condition() { completion(true) } else if ProcessInfo.processInfo.systemUptime >= deadline { completion(false) } else { DispatchQueue.main.asyncAfter(deadline:.now()+0.03) { poll() } } }
        poll()
    }
    static func encodingChecks(into checks: inout [String:Bool]) {
        checks["encodingCatalogIncludesUnicodeAndLegacyCharsets"] = TerminalTextEncoding.choices.count >= 15 && TerminalTextEncoding.choices.contains { $0.id == "SHIFT_JIS" }
        let latin = TerminalTranscoder("ISO-8859-1"), western = TerminalTranscoder("WINDOWS-1252")
        checks["legacyOutputDecodesAccentedAndEuroText"] = String(bytes:latin.decode([0x63,0x61,0x66,0xe9]),encoding:.utf8) == "café" && String(bytes:western.decode([0x80]),encoding:.utf8) == "€"
        checks["legacyInputEncodesActualBytes"] = western.encode(Array("café €".utf8)[...]) == [0x63,0x61,0x66,0xe9,0x20,0x80]
        let japanese = TerminalTranscoder("SHIFT_JIS")
        checks["multibyteDecoderRetainsPartialCharacter"] = japanese.decode([0x82]).isEmpty && String(bytes:japanese.decode([0xa0]),encoding:.utf8) == "あ"
        let big5 = TerminalTranscoder("BIG5")
        checks["big5DecoderRetainsPartialCharacter"] = big5.decode([0xa4]).isEmpty && String(bytes:big5.decode([0x40]),encoding:.utf8) == "一"
        let gb = TerminalTranscoder("GB18030"), text = "😀"
        if let bytes = gb.encode(Array(text.utf8)[...]) {
            let decoded = bytes.flatMap { gb.decode([$0]) }
            checks["gb18030FourByteSequencesSurviveReadBoundaries"] = bytes.count == 4 && String(bytes:decoded,encoding:.utf8) == text
        } else { checks["gb18030FourByteSequencesSurviveReadBoundaries"] = false }
        let malformed = TerminalTranscoder("SHIFT_JIS")
        _ = malformed.decode([0x82]); checks["truncatedLegacyCharacterProducesReplacementAtExit"] = String(bytes:malformed.decode([],final:true),encoding:.utf8) == "�"
        let control = Array("\u{1b}[31mASCII\u{1b}[0m\r\n\u{1b}Pq~\u{1b}\\".utf8)
        checks["allEncodingsPreserveTerminalControlSequences"] = TerminalTextEncoding.choices.allSatisfy { item in let codec = TerminalTranscoder(item.id); return codec.decode(control[...]) == control && codec.encode(control[...]) == control }
        checks["unrepresentableTextIsRejectedWithoutLossySubstitution"] = TerminalTranscoder("ASCII").encode(Array("☃".utf8)[...]) == nil
        let utf8 = Array("界👩‍💻é".utf8), unicode = TerminalTranscoder("UTF-8")
        checks["utf8RemainsByteForByteFastPath"] = utf8.flatMap { unicode.decode([$0]) } == utf8
    }
    static func encodingPTYChecks(completion: @escaping ([String:Bool])->Void) {
        var config = Configuration(); config.shell = "/bin/sh"; config.advanced.loginShell = false; config.advanced.environment["ENV"] = "/dev/null"; config.textEncoding = "WINDOWS-1252"
        let pane = Pane(config:config,start:true), terminal = pane.terminal
        terminal.sendUserText("stty -echo; /usr/bin/printf '\\351\\200\\nENC_READY\\n'; IFS= read -r line; /usr/bin/printf 'RECEIVED=%s\\n' \"$line\"\r")
        waitFor({ terminal.getTerminal().exportPlainText().components(separatedBy:"\n").contains("ENC_READY") },timeout:3) { ready in
            var checks: [String:Bool] = [:]
            checks["legacyPTYOutputRendersUnicode"] = ready && terminal.getTerminal().exportPlainText().contains("é€")
            terminal.sendUserText("café €\r")
            waitFor({ terminal.getTerminal().exportPlainText().components(separatedBy:"\n").contains("RECEIVED=café €") },timeout:3) { received in
                checks["legacyPTYInputRoundTripsThroughRealShell"] = received
                terminal.configureTextEncoding("ASCII"); terminal.sendUserText("☃")
                checks["unrepresentableInputExplainsEncodingFailure"] = terminal.lastEncodingError?.contains("UTF-8") == true
                pane.stop(); completion(checks)
            }
        }
    }
    static func profileChecks(completion: @escaping ([String:Bool])->Void) {
        var checks: [String:Bool] = [:]
        let folder = Configuration.url.deletingLastPathComponent().appendingPathComponent("profile-fixtures",isDirectory:true)
        let app = App(); app.profileDirectory = folder; app.config = Configuration(); app.config.advanced.loginShell = false; app.config.advanced.environment["ZDOTDIR"] = Configuration.url.deletingLastPathComponent().path
        let originalDocument = try? Data(contentsOf:Configuration.url)
        var cool = app.config; cool.theme = "moth-dark"; cool.fontSize = 13; cool.window.opacity = 0.82; cool.cursor.shape = "bar"; cool.closeOnExit = false; cool.advanced.workingDirectory = Configuration.url.deletingLastPathComponent().path; cool.advanced.environment["MOTH_PROFILE"] = "cool"
        var warm = app.config; warm.theme = "moth-light"; warm.fontName = "IBMPlexMono"; warm.fontSize = 17; warm.window.opacity = 1; warm.cursor.shape = "underline"; warm.advanced.environment["MOTH_PROFILE"] = "warm"
        var first = TerminalProfile(name:"Cool Work",configuration:cool), second = TerminalProfile(name:"Warm Notes",configuration:warm)
        var watcher: ProfilesWatcher?
        func finish() {
            watcher = nil
            for controller in app.windows { controller.stop(); controller.window?.close() }
            app.appearancePanel?.window?.close(); app.appearancePanel = nil
            if let originalDocument { try? originalDocument.write(to:Configuration.url,options:.atomic) }
            try? FileManager.default.removeItem(at:folder)
            completion(checks)
        }
        do {
            try ProfileStore.save(first,base:app.config,in:folder); try ProfileStore.save(second,base:app.config,in:folder); app.reloadProfiles()
            checks["profilesPersistAppearanceAndSessionDefaults"] = app.profiles.count == 2 && app.profile(first.id)?.applying(to:app.config).cursor.shape == "bar" && app.profile(first.id)?.workingDirectory == cool.advanced.workingDirectory && app.profile(first.id)?.environment["MOTH_PROFILE"] == "cool" && app.profile(first.id)?.closeOnExit == false
            app.openWindow(profileID:first.id); let left = app.active!
            app.openWindow(profileID:second.id); let right = app.active!
            let leftPID = left.workspace.active.terminal.process.shellPid, rightPID = right.workspace.active.terminal.process.shellPid
            left.workspace.active.terminal.sendUserText("printf 'PROFILE_LEFT=%s\\nPROFILE_CWD=%s\\n' \"$MOTH_PROFILE\" \"$PWD\"\r")
            right.workspace.active.terminal.sendUserText("printf 'PROFILE_RIGHT=%s\\n' \"$MOTH_PROFILE\"\r")
            checks["differentProfilesCoexistInIndependentWindows"] = left.config.theme == "moth-dark" && right.config.theme == "moth-light" && left.workspace.active.terminal.font.pointSize == 13 && right.workspace.active.terminal.font.pointSize == 17 && left.workspace.active.terminal.font.fontName != right.workspace.active.terminal.font.fontName
            var variable = warm
            variable.fontName = "WumpusMonoProVF"
            let weightKey = variable.fontName+"/wght"
            variable.typography.variations[weightKey] = 300
            let light = TerminalProfile(name:"Light",configuration:variable)
            variable.typography.variations[weightKey] = 700
            variable.typography.morphProfiles = true
            let heavy = TerminalProfile(name:"Heavy",configuration:variable)
            try ProfileStore.save(light,base:app.config,in:folder)
            try ProfileStore.save(heavy,base:app.config,in:folder)
            app.reloadProfiles()
            func switchTo(_ id:String) {
                let menu = NSMenuItem()
                menu.representedObject = id
                app.assignWindowProfile(menu)
            }
            func currentWeight() -> Double? {
                FontTypography.axes(right.workspace.active.terminal.font).first(where:{$0.tag == "wght"})?.current
            }
            switchTo(light.id)
            checks["savedProfileLight"] = currentWeight() == 300
            switchTo(heavy.id)
            RunLoop.current.run(until:Date().addingTimeInterval(0.4))
            checks["savedProfileHeavy"] = currentWeight() == 700 && right.profileID == heavy.id
            switchTo(light.id)
            checks["savedProfileReturn"] = currentWeight() == 300 && right.workspace.active.terminal.process.shellPid == rightPID
            switchTo(second.id)
            try ProfileStore.remove(light.id,in:folder)
            try ProfileStore.remove(heavy.id,in:folder)
            app.reloadProfiles()
            // Compare actual renderer configuration, not just the stored profile.
            checks["profileColoursAndFontsReachEachTerminal"] = left.workspace.active.terminal.nativeForegroundColor == cool.colors.1 && right.workspace.active.terminal.nativeForegroundColor == warm.colors.1 && leftPID != rightPID
            let picker = AppearancePanel(application:app); app.appearancePanel = picker; picker.selectProfile(first.id)
            _ = picker.commit { $0.fontSize = 15; $0.typography.lineHeight = 1.2 }
            let savedFirst = try ProfileStore.load(ProfileStore.url(first.id,in:folder),base:app.config)
            checks["editingProfileLeavesDefaultAndOtherProfileUnchanged"] = left.workspace.active.terminal.font.pointSize == 15 && right.workspace.active.terminal.font.pointSize == 17 && app.config.fontSize == 14 && savedFirst.fontSize == 15
            picker.tabs.selectTabViewItem(withIdentifier:"Profiles"); picker.showWindow(nil); picker.window?.contentView?.layoutSubtreeIfNeeded()
            if let root = picker.window?.contentView,let bitmap = root.bitmapImageRepForCachingDisplay(in:root.bounds) {
                root.cacheDisplay(in:root.bounds,to:bitmap)
                try? bitmap.representation(using:.png,properties:[:])?.write(to:Configuration.url.deletingLastPathComponent().appendingPathComponent("ProfilesEditorPreview.png"))
                let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!).deletingLastPathComponent()
                try? bitmap.representation(using:.png,properties:[:])?.write(to:output.appendingPathComponent("ProfilesEditorPreview.png"))
            }
            checks["profileEditsPreserveRunningShells"] = left.workspace.active.terminal.process.shellPid == leftPID && right.workspace.active.terminal.process.shellPid == rightPID
            let layout = try SavedWindowLayout.capture(left,name:"Profile layout")
            let data = try JSONEncoder().encode(layout), restored = try JSONDecoder().decode(SavedWindowLayout.self,from:data)
            checks["savedLayoutsRetainProfileIdentity"] = restored.profileID == first.id
            app.config.defaultProfileID = second.id; app.newWindow(nil); let defaultWindow = app.active!
            checks["newWindowsUseSelectedDefaultProfile"] = defaultWindow.profileID == second.id && defaultWindow.config.fontSize == 17
            defaultWindow.stop(); defaultWindow.window?.close()
            // Rename keeps IDs stable, including already-open windows and saved layouts.
            first = app.profile(first.id)!; first.name = "Cool Renamed"; try ProfileStore.save(first,base:app.config,in:folder); app.reloadProfiles(); app.applyAppearance()
            checks["profileRenameKeepsOpenWindowsAndIdentity"] = left.profileID == first.id && left.profileSnapshot?.name == "Cool Renamed" && restored.profileID == left.profileID
            var painted = first; painted.palette = Configuration.Palette(background:"111111",foreground:"EEEEEE",accent:"AA88FF"); painted.environment["REMOVE_ME"] = "yes"
            try ProfileStore.save(painted,base:app.config,in:folder); painted.palette = nil; painted.environment.removeValue(forKey:"REMOVE_ME"); try ProfileStore.save(painted,base:app.config,in:folder)
            let cleared = try ProfileStore.load(ProfileStore.url(first.id,in:folder),base:app.config)
            checks["profileOverridesCanReturnToDefaults"] = cleared.palette == nil && cleared.environment["REMOVE_ME"] == nil
            // Invalid edits retain the last valid profile, rather than changing its windows.
            try Data("not valid [ toml".utf8).write(to:ProfileStore.url(first.id,in:folder)); app.reloadProfiles(); app.applyAppearance()
            checks["malformedProfileKeepsLastValidWindowSettings"] = app.profileError != nil && left.config.fontSize == 15 && right.config.fontSize == 17
            try ProfileStore.save(second,base:app.config,in:folder)
            try FileManager.default.removeItem(at:ProfileStore.url(first.id,in:folder)); try ProfileStore.save(first,base:app.config,in:folder); app.reloadProfiles()
            watcher = ProfilesWatcher(directory:folder); watcher?.changed = { app.reloadProfiles(); app.applyAppearance() }
            var changed = first; changed.fontSize = 19
            // In-place replacement has the same byte count; timestamps must retain subsecond precision.
            let file = ProfileStore.url(first.id,in:folder), old = try String(contentsOf:file), next = old.replacingOccurrences(of:"fontSize = 15.0",with:"fontSize = 19.0")
            try next.write(to:file,atomically:false,encoding:.utf8)
            waitFor({ left.config.fontSize == 19 },timeout:2) { reloaded in
                checks["profileFilesReloadInPlaceWithoutAffectingOtherWindows"] = reloaded && right.config.fontSize == 17 && left.workspace.active.terminal.process.shellPid == leftPID
                let leftText = left.workspace.active.terminal.getTerminal().exportPlainText(), rightText = right.workspace.active.terminal.getTerminal().exportPlainText()
                checks["profileEnvironmentReachesIndependentShells"] = leftText.components(separatedBy:"\n").contains("PROFILE_LEFT=cool") && rightText.components(separatedBy:"\n").contains("PROFILE_RIGHT=warm")
                let cwd = leftText.components(separatedBy:"\n").first { $0.hasPrefix("PROFILE_CWD=") } ?? ""
                checks["profileStartingDirectoryReachesShell"] = URL(fileURLWithPath:String(cwd.dropFirst("PROFILE_CWD=".count))).resolvingSymlinksInPath().path == URL(fileURLWithPath:cool.advanced.workingDirectory).resolvingSymlinksInPath().path
                right.window?.makeKeyAndOrderFront(nil)
                let selection = NSMenuItem(); selection.representedObject = first.id; app.assignWindowProfile(selection)
                checks["assigningWindowProfilePreservesPTYAndAppliesAppearance"] = right.profileID == first.id && right.config.fontSize == 19 && right.workspace.active.terminal.font.pointSize == 19 && right.workspace.active.terminal.process.shellPid == rightPID
                let activeItem = NSMenuItem(title:"Cool",action:#selector(App.assignWindowProfile(_:)),keyEquivalent:""); activeItem.representedObject = first.id
                checks["windowProfileMenuChecksCurrentProfile"] = app.validateMenuItem(activeItem) && activeItem.state == .on
                do {
                    try ProfileStore.remove(first.id,in:folder); app.reloadProfiles(); app.applyAppearance()
                    checks["deletingProfileKeepsExistingWindowAndShell"] = app.profile(first.id) == nil && left.config.fontSize == 19 && left.workspace.active.terminal.process.shellPid == leftPID && left.workspace.active.terminal.process.running
                    checks["profileDeletionCreatesBackup"] = ((try? FileManager.default.contentsOfDirectory(atPath:folder.path)) ?? []).contains { $0.hasPrefix(first.id+".toml.before-delete-") }
                    right.window?.makeKeyAndOrderFront(nil); right.zoomFontSize = 25; right.applyAppearance()
                    app.changeActiveSettings { $0.fontSize = 20 }
                    checks["detachedProfileEditsDoNotOverwriteDefaultOrOtherWindows"] = right.config.fontSize == 20 && app.config.fontSize == 14 && left.config.fontSize == 19 && right.workspace.active.terminal.process.shellPid == rightPID
                    checks["fontSettingsReplaceTransientWindowZoom"] = right.zoomFontSize == nil && right.workspace.active.terminal.font.pointSize == 20

                } catch { checks["deletingProfileKeepsExistingWindowAndShell"] = false }
                finish()
            }
        } catch { print("Profile checks:",error); checks["profilesPersistAppearanceAndSessionDefaults"] = false; finish() }
    }

    static func sessionExitChecks(completion: @escaping ([String:Bool])->Void) {
        var checks: [String:Bool] = [:]
        let app = App(), retainedApp = App(), fastApp = App()
        for target in [app,retainedApp,fastApp] {
            target.config = Configuration(); target.config.advanced.loginShell = false
            target.config.advanced.environment["ZDOTDIR"] = Configuration.url.deletingLastPathComponent().path
        }
        retainedApp.config.closeOnExit = false
        checks["sessionsCloseOnExitByDefault"] = Configuration().closeOnExit
        let path = Configuration.url.deletingLastPathComponent().appendingPathComponent("exit-preferences.toml")
        do { try Configuration.save(retainedApp.config,to:path); checks["keepExitedSessionsPreferenceRoundTrips"] = try !Configuration.load(from:path).closeOnExit } catch { checks["keepExitedSessionsPreferenceRoundTrips"] = false }
        app.newWindow(nil); let solo = app.active!, soloPane = app.active!.workspace.active!
        app.newWindow(nil); let split = app.active!, splitWS = split.workspace
        let splitExit = splitWS.active!
        splitWS.split(vertical:true,config:app.config)
        let splitSurvivor = splitWS.active!, splitPID = splitWS.active!.terminal.process.shellPid
        app.newWindow(nil); let tabs = app.active!, tabExit = tabs.workspace.active!
        tabs.newTab(nil); let selectedTab = tabs.workspace, tabPID = tabs.workspace.active!.terminal.process.shellPid
        app.newWindow(nil); let failed = app.active!, failedPane = app.active!.workspace.active!
        retainedApp.newWindow(nil); let retained = retainedApp.active!, retainedPane = retainedApp.active!.workspace.active!
        fastApp.config.shell = "/usr/bin/false"; fastApp.newWindow(nil)
        let ready = [soloPane,splitExit,splitSurvivor,tabExit,selectedTab.active!,failedPane,retainedPane]
        ready.forEach { $0.terminal.send(txt:"printf 'EXIT_READY\\n'\r") }
        func wait(_ condition: @escaping ()->Bool,deadline: TimeInterval,_ done: @escaping (Bool)->Void) {
            if condition() { done(true) }
            else if ProcessInfo.processInfo.systemUptime >= deadline { done(false) }
            else { DispatchQueue.main.asyncAfter(deadline:.now()+0.03) { wait(condition,deadline:deadline,done) } }
        }
        func cleanup() {
            for target in [app,retainedApp,fastApp] { for controller in target.windows { controller.stop(); controller.window?.close() } }
            completion(checks)
        }
        wait({ ready.allSatisfy { $0.terminal.getTerminal().exportPlainText().components(separatedBy:"\n").contains("EXIT_READY") } },deadline:ProcessInfo.processInfo.systemUptime+3) { isReady in
            checks["ordinaryCommandCompletionKeepsWindowOpen"] = isReady && app.windows.contains(where: { $0 === solo }) && soloPane.terminal.process.running
            soloPane.terminal.send(data:[4]); splitExit.terminal.send(data:[4]); tabExit.terminal.send(data:[4])
            failedPane.terminal.send(txt:"exit 7\r"); retainedPane.terminal.send(txt:"printf 'KEEP_EXIT_OUTPUT\\n'; exit 7\r")
            wait({ soloPane.ended && splitExit.ended && tabExit.ended && failedPane.ended && retainedPane.ended && retainedPane.title.hasPrefix("Exited ·") && retainedPane.terminal.getTerminal().exportPlainText().contains("KEEP_EXIT_OUTPUT") && fastApp.windows.isEmpty && !app.windows.contains(where: { $0 === solo }) && !app.windows.contains(where: { $0 === failed }) && splitWS.panes.count == 1 && tabs.workspaces.count == 1 },deadline:ProcessInfo.processInfo.systemUptime+3) { _ in
                checks["controlDClosesLastSessionWindow"] = soloPane.ended && !app.windows.contains(where: { $0 === solo }) && solo.window?.isVisible == false
                checks["exitedSplitCollapsesWithoutChangingActivePane"] = splitExit.ended && splitWS.panes.count == 1 && splitWS.active === splitSurvivor && splitSurvivor.terminal.process.running && splitSurvivor.terminal.process.shellPid == splitPID && splitWS.root.subviews.first === splitSurvivor
                checks["exitedBackgroundTabKeepsSelectedSession"] = tabExit.ended && tabs.workspaces.count == 1 && tabs.workspace === selectedTab && selectedTab.active.terminal.process.running && selectedTab.active.terminal.process.shellPid == tabPID
                checks["nonzeroExitClosesSession"] = failedPane.ended && !app.windows.contains(where: { $0 === failed })
                checks["immediateProcessExitClosesWindow"] = fastApp.windows.isEmpty
                checks["keepOpenRetainsOutputAndExitStatus"] = retainedPane.ended && retainedApp.windows.contains(where: { $0 === retained }) && retainedPane.title.hasPrefix("Exited ·") && retainedPane.terminal.getTerminal().exportPlainText().contains("KEEP_EXIT_OUTPUT")
                let exitTitle = retainedPane.title
                retainedPane.setTerminalTitle(source:retainedPane.terminal,title:"Late shell title")
                checks["exitedSessionTitleSurvivesLateShellUpdates"] = retainedPane.title == exitTitle
                cleanup()
            }
        }
    }

    static func wordNavigationPTYChecks(completion:@escaping ([String:Bool])->Void) {
        var config=Configuration();config.shell="/bin/zsh";config.advanced.loginShell=false
        config.advanced.environment["ZDOTDIR"]=Configuration.url.deletingLastPathComponent().path
        let pane=Pane(config:config,start:true),terminal=pane.terminal
        terminal.sendUserText("bindkey -e; printf '\\nMOTH_WORD_READY\\n'\r")
        waitFor({terminal.getTerminal().exportPlainText().components(separatedBy:"\n").contains("MOTH_WORD_READY")}){ ready in
            guard ready else {pane.stop();completion(["optionArrowsNavigateRealZshWords":false]);return}
            terminal.sendUserText("printf '%s\\n' MOTH_WORD_tail")
            func arrow(_ characters:String,_ code:UInt16){
                let event=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[.option,.function,.numericPad],timestamp:0,windowNumber:0,context:nil,characters:characters,charactersIgnoringModifiers:characters,isARepeat:false,keyCode:code)!
                terminal.keyDown(with:event)
            }
            arrow("\u{f702}",123);terminal.sendUserText("nav-")
            arrow("\u{f703}",124);terminal.sendUserText("-ok\r")
            waitFor({terminal.getTerminal().exportPlainText().components(separatedBy:"\n").contains("nav-MOTH_WORD_tail-ok")}){ passed in
                pane.stop();completion(["optionArrowsNavigateRealZshWords":passed])
            }
        }
    }

    static func macroPTYChecks(completion: @escaping ([String:Bool])->Void) {
        var checks: [String:Bool] = [:]
        let folder = Configuration.url.deletingLastPathComponent(), logs = folder.appendingPathComponent("output-logs")
        try! FileManager.default.createDirectory(at:logs,withIntermediateDirectories:true)
        var config = Configuration(); config.shell = "/bin/zsh"; config.advanced.loginShell = false; config.advanced.workingDirectory = folder.path; config.advanced.environment = ["MOTH_ADVANCED_TEST":"works","ZDOTDIR":folder.path]; config.advanced.logDirectory = logs.path
        let pane = Pane(config:config,start:true), terminal = pane.terminal, recorder = MacroRecorder.shared, player = MacroPlayer()
        terminal.send(txt:"printf 'MOTH_ENV=%s\\nMOTH_CWD=%s\\n' \"$MOTH_ADVANCED_TEST\" \"$PWD\"\r")
        DispatchQueue.main.asyncAfter(deadline:.now()+0.5) {
            let output = terminal.getTerminal().exportPlainText()
            let cwdLine = output.components(separatedBy:"\n").first { $0.hasPrefix("MOTH_CWD=") } ?? ""
            let actual = URL(fileURLWithPath:String(cwdLine.dropFirst("MOTH_CWD=".count))).standardizedFileURL.resolvingSymlinksInPath().path
            let expected = folder.standardizedFileURL.resolvingSymlinksInPath().path
            checks["advancedEnvironmentAndDirectoryReachPTY"] = output.contains("MOTH_ENV=works") && actual == expected
            if actual != expected { print("Directory comparison:",actual.debugDescription,expected.debugDescription) }
            if checks["advancedEnvironmentAndDirectoryReachPTY"] == false { print("Advanced PTY output:",output.debugDescription) }
            recorder.start(terminal)
            terminal.insertText("printf 'MOTH_RECORDED_PTY_OK\\n'",replacementRange:NSRange(location:NSNotFound,length:0))
            for (characters,code) in [("\u{f702}",UInt16(123)),("\u{f703}",UInt16(124)),("\r",UInt16(36))] {
                let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:0,context:nil,characters:characters,charactersIgnoringModifiers:characters,isARepeat:false,keyCode:code)!
                terminal.keyDown(with:event)
            }
            let macro = recorder.finish()
            checks["recordedMacroIncludesArrowAndReturnKeys"] = macro.keys.joined().contains("\u{1b}[") && macro.keys.joined().contains("\r")
            waitFor({ terminal.getTerminal().exportPlainText().components(separatedBy:"\n").contains("MOTH_RECORDED_PTY_OK") }) { originalRan in
            checks["recordedMacroOriginalExecutesBeforeReplay"] = originalRan
            player.play(macro,in:terminal)
            DispatchQueue.main.asyncAfter(deadline:.now()+0.6) {
                let lines = terminal.getTerminal().exportPlainText().components(separatedBy:"\n")
                checks["recordedMacroReplaysInRealShell"] = lines.filter { $0 == "MOTH_RECORDED_PTY_OK" }.count >= 2
                if checks["recordedMacroReplaysInRealShell"] == false { print("Recorded PTY output:",lines,"keys:",macro.keys.map(\.debugDescription)) }
                var snippet = Configuration.Macro(); snippet.text = "printf 'MOTH_SNIPPET_PTY_OK\\n'"; snippet.submit = true
                player.play(snippet,in:terminal)
                var cancelled = Configuration.Macro(); cancelled.keys = ["printf 'MOTH_CANCELLED_PTY\\n'\r"]; cancelled.delays = [0.3]
                player.play(cancelled,in:terminal); player.stop()
                DispatchQueue.main.asyncAfter(deadline:.now()+0.5) {
                    let text = terminal.getTerminal().exportPlainText(), lines = text.components(separatedBy:"\n")
                    checks["snippetMacroExecutesWhenSubmitEnabled"] = lines.contains("MOTH_SNIPPET_PTY_OK")
                    checks["macroPlaybackCancellationStopsPendingKeys"] = !lines.contains("MOTH_CANCELLED_PTY")
                    let sessions = (try? FileManager.default.contentsOfDirectory(at:logs,includingPropertiesForKeys:nil)) ?? []
                    checks["advancedOutputLoggingCreatesPerPaneFiles"] = sessions.contains { ((try? FileManager.default.contentsOfDirectory(at:$0,includingPropertiesForKeys:nil)) ?? []).contains { ((try? Data(contentsOf:$0))?.count ?? 0) > 0 } }
                    pane.stop(); recorder.cancel(); player.stop(); wordNavigationPTYChecks { navigation in checks.merge(navigation){_,new in new}; completion(checks) }
                }
            }
            }
        }
    }

    static func alternateHistoryChecks(into checks: inout [String: Bool]) {
        let pane = Pane(config: Configuration(), start: false), view = pane.terminal
        view.feed(text: "\u{1b}[?1049h" + (0..<100).map { "ALT_HISTORY_\($0)\r\n" }.joined())
        let bottom = view.getTerminal().buffer.yDisp
        view.handleScrollWheel(deltaY: 3, precise: false, at: CGPoint(x: 50,y: 50))
        let position = view.getTerminal().buffer.yDisp
        checks["alternateHistoryEnabledByDefault"] = view.canScroll && position < bottom
        view.feed(text: "ADDITIONAL_OUTPUT\r\n")
        checks["outputDoesNotPullReaderOutOfHistory"] = view.getTerminal().buffer.yDisp == position
        view.scroll(toPosition: 1); let live = view.getTerminal().buffer.yDisp
        view.feed(text: "LIVE_OUTPUT\r\n")
        checks["scrollingToBottomResumesFollowingOutput"] = view.getTerminal().buffer.yDisp > live
        var config = Configuration(); config.alternateScreenScrollback = false; pane.apply(config)
        checks["alternateHistoryCanBeDisabledLive"] = !view.canScroll && view.getTerminal().buffer.yDisp == 0
    }

    static func appearanceFeatureChecks(app: App, into checks: inout [String: Bool]) {
        let saved = app.config
        var config = Configuration(); config.background.style = "solid"; config.cursor.animation = "noblink"
        config.background.paint.colors = ["FF0000", "0000FF"]; config.background.paint.type = "linear"; config.background.paint.angle = 0
        config.window.borderPaint = config.background.paint; config.cursor.paint = config.background.paint
        let path = Configuration.url.deletingLastPathComponent().appendingPathComponent("gradient-probe.toml")
        do {
            try Configuration.save(config, to: path); let loaded = try Configuration.load(from: path)
            checks["gradientConfigRoundTrips"] = loaded.cursor.paint.colors == config.cursor.paint.colors && loaded.window.borderPaint.type == "linear" && loaded.background.paint.angle == 0
            let legacy = try Configuration.document(config).replacingOccurrences(of: "type = \"linear\"", with: "type = \"radial\"")
            try Data(legacy.utf8).write(to: path)
            let migrated = try Configuration.expandFile(at: path)
            let persisted = try String(contentsOf: path)
            checks["legacyRadialPaintMigratesWithoutLosingColours"] = [migrated.window.borderPaint, migrated.background.paint, migrated.cursor.paint].allSatisfy { $0.type == "linear" && $0.colors == config.background.paint.colors && $0.angle == 0 } && !persisted.contains("type = \"radial\"")

            try Data("[background]\nstyle = 'custom'\ncolors = ['112233', '445566']\n".utf8).write(to: path)
            let custom = try Configuration.expandFile(at: path)
            checks["legacyCustomEffectMigratesToBackgroundColours"] = custom.background.style == "flow" && custom.background.paint.type == "linear" && custom.background.paint.colors == ["112233", "445566"] && custom.background.effectColors == ["112233", "445566"]
            checks["legacyBackgroundPaletteRemovedFromSavedConfig"] = try TOMLDocument.parse(String(contentsOf: path))["background"]?["colors"] == nil && FileManager.default.fileExists(atPath: path.appendingPathExtension("before-background-palette").path)
            try Data("[background]\nstyle = 'fire'\nintensity = 0.6\nspeed = 1.2\n".utf8).write(to: path)
            let formerPreset = try Configuration.expandFile(at: path)
            checks["legacyPresetBecomesSingleBackground"] = formerPreset.background.style == "flow" && formerPreset.background.resolvedColors == Configuration.Background.legacyPalettes["fire"]! && formerPreset.background.intensity == 0.6 && formerPreset.background.speed == 1.2

        } catch { checks["gradientConfigRoundTrips"] = false; checks["legacyRadialPaintMigratesWithoutLosingColours"] = false; checks["legacyCustomEffectMigratesToBackgroundColours"] = false }
        let background = FlowBackgroundView(frame: NSRect(x: 0, y: 0, width: 200, height: 100)); background.apply(config); background.layoutSubtreeIfNeeded()
        func pixels(_ layer: CALayer) -> NSBitmapImageRep {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            layer.render(in: NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext); return bitmap
        }
        let linear = pixels(background.tint)
        checks["linearBackgroundPaintRenders"] = (linear.colorAt(x: 10, y: 50)?.redComponent ?? 0) > 0.8 && (linear.colorAt(x: 190, y: 50)?.blueComponent ?? 0) > 0.8
        checks["gradientBorderClipsToNativeCorners"] = background.borderPaintLayer.mask?.borderWidth == CGFloat(config.window.borderWidth) && background.borderPaintLayer.mask?.cornerRadius == background.layer?.cornerRadius
        let borderPixels = pixels(background.borderPaintLayer)
        let borderLeft = borderPixels.colorAt(x: 0, y: 50), borderRight = borderPixels.colorAt(x: 199, y: 50)
        checks["gradientBorderOnlyPaintsOutline"] = (borderPixels.colorAt(x: 100, y: 50)?.alphaComponent ?? 1) < 0.01 && (borderLeft?.redComponent ?? 0) > (borderLeft?.blueComponent ?? 1) && (borderRight?.blueComponent ?? 0) > (borderRight?.redComponent ?? 1)
        for mode in ["flow"] {
            var active = Configuration(); active.background.style = mode; active.background.intensity = 1
            active.background.effectColors = ["FF0000", "FF0000"]
            let animated = FlowBackgroundView(frame:NSRect(x:0,y:0,width:200,height:100))
            let host = NSWindow(contentRect:animated.frame,styleMask:[.borderless],backing:.buffered,defer:false); host.isReleasedWhenClosed = false; host.contentView = animated; host.orderFront(nil)
            animated.apply(active); animated.layoutSubtreeIfNeeded()
            let red = pixels(animated.backgroundSurface.layer!).colorAt(x: 100,y: 50)!.usingColorSpace(.sRGB)!
            active.background.effectColors = ["0000FF", "0000FF"]; animated.apply(active)
            let blue = pixels(animated.backgroundSurface.layer!).colorAt(x: 100,y: 50)!.usingColorSpace(.sRGB)!
            checks["\(mode)PaletteEditsChangeAnimatedField"] = red.redComponent-blue.redComponent > 0.18 && blue.blueComponent-red.blueComponent > 0.18
            host.orderOut(nil)
        }
        var layered = Configuration(); layered.background.style = "aurora"; layered.background.paint.colors = ["FF0000"]
        let field = FlowBackgroundView(frame: NSRect(x: 0,y: 0,width: 200,height: 100)); field.apply(layered)
        let first = pixels(field.layer!).colorAt(x: 100,y: 50)!.usingColorSpace(.sRGB)!
        layered.background.paint.colors = ["0000FF"]; field.apply(layered)
        let second = pixels(field.layer!).colorAt(x: 100,y: 50)!.usingColorSpace(.sRGB)!
        checks["plainPaintDoesNotTintAnimatedPreset"] = abs(first.redComponent-second.redComponent) < 0.01 && abs(first.blueComponent-second.blueComponent) < 0.01
        layered.background.effectColors = ["123456", "ABCDEF"]; layered.background.intensity = 0.65; layered.background.speed = 1.7
        do {
            try Configuration.save(layered, to: path); let loaded = try Configuration.load(from: path)
            checks["effectPaletteRoundTripsWithStrengthAndSpeed"] = loaded.background.effectColors == ["123456", "ABCDEF"] && loaded.background.intensity == 0.65 && loaded.background.speed == 1.7
        } catch { checks["effectPaletteRoundTripsWithStrengthAndSpeed"] = false }
        let pane = Pane(config: config, start: false)
        checks["gradientBackgroundLeavesTerminalTransparent"] = pane.terminal.nativeBackgroundColor.alphaComponent == (NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0)
        let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 300,height: 140), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = pane; pane.layoutSubtreeIfNeeded()
        pane.terminal.caretViewTracksFocus = false; pane.terminal.feed(text: " \r")
        if let caret = pane.terminal.subviews.first(where: { String(describing: type(of: $0)) == "CaretView" }), let layer = caret.layer {
            let bitmap = makeBitmap(for: caret); let context = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext; context.scaleBy(x: 2, y: 2)
            (caret as? CALayerDelegate)?.draw?(layer, in: context)
            let left = bitmap.colorAt(x: 1, y: bitmap.pixelsHigh/2), right = bitmap.colorAt(x: bitmap.pixelsWide-2, y: bitmap.pixelsHigh/2)
            checks["gradientCursorRenders"] = (left?.redComponent ?? 0) > 0.7 && (right?.blueComponent ?? 0) > 0.7
        } else { checks["gradientCursorRenders"] = false }
        window.close()
        var invalid = config; invalid.cursor.paint.type = "unknown"
        do { try invalid.validate(); checks["invalidPaintRejected"] = false } catch { checks["invalidPaintRejected"] = true }
        app.config.bell.mode = "visual"; app.config.bell.badge = true; app.active?.workspace.active.apply(app.config)
        let bellWorkspace = app.active?.workspace, originalBellHandler = bellWorkspace?.bell
        bellWorkspace?.bell = { [weak app] in app?.recordBell(appIsActive: false) }
        app.clearBellBadge(nil); bellWorkspace?.active.terminal.feed(text: "\u{7}\u{7}\u{7}")
        checks["bellBadgeCountsEvenRateLimitedBells"] = app.bellCount == 3 && NSApp.dockTile.badgeLabel == "3"
        bellWorkspace?.bell = originalBellHandler
        app.recordBell(appIsActive: true)
        checks["foregroundBellClearsAccumulatedBadge"] = app.bellCount == 0 && NSApp.dockTile.badgeLabel == nil
        for _ in 0..<3 { app.recordBell(appIsActive: true) }
        checks["foregroundBellsDoNotAccumulateBadge"] = app.bellCount == 0 && NSApp.dockTile.badgeLabel == nil
        app.recordBell(appIsActive: false)
        checks["backgroundBellsResumeBadgeCount"] = app.bellCount == 1 && NSApp.dockTile.badgeLabel == "1"
        app.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        checks["bellBadgeClearsWhenAppActivated"] = app.bellCount == 0 && NSApp.dockTile.badgeLabel == nil
        app.config.bell.badge = false; app.active?.workspace.active.apply(app.config); app.active?.workspace.active.terminal.feed(text: "\u{7}")
        checks["bellBadgeCanBeDisabled"] = app.bellCount == 0
        checks["runtimeAppIconIsLoaded"] = NSApp.applicationIconImage?.representations.contains(where: { $0.pixelsWide >= 128 }) == true
        app.config = saved; app.applyAppearance(); app.clearBellBadge(nil)
    }

    static func resetShortcutChecks(app: App, into checks: inout [String: Bool]) {
        let host = app.active!, terminal = host.workspace.active.terminal, pid = host.workspace.active.terminal.process.shellPid
        terminal.feed(text: "RESET_PROBE\u{1b}[?1049h\u{1b}[?1000h")
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: host.window!.windowNumber, context: nil, characters: "r", charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15)!
        host.window?.makeKeyAndOrderFront(nil)
        app.buildMenu()
        let handled = NSApp.mainMenu?.performKeyEquivalent(with: event) == true
        checks["commandRResetsWithoutRestartingShell"] = handled && !terminal.getTerminal().isCurrentBufferAlternate && terminal.getTerminal().mouseMode == .off && terminal.process.shellPid == pid && terminal.process.running && terminal.getTerminal().find("RESET_PROBE").matches.isEmpty
        if checks["commandRResetsWithoutRestartingShell"] == false { print("Reset probe: pid=\(pid), handled=\(handled), alternate=\(terminal.getTerminal().isCurrentBufferAlternate), mouse=\(terminal.getTerminal().mouseMode), pidSame=\(terminal.process.shellPid == pid), running=\(terminal.process.running), remaining=\(terminal.getTerminal().find("RESET_PROBE").matches.count)") }

    }

    static func inverseVideoChecks(into checks: inout [String:Bool]) {
        for mode in ["solid","flow","opacity"] {
            var config = Configuration(); config.theme = "moth-dark"; config.background.style = mode == "flow" ? "flow" : "solid"
            if mode == "opacity" { config.window.opacity = 0.4 }
            let pane = Pane(config:config,start:false), terminal = pane.terminal
            terminal.setFrameSize(NSSize(width:420,height:180))
            terminal.feed(text:"\u{1b}[7m  %CPU  \u{1b}[27m   \r\n\u{1b}[38;2;220;40;60;7m  RED   \u{1b}[0m   \r\n\u{1b}[48;2;40;80;220;7m  BLUE  \u{1b}[0m   \r\n\u{1b}[38;2;40;200;100;48;2;130;40;170;7m  BOTH  \u{1b}[0m   \r\n    ")
            let bitmap = makeBitmap(for:terminal); draw(terminal,into:bitmap)
            let width = terminal.caretFrame.width, height = terminal.caretFrame.height
            func matches(_ color: NSColor?,_ expected: NSColor) -> Bool {
                guard let a = color?.usingColorSpace(.sRGB),let b = expected.usingColorSpace(.sRGB) else { return false }
                return a.alphaComponent > 0.99 && abs(a.redComponent-b.redComponent) < 0.025 && abs(a.greenComponent-b.greenComponent) < 0.025 && abs(a.blueComponent-b.blueComponent) < 0.025
            }
            let backgrounds = [config.colors.1,NSColor.hex("DC283C"),config.colors.1,NSColor.hex("28C864")]
            let foregrounds = [config.colors.0,config.colors.0,NSColor.hex("2850DC"),NSColor.hex("8228AA")]
            var padded = true, textVisible = true
            for row in 0..<4 {
                let y = Int((Double(row)+0.5)*height*2)
                for column in [0,1,7] { padded = padded && matches(bitmap.colorAt(x:Int((Double(column)+0.5)*width*2),y:y),backgrounds[row]) }
                var count = 0
                for y in Int(Double(row)*height*2)..<Int(Double(row+1)*height*2) {
                    for x in Int(2*width*2)..<Int(6*width*2) { if matches(bitmap.colorAt(x:x,y:y),foregrounds[row]) { count += 1 } }
                }
                textVisible = textVisible && count > 12
            }
            checks["inverseVideoFillsPadding_"+mode] = padded
            checks["inverseVideoSwapsDefaultAndExplicitTextColours_"+mode] = textVisible
            if mode != "solid" {
                let afterReset = bitmap.colorAt(x:Int(9.5*width*2),y:Int(height))
                checks["inverseResetRestoresTransparentCanvas_"+mode] = (afterReset?.alphaComponent ?? 1) < 0.01
            }
            if mode == "flow",let png = bitmap.representation(using:.png,properties:[:]) {
                let folder = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!).deletingLastPathComponent()
                try? png.write(to:folder.appendingPathComponent("InverseVideoPreview.png"))
            }
        }

        var config = Configuration()
        config.background.style = "flow"
        let pane = Pane(config: config, start: false)
        let terminal = pane.terminal
        terminal.setFrameSize(NSSize(width: 420, height: 180))
        let width = terminal.caretFrame.width
        let height = terminal.caretFrame.height
        let columns = terminal.getTerminal().cols
        let gridEdge = CGFloat(columns) * width
        terminal.feed(text: String(repeating: "x", count: columns - 6)
            + "\u{1b}[7m[Classified]\u{1b}[27m\r\n> ")
        let bitmap = makeBitmap(for: terminal)
        draw(terminal, into: bitmap)
        let rowCenter = Int(height)
        let lastCell = bitmap.colorAt(x: Int((gridEdge - width / 2) * 2), y: rowCenter)
        let gutter = bitmap.colorAt(x: Int((gridEdge + 2) * 2), y: rowCenter)
        checks["wrappedInverseVideoStopsAtGridEdge"] =
            (lastCell?.alphaComponent ?? 0) > 0.99 && (gutter?.alphaComponent ?? 1) < 0.01

        terminal.setFrameSize(NSSize(width: 420 + 12 * width, height: 180))
        let matches = terminal.getTerminal().find("[Classified]").matches
        checks["wrappedInverseVideoReflowsOntoOneRow"] =
            matches.count == 1 && matches[0].startRow == matches[0].endRow
    }

    static func typographyChecks(app: App,into checks: inout [String:Bool]) {
        let saved = app.config, host = app.active!, pane = app.active!.workspace.active!
        let pid = pane.terminal.process.shellPid
        defer { app.config = saved; app.applyAppearance() }
        var config = Configuration(); config.fontName = "JetBrainsMonoNFM-Regular"
        app.config = config; app.applyAppearance(); host.content.layoutSubtreeIfNeeded()
        let natural = pane.terminal.caretFrame.size, rows = pane.terminal.getTerminal().rows, cols = pane.terminal.getTerminal().cols
        pane.terminal.feed(text:"\u{1b}[?1000h")
        config.typography.lineHeight = 1.5; config.typography.characterSpacing = 1.25
        config.typography.ligatures = true; config.typography.antialias = false; config.typography.features = ["zero":1,"ss01":1]
        app.config = config; app.applyAppearance(); host.content.layoutSubtreeIfNeeded()
        let expanded = pane.terminal.caretFrame.size
        checks["typographyResizesGridAndCursor"] = expanded.height >= natural.height*1.45 && abs(expanded.width-natural.width-1.25) < 0.01 && pane.terminal.getTerminal().rows < rows && pane.terminal.getTerminal().cols < cols
        checks["liveTypographyKeepsShellAndTerminalModes"] = pane.terminal.process.shellPid == pid && pane.terminal.process.running && pane.terminal.getTerminal().mouseMode != .off
        pane.terminal.feed(text:"\u{1b}[?1000l")
        func glyphs(_ text: String,_ config: Configuration) -> [CGGlyph] {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string:text,attributes:[.font:FontTypography.font(config),.ligature:config.typography.ligatures ? 1 : 0]))
            return (CTLineGetGlyphRuns(line) as! [CTRun]).flatMap { run in
                var values = [CGGlyph](repeating:0,count:CTRunGetGlyphCount(run)); CTRunGetGlyphs(run,CFRange(),&values); return values
            }
        }
        var plain = config; plain.typography = Configuration.Typography()
        checks["programmingLigaturesChangeActualShaping"] = glyphs("-> != ===",plain) != glyphs("-> != ===",config)
        var zeroOff = config; zeroOff.typography.features["zero"] = 0
        checks["openTypeZeroChangesActualGlyph"] = glyphs("0",zeroOff) != glyphs("0",config)
        checks["openTypeFeaturesDiscoveredFromFont"] = FontTypography.supportedTags(NSFont(name:config.fontName,size:14)!).contains("calt")
        let path = Configuration.url.deletingLastPathComponent().appendingPathComponent("typography-fixture.toml")
        do { try Configuration.save(config,to:path); checks["typographyTOMLRoundTrip"] = try Configuration.load(from:path).typography == config.typography } catch { checks["typographyTOMLRoundTrip"] = false }
        for (name,value) in [("lineHeight",0.2),("characterSpacing",-1.0)] {
            var invalid = config
            if name == "lineHeight" { invalid.typography.lineHeight = value } else { invalid.typography.characterSpacing = value }
            do { try invalid.validate(); checks["invalidTypographyRejected_"+name] = false } catch { checks["invalidTypographyRejected_"+name] = true }
        }
        var invalid = config; invalid.typography.features = ["not-a-tag":1]
        do { try invalid.validate(); checks["invalidOpenTypeTagRejected"] = false } catch { checks["invalidOpenTypeTagRejected"] = true }
        do {
            for (name,text) in [("table","[typography.features]\nzero = 1 # keep this note\nss01 = 1\n"),("inline","[typography]\nfeatures = { zero = 1, ss01 = 1 }\n")] {
                try Data(text.utf8).write(to:path)
                var reset = config; reset.typography = Configuration.Typography(); try Configuration.save(reset,to:path)
                checks["resetTypographyRemovesOverrides_"+name] = try Configuration.load(from:path).typography.features.isEmpty
            }
        } catch { print("Reset typography:",error); checks["resetTypographyRemovesOverrides_table"] = false }
        let rendered = Pane(config:plain,start:false); rendered.terminal.setFrameSize(NSSize(width:500,height:120))
        rendered.terminal.feed(text:"-> != === 0O 1lI")
        let before = makeBitmap(for:rendered.terminal); draw(rendered.terminal,into:before)
        var shaped = plain; shaped.typography.ligatures = true; shaped.typography.features["zero"] = 1
        rendered.apply(shaped)
        let after = makeBitmap(for:rendered.terminal); draw(rendered.terminal,into:after)
        checks["typographyChangesNativeRenderedPixels"] = Data(bytes:before.bitmapData!,count:before.bytesPerRow*before.pixelsHigh) != Data(bytes:after.bitmapData!,count:after.bytesPerRow*after.pixelsHigh)
        checks["ligaturesKeepOriginalTextAndCursorColumns"] = rendered.terminal.getTerminal().getLine(row:0)?.translateToString(trimRight:true) == "-> != === 0O 1lI" && rendered.terminal.getTerminal().buffer.x == 16
        func edgeCount(_ antialias: Bool) -> Int {
            var c = plain; c.typography.antialias = antialias; rendered.apply(c)
            rendered.terminal.nativeBackgroundColor = .clear; rendered.terminal.nativeForegroundColor = .white
            let bitmap = makeBitmap(for:rendered.terminal); draw(rendered.terminal,into:bitmap)
            let bytes = bitmap.bitmapData!
            return stride(from:3,to:bitmap.bytesPerRow*bitmap.pixelsHigh,by:4).reduce(0) { $0+((bytes[$1] > 0 && bytes[$1] < 255) ? 1 : 0) }
        }
        let smoothEdges = edgeCount(true), hardEdges = edgeCount(false)
        checks["antialiasToggleChangesRenderedGlyphEdges"] = smoothEdges > 20 && hardEdges == 0
        if checks["antialiasToggleChangesRenderedGlyphEdges"] != true { print("Antialias edges:",smoothEdges,hardEdges) }

    }

    static func preferenceResetChecks(into checks: inout [String:Bool]) {
        let folder = Configuration.url.deletingLastPathComponent().appendingPathComponent("reset-fixture")
        do {
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:folder) }
            let path = folder.appendingPathComponent("config.toml")
            var custom = Configuration(); custom.fontSize = 23; custom.window.opacity = 0.3
            try Configuration.save(custom,to:path)
            let original = try Data(contentsOf:path)
            let (_,backup) = try Configuration.resetPreferences(at:path)
            let restored = try Configuration.load(from:path)
            checks["resetPreferencesBacksUpExactConfig"] = try backup.map { try Data(contentsOf:$0) == original } ?? false
            checks["resetPreferencesRestoresFactoryDefaults"] = try Configuration.document(restored) == Configuration.document(Configuration())
            let malformed = Data("not valid [ toml".utf8); try malformed.write(to:path)
            let (_,recovery) = try Configuration.resetPreferences(at:path)
            checks["resetCanRecoverMalformedConfig"] = try recovery.map { try Data(contentsOf:$0) == malformed } == true && Configuration.load(from:path).fontSize == Configuration().fontSize
        } catch { print("Reset preferences checks:",error); checks["resetPreferencesRestoresFactoryDefaults"] = false }
    }

    static func commandFileChecks(_ app: App) {
        var checks = [String:Bool]()
        commandLineInstallerChecks(into: &checks)
        let installer = NSMenuItem(title: "", action: #selector(App.installCommandLineTool(_:)), keyEquivalent: "")
        checks["validationCannotInstallCLI"] = !app.validateMenuItem(installer)
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let script = root.appendingPathComponent("a '$(touch injected)' ; test.command")
        func finish() {
            app.windows.forEach { $0.stop() }
            try? manager.removeItem(at: root)
            let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!
            try! JSONSerialization.data(withJSONObject: checks).write(to: URL(fileURLWithPath: output))
            exit(checks.values.allSatisfy { $0 } ? 0 : 1)
        }
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: false)
            try Data("#!/bin/sh\nprintf success > result\n".utf8).write(to: script)
            checks["rejectsNonExecutable"] = (try? App.validateScript(script)) == nil
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            try App.validateScript(script)
            let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String:Any]]
            checks["declaresCommandFiles"] = types?.contains {
                $0["CFBundleTypeExtensions"] as? [String] == ["command"] && $0["LSHandlerRank"] as? String == "Alternate"
            } == true
            if CommandLine.arguments.contains("--check-registration") {
                checks["registeredForCommandFiles"] = NSWorkspace.shared.urlsForApplications(toOpen: script).contains {
                    $0.resolvingSymlinksInPath().path == Bundle.main.bundleURL.resolvingSymlinksInPath().path
                }
            }
            let other = root.appendingPathComponent("other.sh")
            try manager.copyItem(at: script, to: other)
            checks["rejectsOtherExtensions"] = (try? App.validateScript(other)) == nil
            let directory = root.appendingPathComponent("folder.command")
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            checks["rejectsDirectory"] = (try? App.validateScript(directory)) == nil
            let count = app.windows.count
            func respond(_ response: NSApplication.ModalResponse) {
                let timer = Timer(timeInterval: 0.1, repeats: false) { _ in NSApp.stopModal(withCode: response) }
                RunLoop.main.add(timer, forMode: .modalPanel)
                app.application(NSApp, open: [script])
            }
            respond(.alertFirstButtonReturn)
            checks["cancelDoesNotLaunch"] = app.windows.count == count
            respond(.alertSecondButtonReturn)
            let deadline = Date().addingTimeInterval(5)
            func checkExit() {
                if app.windows.last?.workspace.active.ended != true && Date() < deadline {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: checkExit)
                    return
                }
                checks["retainsExitedScript"] = app.windows.count == count + 1 && app.windows.last?.workspace.active.ended == true
                checks["runsInContainingDirectory"] = (try? String(contentsOf: root.appendingPathComponent("result"), encoding: .utf8)) == "success"
                checks["literalScriptPath"] = !manager.fileExists(atPath: root.appendingPathComponent("injected").path)
                finish()
            }
            checkExit()
        } catch { print(error); checks["scriptSetup"] = false; finish() }
    }

    static func commandLineInstallerChecks(into checks: inout [String:Bool]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("moth-installer-"+UUID().uuidString)
        let directory = root.appendingPathComponent("bin with 'quotes")
        let executable = root.appendingPathComponent("Moth's App.app/Contents/MacOS/Moth")
        defer { try? FileManager.default.removeItem(at:root) }
        do {
            try FileManager.default.createDirectory(at:executable.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data("#!/bin/sh\nprintf 'moth-test\\n'\n".utf8).write(to:executable)
            try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:executable.path)
            let destination = directory.appendingPathComponent("moth")
            var authorized = false
            func install(_ source: URL) throws { try CommandLineToolInstaller.install(executable:source,directory:directory) { _ in authorized = true; throw Configuration.invalid("Test must not request administrator authorization.") } }
            try install(executable)
            checks["cliInstallerCreatesLinkWithQuotedPaths"] = try FileManager.default.destinationOfSymbolicLink(atPath:destination.path) == executable.path
            try install(executable)
            checks["cliInstallerIsIdempotentWithoutAuthorization"] = !authorized
            let replacement = root.appendingPathComponent("New Moth.app/Contents/MacOS/Moth")
            try FileManager.default.createDirectory(at:replacement.deletingLastPathComponent(),withIntermediateDirectories:true)
            try FileManager.default.copyItem(at:executable,to:replacement)
            try install(replacement)
            checks["cliInstallerUpdatesExistingMothLink"] = try FileManager.default.destinationOfSymbolicLink(atPath:destination.path) == replacement.path
            try FileManager.default.removeItem(at:destination)
            try Data("keep this tool".utf8).write(to:destination)
            checks["cliInstallerPreservesExistingFiles"] = (try? install(executable)) == nil && (try? String(contentsOf:destination,encoding:.utf8)) == "keep this tool"
            try FileManager.default.removeItem(at:destination)
            try FileManager.default.createSymbolicLink(atPath:destination.path,withDestinationPath:"/another/tool")
            checks["cliInstallerPreservesForeignSymlinks"] = (try? install(executable)) == nil && (try? FileManager.default.destinationOfSymbolicLink(atPath:destination.path)) == "/another/tool"
            checks["mothMenuOffersCLIInstaller"] = NSApp.mainMenu?.items.first(where: { $0.title == "Moth" })?.submenu?.items.contains(where: { $0.action == #selector(App.installCommandLineTool(_:)) }) == true
        } catch { print("CLI installer check:",error); checks["cliInstallerSucceeds"] = false }
    }
    static func paneControlChecks(into checks: inout [String:Bool]) {
        commandLineInstallerChecks(into:&checks)
        let ids = (0..<3).map { _ in UUID().uuidString }
        let sessionTab = SavedTab(root:.split(vertical:true,fraction:0.4,first:.pane,second:.split(vertical:false,fraction:0.5,first:.pane,second:.pane)),activePane:1,sessions:ids)
        let pruned = sessionTab.removingSessions([ids[1]])
        checks["detachedRecoveryPruningPreservesRemainingSessions"] = pruned?.sessions == [ids[0],ids[2]] && pruned?.activePane == 1 && pruned?.root.paneCount == 2
        checks["detachedRecoveryPruningRemovesEmptyTabs"] = sessionTab.removingSessions(Set(ids)) == nil
        do {
            let (request,path) = try PaneControl.directoryRequest([".","--socket","/tmp/probe.sock"],environment:[:])
            checks["mothDotResolvesCallersDirectory"] = request.command == "open-window" && request.directory == FileManager.default.currentDirectoryPath && path == "/tmp/probe.sock"
            checks["mothDirectoryRejectsFiles"] = (try? PaneControl.validatedDirectory("/bin/sh")) == nil
            checks["mothDirectoryRejectsMissingPaths"] = (try? PaneControl.validatedDirectory("/moth-no-such-directory-"+UUID().uuidString)) == nil
            checks["mothDirectoryRejectsMultiplePaths"] = (try? PaneControl.directoryRequest([".","."],environment:[:])) == nil
        } catch { checks["mothDirectoryArgumentsSucceed"] = false }
        do {
            let (request,path) = try PaneControl.parse(["send-text","--pane","abc","--submit","--","mosh rf -- htop"],environment:["MOTH_SOCKET":"/tmp/probe.sock"])
            checks["paneCLIParsesLiteralTextAndSubmit"] = request.command == "send-text" && request.pane == "abc" && request.text == "mosh rf -- htop" && request.submit == true && path == "/tmp/probe.sock"
            let (resize,_) = try PaneControl.parse(["resize-pane","--width-percent","60"],environment:["MOTH_PANE_ID":"own"])
            checks["paneCLIParsesResizeAndOwnPane"] = resize.width == 0.6 && resize.pane == "own"
            checks["paneCLIEncodesNamedControlKeys"] = try PaneControl.keyBytes(["Enter","C-c","Tab","Escape","Backspace"]) == [13,3,9,27,127]
        } catch { checks["paneCLIParsesValidArguments"] = false }
        for args in [["send-text","--submit","--submit","--","x"],["resize-pane","--width-percent","nan"],["resize-pane","--height-percent","101"],["broadcast","--on","--off"],["get-text","--submit"],["send-text","--","one","two"]] {
            checks["paneCLIRejectsInvalidArguments_"+args.joined(separator:"_")] = (try? PaneControl.parse(args,environment:[:])) == nil
        }
        let saved = SavedTab(root:.split(vertical:true,fraction:0.25,first:.pane,second:.split(vertical:true,fraction:0.7,first:.pane,second:.pane)),activePane:0)
        let workspace = Workspace(config:Configuration(),startProcesses:false,saved:saved)
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1400,height:800),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false; window.contentView = workspace.root; workspace.root.layoutSubtreeIfNeeded(); workspace.applyRestoredGeometry()
        defer { workspace.stop(); window.close() }
        let panes = workspace.orderedPanes
        do {
            try workspace.equalPanes(axis:"width")
            let widths = panes.map { $0.frame.width }
            checks["equalPaneWidthsAccountForNestedSplits"] = (widths.max()! - widths.min()!) < 2
            try workspace.resizePane(panes[0],width:0.6,height:nil)
            checks["resizePaneSetsRequestedSplitShare"] = abs(panes[0].frame.width/(workspace.root.bounds.width-1)-0.6) < 0.01
            try workspace.resizePane(panes[0],width:0.05,height:nil)
            checks["resizePaneRespectsMinimumSubtreeSize"] = panes.allSatisfy { $0.frame.width >= $0.minimumPaneSize.width-1 }
            checks["resizeRejectsMissingAxis"] = (try? workspace.resizePane(panes[0],width:nil,height:0.5)) == nil
            checks["equalPanesRejectsUnknownAxis"] = (try? workspace.equalPanes(axis:"diagonal")) == nil
        } catch { print("Pane geometry check:",error); checks["paneGeometryCommandsSucceed"] = false }
    }
    static func paneInputChecks(into checks: inout [String:Bool]) {
        let saved = SavedTab(root:.split(vertical:true,fraction:0.5,first:.pane,second:.split(vertical:false,fraction:0.5,first:.pane,second:.pane)),activePane:0)
        let workspace = Workspace(config:Configuration(),startProcesses:false,saved:saved)
        let other = Workspace(config:Configuration(),startProcesses:false)
        let panes = workspace.orderedPanes + other.orderedPanes
        var received = Array(repeating:[UInt8](),count:panes.count)
        for (index,pane) in panes.enumerated() {
            pane.terminal.process.attachExternal(shellPID:0,send:{ received[index].append(contentsOf:$0) },resize:{ _,_ in },terminate:{})
        }
        defer { workspace.stop(); other.stop() }
        func clear() { received = Array(repeating:[],count:panes.count) }
        func text(_ index: Int) -> String { String(decoding:received[index],as:UTF8.self) }
        let source = panes[0].terminal
        source.insertText("solo",replacementRange:NSRange(location:0,length:0))
        checks["paneInputIsIsolatedByDefault"] = text(0) == "solo" && received.dropFirst().allSatisfy(\.isEmpty)
        clear(); workspace.setBroadcastingInput(true)
        source.insertText("shared",replacementRange:NSRange(location:0,length:0))
        checks["broadcastInputReachesEachTabPaneOnce"] = (0..<3).allSatisfy { text($0) == "shared" } && received[3].isEmpty
        clear()
        let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.control,timestamp:0,windowNumber:0,context:nil,characters:"c",charactersIgnoringModifiers:"c",isARepeat:false,keyCode:8)!
        source.keyDown(with:event)
        checks["broadcastIncludesControlKeys"] = (0..<3).allSatisfy { received[$0] == [3] } && received[3].isEmpty
        clear(); source.feed(text:"\u{1b}[5n")
        checks["terminalRepliesStayInTheirOwnPane"] = !received[0].isEmpty && received.dropFirst().allSatisfy(\.isEmpty)
        clear(); panes[1].terminal.feed(text:"\u{1b}[?2004h")
        source.sendUserPaste("one\ntwo",submit:true)
        checks["broadcastPasteHonoursEachPanesPasteMode"] = text(0) == "one\rtwo\r" && text(1) == "\u{1b}[200~one\rtwo\u{1b}[201~\r" && text(2) == "one\rtwo\r" && received[3].isEmpty
        clear(); var macro = Configuration.Macro(); macro.text = "macro"; macro.submit = true
        MacroPlayer().play(macro,in:source)
        checks["textMacrosBroadcastOnceWithPerPanePasteMode"] = text(0) == "macro\r" && text(1) == "\u{1b}[200~macro\u{1b}[201~\r" && text(2) == "macro\r" && received[3].isEmpty
        clear(); panes[1].terminal.sendPaneText("target",submit:false)
        checks["targetedSendDoesNotBroadcastOrChangeFocus"] = text(1) == "\u{1b}[200~target\u{1b}[201~" && received[0].isEmpty && received[2].isEmpty && workspace.active === panes[0]
        clear(); panes[2].terminal.readOnly = true; source.sendUserText("x")
        checks["broadcastSkipsReadOnlyPanes"] = text(0) == "x" && text(1) == "x" && received[2].isEmpty
        panes[2].terminal.readOnly = false
        clear(); panes[1].terminal.replayingSession = true; source.sendUserText("y")
        checks["broadcastSkipsRestoringPanes"] = text(0) == "y" && received[1].isEmpty && text(2) == "y"
        panes[1].terminal.replayingSession = false
        clear(); panes[1].terminal.configureTextEncoding("ISO-8859-1"); source.sendUserText("é")
        checks["broadcastUsesDestinationTextEncoding"] = received[0] == Array("é".utf8) && received[1] == [0xe9] && received[2] == Array("é".utf8)
        clear()
        checks["targetedSendRejectsUnencodableTextWithoutReturn"] = !panes[1].terminal.sendPaneText("😀",submit:true) && received.allSatisfy(\.isEmpty)
        clear(); workspace.active = panes[1]; panes[1].terminal.sendUserText("focus")
        checks["broadcastFollowsActivePane"] = (0..<3).allSatisfy { text($0) == "focus" }
        clear(); workspace.setBroadcastingInput(false); panes[1].terminal.sendUserText("off")
        checks["broadcastStopsImmediately"] = received[0].isEmpty && text(1) == "off" && received[2].isEmpty
        workspace.setBroadcastingInput(true); workspace.detach(panes[2]); clear()
        panes[2].terminal.sendUserText("detached")
        checks["detachedPaneCannotBroadcastToOldTab"] = received[0].isEmpty && received[1].isEmpty && text(2) == "detached"
        workspace.detach(panes[0])
        checks["broadcastTurnsOffWithOnePane"] = !workspace.broadcastingInput
        panes[0].stop(); panes[2].stop()
    }
    static func keyboardInputChecks(into checks: inout [String:Bool]) {
        let shortcutField = ShortcutCaptureField()
        var shortcutChanges = 0; shortcutField.onCapture = { shortcutChanges += 1 }
        func captureShortcut(_ characters: String,_ code: UInt16,_ flags: NSEvent.ModifierFlags) -> Bool {
            shortcutField.capture(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,windowNumber:0,context:nil,characters:characters,charactersIgnoringModifiers:characters,isARepeat:false,keyCode:code)!)
        }
        checks["shortcutFieldCapturesCommandCombo"] = captureShortcut("k",40,[.command,.option]) && shortcutField.stringValue == "cmd+alt+k"
        checks["shortcutFieldCapturesShiftReturn"] = captureShortcut("\r",36,[.command,.shift]) && shortcutField.stringValue == "cmd+shift+return"
        checks["shortcutFieldLeavesNormalTypingAlone"] = !captureShortcut("a",0,[]) && shortcutField.stringValue == "cmd+shift+return"
        checks["shortcutFieldDeleteClearsAndNotifies"] = captureShortcut("\u{7f}",51,[]) && shortcutField.stringValue.isEmpty && shortcutChanges == 3
        let shortcutWindow = NSWindow(contentRect:NSRect(x:0,y:0,width:340,height:80),styleMask:[.titled],backing:.buffered,defer:false)
        shortcutWindow.isReleasedWhenClosed = false; shortcutField.frame = NSRect(x:20,y:25,width:300,height:24)
        shortcutWindow.contentView?.addSubview(shortcutField); shortcutWindow.makeKeyAndOrderFront(nil); shortcutField.selectText(nil)
        _ = captureShortcut("n",45,[.command,.shift])
        checks["shortcutCaptureUpdatesActiveFieldEditor"] = shortcutField.stringValue == "cmd+shift+n" && (shortcutField.currentEditor() as? NSTextView)?.string == "cmd+shift+n"
        shortcutWindow.close()


        paneInputChecks(into:&checks)
        paneControlChecks(into:&checks)
        let defaults = Configuration(), pane = Pane(config:Configuration(),start:false)
        let terminal = pane.terminal, recorder = MacroRecorder.shared
        func input(_ characters:String, raw:String, meta:Bool, code:UInt16 = 20, flags:NSEvent.ModifierFlags = .option) -> String {
            terminal.optionAsMetaKey = meta
            recorder.start(terminal)
            let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,windowNumber:0,context:nil,characters:characters,charactersIgnoringModifiers:raw,isARepeat:false,keyCode:code)!
            terminal.keyDown(with:event)
            return recorder.finish().keys.joined()
        }
        func held(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = [], expected: String) -> Bool {
            terminal.optionAsMetaKey = false;recorder.start(terminal)
            for index in 0..<12 {
                let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:Double(index)/30,windowNumber:0,context:nil,characters:characters,charactersIgnoringModifiers:characters,isARepeat:index > 0,keyCode:code)!
                terminal.keyDown(with:event)
            }
            return recorder.finish().keys.joined() == String(repeating:expected,count:12)
        }
        checks["heldKeysFollowMacOSByDefault"] = !defaults.alwaysRepeatHeldKeys && terminal.pressAndHoldShowsAccentMenu && terminal.selectedRange().location != NSNotFound
        terminal.feed(text:"abc")
        checks["accentMenuUsesTerminalCaret"] = terminal.selectedRange() == NSRange(location:3,length:0)
        do {
            var repeatConfig = defaults; repeatConfig.alwaysRepeatHeldKeys = true
            let decoded = try TOMLDecoder().decode(Configuration.self,from:Configuration.document(repeatConfig))
            checks["heldKeyPreferenceRoundTrips"] = decoded.alwaysRepeatHeldKeys
            let legacy = try TOMLDecoder().decode(Configuration.self,from:"optionAsMeta = false")
            checks["legacyConfigFollowsMacOSHeldKeys"] = !legacy.alwaysRepeatHeldKeys
            let profile = TerminalProfile(name:"Repeat",configuration:repeatConfig)
            let restored = try JSONDecoder().decode(TerminalProfile.self,from:JSONEncoder().encode(profile))
            checks["profileRetainsHeldKeyPreference"] = restored.applying(to:defaults).alwaysRepeatHeldKeys
            pane.apply(repeatConfig)
            checks["heldKeyOverrideAppliesToExistingPane"] = !terminal.pressAndHoldShowsAccentMenu && terminal.selectedRange().location != NSNotFound
            pane.apply(defaults)
            checks["heldKeyOverrideCanBeDisabled"] = terminal.pressAndHoldShowsAccentMenu && terminal.selectedRange().location != NSNotFound
        } catch { checks["heldKeyPreferenceRoundTrips"] = false }
        terminal.alwaysRepeatHeldKeys = true
        checks["heldLetterDeliversEveryRepeat"] = held("a",code:0,expected:"a")
        for (letter,code): (String,UInt16) in [("j",38),("q",12),("x",7),("s",1)] {
            checks["held_\(letter)_DeliversEveryRepeat"] = held(letter,code:code,expected:letter)
        }
        checks["heldShiftLetterDeliversEveryRepeat"] = held("A",code:0,flags:.shift,expected:"A")
        checks["heldSpaceDeliversEveryRepeat"] = held(" ",code:49,expected:" ")
        checks["heldBackspaceDeliversEveryRepeat"] = held("\u{7f}",code:51,expected:"\u{7f}")
        checks["heldArrowDeliversEveryRepeat"] = held("\u{f703}",code:124,flags:[.function,.numericPad],expected:"\u{1b}[C")
        checks["heldControlKeyDeliversEveryRepeat"] = held("d",code:2,flags:.control,expected:"\u{4}")
        func key(_ text: String, code: UInt16 = 0, repeatKey: Bool = false) -> NSEvent {
            NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:0,context:nil,
                characters:text,charactersIgnoringModifiers:text,isARepeat:repeatKey,keyCode:code)!
        }
        // Simulate AppKit swallowing repeats. The override must still deliver
        // every committed letter, and the default must leave AppKit in control.
        for (letter,code): (String,UInt16) in [("a",0),("j",38),("q",12),("x",7),("s",1)] {
            let capture = KeyboardRepeatCaptureView(frame:.zero)
            capture.keyDown(with:key(letter,code:code))
            capture.keyDown(with:key(letter,code:code,repeatKey:true))
            checks["system_\(letter)_repeatStaysWithAppKit"] = capture.pressAndHoldShowsAccentMenu && capture.interpretedKeyDowns == 2 && capture.sent == Array(letter.utf8)
            capture.alwaysRepeatHeldKeys = true
            capture.keyDown(with:key(letter,code:code))
            for _ in 0..<11 { capture.keyDown(with:key(letter,code:code,repeatKey:true)) }
            checks["forced_\(letter)_repeatsBypassAppKit"] = capture.interpretedKeyDowns == 3 && capture.sent == Array(String(repeating:letter,count:13).utf8)
            capture.alwaysRepeatHeldKeys = false
            capture.keyDown(with:key(letter,code:code,repeatKey:true))
            checks["system_\(letter)_restoresAppKitOnToggle"] = capture.interpretedKeyDowns == 4
        }
        let mismatch = KeyboardRepeatCaptureView(frame:.zero); mismatch.alwaysRepeatHeldKeys = true
        mismatch.keyDown(with:key("a")); mismatch.keyDown(with:key("á",repeatKey:true))
        checks["mismatchedRepeatTextStaysWithAppKit"] = mismatch.interpretedKeyDowns == 2
        let composing = KeyboardRepeatCaptureView(frame:.zero); composing.alwaysRepeatHeldKeys = true
        composing.keyDown(with:key("a"))
        composing.setMarkedText("a",selectedRange:NSRange(location:1,length:0),replacementRange:NSRange(location:NSNotFound,length:0))
        composing.keyDown(with:key("a",repeatKey:true))
        checks["composingRepeatTextStaysWithAppKit"] = composing.interpretedKeyDowns == 2
        composing.insertText("é",replacementRange:NSRange(location:NSNotFound,length:0)); composing.unmarkText()
        checks["composingRepeatCommitsOnlyComposedText"] = composing.sent == Array("aé".utf8)
        let noCommit = KeyboardRepeatCaptureView(frame:.zero); noCommit.alwaysRepeatHeldKeys = true; noCommit.commitsInitialText = false
        noCommit.keyDown(with:key("a")); noCommit.keyDown(with:key("a",repeatKey:true))
        checks["uncommittedRepeatStaysWithAppKit"] = noCommit.interpretedKeyDowns == 2 && noCommit.sent.isEmpty
        checks["nativeOptionTypingIsDefault"] = !defaults.optionAsMeta && !pane.terminal.optionAsMetaKey
        checks["britishOptionThreeSendsHash"] = input("#",raw:"3",meta:false) == "#"
        checks["nativeOptionTypingPreservesLayoutCharacters"] = input("€",raw:"2",meta:false) == "€"
        checks["nativeOptionSymbolsUseMacOSInput"] = [("π","p",UInt16(35)),("®","r",UInt16(15)),("©","g",UInt16(5)),("ø","o",UInt16(31))].allSatisfy { input($0.0,raw:$0.1,meta:false,code:$0.2) == $0.0 }
        checks["ordinaryArrowsRetainCursorMovement"] = input("\u{f702}",raw:"\u{f702}",meta:false,code:123,flags:[.function,.numericPad]) == "\u{1b}[D" && input("\u{f703}",raw:"\u{f703}",meta:false,code:124,flags:[.function,.numericPad]) == "\u{1b}[C"
        recorder.start(terminal)
        terminal.setMarkedText("´",selectedRange:NSRange(location:1,length:0),replacementRange:NSRange(location:NSNotFound,length:0))
        terminal.insertText("é",replacementRange:NSRange(location:NSNotFound,length:0));terminal.unmarkText()
        checks["composedTextSendsOnlyCommittedCharacter"] = recorder.finish().keys.joined() == "é"

        checks["explicitOptionMetaStillSendsEscape"] = input("#",raw:"3",meta:true) == "\u{1b}3"
        for meta in [false,true] {
            checks["optionLeftMovesByWord_meta_\(meta)"] = input("\u{f702}",raw:"\u{f702}",meta:meta,code:123) == "\u{1b}b"
            checks["optionRightMovesByWord_meta_\(meta)"] = input("\u{f703}",raw:"\u{f703}",meta:meta,code:124) == "\u{1b}f"
        }
        pane.stop()
    }

    static func keyboardSoundChecks(app: App, into checks: inout [String:Bool]) {
        var config = Configuration()
        checks["keyboardSoundsQuietAndOffByDefault"] = !config.keyboardSound.enabled && config.keyboardSound.volume == 0.12
        let path = Configuration.url.deletingLastPathComponent().appendingPathComponent("typing-sounds.toml")
        config.keyboardSound.musical = true
        config.keyboardSound.enabled = true; config.keyboardSound.style = "notes"; config.keyboardSound.key = "F#"; config.keyboardSound.mode = "locrian"; config.keyboardSound.volume = 0.08; config.keyboardSound.pattern = "descending"; config.keyboardSound.reverb = 0.42
        do { try Configuration.save(config,to:path); let loaded = try Configuration.load(from:path); checks["keyboardSoundSettingsRoundTrip"] = loaded.keyboardSound.enabled && loaded.keyboardSound.style == "notes" && loaded.keyboardSound.key == "F#" && loaded.keyboardSound.mode == "locrian" && loaded.keyboardSound.volume == 0.08 && loaded.keyboardSound.pattern == "descending" && loaded.keyboardSound.reverb == 0.42 && loaded.keyboardSound.musical } catch { checks["keyboardSoundSettingsRoundTrip"] = false }
        var bounded = true,distinct = Set<String>()
        for style in Configuration.keyboardSoundStyles {
            let samples = KeyboardSoundPlayer.samples(style:style,midi:64)
            bounded = bounded && samples.allSatisfy { $0.isFinite && abs($0) < 0.3 } && samples.first == 0 && abs(samples.last ?? 1) < 0.001 && samples.contains { abs($0) > 0.05 }
            distinct.insert(samples.prefix(200).map { String(format:"%.4f",$0) }.joined())
        }
        checks["builtInTypingSoundsAreDistinctAndFadeQuietly"] = bounded && distinct.count == Configuration.keyboardSoundStyles.count && distinct.count >= 8
        checks["musicalNotesFollowSelectedKeyAndMode"] = KeyboardSoundPlayer.midiNotes(config.keyboardSound) == [66,67,69,71,72,74,76]
        checks["allSevenMusicalModesAvailable"] = Configuration.musicalModes.count == 7 && Configuration.musicalModes.allSatisfy { $0.1.count == 7 && $0.1.first == 0 && Set($0.1).count == 7 }
        func event(_ text: String, flags: NSEvent.ModifierFlags = []) -> NSEvent { NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,windowNumber:app.active!.window!.windowNumber,context:nil,characters:text,charactersIgnoringModifiers:text,isARepeat:false,keyCode:0)! }
        checks["typingSoundIgnoresShortcutsAndNavigation"] = KeyboardSoundPlayer.shouldPlay(event("a")) && KeyboardSoundPlayer.shouldPlay(event("é",flags:.option)) && !KeyboardSoundPlayer.shouldPlay(event("v",flags:.command)) && !KeyboardSoundPlayer.shouldPlay(event("c",flags:.control)) && !KeyboardSoundPlayer.shouldPlay(event("\u{f700}"))
        let player = KeyboardSoundPlayer.shared
        var audio = config.keyboardSound; audio.volume = 0.001
        let scheduled = player.scheduledCount
        let pane = Pane(config:config,start:false); pane.terminal.keyboardSound = audio
        pane.terminal.keyDown(with:event("a"))
        checks["terminalTypingSchedulesNativeAudio"] = player.scheduledCount == scheduled+1
        player.stop()
        pane.terminal.readOnly = true; pane.terminal.keyDown(with:event("a"))
        checks["terminalPreviewsStaySilent"] = player.scheduledCount == scheduled+1
        audio.enabled = false
        checks["disabledTypingSoundsNeverScheduleAudio"] = !player.play(audio) && player.scheduledCount == scheduled+1
        let saved = app.config
        app.config.keyboardSound.enabled = false; app.buildMenu()
        let toggle = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[.command,.option],timestamp:0,windowNumber:app.active!.window!.windowNumber,context:nil,characters:"k",charactersIgnoringModifiers:"k",isARepeat:false,keyCode:40)!
        let handled = NSApp.mainMenu?.performKeyEquivalent(with:toggle) == true
        checks["keyboardSoundsToggleWithCommandOptionK"] = handled && app.config.keyboardSound.enabled && (try? Configuration.load().keyboardSound.enabled) == true
        app.toggleKeyboardSounds(nil)
        checks["keyboardSoundsToggleOffAndSave"] = !app.config.keyboardSound.enabled && (try? Configuration.load().keyboardSound.enabled) == false
        app.config = saved; app.persistAppearance(); player.stop()
        var phrase = config.keyboardSound
        phrase.pattern = "ascending"
        var ascending = KeyboardNoteSequence()
        checks["ascendingPatternWalksScaleAndWraps"] = (0..<8).map { _ in ascending.next(phrase) } == [66,67,69,71,72,74,76,66]
        phrase.pattern = "descending"; var descending = KeyboardNoteSequence()
        checks["descendingPatternWalksScaleAndWraps"] = (0..<9).map { _ in descending.next(phrase) } == [78,76,74,72,71,69,67,66,78]
        var descendingPhrase = phrase; descendingPhrase.key = "C"; descendingPhrase.mode = "ionian"
        var ionianDescending = KeyboardNoteSequence()
        checks["descendingIonianRunsTonicToTonic"] = (0..<9).map { _ in ionianDescending.next(descendingPhrase) } == [72,71,69,67,65,64,62,60,72]
        descendingPhrase.mode = "locrian"
        checks["changingDescendingModeRestartsAtUpperTonic"] = ionianDescending.next(descendingPhrase) == 72
        var locrianDescending = KeyboardNoteSequence()
        checks["descendingLocrianRunsTonicToTonic"] = (0..<9).map { _ in locrianDescending.next(descendingPhrase) } == [72,70,68,66,65,63,61,60,72]
        var allDescending = true
        for key in Configuration.musicalKeys {
            for mode in Configuration.musicalModes {
                descendingPhrase.key = key; descendingPhrase.mode = mode.0
                var sequence = KeyboardNoteSequence()
                let root = 60+Configuration.musicalKeys.firstIndex(of:key)!
                let expected = [root+12]+mode.1.reversed().map { root+$0 }
                allDescending = (0..<64).allSatisfy { sequence.next(descendingPhrase) == expected[$0 % 8] } && allDescending
            }
        }
        checks["descendingAllKeysAndModesRepeatCompleteOctaves"] = allDescending
        phrase.pattern = "arpeggiating"; var arpeggio = KeyboardNoteSequence()
        checks["arpeggioUsesModalChordTonesAndReturns"] = (0..<7).map { _ in arpeggio.next(phrase) } == [66,69,72,76,72,69,66]
        phrase.pattern = "random"; var random = KeyboardNoteSequence()
        checks["randomPatternChoosesOnlyScaleNotes"] = (0..<7).map { i in random.next(phrase,randomIndex:{i}) } == [66,67,69,71,72,74,76]
        phrase.key = "C"; phrase.mode = "ionian"; phrase.pattern = "ascending"
        checks["changingScaleBeginsNewPhrase"] = ascending.next(phrase) == 60
        var allPitched = true
        for style in Configuration.keyboardSoundStyles {
            player.stop(); var sound = config.keyboardSound; sound.style = style; sound.pattern = "ascending"; sound.volume = 0.001
            allPitched = player.play(sound,preview:true) && player.lastMIDI == 66 && player.play(sound,preview:true) && player.lastMIDI == 67 && allPitched
        }
        checks["everySoundUsesTheChosenMusicalSequence"] = allPitched
        var wet = config.keyboardSound; wet.reverb = 0.77; player.update(wet)
        checks["reverbSliderControlsNativeEffectMix"] = abs(player.reverbMix-77) < 0.001 && player.routesThroughReverb
        wet.reverb = 0; player.update(wet)
        checks["reverbCanBeCompletelyDry"] = player.reverbMix == 0
        player.stop()
        do {
            var sound = Configuration.KeyboardSound(); sound.style = "bells"; sound.volume = 1; sound.reverb = 0.6
            let baselinePlayer = KeyboardSoundPlayer(), adjustedPlayer = KeyboardSoundPlayer()
            let baseline = try baselinePlayer.renderForValidation(sound,frames:44100)
            let adjusted = try adjustedPlayer.renderForValidation(sound,frames:44100,volumeChange:(11025,0.25))
            func rms(_ samples: [Float]) -> Double { sqrt(samples[18000..<35000].reduce(0) { $0+Double($1*$1) }/17000) }
            let ratio = rms(adjusted)/rms(baseline)
            checks["volumeChangesExistingVoiceAndReverbLoudness"] = ratio > 0.20 && ratio < 0.30
            if checks["volumeChangesExistingVoiceAndReverbLoudness"] != true { print("Live gain ratio:",ratio) }
        } catch { print("Offline gain check:",error); checks["volumeChangesExistingVoiceAndReverbLoudness"] = false }
        var natural = config.keyboardSound; natural.musical = false; natural.key = "B"; natural.mode = "locrian"; natural.pattern = "ascending"
        var naturalSequence = KeyboardNoteSequence()
        checks["musicalBehaviourIsOffByDefault"] = !Configuration().keyboardSound.musical
        checks["naturalSoundsIgnoreMusicalKeyAndPattern"] = (0..<8).map { _ in naturalSequence.next(natural) } == Array(repeating:60,count:8)
        natural.musical = true
        checks["enablingMusicStartsChosenPhrase"] = naturalSequence.next(natural) == 71
        let tink = KeyboardSoundPlayer.samples(style:"tink",midi:60)
        let head = Array(tink.prefix(2205)), crossings = zip(head,head.dropFirst()).filter { ($0.0 >= 0) != ($0.1 >= 0) }.count
        checks["tinkHasHighBrightPitch"] = Double(crossings)/(2*Double(head.count)/44100) > 1800
        func energy(_ samples: [Float],from:Double,to:Double) -> Double {
            let slice = samples.dropFirst(Int(from*44100)).prefix(max(1,Int((to-from)*44100)))
            return slice.reduce(0) { $0+Double($1*$1) }/Double(max(1,slice.count))
        }
        let wood = KeyboardSoundPlayer.samples(style:"wood",midi:60), bell = KeyboardSoundPlayer.samples(style:"bells",midi:60), glass = KeyboardSoundPlayer.samples(style:"glass",midi:60)
        checks["woodIsDryAndBellsRetainTheirRing"] = energy(wood,from:0.07,to:0.09) < energy(wood,from:0,to:0.02)*0.001 && energy(bell,from:0.35,to:0.45) > energy(bell,from:0.02,to:0.05)*0.005
        checks["glassHasLongerResonanceThanTink"] = glass.count > tink.count*2 && energy(glass,from:0.25,to:0.35) > 0.000001
        do {
            let folder = Configuration.url.deletingLastPathComponent()
            let format = AVAudioFormat(standardFormatWithSampleRate:44100,channels:1)!
            var paths: [String] = []
            for (index,hz) in [220.0,660.0].enumerated() {
                let path = folder.appendingPathComponent("custom-key-\(index).wav")
                let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:8820)!; buffer.frameLength = 8820
                for i in 0..<8820 { buffer.floatChannelData![0][i] = Float(sin(2*Double.pi*hz*Double(i)/44100)*0.1) }
                let file = try AVAudioFile(forWriting:path,settings:format.settings); try file.write(from:buffer)
                paths.append(path.path)
            }
            var custom = Configuration(); custom.keyboardSound.style = "custom"; custom.keyboardSound.files = paths; custom.keyboardSound.volume = 0.001
            try custom.validate(); try Configuration.save(custom,to:path)
            checks["customSoundFilesPersist"] = try Configuration.load(from:path).keyboardSound.files == paths
            player.stop()
            let first = player.play(custom.keyboardSound,preview:true) && player.lastCustomFile == paths[0] && player.lastFrameCount == 8820 && player.lastMIDI == 60
            let second = player.play(custom.keyboardSound,preview:true) && player.lastCustomFile == paths[1]
            checks["customAudioDecodesPlaysAndRotates"] = first && second
            player.stop(); custom.keyboardSound.musical = true; custom.keyboardSound.key = "F#"; custom.keyboardSound.mode = "locrian"; custom.keyboardSound.pattern = "ascending"
            checks["customAudioSupportsMusicalPitching"] = player.play(custom.keyboardSound,preview:true) && player.lastMIDI == 66 && player.lastFrameCount < 8820 && player.lastFrameCount > 6000
            player.stop()
            custom.keyboardSound.files = [folder.appendingPathComponent("missing.wav").path]
            do { try custom.validate(); checks["missingCustomSoundRejected"] = false } catch { checks["missingCustomSoundRejected"] = true }
            let bad = folder.appendingPathComponent("not-a-sound.txt"); try Data("not audio".utf8).write(to:bad); custom.keyboardSound.files = [bad.path]
            do { try custom.validate(); checks["invalidCustomAudioRejected"] = false } catch { checks["invalidCustomAudioRejected"] = true }
        } catch { print("Custom audio checks:",error); checks["customAudioDecodesPlaysAndRotates"] = false }
        var invalidPattern = config; invalidPattern.keyboardSound.pattern = "invalid"
        do { try invalidPattern.validate(); checks["invalidNotePatternRejected"] = false } catch { checks["invalidNotePatternRejected"] = true }
        var invalidReverb = config; invalidReverb.keyboardSound.reverb = 1.1
        do { try invalidReverb.validate(); checks["invalidReverbRejected"] = false } catch { checks["invalidReverbRejected"] = true }
        var invalid = config; invalid.keyboardSound.mode = "invalid"
        do { try invalid.validate(); checks["invalidMusicalModeRejected"] = false } catch { checks["invalidMusicalModeRejected"] = true }
    }

    static func macroDeletionChecks(into checks: inout [String:Bool]) {
        let root = Configuration.url.deletingLastPathComponent().appendingPathComponent("macro-deletion-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        do {
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            let variants: [(String,String)] = [
                ("sections", "# preserved root note\nfontSize = 17\n[macros.\"Remove Me\"]\ntext = 'temporary'\n[macros.Keep]\ntext = 'keep this' # preserved macro note\n[custom]\nnote = 'untouched'\n"),
                ("inlineChildren", "fontSize = 17\n[macros]\n\"Remove Me\" = { text = 'temporary' }\nKeep = { text = 'keep this' } # preserved macro note\n[custom]\nnote = 'untouched'\n"),
                ("inlineDictionary", "fontSize = 17\nmacros = { \"Remove Me\" = { text = 'temporary' }, Keep = { text = 'keep this' } } # preserved macro note\n[custom]\nnote = 'untouched'\n"),
                ("dotted", "fontSize = 17\nmacros.\"Remove Me\".text = 'temporary'\nmacros.Keep.text = 'keep this' # preserved macro note\n[custom]\nnote = 'untouched'\n")]
            for (name,source) in variants {
                let file = root.appendingPathComponent(name+".toml")
                try Data(source.utf8).write(to:file)
                var config = try Configuration.load(from:file)
                config.macros.removeValue(forKey:"Remove Me"); try Configuration.save(config,to:file)
                var loaded = try Configuration.load(from:file)
                checks[name+"MacroDeletionPersists"] = loaded.macros["Remove Me"] == nil && loaded.macros["Keep"]?.text == "keep this"
                var text = try String(contentsOf:file,encoding:.utf8)
                let table = try TOMLDocument.parse(text)
                checks[name+"MacroDeletionPreservesOtherSettings"] = loaded.fontSize == 17 && text.contains("# preserved macro note") && table["custom"]?["note"]?.string == "untouched"
                loaded.macros["Renamed"] = loaded.macros.removeValue(forKey:"Keep"); try Configuration.save(loaded,to:file)
                loaded = try Configuration.load(from:file)
                checks[name+"MacroRenameDoesNotResurrectOldName"] = loaded.macros["Keep"] == nil && loaded.macros["Renamed"]?.text == "keep this"
                loaded.macros.removeAll(); try Configuration.save(loaded,to:file)
                loaded = try Configuration.load(from:file)
                checks[name+"LastMacroDeletionPersists"] = loaded.macros.isEmpty
                loaded.fontSize = 18; try Configuration.save(loaded,to:file)
                text = try String(contentsOf:file,encoding:.utf8)
                checks[name+"DeletedMacrosStayGoneAfterAnotherSave"] = try Configuration.load(from:file).macros.isEmpty && TOMLDocument.parse(text)["custom"]?["note"]?.string == "untouched"
            }
            let live = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/moth/config.toml")
            let dev = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/moth-dev/config.toml")
            checks["validationRejectsDevelopmentPreferences"] = (try? TOMLDocument.validateWriteDestination(dev)) == nil
            #if MOTH_DEVELOPMENT
            checks["developmentStorageAndControl"] = Configuration.defaultURL == dev && PaneControl.socketPath == "/tmp/moth-dev-control-\(getuid())/control.sock"
            #else
            checks["releaseStorageAndControl"] = Configuration.defaultURL == live && PaneControl.socketPath == "/tmp/moth-control-\(getuid())/control.sock"
            #endif
            checks["validationIdentifiesLivePreferences"] = Configuration.isLivePreferences(live)
            checks["validationRejectsLivePreferencesWrites"] = (try? TOMLDocument.validateWriteDestination(live)) == nil
            let link = root.appendingPathComponent("live-config-link")
            try FileManager.default.createSymbolicLink(at:link,withDestinationURL:live)
            checks["validationIdentifiesSymlinksToLivePreferences"] = Configuration.isLivePreferences(link)
            checks["validationAllowsFixturePreferences"] = !Configuration.isLivePreferences(root.appendingPathComponent("config.toml"))
        } catch { print("Macro deletion checks:",error); checks["macroDeletionChecksComplete"] = false }
    }
    static func developmentChecks(app: App,into checks: inout [String:Bool]) {
        macroDeletionChecks(into:&checks)
        checks["allBundledFontFamiliesRegistered"] = Configuration.bundledFonts.allSatisfy { NSFont(name:$0.1,size:14) != nil } && Bundle.main.url(forResource:"WumpusMonoPro-Regular",withExtension:"ttf",subdirectory:"Fonts") != nil
        checks["wumpusIsDefaultFont"] = Configuration().fontName == "WumpusMonoPro-Regular"
        let notices = Bundle.main.url(forResource:"THIRD-PARTY-NOTICES",withExtension:nil).flatMap { try? String(contentsOf:$0) } ?? ""
        let fontPermission = Bundle.main.url(forResource:"FONT-PERMISSION",withExtension:nil).flatMap { try? String(contentsOf:$0) } ?? ""
        checks["fontEmbeddingLicenceAndIBMLicenceBundled"] = fontPermission.contains("not covered by the GNU General") && fontPermission.contains("redistribute them, unmodified, only as part") && notices.contains("IBM Plex Mono 2.5.0") && notices.contains("SIL OPEN FONT LICENSE")
        var hash: UInt64 = 14695981039346656037
        for x in KeyboardSoundPlayer.samples(style:"tink",midi:60) { for shift in stride(from:0,to:32,by:8) { hash = (hash ^ UInt64((x.bitPattern >> shift)&255)) &* 1099511628211 } }
        checks["tinkWaveformRemainsUnchanged"] = hash == 0x16acb3c7afaaa9fc
        checks["otherSoundsHaveLongerHauntingTails"] = KeyboardSoundPlayer.samples(style:"glass",midi:60).count > 44100 && KeyboardSoundPlayer.samples(style:"bells",midi:60).count > 60000 && KeyboardSoundPlayer.samples(style:"notes",midi:60).count > 35000
        checks["systemThemeFirstAndDefault"] = Configuration.themeNames.prefix(3).elementsEqual(["system","moth-dark","moth-light"]) && Configuration().theme == "system"
        var system = Configuration(); system.theme = "system"
        checks["systemThemeResolvesBothMacAppearances"] = system.resolvedTheme(systemDark:true).name == "moth-dark" && system.resolvedTheme(systemDark:false).name == "moth-light"
        let lastSix = Configuration.themes.suffix(6)
        checks["sixNewThemesSplitLightAndDarkWithANSIColours"] = lastSix.count == 6 && lastSix.filter(\.light).count == 3 && lastSix.allSatisfy { $0.ansiColors.count == 16 && $0.ansiColors.allSatisfy(Configuration.validHex) }
        let priorAppearance = NSApp.appearance, priorConfig = app.config
        app.config.theme = "system"; app.config.palette = nil
        NSApp.appearance = NSAppearance(named:.darkAqua); app.applyAppearance()
        let dark = app.config.selectedTheme.name == "moth-dark" && app.windows.allSatisfy { $0.window?.appearance?.bestMatch(from:[.aqua,.darkAqua]) == .darkAqua }
        NSApp.appearance = NSAppearance(named:.aqua); app.applyAppearance()
        checks["systemThemeUpdatesNativeWindowAppearance"] = dark && app.config.selectedTheme.name == "moth-light" && app.windows.allSatisfy { $0.window?.appearance?.bestMatch(from:[.aqua,.darkAqua]) == .aqua }
        NSApp.appearance = priorAppearance; app.config = priorConfig; app.applyAppearance()
        let folder = Configuration.url.deletingLastPathComponent(), migration = folder.appendingPathComponent("defaults-migration.toml")
        do {
            var old = Configuration(); old.fontName = "JetBrainsMonoNFM-Regular"; old.theme = "midnight"; try Configuration.save(old,to:migration)
            let first = try Configuration.expandFile(at:migration)
            checks["factoryFontAndThemeDefaultsMigrateOnce"] = first.fontName == "WumpusMonoPro-Regular" && first.theme == "system"
            try Configuration.save(old,to:migration); let chosen = try Configuration.expandFile(at:migration)
            checks["laterExplicitFontAndThemeChoicesArePreserved"] = chosen.fontName == old.fontName && chosen.theme == "midnight"
            var config = Configuration(); var macro = Configuration.Macro(); macro.keys = ["hello","\u{1b}[D","\r"]; macro.delays = [0,0.1,0.2]; macro.shortcut = "cmd+alt+1"; config.macros["Recorded Example"] = macro
            config.advanced.environment = ["MOTH_TEST_OVERRIDE":"yes","EQUALS":"a=b"]; config.advanced.workingDirectory = folder.path; config.advanced.loginShell = false
            let file = folder.appendingPathComponent("macros-advanced.toml"); try config.validate(); try Configuration.save(config,to:file); let loaded = try Configuration.load(from:file)
            checks["recordedKeysAndAdvancedSettingsRoundTripTOML"] = loaded.macros["Recorded Example"]?.keys == macro.keys && loaded.macros["Recorded Example"]?.delays == macro.delays && loaded.advanced.environment["EQUALS"] == "a=b" && !loaded.advanced.loginShell
            config.macros["Recorded Example"]?.shortcut = "cmd+p"
            do { try config.validate(); checks["macrosRejectReservedShortcuts"] = false } catch { checks["macrosRejectReservedShortcuts"] = true }
        } catch { print("Development persistence checks:",error); checks["recordedKeysAndAdvancedSettingsRoundTripTOML"] = false }
        let pane = Pane(config:Configuration(),start:false), recorder = MacroRecorder.shared
        recorder.start(pane.terminal); pane.terminal.feed(text:"\u{1b}[6n")
        checks["macroRecordingExcludesTerminalResponses"] = recorder.keys.isEmpty
        pane.terminal.insertText("typed",replacementRange:NSRange(location:NSNotFound,length:0)); let recorded = recorder.finish()
        checks["macroRecordingCapturesUserTyping"] = recorded.keys.joined() == "typed"
        pane.terminal.feed(text:"log 123\r\nlog ABC\r\n界 e\u{301} 👩‍💻\r\n")
        let terminal = pane.terminal.getTerminal()
        checks["regexSearchMatchesPatterns"] = terminal.find("log [0-9]+",regularExpression:true).matches.count == 1
        checks["regexInvalidPatternReportsError"] = terminal.find("[",regularExpression:true).error != nil
        checks["regexUnicodeMatchesMapToCells"] = terminal.find("界.*👩‍💻",regularExpression:true).matches.count == 1
        checks["scrollbackExportContainsPlainText"] = terminal.exportPlainText().contains("log 123") && !terminal.exportPlainText().contains("\u{1b}")
        var glass = Configuration(); glass.window.frosted = true; glass.window.opacity = 0.2
        let surface = FlowBackgroundView(frame:NSRect(x:0,y:0,width:200,height:120)); surface.apply(glass)
        checks["frostTintSurfaceIsAboveNativeMaterial"] = surface.subviews.firstIndex(of:surface.backgroundSurface)! > surface.subviews.firstIndex(of:surface.frost)! && surface.backdropIsOnTintSurface
        let low = surface.backgroundOpacity; glass.window.opacity = 0.8; surface.apply(glass)
        checks["frostingRespectsOpacityChanges"] = abs(low-0.2) < 0.001 && abs(surface.backgroundOpacity-0.8) < 0.001
        glass.window.borderWidth = 2; glass.window.borderPaint.colors = ["AA3344","5566DD"]; glass.window.borderPaint.type = "linear"; glass.window.showBorder = false; surface.apply(glass)
        let hidden = surface.borderPaintLayer.isHidden
        glass.window.showBorder = true; surface.apply(glass)
        checks["windowBorderToggleKeepsSavedPaintAndWidth"] = hidden && !surface.borderPaintLayer.isHidden && surface.borderPaintLayer.mask?.borderWidth == 2 && glass.window.borderPaint.colors == ["AA3344","5566DD"]

        func all(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0]+($0.submenu.map(all) ?? []) } }
        let menu = all(NSApp.mainMenu!)
        let appItems = NSApp.mainMenu?.items.first?.submenu?.items ?? []
        func hasHideShortcut(_ action: Selector, _ modifiers: NSEvent.ModifierFlags) -> Bool {
            appItems.contains {
                $0.action == action && $0.target === NSApp &&
                $0.keyEquivalent == "h" && $0.keyEquivalentModifierMask == modifiers
            }
        }
        checks["commandOptionHHidesOtherApps"] = hasHideShortcut(#selector(NSApplication.hideOtherApplications(_:)), [.command, .option])
        checks["commandHHidesMoth"] = hasHideShortcut(#selector(NSApplication.hide(_:)), .command)
        checks["nativeFileMenuHasExportsPrintAndPageSetup"] = [#selector(App.saveScrollback(_:)),#selector(App.saveSelectedText(_:)),#selector(App.printScrollback(_:)),#selector(App.pageSetup(_:))].allSatisfy { action in menu.contains { $0.action == action } }
        checks["secureKeyboardEntryToggleIsInMothMenu"] = NSApp.mainMenu?.items.first?.submenu?.items.contains { $0.action == #selector(App.toggleSecureKeyboardEntry(_:)) } == true
        let full = menu.first { $0.action == #selector(App.toggleNativeFullScreen(_:)) }
        checks["nativeFullscreenUsesCommandControlF"] = full?.keyEquivalent == "f" && full?.keyEquivalentModifierMask == [.command,.control]
        if checks["nativeFullscreenUsesCommandControlF"] == false { print("Full screen item:",full?.title as Any,full?.keyEquivalent as Any,full?.keyEquivalentModifierMask.rawValue as Any) }
        let fullKey = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[.command,.control],timestamp:0,windowNumber:0,context:nil,characters:"f",charactersIgnoringModifiers:"f",isARepeat:false,keyCode:3)!
        let findKey = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:0,windowNumber:0,context:nil,characters:"f",charactersIgnoringModifiers:"f",isARepeat:false,keyCode:3)!
        checks["fullscreenKeyboardHandlerPreservesFindShortcut"] = App.isFullscreenShortcut(fullKey) && !App.isFullscreenShortcut(findKey)
        let about = AboutWindowController(); about.window?.contentView?.layoutSubtreeIfNeeded()
        checks["wumpusHasLicensedFontCreditLink"] = about.projects.contains { $0.0.contains("Wumpus Mono Pro") && $0.1 == "https://vaughantype.com/wumpus-mono-pro" }
        checks["terminalCursorSymbolIsAvailable"] = AppearancePanel.terminalCursorIcon().isTemplate
        checks["aboutHeightFitsContent"] = abs((about.window?.contentView?.bounds.height ?? 0)-about.contentStack.fittingSize.height-AboutWindowController.verticalPadding*2) < 2
        if let root = about.window?.contentView,let bitmap = root.bitmapImageRepForCachingDisplay(in:root.bounds) {
            root.cacheDisplay(in:root.bounds,to:bitmap)
            let folder = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!).deletingLastPathComponent()
            try? bitmap.representation(using:.png,properties:[:])?.write(to:folder.appendingPathComponent("AboutPreview.png"))
        }
    }

    static func bellChecks(into checks: inout [String: Bool]) {
        checks["allBundledMothAlertsDecode"] = BellSounds.moth.count == 54 && BellSounds.moth.allSatisfy { BellSounds.sound(for:$0.id)?.duration ?? 0 > 0 }
        checks["bellSoundIdentifiersAreUnique"] = Set((BellSounds.system+BellSounds.moth).map(\.id)).count == BellSounds.system.count+BellSounds.moth.count
        if let first = BellSounds.moth.first {
            var bundled = Configuration(); bundled.bell.sound = first.id; bundled.bell.mode = "sound"; bundled.bell.volume = 0
            let player = Pane(config:bundled,start:false); player.terminal.feed(text:"\u{7}")
            checks["bundledBellUsesConfiguredVolume"] = player.bellSound != nil && player.bellSound?.volume == 0
            player.bellSound?.stop()
            let path = Configuration.url.deletingLastPathComponent().appendingPathComponent("bundled-bell.toml")
            do { try bundled.validate(); try Configuration.save(bundled,to:path); checks["bundledBellIDRoundTrips"] = try Configuration.load(from:path).bell.sound == first.id }
            catch { checks["bundledBellIDRoundTrips"] = false }
        } else { checks["bundledBellUsesConfiguredVolume"] = false; checks["bundledBellIDRoundTrips"] = false }
        var missingSound = Configuration(); missingSound.bell.sound = "moth:missing-alert"
        do { try missingSound.validate(); checks["missingBundledBellRejected"] = false } catch { checks["missingBundledBellRejected"] = true }
        var config = Configuration(); config.bell.mode = "visual"; config.bell.color = "123456"
        let visual = Pane(config: config, start: false)
        visual.terminal.feed(text: "\u{7}")
        checks["BELTriggersVisualBell"] = visual.bellLayer.animation(forKey: "visualBell") != nil || visual.bellLayer.opacity == 1
        checks["visualBellUsesConfiguredColour"] = visual.bellLayer.borderColor == NSColor.hex("123456").cgColor
        checks["visualBellDoesNotPlaySound"] = visual.bellSound == nil
        config.bell.mode = "off"; visual.apply(config); visual.terminal.feed(text: "\u{7}")
        checks["bellCanBeDisabledLive"] = visual.bellLayer.animationKeys()?.isEmpty != false && visual.bellLayer.opacity == 0 && visual.bellSound == nil
        config.bell.mode = "sound"; config.bell.volume = 0
        let audio = Pane(config: config, start: false); audio.terminal.feed(text: "\u{7}")
        checks["bellUsesConfiguredSoundAndVolume"] = audio.bellSound != nil && audio.bellSound?.volume == 0 && audio.bellLayer.animation(forKey: "visualBell") == nil
        audio.bellSound?.stop()
        config.bell.mode = "both"
        let both = Pane(config: config, start: false); both.terminal.feed(text: "\u{7}")
        checks["bellCanCombineSoundAndVisual"] = both.bellSound != nil && (both.bellLayer.animation(forKey: "visualBell") != nil || both.bellLayer.opacity == 1)
        both.bellSound?.stop()
        var flashConfig = Configuration(); flashConfig.bell.mode = "visual"; flashConfig.bell.style = "flash"; flashConfig.bell.intensity = 0.5
        let flash = Pane(config: flashConfig, start: false); flash.terminal.feed(text: "\u{7}")
        let peak = (flash.bellLayer.animation(forKey: "visualBell") as? CABasicAnimation)?.fromValue as? Float ?? flash.bellLayer.opacity
        checks["visualBellCanUseSoftPaneFlash"] = flash.bellLayer.borderWidth == 0 && flash.bellLayer.backgroundColor != nil && abs(peak-0.09) < 0.001
        var windowConfig = Configuration(); windowConfig.bell.mode = "visual"; windowConfig.bell.style = "window-border"; windowConfig.bell.thickness = 5
        let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 500,height: 300), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = FlowBackgroundView(frame: .zero); window.contentView = root; root.apply(windowConfig)
        let windowPane = Pane(config: windowConfig, start: false); windowPane.frame = root.bounds; root.addSubview(windowPane)
        windowPane.terminal.feed(text: "\u{7}")
        checks["visualBellCanPulseWholeWindowBorder"] = (root.windowBellLayer.animation(forKey: "visualBell") != nil || root.windowBellLayer.opacity > 0) && windowPane.bellLayer.animation(forKey: "visualBell") == nil && root.windowBellLayer.borderWidth == 5
        windowConfig.bell.style = "border"; windowPane.apply(windowConfig)
        checks["visualBellStyleChangesClearOldEffect"] = root.windowBellLayer.animation(forKey: "visualBell") == nil && root.windowBellLayer.opacity == 0
        window.close()
        var invalidStyle = Configuration(); invalidStyle.bell.style = "unknown"
        do { try invalidStyle.validate(); checks["invalidVisualBellStyleRejected"] = false } catch { checks["invalidVisualBellStyleRejected"] = true }
        config.bell.style = "flash"; config.bell.intensity = 0.3; config.bell.thickness = 4
        let path = Configuration.url.deletingLastPathComponent().appendingPathComponent("bell-config.toml")
        do { try Configuration.save(config, to: path); let loaded = try Configuration.load(from: path); checks["bellConfigRoundTrips"] = loaded.bell.mode == "both" && loaded.bell.color == "123456" && loaded.bell.volume == 0 && loaded.bell.style == "flash" && loaded.bell.intensity == 0.3 && loaded.bell.thickness == 4 } catch { checks["bellConfigRoundTrips"] = false }
        config.bell.mode = "invalid"
        do { try config.validate(); checks["invalidBellModeRejected"] = false } catch { checks["invalidBellModeRejected"] = true }
    }

    static func runPlainMoshChecks(completion: @escaping ([String: Bool]) -> Void) {
        let executable = "/opt/homebrew/bin/mosh-server", client = "/opt/homebrew/bin/mosh-client"
        guard FileManager.default.isExecutableFile(atPath: executable), FileManager.default.isExecutableFile(atPath: client) else { completion([:]); return }
        let folder = Configuration.url.deletingLastPathComponent(), script = folder.appendingPathComponent("plain-mosh.sh")
        let fixture = "printf 'MOTH_MOSH_READY\\n'; read marker; i=0; while [ $i -lt 110 ]; do printf 'MOTH_MOSH_%03d\\n' $i; i=$((i+1)); sleep 0.03; done; printf 'MOTH_MOSH_END\\n'; exec /bin/sh\n"
        try! Data(fixture.utf8).write(to: script)
        var environment = ShellEnvironment.session(); environment["LANG"] = "en_US.UTF-8"; environment["LC_ALL"] = "en_US.UTF-8"; environment["MOSH_SERVER_NETWORK_TMOUT"] = "10"
        let server = Process(), output = Pipe()
        server.executableURL = URL(fileURLWithPath: executable)
        server.arguments = ["new","-i","127.0.0.1","-p","0","-c","256","--","/bin/sh",script.path]
        server.environment = environment; server.standardOutput = output; server.standardError = output
        let handshake: String
        do { try server.run(); handshake = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); server.waitUntilExit() }
        catch { completion(["plainMoshLoopbackStarts": false]); return }
        // The ephemeral session key stays in memory and is never written to logs/results.
        guard let line = handshake.components(separatedBy: "\n").first(where: { $0.hasPrefix("MOSH CONNECT ") }) else { completion(["plainMoshLoopbackStarts": false]); return }
        let fields = line.split(separator: " ")
        guard fields.count == 4 else { completion(["plainMoshLoopbackStarts": false]); return }
        var serverPID: Int32?
        if let range = handshake.range(of: #"pid = [0-9]+"#, options: .regularExpression) { serverPID = Int32(handshake[range].split(separator: " ").last ?? "") }
        environment["MOSH_KEY"] = String(fields[3])
        let pane = Pane(config: Configuration(), start: false), view = pane.terminal
        view.startProcess(executable: client, args: ["127.0.0.1",String(fields[2])], environment: environment.map { "\($0.key)=\($0.value)" })
        var results: [String: Bool] = [:], bottom = 0, up = 0
        let point = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        DispatchQueue.main.asyncAfter(deadline: .now()+0.8) {
            results["plainMoshLoopbackStarts"] = view.getTerminal().find("MOTH_MOSH_READY").matches.count > 0
            view.send(txt: "start\r")
        }
        func finish() {
            if let serverPID, ProcessInspector.assess(shellPID: serverPID).programs.contains(where: { $0.pid == serverPID && $0.name == "mosh-server" }) { kill(serverPID, SIGTERM) }
            pane.stop(); completion(results)
        }
        func checkOutput(_ attempts: Int) {
            let terminal = view.getTerminal()
            guard !terminal.find("MOTH_MOSH_END").matches.isEmpty || attempts == 0 else {
                DispatchQueue.main.asyncAfter(deadline: .now()+0.1) { checkOutput(attempts-1) }; return
            }
            bottom = terminal.buffer.yDisp
            results["plainMoshHasLocalHistory"] = terminal.isCurrentBufferAlternate && view.canScroll && bottom > 0 && !terminal.find("MOTH_MOSH_END").matches.isEmpty
            view.handleScrollWheel(deltaY: 6, precise: false, at: point)
            up = terminal.buffer.yDisp
            results["plainMoshWheelScrollsUp"] = up < bottom
            DispatchQueue.main.asyncAfter(deadline: .now()+0.2) {
                view.handleScrollWheel(deltaY: -3, precise: false, at: point)
                results["plainMoshWheelScrollsDown"] = view.getTerminal().buffer.yDisp > up
                view.handleScrollWheel(deltaY: 120, precise: true, at: point, phase: .began)
                results["plainMoshTrackpadScrolls"] = view.getTerminal().buffer.yDisp < bottom
                view.scroll(toPosition: 0)
                results["plainMoshScrollThumbWorks"] = view.getTerminal().buffer.yDisp == 0 && view.scrollThumbsize > 0 && view.scrollThumbsize < 1
                view.scroll(toPosition: 1); view.send(txt: "exit\r")
                DispatchQueue.main.asyncAfter(deadline: .now()+0.6) { finish() }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+1) { checkOutput(100) }
    }

    static func wheelChecks(into checks: inout [String: Bool]) {
        let view = DropCaptureView(frame: NSRect(x: 0, y: 0, width: 500, height: 200))
        let point = CGPoint(x: 40, y: 100)
        view.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")
        view.handleScrollWheel(deltaY: 1, precise: false, at: point)
        let up = String(bytes: view.sent, encoding: .utf8) ?? ""
        checks["wheelUpUsesSGRMouseProtocol"] = up.hasPrefix("\u{1b}[<64;") && up.hasSuffix("M") && up.filter { $0 == "M" }.count == 1
        view.sent.removeAll(); view.handleScrollWheel(deltaY: -2, precise: false, at: point)
        let down = String(bytes: view.sent, encoding: .utf8) ?? ""
        checks["wheelDownHasNoReleaseEvents"] = down.components(separatedBy: "\u{1b}[<65;").count == 3 && !down.contains("m")
        view.sent.removeAll()
        view.handleScrollWheel(deltaY: 0.1, precise: true, at: point, phase: .began)
        checks["trackpadSubLineMotionAccumulates"] = view.sent.isEmpty
        for _ in 0..<499 { view.handleScrollWheel(deltaY: 0.1, precise: true, at: point) }
        let reports = (String(bytes: view.sent, encoding: .utf8) ?? "").components(separatedBy: "\u{1b}[<64;").count-1
        checks["trackpadSubLineMotionAccumulates"] = checks["trackpadSubLineMotionAccumulates"] == true && reports > 0 && reports < 20
        view.sent.removeAll(); view.handleScrollWheel(deltaY: 10000, precise: false, at: point)
        checks["wheelReportingIsBounded"] = view.sent.filter { $0 == 77 }.count == 40
        view.sent.removeAll(); view.handleScrollWheel(deltaY: 1, precise: false, at: point, modifiers: [.option,.control])
        checks["wheelPreservesModifiers"] = String(bytes: view.sent, encoding: .utf8)?.hasPrefix("\u{1b}[<88;") == true
        let history = DropCaptureView(frame: view.frame)
        history.feed(text: (0..<100).map { "line \($0)\r\n" }.joined())
        let bottom = history.getTerminal().buffer.yDisp
        history.handleScrollWheel(deltaY: 2, precise: false, at: point)
        checks["ordinaryScrollbackStillWorks"] = history.getTerminal().buffer.yDisp == bottom-2 && history.sent.isEmpty
        history.feed(text: "\u{1b}[?1000h\u{1b}[?1006h"); let beforeShift = history.getTerminal().buffer.yDisp
        history.handleScrollWheel(deltaY: 1, precise: false, at: point, modifiers: .shift)
        checks["shiftWheelBypassesMouseReporting"] = history.sent.isEmpty && history.getTerminal().buffer.yDisp == beforeShift-1
        let alternate = DropCaptureView(frame: view.frame)
        alternate.feed(text: "\u{1b}[?1049h")
        alternate.handleScrollWheel(deltaY: 1, precise: false, at: point)
        checks["alternateScreenDoesNotInjectUnrequestedKeys"] = alternate.sent.isEmpty
        alternate.feed(text: "\u{1b}[?1007h")
        alternate.handleScrollWheel(deltaY: 1, precise: false, at: point)
        checks["alternateScrollModeSendsCursorKeys"] = alternate.sent == [27,91,65]
        alternate.sent.removeAll(); alternate.feed(text: "\u{1b}[?1h")
        alternate.handleScrollWheel(deltaY: -1, precise: false, at: point)
        checks["alternateScrollRespectsApplicationCursorMode"] = alternate.sent == [27,79,66]
        alternate.sent.removeAll(); alternate.feed(text: "\u{1b}[?1007l")
        alternate.handleScrollWheel(deltaY: 1, precise: false, at: point)
        checks["alternateScrollCanBeDisabled"] = alternate.sent.isEmpty && !alternate.getTerminal().alternateScrollMode
        let wide = DropCaptureView(frame: NSRect(x: 0,y: 0,width: 5000,height: 200))
        wide.feed(text: "\u{1b}[?1000h")
        wide.handleScrollWheel(deltaY: 1, precise: false, at: CGPoint(x: 4900,y: 100))
        checks["legacyMouseClampsWideCoordinates"] = wide.sent.count == 6 && wide.sent[4] == 255
    }

    final class TmuxScrollChecks {
        var results: [String: Bool] = [:]
        let pane = Pane(config: Configuration(), start: false)
        let socket = "moth-scroll-\(getpid())"
        let executable = "/opt/homebrew/bin/tmux"
        @discardableResult func command(_ arguments: [String]) -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: executable); process.arguments = ["-L",socket]+arguments
            process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
            do { try process.run(); let bytes = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit(); return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } catch { return "" }
        }
        func position(_ target: String) -> Int { Int(command(["display-message","-p","-t",target,"#{scroll_position}"])) ?? 0 }
        func stop() { command(["kill-server"]); pane.stop() }
    }
    static func startTmuxScrollCheck() -> TmuxScrollChecks? {
        guard FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/tmux") else { return nil }
        let probe = TmuxScrollChecks(), folder = Configuration.url.deletingLastPathComponent()
        let conf = folder.appendingPathComponent("tmux-test.conf"), script = folder.appendingPathComponent("tmux-output.sh")
        try! Data("set -g mouse on\nset -g status off\nset -g history-limit 2000\nset -s escape-time 0\n".utf8).write(to: conf)
        try! Data("i=0; while [ $i -lt 200 ]; do printf 'MOTH_SCROLL_%03d\\n' $i; i=$((i+1)); done; echo MOTH_SCROLL_END; exec /bin/sh\n".utf8).write(to: script)
        var environment = ShellEnvironment.session(); environment.removeValue(forKey: "TMUX")
        let command = "/bin/sh " + ShellView.quotePath(script.path)
        probe.pane.terminal.startProcess(executable: probe.executable, args: ["-L",probe.socket,"-f",conf.path,"new-session","-s","wheel",command], environment: environment.map { "\($0.key)=\($0.value)" })
        var first = 0, afterDown = 0
        let point = CGPoint(x: probe.pane.terminal.bounds.width*0.2, y: probe.pane.terminal.bounds.height*0.5)
        DispatchQueue.main.asyncAfter(deadline: .now()+0.6) {
            probe.results["tmuxEnablesMouseReporting"] = probe.pane.terminal.getTerminal().mouseMode != .off
            probe.command(["split-window","-h","-t","wheel:0",command])
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+1.0) {
            probe.pane.terminal.handleScrollWheel(deltaY: 6, precise: false, at: point)
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+1.6) {
            first = probe.position("wheel:0.0")
            probe.results["tmuxWheelEntersCopyMode"] = probe.command(["display-message","-p","-t","wheel:0.0","#{pane_in_mode}"]) == "1" && first > 0
            probe.results["tmuxWheelTargetsPaneUnderPointer"] = first > 0 && probe.position("wheel:0.1") == 0
            probe.pane.terminal.handleScrollWheel(deltaY: -1, precise: false, at: point)
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+2.2) {
            afterDown = probe.position("wheel:0.0")
            probe.results["tmuxWheelScrollsDown"] = afterDown < first
            probe.pane.terminal.handleScrollWheel(deltaY: 140, precise: true, at: point, phase: .began)
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+2.9) {
            probe.results["tmuxTrackpadScrollsHistory"] = probe.position("wheel:0.0") > afterDown
        }
        return probe
    }

    static func themeCatalogueChecks(app: App, into checks: inout [String: Bool]) {
        func luminance(_ color: NSColor) -> Double {
            let rgb = color.usingColorSpace(.sRGB)!
            func linear(_ x: CGFloat) -> Double { let x = Double(x); return x <= 0.04045 ? x/12.92 : pow((x+0.055)/1.055, 2.4) }
            return 0.2126*linear(rgb.redComponent)+0.7152*linear(rgb.greenComponent)+0.0722*linear(rgb.blueComponent)
        }
        var roundTrips = true, readable = true
        let path = Configuration.url.deletingLastPathComponent().appendingPathComponent("theme-catalogue.toml")
        for name in Configuration.themeNames {
            var config = Configuration(); config.theme = name
            do { try config.validate(); try Configuration.save(config, to: path); let loaded = try Configuration.load(from: path); roundTrips = roundTrips && loaded.theme == name } catch { roundTrips = false }
            let (bg,fg,_) = config.colors, low = min(luminance(bg),luminance(fg)), high = max(luminance(bg),luminance(fg))
            readable = readable && (high+0.05)/(low+0.05) >= 4.5
        }
        checks["allThemesLoadFromTOML"] = roundTrips
        checks["themeTextContrast"] = readable
        app.buildMenu()
        let view = NSApp.mainMenu?.items.first(where: { $0.title == "View" })?.submenu
        func menuItems(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0]+($0.submenu.map(menuItems) ?? []) } }
        let allItems = menuItems(NSApp.mainMenu!)
        let commaItems = allItems.filter { $0.keyEquivalent == "," }
        checks["commandCommaOpensSettingsNotConfigEditor"] = commaItems.count == 1 && commaItems.first?.title == "Settings…" && commaItems.first?.action == #selector(App.showSettings(_:)) && allItems.first(where: { $0.action == #selector(App.editConfig(_:)) })?.keyEquivalent == ""
        let picker = AppearancePanel(application:app)
        app.appearancePanel = picker
        if let sound = picker.fields["bell.sound"] as? NSPopUpButton {
            let savedBell = app.config.bell.sound
            let identifiers = sound.itemArray.compactMap { $0.representedObject as? String }
            checks["bellDropdownContainsSystemAndMothGroups"] = ["macOS","Moth"].allSatisfy { title in sound.itemArray.contains { $0.title == title && !$0.isEnabled && $0.representedObject == nil } } && (BellSounds.system+BellSounds.moth).allSatisfy { identifiers.contains($0.id) }
            checks["bellDropdownRetainsConfiguredSelection"] = sound.selectedItem?.representedObject as? String == savedBell
            if let first = BellSounds.moth.first,let index = sound.itemArray.firstIndex(where: { ($0.representedObject as? String) == first.id }) {
                sound.selectItem(at:index); _ = NSApp.sendAction(sound.action!,to:sound.target,from:sound)
                checks["bellDropdownPersistsMothSelection"] = app.config.bell.sound == first.id && (try? Configuration.load(from:Configuration.url).bell.sound) == first.id
            } else { checks["bellDropdownPersistsMothSelection"] = false }
            if let custom = BellSounds.system.first?.fileURL.path {
                _ = picker.commit { $0.bell.sound = custom }
                checks["bellDropdownRetainsCustomSoundFile"] = sound.selectedItem?.representedObject as? String == custom && sound.itemArray.contains { $0.title == "Custom" && !$0.isEnabled }
            } else { checks["bellDropdownRetainsCustomSoundFile"] = false }
            _ = picker.commit { $0.bell.sound = savedBell }
        } else {
            for key in ["bellDropdownContainsSystemAndMothGroups","bellDropdownRetainsConfiguredSelection","bellDropdownPersistsMothSelection","bellDropdownRetainsCustomSoundFile"] { checks[key] = false }
        }
        picker.window?.contentView?.layoutSubtreeIfNeeded()
        checks["oneAppearanceMenuIncludesBackground"] = view?.items.filter { $0.title == "Settings…" }.count == 1 && view?.items.contains(where: { $0.title == "Dynamic Backgrounds…" }) == false && picker.pages["Window"] != nil && picker.pages["Background"] == nil
        checks["themeSelectionHasTick"] = picker.paletteButtons.count == Configuration.themeNames.count && picker.paletteButtons.filter { $0.state == .on }.count == 1
        let enter = NSEvent.enterExitEvent(with:.mouseEntered,location:.zero,modifierFlags:[],timestamp:0,windowNumber:picker.window!.windowNumber,context:nil,eventNumber:0,trackingNumber:0,userData:nil)!
        let exit = NSEvent.enterExitEvent(with:.mouseExited,location:.zero,modifierFlags:[],timestamp:0,windowNumber:picker.window!.windowNumber,context:nil,eventNumber:1,trackingNumber:0,userData:nil)!
        checks["themePreviewsSurvivePointerExit"] = picker.paletteButtons.allSatisfy { card in
            guard let card = card as? AppearancePreviewButton,let original = card.image else { return false }
            for _ in 0..<3 { card.mouseEntered(with:enter); card.mouseExited(with:exit) }
            return card.image === original
        }

        checks["backgroundOverrideIsExplained"] = picker.backgroundNote.stringValue.contains("overrides") && picker.backgroundNote.stringValue.contains("theme")
        checks["configurationPathAndFileEditingAreExplained"] = picker.configPath.stringValue == Configuration.url.path && picker.configPath.isSelectable
        var schema = Configuration(); schema.palette = Configuration.Palette(background:"151820",foreground:"DFE4EF",accent:"A5B8FF")
        let object = try! JSONSerialization.jsonObject(with:JSONEncoder().encode(schema))
        func paths(_ object: Any, prefix: String = "") -> Set<String> {
            if let dictionary = object as? [String:Any] { return dictionary.reduce(into:Set<String>()) { result,pair in result.formUnion(paths(pair.value,prefix:prefix.isEmpty ? pair.key : prefix+"."+pair.key)) } }
            return [prefix]
        }
        let expected = paths(object), missing = expected.subtracting(picker.fields.keys)
        checks["appearancePanelCoversEditableConfiguration"] = missing.isEmpty
        if !missing.isEmpty { print("Settings missing fields:",missing.sorted()) }
        checks["nativeFontAndTextColourPickersExist"] = picker.fields["fontName"] is NSButton && picker.fields["palette.foreground"] is NSColorWell && picker.fields["cursor.shape"] is NSPopUpButton
        let about = AboutWindowController()
        checks["aboutWindowIncludesRequestedThanks"] = about.thanksText.stringValue == "Pedro Ortiz Suarez\nDevon Dugentas\nThijs Dalhuijsen\nMalte Ostendorff\nMike Abbey\nPaul Bernicchi\nFinn Roach\nScott Knauer" && about.versionText.stringValue.contains(Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "Version")
        checks["openSourceNoticesAreBundled"] = Bundle.main.url(forResource:"THIRD-PARTY-NOTICES",withExtension:nil).flatMap { try? String(contentsOf:$0) }.map { $0.contains("Miguel de Icaza") && $0.contains("Jeff Lebrun") && $0.contains("Mark Gillard") } == true
        let saved = app.config
        app.config.background.style = "solid"; app.config.background.effectColors = ["112233","445566"]; app.config.background.speed = 2; app.config.background.intensity = 0.9
        picker.refresh(); picker.backgroundEnabled.performClick(nil)
        checks["backgroundTogglePreservesCustomSettings"] = app.config.background.style == "flow" && app.config.background.effectColors == ["112233","445566"] && app.config.background.speed == 2 && app.config.background.intensity == 0.9
        picker.animatedControls.reset?(); picker.refresh()
        checks["backgroundResetRestoresDefaults"] = app.config.background.resolvedColors == Configuration.Background.defaultColors && app.config.background.speed == 0.5 && app.config.background.intensity == 0.22
        checks["animatedEditorShowsPaletteStrengthAndSpeed"] = picker.plainBackgroundControls.isHidden && !picker.animatedControls.isHidden && picker.animatedControls.wells.filter { !$0.isHidden }.count == 3
        picker.tabs.selectTabViewItem(withIdentifier:"Window"); picker.selectWindowSection(0); picker.window?.contentView?.layoutSubtreeIfNeeded()
        if let scroll = picker.scrollViews["Window"],let doc = scroll.documentView,let picture = picker.fields["background.imagePath"] {
            let rect = picture.convert(picture.bounds,to:doc)
            doc.scrollToVisible(rect); picker.window?.contentView?.layoutSubtreeIfNeeded()
            checks["windowBackgroundControlsRemainReachable"] = abs(doc.frame.width-scroll.contentView.bounds.width) < 1 && scroll.documentVisibleRect.contains(rect)
            scroll.contentView.scroll(to:.zero)
        } else { checks["windowBackgroundControlsRemainReachable"] = false }
        let terminal = picker.livePreview.terminalPane.terminal
        checks["terminalPreviewUsesRealRendererWithoutPTY"] = !terminal.process.running && !terminal.acceptsFirstResponder && terminal.getTerminal().find("Hello, Moth.").matches.count > 0 && picker.livePreview.chrome.subviews.count == 3 && picker.livePreview.chrome.subviews.allSatisfy { $0 is NSButton }
        let chromeProbe = TerminalPreviewView(frame:NSRect(x:0,y:0,width:740,height:230))
        var previewConfig = app.config; previewConfig.window.showStatusBar = true; previewConfig.window.chromePosition = "titlebar"
        chromeProbe.apply(previewConfig); chromeProbe.layoutSubtreeIfNeeded()
        checks["previewSessionInformationMatchesTitlebarPosition"] = chromeProbe.infoBar.frame.midY > chromeProbe.terminalPane.frame.midY
        previewConfig.window.chromePosition = "bottom"; chromeProbe.apply(previewConfig); chromeProbe.layoutSubtreeIfNeeded()
        checks["previewSessionInformationMatchesBottomPosition"] = chromeProbe.infoBar.frame.midY < chromeProbe.terminalPane.frame.midY
        previewConfig.window.showStatusBar = false; chromeProbe.apply(previewConfig)
        checks["previewSessionInformationCanBeHidden"] = chromeProbe.infoBar.isHidden
        let terminalPixels = makeBitmap(for:terminal); draw(terminal,into:terminalPixels)
        var glyphPixels = 0
        for y in stride(from:0,to:terminalPixels.pixelsHigh,by:2) { for x in stride(from:0,to:terminalPixels.pixelsWide,by:2) { if let c = terminalPixels.colorAt(x:x,y:y)?.usingColorSpace(.sRGB),c.alphaComponent > 0.5 && max(c.redComponent,c.greenComponent,c.blueComponent) > 0.5 { glyphPixels += 1 } } }
        checks["terminalPreviewRendersSampleGlyphs"] = glyphPixels > 100
        if let colour = picker.fields["palette.foreground"] as? NSColorWell {
            colour.color = .hex("CC5500"); _ = NSApp.sendAction(colour.action!,to:colour.target,from:colour)
            checks["textColourControlPersistsAndApplies"] = (try? Configuration.load().palette?.foreground) == "CC5500" && app.config.colors.1 == NSColor.hex("CC5500")
        } else { checks["textColourControlPersistsAndApplies"] = false }
        if let size = picker.fields["fontSize"] as? NSTextField {
            size.stringValue = "18"; picker.controlTextDidEndEditing(Notification(name:NSControl.textDidEndEditingNotification,object:size))
            checks["fontSizeControlPersistsAndApplies"] = app.config.fontSize == 18 && (try? Configuration.load().fontSize) == 18
        } else { checks["fontSizeControlPersistsAndApplies"] = false }
        if let normal = picker.fields["ansiColors.1"] as? NSColorWell,let bright = picker.fields["ansiColors.9"] as? NSColorWell {
            normal.color = .hex("DDBBDD"); _ = NSApp.sendAction(normal.action!,to:normal.target,from:normal)
            bright.color = .hex("FFDDEE"); _ = NSApp.sendAction(bright.action!,to:bright.target,from:bright)
            checks["ansiNormalAndBrightControlsPersist"] = (try? Configuration.load().resolvedANSIColors[1]) == "DDBBDD" && (try? Configuration.load().resolvedANSIColors[9]) == "FFDDEE"
        } else { checks["ansiNormalAndBrightControlsPersist"] = false }
        checks["pastelANSIPresetsAreValid"] = Configuration.ansiPresets.count >= 4 && Configuration.ansiPresets.allSatisfy { $0.1.count == 16 && $0.1.allSatisfy(Configuration.validHex) }
        if let size = picker.fields["fontSize"] as? NSTextField,let stepper = picker.numericSteppers["fontSize"] {
            stepper.doubleValue = 19; _ = NSApp.sendAction(stepper.action!,to:stepper.target,from:stepper)
            checks["numericStepperPersistsIncrement"] = app.config.fontSize == 19
            let editor = NSTextView(); _ = picker.control(size,textView:editor,doCommandBy:#selector(NSResponder.moveDown(_:)))
            checks["numericArrowKeysAdjustAndPersist"] = app.config.fontSize == 18 && (try? Configuration.load().fontSize) == 18
        }
        if let border = picker.fields["window.showBorder"] as? NSButton {
            _ = picker.commit { $0.window.showBorder = true; $0.window.borderWidth = 1.75 }
            border.performClick(nil)
            let hidden = app.config.window.showBorder == false && (try? Configuration.load().window.showBorder) == false
            border.performClick(nil)
            checks["settingsBorderTogglePersistsWithoutLosingWidth"] = hidden && app.config.window.showBorder && app.config.window.borderWidth == 1.75
        }
        if let padding = picker.fields["window.padding"] as? NSTextField {
            let original = app.config.window.padding
            padding.stringValue = "0"; picker.controlTextDidEndEditing(Notification(name:NSControl.textDidEndEditingNotification,object:padding))
            checks["windowPaddingSettingSupportsFullBleed"] = app.config.window.padding == 0 && (try? Configuration.load().window.padding) == 0
            _ = picker.commit { $0.window.padding = original }
        } else { checks["windowPaddingSettingSupportsFullBleed"] = false }
        let before = try! Data(contentsOf:Configuration.url)
        checks["settingsRejectInvalidEditWithoutChangingFile"] = !picker.commit { $0.fontSize = 4 } && (try? Data(contentsOf:Configuration.url)) == before && app.config.fontSize == 18
        let stops = ["112233","334455","556677","778899","99AABB","BBDDFF"]
        _ = picker.commit { $0.cursor.paint.type = "linear"; $0.cursor.paint.colors = stops }
        picker.refresh()
        if let angle = picker.fields["cursor.paint.angle"] as? NSSlider {
            angle.doubleValue = 45; _ = NSApp.sendAction(angle.action!,to:angle.target,from:angle)
            checks["gradientEditorPreservesAllSixStops"] = app.config.cursor.paint.colors == stops && app.config.cursor.paint.angle == 45 && (try? Configuration.load().cursor.paint.colors) == stops
        } else { checks["gradientEditorPreservesAllSixStops"] = false }
        if let wheel = picker.fields["cursor.paint.angle"] as? DirectionWheel {
            checks["directionControlsAreContinuousWheels"] = ["cursor.paint.angle","window.borderPaint.angle","background.paint.angle"].allSatisfy { (picker.fields[$0] as? NSSlider)?.sliderType == .circular && (picker.fields[$0] as? NSSlider)?.isContinuous == true }
            wheel.doubleValue = 359.75; wheel.rotate(by:1)
            let forward = app.config.cursor.paint.angle
            wheel.rotate(by:-2)
            checks["directionWheelWrapsWithFractionalPrecision"] = abs(forward-0.75) < 0.001 && abs(app.config.cursor.paint.angle-358.75) < 0.001 && app.config.cursor.paint.colors == stops
        } else { checks["directionControlsAreContinuousWheels"] = false; checks["directionWheelWrapsWithFractionalPrecision"] = false }
        var coloured = Configuration(); coloured.background.style = "solid"; coloured.ansiColors = Configuration.defaultANSIColors
        let colours = Pane(config:coloured,start:false); colours.terminal.feed(text:"\u{1b}[31mMMMMMM\r\n\u{1b}[91mMMMMMM")
        coloured.ansiColors[1] = "FF0000"; coloured.ansiColors[9] = "00FF00"; colours.apply(coloured)
        let bitmap = makeBitmap(for:colours.terminal); draw(colours.terminal,into:bitmap)
        var red = false,green = false
        for y in stride(from:0,to:bitmap.pixelsHigh,by:2) { for x in stride(from:0,to:min(250,bitmap.pixelsWide),by:2) { if let c = bitmap.colorAt(x:x,y:y)?.usingColorSpace(.sRGB) { if c.redComponent > 0.7 && c.greenComponent < 0.2 { red = true }; if c.greenComponent > 0.7 && c.redComponent < 0.2 { green = true } } } }
        checks["ansiPaletteRecoloursExistingIndexedText"] = red && green
        let applicationColours = Pane(config:coloured,start:false)
        applicationColours.terminal.feed(text:"\u{1b}]10;#123456\u{07}\u{1b}]11;#654321\u{07}")
        var unrelatedColourEdit = coloured
        unrelatedColourEdit.window.padding += 1
        applicationColours.apply(unrelatedColourEdit)
        let applicationCore = applicationColours.terminal.getTerminal()
        checks["settingsPreserveApplicationDefaultColours"] = applicationCore.foregroundColor == SwiftTerm.Color(red:0x1212,green:0x3434,blue:0x5656) && applicationCore.backgroundColor == SwiftTerm.Color(red:0x6565,green:0x4343,blue:0x2121)
        unrelatedColourEdit.theme = "paper"; unrelatedColourEdit.palette = nil
        applicationColours.apply(unrelatedColourEdit)
        checks["themeChangeUpdatesTerminalDefaultColours"] = applicationColours.terminal.nativeForegroundColor == unrelatedColourEdit.colors.1 && applicationColours.terminal.nativeBackgroundColor == unrelatedColourEdit.colors.0
        _ = picker.commit { $0.keybindings["newTab"] = "" }
        checks["shortcutsCanBeDisabledAndReloaded"] = (try? Configuration.load().keybindings["newTab"]) == ""
        _ = picker.commit { $0.background.style = "solid" }; picker.refresh()
        checks["offBackgroundHasPlainColourControls"] = !picker.plainBackgroundControls.isHidden && picker.animatedControls.isHidden && picker.backgroundEnabled.state == .off
        _ = picker.commit { $0.keyboardSound.musical = true }
        let everySoundHasScale = picker.soundButtons.allSatisfy { tile in
            tile.performClick(nil)
            return app.config.keyboardSound.style == tile.identifier?.rawValue && (picker.fields["keyboardSound.key"] as? NSControl)?.isEnabled == true && (picker.fields["keyboardSound.mode"] as? NSControl)?.isEnabled == true
        }
        checks["allSoundTilesKeepKeyAndModeAvailable"] = everySoundHasScale && picker.soundButtons.count == Configuration.keyboardSoundStyles.count
        if let mode = picker.fields["keyboardSound.mode"] as? NSPopUpButton { mode.selectItem(at:6); _ = NSApp.sendAction(mode.action!,to:mode.target,from:mode) }
        checks["musicalModePickerPersistsLocrian"] = (try? Configuration.load().keyboardSound.mode) == "locrian"
        if let pattern = picker.fields["keyboardSound.pattern"] as? NSSegmentedControl,let reverb = picker.fields["keyboardSound.reverb"] as? NSSlider {
            pattern.selectedSegment = 3; _ = NSApp.sendAction(pattern.action!,to:pattern.target,from:pattern)
            reverb.doubleValue = 0.63; _ = NSApp.sendAction(reverb.action!,to:reverb.target,from:reverb); picker.flushAudioEdits()
            checks["patternAndReverbControlsPersist"] = (try? Configuration.load().keyboardSound.pattern) == "arpeggiating" && (try? Configuration.load().keyboardSound.reverb) == 0.63
        } else { checks["patternAndReverbControlsPersist"] = false }
        if let musical = picker.fields["keyboardSound.musical"] as? NSButton,let key = picker.fields["keyboardSound.key"] {
            musical.performClick(nil)
            checks["musicalOptionsHideWhenDisabled"] = !app.config.keyboardSound.musical && key.isHiddenOrHasHiddenAncestor && (try? Configuration.load().keyboardSound.musical) == false
            musical.performClick(nil)
            checks["musicalTogglePreservesSavedModeAndPattern"] = app.config.keyboardSound.musical && !key.isHiddenOrHasHiddenAncestor && app.config.keyboardSound.mode == "locrian" && app.config.keyboardSound.pattern == "arpeggiating"
        }
        app.config.fontName = "JetBrainsMonoNFM-Regular"; app.config.typography.ligatures = true; app.persistAppearance(); picker.refresh()
        if let feature = picker.fields["opentype.zero"] as? NSPopUpButton {
            feature.selectItem(at:2); _ = NSApp.sendAction(feature.action!,to:feature.target,from:feature)
            checks["openTypeControlPersistsAndApplies"] = (try? Configuration.load().typography.features["zero"]) == 1
            if let reset = picker.fields["opentype.zero"] as? NSPopUpButton {
                reset.selectItem(at:0); _ = NSApp.sendAction(reset.action!,to:reset.target,from:reset)
                checks["fontDefaultRemovesSavedFeatureOverride"] = (try? Configuration.load().typography.features["zero"]) == nil
            }
        } else { checks["openTypeControlPersistsAndApplies"] = false }
        if let stepper = picker.numericSteppers["typography.lineHeight"] {
            stepper.doubleValue = 1.35; _ = NSApp.sendAction(stepper.action!,to:stepper.target,from:stepper)
            checks["lineHeightControlPersistsAndApplies"] = (try? Configuration.load().typography.lineHeight) == 1.35 && app.active?.workspace.active.terminal.lineHeightMultiplier == 1.35
        }
        if let antialias = picker.fields["typography.antialias"] as? NSButton {
            app.config.typography.antialias = true; app.persistAppearance(); picker.refresh(); antialias.performClick(nil)
            checks["antialiasControlPersistsAndUpdatesTerminalsAndPreview"] = (try? Configuration.load().typography.antialias) == false && app.windows.flatMap(\.workspaces).flatMap(\.panes).allSatisfy { !$0.terminal.antialiasText } && !picker.livePreview.terminalPane.terminal.antialiasText
        } else { checks["antialiasControlPersistsAndUpdatesTerminalsAndPreview"] = false }
        if let encoding = picker.fields["encoding.enabled.SHIFT_JIS"] as? NSButton {
            encoding.performClick(nil)
            checks["advancedEncodingCheckboxUpdatesPersistentMenuChoices"] = (try? Configuration.load().enabledEncodings.contains("SHIFT_JIS")) == false && !TerminalTextEncoding.available(app.config).contains { $0.id == "SHIFT_JIS" }
            encoding.performClick(nil)
            checks["encodingCanBeEnabledAgain"] = (try? Configuration.load().enabledEncodings.contains("SHIFT_JIS")) == true
            let enabledBefore = app.config.enabledEncodings
            app.config.enabledEncodings = ["UTF-8"]; app.persistAppearance(); picker.refresh()
            if let last = picker.fields["encoding.enabled.UTF-8"] as? NSButton {
                last.performClick(nil)
                checks["cannotDisableLastEncodingAndCheckboxReflectsSavedState"] = last.state == .on && app.config.enabledEncodings == ["UTF-8"] && (try? Configuration.load().enabledEncodings) == ["UTF-8"]
            }
            app.config.enabledEncodings = enabledBefore; app.persistAppearance(); picker.refresh()

        } else { checks["advancedEncodingCheckboxUpdatesPersistentMenuChoices"] = false }
        if let close = picker.fields["closeOnExit"] as? NSButton {
            let old = app.config.closeOnExit; close.performClick(nil)
            checks["closeOnExitSettingsControlPersists"] = (try? Configuration.load().closeOnExit) == !old && app.config.closeOnExit == !old
        } else { checks["closeOnExitSettingsControlPersists"] = false }
        app.config = saved; app.persistAppearance(); picker.refresh()
        picker.showWindow(nil)
        var panelsFit = true, sidebarWorks = true
        for name in ["Theme","Colours","Keyboard Sounds","Cursor","Window","Font","Profiles","Closing","Macros","Advanced"] {
            picker.tabs.selectTabViewItem(withIdentifier:name); picker.window?.contentView?.layoutSubtreeIfNeeded()
            if ["Keyboard Sounds","Profiles","Closing","Macros","Advanced"].contains(name) { checks["terminalPreviewIsContextualToVisualSettings"] = picker.livePreview.isHidden }
            else { checks["terminalPreviewReturnsForVisualSettings"] = !picker.livePreview.isHidden }
            sidebarWorks = sidebarWorks && picker.navigation.selectedRow >= 0 && picker.tabs.tabViewType == .noTabsNoBorder
            if let scroll = picker.scrollViews[name],let document = scroll.documentView {
                panelsFit = panelsFit && abs(document.frame.width-scroll.contentView.bounds.width) < 1
                if let page = picker.pages[name] { panelsFit = panelsFit && page.frame.width > 500 && page.frame.maxX <= document.bounds.maxX }
            } else { panelsFit = false }
            if let root = picker.window?.contentView,let bitmap = root.bitmapImageRepForCachingDisplay(in:root.bounds) {
                root.cacheDisplay(in:root.bounds,to:bitmap)
                let folder = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!).deletingLastPathComponent()
                try? bitmap.representation(using:.png,properties:[:])?.write(to:folder.appendingPathComponent("Appearance-"+name.replacingOccurrences(of:" ",with:"")+".png"))
            }
            if name == "Advanced",let target = picker.fields["enabledEncodings"],let scroll = picker.scrollViews[name],let document = scroll.documentView {
                let rect = target.convert(target.bounds,to:document).insetBy(dx:0,dy:-55)
                document.scrollToVisible(rect); picker.window?.contentView?.layoutSubtreeIfNeeded()
                if let root = picker.window?.contentView { capturePreview(root,name:"Appearance-Encodings.png") }
                scroll.contentView.scroll(to:.zero); scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        var resizedFit = true
        for size in [NSSize(width:940,height:700),NSSize(width:1180,height:900)] {
            picker.window?.setContentSize(size)
            for name in ["Keyboard Sounds","Window","Cursor","Colours","Font"] {
                picker.tabs.selectTabViewItem(withIdentifier:name); picker.window?.contentView?.layoutSubtreeIfNeeded()
                if let scroll = picker.scrollViews[name],let document = scroll.documentView {
                    resizedFit = resizedFit && abs(document.frame.width-scroll.contentView.bounds.width) < 1
                    for field in picker.fields.values where field.window === picker.window && !field.isHiddenOrHasHiddenAncestor {
                        let frame = field.convert(field.bounds,to:document)
                        resizedFit = resizedFit && frame.minX >= -1 && frame.maxX <= document.bounds.width+1
                    }
                }
            }
        }
        checks["settingsControlsStayInsideNarrowAndWideWindows"] = resizedFit
        picker.window?.setContentSize(NSSize(width:980,height:800))
        checks["settingsSidebarTracksSelectedSection"] = sidebarWorks
        checks["settingsPagesFitConsistentContentWidth"] = panelsFit
        checks["keyboardSoundControlsIncludeKeyModeAndVolume"] = picker.fields["keyboardSound.enabled"] is NSButton && picker.fields["keyboardSound.style"] is NSStackView && picker.fields["keyboardSound.mode"] is NSPopUpButton && picker.fields["keyboardSound.key"] is NSPopUpButton && picker.fields["keyboardSound.volume"] is NSSlider
        picker.window?.orderOut(nil)
        app.config = saved; app.persistAppearance()
        checks["opacityOnlyAppearsInAppearance"] = view?.items.contains(where: { $0.title == "Opacity" }) == false && picker.fields["window.opacity"] is NSSlider && picker.fields["window.glassMode"] is NSPopUpButton
    }

    static func activateValidationApp() {
        NSApp.activate(ignoringOtherApps:true)
        if !NSApp.isActive,Bundle.main.bundleURL.lastPathComponent == "Moth Validation.app" {
            let open = Process(); open.executableURL = URL(fileURLWithPath:"/usr/bin/open"); open.arguments = ["-a",Bundle.main.bundlePath]; open.standardOutput = FileHandle.nullDevice; open.standardError = FileHandle.nullDevice
            try? open.run(); open.waitUntilExit()
        }
    }
    static func focusForKeyboardTest(_ controller: TerminalWindowController) {
        guard let window = controller.window else { return }
        activateValidationApp(); window.makeKeyAndOrderFront(nil)
        let deadline = Date().addingTimeInterval(0.5)
        while (!window.isKeyWindow || !NSApp.isActive), Date() < deadline {
            if let event = NSApp.nextEvent(matching:.any,until:Date().addingTimeInterval(0.01),inMode:.default,dequeue:true) { NSApp.sendEvent(event) }
            RunLoop.current.run(mode:.default,before:Date().addingTimeInterval(0.01))
            window.makeKeyAndOrderFront(nil)
        }
    }

    static func activationClickChecks(app: App, into checks: inout [String:Bool]) {
        let previous = app.active, controller = TerminalWindowController(application:app)
        app.windows.append(controller);controller.showWindow(nil)
        guard let window = controller.window else { checks["paneClickFixture"] = false;return }
        defer { controller.stop();window.close();previous?.window?.makeKeyAndOrderFront(nil) }
        window.setContentSize(NSSize(width:1000,height:650));controller.content.layoutSubtreeIfNeeded()
        let workspace = controller.workspace
        focusForKeyboardTest(controller)
        let original = workspace.active!
        window.makeFirstResponder(original.terminal)
        let focusedBeforeSplit = original.terminal.hasFocus
        workspace.split(vertical:true,config:app.config);controller.content.layoutSubtreeIfNeeded()
        guard workspace.panes.count == 2 else { checks["paneClickFixture"] = false;return }
        let first = workspace.panes[0],second = workspace.panes[1]
        checks["splitTransfersCursorFocusToNewPane"] = focusedBeforeSplit && !first.terminal.hasFocus && second.terminal.hasFocus && window.firstResponder === second.terminal
        if checks["splitTransfersCursorFocusToNewPane"] == false { print("SPLIT_CURSOR_FOCUS",focusedBeforeSplit,first.terminal.hasFocus,second.terminal.hasFocus,window.firstResponder === second.terminal) }
        window.makeFirstResponder(first.terminal)
        func click(_ pane: Pane, gutter: Bool) -> Bool {
            let target: NSView = gutter ? pane:pane.terminal
            let local = gutter ? NSPoint(x:2,y:pane.bounds.midY):NSPoint(x:30,y:pane.terminal.bounds.midY)
            let point = target.convert(local,to:nil)
            let down = NSEvent.mouseEvent(with:.leftMouseDown,location:point,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
            // Verify the gate AppKit uses for an activating click, then exercise
            // actual window hit testing and first-responder routing. Physical
            // cross-application activation still requires an interactive check.
            let accepts = target.acceptsFirstMouse(for:down)
            if accepts {
                window.sendEvent(down)
                let up = NSEvent.mouseEvent(with:.leftMouseUp,location:point,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,eventNumber:2,clickCount:1,pressure:0)!
                window.sendEvent(up)
            }
            return accepts && window.firstResponder === pane.terminal && workspace.active === pane
        }
        checks["firstClickFocusesClickedTerminalPane"] = click(second,gutter:false)
        checks["firstClickMovesFocusBackToOtherPane"] = click(first,gutter:false)
        checks["firstClickInPanePaddingFocusesItsTerminal"] = click(second,gutter:true)
        let recorder = MacroRecorder.shared;recorder.start(second.terminal)
        let key = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,context:nil,characters:"x",charactersIgnoringModifiers:"x",isARepeat:false,keyCode:7)!
        window.sendEvent(key)
        checks["typingAfterPaneClickReachesClickedPane"] = recorder.finish().keys.joined() == "x"
    }

    static func paneClosingChecks(app: App, into checks: inout [String:Bool]) {
        let previous = app.active, confirmation = app.config.closeConfirmation.enabled
        app.config.closeConfirmation.enabled = false
        let controller = TerminalWindowController(application:app)
        app.windows.append(controller)
        controller.window?.setContentSize(NSSize(width:1100,height:700)); controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
        controller.content.layoutSubtreeIfNeeded()
        let ws = controller.workspace
        ws.split(vertical:true,config:app.config); ws.split(vertical:false,config:app.config)
        controller.content.layoutSubtreeIfNeeded()
        checks["splitPanesHaveCloseControls"] = ws.panes.count == 3 && ws.panes.allSatisfy { !$0.closeButton.isHidden }
        controller.content.layoutSubtreeIfNeeded()
        checks["paneCloseButtonsAlignWithScrollbars"] = ws.panes.allSatisfy { pane in
            guard let scroller = pane.terminal.subviews.first(where: { $0 is NSScroller }) else { return false }
            return abs(scroller.convert(scroller.bounds,to:pane).midX-pane.closeButton.frame.midX) < 0.5
        }
        func splitCount(_ view: NSView) -> Int { (view is NSSplitView ? 1 : 0)+view.subviews.reduce(0) { $0+splitCount($1) } }
        focusForKeyboardTest(controller)
        let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:0,windowNumber:controller.window!.windowNumber,context:nil,characters:"w",charactersIgnoringModifiers:"w",isARepeat:false,keyCode:13)!
        let handled = NSApp.mainMenu?.performKeyEquivalent(with:event) == true
        if !handled || ws.panes.count != 2 { print("Close dispatch:",handled,"active app:",NSApp.isActive,"key:",String(describing:NSApp.keyWindow?.windowController),"expected key:",controller.window?.isKeyWindow == true,"target:",app.active === controller) }
        checks["commandWCollapsesNestedSplit"] = handled && ws.panes.count == 2 && splitCount(ws.root) == 1
        if ws.panes.count == 2 {
            let survivor = ws.panes[1], pid = ws.panes[1].terminal.process.shellPid
            ws.panes[0].closeButton.performClick(nil)
            controller.content.layoutSubtreeIfNeeded()
            checks["paneCloseButtonCollapsesLastSplit"] = ws.panes.count == 1 && splitCount(ws.root) == 0 && ws.root.subviews.first === survivor && abs(survivor.frame.width-ws.root.bounds.width) < 1 && abs(survivor.frame.height-ws.root.bounds.height) < 1
            checks["closingSplitPreservesSurvivingSession"] = survivor.terminal.process.shellPid == pid && survivor.terminal.process.running && survivor.closeButton.isHidden
        } else { checks["paneCloseButtonCollapsesLastSplit"] = false; checks["closingSplitPreservesSurvivingSession"] = false }
        controller.stop(); controller.window?.close(); app.config.closeConfirmation.enabled = confirmation
        previous?.window?.makeKeyAndOrderFront(nil)
    }

    static func livePaneMaximizationChecks(completion:@escaping ([String:Bool])->Void) {
        var config=Configuration();config.shell="/bin/sh";config.advanced.loginShell=false
        config.advanced.environment=["PS1":"$ ","ENV":"/dev/null","HISTFILE":"/dev/null"]
        func row()->SavedSplit { .split(vertical:true,fraction:0.33,first:.pane,second:.split(vertical:true,fraction:0.5,first:.pane,second:.pane)) }
        let tree=SavedSplit.split(vertical:false,fraction:0.33,first:row(),second:.split(vertical:false,fraction:0.5,first:row(),second:row()))
        let ws=Workspace(config:config,startProcesses:true,saved:SavedTab(root:tree,activePane:4))
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:1500,height:1000),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.contentView=ws.root;ws.root.layoutSubtreeIfNeeded();ws.applyRestoredGeometry()
        let panes=ws.orderedPanes,pids=ws.orderedPanes.map{$0.terminal.process.shellPid}
        ws.toggleMaximizePane()
        for (index,pane) in panes.enumerated() { pane.terminal.send(txt:"printf 'MOTH_ZOOM_\(index)\\n'\r") }
        let deadline=ProcessInfo.processInfo.systemUptime+6
        func check(){
            let output=panes.enumerated().allSatisfy { index,pane in pane.terminal.getTerminal().exportPlainText().contains("MOTH_ZOOM_\(index)\r") || pane.terminal.getTerminal().find("MOTH_ZOOM_\(index)").matches.count>=2 }
            if !output,ProcessInfo.processInfo.systemUptime<deadline { DispatchQueue.main.asyncAfter(deadline:.now()+0.1){check()};return }
            var results:[String:Bool]=[:]
            results["allNineShellsSurviveMaximisation"]=pids.allSatisfy{$0>0 && kill($0,0)==0} && ws.orderedPanes.map{$0.terminal.process.shellPid}==pids
            results["hiddenPanesKeepReceivingPTYOutput"]=output
            ws.focusPane(panes[8]);ws.restoreSplitLayout()
            results["restoringAndCyclingKeepOriginalShellProcesses"]=ws.orderedPanes.map{$0.terminal.process.shellPid}==pids && panes.allSatisfy{$0.terminal.process.running}
            ws.stop();window.close();completion(results)
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.3){check()}
    }
    static func navigationShortcutChecks(_ host: TerminalWindowController, into checks: inout [String: Bool]) {
        focusForKeyboardTest(host)
        func press(_ character: String, _ code: UInt16, shift: Bool = false) -> Bool {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.command, .shift] : .command,
                timestamp: 0, windowNumber: host.window!.windowNumber, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: code)!
            return NSApp.mainMenu?.performKeyEquivalent(with: event) == true
        }
        host.application.splitRight(nil)
        host.application.splitDown(nil)
        let panes = host.workspace.orderedPanes
        guard panes.count == 3 else { checks["navigationSplits"] = false; return }
        host.workspace.focusPane(panes[0])
        checks["previousPaneWraps"] = press("[", 33) && host.workspace.active === panes[2]
        checks["previousPaneMovesBack"] = press("[", 33) && host.workspace.active === panes[1]
        checks["nextPaneMovesForward"] = press("]", 30) && host.workspace.active === panes[2]
        host.newTab(nil)
        host.newTab(nil)
        host.selectTab(at: 0)
        checks["previousTabWraps"] = press("{", 33, shift: true) && host.index == 2
        checks["previousTabMovesBack"] = press("{", 33, shift: true) && host.index == 1
        checks["nextTabMovesForward"] = press("}", 30, shift: true) && host.index == 2
    }
    static func paneMaximizationChecks(into checks:inout [String:Bool]) {
        let config=Configuration()
        func row()->SavedSplit { .split(vertical:true,fraction:0.33,first:.pane,second:.split(vertical:true,fraction:0.5,first:.pane,second:.pane)) }
        let tree=SavedSplit.split(vertical:false,fraction:0.33,first:row(),second:.split(vertical:false,fraction:0.5,first:row(),second:row()))
        let ws=Workspace(config:config,startProcesses:false,saved:SavedTab(root:tree,activePane:4))
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:1500,height:1000),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.contentView=ws.root;ws.root.layoutSubtreeIfNeeded();ws.applyRestoredGeometry()
        let original=ws.orderedPanes,target=ws.active!
        for (index,pane) in original.enumerated() { pane.terminal.feed(text:"pane \(index) history\r\n") }
        target.terminal.selectAll(nil)
        let selection=target.terminal.getSelection()
        let history=original.map{$0.terminal.getTerminal().exportPlainText()}
        func same(_ left:SavedSplit,_ right:SavedSplit)->Bool {
            switch (left,right) {
            case (.pane,.pane):return true
            case let (.split(v,x,a,b),.split(w,y,c,d)):return v==w && abs(x-y)<0.01 && same(a,c) && same(b,d)
            default:return false
            }
        }
        do {
            let before=try ws.savedTab()
            ws.toggleMaximizePane()
            checks["maximisePaneFillsTab"] = ws.isPaneMaximized && ws.root.subviews.count==1 && ws.root.subviews.first === target && abs(target.bounds.width-ws.root.bounds.width)<1 && abs(target.bounds.height-ws.root.bounds.height)<1
            checks["maximiseKeepsAllNinePaneObjects"] = ws.panes.count==9 && zip(ws.orderedPanes,original).allSatisfy{$0 === $1}
            let during=try ws.savedTab();try during.root.validate()
            checks["savingWhileMaximisedPreservesWholeLayout"] = during.root.paneCount==9 && same(before.root,during.root) && during.activePane==before.activePane
            checks["maximisePreservesSelection"] = selection != nil && target.terminal.getSelection()==selection
            window.setContentSize(NSSize(width:1600,height:1100));ws.root.layoutSubtreeIfNeeded()
            ws.toggleMaximizePane()
            let after=try ws.savedTab()
            checks["restoreAfterResizeKeepsDividerRatios"] = !ws.isPaneMaximized && same(before.root,after.root)
            checks["restoreKeepsPaneHistory"] = zip(original,history).allSatisfy{$0.terminal.getTerminal().exportPlainText()==$1}
            ws.toggleMaximizePane();ws.focusPane(original[5])
            checks["cyclingPanesWhileMaximisedKeepsMaximisedView"] = ws.isPaneMaximized && ws.active === original[5] && ws.root.subviews.first === original[5]
            ws.close(original[5])
            checks["closingMaximisedPaneRestoresRemainingSplits"] = !ws.isPaneMaximized && ws.panes.count==8 && ws.orderedPanes.count==8
            ws.toggleMaximizePane();let detached=ws.active!
            checks["detachingMaximisedPaneRestoresLayout"] = ws.detach(detached) && !ws.isPaneMaximized && ws.panes.count==7 && ws.orderedPanes.count==7
            detached.stop()
            checks["maximiseShortcutIsCommandShiftReturn"] = Configuration.shortcut(config.keybindings["toggleMaximizePane"] ?? "")?.0=="\r" && Configuration.shortcut(config.keybindings["toggleMaximizePane"] ?? "")?.1 == [.command,.shift]
            let legacy=try JSONDecoder().decode(Configuration.self,from:Data("{\"keybindings\":{\"newWindow\":\"cmd+n\"}}".utf8))
            checks["existingPreferencesGetPreviousShortcuts"] = legacy.keybindings["previousPane"] == "cmd+[" && legacy.keybindings["previousTab"] == "cmd+shift+["
            let conflicts = try JSONDecoder().decode(Configuration.self, from: Data(#"{"keybindings":{"newWindow":"cmd+["},"macros":{"Test":{"text":"date","shortcut":"shift+cmd+["}}}"#.utf8))
            checks["previousShortcutsRespectBindingsAndMacros"] = conflicts.keybindings["previousPane"] == "" && conflicts.keybindings["previousTab"] == ""
            checks["existingPreferencesGetMaximiseShortcut"] = legacy.keybindings["toggleMaximizePane"]=="cmd+shift+return"
            let reserved=try JSONDecoder().decode(Configuration.self,from:Data("{\"keybindings\":{\"newWindow\":\"cmd+shift+return\"}}".utf8))
            checks["maximiseMigrationRespectsShortcutConflicts"] = reserved.keybindings["toggleMaximizePane"]==""
            let macroConfig=try JSONDecoder().decode(Configuration.self,from:Data("{\"macros\":{\"Test\":{\"text\":\"date\",\"shortcut\":\"cmd+shift+enter\"}}}".utf8))
            try macroConfig.validate()
            checks["maximiseMigrationRespectsMacroShortcuts"] = macroConfig.keybindings["toggleMaximizePane"]==""
        } catch { print("Maximisation checks:",error);checks["maximiseLayoutChecksComplete"]=false }
        ws.stop();window.close()
    }
    private static func sixPaneTab(left: Double = 0.25, middle fraction: Double = 0.595) -> SavedTab {
        let pair = SavedSplit.split(vertical:false, fraction:0.5, first:.pane, second:.pane)
        let middle = SavedSplit.split(vertical:true, fraction:fraction, first:.pane, second:.pane)
        let lower = SavedSplit.split(vertical:false, fraction:0.5, first:middle, second:.pane)
        let right = SavedSplit.split(vertical:false, fraction:1.0/3, first:.pane, second:lower)
        let layout = SavedSplit.split(vertical:true, fraction:left, first:pair, second:right)
        return SavedTab(root:layout, activePane:4)
    }

    private static func splitDividerChecks(into checks: inout [String:Bool]) {
        // Simulate a constraint update re-entering the same split from
        // setPosition. Limit the probe to one re-entry even on a regression.
        final class ReentrantSplit: TerminalSplitView {
            var probing = false
            var adjustments = 0
            var requestedPosition: CGFloat?
            override func setPosition(_ position: CGFloat, ofDividerAt index: Int) {
                requestedPosition = position
                if probing {
                    adjustments += 1
                    if adjustments == 1 {
                        resizeSubviews(withOldSize:NSSize(width:bounds.width + 1,height:bounds.height))
                    }
                }
                super.setPosition(position,ofDividerAt:index)
            }
        }
        let probe = ReentrantSplit(frame:NSRect(x:0,y:0,width:600,height:300))
        probe.isVertical = true
        for _ in 0..<2 { probe.addArrangedSubview(NSView(frame:NSRect(x:0,y:0,width:290,height:300))) }
        probe.adjustSubviews()
        probe.probing = true
        probe.resizeSubviews(withOldSize:NSSize(width:590,height:300))
        let firstPass = probe.adjustments
        probe.resizeSubviews(withOldSize:NSSize(width:610,height:300))
        checks["splitResizeRejectsReentryAndResumes"] = firstPass == 1 && probe.adjustments == 2

        // Inspect the request itself, before AppKit can correct an invalid target.
        probe.probing = false
        probe.requestedPosition = nil
        probe.resizeSubviews(withOldSize:NSSize(width:1200,height:300))
        checks["resizeClampsDividerBeforeLayout"] = probe.requestedPosition == 200

        let ws = Workspace(config:Configuration(), startProcesses:false, saved:sixPaneTab())
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1200,height:720), styleMask:[.borderless], backing:.buffered, defer:false)
        window.isReleasedWhenClosed = false
        defer { ws.stop(); window.close() }
        ws.root.wantsLayer = true
        window.contentView = ws.root
        window.orderFront(nil)
        ws.root.layoutSubtreeIfNeeded()
        ws.applyRestoredGeometry()
        func checkDividers(_ view: NSView) -> Int {
            guard let split = view as? TerminalSplitView else { return 0 }
            let children = split.arrangedSubviews
            guard children.count == 2 else { return -1 }
            let a = children[0].frame, b = children[1].frame
            let gap = split.isVertical
                ? CGRect(x:a.maxX, y:0, width:b.minX-a.maxX, height:split.bounds.height)
                : CGRect(x:0, y:a.maxY, width:split.bounds.width, height:b.minY-a.maxY)
            let stale = split.isVertical
                ? gap.offsetBy(dx:-a.width/2, dy:0)
                : gap.offsetBy(dx:0, dy:-a.height/2)
            // Sample the actual gap and the middle of a pane after a stale draw request.
            func alpha(at point: NSPoint) -> CGFloat {
                guard let image = NSBitmapImageRep(bitmapDataPlanes:nil, pixelsWide:2, pixelsHigh:2,
                    bitsPerSample:8, samplesPerPixel:4, hasAlpha:true,
                    isPlanar:false, colorSpaceName:.deviceRGB, bytesPerRow:0, bitsPerPixel:0),
                    let context = NSGraphicsContext(bitmapImageRep:image) else { return -1 }
                NSGraphicsContext.saveGraphicsState()
                defer { NSGraphicsContext.restoreGraphicsState() }
                NSGraphicsContext.current = context
                let cg = context.cgContext
                cg.clear(CGRect(x:0,y:0,width:2,height:2))
                cg.scaleBy(x:2,y:2)
                cg.translateBy(x:0.5-point.x,y:0.5-point.y)
                split.drawDivider(in:stale)
                return image.colorAt(x:0,y:0)?.alphaComponent ?? -1
            }
            let line = alpha(at:NSPoint(x:gap.midX,y:gap.midY))
            let inside = alpha(at:NSPoint(x:stale.midX,y:stale.midY))
            guard line > 0, inside == 0 else {
                print("Unexpected divider coverage",gap,line,inside)
                return -1
            }
            return 1 + checkDividers(children[0]) + checkDividers(children[1])
        }
        var valid = true
        var cursorsAligned = true, intact = true
        let prompt = "01234567890123456789012$ "
        for pane in ws.panes {
            pane.terminal.feed(text:String(repeating:"row\r\n",count:50)+prompt)
        }
        let steps = Array(0...12) + Array((0..<12).reversed())
        let sizes = [NSSize(width:1296,height:740),NSSize(width:1230,height:726)]
            + steps.map { NSSize(width:1127+$0,height:697+$0) }
            + [NSSize(width:1230,height:540)]
        func checkLayout() {
            ws.root.layoutSubtreeIfNeeded()
            // Check before drawing or subsequent shell output can correct the caret.
            for pane in ws.panes {
                let view = pane.terminal, frame = view.caretFrame
                let cursor = view.getTerminal().getCursorLocation()
                if cursor.x != prompt.count || !view.getTerminal().exportPlainText().contains(prompt.dropLast()) {
                    if intact { print("Shortened prompt",cursor.x,view.getTerminal().cols,view.frame.size) }
                    intact = false
                }
                let expected = NSPoint(x:CGFloat(cursor.x)*frame.width,
                                       y:view.frame.height-CGFloat(cursor.y+1)*frame.height)
                if frame.origin != expected {
                    if cursorsAligned { print("Caret after resize",frame.origin,"expected",expected) }
                    cursorsAligned = false
                }
            }
            window.displayIfNeeded()
            CATransaction.flush()
            if checkDividers(ws.root.subviews[0]) != 5 { valid = false }
        }
        for size in sizes {
            window.setContentSize(size)
            checkLayout()
        }
        checks["splitResizePreservesPrompt"] = intact
        // Drag the horizontal divider below two side-by-side terminals.
        if let root = ws.root.subviews.first as? TerminalSplitView,
           let right = root.arrangedSubviews.last as? TerminalSplitView,
           let lower = right.arrangedSubviews.last as? TerminalSplitView,
           let middle = lower.arrangedSubviews.first as? TerminalSplitView {
            let original = middle.frame.height
            let widths = middle.arrangedSubviews.map { $0.frame.width }
            var moved = false
            for delta in steps + [40, 20, 0, -40, -20, 0] {
                lower.setPosition(original + CGFloat(delta), ofDividerAt:0)
                checkLayout()
                if abs(middle.frame.height-original) > 1 { moved = true }
                if middle.arrangedSubviews.map({ $0.frame.width }) != widths { intact = false }
            }
            checks["horizontalDividerPreservesNestedPromptsAndWidths"] = moved && intact

            // Moving the outer divider changes both nested grids in the same pass.
            window.setContentSize(NSSize(width:1360,height:660))
            ws.root.layoutSubtreeIfNeeded()
            middle.setPosition(middle.bounds.width * 0.41, ofDividerAt:0)
            let panes = middle.arrangedSubviews.compactMap { $0 as? Pane }
            let initialColumns = panes.map { $0.terminal.getTerminal().cols }
            var resizedBoth = false
            for offset in steps + [60, 100, 30, -20, 0] {
                root.setPosition(500 + CGFloat(offset), ofDividerAt:0)
                checkLayout()
                if panes.count == 2 && zip(panes,initialColumns).allSatisfy({ $0.0.terminal.getTerminal().cols != $0.1 }) {
                    resizedBoth = true
                }
            }
            checks["verticalDividerPreservesNestedPrompts"] = resizedBoth && intact
            // Exercise uneven splits near their minimum sizes, then expand again.
            func fraction(_ split: TerminalSplitView) -> CGFloat {
                split.arrangedSubviews[0].frame.width / (split.bounds.width - split.dividerThickness)
            }
            let outerRatio = fraction(root), innerRatio = fraction(middle)
            var stable = true
            for width in [1600, 1200, 1360, 1580, 1150, 1360] {
                window.setContentSize(NSSize(width:width, height:660))
                ws.root.layoutSubtreeIfNeeded()
                if abs(fraction(root)-outerRatio) > 0.015 || abs(fraction(middle)-innerRatio) > 0.015 {
                    print("Split ratios",outerRatio,innerRatio,fraction(root),fraction(middle))
                    stable = false
                }
            }
            checks["nestedSplitResizePreservesProportions"] = stable
            for width in [610, 611, 610, 680, 700, 1250, 675, 640, 1360] {
                window.setContentSize(NSSize(width:width,height:460))
                ws.root.layoutSubtreeIfNeeded()
                root.setPosition(CGFloat(width)*0.48,ofDividerAt:0)
                ws.root.layoutSubtreeIfNeeded()
            }
            checks["nestedSplitResizeRecoversFromMinimum"] = middle.bounds.width > 600
        } else {
            checks["horizontalDividerPreservesNestedPromptsAndWidths"] = false
            checks["verticalDividerPreservesNestedPrompts"] = false
        }
        checks["dividersStayBetweenPanes"] = valid
        checks["splitCursorsTrackResizedGrid"] = cursorsAligned
    }

    static func splitGeometryChecks(into checks: inout [String:Bool]) {
        splitDividerChecks(into: &checks)
        var proportions = true,alignment = true,coverage = true
        for secondVertical in [true,false] { for closing in 0..<3 {
            let ws = Workspace(config:Configuration(),startProcesses:false)
            let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1100,height:700),styleMask:[.borderless],backing:.buffered,defer:false); window.isReleasedWhenClosed = false; window.contentView = ws.root
            window.orderFront(nil); ws.root.layoutSubtreeIfNeeded(); ws.split(vertical:true,config:Configuration()); ws.split(vertical:secondVertical,config:Configuration())
            window.setContentSize(NSSize(width:1300,height:760)); ws.root.layoutSubtreeIfNeeded()
            if ws.panes.count == 3 { ws.active = ws.panes[closing]; ws.closeActive() }
            ws.root.layoutSubtreeIfNeeded()
            if let split = ws.root.subviews.first as? NSSplitView,split.arrangedSubviews.count == 2,ws.panes.count == 2 {
                let available = (split.isVertical ? split.bounds.width : split.bounds.height)-split.dividerThickness
                let first = split.isVertical ? split.arrangedSubviews[0].frame.width : split.arrangedSubviews[0].frame.height
                proportions = proportions && abs(first/available-0.5) < 0.015
                let area = ws.panes.reduce(CGFloat(0)) { $0+$1.frame.width*$1.frame.height }
                let expected = ws.root.bounds.width*ws.root.bounds.height-split.dividerThickness*(split.isVertical ? split.bounds.height : split.bounds.width)
                coverage = coverage && abs(area-expected) < 4*max(ws.root.bounds.width,ws.root.bounds.height)
                for pane in ws.panes {
                    if let scroller = pane.terminal.subviews.first(where: { $0 is NSScroller }) { alignment = alignment && abs(scroller.convert(scroller.bounds,to:pane).midX-pane.closeButton.frame.midX) < 0.5 } else { alignment = false }
                }
            } else { proportions = false; coverage = false; alignment = false }
            ws.stop(); window.close()
        } }
        checks["closingAnyOfThreePanesPreservesSplitProportions"] = proportions
        checks["closeControlsTrackExpandedPaneScrollbars"] = alignment
        checks["closedSplitLeavesNoEmptyArea"] = coverage
        // Nine panes form a useful three-by-three workspace. Check both live
        // splitting and the deepest serialised tree that nine leaves can form.
        func row(_ count:Int)->SavedSplit {
            count == 1 ? .pane:.split(vertical:true,fraction:1/Double(count),first:.pane,second:row(count-1))
        }
        let eight=SavedSplit.split(vertical:false,fraction:1.0/3,first:row(3),second:.split(vertical:false,fraction:0.5,first:row(3),second:row(2)))
        let nineWS=Workspace(config:Configuration(),startProcesses:false,saved:SavedTab(root:eight,activePane:7))
        let nineWindow=NSWindow(contentRect:NSRect(x:0,y:0,width:1500,height:1000),styleMask:[.borderless],backing:.buffered,defer:false)
        nineWindow.isReleasedWhenClosed=false;nineWindow.contentView=nineWS.root
        nineWS.root.layoutSubtreeIfNeeded();nineWS.applyRestoredGeometry()
        nineWS.split(vertical:true,config:Configuration());nineWS.root.layoutSubtreeIfNeeded()
        checks["ninthPaneCanBeCreated"] = nineWS.panes.count == 9
        nineWS.active=nineWS.orderedPanes.first
        let hasSpace=(nineWS.active?.bounds.width ?? 0)>=420
        nineWS.split(vertical:true,config:Configuration())
        checks["tenthPaneIsRejectedEvenWithSpace"] = hasSpace && nineWS.panes.count == 9
        do {
            let saved=try nineWS.savedTab();try saved.root.validate()
            let data=try JSONEncoder().encode(saved)
            let decoded=try JSONDecoder().decode(SavedTab.self,from:data);try decoded.root.validate()
            checks["ninePaneLayoutRoundTrips"] = decoded.root.paneCount == 9
            let restored=Workspace(config:Configuration(),startProcesses:false,saved:decoded)
            checks["ninePaneLayoutRestores"] = restored.panes.count == 9;restored.stop()
            try row(9).validate();checks["deeplyNestedNinePaneLayoutAllowed"] = true
        } catch { print("Nine-pane layout:",error);checks["ninePaneLayoutRoundTrips"]=false }
        do { try row(10).validate();checks["tenPaneLayoutRejected"]=false } catch { checks["tenPaneLayoutRejected"]=true }
        nineWS.stop();nineWindow.close()
    }
    static func savedLayoutChecks(app: App,into checks: inout [String:Bool]) {
        let previous = app.active,source = TerminalWindowController(application:app)
        source.window?.setContentSize(NSSize(width:1100,height:700)); source.showWindow(nil); source.window?.makeKeyAndOrderFront(nil); source.content.layoutSubtreeIfNeeded()
        source.workspace.split(vertical:true,config:app.config); source.workspace.split(vertical:false,config:app.config)
        if let split = source.workspace.root.subviews.first as? NSSplitView { split.setPosition((split.bounds.width-split.dividerThickness)*0.35,ofDividerAt:0) }
        source.newTab(nil); source.workspace.split(vertical:false,config:app.config); source.selectTab(at:0); source.content.layoutSubtreeIfNeeded()
        let path = Configuration.url.deletingLastPathComponent().appendingPathComponent("layout-store-test.json")
        do {
            let saved = try SavedWindowLayout.capture(source,name:"Daily Work"); try WindowLayoutStore.save(saved,to:path)
            let loaded = try WindowLayoutStore.load(from:path)
            checks["namedWindowLayoutPersistsTabsAndSplits"] = loaded.count == 1 && loaded[0].name == "Daily Work" && loaded[0].tabs.count == 2 && loaded[0].tabs.map { $0.root.paneCount } == [3,2] && loaded[0].activeTab == 0
            let restored = TerminalWindowController(application:app,savedLayout:loaded[0]); restored.showWindow(nil); restored.window?.makeKeyAndOrderFront(nil); restored.content.layoutSubtreeIfNeeded(); restored.workspace.applyRestoredGeometry()
            let again = try SavedWindowLayout.capture(restored,name:"Restored")
            func nodesEqual(_ left: SavedSplit,_ right: SavedSplit) -> Bool {
                switch (left,right) { case (.pane,.pane):return true; case let (.split(v,x,a,b),.split(w,y,c,d)):return v == w && abs(x-y) < 0.015 && nodesEqual(a,c) && nodesEqual(b,d); default:return false }
            }
            checks["restoredLayoutKeepsDividerRatiosAndActiveTab"] = saved.activeTab == again.activeTab && zip(saved.tabs,again.tabs).allSatisfy { pair in nodesEqual(pair.0.root,pair.1.root) && pair.0.activePane == pair.1.activePane }
            let originalPIDs = Set(source.workspaces.flatMap(\.panes).map { $0.terminal.process.shellPid })
            checks["restoredLayoutStartsFreshShells"] = restored.workspaces.flatMap(\.panes).allSatisfy { $0.terminal.process.running && !originalPIDs.contains($0.terminal.process.shellPid) }
            restored.selectTab(at:1); restored.content.layoutSubtreeIfNeeded(); restored.workspace.applyRestoredGeometry()
            checks["restoredInactiveTabGetsItsSplitGeometry"] = restored.workspace.panes.count == 2 && (restored.workspace.root.subviews.first as? NSSplitView)?.isVertical == false
            restored.stop(); restored.window?.close()
            let chooser = WindowLayoutChooser(application:app,storeURL:path); app.layoutChooser = chooser
            app.buildMenu()
            let shortcut = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[.command,.shift],timestamp:0,windowNumber:source.window!.windowNumber,context:nil,characters:"R",charactersIgnoringModifiers:"R",isARepeat:false,keyCode:15)!
            checks["commandShiftROpensSavedLayoutChooser"] = NSApp.mainMenu?.performKeyEquivalent(with:shortcut) == true && chooser.window?.isVisible == true
            chooser.search.stringValue = "Daily"; chooser.controlTextDidChange(Notification(name:NSControl.textDidChangeNotification,object:chooser.search))
            checks["savedLayoutChooserFiltersByName"] = chooser.table.numberOfRows == 1
            let before = app.windows.count
            _ = NSApp.sendAction(chooser.search.action!,to:chooser.search.target,from:chooser.search)
            let opened = app.windows.last
            checks["layoutChooserOpensNamedMultiTabWindow"] = app.windows.count == before+1 && opened?.workspaces.count == 2 && opened?.workspaces.flatMap(\.panes).count == 5
            if app.windows.count > before { opened?.stop(); opened?.window?.close() }
            chooser.window?.close(); app.layoutChooser = nil
            try WindowLayoutStore.rename(saved.id,to:"Writing",at:path)
            checks["savedLayoutsCanBeRenamed"] = try WindowLayoutStore.load(from:path).first?.name == "Writing"
            try WindowLayoutStore.remove(saved.id,from:path)
            checks["savedLayoutsCanBeDeleted"] = try WindowLayoutStore.load(from:path).isEmpty
            var invalid = saved; invalid.activeTab = 99
            do { try invalid.validate(); checks["invalidSavedLayoutRejected"] = false } catch { checks["invalidSavedLayoutRejected"] = true }
        } catch { print("Layout tests:",error); checks["namedWindowLayoutPersistsTabsAndSplits"] = false }
        source.stop(); source.window?.close(); previous?.window?.makeKeyAndOrderFront(nil)
        let migration = Configuration.url.deletingLastPathComponent().appendingPathComponent("layout-shortcuts.toml")
        do {
            let text = try Configuration.document(Configuration()).replacingOccurrences(of:"reloadConfig = \"cmd+alt+r\"",with:"reloadConfig = \"cmd+shift+r\"").components(separatedBy:"\n").filter { !$0.hasPrefix("openLayouts =") }.joined(separator:"\n")
            try Data(text.utf8).write(to:migration); let config = try Configuration.expandFile(at:migration)
            checks["layoutShortcutMigrationMovesReloadToOptionR"] = config.keybindings["openLayouts"] == "cmd+shift+r" && config.keybindings["reloadConfig"] == "cmd+alt+r"
        } catch { checks["layoutShortcutMigrationMovesReloadToOptionR"] = false }
        app.buildMenu()
        func items(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0]+($0.submenu.map(items) ?? []) } }
        let all = NSApp.mainMenu.map(items) ?? []
        let launch = all.first { $0.action == #selector(App.showSavedLayouts(_:)) },reload = all.first { $0.action == #selector(App.reloadConfig(_:)) }
        checks["layoutAndReloadMenusHaveDistinctShortcuts"] = launch?.keyEquivalent == "R" && launch?.keyEquivalentModifierMask == [.command,.shift] && reload?.keyEquivalent == "r" && reload?.keyEquivalentModifierMask == [.command,.option]
    }

    static func windowPaddingChecks(into checks: inout [String: Bool]) {
        var config = Configuration()
        checks["windowPaddingDefaultsToTenPoints"] = config.window.padding == 10 && (try? JSONDecoder().decode(Configuration.Window.self,from:Data("{}".utf8)).padding) == 10
        let pane = Pane(config:config,start:false)
        let host = NSWindow(contentRect:NSRect(x:0,y:0,width:600,height:420),styleMask:[.borderless],backing:.buffered,defer:false)
        host.isReleasedWhenClosed = false; host.contentView = pane
        defer { host.orderOut(nil) }
        func matches(_ padding:CGFloat,top:CGFloat? = nil) -> Bool {
            pane.layoutSubtreeIfNeeded()
            let expected = NSRect(x:padding,y:padding,width:pane.bounds.width-padding*2,height:pane.bounds.height-padding-(top ?? padding))
            let actual = pane.terminal.frame
            return abs(actual.minX-expected.minX)<0.01 && abs(actual.minY-expected.minY)<0.01 && abs(actual.width-expected.width)<0.01 && abs(actual.height-expected.height)<0.01
        }
        var live = true,roundTrips = true
        let path = Configuration.url.deletingLastPathComponent().appendingPathComponent("padding-config.toml")
        for value in [0.0,10.0,32.0] {
            config.window.padding = value; pane.apply(config)
            live = live && matches(CGFloat(value))
            do { try Configuration.save(config,to:path); let loaded = try Configuration.load(from:path); roundTrips = roundTrips && loaded.window.padding == value } catch { roundTrips = false }
        }
        checks["windowPaddingAppliesLiveOnAllFourEdges"] = live
        checks["windowPaddingRoundTripsIncludingFullBleed"] = roundTrips
        config.window.padding = 0; pane.apply(config)
        checks["zeroWindowPaddingFillsPaneBounds"] = matches(0)
        pane.showSplitControl(true)
        checks["zeroPaddingKeepsSplitControlsClearOfOutput"] = matches(0,top:24)
        pane.showSplitControl(false)
        checks["hidingSplitControlsRestoresConfiguredPadding"] = matches(0)
        config.window.padding = 64; pane.apply(config); host.setContentSize(pane.minimumPaneSize); pane.layoutSubtreeIfNeeded()
        checks["maximumPaddingPreservesUsableMinimumPane"] = matches(64) && pane.terminal.bounds.width >= 64 && pane.terminal.bounds.height >= 31.9 && pane.terminal.getTerminal().rows >= 1
        let workspace = Workspace(config:config,startProcesses:false)
        host.contentView = workspace.root; host.setContentSize(NSSize(width:700,height:600))
        workspace.root.layoutSubtreeIfNeeded()
        workspace.split(vertical:false,config:config); workspace.root.layoutSubtreeIfNeeded()
        let minimum = workspace.minimumSize
        let heightSum = workspace.panes.reduce(CGFloat(0)) { $0+$1.minimumPaneSize.height }
        let widestPane = workspace.panes.map { $0.minimumPaneSize.width }.max() ?? 0
        checks["splitMinimumSizeIncludesConfiguredPadding"] = workspace.panes.count == 2 && minimum.height >= heightSum && minimum.width >= widestPane
        checks["invalidWindowPaddingIsRejected"] = [-1.0,64.01,Double.infinity,Double.nan].allSatisfy { value in
            var invalid = Configuration(); invalid.window.padding = value
            do { try invalid.validate(); return false } catch { return true }
        }
    }

    static func windowGlassChecks(into checks: inout [String: Bool]) {
        var config = Configuration(); config.background.style = "solid"; config.window.opacity = 0.45
        let view = FlowBackgroundView(frame:NSRect(x:0,y:0,width:180,height:100))
        let host = NSWindow(contentRect:view.frame,styleMask:[.borderless],backing:.buffered,defer:false); host.isReleasedWhenClosed = false; host.isOpaque = false; host.backgroundColor = .clear; host.contentView = view; host.orderFront(nil)
        view.apply(config); view.layoutSubtreeIfNeeded(); defer { host.orderOut(nil) }
        let bitmap = makeBitmap(for: view), context = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
        context.scaleBy(x: 2, y: 2); view.backgroundSurface.layer?.render(in: context)
        let alpha = bitmap.colorAt(x: 180, y: 100)?.alphaComponent ?? -1
        checks["windowBackgroundActuallyHasAlpha"] = abs(alpha-config.windowBackgroundOpacity) < 0.02
        if checks["windowBackgroundActuallyHasAlpha"] == false { print("Opacity sample:",alpha,"surface:",view.backgroundSurface.layer?.frame as Any) }
        checks["clearGlassHasNoFrosting"] = view.frost.isHidden
        let pane = Pane(config: config, start: false)
        checks["solidTerminalAllowsWindowTransparency"] = pane.terminal.nativeBackgroundColor.alphaComponent == (NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0)
        pane.terminal.feed(text: "\u{1b}[38;2;255;255;255mMMMMMMMM")
        let textBitmap = makeBitmap(for: pane.terminal); draw(pane.terminal, into: textBitmap)
        var solidText = false, clearBackground = false
        for y in 0..<textBitmap.pixelsHigh { for x in 0..<min(300,textBitmap.pixelsWide) {
            if let color = textBitmap.colorAt(x: x, y: y) {
                if color.alphaComponent > 0.98 { solidText = true }
                if color.alphaComponent < 0.01 { clearBackground = true }
            }
        } }
        checks["transparentWindowKeepsTextOpaque"] = solidText && (NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency || clearBackground)
        config.window.frosted = true; config.window.frostIntensity = 0.35; view.apply(config)
        checks["frostUsesNativeBehindWindowMaterial"] = view.frost.isHidden == !config.usesFrosting && view.frost.blendingMode == .behindWindow && view.frost.material == .underWindowBackground && abs(view.frost.alphaValue-0.35) < 0.001 && abs(Double(view.backgroundOpacity)-Double(config.windowBackgroundOpacity)) < 0.001
        config.window.opacity = 1; view.apply(config)
        checks["windowOpacityCanReturnToSolid"] = view.backgroundOpacity == 1
        var invalid = config; invalid.window.opacity = 1.5
        do { try invalid.validate(); checks["invalidWindowOpacityRejected"] = false } catch { checks["invalidWindowOpacityRejected"] = true }
        let folder = Configuration.url.deletingLastPathComponent().appendingPathComponent("glass-config.toml")
        config.window.opacity = 0.85
        do {
            try Configuration.save(config, to: folder); let loaded = try Configuration.load(from: folder)
            checks["windowGlassConfigRoundTrips"] = loaded.window.opacity == 0.85 && loaded.window.frosted && loaded.window.frostIntensity == 0.35
        } catch { checks["windowGlassConfigRoundTrips"] = false }
    }

    static func navigationChecks(app: App, into checks: inout [String: Bool]) {
        let controller = TerminalWindowController(application: app)
        app.windows.append(controller)
        controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
        defer { controller.stop(); controller.window?.close(); app.windows.first?.window?.makeKeyAndOrderFront(nil) }
        controller.newTab(nil); controller.newTab(nil); controller.selectTab(at: 1)
        let original = controller.workspaces, selected = controller.workspace
        let pids = original.map { $0.active.terminal.process.shellPid }
        checks["tabReorderPreservesSessionsAndSelection"] = controller.moveTab(id: original[0].id, toInsertionIndex: 3) && controller.workspaces.map(\.id) == [original[1].id, original[2].id, original[0].id] && controller.workspace === selected && original.map { $0.active.terminal.process.shellPid } == pids
        controller.moveActiveTab(by: 1)
        checks["keyboardTabReorder"] = controller.index == 1 && controller.workspace === selected
        let pasteboard = NSPasteboard.withUniqueName(); defer { pasteboard.releaseGlobally() }
        pasteboard.setString(UUID().uuidString, forType: .mothTab)
        checks["tabReorderRejectsForeignWindow"] = controller.tabs.tabID(from: pasteboard) == nil && !controller.moveTab(id: UUID(), toInsertionIndex: 0)
        pasteboard.setString(selected.id.uuidString, forType: .mothTab)
        checks["tabDragIdentifiesSession"] = controller.tabs.tabID(from: pasteboard) == selected.id
        let pane = controller.workspace.active!, terminal = pane.terminal
        terminal.feed(text: "\u{1b}c" + (0..<90).map { "log \($0)\r\n" }.joined() + "needle one\r\nNEEDLE two\r\n界 e\u{301} 👩‍💻\r\n")
        focusForKeyboardTest(controller)
        controller.pendingInitialFocus = true; controller.showFind()
        let searchResponder = controller.window?.firstResponder
        controller.finishInitialFocus()
        checks["recoveryFocusDoesNotStealSearchInput"] = !controller.pendingInitialFocus && searchResponder is NSTextView && controller.window?.firstResponder === searchResponder
        controller.hideFind()
        let commandF = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: controller.window!.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3)!
        let findHandled = NSApp.mainMenu?.performKeyEquivalent(with:commandF) == true
        checks["commandFShowsNativeFind"] = findHandled && !controller.findBar.isHidden
        if !findHandled || controller.findBar.isHidden { print("Find dispatch:",findHandled,"active app:",NSApp.isActive,"key:",String(describing:NSApp.keyWindow?.windowController),"expected key:",controller.window?.isKeyWindow == true,"target:",app.active === controller) }
        controller.findBar.field.stringValue = "needle"; controller.refreshSearch()
        checks["findSelectsCopyableScrollbackMatch"] = controller.searchMatches.count == 2 && terminal.getSelection() == "needle"
        controller.stepFind(1)
        checks["findNextAndWrap"] = controller.searchIndex == 1 && terminal.getSelection() == "NEEDLE"
        controller.stepFind(1); checks["findNextAndWrap"] = checks["findNextAndWrap"] == true && controller.searchIndex == 0
        controller.stepFind(-1); checks["findPreviousWraps"] = controller.searchIndex == 1
        controller.findBar.matchCase.state = .on; controller.refreshSearch()
        checks["findMatchCase"] = controller.searchMatches.count == 1
        controller.findBar.field.stringValue = "👩‍💻"; controller.refreshSearch()
        checks["findUnicodeSelection"] = terminal.getSelection() == "👩‍💻"
        controller.findBar.regex.state = .on; controller.findBar.field.stringValue = "log [0-9]+"; controller.refreshSearch()
        checks["findBarRegexHighlightsActualTerminalText"] = !controller.searchMatches.isEmpty && terminal.getSelection()?.hasPrefix("log ") == true
        controller.findBar.field.stringValue = "["; controller.refreshSearch()
        checks["findBarShowsInvalidRegexInline"] = controller.findBar.count.stringValue == "Invalid regex" && controller.searchMatches.isEmpty
        controller.findBar.regex.state = .off
        controller.findBar.field.stringValue = "needle"; controller.findBar.matchCase.state = .off; controller.refreshSearch()
        controller.workspace.split(vertical: true, config: app.config)
        controller.refreshFooter()
        checks["findFollowsActiveSplit"] = controller.searchMatches.isEmpty
        controller.window?.makeFirstResponder(pane.terminal)
        checks["findReturnsToOriginalSplit"] = controller.searchMatches.count == 2
        controller.showFind(); controller.findBar.field.stringValue = "needle"; controller.refreshSearch()
        capturePreview(controller.content, name: "SearchPreview.png")
        controller.hideFind()
        checks["findDismissRestoresTerminalFocus"] = controller.findBar.isHidden && controller.window?.firstResponder === pane.terminal
        let history = terminal.getTerminal().find("log 0").matches.first
        checks["findRevealsOldHistory"] = history.map { terminal.revealSearchMatch($0) && terminal.getSelection() == "log 0" } ?? false
        terminal.getTerminal().changeHistorySize(1)
        checks["findRejectsEvictedMatch"] = history.map { !terminal.revealSearchMatch($0) } ?? false
        checks["compiledAppIcon"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") as? String == "Moth" && Bundle.main.url(forResource: "Moth", withExtension: "icns") != nil
    }

    static func powerlineCellAlignment() -> Bool {
        var passed = true
        for size in [11.0, 14.0, 20.0] {
            var config = Configuration(); config.fontSize = size; config.background.style = "solid"
            config.palette = Configuration.Palette(background: "000000", foreground: "FFFFFF", accent: "FFFFFF")
            let pane = Pane(config: config, start: false)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = pane; window.orderFront(nil); pane.layoutSubtreeIfNeeded()
            pane.terminal.feed(text: "\r\n\u{1b}[38;2;50;100;255m\u{e0b0}\u{e0b2}\u{e0b4}\u{e0b6}\u{1b}[0m")
            guard let bitmap = pane.terminal.bitmapImageRepForCachingDisplay(in: pane.terminal.bounds) else { passed = false; continue }
            pane.terminal.cacheDisplay(in: pane.terminal.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsHigh)/pane.terminal.bounds.height
            let font = pane.terminal.font as CTFont
            let height = ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font))
            let first = Int(height*scale), last = Int(height*2*scale)
            var count = 0, top = false, bottom = false, overhang = false
            for y in 0..<min(bitmap.pixelsHigh, last+4) {
                for x in 0..<min(bitmap.pixelsWide, 100) {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if color.blueComponent > color.redComponent+0.3 && color.blueComponent > color.greenComponent+0.1 {
                        count += 1
                        if y < first || y >= last { overhang = true }
                        if y <= first+1 { top = true }
                        if y >= last-2 { bottom = true }
                    }
                }
            }
            passed = passed && count > 20 && top && bottom && !overhang
            if size == 14, let png = bitmap.representation(using: .png, properties: [:]) {
                let path = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-test-results.json"
                try? png.write(to: URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("PowerlineProbe.png"))
            }
            window.orderOut(nil)
        }
        return passed
    }

    static func makeBitmap(for view: NSView) -> NSBitmapImageRep {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width*2), pixelsHigh: Int(view.bounds.height*2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        memset(bitmap.bitmapData!, 0, bitmap.bytesPerRow*bitmap.pixelsHigh)
        return bitmap
    }
    static func draw(_ terminal: ShellView, into bitmap: NSBitmapImageRep) {
        NSGraphicsContext.saveGraphicsState()
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: 2, y: 2)
        terminal.draw(terminal.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }
    static func transparentRedrawMatchesFreshFrame() -> Bool {
        let terminal = ShellView(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
        terminal.font = NSFont(name: Configuration().fontName, size: 14)!
        terminal.nativeBackgroundColor = .clear
        let reused = makeBitmap(for: terminal)
        terminal.feed(text: "MMMMMMMM\r\n\u{1b}[32m88888888\u{1b}[0m")
        draw(terminal, into: reused)
        terminal.feed(text: "\u{1b}[2J\u{1b}[HI")
        draw(terminal, into: reused)
        let fresh = makeBitmap(for: terminal)
        draw(terminal, into: fresh)
        let count = fresh.bytesPerRow*fresh.pixelsHigh
        return Data(bytes: reused.bitmapData!, count: count) == Data(bytes: fresh.bitmapData!, count: count)
    }
    static func textRunsStayOnGrid() -> Bool {
        let terminal = ShellView(frame: NSRect(x: 0, y: 0, width: 500, height: 100))
        terminal.font = NSFont(name: Configuration().fontName, size: 14)!
        terminal.nativeBackgroundColor = .black
        let font = terminal.font
        let width = font.advancement(forGlyph: font.glyph(withName: "W")).width
        for prefix in ["fi", "ffi", "==>", "->", "e\u{301}", "界", "👩‍💻"] {
            terminal.feed(text: "\u{1b}[2J\u{1b}[H\u{1b}[0m" + prefix + "\u{1b}[38;2;255;0;255mX\u{1b}[0m")
            guard let column = (0..<30).first(where: { terminal.getTerminal().getCharacter(col: $0, row: 0) == "X" }) else { return false }
            let bitmap = makeBitmap(for: terminal); draw(terminal, into: bitmap)
            var xs: [Int] = []
            for y in 0..<min(80, bitmap.pixelsHigh) {
                for x in 0..<min(180, bitmap.pixelsWide) {
                    if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.redComponent > 0.7, c.greenComponent < 0.25, c.blueComponent > 0.7, c.alphaComponent > 0.5 { xs.append(x) }
                }
            }
            guard let minX = xs.min(), let maxX = xs.max(), CGFloat(minX) >= CGFloat(column)*width*2-1, CGFloat(maxX) < CGFloat(column+1)*width*2+1 else {
                print("Grid mismatch: prefix=\(prefix.debugDescription) column=\(column) width=\(width) pixels=\(String(describing: xs.min()))...\(String(describing: xs.max()))")
                if let png = bitmap.representation(using: .png, properties: [:]) {
                    let path = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-test-results.json"
                    try? png.write(to: URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("TextLayoutFailure.png"))
                }
                return false
            }
        }
        terminal.feed(text: "\u{1b}[2J\u{1b}[H==> Downloading https://example.test/office/file\r\nVerified 429.9KB / 429.9KB\r\nSoftware Update: fi ffi ==> ->\r\n")
        let bitmap = makeBitmap(for: terminal); draw(terminal, into: bitmap)
        if let png = bitmap.representation(using: .png, properties: [:]) {
            let path = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-test-results.json"
            try? png.write(to: URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("TextLayoutProbe.png"))
        }
        return true
    }
    static func boxDrawingUsesSameGridAsText() -> Bool {
        let terminal = ShellView(frame: NSRect(x: 0, y: 0, width: 1300, height: 100))
        terminal.font = NSFont(name: Configuration().fontName, size: 14)!
        terminal.nativeBackgroundColor = .black; terminal.nativeForegroundColor = .white
        terminal.feed(text: "\u{1b}[1;101H│")
        let bitmap = makeBitmap(for: terminal); draw(terminal, into: bitmap)
        var pixels: [Int] = []
        for y in 0..<80 {
            for x in 0..<bitmap.pixelsWide {
                if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.redComponent > 0.7, c.greenComponent > 0.7, c.blueComponent > 0.7 { pixels.append(x) }
            }
        }
        guard !pixels.isEmpty else { return false }
        let width = terminal.font.advancement(forGlyph: terminal.font.glyph(withName: "W")).width
        let expected = (100.5 * width) * 2
        let actual = Double(pixels.reduce(0, +))/Double(pixels.count)
        return abs(actual - expected) < 2
    }
    static func manualChecks(into checks: inout [String: Bool]) {
        checks["manualReferencesKeepSections"] = ManualReference(" printf(3) ")?.query == "printf(3)"
        checks["manualReferencesRejectShellInput"] = ["-a","/tmp/file","ls;touch /tmp/no","$(id)","ls\nwhoami","a b","foo(0)",String(repeating:"x",count:129)].allSatisfy { ManualReference($0) == nil }
        checks["manualLinksPreserveSection"] = ManualReference.link(URL(string:"moth-man:printf(3)")!)?.query == "printf(3)"
        checks["manualLinksRejectExternalURLs"] = ManualReference.link(URL(string:"https://example.com")!) == nil
        do {
            let html = try ManualPages.load(ManualReference("ls(1)")!).html
            checks["manualRendersLocalPageAndSeeAlso"] = html.contains("list directory contents") && html.contains("moth-man:chmod(1)")
            checks["manualHTMLBlocksExternalResources"] = html.contains("default-src 'none'")
        } catch { checks["manualRendersLocalPageAndSeeAlso"] = false }
        var config = Configuration(); config.lookup.forceClickAction = "manual"; config.lookup.manualPresentation = "window"; config.lookup.commandClickManual = false
        do {
            let decoded = try TOMLDecoder().decode(Configuration.self,from:Configuration.document(config))
            checks["manualSettingsRoundTrip"] = decoded.lookup.forceClickAction == "manual" && decoded.lookup.manualPresentation == "window" && !decoded.lookup.commandClickManual
        } catch { checks["manualSettingsRoundTrip"] = false }
        do {
            var old = Configuration(); old.keybindings.removeValue(forKey:"openManualPage")
            let upgraded = try TOMLDecoder().decode(Configuration.self,from:Configuration.document(old))
            checks["manualShortcutUpgradesExistingConfiguration"] = upgraded.keybindings["openManualPage"] == "cmd+ctrl+m"
            var macro = Configuration.Macro(); macro.text = "hello"; macro.shortcut = "ctrl+cmd+m"; old.macros["Existing"] = macro
            let retained = try TOMLDecoder().decode(Configuration.self,from:Configuration.document(old))
            checks["manualShortcutUpgradePreservesExistingMacro"] = retained.keybindings["openManualPage"] == "" && retained.macros["Existing"]?.shortcut == "ctrl+cmd+m"
        } catch { checks["manualShortcutUpgradesExistingConfiguration"] = false }
        config.lookup.forceClickAction = "invalid"
        checks["manualSettingsRejectUnknownActions"] = (try? config.validate()) == nil
        let terminal = DefinitionCaptureView(frame:NSRect(x:0,y:0,width:600,height:200)); terminal.feed(text:"ls")
        _ = terminal.revealSearchMatch(terminal.getTerminal().find("ls").matches.first!)
        let point = terminal.definitionTarget()!.baselineOrigin
        terminal.lookup.forceClickAction = "off"; terminal.performLookupGesture(at:point)
        checks["forceClickOffSuppressesLookup"] = terminal.manuals.isEmpty && terminal.definitions.isEmpty
        terminal.lookup.forceClickAction = "manual"; terminal.performLookupGesture(at:point)
        checks["forceClickManualUsesLocalViewer"] = terminal.manuals == ["ls"] && terminal.definitions.isEmpty && terminal.sent.isEmpty
        let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[.command,.control],timestamp:0,windowNumber:0,context:nil,characters:"m",charactersIgnoringModifiers:"m",isARepeat:false,keyCode:46)!
        terminal.keyDown(with:event)
        checks["manualShortcutPreservesSelectionAndPTY"] = terminal.manuals == ["ls","ls"] && terminal.getSelection() == "ls" && terminal.sent.isEmpty
        terminal.manualShortcut = ""
        terminal.lookup.forceClickAction = "definition"; terminal.performLookupGesture(at:point)
        checks["forceClickDefinitionRemainsAvailable"] = terminal.definitions == ["ls"]
        let down = NSEvent.mouseEvent(with:.leftMouseDown,location:point,modifierFlags:.command,timestamp:0,windowNumber:0,context:nil,eventNumber:0,clickCount:1,pressure:0)!
        let up = NSEvent.mouseEvent(with:.leftMouseUp,location:point,modifierFlags:.command,timestamp:0,windowNumber:0,context:nil,eventNumber:0,clickCount:1,pressure:0)!
        terminal.mouseDown(with:down); terminal.mouseUp(with:up)
        checks["commandClickManualDoesNotType"] = terminal.manuals.count == 3 && terminal.sent.isEmpty
        let ids = [UUID().uuidString,UUID().uuidString,UUID().uuidString]
        let legacy = SavedTab(root:.split(vertical:true,fraction:0.4,first:.manual("ls"),second:.split(vertical:false,fraction:0.5,first:.pane,second:.pane)),activePane:2,sessions:ids)
        if let retained = legacy.removingManualPanes() {
            checks["manualPreviewMigrationKeepsTerminalSessions"] = retained.root.paneCount == 2 && retained.sessions == Array(ids.dropFirst()) && retained.activePane == 1
            let restored = Workspace(config:Configuration(),startProcesses:false,saved:legacy)
            checks["manualPreviewLayoutRestoresOnlyTerminals"] = restored.panes.count == 2 && restored.panes.allSatisfy { !$0.terminal.isHidden }
            restored.stop()
        } else { checks["manualPreviewMigrationKeepsTerminalSessions"] = false }
        checks["manualOnlyPreviewLayoutIsRemoved"] = SavedTab(root:.manual("ls"),activePane:0).removingManualPanes() == nil
        do {
            var old = Configuration(); old.lookup.manualPresentation = "split"
            let updated = try TOMLDecoder().decode(Configuration.self,from:Configuration.document(old))
            checks["manualSplitPreferenceMigratesToWindow"] = updated.lookup.manualPresentation == "window"
        } catch { checks["manualSplitPreferenceMigratesToWindow"] = false }
    }
    static func definitionChecks(into checks: inout [String: Bool]) {
        let terminal = DefinitionCaptureView(frame:NSRect(x:0,y:0,width:600,height:200))
        terminal.feed(text:"hello world")
        let match = terminal.getTerminal().find("hello").matches.first!
        _ = terminal.revealSearchMatch(match)
        let target = terminal.definitionTarget()
        checks["definitionUsesSelectedText"] = target?.text.string == "hello" && terminal.bounds.contains(target!.baselineOrigin)
        let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[.command,.control],timestamp:0,windowNumber:0,context:nil,characters:"d",charactersIgnoringModifiers:"d",isARepeat:false,keyCode:2)!
        terminal.keyDown(with:event)
        checks["definitionShortcutPreservesSelectionAndPTY"] = terminal.definitions == ["hello"] && terminal.getSelection() == "hello" && terminal.sent.isEmpty
        terminal.readOnly = true; terminal.keyDown(with:event)
        checks["definitionWorksInReadOnlyTerminal"] = terminal.definitions == ["hello","hello"] && terminal.sent.isEmpty
        terminal.selectNone()
        checks["definitionWithoutSelectionIsEmpty"] = terminal.definitionTarget() == nil
        if let origin = target?.baselineOrigin {
            let point = NSPoint(x:origin.x+1,y:origin.y+1)
            let click = NSEvent.mouseEvent(with:.rightMouseDown,location:point,modifierFlags:[],timestamp:0,windowNumber:0,context:nil,eventNumber:0,clickCount:1,pressure:0)!
            let menu = terminal.menu(for:click)
            let lookup = menu?.items.first { $0.action == #selector(ShellView.lookUpSelection(_:)) }
            checks["definitionContextMenuSelectsWord"] = lookup?.isEnabled == true && terminal.getSelection() == "hello"
            terminal.quickLook(with:click)
            checks["definitionGestureUsesNativePresentation"] = terminal.definitions.last == "hello" && terminal.sent.isEmpty
        }
    }

    static func fileDropChecks(into checks: inout [String: Bool]) {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let paths = ["/tmp/Moth file.txt", "/tmp/it's $special;$(echo NO).txt", "/tmp/日本語 folder", "/tmp/line\nbreak\t\u{1b}.txt"]
        board.writeObjects(paths.map { NSURL(fileURLWithPath: $0) })
        let capture = DropCaptureView(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
        let text = capture.dropText(from: board) ?? ""
        checks["fileDropReadsMultipleURLs"] = ShellView.fileURLs(from: board).map(\.path) == paths
        checks["fileDropNoControlKeysOrEnter"] = !text.isEmpty && !text.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-fc", "printf '%s\\0' " + text]
        process.standardOutput = pipe
        do {
            try process.run(); let output = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            checks["fileDropShellQuoting"] = process.terminationStatus == 0 && output == Data((paths.joined(separator: "\0") + "\0").utf8)
        } catch { checks["fileDropShellQuoting"] = false }
        capture.feed(text: "\u{1b}[?2004h")
        checks["fileDropUsesBracketedPaste"] = capture.insertDrop(from: board) && String(bytes: capture.sent, encoding: .utf8) == "\u{1b}[200~" + text + "\u{1b}[201~"
        board.clearContents(); board.setString("ordinary text", forType: .string)
        capture.sent.removeAll()
        checks["textDropEnabledByDefault"] = capture.insertDrop(from: board) && String(bytes: capture.sent, encoding: .utf8) == "\u{1b}[200~ordinary text\u{1b}[201~"
        capture.advanced.pasteDroppedText = false
        capture.sent.removeAll()
        checks["textDropDisabled"] = !capture.insertDrop(from: board) && capture.sent.isEmpty
        capture.advanced.pasteDroppedText = true
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("moth-clipping-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let clipping = folder.appendingPathComponent("Sample.textClipping")
            func writeClipping(_ representations: [String: Any]) throws {
                let data = try PropertyListSerialization.data(fromPropertyList: ["UTI-Data": representations], format: .binary, options: 0)
                try data.write(to: clipping)
                board.clearContents(); board.writeObjects([clipping as NSURL])
            }
            let contents = "  café 日本語 👋\nsecond line\t'$value'  "
            try writeClipping(["public.utf8-plain-text": contents, "public.rtf": "{\\rtf1 different}"])
            capture.advanced.pasteDroppedText = false
            checks["disabledClippingDropsPath"] = capture.dropText(from: board) == ShellView.quotePath(clipping.path) + " "
            capture.advanced.pasteDroppedText = true
            checks["textClippingDropPreservesContents"] = capture.dropText(from: board) == contents
            capture.sent.removeAll()
            checks["textClippingDropUsesBracketedPaste"] = capture.insertDrop(from: board) && String(bytes: capture.sent, encoding: .utf8) == "\u{1b}[200~" + contents + "\u{1b}[201~"
            capture.readOnly = true; capture.sent.removeAll()
            checks["textClippingDropRespectsReadOnly"] = !capture.insertDrop(from: board) && capture.sent.isEmpty
            capture.readOnly = false
            board.clearContents(); board.writeObjects([clipping as NSURL, NSURL(fileURLWithPath: paths[0])])
            checks["textClippingMixedDropPreservesOrder"] = capture.dropText(from: board) == contents + ShellView.quotePath(paths[0]) + " "
            try writeClipping(["public.utf8-plain-text": Data(contents.utf8)])
            checks["textClippingDropReadsUTF8Data"] = capture.dropText(from: board) == contents
            try writeClipping(["public.utf16-external-plain-text": contents.data(using: .utf16)!])
            checks["textClippingDropReadsUTF16"] = capture.dropText(from: board) == contents
            try writeClipping(["public.utf16-plain-text": contents.data(using: .utf16BigEndian)!])
            checks["textClippingDropReadsUTF16BigEndian"] = capture.dropText(from: board) == contents
            try writeClipping(["public.rtf": "{\\rtf1\\ansi styled text}"])
            checks["textClippingDropReadsRichText"] = capture.dropText(from: board) == "styled text"
            try writeClipping(["public.utf8-plain-text": ""])
            checks["textClippingDropPreservesEmptyText"] = capture.dropText(from: board) == ""
            try Data("invalid clipping".utf8).write(to: clipping)
            capture.sent.removeAll()
            checks["textClippingDropRejectsUnreadableContents"] = !capture.insertDrop(from: board) && capture.sent.isEmpty
        } catch { checks["textClippingFixturesCreated"] = false }
    }

    final class FullScreenChecks {
        var results: [String: Bool] = [:]
        var panes: [Pane] = []
        private(set) var finished = false
        private var completion: (() -> Void)?
        func whenFinished(_ completion: @escaping () -> Void) {
            if finished { completion() } else { self.completion = completion }
        }
        func finish() {
            guard !finished else { return }
            finished = true
            let callback = completion;completion = nil;callback?()
        }
        func stop() { panes.forEach { $0.onExit = nil; $0.stop() } }
    }
    static func startGNUScreenChecks() -> FullScreenChecks {
        let suite = FullScreenChecks()
        let pane = Pane(config: Configuration(), start: false)
        suite.panes = [pane]
        let view = pane.terminal
        let terminal = view.getTerminal()
        let environment = ShellEnvironment.session(inherited: [
            "HOME": NSHomeDirectory(),
            "PATH": "/usr/bin:/bin"
        ]).map { "\($0.key)=\($0.value)" }
        let command = """
        read -r start
        /usr/bin/screen -c /dev/null -q /bin/sh -c 'printf "MOTH_SCREEN_IN="; stty size; echo MOTH_SCREEN_READY; read -r stop'
        printf 'MOTH_SCREEN_OUT='; stty size
        read -r finish
        """
        view.startProcess(executable: "/bin/sh", args: ["-c", command], environment: environment)
        view.setFrameSize(NSSize(width: 1000, height: 550))
        let cols = terminal.cols, rows = terminal.rows
        let dimensions = "\(cols) × \(rows)"
        let validSize = cols != 80 && cols != 132 && pane.dimensions.stringValue == dimensions
        suite.results["gnuScreenStartsAtPaneSize"] = false
        suite.results["gnuScreenExitPreservesPaneAndPTYSize"] = false
        func outputContains(_ text: String) -> Bool { terminal.exportPlainText().contains(text) }
        func hasOriginalSize() -> Bool {
            validSize && terminal.cols == cols && terminal.rows == rows && pane.dimensions.stringValue == dimensions
        }
        view.send(txt: "start\r")
        waitFor({ outputContains("MOTH_SCREEN_READY") }, timeout: 1.4) { started in
            suite.results["gnuScreenStartsAtPaneSize"] = started && hasOriginalSize() &&
                outputContains("MOTH_SCREEN_IN=\(rows) \(cols)")
            if suite.results["gnuScreenStartsAtPaneSize"] != true {
                print("GNU Screen start diagnostic:", "expected", dimensions, "actual", terminal.cols, terminal.rows, "label", pane.dimensions.stringValue, "valid", validSize, "output", terminal.exportPlainText())
            }
            guard started else { return }
            view.send(txt: "stop\r")
            waitFor({ outputContains("MOTH_SCREEN_OUT=\(rows) \(cols)") }, timeout: 1.4) { restored in
                suite.results["gnuScreenExitPreservesPaneAndPTYSize"] = restored && hasOriginalSize()
                view.send(txt: "finish\r")
            }
        }
        return suite
    }

    static func startFullScreenChecks() -> FullScreenChecks {
        let suite = FullScreenChecks()
        for key in ["vimUsesAlternateScreen","lessDisplaysPTYOutput","lessNavigatesToEnd","vimKeyboardInputSavesFile","vimAndLessExitCleanly"] {
            suite.results[key] = false
        }
        let folder = Configuration.url.deletingLastPathComponent()
        let vimFile = folder.appendingPathComponent("vim-probe.txt"), lessFile = folder.appendingPathComponent("less-probe.txt")
        try! Data("MOTH_VIM_FIXTURE\n".utf8).write(to: vimFile)
        try! Data((0..<250).map { "MOTH_PAGER_LINE_\($0)\n" }.joined().utf8).write(to: lessFile)
        let vim = Pane(config: Configuration(), start: false), less = Pane(config: Configuration(), start: false)
        suite.panes = [vim, less]
        var vimExited = false,lessExited = false,quitRequested = false
        func finishExitIfReady() {
            guard quitRequested,vimExited,lessExited else { return }
            suite.results["vimAndLessExitCleanly"] = !vim.terminal.process.running && !less.terminal.process.running
            suite.finish()
        }
        vim.onExit = { vimExited = true;finishExitIfReady() }
        less.onExit = { lessExited = true;finishExitIfReady() }
        let environment = ShellEnvironment.session().map { "\($0.key)=\($0.value)" }
        vim.terminal.startProcess(executable: "/usr/bin/vim", args: ["-Nu", "NONE", "-n", "-i", "NONE", "-N", vimFile.path], environment: environment)
        less.terminal.startProcess(executable: "/usr/bin/less", args: ["-R", lessFile.path], environment: environment)
        func text(_ pane: Pane) -> String { let t = pane.terminal.getTerminal(); return (0..<t.rows).compactMap { t.getLine(row: $0)?.translateToString(trimRight: true) }.joined(separator: "\n") }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.1) {
        waitFor({ vim.terminal.getTerminal().isCurrentBufferAlternate && text(vim).contains("MOTH_VIM_FIXTURE") && text(less).contains("MOTH_PAGER_LINE_0") },timeout:1) { ready in
            suite.results["vimUsesAlternateScreen"] = vim.terminal.getTerminal().isCurrentBufferAlternate && text(vim).contains("MOTH_VIM_FIXTURE")
            suite.results["lessDisplaysPTYOutput"] = text(less).contains("MOTH_PAGER_LINE_0")
            guard ready else {
                print("Vim/less initial-frame deadline:",vim.terminal.process.running,less.terminal.process.running)
                suite.finish();return
            }
            vim.terminal.frame.size = NSSize(width: 570, height: 320)
            vim.terminal.send(txt: "gg0iEDITED_\u{1b}:wq\r")
            less.terminal.send(txt: "G")
            waitFor({ text(less).contains("MOTH_PAGER_LINE_249") && (try? String(contentsOf:vimFile,encoding:.utf8)) == "EDITED_MOTH_VIM_FIXTURE\n" },timeout:1.8) { _ in
                suite.results["lessNavigatesToEnd"] = text(less).contains("MOTH_PAGER_LINE_249")
                suite.results["vimKeyboardInputSavesFile"] = (try? String(contentsOf:vimFile,encoding:.utf8)) == "EDITED_MOTH_VIM_FIXTURE\n"
                quitRequested = true
                less.terminal.send(txt:"q")
                finishExitIfReady()
                // This is a failure bound after dispatching quit, not a fixed
                // timestamp that can race delayed Main PTY exit callbacks.
                DispatchQueue.main.asyncAfter(deadline:.now()+0.9) {
                    guard !suite.finished else { return }
                    finishExitIfReady()
                    if !suite.finished {
                        print("Vim/less exit deadline:","vim",vim.terminal.process.shellPid,vim.terminal.process.running,vim.title,"less",less.terminal.process.shellPid,less.terminal.process.running,less.title)
                        suite.finish()
                    }
                }
            }
        }
        }
        return suite
    }

    static func colourCount(_ pane: Pane) -> Int {
        let terminal = pane.terminal.getTerminal()
        var colors = Set<String>()
        for row in 0..<terminal.rows { for col in 0..<terminal.cols {
            if let cell = terminal.getCharData(col: col, row: row), cell.getCharacter() != " " {
                let color = cell.attribute.fg
                if color != .defaultColor && color != .defaultInvertedColor { colors.insert(String(describing: color)) }
            }
        } }
        return colors.count
    }
    static func startMonitorCheck(program: String = "btm") -> (NSWindow, Pane)? {
        let candidates = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cargo/bin/\(program)").path, "/opt/homebrew/bin/\(program)"]
        guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let config = Configuration()
        let root = FlowBackgroundView(frame: .zero), pane = Pane(config: config, start: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 720), styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true
        window.contentView = root; root.apply(config)
        root.addSubview(pane); pane.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([pane.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor), pane.leadingAnchor.constraint(equalTo: root.leadingAnchor), pane.trailingAnchor.constraint(equalTo: root.trailingAnchor), pane.bottomAnchor.constraint(equalTo: root.bottomAnchor)])
        window.orderFront(nil); root.layoutSubtreeIfNeeded()
        let path = Configuration.url.deletingLastPathComponent().appendingPathComponent("bottom.toml")
        let environment = ShellEnvironment.session()
        pane.terminal.startProcess(executable: executable, args: program == "btm" ? ["--config_location", path.path] : [], environment: environment.map { "\($0.key)=\($0.value)" })
        return (window, pane)
    }
    static func capturePreview(_ view: NSView, name: String) {
        view.layoutSubtreeIfNeeded(); view.displayIfNeeded(); view.layer?.displayIfNeeded()
        let bitmap = makeBitmap(for: view)
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        context.cgContext.scaleBy(x: 2, y: 2)
        view.layer?.render(in: context.cgContext)
        if let png = bitmap.representation(using: .png, properties: [:]) {
            let path = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-test-results.json"
            try? png.write(to: URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(name))
        }
    }

    static func cursorChecks(into checks: inout [String: Bool]) {
        var config = Configuration()
        let pane = Pane(config: config, start: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 140), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = pane; window.makeKeyAndOrderFront(nil); pane.layoutSubtreeIfNeeded()
        window.makeFirstResponder(pane.terminal)
        pane.terminal.caretViewTracksFocus = false
        guard let caret = pane.terminal.subviews.first(where: { String(describing: type(of: $0)) == "CaretView" }) else { checks["cursorViewExists"] = false; return }
        for shape in ["block", "underline", "bar"] {
            for motion in ["blink", "breathe", "noblink"] {
                config.cursor.shape = shape; config.cursor.animation = motion
                pane.apply(config)
                caret.displayIfNeeded(); caret.layer?.displayIfNeeded()
                let animation = caret.layer?.animation(forKey: "opacity")
                let expectedAnimation: Bool
                if motion == "noblink" || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { expectedAnimation = animation == nil }
                else if motion == "blink" { expectedAnimation = (animation as? CAKeyframeAnimation)?.calculationMode == .discrete }
                else { expectedAnimation = (animation as? CABasicAnimation)?.autoreverses == true }
                let bitmap = makeBitmap(for: caret)
                let drawing = NSGraphicsContext(bitmapImageRep: bitmap)!
                drawing.cgContext.scaleBy(x: 2, y: 2)
                if let layer = caret.layer { (caret as? CALayerDelegate)?.draw?(layer, in: drawing.cgContext) }
                var xs: [Int] = [], ys: [Int] = []
                for y in 0..<bitmap.pixelsHigh {
                    for x in 0..<bitmap.pixelsWide {
                        if (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { xs.append(x); ys.append(y) }
                    }
                }
                let width = (xs.max() ?? -1) - (xs.min() ?? 0) + 1
                let height = (ys.max() ?? -1) - (ys.min() ?? 0) + 1
                let expectedShape: Bool
                switch shape {
                case "underline": expectedShape = width >= bitmap.pixelsWide-2 && (1...5).contains(height)
                case "bar": expectedShape = height >= bitmap.pixelsHigh-2 && (1...5).contains(width)
                default: expectedShape = width >= bitmap.pixelsWide-2 && height >= bitmap.pixelsHigh-2
                }
                checks["cursor_\(shape)_\(motion)"] = expectedAnimation && expectedShape
                if !expectedAnimation || !expectedShape { print("Cursor \(shape)/\(motion): animation=\(expectedAnimation), pixels=\(width)x\(height), bounds=\(caret.bounds)") }
            }
        }
        config.cursor.springMotion = true
        pane.apply(config)
        pane.terminal.feed(text:"movement")
        pane.terminal.configureCursor(shape:"block",animation:"noblink",period:1)
        let spring = caret.layer?.animation(forKey:"motion")
        checks["visualCursorSpring"] = pane.terminal.getTerminal().buffer.x == 8 && (NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? spring == nil : spring is CASpringAnimation)
        config.cursor.springMotion = false
        pane.apply(config)
        checks["immediateCursorCancelsSpring"] = caret.layer?.animation(forKey:"motion") == nil
        config.cursor.cornerRadius = 6
        config.cursor.thickness = 4
        for shape in ["block","bar","underline"] {
            config.cursor.shape = shape
            pane.apply(config)
            let bitmap = makeBitmap(for:caret)
            let drawing = NSGraphicsContext(bitmapImageRep:bitmap)!
            drawing.cgContext.scaleBy(x:2,y:2)
            if let layer = caret.layer { (caret as? CALayerDelegate)?.draw?(layer,in:drawing.cgContext) }
            let w = shape == "bar" ? 8 : bitmap.pixelsWide
            let h = shape == "underline" ? 8 : bitmap.pixelsHigh
            func alpha(_ x:Int,_ y:Int) -> CGFloat { bitmap.colorAt(x:x,y:bitmap.pixelsHigh-1-y)?.alphaComponent ?? 0 }
            checks["roundedCursor_"+shape] = alpha(0,0) < 0.5 && alpha(w-1,h/2) > 0.5 && alpha(w/2,h-1) > 0.5
        }
        pane.terminal.caretViewTracksFocus = true
        window.makeFirstResponder(nil)
        checks["cursorStopsWhenUnfocused"] = caret.layer?.animation(forKey: "opacity") == nil
        window.orderOut(nil)
    }
    static func configurationExpansionChecks(into checks: inout [String: Bool]) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("moth-config-expansion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("config.toml"), legacy = folder.appendingPathComponent("config.json")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let old: [String: Any] = ["fontSize": 17, "theme": "forest", "window": ["borderColor": "123456"], "extraSetting": ["keep": true], "_help": ["old": "remove me"]]
            let oldData = try JSONSerialization.data(withJSONObject: old)
            try oldData.write(to: legacy)
            let config = try Configuration.expandFile(at: url)
            var text = try String(contentsOf: url)
            var table = try TOMLTable(string: text)
            checks["jsonMigratesToCommentedTOML"] = table["cursor"] != nil && table["background"] != nil && text.contains("# shape:") && table["_help"] == nil
            checks["jsonMigrationBacksUpOriginal"] = try Data(contentsOf: legacy.appendingPathExtension("before-toml")) == oldData
            checks["configExpansionPreservesPreferences"] = config.fontSize == 17 && config.theme == "forest" && config.window.borderColor == "123456" && table["extraSetting"]?["keep"]?.bool == true
            text = text.replacingOccurrences(of: "fontSize = 17", with: "fontSize = 17 # my font size π")
            text += "\n# My hand-written notes: 日本語\n[customNotes]\ntext = \"Keep # inside strings\" # trailing note\nitems = [\n  \"one\", # array note\n  \"two\"\n]\n"
            try Data(text.utf8).write(to: url)
            var changed = config; changed.cursor.shape = "bar"; changed.fontSize = 18
            try Configuration.save(changed, to: url)
            let saved = try String(contentsOf: url)
            table = try TOMLTable(string: saved)
            checks["tomlSavePreservesComments"] = saved.contains("# my font size π") && saved.contains("# My hand-written notes: 日本語") && saved.contains("# array note") && saved.contains("# trailing note")
            checks["configSavePreservesUnknownFields"] = table["extraSetting"]?["keep"]?.bool == true && table["customNotes"]?["text"]?.string == "Keep # inside strings"
            checks["tomlMenuChangesUpdateValues"] = try Configuration.load(from: url).fontSize == 18 && Configuration.load(from: url).cursor.shape == "bar"
            try Data("cursor.shape = 'bar' # dotted note\n".utf8).write(to: url)
            _ = try Configuration.expandFile(at: url)
            checks["tomlDottedKeysSupported"] = try Configuration.load(from: url).cursor.shape == "bar"
            try Data("cursor = { shape = 'underline', animation = 'blink' } # inline note\n".utf8).write(to: url)
            var inline = try Configuration.load(from: url); inline.cursor.animation = "noblink"
            try Configuration.save(inline, to: url)
            checks["tomlInlineTablesSupported"] = try String(contentsOf: url).contains("# inline note") && Configuration.load(from: url).cursor.animation == "noblink"
            let malformed = Data("[cursor\n".utf8)
            try malformed.write(to: url)
            do { try Configuration.expandFile(at: url); checks["invalidConfigNotRewritten"] = false }
            catch { checks["invalidConfigNotRewritten"] = try Data(contentsOf: url) == malformed }
            var bad = config; bad.cursor.animation = "flicker"
            do { try bad.validate(); checks["invalidCursorRejected"] = false }
            catch { checks["invalidCursorRejected"] = true }
        } catch { checks["configExpansionChecks"] = false; print("TOML test error:", error) }
    }

    static func backgroundGallery() {
        let names = ["flow", "solid"]
        let width: CGFloat = 320, height: CGFloat = 210, scale: CGFloat = 2
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width*4*scale), pixelsHigh: Int(height*3*scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
        context.scaleBy(x: scale, y: scale)
        context.setFillColor(NSColor.hex(0x0B0D12).cgColor); context.fill(CGRect(x: 0, y: 0, width: width*4, height: height*3))
        for (index, name) in names.enumerated() {
            var config = Configuration(); config.background.style = name
            let view = FlowBackgroundView(frame: NSRect(x: 0, y: 0, width: width-16, height: height-40)); view.apply(config)
            let x = CGFloat(index%4)*width+8, y = CGFloat(2-index/4)*height+30
            context.saveGState(); context.translateBy(x: x, y: y); view.layer?.render(in: context); context.restoreGState()
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: name.capitalized, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.hex(0xDFE4EF)]))
            context.textPosition = CGPoint(x: x+6, y: y-18); CTLineDraw(line, context)
        }
        if let data = bitmap.representation(using: .png, properties: [:]) {
            let path = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-test-results.json"
            try? data.write(to: URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("BackgroundsPreview.png"))
        }
    }
    static func closePolicyChecks(into checks: inout [String: Bool]) {
        var policy = Configuration.CloseConfirmation()
        let shell = RunningProgram(pid: 1, path: "/bin/zsh"), vim = RunningProgram(pid: 2, path: "/usr/bin/vim")
        checks["idleShellSkipsConfirmation"] = CloseAssessment(programs: [shell]).requiringConfirmation(policy).isEmpty
        checks["unlistedProgramRequiresConfirmation"] = CloseAssessment(programs: [shell, vim]).requiringConfirmation(policy) == ["vim"]
        policy.ignorePrograms.append("vim")
        checks["explicitProgramExceptionWorks"] = CloseAssessment(programs: [shell, vim]).requiringConfirmation(policy).isEmpty
        policy.ignorePrograms = ["/usr/bin/vim"]
        checks["exceptionsCanMatchExactPaths"] = CloseAssessment(programs: [vim]).requiringConfirmation(policy).isEmpty && !CloseAssessment(programs: [RunningProgram(pid: 3, path: "/tmp/vim")]).requiringConfirmation(policy).isEmpty
        checks["unknownProcessesStillRequireConfirmation"] = !CloseAssessment(uncertain: true).requiringConfirmation(policy).isEmpty
        policy.enabled = false
        checks["confirmationCanBeDisabled"] = CloseAssessment(programs: [vim], uncertain: true).requiringConfirmation(policy).isEmpty
    }

    static func sampleOpacity(_ layer: CALayer, count: Int, completion: @escaping ([Float]) -> Void) {
        var values: [Float] = []
        func tick(_ remaining: Int) {
            values.append(layer.presentation()?.opacity ?? layer.opacity)
            guard remaining > 1 else { completion(values); return }
            DispatchQueue.main.asyncAfter(deadline: .now()+0.08) { tick(remaining-1) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+0.05) { tick(count) }
    }
    static func runningCursorChecks(app: App, controller: TerminalWindowController, completion: @escaping ([String: Bool]) -> Void) {
        activateValidationApp()
        let terminal = controller.workspace.active.terminal
        guard let caret = terminal.subviews.first(where: { String(describing: type(of: $0)) == "CaretView" }), let layer = caret.layer else { completion(["cursorPresentationExists": false]); return }
        var results: [String: Bool] = [:], measurements: [String: [Float]] = [:]
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        func focus(_ target: TerminalWindowController, then action: @escaping () -> Void) {
            NSApp.activate(ignoringOtherApps: true); target.window?.makeKeyAndOrderFront(nil)
            target.window?.makeFirstResponder(target.workspace.active.terminal)
            func settled(_ remaining: Int) {
                let view = target.workspace.active.terminal
                if NSApp.isActive && target.window?.isKeyWindow == true && target.window?.firstResponder === view && view.hasFocus {
                    DispatchQueue.main.asyncAfter(deadline: .now()+0.05, execute: action)
                } else if remaining > 0 {
                    NSApp.activate(ignoringOtherApps: true); target.window?.makeKeyAndOrderFront(nil)
                    target.window?.makeFirstResponder(view)
                    DispatchQueue.main.asyncAfter(deadline: .now()+0.1) { settled(remaining-1) }
                } else {
                    print("Cursor focus did not settle: app=\(NSApp.isActive), key=\(target.window?.isKeyWindow ?? false), terminal=\(view.hasFocus)")
                    action()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now()+0.1) { settled(15) }
        }

        func measureBlink() {
            app.config.cursor.shape = "bar"; app.config.cursor.animation = "blink"; app.config.cursor.period = 0.6
            try! Configuration.save(app.config); app.applyAppearance()
            focus(controller) {
            terminal.configureCursor(shape: "bar", animation: "blink", period: 0.6)
            sampleOpacity(layer, count: 12) { blink in
                measurements["blink"] = blink
                results["cursorBlinkChangesOnScreen"] = reduceMotion || (blink.contains { $0 < 0.1 } && blink.contains { $0 > 0.9 })
                terminal.configureCursor(shape: "bar", animation: "noblink", period: 0.6)
                sampleOpacity(layer, count: 4) { steady in
                    measurements["noblink"] = steady
                    results["cursorNoBlinkStaysVisible"] = layer.animation(forKey: "opacity") == nil && steady.allSatisfy { $0 > 0.99 }
                    let path = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-test-results.json"
                    if let data = try? JSONSerialization.data(withJSONObject: measurements, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("CursorMotionSamples.json")) }
                    app.applyAppearance(); completion(results)
                }
            }
            }
        }
        focus(controller) {
            results["newWindowCursorStartsAnimating"] = reduceMotion || layer.animation(forKey: "opacity") != nil
            sampleOpacity(layer, count: 17) { breathe in
                measurements["breathe"] = breathe
                results["cursorBreatheChangesOnScreen"] = reduceMotion || (breathe.max()! - breathe.min()! > 0.2 && breathe.contains { (0.2...0.8).contains($0) })
                focus(controller) {
                    terminal.configureCursor(shape: "bar", animation: "breathe", period: 1.4)
                    if let other = app.windows.first(where: { $0 !== controller }) {
                        NotificationCenter.default.post(name: NSWindow.didResignMainNotification, object: other.window)
                        results["otherWindowDoesNotStopCursor"] = reduceMotion || layer.animation(forKey: "opacity") != nil
                        focus(other) {
                            results["cursorPausesWhenWindowInactive"] = layer.animation(forKey: "opacity") == nil
                            focus(controller) {
                                results["cursorRestartsWhenWindowRefocused"] = reduceMotion || layer.animation(forKey: "opacity") != nil
                                measureBlink()
                            }
                        }
                    } else { measureBlink() }
                }
            }
        }
    }

}

final class DropCaptureView: ShellView {
    var sent: [UInt8] = []
    override func send(source: TerminalView, data: ArraySlice<UInt8>) { sent.append(contentsOf: data) }
}

/// A deterministic input-context stand-in: commit the initial key and consume
/// its repeats, reproducing the interception the repeat override must bypass.
final class KeyboardRepeatCaptureView: ShellView {
    var sent: [UInt8] = []
    var interpretedKeyDowns = 0
    var commitsInitialText = true
    override func send(source:TerminalView,data:ArraySlice<UInt8>) { sent.append(contentsOf:data) }
    override func interpretKeyEvents(_ events:[NSEvent]) {
        interpretedKeyDowns += events.count
        for event in events where !event.isARepeat && commitsInitialText {
            if let text = event.characters { insertText(text,replacementRange:NSRange(location:NSNotFound,length:0)) }
        }
    }
}

/// Real PTY tests for local directory inheritance, isolated from foreground UI timing.
private final class DirectoryInheritanceChecks {
    let app: App
    var results: [String:Bool] = [:]
    var extraWorkspaces: [Workspace] = []
    var extraWindows: [NSWindow] = []
    let root = Configuration.url.deletingLastPathComponent().appendingPathComponent("directory-fixtures")
    var configured: String { root.appendingPathComponent("configured").path }
    var source: String { root.appendingPathComponent("source 'quoted' Ω").path }
    var second: String { root.appendingPathComponent("second").path }
    init(_ app: App) { self.app = app }
    static func run(_ app: App) { let test = DirectoryInheritanceChecks(app); test.start() }
    func canonical(_ path: String?) -> String? { path.map { URL(fileURLWithPath:$0).resolvingSymlinksInPath().path } }
    func at(_ pane: Pane,_ path: String) -> Bool { canonical(pane.localWorkingDirectory) == canonical(path) }
    func wait(_ condition: @escaping () -> Bool,_ completion: @escaping (Bool) -> Void) {
        let deadline = ProcessInfo.processInfo.systemUptime+5
        func poll() { if condition() { completion(true) } else if ProcessInfo.processInfo.systemUptime >= deadline { completion(false) } else { DispatchQueue.main.asyncAfter(deadline:.now()+0.04) { poll() } } }
        poll()
    }
    func start() {
        do {
            for path in [configured,source,second] { try FileManager.default.createDirectory(atPath:path,withIntermediateDirectories:true) }
            var config = Configuration(); config.shell = "/bin/sh"; config.closeOnExit = false
            config.advanced.loginShell = false; config.advanced.workingDirectory = configured
            config.advanced.environment = ["PS1":"directory-test$ ","HISTFILE":"/dev/null","BASH_ENV":"/dev/null","ENV":"/dev/null"]
            app.config = config; app.windows.forEach { $0.stop(); $0.window?.close() }; app.newWindow(nil)
            let controller = app.active!, pane = controller.workspace.active!
            wait({ self.at(pane,self.configured) && pane.terminal.getTerminal().exportPlainText().contains("directory-test$") }) { ready in
                self.results["newWindowUsesConfiguredDirectory"] = ready
                guard ready else { self.finish(); return }
                pane.terminal.send(txt:"cd "+ShellView.quotePath(self.source)+"\r")
                self.wait({ self.at(pane,self.source) }) { moved in
                    guard moved else { self.results["shellCanChangeDirectory"] = false; self.finish(); return }
                    controller.content.layoutSubtreeIfNeeded(); controller.workspace.split(vertical:true,config:controller.config)
                    let split = controller.workspace.active!
                    self.wait({ split !== pane && self.at(split,self.source) }) { inherited in
                        self.results["splitInheritsSpacesQuotesAndUnicodeDirectory"] = inherited
                        self.results["inheritingDoesNotChangeConfiguredDefaults"] = self.app.config.advanced.workingDirectory == self.configured
                        split.terminal.send(txt:"cd "+ShellView.quotePath(self.second)+"\r")
                        self.wait({ self.at(split,self.second) }) { moved in
                            guard moved else { self.results["activeSplitChangesDirectory"] = false; self.finish(); return }
                            self.checkTabs(controller)
                        }
                    }
                }
            }
        } catch { print("Directory tests:",error); results["directoryFixturesReady"] = false; finish() }
    }
    func checkTabs(_ controller: TerminalWindowController) {
        controller.newTab(nil); let tab = controller.workspace.active!
        wait({ self.at(tab,self.second) }) { inherited in
            self.results["newTabUsesActiveSplitDirectory"] = inherited
            // A remote OSC 7 update must not redirect a new local shell into /etc.
            tab.terminal.feed(text:"\u{1b}]7;file://remote.example/etc\u{1b}\\")
            controller.newTab(nil); let remote = controller.workspace.active!
            self.wait({ self.at(remote,self.second) }) { local in
                self.results["remoteDirectoryReportsDoNotOverrideLocalCWD"] = local
                self.app.config.advanced.inheritWorkingDirectory = false
                controller.newTab(nil); let fixed = controller.workspace.active!
                self.wait({ self.at(fixed,self.configured) }) { fixedDirectory in
                    self.results["inheritanceCanBeDisabled"] = fixedDirectory
                    self.app.config.advanced.inheritWorkingDirectory = true
                    fixed.stop(); controller.newTab(nil); let fallback = controller.workspace.active!
                    self.wait({ self.at(fallback,self.configured) }) { fallbackDirectory in
                        self.results["exitedSessionFallsBackToConfiguredDirectory"] = fallbackDirectory
                        self.app.newWindow(nil); let windowPane = self.app.windows.last!.workspace.active!
                        self.wait({ self.at(windowPane,self.configured) }) { newWindow in
                            self.results["newWindowsDoNotInheritOtherWindows"] = newWindow
                            self.checkRecoveredShell()
                        }
                    }
                }
            }
        }
    }
    func mount(_ workspace: Workspace) {
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1000,height:650),styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false; window.contentView = workspace.root; workspace.root.layoutSubtreeIfNeeded()
        extraWindows.append(window); extraWorkspaces.append(workspace)
    }
    func checkRecoveredShell() {
        do {
            let config = app.config, first = Workspace(config:config,startProcesses:false); mount(first)
            var env = ShellEnvironment.session(); env.merge(config.advanced.environment) { _,next in next }
            let connection = try SessionRecovery.launch(shell:"/bin/sh",args:[],environment:env,directory:source,rows:24,cols:80)
            first.active.terminal.beginSession(connection)
            wait({ !first.active.terminal.replayingSession && self.at(first.active,self.source) }) { ready in
                guard ready else { self.results["helperDirectoryAvailable"] = false; self.finish(); return }
                connection.detach()
                DispatchQueue.main.asyncAfter(deadline:.now()+0.15) {
                    do {
                        let recovered = Workspace(config:config,startProcesses:false); self.mount(recovered)
                        recovered.active.terminal.beginSession(try SessionRecovery.connect(connection.id))
                        self.wait({ !recovered.active.terminal.replayingSession && self.at(recovered.active,self.source) }) { attached in
                            self.results["recoveredShellRetainsLocalDirectory"] = attached
                            // Use the same new-session path as a normal split, with real child PTYs.
                            let child = Workspace(config:config,inheritedDirectory:recovered.active.localWorkingDirectory); self.mount(child)
                            self.wait({ self.at(child.active,self.source) }) { inherited in
                                self.results["recoveredShellDirectoryCanStartNewSessions"] = inherited
                                self.checkFallbackAndConfig()
                            }
                        }
                    } catch { print(error); self.results["recoveredShellAttaches"] = false; self.finish() }
                }
            }
        } catch { print(error); results["helperLaunches"] = false; finish() }
    }
    func checkFallbackAndConfig() {
        do {
            var config = Configuration(); config.advanced.inheritWorkingDirectory = false
            config.advanced.limitFingerprinting = true
            let file = root.appendingPathComponent("directory-settings.toml"); try Configuration.save(config,to:file)
            results["directoryPreferenceRoundTripsTOML"] = try Configuration.load(from:file).advanced.inheritWorkingDirectory == false
            let profile = TerminalProfile(name:"Directory fixture",configuration:config)
            try ProfileStore.save(profile,base:app.config,in:app.profileDirectory)
            app.reloadProfiles()
            let loaded = try ProfileStore.load(ProfileStore.url(profile.id,in:app.profileDirectory),base:app.config)
            results["terminalPrivacyRoundTrip"] = try Configuration.load(from:file).advanced.limitFingerprinting &&
                loaded.applying(to:app.config).advanced.limitFingerprinting && !Configuration().advanced.limitFingerprinting
            results["namedProfileKeepsDirectoryPreference"] = !loaded.applying(to:app.config).advanced.inheritWorkingDirectory
            var candidate = loaded.applying(to:app.config); candidate.advanced.sessionRecovery.toggle()
            try app.saveSettings(candidate,profileID:profile.id)
            results["recoveryPreferenceSavesWhenEditingNamedProfile"] = app.config.advanced.sessionRecovery == candidate.advanced.sessionRecovery
            app.config.advanced.workingDirectory = root.appendingPathComponent("missing").path
            app.newWindow(nil); let pane = app.windows.last!.workspace.active!
            wait({ self.at(pane,FileManager.default.homeDirectoryForCurrentUser.path) }) { home in
                self.results["missingStartingDirectoryFallsBackToHome"] = home; self.finish()
            }
        } catch { print(error); results["directoryConfigurationValid"] = false; finish() }
    }
    func finish() {
        extraWorkspaces.forEach { $0.stop() }; extraWindows.forEach { $0.close() }; app.windows.forEach { $0.stop() }
        let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-directory-results.json"
        do { try JSONSerialization.data(withJSONObject:results,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output)); print(results) } catch { print(error); exit(2) }
        exit(results.values.allSatisfy { $0 } ? 0 : 1)
    }
}

private enum TabOverflowChecks {
    private static func checkBells(_ controller: TerminalWindowController, into checks: inout [String:Bool]) {
        let bar = controller.tabBar, app = controller.application
        let first = controller.workspaces[0], second = controller.workspaces[1]
        func marked(_ ws: Workspace) -> Bool {
            bar.buttons.first { $0.workspaceID == ws.id }?.button.image === TerminalTabItem.bellDot
        }
        SelfTest.focusForKeyboardTest(controller)
        first.active.terminal.feed(text:"\u{7}")
        checks["visibleTabBellDoesNotMarkTab"] = !marked(first) && !first.hasPendingBell
        let pane = second.active!
        var config = controller.config
        config.bell.badge = false
        config.bell.desktopNotifications = true
        pane.apply(config)
        var received: [UUID] = []
        let handler = second.notification
        second.notification = { id, notice in
            if notice.title == "Build" && notice.body == "Done" { received.append(id) }
        }
        let message = "\u{1b}]777;notify;Build;Done\u{7}"
        pane.terminal.replayingSession = true
        pane.terminal.feed(text:"\u{7}" + message)
        pane.terminal.replayingSession = false
        checks["replayingBackgroundOutputDoesNotAlert"] = !marked(second) && received.isEmpty
        pane.terminal.feed(text:message)
        checks["backgroundNotificationUsesSendingPane"] = pane.window == nil && received == [pane.id] && !marked(second)
        let receiver = LinkOpeningChecks()
        let original = pane.terminal.terminalDelegate
        pane.terminal.terminalDelegate = receiver
        let notice = TerminalNotice(id:"job",focus:false,report:true,buttons:["A","B"])
        let action = TerminalNotifications.shared.category(for:notice.buttons).actions[1].identifier
        TerminalNotifications.shared.handle(action,info:notice.metadata(pane:pane.id),in:app)
        checks["osc99RepliesToBackgroundPane"] = String(decoding:receiver.sent,as:UTF8.self) == "\u{1b}]99;i=job;2\u{1b}\\"
            && controller.workspace === first
        receiver.sent.removeAll()
        pane.terminal.allowsDesktopNotifications = false
        TerminalNotifications.shared.handle(action,info:notice.metadata(pane:pane.id),in:app)
        checks["osc99DisabledAction"] = receiver.sent.isEmpty
        pane.terminal.allowsDesktopNotifications = true
        pane.terminal.terminalDelegate = original
        second.notification = handler
        let item = bar.buttons[1], width = item.preferredWidth
        pane.terminal.feed(text:"\u{7}\u{7}")
        checks["backgroundBellsMarkOnlySourceWithoutDockBadge"] = marked(second) && !marked(first)
            && bar.buttons[1] === item && item.preferredWidth == width && bar.allTabsMenu().items[1].image != nil
        let other = TerminalWindowController(application:app)
        app.windows.append(other); other.showWindow(nil); SelfTest.focusForKeyboardTest(other)
        first.active.terminal.feed(text:"\u{7}")
        checks["nonKeyWindowMarksSelectedTab"] = marked(first) && marked(second)
        controller.selectTab(at:1)
        checks["selectingTabWithoutActivatingWindowKeepsBell"] = marked(first) && marked(second)
        SelfTest.focusForKeyboardTest(controller)
        checks["activatingWindowClearsOnlyVisibleTab"] = marked(first) && !marked(second)
        let split = other.workspace, sender = split.active!
        split.split(vertical:true,config:config)
        split.toggleMaximizePane()
        sender.apply(config)
        split.notification = { id, _ in received.append(id) }
        sender.terminal.feed(text:message)
        checks["notificationFromHiddenSplitUsesSendingPane"] = sender.window == nil && received == [pane.id, sender.id]
        TerminalNotifications.shared.focus(sender.id,in:app)
        checks["notificationRevealsHiddenSplit"] = split.isPaneMaximized && split.active === sender
            && sender.window === other.window && other.window?.firstResponder === sender.terminal
        other.stop(); other.window?.close()
        SelfTest.focusForKeyboardTest(controller)
        _ = controller.moveTab(id:first.id,toInsertionIndex:2)
        checks["bellFollowsTabAfterReorder"] = marked(first) && bar.buttons[1].hasPendingBell
        _ = controller.moveTab(id:first.id,toInsertionIndex:0)
        controller.selectTab(at:0)
        checks["selectingTabClearsItsBell"] = !marked(first) && !first.hasPendingBell
        pane.apply(controller.config)
    }
    static func run(_ app: App) {
        var checks: [String:Bool] = [:]
        app.windows.forEach { $0.stop(); $0.window?.close() }
        var config = Configuration(); config.shell = "/bin/sh"; config.advanced.loginShell = false
        config.advanced.environment = ["PS1":"$ ","HISTFILE":"/dev/null","ENV":"/dev/null","BASH_ENV":"/dev/null"]
        config.closeConfirmation.enabled = false; config.closeOnExit = false; config.theme = "moth-dark"
        config.window.opacity = 1; config.window.frosted = false; config.background.style = "solid"
        app.config = config; app.newWindow(nil)
        let controller = app.windows.last!, bar = controller.tabBar
        for _ in 1..<12 { controller.newTab(nil) }
        let originalPIDs = Set(controller.workspaces.flatMap(\.panes).map { $0.terminal.process.shellPid })
        func layout() {
            controller.window?.contentView?.superview?.layoutSubtreeIfNeeded()
            for accessory in controller.window?.titlebarAccessoryViewControllers ?? [] { accessory.view.layoutSubtreeIfNeeded() }
            controller.content.layoutSubtreeIfNeeded(); controller.footer.superview?.layoutSubtreeIfNeeded(); bar.layoutSubtreeIfNeeded()
        }
        func selectedVisible() -> Bool {
            guard let button = bar.buttons.first(where: { $0.workspaceID == controller.workspace.id }) else { return false }
            let visible = bar.scrollView.contentView.bounds
            return button.frame.minX >= visible.minX-0.5 && button.frame.maxX <= visible.maxX+0.5
        }
        controller.window?.setContentSize(NSSize(width:560,height:500)); layout()
        checks["narrowWindowKeepsAllTwelveTabs"] = bar.buttons.count == 12 && bar.isOverflowing
        checks["overflowTabsKeepReadableWidths"] = bar.buttons.allSatisfy { $0.frame.width >= 91.5 && $0.frame.width <= 170.5 }
        checks["newTabIsFullyVisible"] = controller.index == 11 && selectedVisible()
        checks["overflowControlsAppearOnlyWhenNeeded"] = !bar.overflowButton.isHidden && !bar.previousButton.isHidden && !bar.nextButton.isHidden
        controller.selectTab(at:0); layout()
        checks["selectingFirstTabRevealsBeginning"] = selectedVisible() && bar.scrollView.contentView.bounds.minX < 0.5 && !bar.previousButton.isEnabled && bar.nextButton.isEnabled
        checkBells(controller, into:&checks); layout()
        app.lastTerminalWindow = controller; app.buildMenu()
        let command9 = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:0,windowNumber:controller.window!.windowNumber,context:nil,characters:"9",charactersIgnoringModifiers:"9",isARepeat:false,keyCode:25)!
        let selectedByKey = NSApp.mainMenu?.performKeyEquivalent(with:command9) == true; layout()
        checks["commandNineRevealsHiddenTab"] = selectedByKey && controller.index == 8 && selectedVisible()
        let before = bar.scrollView.contentView.bounds.minX, selectedID = controller.workspace.id
        bar.previousTabs()
        checks["scrollingTabsDoesNotChangeActiveSession"] = controller.workspace.id == selectedID && bar.scrollView.contentView.bounds.minX < before
        let menu = bar.allTabsMenu()
        checks["allTabsMenuIncludesEverySessionAndShortcuts"] = menu.items.count == 12 && menu.items.prefix(9).enumerated().allSatisfy { $0.element.keyEquivalent == String($0.offset+1) } && menu.items.suffix(3).allSatisfy { $0.keyEquivalent.isEmpty }
        checks["allTabsMenuChecksOnlyActiveTab"] = menu.items.filter { $0.state == .on }.count == 1 && menu.items[8].state == .on
        let originalBinding = app.config.keybindings["selectTab1"]
        app.config.keybindings["selectTab1"] = "cmd+alt+1"
        let customMenu = bar.allTabsMenu()
        let customKey = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[.command,.option],timestamp:0,windowNumber:controller.window!.windowNumber,context:nil,characters:"1",charactersIgnoringModifiers:"1",isARepeat:false,keyCode:18)!
        let customSelected = customMenu.performKeyEquivalent(with:customKey); layout()
        checks["allTabsMenuHonoursConfiguredShortcuts"] = customSelected && controller.index == 0 && selectedVisible()
        app.config.keybindings["selectTab1"] = originalBinding
        controller.selectTabFromMenu(menu.items[11]); layout()
        checks["menuCanRevealTwelfthTab"] = controller.index == 11 && selectedVisible()
        let staleItem = bar.allTabsMenu().items[3], movedID = controller.workspaces[3].id
        _ = controller.moveTab(id:movedID,toInsertionIndex:0)
        controller.selectTabFromMenu(staleItem); layout()
        checks["menuSelectionUsesStableIdentityAfterReorder"] = controller.workspace.id == movedID && controller.index == 0 && selectedVisible()
        controller.window?.setContentSize(NSSize(width:2200,height:500)); layout()
        checks["wideWindowRemovesOverflowControls"] = !bar.isOverflowing && bar.overflowButton.isHidden && bar.previousButton.isHidden && bar.nextButton.isHidden
        controller.window?.setContentSize(NSSize(width:560,height:500)); controller.selectTab(at:11); layout()
        checks["shrinkingWindowKeepsSelectionVisible"] = bar.isOverflowing && selectedVisible()
        app.config.window.chromePosition = "titlebar"; app.applyAppearance(); layout()
        func closeTargetsReachable() -> Bool {
            defer { bar.revealSelectedTab() }
            guard let parent = bar.superview, bar.buttons.count == 12 else { return false }
            return bar.buttons.allSatisfy { item in
                item.scrollToVisible(item.bounds)
                layout()
                let frame = item.closeButton.frame
                let centre = item.convert(NSPoint(x:frame.midX,y:frame.midY),to:parent)
                return item.bounds.contains(frame) && frame.maxX <= item.bounds.maxX-4
                    && !item.button.isBordered && item.button.frame.maxX <= frame.minX
                    && bar.hitTest(centre) === item.closeButton
            }
        }
        checks["titlebarCloseTargetsReachable"] = closeTargetsReachable()
        checks["overflowWorksInNativeTitlebar"] = bar.isOverflowing && selectedVisible() && controller.window!.titlebarAccessoryViewControllers.contains { controller.footer.isDescendant(of:$0.view) }
        app.config.window.showTabBar = false; app.applyAppearance(); layout()
        checks["tabPreferenceHidesWholeOverflowBar"] = bar.isHidden
        app.config.window.showTabBar = true; app.config.window.showStatusBar = false; app.config.window.chromePosition = "bottom"
        app.applyAppearance(); layout()
        checks["overflowWorksWithoutStatusText"] = !bar.isHidden && controller.status.isHidden && bar.isOverflowing && selectedVisible()
        controller.workspace.active.title = String(repeating:"long terminal title ",count:10); controller.refreshFooter(); layout()
        checks["longTitleDoesNotCrushOtherTabs"] = bar.buttons.allSatisfy { $0.frame.width >= 91.5 && $0.frame.width <= 170.5 } && selectedVisible()
        checks["footerCloseTargetsReachable"] = closeTargetsReachable()
        bar.buttons.last?.closeButton.performClick(nil); layout()
        checks["closingActiveTabRevealsItsNeighbour"] = controller.workspaces.count == 11 && selectedVisible() && bar.allTabsMenu().items.count == 11
        controller.selectTab(at:0); layout()
        let right = bar.scrollView.convert(NSPoint(x:bar.scrollView.bounds.maxX-1,y:bar.scrollView.bounds.midY),to:nil)
        bar.autoscrollDrag(at:right)
        checks["draggingAtEdgeScrollsHiddenTabs"] = bar.scrollView.contentView.bounds.minX > 0
        let remainingPIDs = Set(controller.workspaces.flatMap(\.panes).map { $0.terminal.process.shellPid })
        checks["tabNavigationPreservesOriginalPTYProcesses"] = remainingPIDs.count == 11 && remainingPIDs.isSubset(of:originalPIDs)
        controller.selectTab(at:0); app.config.window.showStatusBar = true; app.applyAppearance(); layout()
        controller.workspaces[2].active.title = "shell@host:~"
        controller.refreshFooter()
        controller.workspaces[2].active.terminal.feed(text:"\u{7}")
        layout()
        let hover = bar.buttons[1].closeButton
        let entered = NSEvent.enterExitEvent(with:.mouseEntered,location:.zero,modifierFlags:[],timestamp:0,windowNumber:controller.window!.windowNumber,context:nil,eventNumber:1,trackingNumber:0,userData:nil)!
        hover.mouseEntered(with:entered)
        checks["tabCloseHover"] = hover.hovered && hover.contentTintColor == .labelColor
        if let bitmap = controller.footer.bitmapImageRepForCachingDisplay(in:controller.footer.bounds) {
            controller.footer.cacheDisplay(in:controller.footer.bounds,to:bitmap)
            if let data = bitmap.representation(using:.png,properties:[:]),let path = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] { try? data.write(to:URL(fileURLWithPath:path).deletingLastPathComponent().appendingPathComponent("TabsFooterPreview.png")) }
        }
        hover.mouseExited(with:entered)
        checks["tabCloseHoverEnds"] = !hover.hovered && hover.contentTintColor == .secondaryLabelColor
        let active = controller.workspace
        if let background = bar.buttons.dropFirst().first {
            background.closeButton.performClick(nil); layout()
            checks["backgroundCloseKeepsActiveTab"] = controller.workspace === active && controller.workspaces.count == 10
                && !controller.workspaces.contains { $0.id == background.workspaceID } && selectedVisible()
        } else { checks["backgroundCloseKeepsActiveTab"] = false }
        controller.closePane(); layout()
        checks["closingPaneStillRevealsNeighbour"] = controller.workspaces.count == 9 && selectedVisible()
        let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-tabs-results.json"
        do { try JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output)); print(checks) } catch { print(error); exit(2) }
        if CommandLine.arguments.contains("--tabs-review") { return }
        app.windows.forEach { $0.stop() }; exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
}

private final class PointerChecks: ShellView {
    private var dragged: String?
    private var simulateDrag = true
    private var preview = ""
    override func trackSelection(_ source: TerminalDragTextView, event: NSEvent) -> Bool {
        guard simulateDrag else { return false }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        preview = source.string
        if source.writeSelection(to: board, types: source.writablePasteboardTypes) {
            dragged = board.string(forType: .string)
        }
        return dragged != nil
    }

    static func run(_ app: App) {
        var checks = [String: Bool]()
        let view = PointerChecks(frame: NSRect(x: 0, y: 0, width: 760, height: 350))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 390),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView?.addSubview(view)
        let tab = TerminalTabButton(frame: NSRect(x: 0, y: 350, width: 180, height: 40))
        tab.title = "Example"
        window.contentView?.addSubview(tab)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        view.resize(cols: 80, rows: 20)
        let size = view.getOptimalFrameSize()
        let width = (size.width - (view.subviews.first { $0 is NSScroller }?.frame.width ?? 0)) / 80
        func mouse(_ type: NSEvent.EventType, _ column: CGFloat, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            let location = view.convert(NSPoint(x: (column + 0.5) * width, y: view.bounds.height - size.height / 40), to: nil)
            return NSEvent.mouseEvent(with: type, location: location, modifierFlags: flags, timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
        }
        func drag(_ start: CGFloat, _ end: CGFloat) {
            view.mouseDown(with: mouse(.leftMouseDown, start))
            if view.dragged != nil { return }
            view.mouseDragged(with: mouse(.leftMouseDragged, end))
            view.mouseUp(with: mouse(.leftMouseUp, end))
        }
        view.feed(text: "abc def ghi")
        drag(0, 7)
        checks["normalSelection"] = view.getSelection() == "abc def" && view.dragged == nil
        drag(2, 10)
        checks["dragCopiesSelection"] = view.dragged == "abc def" && view.getSelection() == "abc def"
        view.dragged = nil
        view.simulateDrag = false
        drag(2, 6)
        checks["quickReselection"] = view.getSelection() == "c de" && view.dragged == nil
        view.mouseDown(with: mouse(.leftMouseDown, 3))
        view.mouseUp(with: mouse(.leftMouseUp, 3))
        view.simulateDrag = true
        checks["clickClearsSelection"] = view.getSelection() == nil && view.dragged == nil
        drag(7, 0)
        drag(1, 10)
        checks["backwardsSelection"] = view.dragged == "abc def"
        view.dragged = nil
        drag(7, 10)
        checks["endIsExclusive"] = view.dragged == nil && view.getSelection() == " gh"
        view.feed(text: "\u{1b}[?1000h")
        drag(8, 12)
        checks["mouseReporting"] = view.dragged == nil
        view.feed(text: "\u{1b}[?1000l")
        view.selectNone()
        view.getTerminal().resetFromHost()
        view.feed(text: "日本語 🦋\r\nsecond line")
        view.selectAll()
        let selected = view.getSelection()
        drag(1, 10)
        checks["multilineUnicode"] = selected?.contains("日本語 🦋\nsecond line") == true && view.dragged == selected
        checks["multilinePreview"] = view.preview.contains("日本語 🦋") && view.preview.contains("\nsecond line")
        checks["terminalFocus"] = window.firstResponder === view && !view.subviews.contains { $0 is TerminalDragTextView }
        let location = tab.convert(NSPoint(x: 40, y: 16), to: nil)
        NSCursor.arrow.set()
        for pressed in [true, false] {
            let flags = NSEvent.keyEvent(with: .flagsChanged, location: location, modifierFlags: pressed ? .command : [],
                                         timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "",
                                         charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55)!
            view.flagsChanged(with: flags)
            checks["tabPointer.\(pressed)"] = NSCursor.current == NSCursor.arrow
        }
        let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
        try! JSONSerialization.data(withJSONObject: checks, options: [.prettyPrinted, .sortedKeys]).write(to: url)
        app.windows.forEach { $0.stop() }
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
}

private final class LinkOpeningChecks: TerminalViewDelegate {
    func clipboardCopy(source: TerminalView,content: Data) {}
    var links: [String] = []
    var sent: [UInt8] = []
    func sizeChanged(source: TerminalView,newCols: Int,newRows: Int) {}
    func setTerminalTitle(source: TerminalView,title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView,directory: String?) {}
    func send(source: TerminalView,data: ArraySlice<UInt8>) { sent.append(contentsOf:data) }
    func scrolled(source: TerminalView,position: Double) {}
    func rangeChanged(source: TerminalView,startY: Int,endY: Int) {}
    func requestOpenLink(source: TerminalView,link: String,params: [String:String]) { links.append(link) }
    static func protocols(_ app: App) {
        let delegate = LinkOpeningChecks()
        let view = ShellView(frame:NSRect(x:0,y:0,width:600,height:240))
        let window = NSWindow(contentRect:view.frame,styleMask:[.titled],backing:.buffered,defer:false)
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        view.terminalDelegate = delegate
        let terminal = view.getTerminal()
        let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
        var checks = [String:Bool]()
        func osc(_ code:Int,_ data:String) -> String {
            delegate.sent.removeAll()
            view.feed(text:"\u{1b}]\(code);" + data + "\u{1b}\\")
            return String(decoding:delegate.sent,as:UTF8.self)
        }
        let original = osc(21,"foreground=?;background=?;1=?")
        let colors = osc(21,"foreground=rgb:f/0/0;1=#abc;foreground=?;1=?;nonsense=?")
        checks["osc21Query"] = colors == "\u{1b}]21;foreground=rgb:ffff/0000/0000;1=rgb:a000/b000/c000;unknown=bm9uc2Vuc2U\u{1b}\\"
        terminal.limitFingerprinting = true
        let masked = osc(21,"foreground=?;1=?;cursor_text=?;selection_background=?")
        checks["osc21Privacy"] = !masked.contains("ffff/0000/0000") && !masked.contains("a000/b000/c000") &&
            masked.contains("cursor_text=rgb:") && terminal.queryCounts.standardisedColours == 4
        terminal.limitFingerprinting = false
        view.advanced.limitFingerprinting = true
        let size = view.getWindowSize()
        checks["privatePTYSize"] = size.ws_xpixel == 0 && size.ws_ypixel == 0 && size.ws_col > 0 && size.ws_row > 0
        checks["osc21Restore"] = !original.isEmpty && osc(21,"foreground;1;foreground=?;background=?;1=?") == original
        checks["osc21Dynamic"] = osc(21,"cursor_text=;cursor_text=?") == "\u{1b}]21;cursor_text=\u{1b}\\"
        checks["osc21Invalid"] = osc(21,"foreground=rgbi:nan/0/0;1=#ttt;foreground=?;background=?;1=?") == original
        var notices = [TerminalNotice]()
        view.notificationHandler = { notices.append($0) }
        _ = osc(99,";Disabled")
        checks["osc99OptIn"] = notices.isEmpty
        view.allowsDesktopNotifications = true
        _ = osc(99,"i=build:a=report,-focus:c=1:d=0;Build")
        _ = osc(99,"i=build:p=body:e=1;RG9uZQ==")
        checks["osc99Chunks"] = notices.count == 1 && notices.first?.title == "Build" && notices.first?.body == "Done"
        checks["osc99Actions"] = notices.first?.focus == false && notices.first?.response(closed:false) == "\u{1b}]99;i=build;\u{1b}\\"
            && notices.first?.response(closed:true) == "\u{1b}]99;i=build:p=close;\u{1b}\\"
        _ = osc(99,"i=build:p=close;")
        checks["osc99Close"] = notices.last?.close == true && notices.last?.id == "build"
        view.replayingSession = true
        _ = osc(99,";Replay")
        view.replayingSession = false
        _ = osc(99,"e=1;invalid!")
        checks["osc99Suppressed"] = notices.count == 2
        let capabilities = osc(99,"i=test:p=?;")
        checks["osc99Capabilities"] = capabilities.hasPrefix("\u{1b}]99;i=test:p=?;a=focus,report") && capabilities.contains("icon,buttons")
        let pixel = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:8,pixelsHigh:8,bitsPerSample:8,
                                     samplesPerPixel:3,hasAlpha:false,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        var red = [255,0,0]
        for row in 0..<8 { for col in 0..<8 { pixel.setPixel(&red,atX:col,y:row) } }
        for format in [NSBitmapImageRep.FileType.png,.jpeg,.gif] {
            let key = "osc99Image\(format.rawValue)"
            guard let data = pixel.representation(using:format,properties:[:]) else { checks[key] = false; continue }
            let encoded = data.base64EncodedString()
            _ = osc(99,"i=job:g=cache:d=0:a=report;Job")
            _ = osc(99,"i=job:p=icon:e=1:d=0;" + encoded.prefix(7))
            _ = osc(99,"i=job:p=icon:e=1:d=0;" + encoded.dropFirst(7))
            _ = osc(99,"i=job:p=buttons;Open\u{2028}閉じる")
            guard let job = notices.last, job.icon == data else { checks[key] = false; continue }
            let content = UNMutableNotificationContent()
            content.title = job.title
            let file = NoticeImage.attach(job,to:content)
            checks[key] = file != nil && content.attachments.count == 1
            checks[key+"TitleOnly"] = content.title == localized("Notification") && content.body == job.title
            if let file { try? FileManager.default.removeItem(at:file) }
            _ = osc(99,"i=other:g=cache;Another")
            checks[key+"Cache"] = notices.last?.icon == data
        }
        if let job = notices.first(where:{ $0.id == "job" }) {
            let content = UNMutableNotificationContent()
            content.title = job.title
            content.body = "Done"
            let file = NoticeImage.attach(job,to:content)
            checks["osc99PreservesMessage"] = file != nil && content.title == job.title && content.body == "Done"
            if let file { try? FileManager.default.removeItem(at:file) }
            content.body = ""
            checks["osc99PlainTitle"] = NoticeImage.attach(TerminalNotice(title:job.title),to:content) == nil
                && content.title == job.title && content.body.isEmpty
            let center = TerminalNotifications()
            let category = center.category(for:job.buttons)
            checks["osc99Buttons"] = category.actions.map(\.title) == ["Open","閉じる"]
            let index = TerminalNotifications.buttonIndex(category.actions.last?.identifier ?? "",count:job.buttons.count)
            checks["osc99ButtonNumber"] = index == 2 && job.response(closed:false,button:index) == "\u{1b}]99;i=job;2\u{1b}\\"
            checks["osc99ClickWithoutButton"] = job.response(closed:false) == "\u{1b}]99;i=job;\u{1b}\\"
            checks["osc99ActionIsolation"] = center.category(for:["Other"]).identifier != category.identifier
                && center.category(for:job.buttons).identifier == category.identifier
                && TerminalNotifications.buttonIndex("terminal.button.3",count:2) == nil
        } else { checks["osc99Buttons"] = false }
        _ = osc(99,"i=test:d=0:n=aW5mbw==;Info")
        _ = osc(99,"i=test:p=buttons:e=1;" + Data("A\u{2028}B\u{2028}C\u{2028}D\u{2028}E".utf8).base64EncodedString())
        checks["osc99NamedIcon"] = notices.last.map { NoticeImage.png($0) != nil } == true
        checks["osc99ButtonLimit"] = notices.last?.buttons == ["A","B","C","D"] && notices.last?.response(closed:false,button:1) == nil
        _ = osc(99,"i=bad:d=0;Bad")
        _ = osc(99,"i=bad:p=icon:e=1;bm90LWFuLWltYWdl")
        checks["osc99BadIcon"] = notices.last?.title == "Bad" && notices.last?.icon == nil
        view.allowsDesktopNotifications = false
        view.allowsDesktopNotifications = true
        _ = osc(99,"g=cache;New")
        checks["osc99CacheReset"] = notices.last?.icon == nil
        view.feed(text:"\u{1b}[?25l")
        _ = osc(66,"s=2;Moth")
        checks["osc66Scale"] = terminal.buffer.x == 8 && terminal.buffer.y == 0
        view.feed(text:"\r\n!")
        checks["osc66Skip"] = terminal.buffer.x == 9 && terminal.getCharacter(col:8,row:1) == "!"
        view.feed(text:"\r\nH")
        _ = osc(66,"n=1:d=2:v=1;2")
        view.feed(text:"O   x")
        _ = osc(66,"n=1:d=2:w=1;12")
        checks["osc66Fraction"] = terminal.buffer.x == 8
        _ = osc(66,"s=8;invalid")
        _ = osc(66,"n=9:d=2;invalid")
        checks["osc66Invalid"] = terminal.buffer.x == 8
        view.feed(text:"\r\n")
        _ = osc(66,"s=3;Swift 🦋")
        checks["osc66Unicode"] = terminal.buffer.x == 24
        let width = Int(view.bounds.width), height = Int(view.bounds.height)
        let context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,
                                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        view.renderCPUFrame(in:context)
        func save(_ image:CGImage?,_ name:String) -> Bool {
            guard let image, let bytes = NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]) else { return false }
            do { try bytes.write(to:output.deletingLastPathComponent().appendingPathComponent(name+".png")); return true }
            catch { return false }
        }
        checks["osc66Native"] = save(context.makeImage(),"SizedNative")
        view.usesGPU = true
        checks["osc66Metal"] = save(view.gpuFrameImage(offscreen:true),"SizedMetal")
        view.selectAll()
        checks["osc66Copy"] = view.getSelection()?.contains("Moth") == true && view.getSelection()?.contains("x12") == true
        checks["osc66Search"] = terminal.find("x12").matches.first?.endColumn == 8
        view.selectNone()
        view.feed(text:"\u{1b}[HZ")
        checks["osc66Overwrite"] = terminal.getCharacter(col:0,row:0) == "Z" && terminal.getLine(row:1)?.getWidth(index:0) == 1
        view.feed(text:"\u{1b}[1;4H\u{1b}[X")
        checks["osc66Erase"] = terminal.getLine(row:1)?.getWidth(index:2) == 1
        terminal.resetFromHost()
        view.feed(text:"\u{1b}[1;\(terminal.cols)H")
        _ = osc(66,"s=2;A")
        checks["osc66Wrap"] = terminal.buffer.x == 2 && terminal.buffer.y == 1
        view.feed(text:"\u{1b}[\(terminal.rows);1H")
        _ = osc(66,"s=3;B")
        checks["osc66Scroll"] = terminal.buffer.y == terminal.rows-3 && terminal.buffer.x == 3
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        app.windows.forEach { $0.stop() }
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }

    static func run(_ app: App) {
        let delegate = LinkOpeningChecks(),view = TerminalView(frame:NSRect(x:0,y:0,width:800,height:400))
        let window = NSWindow(contentRect:view.frame,styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false; window.contentView = view; view.terminalDelegate = delegate
        view.resize(cols:80,rows:20)
        func event(_ type: NSEvent.EventType,_ col: CGFloat,_ flags: NSEvent.ModifierFlags,_ row: CGFloat = 0) -> NSEvent {
            let size = view.getOptimalFrameSize(),scroller = view.subviews.first { $0 is NSScroller }?.frame.width ?? 0
            let width = (size.width-scroller)/CGFloat(view.getTerminal().cols),height = size.height/CGFloat(view.getTerminal().rows)
            let point = view.convert(NSPoint(x:(col+0.5)*width,y:view.frame.height-height*(row+0.5)),to:nil)
            return NSEvent.mouseEvent(with:type,location:point,modifierFlags:flags,timestamp:0,windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:0)!
        }
        var checks: [String:Bool] = [:]
        view.feed(text:"https://getmoth.dev")
        func shape(_ name: String) {
            view.feed(text: "\u{1b}]22;" + name + "\u{1b}\\")
        }
        func pointer(_ flags: NSEvent.ModifierFlags = []) -> NSCursor {
            view.cursorUpdate(with: event(.mouseMoved, 5, flags))
            return NSCursor.current
        }
        shape("crosshair")
        checks["osc22Shell"] = pointer() == .crosshair
        shape(">wait,grab")
        checks["osc22Push"] = pointer() == .openHand
        shape("=grabbing")
        checks["osc22Replace"] = pointer() == .closedHand
        shape("<")
        delegate.sent.removeAll()
        shape("?__current__,__default__,__grabbed__,pointer,unknown")
        checks["osc22Query"] = String(decoding: delegate.sent, as: UTF8.self) == "\u{1b}]22;wait,text,default,1,0\u{1b}\\"
        shape("<")
        shape("unknown")
        checks["osc22Pop"] = pointer() == .crosshair
        view.feed(text: "\u{1b}[?1049h")
        checks["osc22NewScreen"] = pointer() == .iBeam
        shape("grab")
        view.feed(text: "\u{1b}[?1049l")
        checks["osc22RestoredScreen"] = pointer() == .crosshair
        view.getTerminal().resetFromHost()
        checks["osc22Reset"] = pointer() == .iBeam
        view.feed(text: "\u{1b}[?1049h")
        checks["osc22ResetAlternate"] = pointer() == .iBeam
        view.feed(text: "\u{1b}[?1049lhttps://getmoth.dev\u{1b}[?1003h")
        shape("grab")
        checks["osc22Reporting"] = pointer() == .openHand && pointer(.shift) == .iBeam && pointer([.command, .shift]) == .pointingHand
        shape("")
        checks["osc22Clear"] = pointer() == .arrow
        delegate.sent.removeAll()
        view.mouseMoved(with: event(.mouseMoved, 5, .shift))
        view.mouseDown(with: event(.leftMouseDown, 0, .shift))
        view.mouseDragged(with: event(.leftMouseDragged, 5, []))
        view.mouseUp(with: event(.leftMouseUp, 5, []))
        checks["shiftDragStaysLocal"] = view.getSelection() == "https" && delegate.sent.isEmpty
        view.selectNone()
        view.mouseDown(with: event(.leftMouseDown, 1, []))
        view.mouseUp(with: event(.leftMouseUp, 1, .shift))
        checks["applicationGetsMatchingRelease"] = delegate.sent.count == 12
        view.feed(text: "\u{1b}[?1003l")
        for mode in [9, 1000, 1002, 1003] {
            view.feed(text: "\u{1b}[?\(mode)h")
            view.cursorUpdate(with: event(.mouseMoved, 5, []))
            checks["mousePointer.\(mode).arrow"] = NSCursor.current == NSCursor.arrow
            view.mouseMoved(with: event(.mouseMoved, 5, .command))
            checks["mousePointer.\(mode).link"] = NSCursor.current == NSCursor.pointingHand
            view.mouseMoved(with: event(.mouseMoved, 30, .command))
            checks["mousePointer.\(mode).offLink"] = NSCursor.current == NSCursor.arrow
            view.mouseMoved(with: event(.mouseMoved, 5, .command))
            view.mouseMoved(with: event(.mouseMoved, 5, []))
            checks["mousePointer.\(mode).release"] = NSCursor.current == NSCursor.arrow
            view.allowMouseReporting = false
            view.cursorUpdate(with: event(.mouseMoved, 5, []))
            checks["mousePointer.\(mode).disabled"] = NSCursor.current == NSCursor.iBeam
            view.allowMouseReporting = true
            view.feed(text: "\u{1b}[?\(mode)l")
            view.cursorUpdate(with: event(.mouseMoved, 5, []))
            checks["mousePointer.\(mode).shell"] = NSCursor.current == NSCursor.iBeam
        }
        view.mouseDown(with:event(.leftMouseDown,5,.command)); view.mouseUp(with:event(.leftMouseUp,5,.command))
        checks["commandClickOpensPlainURL"] = delegate.links == ["https://getmoth.dev"]
        delegate.links.removeAll()
        view.mouseDown(with:event(.leftMouseDown,5,[])); view.mouseUp(with:event(.leftMouseUp,5,[]))
        checks["ordinaryClickDoesNotOpenURL"] = delegate.links.isEmpty
        view.mouseDown(with:event(.leftMouseDown,5,.command)); view.mouseDragged(with:event(.leftMouseDragged,10,.command)); view.mouseUp(with:event(.leftMouseUp,10,.command))
        checks["commandDragDoesNotOpenURL"] = delegate.links.isEmpty
        view.mouseDown(with:event(.leftMouseDown,5,.command)); view.mouseUp(with:event(.leftMouseUp,10,.command))
        checks["releaseAwayFromPressDoesNotOpenURL"] = delegate.links.isEmpty
        view.feed(text:"\u{1b}[?1000h"); delegate.sent.removeAll()
        view.mouseDown(with:event(.leftMouseDown,5,.command)); view.mouseUp(with:event(.leftMouseUp,5,.command))
        checks["commandClickBypassesApplicationMouseReporting"] = delegate.links == ["https://getmoth.dev"] && delegate.sent.isEmpty
        view.getTerminal().resetFromHost(); delegate.links.removeAll()
        let target = "https://getmoth.dev/a;b?file=My%20Project"
        view.feed(text:"\u{1b}]8;;"+target+"\u{1b}\\Contact\u{1b}]8;;\u{1b}\\")
        view.mouseDown(with:event(.leftMouseDown,2,.command)); view.mouseUp(with:event(.leftMouseUp,2,.command))
        checks["commandClickUsesOSC8DestinationWithoutChangingEscapes"] = delegate.links == [target]
        view.getTerminal().resetFromHost(); delegate.links.removeAll()
        view.feed(text:"mailto:support@getmoth.dev")
        view.mouseDown(with:event(.leftMouseDown,10,.command)); view.mouseUp(with:event(.leftMouseUp,10,.command))
        checks["commandClickDispatchesMailURL"] = delegate.links == ["mailto:support@getmoth.dev"]
        view.getTerminal().resetFromHost(); view.feed(text:"https://getmoth.dev")
        view.mouseMoved(with:event(.mouseMoved,5,.command))
        checks["commandHoverUnderlinesEntireURL"] = view.hoveredLinkRanges.first.map { $0.startColumn == 0 && $0.endColumn == 19 } ?? false
        view.mouseMoved(with:event(.mouseMoved,5,[]))
        checks["releasingCommandRemovesLinkUnderline"] = view.hoveredLinkRanges.isEmpty
        view.getTerminal().resetFromHost(); delegate.links.removeAll()
        let wrappedURL = "https://cdn.discordapp.com/attachments/690251772102574089/1574230884528300103/IMG_0465.png?ex=6b04e442&is=6b0392c2&hm=994f20d30d39fdcbfcf0b50b61c9a8f7384fd98c61e3d79fc688d70c9389cea2&"
        let wrappedText = Array(("phlud> "+wrappedURL)),columns = view.getTerminal().cols
        let wrappedRows = stride(from:0,to:wrappedText.count,by:columns).map { String(wrappedText[$0..<min($0+columns,wrappedText.count)]) }
        view.feed(text:wrappedRows.joined(separator:"\r\n"))
        var hoverComplete = true
        for row in wrappedRows.indices {
            view.mouseMoved(with:event(.mouseMoved,row == 0 ? 10 : 2,.command,CGFloat(row)))
            hoverComplete = hoverComplete && (view.hoveredLinkRanges.first.map { $0.startRow == 0 && $0.startColumn == 7 && $0.endRow == wrappedRows.count-1 && $0.endColumn == wrappedRows.last!.count } ?? false)
            view.mouseDown(with:event(.leftMouseDown,row == 0 ? 10 : 2,.command,CGFloat(row)))
            view.mouseUp(with:event(.leftMouseUp,row == 0 ? 10 : 2,.command,CGFloat(row)))
        }
        checks["commandHoverUnderlinesRepaintedURLFromEveryRow"] = hoverComplete
        checks["commandClickOpensCompleteRepaintedURLFromEveryRow"] = delegate.links == Array(repeating:wrappedURL,count:wrappedRows.count)
        view.getTerminal().resetFromHost(); view.feed(text:"\u{1b}]8;;https://getmoth.dev\u{1b}\\Contact\u{1b}]8;;\u{1b}\\")
        view.mouseMoved(with:event(.mouseMoved,2,.command))
        checks["hyperlinkUnderlineCoversLabelNotDestination"] = view.hoveredLinkRanges.first.map { $0.startColumn == 0 && $0.endColumn == 7 } ?? false
        view.getTerminal().resetFromHost(); view.feed(text:"\u{1b}]8;;https://getmoth.dev\u{1b}\\🦋 link\u{1b}]8;;\u{1b}\\")
        view.mouseMoved(with:event(.mouseMoved,1,.command))
        checks["wideHyperlinkLabelUnderlinesBothCells"] = view.hoveredLinkRanges.first.map { $0.startColumn == 0 && $0.endColumn == 7 } ?? false
        checks["wideHyperlinkIsClickableOnContinuationCell"] = view.link(at:event(.mouseMoved,1,.command))?.link == "https://getmoth.dev"
        // Keep the standard menu and focus checks independent of foreground activation.
        app.newWindow(nil); let first = app.windows.last!
        first.content.layoutSubtreeIfNeeded()
        checks["newWindowImmediatelyTargetsTerminalForTyping"] = first.window?.firstResponder === first.workspace.active.terminal && first.window?.initialFirstResponder === first.workspace.active.terminal
        first.workspace.split(vertical:true,config:first.config); first.content.layoutSubtreeIfNeeded()
        let pane = first.workspace.active!,pid = pane.terminal.process.shellPid,sourceWorkspace = first.workspace
        pane.terminal.feed(text:"\r\nretained pane selection\r\n")
        if let match = pane.terminal.getTerminal().find("retained pane selection").matches.first { _ = pane.terminal.revealSearchMatch(match) }
        let menuEvent = NSEvent.mouseEvent(with:.rightMouseDown,location:pane.terminal.convert(NSPoint(x:5,y:5),to:nil),modifierFlags:[],timestamp:0,windowNumber:first.window!.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:0)!
        let menu = pane.terminal.menu(for:menuEvent)!
        checks["terminalHasStandardContextMenu"] = ["Copy","Paste","Select All","Move Pane to New Window","Close Pane"].allSatisfy { title in menu.items.contains { $0.title == title } }
        checks["contextCopyUsesExistingSelection"] = menu.items.first { $0.title == "Copy" }?.isEnabled == true && pane.terminal.getSelection() == "retained pane selection"
        let before = app.windows.count,outside = NSPoint(x:-20000,y:-20000)
        pane.dragHandle.finishDrag(at:outside,operation:[],wasCancelled:true)
        checks["cancelledPaneDragKeepsOriginalWindow"] = app.windows.count == before && sourceWorkspace.panes.contains { $0 === pane }
        pane.dragHandle.finishDrag(at:outside,operation:[],wasCancelled:false)
        let detached = app.windows.last!
        checks["paneDragTearsOffIntoNewWindow"] = app.windows.count == before+1 && detached.workspace.panes.count == 1 && detached.workspace.active === pane && sourceWorkspace.panes.count == 1
        checks["paneTearOffKeepsProcessAndSelection"] = pane.terminal.process.shellPid == pid && kill(pid,0) == 0 && pane.terminal.getSelection() == "retained pane selection"
        checks["paneTearOffFocusesTerminalImmediately"] = detached.window?.firstResponder === pane.terminal && detached.window?.initialFirstResponder === pane.terminal
        pane.terminal.getTerminal().resetFromHost(); pane.terminal.feed(text:"https://getmoth.dev/a%20b")
        let linkEvent = NSEvent.mouseEvent(with:.rightMouseDown,location:pane.terminal.convert(NSPoint(x:24,y:pane.terminal.bounds.height-5),to:nil),modifierFlags:[],timestamp:0,windowNumber:detached.window!.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:0)!
        let linkMenu = pane.terminal.menu(for:linkEvent)!
        checks["linkContextMenuOffersOpenAndCopy"] = ["Open Link","Copy Link"].allSatisfy { title in linkMenu.items.contains { $0.title == title } }
        if let index = linkMenu.items.firstIndex(where: { $0.title == "Copy Link" }) { linkMenu.performActionForItem(at:index) }
        checks["copyLinkPreservesDestinationEncoding"] = NSPasteboard.general.string(forType:.string) == "https://getmoth.dev/a%20b"
        detached.newTab(nil); let tab = detached.workspace,button = detached.tabBar.buttons.last!.button
        checks["tabHasContextMenu"] = button.menu(for:menuEvent)?.items.map(\.title) == ["Move Tab to New Window","Close Tab"]
        let tabWindowCount = app.windows.count
        button.finishDrag(at:outside,operation:[],wasCancelled:true)
        checks["cancelledTabDragDoesNotTearOff"] = app.windows.count == tabWindowCount
        button.finishDrag(at:outside,operation:.move,wasCancelled:false)
        checks["acceptedTabDropDoesNotAlsoTearOff"] = app.windows.count == tabWindowCount
        button.finishDrag(at:outside,operation:[],wasCancelled:false)
        checks["tabDragCompletionCreatesNewWindow"] = app.windows.count == tabWindowCount+1 && app.windows.last?.workspace === tab && detached.workspaces.count == 1
        window.close(); app.windows.forEach { $0.stop() }
        let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-link-results.json"
        do { try JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output)); print(checks) } catch { print(error); exit(2) }
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
}

private final class TabTransferChecks {
    let app: App
    var checks: [String:Bool] = [:]
    init(_ app: App) { self.app = app }
    func layout(_ controller: TerminalWindowController) {
        controller.window?.contentView?.superview?.layoutSubtreeIfNeeded()
        controller.content.layoutSubtreeIfNeeded(); controller.workspace.root.layoutSubtreeIfNeeded()
    }
    func run() {
        app.windows.forEach { $0.stop(); $0.window?.close() }
        var config = Configuration(); config.shell = "/bin/sh"; config.advanced.loginShell = false
        config.advanced.environment = ["PS1":"$ ","HISTFILE":"/dev/null","ENV":"/dev/null","BASH_ENV":"/dev/null"]
        config.closeConfirmation.enabled = false; config.closeOnExit = false; config.theme = "moth-dark"
        config.background.style = "solid"; config.window.frosted = false; config.window.opacity = 1
        app.config = config; app.newWindow(nil)
        let source = app.windows.last!
        source.window?.setContentSize(NSSize(width:1440,height:900)); layout(source)
        source.newTab(nil); layout(source)
        let moved = source.workspace
        moved.split(vertical:true,config:config); layout(source)
        moved.split(vertical:false,config:config); layout(source)
        let originalPanes = moved.panes,active = moved.active!
        let pids = originalPanes.map { $0.terminal.process.shellPid }
        app.newWindow(nil); let target = app.windows.last!
        target.window?.setContentSize(NSSize(width:760,height:580)); layout(target)
        DispatchQueue.main.asyncAfter(deadline:.now()+0.5) {
            let text = "selected e\u{301} 🦋 content across a soft wrapped logical line with several words"
            for pane in originalPanes {
                pane.terminal.feed(text:"\u{1b}c"+(0..<90).map { "history \($0) preserved\r\n" }.joined()+text+"\r\n")
                if let match = pane.terminal.getTerminal().find(text).matches.first { _ = pane.terminal.revealSearchMatch(match) }
            }
            self.checks["fixtureHasThreeLiveSplitSessions"] = originalPanes.count == 3 && pids.allSatisfy { $0 > 0 && kill($0,0) == 0 }
            self.checks["fixtureSelectsTextBeforeTransfer"] = originalPanes.allSatisfy { $0.terminal.getSelection() == text }
            moved.toggleMaximizePane()
            let pasteboard = NSPasteboard.withUniqueName(); pasteboard.setString(moved.id.uuidString,forType:.mothTab)
            self.checks["singleTabWindowAcceptsForeignTab"] = target.tabDropOperation(pasteboard) == .move
            self.checks["crossWindowTransferSucceeds"] = target.receiveTab(moved.id,at:0)
            self.layout(target)
            self.checks["movingTabPreservesMaximisedPane"] = moved.isPaneMaximized && moved.root.subviews.first === active
            self.checks["transferKeepsWorkspaceAndPaneIdentity"] = target.workspace === moved && moved.panes.elementsEqual(originalPanes,by: { $0 === $1 }) && moved.active === active
            self.checks["transferKeepsLiveProcessIDs"] = moved.panes.map { $0.terminal.process.shellPid } == pids && pids.allSatisfy { kill($0,0) == 0 }
            self.checks["transferPreservesSelectionThroughResize"] = originalPanes.allSatisfy { $0.terminal.getSelection() == text }
            self.checks["transferPreservesScrollback"] = originalPanes.allSatisfy { !$0.terminal.getTerminal().find("history 0 preserved").matches.isEmpty }
            self.checks["sourceKeepsOtherTabs"] = source.workspaces.count == 1 && self.app.windows.contains { $0 === source }
            self.checks["destinationOwnsReboundCallbacks"] = { active.title = "Transferred session"; moved.changed?(); return target.window?.title.contains("Transferred session") == true }()
            let oldCount = target.workspaces.count
            let detached = target.detachTab(moved.id,at:NSPoint(x:500,y:600))!
            self.layout(detached)
            self.checks["tearOffCreatesOnlyOneWindowWithSameSessions"] = detached.workspaces.count == 1 && detached.workspace === moved && target.workspaces.count == oldCount-1 && moved.panes.map { $0.terminal.process.shellPid } == pids
            self.checks["tearOffKeepsSelection"] = originalPanes.allSatisfy { $0.terminal.getSelection() == text }
            self.checks["tearingOffTabPreservesMaximisedPane"] = moved.isPaneMaximized && moved.root.subviews.first === active
            self.checks["tearOffKeepsNestedLayout"] = moved.orderedPanes.count == 3 && (try? moved.savedTab().root) != nil
            self.checks["moveLastTabClosesEmptySourceWithoutStoppingIt"] = target.receiveTab(moved.id) && !self.app.windows.contains { $0 === detached } && pids.allSatisfy { kill($0,0) == 0 }
            while source.workspaces.count < 12 { source.newTab(nil) }
            self.checks["fullWindowRejectsTransferWithoutRemovingSource"] = !source.receiveTab(moved.id) && target.workspaces.contains { $0 === moved } && source.workspaces.count == 12
            self.checks["unknownTabIsRejected"] = !target.receiveTab(UUID())
            self.checks["invalidInsertionDoesNotDetach"] = !target.receiveTab(source.workspace.id,at:99) && source.workspaces.count == 12
            // Repeated ownership changes must not recreate terminals or leave duplicate roots.
            for _ in 0..<4 { _ = target.detachTab(moved.id,at:NSPoint(x:500,y:600)); _ = target.receiveTab(moved.id,at:0) }
            self.layout(target)
            self.checks["repeatedTabMovesKeepMaximisedPane"] = moved.isPaneMaximized && moved.root.subviews.first === active
            self.checks["repeatedMovesKeepUniqueOwnershipAndPIDs"] = self.app.windows.flatMap(\.workspaces).filter { $0 === moved }.count == 1 && moved.root.superview === target.stage && moved.panes.map { $0.terminal.process.shellPid } == pids
            target.window?.setContentSize(NSSize(width:1440,height:960)); self.layout(target)
            let ordered = moved.orderedPanes
            self.checks["paneCentreDropSwapsExactSlots"] = self.app.movePane(ordered[0].id,to:ordered[1],zone:.centre) && moved.orderedPanes[0] === ordered[1] && moved.orderedPanes[1] === ordered[0]
            self.checks["paneSwapKeepsSelections"] = moved.panes.allSatisfy { $0.terminal.getSelection() == text }
            self.checks["paneRejectsDropOnItself"] = !self.app.movePane(ordered[0].id,to:ordered[0],zone:.centre)
            moved.active=ordered[0];moved.toggleMaximizePane()
            self.checks["invalidPaneDropDoesNotLeaveMaximisedMode"] = !self.app.movePane(ordered[0].id,to:ordered[0],zone:.centre) && moved.isPaneMaximized
            moved.restoreSplitLayout()
            let edgeTarget = moved.orderedPanes.last!
            self.checks["paneEdgeDropRearrangesWithoutNewSession"] = self.app.movePane(ordered[0].id,to:edgeTarget,zone:.top) && moved.panes.count == 3 && Set(moved.panes.map { $0.terminal.process.shellPid }) == Set(pids)
            source.selectTab(at:0); self.layout(source)
            let otherWorkspace = source.workspace,otherPane = otherWorkspace.active!
            moved.active=ordered[0];moved.toggleMaximizePane()
            self.checks["paneCanMoveBetweenWindows"] = self.app.movePane(ordered[0].id,to:otherPane,zone:.right) && otherWorkspace.panes.contains { $0 === ordered[0] } && moved.panes.count == 2
            self.checks["movingMaximisedPaneRestoresSourceLayout"] = !moved.isPaneMaximized && moved.orderedPanes.count==2
            self.checks["movedPaneRebindsFocusToNewWorkspace"] = { ordered[0].onFocus?(); return otherWorkspace.active === ordered[0] }()
            otherWorkspace.active=ordered[0];otherWorkspace.toggleMaximizePane()
            moved.active=moved.panes[0];moved.toggleMaximizePane()
            self.checks["paneCrossWindowSwapWorks"] = self.app.movePane(ordered[0].id,to:moved.panes[0],zone:.centre) && moved.panes.contains { $0 === ordered[0] } && otherWorkspace.panes.count == 2
            self.checks["swappingMaximisedPanesRestoresBothLayouts"] = !moved.isPaneMaximized && !otherWorkspace.isPaneMaximized
            self.checks["paneLayoutSerializesAfterMoves"] = (try? otherWorkspace.savedTab().root.validate()) != nil && (try? moved.savedTab().root.validate()) != nil
            self.checks["paneMovesKeepAllOriginalProcessesAlive"] = pids.allSatisfy { kill($0,0) == 0 } && Set(self.app.windows.flatMap(\.workspaces).flatMap(\.panes).map { ObjectIdentifier($0) }).count == self.app.windows.flatMap(\.workspaces).flatMap(\.panes).count
            active.terminal.sendUserText("printf '\\nLIVE_AFTER_MOVE_%s\\n' $$\n")
            self.wait { !active.terminal.getTerminal().find("LIVE_AFTER_MOVE_\(active.terminal.process.shellPid)").matches.isEmpty } completion: { ready in
                self.checks["movedPTYStillAcceptsInputAndProducesOutput"] = ready
                self.app.config.closeOnExit = true
                active.terminal.sendUserText("exit 0\n")
                self.wait { self.app.owner(ofPane:active.id) == nil } completion: { removed in
                    self.checks["exitAfterMovesRemovesPaneFromCurrentOwner"] = removed
                    self.checks["exitAfterMovesLeavesOtherOriginalProcessesRunning"] = pids.filter { $0 != active.terminal.process.shellPid }.allSatisfy { kill($0,0) == 0 }
                    self.finish()
                }
            }
        }
    }
    func wait(_ predicate: @escaping ()->Bool,completion: @escaping (Bool)->Void) {
        let deadline = ProcessInfo.processInfo.systemUptime+5
        func poll() { if predicate() { completion(true) } else if ProcessInfo.processInfo.systemUptime > deadline { completion(false) } else { DispatchQueue.main.asyncAfter(deadline:.now()+0.05,execute:poll) } }
        poll()
    }
    func finish() {
        let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-transfer-results.json"
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output))
        print(checks); app.windows.forEach { $0.stop() }; exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
}

private final class TextBlinkChecks {
    let app: App
    let view = TerminalView(frame:NSRect(x:0,y:0,width:900,height:420))
    var window: NSWindow!
    var checks: [String:Bool] = [:]
    init(_ app: App) { self.app = app }
    var rowHeight: CGFloat { view.getOptimalFrameSize().height/CGFloat(view.getTerminal().rows) }
    func bitmap(_ row: Int? = nil) -> NSBitmapImageRep {
        let rect = row.map { NSRect(x:0,y:view.bounds.height-CGFloat($0+1)*rowHeight,width:200,height:rowHeight) } ?? view.bounds
        let bitmap = view.bitmapImageRepForCachingDisplay(in:rect)!
        view.cacheDisplay(in:rect,to:bitmap); return bitmap
    }
    func rows() -> [Data] { (0..<10).map { bitmap($0).representation(using:.png,properties:[:])! } }
    func wait(_ predicate: @escaping ()->Bool,_ completion: @escaping (Bool)->Void) {
        let deadline = ProcessInfo.processInfo.systemUptime+3
        func poll() { if predicate() { completion(true) } else if ProcessInfo.processInfo.systemUptime > deadline { completion(false) } else { DispatchQueue.main.asyncAfter(deadline:.now()+0.02,execute:poll) } }; poll()
    }
    func run() {
        window = NSWindow(contentRect:view.frame,styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false; window.contentView = view; window.orderFront(nil)
        view.nativeForegroundColor = .white; view.nativeBackgroundColor = .clear
        view.feed(text:"\u{1b}[?25lMMMMMMMM\r\n\u{1b}[5mMMMMMMMM\u{1b}[0m\r\n\u{1b}[1;5mMMMMMMMM\u{1b}[0m\r\n\u{1b}[4;5mMMMMMMMM\u{1b}[0m\r\n\u{1b}[7;5mMMMMMMMM\u{1b}[0m\r\n\u{1b}[1;4;7;5mMMMMMMMM\u{1b}[0m\r\n\u{1b}[6mMMMMMMMM\u{1b}[0m\r\n\u{1b}[48;2;180;40;60;5mMMMMMMMM\u{1b}[0m\r\n\u{1b}[5m█─█─█─█─\u{1b}[0m\r\n\u{1b}[5;25mMMMMMMMM\u{1b}[0m")
        let on = rows()
        let folder = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-blink.json").deletingLastPathComponent()
        try? bitmap().representation(using:.png,properties:[:])?.write(to:folder.appendingPathComponent("blink-visible.png"))
        checks["visibleBlinkStartsTimerWithoutKeyboardFocus"] = view.textBlinkTimerRunning
        wait({ !self.view.textBlinkVisible }) { changed in
            self.checks["textBlinkTimerReachesHiddenPhase"] = changed
            let off = self.rows()
            self.checks["normalTextDoesNotBlink"] = on[0] == off[0]
            self.checks["SGR5TextBlinks"] = on[1] != off[1]
            self.checks["boldBlinkWorks"] = on[2] != off[2]
            self.checks["underlineBlinksWithText"] = on[3] != off[3]
            self.checks["inverseBlinkWorks"] = on[4] != off[4]
            self.checks["boldInverseUnderlineBlinkWorks"] = on[5] != off[5]
            self.checks["SGR6AlsoBlinks"] = on[6] != off[6]
            self.checks["truecolorBackgroundTextBlinks"] = on[7] != off[7]
            self.checks["customBlockAndBoxGlyphsBlink"] = on[8] != off[8]
            self.checks["SGR25DisablesBlink"] = on[9] == off[9]
            let inverse = self.bitmap(4).colorAt(x:0,y:0)?.usingColorSpace(.deviceRGB)
            self.checks["inverseBackgroundRemainsOpaqueWhenTextIsHidden"] = (inverse?.redComponent ?? 0) > 0.9 && (inverse?.alphaComponent ?? 0) > 0.9
            let color = self.bitmap(7).colorAt(x:0,y:0)?.usingColorSpace(.deviceRGB)
            self.checks["truecolorBackgroundRemainsWhenTextIsHidden"] = (color?.redComponent ?? 0) > 0.6 && (color?.greenComponent ?? 1) < 0.3
            try? self.bitmap().representation(using:.png,properties:[:])?.write(to:folder.appendingPathComponent("blink-hidden.png"))
            self.wait({ self.view.textBlinkVisible }) { returned in
                self.checks["textBlinkReturnsToVisiblePhase"] = returned && self.rows()[1] == on[1]
                self.view.feed(text:"\u{1b}cstatic text\u{1b}[?25l"); _ = self.bitmap()
                self.checks["noBlinkTimerForStaticTerminal"] = !self.view.textBlinkTimerRunning
                self.window.close(); self.app.windows.forEach { $0.stop() }
                let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-blink.json"
                try! JSONSerialization.data(withJSONObject:self.checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output))
                print(self.checks); exit(self.checks.values.allSatisfy { $0 } ? 0 : 1)
            }
        }
    }
}

private enum BackgroundPictureChecks {
    static func run(_ app: App) {
        var checks: [String:Bool] = [:]
        let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-pictures.json")
        do {
            let imageURL = output.deletingLastPathComponent().appendingPathComponent("background fixture.png")
            let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:120,pixelsHigh:60,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
            let pixels = bitmap.bitmapData!
            for y in 0..<60 { for x in 0..<120 {
                let index = y*bitmap.bytesPerRow+x*4
                pixels[index] = x < 60 ? 255 : 0; pixels[index+1] = 0
                pixels[index+2] = x < 60 ? 0 : 255; pixels[index+3] = 255
            } }
            try bitmap.representation(using:.png,properties:[:])!.write(to:imageURL)
            var config = Configuration(); config.background.style = "image"; config.background.imagePath = imageURL.path; config.background.imageScale = "fit"; config.background.imageOpacity = 0.42
            try config.validate()
            let file = output.deletingLastPathComponent().appendingPathComponent("picture.toml"); try Configuration.save(config,to:file)
            let read = try Configuration.load(from:file)
            checks["imageSettingsRoundTripTOML"] = read.background.style == "image" && read.background.imagePath == imageURL.path && read.background.imageScale == "fit" && read.background.imageOpacity == 0.42
            let profile = TerminalProfile(name:"Picture fixture",configuration:config)
            let decoded = try JSONDecoder().decode(TerminalProfile.self,from:JSONEncoder().encode(profile)).applying(to:Configuration())
            checks["profilesKeepTheirOwnBackgroundPicture"] = decoded.background.imagePath == imageURL.path && decoded.background.imageOpacity == 0.42
            let image = FlowBackgroundView.loadBackgroundImage(imageURL.path)
            checks["nativeImageDecoderLoadsPicture"] = image?.width == 120 && image?.height == 60
            checks["sameUnchangedImageUsesDecodeCache"] = image === FlowBackgroundView.loadBackgroundImage(imageURL.path)
            let background = FlowBackgroundView(frame:NSRect(x:0,y:0,width:500,height:500)); background.apply(config); background.layoutSubtreeIfNeeded()
            checks["fitSizingUsesAspectFit"] = background.pictureLayer.contents != nil && background.pictureLayer.contentsGravity == .resizeAspect && background.pictureLayer.opacity == Float(0.42)
            config.background.imageScale = "fill"; background.apply(config)
            checks["fillSizingUsesAspectFill"] = background.pictureLayer.contentsGravity == .resizeAspectFill
            config.window.opacity = 0.6; background.apply(config)
            checks["pictureRespectsWindowOpacity"] = abs(background.backgroundOpacity-0.6) < 0.001
            let pane = Pane(config:config,start:false)
            checks["terminalLetsPictureShowBehindText"] = pane.terminal.nativeBackgroundColor.alphaComponent == 0
            app.config = config
            let panel = AppearancePanel(application:app); panel.refresh()
            checks["settingsExposePictureAndSizingAndStrength"] = panel.fields["background.imagePath"] is NSButton && panel.fields["background.imageScale"] is NSPopUpButton && panel.fields["background.imageOpacity"] != nil && !panel.imageControls.isHidden && panel.animatedControls.isHidden && panel.plainBackgroundControls.isHidden
            let remove = panel.fields["background.removeImage"] as! NSButton; remove.performClick(nil)
            checks["removePictureRestoresPlainBackground"] = app.config.background.style == "solid" && app.config.background.imagePath.isEmpty
            config.background.imagePath = imageURL.path+".missing"; background.apply(config)
            checks["missingFileFallsBackWithoutRejectingConfiguration"] = (try? config.validate()) != nil && background.pictureLayer.contents == nil
            let invalid = output.deletingLastPathComponent().appendingPathComponent("not-an-image.png"); try Data("not an image".utf8).write(to:invalid)
            checks["invalidImageIsRejectedByDecoder"] = FlowBackgroundView.loadBackgroundImage(invalid.path) == nil
            var bad = config; bad.background.imageScale = "stretch"
            checks["invalidSizingRejected"] = (try? bad.validate()) == nil
            bad = config; bad.background.imageOpacity = 2
            checks["invalidImageStrengthRejected"] = (try? bad.validate()) == nil
            panel.close()
        } catch { print(error); checks["pictureFixtureCompleted"] = false }
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        print(checks); app.windows.forEach { $0.stop() }; exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
}

private enum FullFontFamilyChecks {
    private static func bundledFace(_ font: NSFont) -> Bool {
        guard let file = CTFontCopyAttribute(font,kCTFontURLAttribute) as? URL,
              let expected = Bundle.main.url(forResource:font.fontName,withExtension:"ttf",subdirectory:"Fonts")
        else { return false }
        return file.resolvingSymlinksInPath() == expected.resolvingSymlinksInPath()
            && CTFontCopyName(font,kCTFontVersionNameKey) as String? == "Version 1.030"
    }

    private static func variableFace(_ app: App, checks: inout [String:Bool]) throws {
        var config = Configuration()
        config.fontName = "WumpusMonoProVF"
        config.typography.features = ["ss01":1]
        let base = FontTypography.font(config)
        checks["variableFontFromBundle"] = bundledFace(base)
        let axes = FontTypography.axes(base)
        checks["weightAxis"] = axes.contains { $0.tag == "wght" && $0.range == 100...700 && $0.defaultValue == 400 }
        checks["italicAxis"] = axes.contains { $0.tag == "ital" && $0.range == 0...1 }
        guard !axes.isEmpty else { return }
        let key = config.fontName + "/wght"
        var metrics = config
        var mapped = config
        mapped.typography.faintColour = "opacity"
        mapped.typography.brightenBold = false
        mapped.typography.unicodeFonts = "U+0041=Menlo-Regular, U+2190-21FF=Menlo-Regular"
        try mapped.validate()
        let ranged = Pane(config:mapped,start:false)
        ranged.terminal.getTerminal().resize(cols:20,rows:5)
        checks["intensityPolicy"] = ranged.terminal.faintColour == "opacity" && !ranged.terminal.brightenBold
        ranged.terminal.feed(text:"BAB")
        let glyphs = try ranged.terminal.artwork(selectionOnly:false).rows[0].glyphs
        checks["rangeOverride"] = glyphs.count >= 3 && glyphs[1].font.fontName == "Menlo-Regular" && glyphs[0].font.fontName == glyphs[2].font.fontName && glyphs[0].font.fontName != "Menlo-Regular"
        mapped.typography.unicodeFonts += ", U+0040-005A=Menlo-Regular"
        checks["rejectOverlaps"] = (try? mapped.validate()) == nil
        mapped.typography.unicodeFonts = "D800=Menlo-Regular"
        checks["rejectSurrogates"] = (try? mapped.validate()) == nil
        metrics.typography.fallbackFonts = ["Menlo-Regular"]
        metrics.typography.pixelAligned = true
        metrics.typography.opticalSizing = true
        metrics.typography.horizontalPadding = 1.5
        metrics.typography.verticalPadding = 3
        metrics.typography.baselineShift = 2
        metrics.typography.underlineWeight = 2
        metrics.typography.strikeWeight = 3
        metrics.typography.curlCycles = 2
        try metrics.validate()
        let encoded = try JSONEncoder().encode(TypePreset(metrics))
        checks["metricsPreset"] = try JSONDecoder().decode(TypePreset.self,from:encoded).applying(to:config).typography == metrics.typography
        let cascade = FontTypography.font(metrics).fontDescriptor.object(forKey:.cascadeList) as? [NSFontDescriptor]
        checks["fallbackOrder"] = cascade?.first?.postscriptName == "Menlo-Regular" && cascade?.last?.postscriptName == "MothNerdSymbolsMono-Regular"
        let specimen = Pane(config:metrics,start:false)
        let probe = specimen.terminal
        probe.getTerminal().resize(cols:32,rows:6)
        probe.feed(text:"\u{1b}[4;9mMetrics\u{1b}[0m")
        let artwork = try probe.artwork(selectionOnly:false)
        let defaults = ScreenPlayback(font:FontTypography.font(config))
        checks["cellPadding"] = abs(artwork.size.width/32-defaults.cellSize.width-3) < 0.01 && artwork.size.height/6 == defaults.cellSize.height+6
        checks["decorationWeights"] = Set(artwork.rows.first!.decorations.map { $0.0.height }) == Set([2,3])
        metrics.typography.curlCycles = 0
        checks["metricsLimit"] = (try? metrics.validate()) == nil
        let mixed = try TOMLDecoder().decode(Configuration.Typography.self,
            from:"[variations]\n\"\(key)\" = 550\n\"\(config.fontName)/ital\" = 0.25\n")
        checks["integerAndFractionalAxes"] = mixed.variations == [key:550,config.fontName+"/ital":0.25]
        let view = ShellView(frame:NSRect(x:0,y:0,width:640,height:130))
        view.font = base
        view.feed(text:String(repeating:"Moth 界e\u{301} 012345\r\n",count:25))
        let model = view.getTerminal()
        let state = (model.cols,model.rows,model.buffer.x,model.buffer.y,model.exportPlainText())
        func pixels() -> Data {
            let bitmap = SelfTest.makeBitmap(for:view)
            SelfTest.draw(view,into:bitmap)
            return Data(bytes:bitmap.bitmapData!,count:bitmap.bytesPerRow * bitmap.pixelsHigh)
        }
        let original = pixels()
        config.typography.variations[key] = 556
        let changed = try FontTypography.resolvedFont(config)
        checks["weightResolved"] = FontTypography.axes(changed).contains { $0.tag == "wght" && $0.current == 556 }
        checks["sameCoordinatesReuseInstance"] = try FontTypography.resolvedFont(config) === changed
        view.font = changed
        checks["gridAndHistoryUnchanged"] = state == (model.cols,model.rows,model.buffer.x,model.buffer.y,model.exportPlainText())
        checks["weightChangesPixels"] = original != pixels()
        let sample = SelfTest.makeBitmap(for:view)
        SelfTest.draw(view,into:sample)
        let folder = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!).deletingLastPathComponent()
        try sample.representation(using:.png,properties:[:])?.write(to:folder.appendingPathComponent("variable-font.png"))
        let profile = TerminalProfile(name:"Variable",configuration:config)
        checks["profilePreservesCoordinates"] = profile.applying(to:Configuration()).typography == config.typography
        var invalid = config
        invalid.typography.variations[key] = 701
        checks["rejectOutOfRange"] = (try? invalid.validate()) == nil
        invalid.typography.variations[key] = .nan
        checks["rejectNonFinite"] = (try? invalid.validate()) == nil
        invalid.typography.variations = [config.fontName+"/slnt":-12]
        checks["rejectUnknownAxis"] = (try? invalid.validate()) == nil
        app.config = config
        let panel = AppearancePanel(application:app)
        app.appearancePanel = panel
        panel.tabs.selectTabViewItem(withIdentifier:"Font")
        panel.refresh()
        guard let slider = panel.fields["axis.wght"] as? NSSlider,
              let field = panel.fields["axis.value.ital"] as? NSTextField,
              let reset = panel.fields["axis.reset.wght"] as? NSButton,
              let resetAll = panel.fields["axis.resetAll"] as? NSButton else {
            checks["axisControls"] = false
            return
        }
        if let picker = panel.fields["axis.instance"] as? NSPopUpButton {
            picker.selectItem(withTitle:"Bold Italic")
            _ = picker.sendAction(picker.action,to:picker.target)
            checks["namedInstanceSetsBothAxes"] = picker.numberOfItems == 15
                && app.config.typography.variations == [key:700, config.fontName+"/ital":1]
        } else { checks["namedInstanceSetsBothAxes"] = false }
        slider.doubleValue = 625
        _ = slider.sendAction(slider.action,to:slider.target)
        field.doubleValue = 0.5
        _ = field.sendAction(field.action,to:field.target)
        let saved = try Configuration.load()
        checks["persistAxes"] = saved.typography.variations == [key:625, config.fontName+"/ital":0.5]
        let preview = panel.livePreview.terminalPane.terminal.font
        checks["previewUsesCoordinates"] = FontTypography.axes(preview).contains { $0.tag == "wght" && $0.current == 625 }
        reset.performClick(nil)
        checks["resetOneAxis"] = try Configuration.load().typography.variations == [config.fontName+"/ital":0.5]
        resetAll.performClick(nil)
        checks["resetAllAxes"] = try Configuration.load().typography.variations.isEmpty
        if let target = panel.fields["axis.style"] as? NSPopUpButton {
            target.selectItem(withTitle:"Bold")
            _ = target.sendAction(target.action,to:target.target)
            if let weight = panel.fields["axis.wght"] as? NSSlider {
                weight.doubleValue = 612
                _ = weight.sendAction(weight.action,to:weight.target)
                let savedStyle = try Configuration.load()
                checks["stylePicker"] = savedStyle.typography.variations == [config.fontName+"/bold/wght":612]
                let face = panel.livePreview.terminalPane.terminal.fontVariants["bold"]!
                checks["styledPreview"] = FontTypography.axes(face).contains { $0.tag == "wght" && $0.current == 612 }
            } else { checks["stylePicker"] = false }
        } else { checks["stylePicker"] = false }
        let before = app.config.typography
        panel.compareFeature("ss01") { alert in
            guard let stack = alert.accessoryView as? NSStackView,let input = stack.arrangedSubviews.first as? NSTextField else {
                checks["comparisonPanes"] = false
                return
            }
            let views = stack.arrangedSubviews.compactMap { $0 as? Pane }
            input.stringValue = "Trial 01"
            NotificationCenter.default.post(name:NSControl.textDidChangeNotification,object:input)
            checks["comparisonPanes"] = views.count == 2 && views.allSatisfy { $0.terminal.readOnly && $0.terminal.getTerminal().exportPlainText().contains("Trial 01") }
            checks["comparisonLeavesSettings"] = before == app.config.typography
        }
        try SelfTest.styleCoordinates(config,checks:&checks)
        panel.close()
    }

    static func run(_ app: App) {
        var checks: [String:Bool] = [:]
        checks["staticFaceHasNoAxes"] = FontTypography.axes(FontTypography.font(Configuration())).isEmpty
        do { try variableFace(app,checks:&checks) }
        catch { print(error); checks["variableFont"] = false }
        let styles = ["Thin","ThinItalic","UltraLight","UltraLightItalic","Light","LightItalic","Regular","Italic","Medium","MediumItalic","SemiBold","SemiBoldItalic","Bold","BoldItalic"]
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1100,height:40),styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false; window.orderFront(nil)
        let canvas = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:1100,pixelsHigh:styles.count*40,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        let context = NSGraphicsContext(bitmapImageRep:canvas)!
        for (index,style) in styles.enumerated() {
            var config = Configuration(); config.fontName = "WumpusMonoPro-"+style; config.fontSize = 18; config.typography.features = ["ss01":1]; config.typography.ligatures = true
            let terminal = ShellView(frame:NSRect(x:0,y:0,width:1100,height:40)); terminal.font = FontTypography.font(config)
            terminal.nativeBackgroundColor = NSColor.hex("11151C"); terminal.nativeForegroundColor = NSColor.hex("E1E5EE"); window.contentView = terminal
            terminal.feed(text:style.padding(toLength:19,withPad:" ",startingAt:0)+"AaBb gjpqy 012345  == != ->  \u{f07b} \u{f120} \u{e0b0} \u{f0001}\u{1b}[?25l")
            let italic = style.hasSuffix("Italic") || style == "Italic"
            var weight = style.replacingOccurrences(of:"Italic",with:""); if weight.isEmpty { weight = "Regular" }
            let italicFace = weight == "Regular" ? "Italic" : weight+"Italic"
            let fonts = terminal.fontVariants
            checks[style+"UsesRealSelectedFace"] = fonts["regular"]?.fontName == config.fontName
            checks[style+"UsesExactItalicFace"] = fonts["italic"]?.fontName == "WumpusMonoPro-"+italicFace
            checks[style+"UsesRealBoldFace"] = fonts["bold"]?.fontName == "WumpusMonoPro-"+(italic ? "BoldItalic" : "Bold") && fonts["boldItalic"]?.fontName == "WumpusMonoPro-BoldItalic"
            let baseFeatures = terminal.font.fontDescriptor.object(forKey:.featureSettings) as? NSArray
            checks[style+"KeepsOpenTypeFeaturesInVariants"] = fonts.values.allSatisfy { ($0.fontDescriptor.object(forKey:.featureSettings) as? NSArray)?.isEqual(to:baseFeatures as? [Any] ?? []) == true }
            checks[style+"GetsNerdGlyphsInAllVariants"] = fonts.values.allSatisfy { font in
                ["\u{f07b}","\u{f120}","\u{e0b0}","\u{f0001}"].allSatisfy { text in
                    let fallback = CTFontCreateForString(font,text as CFString,CFRange(location:0,length:text.utf16.count))
                    return CTFontCopyPostScriptName(fallback) as String == "MothNerdSymbolsMono-Regular"
                }
            }
            let fontURL = CTFontCopyAttribute(terminal.font,kCTFontURLAttribute) as? URL
            checks[style+"LoadsBundledLicensedTextFace"] = bundledFace(terminal.font)
            if style == "Regular" { print("Font origin:",String(describing:fontURL),"bundle:",Bundle.main.bundleURL) }
            let bitmap = terminal.bitmapImageRepForCachingDisplay(in:terminal.bounds)!
            terminal.cacheDisplay(in:terminal.bounds,to:bitmap)
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
            NSImage(cgImage:bitmap.cgImage!,size:terminal.bounds.size).draw(in:NSRect(x:0,y:(styles.count-index-1)*40,width:1100,height:40))
            NSGraphicsContext.restoreGraphicsState()
        }
        let unicodeFont = FontTypography.font(Configuration())
        checks["ordinaryUnicodeKeepsSystemFallback"] = ["界","🦋"].allSatisfy { text in
            let font = CTFontCreateForString(unicodeFont,text as CFString,CFRange(location:0,length:text.utf16.count))
            return !(CTFontCopyPostScriptName(font) as String).contains("LastResort") && CTFontCopyPostScriptName(font) as String != "MothNerdSymbolsMono-Regular"
        }
        checks["nativeFontPickerHasAllFourteenFaces"] = NSFontManager.shared.availableMembers(ofFontFamily:"Wumpus Mono Pro")?.count == 14
        checks["legacyDefaultPreferenceMigrates"] = (try? JSONDecoder().decode(Configuration.self,from:Data("{\"fontName\":\"WumpusMonoNFM\"}".utf8)))?.fontName == Configuration.defaultFontName
        var profile = TerminalProfile(name:"Legacy font",configuration:Configuration()); profile.fontName = "WumpusMonoNFM"
        checks["legacyProfilePreferenceMigrates"] = (try? JSONDecoder().decode(TerminalProfile.self,from:JSONEncoder().encode(profile)))?.fontName == Configuration.defaultFontName
        checks["originalMergedFontIsNotBundled"] = Bundle.main.url(forResource:"WumpusMonoNerdFontMono-Regular",withExtension:"ttf",subdirectory:"Fonts") == nil
        let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-fonts.json")
        try! canvas.representation(using:.png,properties:[:])!.write(to:output.deletingLastPathComponent().appendingPathComponent("font-family.png"))
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        window.close(); print(checks); app.windows.forEach { $0.stop() }; exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
}

private final class VTCompatibilityChecks: TerminalViewDelegate {
    var sent: [UInt8] = []
    func sizeChanged(source: TerminalView,newCols: Int,newRows: Int) {}
    func setTerminalTitle(source: TerminalView,title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView,directory: String?) {}
    func send(source: TerminalView,data: ArraySlice<UInt8>) { sent.append(contentsOf:data) }
    func scrolled(source: TerminalView,position: Double) {}
    func rangeChanged(source: TerminalView,startY: Int,endY: Int) {}
    func clipboardCopy(source: TerminalView,content: Data) {}
    func requestOpenLink(source: TerminalView,link: String,params: [String:String]) {}
    static func run(_ app: App) {
        var checks: [String:Bool] = [:]
        let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-vt.json")
        let view = TerminalView(frame:NSRect(x:0,y:0,width:900,height:360)), recorder = VTCompatibilityChecks()
        let window = NSWindow(contentRect:view.frame,styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.contentView=view;view.terminalDelegate=recorder;window.makeKeyAndOrderFront(nil)
        view.font=FontTypography.font(Configuration());view.nativeBackgroundColor = .black;view.nativeForegroundColor = .white
        view.resize(cols:80,rows:12)
        view.feed(text:"\u{1b}[?25lMMMM\r\n\u{1b}#6MMMM\r\n\u{1b}#3MMMM\r\n\u{1b}#4MMMM\r\n\u{1b}#5normal")
        let height=view.getOptimalFrameSize().height/CGFloat(view.getTerminal().rows)
        func row(_ index: Int)->NSBitmapImageRep {
            let rect=NSRect(x:0,y:view.bounds.height-CGFloat(index+1)*height,width:200,height:height)
            let image=view.bitmapImageRepForCachingDisplay(in:rect)!;view.cacheDisplay(in:rect,to:image);return image
        }
        func ink(_ image: NSBitmapImageRep)->(width:Int,count:Int) {
            var xs:[Int]=[],count=0
            for y in 0..<image.pixelsHigh { for x in 0..<image.pixelsWide {
                if let c=image.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB),c.redComponent>0.65,c.greenComponent>0.65,c.blueComponent>0.65 { xs.append(x);count+=1 }
            } }
            return ((xs.max() ?? 0)-(xs.min() ?? 0)+1,count)
        }
        let single=ink(row(0)),wide=ink(row(1)),top=row(2),bottom=row(3)
        checks["doubleWidthActuallyRendersAtTwiceWidth"] = wide.width>single.width*18/10 && wide.width<single.width*23/10
        checks["doubleHeightTopAndBottomRenderDistinctHalves"] = ink(top).count>0 && ink(bottom).count>0 && top.representation(using:.png,properties:[:]) != bottom.representation(using:.png,properties:[:])
        let before=wide.width;view.getTerminal().allowDoubleSizeLines=false
        checks["disableRestoresNormalRenderedWidth"] = ink(row(1)).width*18/10<before
        view.getTerminal().allowDoubleSizeLines=true
        view.feed(text:"\u{1b}[2;1H\u{1b}#6ABCDEFGHIJ\u{1b}[?25h")
        view.feed(text:"\u{1b}[2;3H")
        RunLoop.current.run(until:Date().addingTimeInterval(0.1));view.displayIfNeeded()
        let cellWidth=view.caretFrame.width/2
        checks["doubleWidthCursorUsesTwoCells"] = abs(view.caretFrame.minX-cellWidth*4)<1 && view.caretFrame.width>cellWidth*1.9
        view.feed(text:"\u{1b}[?25l")
        func mouse(_ type:NSEvent.EventType,_ column:CGFloat)->NSEvent {
            let point=view.convert(NSPoint(x:cellWidth*column,y:view.bounds.height-height*1.5),to:nil)
            return NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:0)!
        }
        view.mouseDown(with:mouse(.leftMouseDown,2.1));view.mouseDragged(with:mouse(.leftMouseDragged,8.1));view.mouseUp(with:mouse(.leftMouseUp,8.1))
        print("VT selection:",String(reflecting:view.getSelection()))
        checks["selectionUsesDoubleWidthCellCoordinates"] = view.getSelection()=="BCD"
        view.selectNone()
        recorder.sent=[];view.doCommand(by:#selector(NSResponder.deleteBackward(_:)))
        checks["defaultBackarrowSendsDelete"] = recorder.sent == [127]
        view.feed(text:"\u{1b}[?67h");recorder.sent=[];view.doCommand(by:#selector(NSResponder.deleteBackward(_:)))
        checks["DECBKMSetSendsBackspace"] = recorder.sent == [8]
        view.feed(text:"\u{1b}[?67l");recorder.sent=[];view.doCommand(by:#selector(NSResponder.deleteBackward(_:)))
        checks["DECBKMResetSendsDelete"] = recorder.sent == [127]
        view.feed(text:"\u{1b}[2J\u{1b}[H\u{1b}#5MMMM\u{1b}[?25l")
        let normalBefore=row(0).representation(using:.png,properties:[:])
        view.feed(text:"\u{1b}[?5h")
        let reversed=row(0).representation(using:.png,properties:[:])
        checks["reverseVideoRepaintsExistingText"] = reversed != normalBefore
        view.feed(text:"\u{1b}[?5l")
        checks["reverseVideoRestoresExistingText"] = row(0).representation(using:.png,properties:[:]) == normalBefore
        do {
            let configURL=output.deletingLastPathComponent().appendingPathComponent("vt-config.toml")
            var config=Configuration();config.advanced.allowDoubleSizeLines=false
            try Configuration.save(config,to:configURL)
            checks["compatibilityPreferencePersistsInTOML"] = try !Configuration.load(from:configURL).advanced.allowDoubleSizeLines
            checks["oldConfigurationsDefaultToEnabled"] = try JSONDecoder().decode(Configuration.Advanced.self,from:Data("{}".utf8)).allowDoubleSizeLines
            try Data(Configuration.document(config).utf8).write(to:output.deletingLastPathComponent().appendingPathComponent("config.example.toml"))
            let panel=AppearancePanel(application:app)
            checks["settingsExposeCompatibilityToggle"] = panel.fields["advanced.allowDoubleSizeLines"] is NSButton
            if let box=panel.fields["advanced.allowDoubleSizeLines"] as? NSButton {
                app.config.advanced.allowDoubleSizeLines=true;app.applyAppearance();panel.refresh();box.performClick(nil)
                checks["settingsToggleUpdatesLiveWindows"] = app.windows.flatMap(\.workspaces).flatMap(\.panes).allSatisfy { !$0.terminal.getTerminal().allowDoubleSizeLines }
                checks["settingsToggleSavesPreference"] = try !Configuration.load().advanced.allowDoubleSizeLines
            }
            panel.close()
        } catch { print(error);checks["configurationChecksCompleted"] = false }
        let full=view.bitmapImageRepForCachingDisplay(in:view.bounds)!;view.cacheDisplay(in:view.bounds,to:full)
        try? full.representation(using:.png,properties:[:])?.write(to:output.deletingLastPathComponent().appendingPathComponent("vt-line-sizes.png"))
        print("VT pixel widths:",single.width,wide.width,"selection",view.getSelection() ?? "")
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        print(checks);window.close();app.windows.forEach { $0.stop() };exit(checks.values.allSatisfy { $0 } ? 0:1)
    }
}

private final class UpdateInstallerFixture: MothUpdateInstalling {
    var onStateChange: (()->Void)?
    var status = "Fixture update is ready"
    var canCheckForUpdates = true
    var automaticUpdatesEnabled = false
    var checks: [Bool] = []
    func check(manual: Bool) { checks.append(manual); onStateChange?() }
}

private enum UpdateAndPromptChecks {
    static func run(_ app: App) {
        var checks: [String:Bool] = [:]
        let key = Data((1...32).map(UInt8.init)).base64EncodedString()
        let secureInfo: [String:Any] = ["SUFeedURL":"https://getmoth.dev/updates/appcast.xml","SUPublicEDKey":key,"SUVerifyUpdateBeforeExtraction":true,"SURequireSignedFeed":true,"SUAllowsPackageUpdates":false]
        checks["signedUpdaterConfigurationIsAccepted"] = SparkleUpdateInstaller.validConfiguration(secureInfo)
        checks["builtUpdaterConfigurationIsAccepted"] = SparkleUpdateInstaller.validConfiguration(Bundle.main.infoDictionary ?? [:])
        checks["packageUpdatesMustBeExplicitlyDisabled"] = !SparkleUpdateInstaller.validConfiguration(secureInfo.filter { $0.key != "SUAllowsPackageUpdates" })
        checks["unsafeUpdaterConfigurationsAreRejected"] = [
            ["SUFeedURL":"http://getmoth.dev/updates/appcast.xml"],
            ["SUFeedURL":"https://elsewhere.example/appcast.xml"],
            ["SUPublicEDKey":""],["SUPublicEDKey":Data(repeating:0,count:32).base64EncodedString()],
            ["SUVerifyUpdateBeforeExtraction":false],["SURequireSignedFeed":false],["SUAllowsPackageUpdates":true]
        ].allSatisfy { changes in var info = secureInfo; info.merge(changes) { _,new in new }; return !SparkleUpdateInstaller.validConfiguration(info) }
        checks["automaticInstallationDefaultsOff"] = Bundle.main.object(forInfoDictionaryKey:"SUAutomaticallyUpdate") as? Bool == false
        checks["updateSystemProfilingDefaultsOff"] = Bundle.main.object(forInfoDictionaryKey:"SUEnableSystemProfiling") as? Bool == false
        checks["reviewBuildDoesNotStartAutomaticInstaller"] = !app.updateChecker.canInstallInApp
        let keepAlert = App.updateSessionAlert(canKeepSessions:true)
        checks["updateRelaunchOffersKeepEndAndCancel"] = keepAlert.buttons.map(\.title) == ["Keep Sessions & Relaunch","End Sessions & Relaunch","Cancel"] && keepAlert.buttons[2].keyEquivalent == "\u{1b}"
        let unavailableAlert = App.updateSessionAlert(canKeepSessions:false)
        checks["unrecoverableUpdateDefaultsToCancel"] = unavailableAlert.buttons.map(\.title) == ["Cancel","End Sessions & Relaunch"] && unavailableAlert.buttons[0].keyEquivalent == "\r"
        let lifecycle = App(); lifecycle.updateWillRelaunch()
        checks["updaterRelaunchMarksTerminationContext"] = lifecycle.updateRelaunchPending
        lifecycle.updateCycleDidFinish()
        checks["updaterCompletionClearsTerminationContext"] = !lifecycle.updateRelaunchPending
        do {
            let manifest = SessionRecovery.manifestURL
            guard !FileManager.default.fileExists(atPath:manifest.path) else { throw Configuration.invalid("Recovery fixture path is already occupied.") }
            try FileManager.default.createDirectory(at:manifest,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:manifest) }
            let blocked = App()
            do { try blocked.prepareToKeepSessions(resumeAfterUpdate:true); checks["failedUpdateCheckpointDoesNotPrepareQuit"] = false }
            catch { checks["failedUpdateCheckpointDoesNotPrepareQuit"] = !blocked.keepingSessions && !blocked.shuttingDown }
        } catch { checks["failedUpdateCheckpointDoesNotPrepareQuit"] = false }
        do {
            let old = try JSONDecoder().decode(SessionRecovery.Document.self,from:Data(#"{"version":1,"windows":[]}"#.utf8))
            let planned = SessionRecovery.Document(windows:[],resumeAfterUpdate:true)
            let roundTrip = try JSONDecoder().decode(SessionRecovery.Document.self,from:JSONEncoder().encode(planned))
            checks["updateRecoveryIntentIsBackwardCompatible"] = old.resumeAfterUpdate == nil && roundTrip.resumeAfterUpdate == true
        } catch { checks["updateRecoveryIntentIsBackwardCompatible"] = false }
        for key in ["newerBuildOfSameVersionIsOffered","unsupportedMacOSDoesNotOfferInstall","automaticCheckAnnouncesNewRelease"] { checks[key]=false }
        let output=URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-updates.json")
        let system=OperatingSystemVersion(majorVersion:14,minorVersion:0,patchVersion:0)
        func evaluate(_ json:String,version:String="1.2.3",build:Int=10)->UpdateOutcome? {
            UpdateChecker.evaluate(Data(json.utf8),currentVersion:version,currentBuild:build,systemVersion:system)
        }
        let newer=#"{"version":"1.3.0","build":11,"diskImage":"https://getmoth.dev/downloads/Moth-1.3.0.dmg"}"#
        if case .available?=evaluate(newer) { checks["newerVersionIsOffered"]=true } else { checks["newerVersionIsOffered"]=false }
        checks["emptyFeedIsNotAnError"] = evaluate("{}") == .noPublicRelease
        checks["sameVersionIsCurrent"] = evaluate(newer,version:"1.3.0",build:11) == .upToDate
        checks["olderVersionsDoNotDowngrade"] = evaluate(newer,version:"2.0.0") == .upToDate
        if case .available?=evaluate(newer,version:"1.3.0",build:9) { checks["newerBuildOfSameVersionIsOffered"]=true }
        checks["invalidMetadataIsRejected"] = evaluate("not json")==nil && evaluate(#"{"version":"newest","diskImage":"https://getmoth.dev/a.dmg"}"#)==nil
        checks["unsafeDownloadsAreRejected"] = ["http://getmoth.dev/a.dmg","file:///tmp/a.dmg","https://elsewhere.example/a.dmg","https://user:password@getmoth.dev/a.dmg"].allSatisfy { url in evaluate("{\"version\":\"2.0.0\",\"diskImage\":\""+url+"\"}")==nil }
        let hashedFeed=newer.replacingOccurrences(of:"\"build\":11",with:"\"build\":11,\"commit\":\"012345abcdef\"")
        if case .available(let release)?=evaluate(hashedFeed) { checks["releaseFeedSupportsCommitIdentity"] = release.commit == "012345abcdef" }
        checks["hashDoesNotReplaceUpdateOrdering"] = evaluate(hashedFeed,version:"1.3.0",build:11) == .upToDate
        checks["invalidBuildIsRejected"] = evaluate(#"{"version":"2.0.0","build":true,"diskImage":"https://getmoth.dev/a.dmg"}"#)==nil
        checks["prereleaseOrderingIsNumeric"] = MothVersion("1.3.0-beta.2")! < MothVersion("1.3.0-beta.10")! && MothVersion("1.3.0-beta.10")! < MothVersion("1.3.0")! && MothVersion("1.9.0")! < MothVersion("1.10.0")! && MothVersion("1.0.0-99999999999999999999")! < MothVersion("1.0.0-100000000000000000000")! && MothVersion("1.0.0-01")==nil
        if case .requiresNewerSystem?=evaluate(#"{"version":"2.0.0","minimumSystemVersion":"15.0","diskImage":"https://getmoth.dev/a.dmg"}"#) { checks["unsupportedMacOSDoesNotOfferInstall"]=true }
        var callback:((Result<Data,Error>)->Void)?,requests=0,presentations=0,lastResult:Result<UpdateOutcome,Error>?
        let checker=UpdateChecker(version:"1.2.3",build:10,systemVersion:system) { request,completion in
            requests+=1;callback=completion
            checks["checkerUsesFirstPartyHTTPSFeed"] = request.url==UpdateChecker.endpoint && request.timeoutInterval<=15
            checks["requestContainsNoCookiesOrDeviceIdentifier"] = request.value(forHTTPHeaderField:"Cookie")==nil && request.url?.query==nil && request.value(forHTTPHeaderField:"User-Agent")=="Moth/1.2.3"
        }
        checker.presenter={ presentations+=1;lastResult=$0 }
        var stateChanges=0
        checker.onStateChange={ stateChanges+=1 }
        func reply(_ result:Result<Data,Error>) {
            let before=stateChanges
            callback?(result)
            let deadline=Date().addingTimeInterval(2)
            while stateChanges==before && Date()<deadline { RunLoop.current.run(until:Date().addingTimeInterval(0.01)) }
            checks["asynchronousCheckCompletes"] = stateChanges>before
        }
        checker.check(manual:false);checker.check(manual:true)
        checks["concurrentChecksShareOneRequest"] = requests==1
        reply(.success(Data("{}".utf8)))
        checks["manualCheckReportsNoPublicRelease"] = presentations==1 && (try? lastResult?.get()) == .noPublicRelease
        checker.check(manual:false);reply(.success(Data("{}".utf8)))
        checks["automaticChecksStayQuietWithoutRelease"] = presentations==1
        checker.check(manual:false);reply(.failure(URLError(.notConnectedToInternet)))
        checks["automaticOfflineFailureIsQuiet"] = presentations==1 && checker.status=="Couldn’t check for updates."
        checker.check(manual:true);reply(.failure(URLError(.notConnectedToInternet)))
        checks["manualOfflineFailureIsReported"] = presentations==2
        checker.check(manual:false);reply(.success(Data(newer.utf8)))
        if case .available? = try? lastResult?.get() { checks["automaticCheckAnnouncesNewRelease"] = presentations==3 }
        let launchInstaller=UpdateInstallerFixture();launchInstaller.automaticUpdatesEnabled=true
        checker.useInstaller(launchInstaller)
        checker.check(manual:false)
        checks["launchAvailabilityCheckDoesNotStartSilentInstallation"] = launchInstaller.checks.isEmpty && checker.isChecking
        reply(.success(Data(newer.utf8)))
        checks["launchCheckPresentsInstallerWithAutomaticDownloadsEnabled"] = launchInstaller.checks == [true] && launchInstaller.automaticUpdatesEnabled && presentations==3
        launchInstaller.checks.removeAll()
        checker.check(manual:false);reply(.success(Data("{}".utf8)))
        checks["signedLaunchCheckStaysQuietWithoutRelease"] = launchInstaller.checks.isEmpty && presentations==3
        checker.check(manual:false);reply(.success(Data(newer.replacingOccurrences(of:"1.3.0",with:"1.2.3").replacingOccurrences(of:"11",with:"10").utf8)))
        checks["signedLaunchCheckStaysQuietWhenCurrent"] = launchInstaller.checks.isEmpty
        checker.check(manual:false);reply(.failure(URLError(.notConnectedToInternet)))
        checks["signedLaunchCheckStaysQuietWhenOffline"] = launchInstaller.checks.isEmpty
        launchInstaller.canCheckForUpdates=false
        checker.check(manual:false);reply(.success(Data(newer.utf8)))
        checks["launchPromptWaitsForBusyInstaller"] = launchInstaller.checks.isEmpty
        launchInstaller.canCheckForUpdates=true;launchInstaller.onStateChange?();launchInstaller.onStateChange?()
        checks["launchPromptAppearsOnceWhenInstallerBecomesReady"] = launchInstaller.checks == [true]
        launchInstaller.checks.removeAll()
        checker.check(manual:false);checker.check(manual:true);reply(.success(Data(newer.utf8)))
        checks["manualCheckSupersedesPendingLaunchResult"] = launchInstaller.checks == [true]
        checker.useInstaller(nil)
        do {
            var config=Configuration();config.updates.checkAtLaunch=false
            let file=output.deletingLastPathComponent().appendingPathComponent("updates.toml");try Configuration.save(config,to:file)
            checks["launchCheckPreferenceRoundTripsTOML"] = try !Configuration.load(from:file).updates.checkAtLaunch
            checks["oldConfigurationDefaultsToLaunchCheck"] = try JSONDecoder().decode(Configuration.Updates.self,from:Data("{}".utf8)).checkAtLaunch
            let panel=AppearancePanel(application:app)
            checks["dedicatedUpdatesSettingsPageExists"] = panel.pages["Updates"] != nil && panel.fields["updates.checkNow"] is NSButton
            let installation = UpdateInstallerFixture(),oldLaunchCheck = app.config.updates.checkAtLaunch
            app.updateChecker.useInstaller(installation); panel.refreshUpdateStatus()
            if let automatic = panel.fields["updates.automaticInstall"] as? NSButton {
                checks["automaticUpdateOptionStartsDisabled"] = automatic.isEnabled && automatic.state == .off
                automatic.performClick(nil)
                checks["automaticUpdateOptionIsExplicitAndAppWide"] = installation.automaticUpdatesEnabled && app.config.updates.checkAtLaunch == oldLaunchCheck
                automatic.performClick(nil)
                checks["automaticUpdateOptionCanBeDisabled"] = !installation.automaticUpdatesEnabled
            }
            app.updateChecker.check(manual:true)
            checks["inAppChecksRouteToInstaller"] = installation.checks == [true] && app.updateChecker.status == installation.status
            app.updateChecker.useInstaller(nil); panel.refreshUpdateStatus()
            if let box=panel.fields["updates.checkAtLaunch"] as? NSButton {
                app.config.updates.checkAtLaunch=true;panel.refresh();box.performClick(nil)
                checks["settingsTogglePersistsLaunchCheck"] = try !Configuration.load().updates.checkAtLaunch
            }
            let profile=TerminalProfile(name:"Update preference fixture",configuration:app.config)
            try ProfileStore.save(profile,base:app.config,in:app.profileDirectory);app.reloadProfiles()
            var candidate=app.config;candidate.updates.checkAtLaunch=true
            try app.saveSettings(candidate,profileID:profile.id)
            let savedUpdates=try Configuration.load().updates
            checks["updatePreferenceIsAppWideWhenEditingProfile"] = app.config.updates.checkAtLaunch && savedUpdates.checkAtLaunch
            checks["mothMenuIncludesUpdateCheck"] = NSApp.mainMenu?.items.first?.submenu?.items.contains { $0.title=="Check for Updates…" && $0.action == #selector(App.checkForUpdates(_:)) } == true
            panel.close()
        } catch { print(error);checks["updatePreferenceChecksComplete"]=false }
        let view=TerminalView(frame:NSRect(x:0,y:0,width:600,height:80))
        let window=NSWindow(contentRect:view.frame,styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.contentView=view;window.orderFront(nil)
        var samples=0,failures=0,worst:CGFloat=0
        var triangleSamples=0,triangleFailures=0,triangleWorst:CGFloat=0
        for font in ["WumpusMonoPro-Regular","JetBrainsMonoNFM-Regular","IBMPlexMono"] {
            for size in [11.0,13.0,14.0,16.0,19.0] {
                var config=Configuration();config.fontName=font;config.fontSize=size;view.font=FontTypography.font(config)
                for prefix in 1...8 {
                    view.feed(text:"\u{1b}[2J\u{1b}[H\u{1b}[?25l\u{1b}[48;2;180;177;216m"+String(repeating:" ",count:prefix)+"\u{1b}[38;2;180;177;216;48;2;94;129;255m\u{e0b0}      \u{1b}[0m")
                    let rect=view.bounds,image=view.bitmapImageRepForCachingDisplay(in:rect)!
                    view.cacheDisplay(in:rect,to:image)
                    let scale=CGFloat(image.pixelsWide)/rect.width
                    let h=view.getOptimalFrameSize().height/CGFloat(view.getTerminal().rows)
                    // Wumpus and the bundled monospaced families use fixed cell advances.
                    let effective=view.getOptimalFrameSize().width-(view.subviews.first { $0 is NSScroller }?.frame.width ?? 0)
                    let width=effective/CGFloat(view.getTerminal().cols)
                    let seam=Int((CGFloat(prefix)*width*scale).rounded())
                    // A filled separator must remain a full triangle, including
                    // its corners. A seam fix must not create a rectangular neck.
                    let left=floor(CGFloat(prefix)*width*scale)
                    let right=ceil(CGFloat(prefix+1)*width*scale)
                    let height=(h*scale).rounded()
                    for py in 1..<Int(height)-1 {
                        let expected=left+(right-left)*(1-abs(2*(CGFloat(py)+0.5)/height-1))
                        var edge:CGFloat=left
                        for px in Int(left)...Int(right) {
                            guard let c=image.colorAt(x:px,y:py)?.usingColorSpace(.sRGB),
                                  let foreground=image.colorAt(x:max(0,Int(left)-3),y:py)?.usingColorSpace(.sRGB),
                                  let background=image.colorAt(x:Int(right)+3,y:py)?.usingColorSpace(.sRGB) else { continue }
                            let distance=abs(c.redComponent-foreground.redComponent)+abs(c.greenComponent-foreground.greenComponent)+abs(c.blueComponent-foreground.blueComponent)
                            let backgroundDistance=abs(c.redComponent-background.redComponent)+abs(c.greenComponent-background.greenComponent)+abs(c.blueComponent-background.blueComponent)
                            if distance<backgroundDistance { edge=CGFloat(px)+1 }
                        }
                        let error=abs(edge-expected)
                        triangleSamples+=1;triangleWorst=max(triangleWorst,error)
                        if error>1.1 { triangleFailures+=1 }
                    }
                    for y in Int(h*scale*0.3)...Int(h*scale*0.7) {
                        for x in (seam-1)...(seam+1) {
                            guard let c=image.colorAt(x:x,y:y)?.usingColorSpace(.sRGB) else { continue }
                            let referenceX=max(0,seam-Int(width*scale/2))
                            guard let reference=image.colorAt(x:referenceX,y:y)?.usingColorSpace(.sRGB) else { continue }
                            let error=max(abs(c.redComponent-reference.redComponent),abs(c.greenComponent-reference.greenComponent),abs(c.blueComponent-reference.blueComponent))
                            samples+=1;worst=max(worst,error);if error>0.025 { failures+=1 }
                        }
                    }
                }
            }
        }
        checks["powerlineFilledJoinHasNoVerticalSeam"] = failures==0 && samples>1000
        checks["powerlineFilledSeparatorHasStraightSlopesToCorners"] = triangleFailures==0 && triangleSamples>1000
        print("Powerline triangle samples:",triangleSamples,"failures:",triangleFailures,"worst edge error:",triangleWorst)
        print("Powerline join samples:",samples,"failures:",failures,"worst colour error:",worst)
        view.feed(text:"\u{1b}[2J\u{1b}[H\u{1b}[?25l\u{1b}[38;2;180;177;216;49m\u{e0b6}\u{1b}[38;2;0;0;0;48;2;180;177;216m  user@example \u{1b}[38;2;180;177;216;48;2;94;129;255m\u{e0b0}\u{1b}[38;2;0;0;0m  \u{f07b} ~ \u{1b}[38;2;94;129;255;49m\u{e0b4}\u{1b}[0m")
        let image=view.bitmapImageRepForCachingDisplay(in:view.bounds)!;view.cacheDisplay(in:view.bounds,to:image)
        try? image.representation(using:.png,properties:[:])?.write(to:output.deletingLastPathComponent().appendingPathComponent("powerline-join.png"))
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        print(checks);window.close();app.windows.forEach { $0.stop() };exit(checks.values.allSatisfy { $0 } ? 0:1)
    }
}

private final class BackgroundLifecycleWindow:NSWindow {
    var reportedOcclusion:NSWindow.OcclusionState = .visible
    override var occlusionState:NSWindow.OcclusionState { reportedOcclusion }
}
private final class BackgroundLifecycleChecks {
    let app:App
    let view=FlowBackgroundView(frame:NSRect(x:0,y:0,width:400,height:260))
    var window:BackgroundLifecycleWindow!
    var checks:[String:Bool]=[:]
    init(_ app:App){self.app=app}
    func changed(){NotificationCenter.default.post(name:NSWindow.didChangeOcclusionStateNotification,object:window)}
    func workspace(_ name:Notification.Name){NSWorkspace.shared.notificationCenter.post(name:name,object:NSWorkspace.shared)}
    func run(){
        var config=Configuration();config.background.style="flow";config.background.animated=true
        let expected=NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 0:1
        window=BackgroundLifecycleWindow(contentRect:view.frame,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.contentView=view;window.orderFront(nil);view.apply(config);changed()
        checks["visibleWindowSchedulesExpectedMotion"]=view.animationCount==expected
        checks["staticBackgroundFrameRemainsAvailable"]=view.frameImage != nil || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        window.reportedOcclusion=[];changed()
        checks["fullyOccludedWindowHasNoAnimationTimer"]=view.animationCount==0
        window.reportedOcclusion = .visible;changed()
        checks["revealedWindowResumesExpectedMotion"]=view.animationCount==expected
        workspace(NSWorkspace.willSleepNotification)
        checks["systemSleepStopsAnimationTimer"]=view.animationCount==0
        workspace(NSWorkspace.screensDidSleepNotification);workspace(NSWorkspace.didWakeNotification)
        checks["systemWakeWaitsForSleepingDisplay"]=view.animationCount==0
        workspace(NSWorkspace.screensDidWakeNotification)
        checks["displayWakeResumesExpectedMotion"]=view.animationCount==expected
        workspace(NSWorkspace.sessionDidResignActiveNotification)
        checks["inactiveSessionStopsAnimationTimer"]=view.animationCount==0
        workspace(NSWorkspace.screensDidWakeNotification)
        checks["displayWakeDoesNotResumeInactiveSession"]=view.animationCount==0
        workspace(NSWorkspace.sessionDidBecomeActiveNotification)
        checks["activeSessionResumesExpectedMotion"]=view.animationCount==expected
        view.isHidden=true
        checks["hiddenViewStopsAnimationTimer"]=view.animationCount==0
        view.isHidden=false
        checks["unhiddenViewResumesExpectedMotion"]=view.animationCount==expected
        view.pauseMotion(true);workspace(NSWorkspace.willSleepNotification);workspace(NSWorkspace.didWakeNotification)
        checks["wakeRespectsExplicitMotionPause"]=view.animationCount==0
        view.pauseMotion(false)
        checks["explicitResumeRestoresExpectedMotion"]=view.animationCount==expected
        window.orderOut(nil);changed()
        checks["orderedOutWindowHasNoAnimationTimer"]=view.animationCount==0
        window.orderFront(nil);changed()
        checks["orderedInWindowResumesExpectedMotion"]=view.animationCount==expected
        view.pauseMotion(true)
        let before=view.frameImage?.dataProvider?.data as Data?
        DispatchQueue.main.asyncAfter(deadline:.now()+0.25){
            self.checks["pausedBackgroundDoesNotPublishMoreFrames"]=(self.view.frameImage?.dataProvider?.data as Data?)==before
            self.view.pauseMotion(false);self.window.contentView=NSView(frame:self.view.frame)
            self.checks["detachedViewHasNoAnimationTimer"]=self.view.animationCount==0
            let output=ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-lifecycle-checks.json"
            try! JSONSerialization.data(withJSONObject:self.checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output))
            print(self.checks);self.window.close();self.app.windows.forEach{$0.stop()};exit(self.checks.values.allSatisfy{$0} ? 0:1)
        }
    }
}

private final class MetalPresentationChecks {
    let app:App
    let view=FlowBackgroundView(frame:NSRect(x:0,y:0,width:400,height:260))
    var window:NSWindow!
    var config=Configuration()
    var checks:[String:Bool]=[:]
    var phase=0
    init(_ app:App){self.app=app}
    func matchesReference(_ texture:MTLTexture,time:Double)->Bool {
        guard let image=FlowBackgroundView.render(config:config,size:view.bounds.size,time:time),
              image.width==texture.width,image.height==texture.height,
              let reference=image.dataProvider?.data as Data? else{return false}
        let descriptor=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:texture.width,height:texture.height,mipmapped:false)
        let device=texture.device;descriptor.storageMode=device.hasUnifiedMemory ? .shared:.managed
        guard let copy=device.makeTexture(descriptor:descriptor),let command=device.makeCommandQueue()?.makeCommandBuffer(),let blit=command.makeBlitCommandEncoder() else{return false}
        blit.copy(from:texture,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(x:0,y:0,z:0),sourceSize:MTLSize(width:texture.width,height:texture.height,depth:1),to:copy,destinationSlice:0,destinationLevel:0,destinationOrigin:MTLOrigin(x:0,y:0,z:0))
        if !device.hasUnifiedMemory {blit.synchronize(resource:copy)}
        blit.endEncoding();command.commit();command.waitUntilCompleted()
        guard command.status == .completed else{return false}
        var bytes=[UInt8](repeating:0,count:texture.width*texture.height*4)
        bytes.withUnsafeMutableBytes{copy.getBytes($0.baseAddress!,bytesPerRow:texture.width*4,from:MTLRegionMake2D(0,0,texture.width,texture.height),mipmapLevel:0)}
        return reference.withUnsafeBytes{ raw in
            let old=raw.bindMemory(to:UInt8.self)
            for y in stride(from:0,to:texture.height,by:max(1,texture.height/12)) {
                for x in stride(from:0,to:texture.width,by:max(1,texture.width/12)) {
                    let i=(y*texture.width+x)*4
                    if abs(Int(bytes[i])-Int(old[i+2]))>1 || abs(Int(bytes[i+1])-Int(old[i+1]))>1 || abs(Int(bytes[i+2])-Int(old[i]))>1 || bytes[i+3] != 255 {return false}
                }
            }
            return true
        }
    }
    func finish(){
        view.onFramePresented=nil;window.orderOut(nil);app.windows.forEach{$0.stop()}
        let path=ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-metal-checks.json"
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:path))
        print(checks);exit(checks.values.allSatisfy{$0} ? 0:1)
    }
    func run(){
        config.background.style="flow";config.background.effectColors=["C04872","335D95","A8C6AE"]
        config.window.opacity=0.72;config.window.frosted=true
        window=NSWindow(contentRect:view.frame,styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.contentView=view;window.center();window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)
        view.apply(config);view.layoutSubtreeIfNeeded()
        checks["metalRetainsConfiguredOpacity"]=abs(view.backgroundOpacity-Float(config.windowBackgroundOpacity))<0.001
        checks["metalRetainsFrostedGlass"] = !view.frost.isHidden && view.backdropIsOnTintSurface
        view.onFramePresented={ [self] texture,time in
            if phase==0 {
                checks["directMetalFrameMatchesReferenceColours"]=matchesReference(texture,time:time)
                checks["directMetalFrameHasExpectedSize"]=texture.width==400 && texture.height==260
                phase=1;window.setContentSize(NSSize(width:920,height:460));view.layoutSubtreeIfNeeded()
            } else if phase==1,texture.width==640,texture.height==320 {
                checks["resizedMetalFrameMatchesReferenceColours"]=matchesReference(texture,time:time)
                checks["metalDrawableResolutionRemainsBounded"]=true
                phase=2;view.pauseMotion(true);let count=view.presentedFrames
                DispatchQueue.main.asyncAfter(deadline:.now()+0.3){ [self] in
                    checks["pausedMetalDoesNotPresentMoreFrames"]=view.presentedFrames==count
                    phase=3;view.pauseMotion(false)
                }
            } else if phase==3 {
                checks["metalResumesAfterPause"]=true;phase=4;window.orderOut(nil);let count=view.presentedFrames
                DispatchQueue.main.asyncAfter(deadline:.now()+0.3){ [self] in
                    checks["hiddenMetalDoesNotPresentMoreFrames"]=view.presentedFrames==count
                    phase=5;window.makeKeyAndOrderFront(nil)
                }
            } else if phase==5 {
                checks["metalResumesWhenWindowReturns"]=true;phase=6
                config.background.animated=false;view.apply(config);let count=view.presentedFrames
                DispatchQueue.main.asyncAfter(deadline:.now()+0.3){ [self] in
                    checks["staticModeStopsMetalPresentation"]=view.presentedFrames==count && view.animationCount==0 && view.frameImage != nil
                    finish()
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+12){ [self] in checks["metalPresentationCompletedBeforeTimeout"]=false;finish() }
    }
}

private final class DefinitionCaptureView: ShellView {
    var manuals: [String] = []
    override func showManual(_ reference: ManualReference,at point: NSPoint? = nil) { manuals.append(reference.query) }
    var definitions: [String] = []
    var sent: [UInt8] = []
    override func showDefinition(for attrString: NSAttributedString?, at textBaselineOrigin: NSPoint) {
        definitions.append(attrString?.string ?? "")
    }
    override func send(source: TerminalView, data: ArraySlice<UInt8>) { sent.append(contentsOf:data) }
}

private final class ManualViewerChecks {
    let app: App
    var checks: [String:Bool] = [:]
    var finished = false
    init(_ app: App) { self.app = app }
    func run() {
        SelfTest.manualChecks(into:&checks)
        guard let window = app.active else { checks["manualViewerWindowExists"] = false; finish(); return }
        window.window?.setContentSize(NSSize(width:1100,height:700)); window.content.layoutSubtreeIfNeeded()
        let workspace = window.workspace,source = window.workspace.active!
        let frame = source.frame,pid = source.terminal.process.shellPid
        source.terminal.lookup.manualPresentation = "popover"
        source.terminal.showManual(ManualReference("ls(1)")!)
        guard let viewer = source.terminal.presentedManual else { checks["manualViewerPopoverOpens"] = false; finish();return }
        wait(viewer) { [self] in
            checks["manualViewerPopoverPreservesTerminalLayout"] = workspace.panes.count == 1 && source.frame == frame && source.terminal.process.shellPid == pid
            viewer.searchField.stringValue = "directory"
            viewer.find { [self] found in
                checks["manualViewerNativeSearchFindsText"] = found
                viewer.snapshot { [self] image in
                    if let data = image?.tiffRepresentation,let bitmap = NSBitmapImageRep(data:data),let png = bitmap.representation(using:.png,properties:[:]) {
                        let path = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!).deletingLastPathComponent().appendingPathComponent("ManualPreview.png")
                        try? png.write(to:path); checks["manualViewerRenderedSnapshot"] = bitmap.pixelsWide > 100 && bitmap.pixelsHigh > 100
                    } else { checks["manualViewerRenderedSnapshot"] = false }
                    viewer.open(ManualReference.link(URL(string:"moth-man:chmod(1)")!)!)
                    wait(viewer) { [self] in
                        checks["manualViewerRelatedPageLoads"] = viewer.reference.query == "chmod(1)" && viewer.renderedHTML?.contains("change file modes") == true
                        app.find(nil)
                        checks["manualViewerPopoverUsesAppFind"] = viewer.searchField.currentEditor() != nil
                        viewer.onOpenWindow?(viewer.reference)
                        guard let reference = app.manualWindows.last else { checks["manualViewerOpensReferenceWindow"] = false;finish();return }
                        checks["manualViewerOpensReferenceWindow"] = reference.viewer === viewer && reference.window?.isVisible == true && source.terminal.presentedManual == nil
                        checks["manualViewerTransferRetainsDocument"] = viewer.documentLoaded && viewer.reference.query == "chmod(1)"
                        app.find(nil)
                        checks["manualReferenceWindowUsesAppFind"] = viewer.searchField.currentEditor() != nil
                        checks["manualReferenceWindowDoesNotCreatePanes"] = workspace.panes.count == 1 && source.frame == frame && source.terminal.process.shellPid == pid
                        viewer.open(ManualReference("moth_missing_manual_123456")!)
                        wait(viewer,expectError:true) { [self] in
                            checks["manualViewerMissingPageShowsInlineError"] = viewer.lastError != nil && viewer.documentLoaded
                            reference.close()
                            checks["manualReferenceWindowClosesIndependently"] = app.manualWindows.isEmpty && source.terminal.process.running && workspace.panes.count == 1
                            source.terminal.lookup.manualPresentation = "window"
                            source.terminal.showManual(ManualReference("printf(3)")!)
                            guard let direct = app.manualWindows.last else { checks["manualWindowPreferenceWorks"] = false;finish();return }
                            wait(direct.viewer) { [self] in
                                checks["manualWindowPreferenceWorks"] = direct.viewer.reference.query == "printf(3)" && direct.window?.isVisible == true && source.terminal.presentedManual == nil
                                let reused = app.showManualWindow(ManualReference("ls")!)
                                checks["manualWindowPreferenceReusesReferenceWindow"] = reused === direct && app.manualWindows.count == 1
                                direct.close();finish()
                            }
                        }
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+30) { [self] in if !finished { checks["manualViewerFinishedBeforeTimeout"] = false;finish() } }
    }
    func wait(_ viewer: ManualPageController,expectError: Bool = false,remaining: Int = 150,done: @escaping ()->Void) {
        guard !finished else { return }
        if viewer.documentLoaded && (expectError ? viewer.lastError != nil : viewer.renderedHTML != nil) { done();return }
        guard remaining > 0 else { print("Manual load timeout:",viewer.renderedHTML?.count ?? 0,viewer.lastError ?? "no error",viewer.documentLoaded);checks["manualViewerLoadedBeforeTimeout"] = false;finish();return }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { [self] in wait(viewer,expectError:expectError,remaining:remaining-1,done:done) }
    }
    func finish() {
        guard !finished else { return }; finished = true
        let path = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-manual-results.json"
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:path))
        print("Manual viewer checks:",checks)
        Array(app.manualWindows).forEach { $0.close() }
        app.windows.forEach { $0.stop() }; NSApp.terminate(nil)
    }
}

/// Programmatic window-resize timings exercise the same layout, reflow and
/// drawing path. They do not measure mouse-drag latency or other terminal apps.
private final class ResizeWindowChecks {
    let app: App
    var checks: [String:Bool] = [:]
    var measurements: [[String:Any]] = []
    var finished = false
    let scenarios = [("empty-minimal",0,false,false),("history-minimal",3000,false,false),("selection-history-minimal",3000,true,false),("empty-dynamic",0,false,true)]
    init(_ app: App) { self.app = app }
    func run() {
        guard let terminal = app.active?.workspace.active.terminal else { finish();return }
        // Keep the PTY running for real resize notifications, with no prompt or
        // readline repaint altering the selection/content under measurement.
        terminal.sendUserText("stty -echo; printf '%s%s\\n' MOTH_RESIZE_ QUIET; exec /bin/sleep 60\r")
        func ready(_ remaining: Int) {
            if !terminal.getTerminal().find("MOTH_RESIZE_QUIET").matches.isEmpty {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { self.scenario(0) };return
            }
            guard remaining > 0 else { self.checks["resizeFixtureReady"] = false;self.finish();return }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.05) { ready(remaining-1) }
        }
        ready(120)
        DispatchQueue.main.asyncAfter(deadline:.now()+45) { [self] in if !finished { checks["resizeMeasurementCompleted"] = false;finish() } }
    }
    func scenario(_ index: Int) {
        guard !finished else { return }
        guard index < scenarios.count,let host = app.active else { finish();return }
        let (name,history,selected,animated) = scenarios[index]
        var config = Configuration();config.background.style = animated ? "flow":"solid";config.cursor.animation = "noblink"
        config.window.showBorder = true
        if animated {
            config.window.borderPaint.type = "linear"
            config.window.borderPaint.colors = ["AA3344", "5566DD"]
            config.window.borderWidth = 2
        }
        app.config = config;app.applyAppearance()
        let terminal = host.workspace.active.terminal
        terminal.selectNone();terminal.getTerminal().resetFromHost()
        host.window?.setContentSize(NSSize(width:1000,height:640));host.content.layoutSubtreeIfNeeded()
        if history > 0 { terminal.feed(text:(0..<history).map { "resize row \($0) history text abcdefghijklmnopqrstuvwxyz\r\n" }.joined()) }
        if selected,let match = terminal.getTerminal().find("resize row 2999").matches.first { _ = terminal.revealSearchMatch(match) }
        var samples: [Double] = []
        var borderTracksWindow = true
        func step(_ count: Int) {
            guard !self.finished else { return }
            let start = ProcessInfo.processInfo.systemUptime
            let sweep = count%60,offset = sweep < 30 ? sweep : 60-sweep
            host.window?.setContentSize(NSSize(width:820+offset*12,height:600+count%9*3))
            host.content.layoutSubtreeIfNeeded();terminal.needsDisplay = true;host.content.displayIfNeeded();CATransaction.flush()
            if count >= 6 { samples.append((ProcessInfo.processInfo.systemUptime-start)*1000) }
            let border = host.content.borderPaintLayer
            if let mask = border.mask {
                let moving = [border, mask].contains { layer in
                    layer.animation(forKey: "bounds") != nil || layer.animation(forKey: "position") != nil
                }
                if moving || border.isHidden || border.frame != host.content.bounds || mask.frame != border.bounds {
                    borderTracksWindow = false
                }
            } else {
                borderTracksWindow = false
            }
            if count < 65 { DispatchQueue.main.asyncAfter(deadline:.now()+0.01) { step(count+1) };return }
            let ordered = samples.sorted(),total = samples.reduce(0,+)
            let values: [String:Any] = ["scenario":name,"samples":samples.count,"meanMilliseconds":total/Double(samples.count),"medianMilliseconds":ordered[ordered.count/2],"p95Milliseconds":ordered[Int(Double(ordered.count-1)*0.95)],"maximumMilliseconds":ordered.last!]
            self.measurements.append(values);print("WINDOW_RESIZE_BENCH",values)
            let core = terminal.getTerminal()
            self.checks["resizeBorderTracksWindow_"+name] = borderTracksWindow
            self.checks["resizeFinalDimensions_"+name] = host.workspace.active.dimensions.stringValue == "\(core.cols) × \(core.rows)" && host.status.stringValue.contains("\(core.cols) × \(core.rows)")
            if selected { self.checks["resizeKeepsSelection"] = terminal.getSelection() == "resize row 2999" }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { self.scenario(index+1) }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.2) { step(0) }
    }
    func finish() {
        guard !finished else { return };finished = true
        let path = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"] ?? "/tmp/moth-resize-results.json")
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:path)
        try! JSONSerialization.data(withJSONObject:measurements,options:[.prettyPrinted,.sortedKeys]).write(to:path.deletingLastPathComponent().appendingPathComponent("ResizeMeasurements.json"))
        app.windows.forEach { $0.stop() };NSApp.terminate(nil)
    }
}


/// Same per-cell truecolour/upper-half-block workload as Gloam, with deterministic
/// frames and no network/audio decoding included in the terminal measurement.
private enum AnimatedColourChecks {
    static func run(_ app: App) {
        guard let host = app.active else { exit(1) }
        var config = Configuration();config.background.style = "solid";config.cursor.animation = "noblink"
        app.config = config;app.applyAppearance()
        let terminal = host.workspace.active.terminal
        host.window?.setContentSize(NSSize(width:1200,height:800));host.content.layoutSubtreeIfNeeded()
        terminal.getTerminal().resetFromHost()
        terminal.feed(text:"\u{1b}[?1049h\u{1b}[?25l")
        let core = terminal.getTerminal(),cols = core.cols,rows = core.rows-1
        let scale = host.window!.backingScaleFactor,size = terminal.bounds.size
        let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:Int(size.width*scale),pixelsHigh:Int(size.height*scale),bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        let context = NSGraphicsContext(bitmapImageRep:bitmap)!
        var feedSamples: [Double] = [],drawSamples: [Double] = []
        let frameCount = 120
        func frame(_ index: Int) {
            var text = "\u{1b}[H"
            for row in 0..<rows {
                for col in 0..<cols {
                    let n = index*7919+row*cols+col,r = n%256,g = (n/256)%256,b = (n*13)%256
                    text += "\u{1b}[38;2;\(r);\(g);\(b)m\u{1b}[48;2;\((r+47)%256);\((g+101)%256);\((b+19)%256)m▀"
                }
                text += "\u{1b}[0m\r\n"
            }
            text += "\u{1b}[0mframe \(index)\u{1b}[K"
            let start = ProcessInfo.processInfo.systemUptime
            terminal.feed(text:text)
            let fed = ProcessInfo.processInfo.systemUptime
            NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current = context
            context.cgContext.saveGState();context.cgContext.scaleBy(x:scale,y:scale)
            terminal.draw(terminal.bounds)
            context.cgContext.restoreGState();NSGraphicsContext.restoreGraphicsState()
            if index >= 10 { feedSamples.append((fed-start)*1000);drawSamples.append((ProcessInfo.processInfo.systemUptime-fed)*1000) }
            if index+1 < frameCount { DispatchQueue.main.async { frame(index+1) };return }
            func stats(_ samples: [Double]) -> [String:Double] {
                let sorted = samples.sorted()
                return ["meanMilliseconds":samples.reduce(0,+)/Double(samples.count),"p95Milliseconds":sorted[Int(Double(sorted.count-1)*0.95)]]
            }
            let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
            let measures: [String:Any] = ["cols":cols,"rows":rows,"frames":frameCount,"feed":stats(feedSamples),"draw":stats(drawSamples)]
            try! JSONSerialization.data(withJSONObject:measures,options:[.prettyPrinted,.sortedKeys]).write(to:output.deletingLastPathComponent().appendingPathComponent("AnimationMeasurements.json"))
            try! bitmap.representation(using:.png,properties:[:])!.write(to:output.deletingLastPathComponent().appendingPathComponent("Animation.png"))
            let checks = ["animationReachedLastFrame":core.exportPlainText().contains("frame \(frameCount-1)"),"animationGridSizePreserved":core.cols == cols && core.rows == rows+1]
            try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
            print("ANIMATION_BENCH",measures)
            app.windows.forEach { $0.stop() };exit(checks.values.allSatisfy { $0 } ? 0:1)
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.3) { frame(0) }
    }
}


/// Optional local-program probe: exercise the ordinary PTY and on-screen draw
/// path while measuring how promptly the main run loop can service input.
private final class LiveAnimationChecks {
    let app: App
    var ticks: [Double] = []
    var timer: Timer?
    var lastTick = ProcessInfo.processInfo.systemUptime
    var checks: [String:Bool] = [:]
    init(_ app: App) { self.app = app }
    func run() {
        guard let command = ProcessInfo.processInfo.environment["MOTH_TEST_ANIMATION_COMMAND"],let host = app.active else { exit(2) }
        var config = Configuration();config.background.style = "solid";config.cursor.animation = "noblink"
        app.config = config;app.applyAppearance()
        host.window?.setContentSize(NSSize(width:1200,height:800));host.content.layoutSubtreeIfNeeded()
        let terminal = host.workspace.active.terminal
        terminal.sendUserText("stty -echo; \(ShellView.quotePath(command)); printf '\\nMOTH_ANIMATION_EXIT:%s\\n' \"$?\"\r")
        func waitFor(_ predicate: @escaping ()->Bool, _ remaining: Int, _ done: @escaping (Bool)->Void) {
            if predicate() { done(true);return }
            if remaining == 0 { done(false);return }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.05) { waitFor(predicate,remaining-1,done) }
        }
        waitFor({ terminal.getTerminal().isCurrentBufferAlternate },200) { ready in
            self.checks["liveAnimationEnteredAlternateScreen"] = ready
            guard ready else { self.finish();return }
            self.lastTick = ProcessInfo.processInfo.systemUptime
            self.timer = Timer.scheduledTimer(withTimeInterval:1.0/30,repeats:true) { _ in
                let now = ProcessInfo.processInfo.systemUptime
                self.ticks.append((now-self.lastTick)*1000);self.lastTick = now
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+10) {
                self.timer?.invalidate();self.timer = nil
                if let bitmap = terminal.bitmapImageRepForCachingDisplay(in:terminal.bounds) {
                    terminal.cacheDisplay(in:terminal.bounds,to:bitmap)
                    let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!).deletingLastPathComponent()
                    try? bitmap.representation(using:.png,properties:[:])?.write(to:output.appendingPathComponent("LiveAnimation.png"))
                }
                terminal.sendUserText("q")
                waitFor({ !terminal.getTerminal().isCurrentBufferAlternate && terminal.getTerminal().exportPlainText().contains("MOTH_ANIMATION_EXIT:0") },200) { exited in
                    self.checks["liveAnimationRespondsToQuitAndRestoresShell"] = exited;self.finish()
                }
            }
        }
    }
    func finish() {
        let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
        let sorted = ticks.sorted()
        let metrics: [String:Any] = ["ticks":ticks.count,"meanIntervalMilliseconds":ticks.isEmpty ? 0:ticks.reduce(0,+)/Double(ticks.count),"p95IntervalMilliseconds":sorted.isEmpty ? 0:sorted[Int(Double(sorted.count-1)*0.95)],"maximumIntervalMilliseconds":sorted.last ?? 0]
        try! JSONSerialization.data(withJSONObject:metrics,options:[.prettyPrinted,.sortedKeys]).write(to:output.deletingLastPathComponent().appendingPathComponent("LiveAnimationMeasurements.json"))
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        print("LIVE_ANIMATION",metrics,checks)
        app.windows.forEach { $0.stop() };exit(checks.values.allSatisfy { $0 } ? 0:1)
    }
}


private enum HeldKeyPTYChecks {
    static func run(_ app: App, done: @escaping ([String:Bool])->Void) {
        guard let terminal = app.active?.workspace.active.terminal else { done(["heldKeysReachPTY":false]);return }
        let previousRepeatSetting = terminal.alwaysRepeatHeldKeys
        terminal.alwaysRepeatHeldKeys = true
        // Actual keyboard input must not enter od while synthetic test events
        // are dispatched directly to the terminal view below.
        let inputMonitor = NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.keyUp]) { _ in nil }
        let finish: ([String:Bool])->Void = { checks in
            if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
            terminal.alwaysRepeatHeldKeys = previousRepeatSetting; done(checks)
        }
        let cases: [(String,UInt16,NSEvent.ModifierFlags,String)] = [
            ("a",0,[],"a"),("j",38,[],"j"),("q",12,[],"q"),("x",7,[],"x"),("s",1,[],"s"),
            ("A",0,.shift,"A"),(" ",49,[]," "),
            ("\u{7f}",51,[],"\u{7f}"),("\u{f703}",124,[.function,.numericPad],"\u{1b}[C"),("d",2,.control,"\u{4}")]
        let expected = cases.map { String(repeating:$0.3,count:12) }.joined()
        let hex = expected.utf8.map { String(format:"%02x",$0) }.joined()
        terminal.sendUserText("\u{15}stty -echo -icanon min 1 time 0; printf '\\033[?1l\\nMOTH_HELD_%s\\n' READY; /usr/bin/od -An -v -tx1 -N\(expected.utf8.count); stty echo icanon; printf '\\nMOTH_HELD_%s\\n' DONE\r")
        func wait(_ marker: String, _ remaining: Int, _ completion: @escaping (Bool)->Void) {
            if terminal.getTerminal().exportPlainText().components(separatedBy:"\n").contains(marker) { completion(true);return }
            guard remaining > 0 else { completion(false);return }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.05) { wait(marker,remaining-1,completion) }
        }
        wait("MOTH_HELD_READY",120) { ready in
            guard ready else { print("HELD_KEY_PTY_NOT_READY",terminal.getTerminal().exportPlainText());finish(["heldKeysReachPTY":false]);return }
            for (characters,code,flags,_) in cases {
                for index in 0..<12 {
                    let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:Double(index)/30,windowNumber:terminal.window!.windowNumber,context:nil,characters:characters,charactersIgnoringModifiers:characters,isARepeat:index > 0,keyCode:code)!
                    terminal.keyDown(with:event)
                }
            }
            wait("MOTH_HELD_DONE",120) { complete in
                let output = terminal.getTerminal().exportPlainText().components(separatedBy:.whitespacesAndNewlines).joined()
                if !complete || !output.contains(hex) { print("HELD_KEY_PTY",complete,"expected",hex,"actual",output) }
                finish(["heldKeysReachPTY":complete && output.contains(hex)])
            }
        }
    }
}

/// Exercise ordinary asynchronous display without using a capture barrier to
/// make the final frame current. Run only after asynchronous display is enabled.
private final class TerminalRendererQueueChecks {
    let app: App
    var pane: Pane!
    var window: NSWindow!
    var checks: [String:Bool] = [:]
    init(_ app: App) { self.app = app }

    func run() {
        var config = Configuration()
        config.background.animated = false; config.background.style = "solid"
        config.advanced.gpuAcceleration = true
        pane = Pane(config:config,start:false)
        window = NSWindow(contentRect:NSRect(x:120,y:120,width:720,height:380),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false; window.contentView = pane
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps:true)
        pane.layoutSubtreeIfNeeded()
        stream(0)
    }
    func stream(_ index: Int) {
        let before = pane.terminal.gpuFrameQueueStatistics["lastAcceptedNormalIdentifier"] ?? 0
        pane.terminal.feed(text:"\u{1b}[H\u{1b}[38;2;\(index%256);160;210mframe \(index): λ界 café 🦋\u{1b}[0m\u{1b}[K")
        if index < 80 {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.001) { self.stream(index+1) }
        } else {
            waitForNormal(after:before,label:"rendererQueueCompletesLatestOrdinaryFrame") {
                let stats = self.pane.terminal.gpuFrameQueueStatistics
                self.checks["rendererQueueBoundsActiveAndPending"] = stats["maximumActiveCount"] == 1 && (stats["maximumPendingCount"] ?? 2) <= 1
                self.checks["rendererQueueBoundsSnapshotBytes"] = (stats["maximumRetainedByteCount"] ?? UInt64.max) <= 96*1024*1024
                self.checks["rendererQueueReportsCompletionAge"] = (stats["lastCompletionAgeNanoseconds"] ?? 0) > 0
                let terminal = self.pane.terminal
                terminal.feed(text:"\u{1b}[2;3H")
                self.checks["rendererReusesTextForCursorMotion"] = terminal.renderGPUFrame()
                    && terminal.gpuFrameQueueStatistics["lastAcceptedNormalIdentifier"] == stats["lastAcceptedNormalIdentifier"]
                self.checks["rendererStillCapturesAfterCursorMotion"] = terminal.renderGPUFrame(waitForCompletion:true,offscreen:true)
                self.resize()
            }
        }
    }
    func waitForNormal(after previous: UInt64,label: String,done: @escaping () -> Void) {
        pane.terminal.needsDisplay = true; window.displayIfNeeded()
        let deadline = ProcessInfo.processInfo.systemUptime+5
        func poll() {
            let stats = pane.terminal.gpuFrameQueueStatistics
            let accepted = stats["lastAcceptedNormalIdentifier"] ?? 0
            let completed = stats["lastCompletedNormalIdentifier"] ?? 0
            if accepted > previous && completed == accepted {
                checks[label] = true; done(); return
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                print("Renderer normal-frame deadline",label,stats)
                checks[label] = false; done(); return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01,execute:poll)
        }
        poll()
    }
    func resize() {
        let before = pane.terminal.gpuFrameQueueStatistics["lastAcceptedNormalIdentifier"] ?? 0
        window.setContentSize(NSSize(width:830,height:420)); pane.layoutSubtreeIfNeeded()
        pane.terminal.feed(text:"\u{1b}[HRESIZED latest normal frame\u{1b}[K")
        waitForNormal(after:before,label:"rendererQueueRefreshesAfterResize") { self.toggle() }
    }
    func toggle() {
        pane.terminal.usesGPU = false
        checks["rendererQueueCanDisableGPU"] = !pane.terminal.renderGPUFrame()
        pane.terminal.feed(text:"\u{1b}[HGPU disabled and parser remains live\u{1b}[K")
        window.displayIfNeeded()
        pane.terminal.usesGPU = true
        let before = pane.terminal.gpuFrameQueueStatistics["lastAcceptedNormalIdentifier"] ?? 0
        pane.terminal.feed(text:"\u{1b}[HGPU reenabled latest normal frame\u{1b}[K")
        waitForNormal(after:before,label:"rendererQueueReenablesFreshOrdinaryFrames") { self.hideAndShow() }
    }
    func hideAndShow() {
        pane.terminal.invalidateRendererVisibility(); window.orderOut(nil)
        pane.terminal.feed(text:"\u{1b}[HHIDDEN UPDATE latest normal frame\u{1b}[K")
        checks["rendererQueueSkipsHiddenOrdinaryFrames"] = !pane.terminal.renderGPUFrame()
        DispatchQueue.main.asyncAfter(deadline:.now()+0.05) {
            self.pane.terminal.invalidateRendererVisibility()
            self.window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps:true)
            let before = self.pane.terminal.gpuFrameQueueStatistics["lastAcceptedNormalIdentifier"] ?? 0
            self.waitForNormal(after:before,label:"rendererQueueShowsLatestAfterHiddenUpdates") { self.detach() }
        }
    }
    func detach() {
        pane.terminal.invalidateRendererVisibility(); window.contentView = nil; window.orderOut(nil)
        checks["rendererQueueRejectsDetachedOrdinaryFrames"] = !pane.terminal.renderGPUFrame()
        let deadline = ProcessInfo.processInfo.systemUptime+5
        func poll() {
            let stats = pane.terminal.gpuFrameQueueStatistics
            if (stats["activeCount"] ?? 0) == 0 && (stats["pendingCount"] ?? 0) == 0 && (stats["retainedByteCount"] ?? 0) == 0 {
                checks["rendererQueueReleasesDetachedWork"] = true; finish(); return
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                checks["rendererQueueReleasesDetachedWork"] = false; finish(); return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01,execute:poll)
        }
        poll()
    }
    func finish() {
        pane.stop(); window.close(); app.windows.forEach { $0.stop() }
        let path = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:path))
        print(checks); exit(checks.values.allSatisfy { $0 } ? 0:1)
    }
}

private final class FeatureIntegrationChecks {
    let app: App
    var checks: [String:Bool] = [:]
    var probeShell = "Zsh"
    var inputMonitor: Any?
    var windows: [NSWindow] = []
    var panes: [Pane] = []
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("moth-features-"+UUID().uuidString)
    let historySentinel = "moth-saved-history-"+UUID().uuidString
    init(_ app: App) { self.app = app }
    func run() {
        terminalProtocolChecks(&checks)
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.keyUp]) { _ in nil }
        do {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            try "PROMPT='probe> '; export MOTH_STARTUP_SENTINEL=loaded\n".write(to:directory.appendingPathComponent(".zshrc"),atomically:true,encoding:.utf8)
            try "export MOTH_ENV_SENTINEL=loaded\n".write(to:directory.appendingPathComponent(".zshenv"),atomically:true,encoding:.utf8)
            try ": 1700000000:0;echo \(historySentinel)\n".write(to:directory.appendingPathComponent(".zsh_history"),atomically:true,encoding:.utf8)
            var config = Configuration(); config.shell = "/bin/zsh"; config.advanced.environment = ["HOME":directory.path,"ZDOTDIR":directory.path]; config.advanced.workingDirectory = directory.path
            let pane = Pane(config:config,start:true); panes.append(pane)
            let window = NSWindow(contentRect:NSRect(x:80,y:80,width:680,height:360),styleMask:[.titled],backing:.buffered,defer:false)
            window.contentView = pane; window.makeKeyAndOrderFront(nil); window.contentView?.layoutSubtreeIfNeeded(); windows.append(window)
            let notification = ShellView(frame:NSRect(x:0,y:0,width:600,height:200))
            var received: [String] = []
            notification.notificationHandler = { received.append($0.title+":"+$0.body) }
            notification.allowsDesktopNotifications = true
            notification.feed(text:"\u{1b}]777;notify;Build;Done;now\u{7}")
            checks["osc777ReachesNativeNotificationBridge"] = received == ["Build:Done;now"]
            notification.replayingSession = true
            notification.feed(text:"\u{1b}]777;notify;Old;Replay\u{7}")
            checks["notificationReplayDoesNotNotifyAgain"] = received.count == 1
            waitForPrompt(pane,remaining:100)
        } catch { checks["featureSetup"] = false; finish() }
    }
    func waitForPrompt(_ pane: Pane,remaining: Int) {
        if pane.terminal.getTerminal().shellState == .input {
            let historyProbe = probeShell == "Zsh" ? "; [[ $HISTFILE == $HOME/.zsh_history ]] && printf 'history-location-correct\\n'; fc -ln 1" : ""
            pane.terminal.sendUserText("printf 'sentinel:%s:%s\\n' \"$MOTH_STARTUP_SENTINEL\" \"$MOTH_ENV_SENTINEL\"\(historyProbe); false\r")
            waitForCommand(pane,remaining:100); return
        }
        guard remaining > 0 else { checks["automatic\(probeShell)IntegrationStarts"] = false; finish(); return }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { self.waitForPrompt(pane,remaining:remaining-1) }
    }
    func waitForCommand(_ pane: Pane,remaining: Int) {
        if let command = pane.terminal.getTerminal().shellCommands.last,command.exitCode != nil {
            checks["automatic\(probeShell)TracksExitStatus"] = command.exitCode == 1
            checks["automatic\(probeShell)PreservesUserStartup"] = pane.terminal.getTerminal().lastCommandOutput()?.contains("sentinel:loaded:loaded") == true
            if probeShell == "Zsh" {
                let output = pane.terminal.getTerminal().lastCommandOutput() ?? ""
                checks["automaticZshPreservesHistoryFile"] = output.contains("history-location-correct")
                checks["automaticZshLoadsExistingHistory"] = output.contains(historySentinel)
            }
            if checks["automatic\(probeShell)PreservesUserStartup"] != true {
                print("SHELL_STARTUP_PROBE",probeShell,"command",command.command,"output",pane.terminal.getTerminal().lastCommandOutput() ?? "<unavailable>","screen",pane.terminal.getTerminal().exportPlainText())
            }
            checks["automatic\(probeShell)TracksWorkingDirectory"] = command.directory?.contains(directory.path) == true
            if pane.terminal.getTerminal().shellCommands.count == 1 {
                pane.terminal.sendUserText("true\r")
                waitForSecondCommand(pane,remaining:100); return
            }
            gpuChecks(); return
        }
        guard remaining > 0 else { checks["automatic\(probeShell)CompletesCommand"] = false; finish(); return }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { self.waitForCommand(pane,remaining:remaining-1) }
    }
    func waitForSecondCommand(_ pane: Pane,remaining: Int) {
        if pane.terminal.getTerminal().shellCommands.count == 2,pane.terminal.getTerminal().shellCommands.last?.exitCode == 0 {
            checks["automatic\(probeShell)TracksSubsequentCommands"] = true
            if probeShell == "Zsh" { startBashProbe() } else { gpuChecks() }; return
        }
        guard remaining > 0 else { checks["automatic\(probeShell)TracksSubsequentCommands"] = false; finish(); return }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { self.waitForSecondCommand(pane,remaining:remaining-1) }
    }
    func startBashProbe() {
        probeShell = "Bash"
        try? "export MOTH_STARTUP_SENTINEL=loaded; export MOTH_ENV_SENTINEL=loaded; PS1='probe> '\n".write(to:directory.appendingPathComponent(".bash_profile"),atomically:true,encoding:.utf8)
        var config = Configuration(); config.shell = "/bin/bash"; config.advanced.environment = ["HOME":directory.path]
        config.advanced.workingDirectory = directory.path
        let pane = Pane(config:config,start:true); panes.append(pane)
        waitForPrompt(pane,remaining:100)
    }
    func gpuMatchesReference(_ terminal: ShellView,label: String,offscreen: Bool = false) -> Bool {
        guard let image = terminal.gpuFrameImage(offscreen:offscreen) else { return false }
        let bitmap = NSBitmapImageRep(cgImage:image)
        guard let context = CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:image.width*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext:context,flipped:false)
        context.scaleBy(x:CGFloat(image.width)/terminal.bounds.width,y:CGFloat(image.height)/terminal.bounds.height)
        terminal.draw(terminal.bounds); NSGraphicsContext.restoreGraphicsState()
        guard let referenceImage = context.makeImage() else { return false }
        let reference = NSBitmapImageRep(cgImage:referenceImage)
        var difference: Double = 0,samples = 0,mismatched = 0,pixels = 0
        for y in stride(from:0,to:image.height,by:3) { for x in stride(from:0,to:image.width,by:3) {
            if let a = bitmap.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB),let b = reference.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB) {
                if max(a.alphaComponent,b.alphaComponent) < 0.01 { continue }
                let errors = [abs(a.redComponent*a.alphaComponent-b.redComponent*b.alphaComponent),abs(a.greenComponent*a.alphaComponent-b.greenComponent*b.alphaComponent),abs(a.blueComponent*a.alphaComponent-b.blueComponent*b.alphaComponent),abs(a.alphaComponent-b.alphaComponent)]
                difference += Double(errors.reduce(0,+)); samples += 4; pixels += 1
                if errors.max()! > 0.04 { mismatched += 1 }
            }
        } }
        print("GPU reference",label,"error",difference/Double(max(samples,1)),"samples",samples,"mismatchFraction",Double(mismatched)/Double(max(pixels,1)))
        let result = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!).deletingLastPathComponent()
        try? bitmap.representation(using:.png,properties:[:])?.write(to:result.appendingPathComponent("TerminalMetal-"+label+".png"))
        try? reference.representation(using:.png,properties:[:])?.write(to:result.appendingPathComponent("TerminalReference-"+label+".png"))
        return samples > 300 && difference/Double(samples) < 0.003 && Double(mismatched)/Double(max(pixels,1)) < 0.005
    }
    func gpuShapeCacheChecks(_ terminal: ShellView,configuration: Configuration) {
        let originalFont = terminal.font
        defer {
            terminal.font = originalFont
            terminal.configureTypography(lineHeight:configuration.typography.lineHeight,characterSpacing:configuration.typography.characterSpacing,
                                         ligatures:configuration.typography.ligatures,useBold:configuration.typography.useBold,
                                         useItalic:configuration.typography.useItalic,antialias:configuration.typography.antialias)
        }
        let repeated = "Repeated λ界 café → 🦋 text"
        func checkRepeated(_ label: String) -> Bool {
            terminal.getTerminal().resetFromHost()
            let hits = terminal.gpuShapeCacheHits,shaped = terminal.gpuShapedSegments
            terminal.feed(text:repeated+"\r\n"+repeated)
            return gpuMatchesReference(terminal,label:label) && terminal.gpuShapeCacheHits > hits && terminal.gpuShapedSegments > shaped
        }
        checks["terminalMetalShapeTemplatesReuseDefaultFont"] = checkRepeated("shape-default")
        var menlo = configuration; menlo.fontName = "Menlo-Regular"; menlo.fontSize = 14
        terminal.font = FontTypography.font(menlo)
        checks["terminalMetalShapeTemplatesReuseMenlo"] = checkRepeated("shape-menlo")

        terminal.getTerminal().resetFromHost()
        let recolored = String(String(repeating:"Recolor 0123456789 -> != ",count:terminal.getTerminal().cols).prefix(terminal.getTerminal().cols))
        terminal.feed(text:"\u{1b}[31m"+recolored)
        _ = terminal.gpuFrameImage()
        let colorHits = terminal.gpuShapeCacheHits
        terminal.feed(text:"\r\u{1b}[32m"+recolored)
        checks["terminalMetalShapeTemplatesRepaintUniformColors"] = gpuMatchesReference(terminal,label:"shape-recolor") && terminal.gpuShapeCacheHits > colorHits

        terminal.getTerminal().resetFromHost()
        let styled = "ffi -> != 界 e\u{301} 🦋\u{1b}[0m plain\u{1b}[K"
        terminal.feed(text:"\u{1b}[4;31;44m"+styled)
        _ = terminal.gpuFrameImage()
        let splitHits = terminal.gpuShapeCacheHits
        terminal.feed(text:"\r\u{1b}[4;32;45m"+styled)
        checks["terminalMetalShapeTemplatesRepaintStyledUnicode"] = gpuMatchesReference(terminal,label:"shape-styled-recolor") && terminal.gpuShapeCacheHits > splitHits

        terminal.getTerminal().resetFromHost()
        terminal.feed(text:"Arabic: العربية لا لأ نَمُوذَج\r\nHebrew: שלום עולם abc\r\nIndic: नमस्ते कक्षा क्षि\r\nPairs: AV To fi ffi -> != ===\r\nEmoji: 🦋 👩‍💻 🧑🏽‍🚀 ❤️ ☀︎ e\u{301}")
        checks["terminalMetalExactShapeTemplatesPreserveComplexContexts"] = gpuMatchesReference(terminal,label:"shape-contexts")
        terminal.selectAll(nil)
        checks["terminalMetalShapeTemplatesPreserveContextSelection"] = gpuMatchesReference(terminal,label:"shape-context-selection")
        terminal.selectNone()

        let tallEmoji = "🦋 👩‍💻 🧑🏽‍🚀 ❤️"
        terminal.getTerminal().resetFromHost()
        terminal.feed(text:"Above tall emoji\r\n"+tallEmoji+"\r\nBelow tall emoji")
        checks["terminalMetalSmallFontEmojiOverhangMatchesPixels"] = gpuMatchesReference(terminal,label:"emoji-overhang")
        terminal.feed(text:"\u{1b}[1;12Hchanged")
        let adjacentEdit = gpuMatchesReference(terminal,label:"emoji-overhang-adjacent-edit")
        terminal.feed(text:"\u{1b}[2;1Hreplaced\u{1b}[K")
        checks["terminalMetalEmojiOverhangClearsOnSparseOverwrite"] = adjacentEdit && gpuMatchesReference(terminal,label:"emoji-overhang-overwrite")

        terminal.getTerminal().resetFromHost()
        terminal.feed(text:"\u{1b}[1;1H"+tallEmoji+"\u{1b}[\(terminal.getTerminal().rows);1H"+tallEmoji)
        checks["terminalMetalViewportEdgeEmojiOverhangMatchesPixels"] = gpuMatchesReference(terminal,label:"emoji-overhang-viewport-edges")
        terminal.selectAll(nil)
        checks["terminalMetalEmojiOverhangSelectionMatchesPixels"] = gpuMatchesReference(terminal,label:"emoji-overhang-selection")
        terminal.selectNone()

        terminal.getTerminal().resetFromHost()
        terminal.feed(text:(0..<(terminal.getTerminal().rows+6)).map { "row \($0): "+tallEmoji+"\r\n" }.joined())
        _ = terminal.gpuFrameImage()
        terminal.scrollUp(lines:2)
        let scrolledUp = gpuMatchesReference(terminal,label:"emoji-overhang-scroll-up")
        terminal.scrollDown(lines:1)
        checks["terminalMetalCachedEmojiOverhangSurvivesScrolling"] = scrolledUp && gpuMatchesReference(terminal,label:"emoji-overhang-scroll-down")

        let originalViewportSize = terminal.frame.size
        terminal.resize(cols:terminal.getTerminal().cols,rows:8)
        terminal.setFrameSize(NSSize(width:originalViewportSize.width,height:terminal.getOptimalFrameSize().height))
        terminal.getTerminal().resetFromHost()
        let exactRows = terminal.getTerminal().rows
        terminal.feed(text:(0..<(exactRows+3)).map { index in
            (index == 2 ? "Exact-height viewport" : index == exactRows+2 ? tallEmoji : "")+"\r\n"
        }.joined())
        terminal.scrollDown(lines:exactRows+3)
        terminal.scrollUp(lines:2)
        checks["terminalMetalOffscreenRowOverhangReachesExactViewport"] = exactRows == 8 && terminal.getTerminal().getTopVisibleRow() == 2 && abs(terminal.bounds.height-terminal.getOptimalFrameSize().height) < 0.001 && gpuMatchesReference(terminal,label:"emoji-overhang-offscreen-row")
        terminal.setFrameSize(originalViewportSize)

        var featured = configuration
        featured.fontName = "JetBrainsMonoNFM-Regular"; featured.typography.ligatures = true; featured.typography.features["zero"] = 1
        terminal.font = FontTypography.font(featured)
        terminal.configureTypography(lineHeight:1,characterSpacing:0,ligatures:true,useBold:true,useItalic:true,antialias:true)
        terminal.getTerminal().resetFromHost()
        terminal.feed(text:"Features: 0O 1lI -> != === ffi\r\n\u{1b}[1;3mBold italic: 0O -> !=\u{1b}[0m\r\nFeatures: 0O 1lI -> != === ffi")
        checks["terminalMetalExactShapeTemplatesPreserveFontFeatures"] = gpuMatchesReference(terminal,label:"shape-font-features")
    }
    func gpuFrozenPaintChecks(_ terminal: ShellView,configuration: Configuration) {
        let originalFont = terminal.font,originalForeground = terminal.nativeForegroundColor
        let originalSize = terminal.frame.size
        defer {
            terminal.setFrameSize(originalSize); terminal.nativeForegroundColor = originalForeground
            terminal.font = originalFont
            terminal.configureTypography(lineHeight:configuration.typography.lineHeight,characterSpacing:configuration.typography.characterSpacing,
                                         ligatures:configuration.typography.ligatures,useBold:configuration.typography.useBold,
                                         useItalic:configuration.typography.useItalic,antialias:configuration.typography.antialias)
        }
        var config = configuration
        config.fontName = "Menlo-Regular"; config.fontSize = 14; config.typography.ligatures = true
        terminal.font = FontTypography.font(config)
        terminal.configureTypography(lineHeight:1,characterSpacing:0,ligatures:true,useBold:true,useItalic:true,antialias:true)
        let fixed = NSColor(srgbRed:CGFloat(51)/255,green:CGFloat(102)/255,blue:CGFloat(179)/255,alpha:1)
        let dynamic = NSColor(name:NSColor.Name("MothFrozenPaintCheck"),dynamicProvider:{ _ in fixed })
        let sameColor = "\u{1b}[38;2;51;102;179m"
        let tall = "🦋 👩‍💻 🧑🏽‍🚀 ❤️"
        let pair = "\u{1b}[0mf"+sameColor+"i fi ffi العربية "+tall+"\u{1b}[0m"
        terminal.getTerminal().resetFromHost(); terminal.nativeForegroundColor = dynamic
        terminal.feed(text:"Above original paint contexts\r\n"+pair+"\r\n\u{1b}[4m🦋\u{1b}[0m "+String(repeating:"plain suffix ",count:12))
        checks["terminalMetalFrozenPaintKeepsOriginalGlyphContexts"] = gpuMatchesReference(terminal,label:"frozen-paint-contexts")
        terminal.selectAll(nil)
        checks["terminalMetalFrozenPaintSelectionMatchesPixels"] = gpuMatchesReference(terminal,label:"frozen-paint-selection")
        terminal.selectNone()
        terminal.resize(cols:terminal.getTerminal().cols,rows:8)
        terminal.setFrameSize(NSSize(width:originalSize.width,height:terminal.getOptimalFrameSize().height))
        terminal.getTerminal().resetFromHost(); terminal.nativeForegroundColor = dynamic
        let rows = terminal.getTerminal().rows
        terminal.feed(text:(0..<(rows+3)).map { index in
            (index == 2 ? "Original paint edge" : index == rows+2 ? pair : "")+"\r\n"
        }.joined())
        terminal.scrollDown(lines:rows+3); terminal.scrollUp(lines:2)
        checks["terminalMetalFrozenPaintKeepsOffscreenOverhang"] = rows == 8 && terminal.getTerminal().getTopVisibleRow() == 2 && gpuMatchesReference(terminal,label:"frozen-paint-offscreen-row")
    }
    func gpuChecks() {
        var config = Configuration(); config.background.animated = false
        let pane = Pane(config:config,start:false); panes.append(pane)
        let window = NSWindow(contentRect:NSRect(x:120,y:120,width:640,height:320),styleMask:[.titled],backing:.buffered,defer:false)
        window.contentView = pane; window.makeKeyAndOrderFront(nil); windows.append(window)
        pane.terminal.feed(text:"\u{1b}[38;2;255;80;20mMetal output -> != ===\u{1b}[0m\r\nUnicode: 日本語 👩‍💻\r\n\u{1b}[4:3;58:2::255:0:0mCurly underline\u{1b}[0m")
        DispatchQueue.main.asyncAfter(deadline:.now()+0.3) {
            let terminal = pane.terminal
            checksGPU: do {
                self.checks["terminalUsesMetalDuringNormalDisplay"] = terminal.gpuPresentedFrames > 0
                guard let image = terminal.gpuFrameImage() else { self.checks["terminalMetalFrameRendered"] = false; break checksGPU }
                self.checks["terminalMetalFrameRendered"] = terminal.gpuPresentedFrames > 0
                let count = terminal.gpuRasterizedRows
                _ = terminal.gpuFrameImage()
                self.checks["terminalMetalReusesUnchangedRows"] = terminal.gpuRasterizedRows == count
                _ = image
                self.checks["terminalMetalMatchesReferencePixels"] = self.gpuMatchesReference(terminal,label:"text")
                terminal.selectAll(nil)
                self.checks["terminalMetalSelectionInvalidatesCachedRows"] = self.gpuMatchesReference(terminal,label:"selection")
                terminal.selectNone()
                terminal.feed(text:"\u{1b}[H\u{1b}[32mCHANGED\u{1b}[K\u{1b}[0m")
                self.checks["terminalMetalEditsInvalidateCachedRows"] = self.gpuMatchesReference(terminal,label:"edit")
                terminal.getTerminal().resetFromHost()
                terminal.feed(text:(1...5).map { "\u{1b}[4:\($0);58:2::10:180:240;38;2;220;80;40mStyle \($0) -> != 界 e\u{301}\u{1b}[0m\r\n" }.joined())
                self.checks["terminalMetalAllUnderlineStylesMatchPixels"] = self.gpuMatchesReference(terminal,label:"styles")
                let underlineFont = terminal.font
                for fontName in ["WumpusMonoPro-Regular","JetBrainsMonoNFM-Regular"] {
                    var underlineConfig = config
                    underlineConfig.fontName = fontName
                    underlineConfig.fontSize = 19
                    underlineConfig.typography.ligatures = true
                    terminal.font = FontTypography.font(underlineConfig)
                    terminal.configureTypography(lineHeight:1,characterSpacing:0,ligatures:true,useBold:true,useItalic:true,antialias:true)
                    terminal.getTerminal().resetFromHost()
                    terminal.feed(text:(1...5).map { "\u{1b}[4:\($0)mffi -> != === 界 e\u{301} \u{1b}[31mffi -> != ===\u{1b}[0m\r\n" }.joined())
                    self.checks["terminalMetalLigatureUnderlinesMatchPixels-\(fontName)"] = self.gpuMatchesReference(terminal,label:"ligature-underlines-\(fontName)")
                }
                terminal.font = underlineFont
                terminal.configureTypography(lineHeight:config.typography.lineHeight,characterSpacing:config.typography.characterSpacing,
                                             ligatures:config.typography.ligatures,useBold:config.typography.useBold,
                                             useItalic:config.typography.useItalic,antialias:config.typography.antialias)
                terminal.getTerminal().resetFromHost()
                terminal.feed(text:"\u{1b}[31mReused -> != 界 e\u{301}")
                _ = terminal.gpuFrameImage()
                let masks = terminal.gpuRasterizedMasks
                terminal.feed(text:"\r\u{1b}[32mReused -> != 界 e\u{301}")
                self.checks["terminalMetalRecolorsCachedGlyphMasks"] = self.gpuMatchesReference(terminal,label:"recolor") && terminal.gpuRasterizedMasks == masks
                terminal.getTerminal().resetFromHost()
                terminal.feed(text:(0..<50).map { "row \($0) 日本語 -> != e\u{301}\r\n" }.joined())
                terminal.scrollUp(lines:7)
                self.checks["terminalMetalScrolledGlyphCommandsMatchPixels"] = self.gpuMatchesReference(terminal,label:"scroll")
                terminal.getTerminal().resetFromHost()
                terminal.feed(text:"Emoji: 👩‍💻 🧑🏽‍🚀 ❤️ 🦋\r\nMore: 界👩‍👩‍👧‍👦 e\u{301}🏳️‍🌈")
                self.checks["terminalMetalColorEmojiMatchPixels"] = self.gpuMatchesReference(terminal,label:"emoji")
                let presented = terminal.gpuPresentedFrames
                self.checks["terminalMetalOffscreenCompletesWithoutPresenting"] = self.gpuMatchesReference(terminal,label:"offscreen",offscreen:true) && terminal.gpuPresentedFrames == presented
                self.gpuShapeCacheChecks(terminal,configuration:config)
                self.gpuFrozenPaintChecks(terminal,configuration:config)
                let originalFont = terminal.font
                terminal.font = .monospacedSystemFont(ofSize:19,weight:.regular)
                self.checks["terminalMetalFontChangesInvalidateMasks"] = self.gpuMatchesReference(terminal,label:"font")
                terminal.font = .monospacedSystemFont(ofSize:36,weight:.regular)
                let growths = terminal.gpuAtlasGrowths
                let rows = max(1,terminal.getTerminal().rows-1),columns = max(1,terminal.getTerminal().cols/2-1)
                var firstStress = ""
                for pass in 0..<6 {
                    var text = ""
                    for row in 0..<rows {
                        for column in 0..<columns { text.unicodeScalars.append(UnicodeScalar(0x4E00+pass*256+row*columns+column)!) }
                        text += "\r\n"
                    }
                    if pass == 0 { firstStress = text }
                    terminal.feed(text:"\u{1b}[H\u{1b}[2J"+text)
                    _ = terminal.gpuFrameImage(offscreen:true)
                }
                terminal.feed(text:"\u{1b}[H\u{1b}[2J"+firstStress)
                self.checks["terminalMetalAtlasGrowthPreservesCachedGlyphs"] = terminal.gpuAtlasGrowths > growths && self.gpuMatchesReference(terminal,label:"atlas-growth",offscreen:true)
                terminal.font = originalFont
                window.setContentSize(NSSize(width:2600,height:320)); pane.layoutSubtreeIfNeeded()
                terminal.getTerminal().resetFromHost()
                terminal.feed(text:String(repeating:"WideText",count:30))
                self.checks["terminalMetalWideRunsMatchPixels"] = self.gpuMatchesReference(terminal,label:"wide")
                let rasterized = terminal.gpuRasterizedRows
                terminal.feed(text:"\r\u{1b}[4:3m"+String(repeating:"WideText",count:30))
                self.checks["terminalMetalOversizedUnderlineFallsBackCompletely"] = self.gpuMatchesReference(terminal,label:"wide-underline") && terminal.gpuRasterizedRows > rasterized
                window.setContentSize(NSSize(width:640,height:320)); pane.layoutSubtreeIfNeeded()
                window.setContentSize(NSSize(width:640,height:333)); pane.layoutSubtreeIfNeeded()
                let originalBackground = terminal.nativeBackgroundColor
                terminal.nativeBackgroundColor = NSColor(srgbRed:0.12,green:0.15,blue:0.2,alpha:1)
                terminal.getTerminal().resetFromHost(); terminal.feed(text:"Bottom gap: 界 e\u{301}")
                self.checks["terminalMetalFillsPartialBottomRow"] = self.gpuMatchesReference(terminal,label:"bottom-gap")
                terminal.nativeBackgroundColor = originalBackground
                window.setContentSize(NSSize(width:640,height:320)); pane.layoutSubtreeIfNeeded()
                terminal.configureTypography(lineHeight:1,characterSpacing:0,ligatures:true,useBold:true,useItalic:true,antialias:false)
                terminal.getTerminal().resetFromHost(); terminal.feed(text:"\u{1b}[4:3mAntialias off: 界 e\u{301} != 👩‍💻")
                self.checks["terminalMetalAntialiasToggleMatchesPixels"] = self.gpuMatchesReference(terminal,label:"antialias-off")
                terminal.configureTypography(lineHeight:1,characterSpacing:0,ligatures:config.typography.ligatures,useBold:true,useItalic:true,antialias:true)
                terminal.getTerminal().resetFromHost()
                terminal.feed(text:"\u{1b}Pq\"1;1;240;60#0;2;100;50;10"+String(repeating:"#0!240~-",count:10)+"\u{1b}\\\r\nimage complete")
                self.checks["terminalMetalImagesMatchReferencePixels"] = self.gpuMatchesReference(terminal,label:"sixel")
                terminal.usesGPU = false
                self.checks["terminalMetalCanBeDisabled"] = !terminal.renderGPUFrame()
                terminal.usesGPU = true
                self.checks["terminalMetalCanBeReenabled"] = self.gpuMatchesReference(terminal,label:"reenabled")
            }
            self.dropDownChecks()
        }
    }
    @MainActor func previewDropDown() async {
        func wait(_ milliseconds: UInt64) async {
            try? await Task.sleep(nanoseconds:milliseconds*1_000_000)
        }
        do {
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            let url = directory.appendingPathComponent("old.toml")
            try "[dropDown]\nheight = 0.42 # custom\n".write(to:url,atomically:true,encoding:.utf8)
            var saved = try Configuration.load(from:url)
            checks["dropDownDefaults"] = saved.dropDown.animate && saved.dropDown.animation == "slide" && saved.dropDown.direction == "top" && saved.dropDown.speed == 1
            saved.dropDown.animate = false
            saved.dropDown.animation = "powerDown"
            saved.dropDown.direction = "right"
            saved.dropDown.speed = 1.4
            try Configuration.save(saved,to:url)
            let loaded = try Configuration.load(from:url).dropDown
            let text = try String(contentsOf:url,encoding:.utf8)
            checks["dropDownRoundTrip"] = !loaded.animate && loaded.animation == "powerDown" && loaded.speed == 1.4 && loaded.direction == "right" && loaded.height == 0.42 && text.contains("# custom")
            try "[dropDown]\nanimation = \"blackHole\"\nheight = 0.42\n".write(to:url,atomically:true,encoding:.utf8)
            let migrated = try Configuration.load(from:url).dropDown
            checks["retiredDropDownAnimation"] = migrated.animation == "slide" && migrated.height == 0.42
            saved.dropDown.speed = 0
            checks["rejectZeroSpeed"] = (try? saved.validate()) == nil
            saved.dropDown.speed = 1
            saved.dropDown.direction = "centre"
            checks["rejectBadDirection"] = (try? saved.validate()) == nil
            saved.dropDown.direction = "top"
            saved.dropDown.animation = "other"
            checks["rejectBadAnimation"] = (try? saved.validate()) == nil
        } catch { checks["dropDownConfiguration"] = false; print(error) }

        let panel = AppearancePanel(application:app)
        app.appearancePanel = panel
        panel.refresh()
        if let button = panel.fields["dropDown.animate"] as? NSButton,
           let style = panel.fields["dropDown.animation"] as? NSPopUpButton,
           let menu = panel.fields["dropDown.direction"] as? NSPopUpButton,
           let slider = panel.fields["dropDown.speed"] as? NSSlider {
            button.performClick(nil)
            checks["disabledMotionControls"] = !menu.isEnabled && !slider.isEnabled && !style.isEnabled
            button.performClick(nil)
            checks["enabledMotionControls"] = menu.isEnabled && slider.isEnabled && menu.numberOfItems == 4 &&
                style.isEnabled && style.numberOfItems == Configuration.DropDown.animations.count
            for (index,option) in Configuration.DropDown.animations.enumerated().reversed() {
                style.selectItem(at:index)
                style.sendAction(style.action,to:style.target)
                checks["style-"+option.1] = (try? Configuration.load().dropDown.animation) == option.1 &&
                    menu.isEnabled == ["slide","glide","fold"].contains(option.1) && slider.isEnabled
            }
        } else { checks["motionControls"] = false }
        app.appearancePanel = nil
        // Let the file watcher finish reloading the settings edited above.
        await wait(700)
        var config = Configuration()
        config.shell = "/bin/sh"
        config.advanced.loginShell = false
        config.advanced.environment = ["HOME":directory.path,"PS1":"moth $ "]
        config.advanced.workingDirectory = directory.path
        config.window.opacity = 0.65
        config.window.liquidGlass = true
        app.config = config
        let overlay = app.dropDownController
        let shared = CommandLine.arguments.contains("--preview-shared")
        if shared {
            overlay.adjacentDisplays = { screen in
                let frame = screen.frame
                return [frame.offsetBy(dx:0,dy:frame.height),frame.offsetBy(dx:0,dy:-frame.height),
                        frame.offsetBy(dx:-frame.width,dy:0),frame.offsetBy(dx:frame.width,dy:0)]
            }
        }
        if CommandLine.arguments.contains("--preview-60") { overlay.preferredRate = { _ in 60 } }
        let host = app.windows.first?.window
        let fullScreen = CommandLine.arguments.contains("--preview-full-screen")
        let autoHide = CommandLine.arguments.contains("--preview-auto-hide")
        let presentation = NSApp.presentationOptions
        if fullScreen {
            host?.toggleFullScreen(nil)
            await wait(1400)
            checks["hostFullScreen"] = host?.styleMask.contains(.fullScreen) == true
        } else if autoHide {
            NSApp.presentationOptions = [.autoHideMenuBar,.autoHideDock]
            await wait(800)
            checks["autoHidden"] = NSApp.currentSystemPresentationOptions.contains([.autoHideMenuBar,.autoHideDock])
        }
        print("Displays",NSScreen.screens.map { ($0.frame,$0.visibleFrame,$0.backingScaleFactor,$0.maximumFramesPerSecond) },
              "Reduce Motion",NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        for (_,direction) in Configuration.DropDown.directions {
            for scale: CGFloat in [1,2] {
                let screen = NSRect(x:-1440,y:100,width:1440,height:900)
                let target = NSRect(x:-1400,y:530,width:1400,height:445)
                let path = DropDownPath(target:target,screen:screen,direction:direction)
                let adjacent = [screen.offsetBy(dx:0,dy:screen.height),screen.offsetBy(dx:0,dy:-screen.height),
                                screen.offsetBy(dx:-screen.width,dy:0),screen.offsetBy(dx:screen.width,dy:0)]
                let blocked = adjacent.indices.filter { !path.isClear(of:[adjacent[$0]]) }
                checks["adjacent-"+direction] = blocked == [Configuration.DropDown.directions.firstIndex(where:{ $0.1 == direction })!]
                let samples = (0...120).map { path.origin(at:Double($0)/120,scale:scale) }
                let distances = samples.map { abs($0.x-target.minX)+abs($0.y-target.minY) }
                checks["geometry-\(direction)-\(scale)"] = !screen.intersects(path.hidden) && samples.last == target.origin &&
                    distances == distances.sorted(by:>) && abs(distances[60]*2-distances[0]) <= 1
            }
            app.config.dropDown.direction = direction
            app.config.window.liquidGlass = direction == "top" || direction == "right"
            app.config.window.opacity = direction == "left" ? 1 : 0.65
            overlay.controller?.applyAppearance()
            overlay.toggle()
            guard let controller = overlay.controller, let window = controller.window as? DropDownWindow else {
                checks["previewWindow"] = false; finish(); return
            }
            let terminal = controller.workspace.active.terminal
            let grid = terminal.getTerminal()
            let target = window.restingFrame ?? window.frame
            let rows = grid.rows, cols = grid.cols
            print("Start",direction,"active",NSApp.isActive,"key",window.isKeyWindow,"pending",controller.pendingInitialFocus)
            let animating = window.restingFrame != nil
            let display = window.screen?.frame ?? target
            var confined = true
            var translated = false
            var stable = true
            var times: [Double] = []
            window.frameSample = { time in
                times.append(time)
                if !display.contains(window.frame) { confined = false }
                if let layer = window.contentView?.superview?.layer, !CATransform3DIsIdentity(layer.sublayerTransform) {
                    translated = true
                }
                if window.frame.size != target.size || grid.rows != rows || grid.cols != cols { stable = false }
            }
            await wait(850)
            let pid = terminal.process.shellPid
            checks["reveal-"+direction] = window.frame == target && window.isKeyWindow && window.firstResponder === terminal && window.restingFrame == nil
            let gaps = zip(times.dropFirst(),times).map { ($0-$1)*1000 }
            print("Reveal",direction,"frames",times.count,"ms",gaps.reduce(0,+),"max gap",gaps.max() ?? 0,
                  "grid",cols,rows,"active",NSApp.isActive,"key",window.isKeyWindow,"focus",window.firstResponder === terminal,
                  "pending",controller.pendingInitialFocus,"on Space",window.isOnActiveSpace,"host key",host?.isKeyWindow == true)
            let elapsed = gaps.reduce(0,+)
            checks["timing-"+direction] = animating ? (times.count > 2 && (499...550).contains(elapsed)) : times.isEmpty
            times.removeAll()
            overlay.toggle()
            await wait(650)
            window.frameSample = nil
            print("Dismiss",direction,"frames",times.count,"max gap",zip(times.dropFirst(),times).map { ($0-$1)*1000 }.max() ?? 0)
            if shared && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                checks["confined-"+direction] = animating && confined && translated && !window.ignoresMouseEvents &&
                    CATransform3DIsIdentity(window.contentView?.superview?.layer?.sublayerTransform ?? CATransform3DIdentity)
            }
            checks["restoredMaterial-"+direction] = window.isOpaque == (controller.config.windowBackgroundOpacity == 1)
            checks["grid-"+direction] = stable
            checks["dismiss-"+direction] = !window.isVisible && window.frame == target && terminal.process.running && pid == terminal.process.shellPid
        }
        for speed in [0.5,2.0] {
            app.config.dropDown.speed = speed
            let expected = 500/speed
            overlay.toggle()
            let window = overlay.controller?.window as? DropDownWindow
            let animating = window?.restingFrame != nil
            var times: [Double] = []
            window?.frameSample = { times.append($0) }
            await wait(UInt64(expected)+180)
            window?.frameSample = nil
            let elapsed = ((times.last ?? 0)-(times.first ?? 0))*1000
            checks["speed-\(speed)"] = window?.restingFrame == nil && (!animating || abs(elapsed-expected)<50)
            overlay.hide()
            await wait(UInt64(expected)+180)
        }
        app.config.dropDown.speed = 1
        app.config.dropDown.direction = "top"
        overlay.toggle()
        await wait(240)
        let window = overlay.controller?.window
        let position = window?.frame
        overlay.toggle()
        checks["reversalContinuity"] = window?.frame == position
        await wait(90)
        for _ in 0..<9 { overlay.toggle(); await wait(30) }
        await wait(650)
        checks["interruptedReveal"] = window?.isKeyWindow == true && (window as? DropDownWindow)?.restingFrame == nil
        app.config.dropDown.animate = false
        overlay.toggle()
        checks["instantHide"] = window?.isVisible == false
        overlay.toggle()
        checks["instantShow"] = window?.isVisible == true && (window as? DropDownWindow)?.restingFrame == nil
        if let window, let screen = window.screen {
            let visible = screen.visibleFrame
            let custom = NSRect(x:visible.minX+40,y:visible.maxY-visible.height*0.72,
                                width:visible.width*0.75,height:visible.height*0.65)
            window.setFrame(custom,display:true)
            let resized = window.frame
            overlay.hide()
            overlay.toggle()
            checks["resizedFrameSurvivesToggle"] = window.frame == resized && resized.width < visible.width
            overlay.hide()
            app.config.dropDown.animate = true
            overlay.toggle()
            checks["slideTargetsResizedFrame"] = ((window as? DropDownWindow)?.restingFrame ?? window.frame) == resized
            await wait(650)
            checks["slideLandsAtResizedFrame"] = window.frame == resized
            app.config.dropDown.animate = false
            overlay.hide()
            app.config.dropDown.height = 0.55
            overlay.toggle()
            checks["heightChangeKeepsCustomWidth"] = window.frame.width == resized.width &&
                abs(window.frame.height - max(window.minSize.height,visible.height*0.55)) <= 1
        } else { checks["resizedFrameSurvivesToggle"] = false }
        overlay.hide()
        for (_,mode) in Configuration.DropDown.animations {
            app.config.dropDown.animate = true
            app.config.dropDown.animation = mode
            overlay.toggle()
            let target = (window as? DropDownWindow)?.restingFrame ?? window?.frame
            await wait(120)
            overlay.hide()
            await wait(60)
            overlay.toggle()
            await wait(650)
            checks["restored-"+mode] = window?.frame == target && window?.alphaValue == 1 &&
                window?.isVisible == true && (window as? DropDownWindow)?.restingFrame == nil &&
                CATransform3DIsIdentity(window?.contentView?.superview?.layer?.sublayerTransform ?? CATransform3DIdentity)
            overlay.hide()
            await wait(650)
            checks["dismissed-"+mode] = window?.isVisible == false && window?.frame == target && window?.alphaValue == 1
        }
        app.config.dropDown.animation = "slide"
        app.config.dropDown.animate = true
        overlay.toggle()
        await wait(160)
        app.config.dropDown.animate = false
        overlay.configure(app.config.dropDown)
        checks["disableDuringReveal"] = window?.isVisible == true && (window as? DropDownWindow)?.restingFrame == nil
        app.config.dropDown.animate = true
        overlay.hide()
        await wait(160)
        app.config.dropDown.animate = false
        overlay.configure(app.config.dropDown)
        checks["disableDuringDismiss"] = window?.isVisible == false && (window as? DropDownWindow)?.restingFrame == nil
        if fullScreen, host?.styleMask.contains(.fullScreen) == true {
            host?.toggleFullScreen(nil)
            await wait(1200)
        }
        if autoHide { NSApp.presentationOptions = presentation }
        finish()
    }

    func dropDownChecks() {
        var config = Configuration(); config.shell = "/bin/sh"; config.advanced.loginShell = false
        config.advanced.environment = ["HOME":directory.path,"PS1":"probe> "]
        config.advanced.workingDirectory = directory.path
        config.dropDown.animate = false
        config.dropDown.shortcut = "cmd+ctrl+alt+shift+`"; config.dropDown.enabled = true
        app.config = config
        app.dropDownController.configure(config.dropDown)
        checks["dropDownRegistersGlobalHotkey"] = app.dropDownController.hotkeyRegistered
        app.dropDownController.toggle()
        DispatchQueue.main.asyncAfter(deadline:.now()+0.3) {
            guard let controller = self.app.dropDownController.controller,let window = controller.window else { self.checks["dropDownCreatesWindow"] = false; self.finish(); return }
            let pid = controller.workspace.active.terminal.process.shellPid
            self.checks["dropDownShowsOverlay"] = window.isVisible && window.level == .floating && window.collectionBehavior.contains(.canJoinAllSpaces)
            self.app.dropDownController.toggle()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.3) {
                self.checks["dropDownHidesWithoutEndingShell"] = !window.isVisible && controller.workspace.active.terminal.process.running
                self.app.dropDownController.toggle()
                DispatchQueue.main.asyncAfter(deadline:.now()+0.3) {
                    self.checks["dropDownReusesShell"] = window.isVisible && controller.workspace.active.terminal.process.shellPid == pid
                    self.app.dropDownController.configure(Configuration.DropDown())
                    self.checks["dropDownUnregistersGlobalHotkey"] = !self.app.dropDownController.hotkeyRegistered
                    self.finish()
                }
            }
        }
    }
    func finish() {
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        panes.forEach { $0.stop() }; windows.forEach { $0.orderOut(nil) }; try? FileManager.default.removeItem(at:directory)
        let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!
        try? JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output))
        print(checks); app.windows.forEach { $0.stop() }; exit(checks.values.allSatisfy{$0} ? 0:1)
    }
}

private func terminalProtocolChecks(_ checks: inout [String:Bool]) {
    let view = DropCaptureView(frame:NSRect(x:0,y:0,width:640,height:400))
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    view.protocols.pasteboard = board
    let esc = "\u{1b}", st = "\u{1b}\\", csi = "\u{1b}[?"
    func osc(_ body: String) -> String { esc+"]"+body+st }
    func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
    func output() -> String {
        defer { view.sent.removeAll() }
        return String(decoding:view.sent,as:UTF8.self)
    }
    func feed(_ input: String) -> String {
        view.feed(text:input)
        return output()
    }
    let terminal = view.getTerminal()
    terminal.updateVisibility(true)
    checks["visibilityQueryDisabled"] = feed(csi+"2033$p"+csi+"998n") == csi+"2033;2$y"+csi+"999;1n"
    checks["visibilityRepeatedEnable"] = feed(csi+"2033h"+csi+"2033h") == String(repeating:csi+"999;1n",count:2)
    terminal.updateVisibility(false)
    terminal.updateVisibility(false)
    checks["visibilityDeduplicated"] = output() == csi+"999;2n"
    checks["visibilityModeEnabled"] = feed(csi+"2033$p"+csi+"2033l") == csi+"2033;1$y"
    terminal.updateVisibility(true)
    checks["visibilityDisabled"] = output().isEmpty
    checks["programStatusDetection"] = feed(osc("7501;?")) == osc("7501;"+ProgramStatus.capabilities)
    _ = feed(osc("7501;state=working:id=build:app=make")+osc("7501;state=blocked:id=build/test:kind=auth:progress=42:title="+b64("Tests")))
    let expectedStatus = "? "+localized("Authentication required")+" 42% make · Tests"
    checks["programStatusInherited"] = view.protocols.summary == expectedStatus
    _ = feed(osc("7501;state=error:id=build/test:msg="+b64("bad\ntext")))
    checks["programStatusInvalid"] = view.protocols.summary == expectedStatus
    _ = feed(osc("7501;state=clear:id=build"))
    checks["programStatusSubtree"] = view.protocols.summary == nil
    _ = feed(osc("7501;state=done:id=other")+osc("7501;state=working")+osc("133;A"))
    checks["programStatusPrompt"] = view.protocols.summary == "✓ other"
    _ = feed(osc("7501;state=working:progress=90:id=build")+osc("7501;state=working:id=build:title=VGVzdA"))
    checks["programStatusReplace"] = view.protocols.summary == "◷ Test"
    _ = feed(osc("7501;state=clear:id=a//b")+osc("7501;state=clear:id=a!")+osc("7501;state=clear:app="+String(repeating:"a",count:33)))
    checks["programStatusInvalidIDCannotClearRoot"] = view.protocols.summary == "◷ Test"
    _ = feed(esc+"[!p"+csi+"1049h"+csi+"1049l")
    checks["programStatusSurvivesSoftReset"] = view.protocols.summary == "◷ Test"
    let write = osc("5522;type=write:id=a")
    let part = "5522;type=wdata:mime="+b64("text/plain")+";"
    let finish = osc("5522;type=wdata")
    view.advanced.allowRemoteClipboard = false
    checks["clipboardWriteDenied"] = feed(write+finish) == osc("5522;type=write:status=EPERM:id=a")
    view.advanced.allowRemoteClipboard = true
    let alias = osc("5522;type=walias:mime="+b64("text/plain")+";"+b64("text/x-test"))
    let reply = feed(write+osc(part+"Y")+osc(part+"WJj")+alias+finish)
    checks["clipboardFragmentedWrite"] = reply == osc("5522;type=write:status=DONE:id=a") && board.string(forType:.string) == "abc"
    _ = feed(csi+"5522h")
    view.paste(view)
    let aliasPassword = output().components(separatedBy:":pw=").dropFirst().first?.components(separatedBy:st).first ?? ""
    let aliasRead = osc("5522;type=read:pw="+aliasPassword+":name="+b64("Paste event")+";"+b64("text/x-test"))
    checks["clipboardAlias"] = feed(aliasRead).contains(";YWJj"+st)
    _ = feed(csi+"5522l")
    checks["clipboardAtomicFailure"] = feed(write+osc(part+"YQ")+finish+finish) == osc("5522;type=write:status=EINVAL:id=a") && board.string(forType:.string) == "abc"
    checks["clipboardPrimary"] = feed(osc("5522;type=read:loc=primary;Lg==")) == osc("5522;type=read:status=ENOSYS")
    let read = "5522;type=read"
    checks["clipboardUnfocusedDenied"] = feed(osc(read+";"+b64("text/plain"))) == osc(read+":status=EPERM")
    checks["pasteModeDetection"] = feed(csi+"5522$p"+csi+"5522h"+csi+"5522$p") == csi+"5522;2$y"+csi+"5522;1$y"
    view.paste(view)
    let event = output()
    let password = event.components(separatedBy:":pw=").dropFirst().first?.components(separatedBy:st).first ?? ""
    let request = osc(read+":pw="+password+":name="+b64("Paste event")+";"+b64("text/plain"))
    checks["pasteGrantOnce"] = !password.isEmpty && feed(request).contains(";YWJj"+st) && feed(request) == osc(read+":status=EPERM")
    view.paste(view)
    let second = output().components(separatedBy:":pw=").dropFirst().first?.components(separatedBy:st).first ?? ""
    let bytes = Data((0..<4096).map { UInt8(truncatingIfNeeded:$0) })
    let binary = bytes.base64EncodedString()
    let payload = (bytes+Data([1,2])).base64EncodedString()
    let mime = b64("application/octet-stream")
    let binaryPart = "5522;type=wdata:mime="+mime+";"
    let firstChunk = osc(binaryPart+String(payload.prefix(5460)))
    let packets = write+osc(part+"YWJj")+firstChunk+osc(binaryPart+String(payload.dropFirst(5460)))+finish
    var offset = packets.startIndex
    var replies = ""
    while offset < packets.endIndex {
        let end = packets.index(offset,offsetBy:137,limitedBy:packets.endIndex) ?? packets.endIndex
        replies += feed(String(packets[offset..<end]))
        offset = end
    }
    checks["clipboardMultiFormat"] = replies == osc("5522;type=write:status=DONE:id=a") && board.string(forType:.string) == "abc"
    func binaryRead(_ token:String) -> String { osc(read+":pw="+token+":name="+b64("Paste event")+";"+mime) }
    checks["pasteGrantChange"] = feed(binaryRead(second)) == osc(read+":status=EPERM")
    view.paste(view)
    let third = output().components(separatedBy:":pw=").dropFirst().first?.components(separatedBy:st).first ?? ""
    let header = read+":status=DATA:mime="+mime+";"
    let expected = osc(read+":status=OK")+osc(header+binary)+osc(header+"AQI=")+osc(read+":status=DONE")
    checks["clipboardBinaryChunks"] = feed(binaryRead(third)) == expected
    checks["clipboardEchoIgnored"] = feed(expected).isEmpty
    if CommandLine.arguments.contains("--clipboard-limits") {
        let chunk = osc(binaryPart+String(repeating:"A",count:4096))
        for extra in 0...1 {
            let change = board.changeCount
            _ = feed(write)
            for _ in 0..<(64*1024*1024/3072) { _ = feed(chunk) }
            let tail = Data(count:64*1024*1024%3072+extra).base64EncodedString()
            let result = feed(osc(binaryPart+tail)+finish)
            if extra == 0 {
                checks["clipboardAtLimit"] = result == osc("5522;type=write:status=DONE:id=a") && board.changeCount != change
            } else {
                checks["clipboardOverLimit"] = result == osc("5522;type=write:status=EFBIG:id=a") && board.changeCount == change
            }
        }
    }
    _ = feed(csi+"5522l")
    checks["pasteModeDisabled"] = feed(csi+"5522$p") == csi+"5522;2$y"
    _ = feed(write+osc(part+"YWJj")+finish)
    view.readOnly = true
    let beforeWrite = board.changeCount
    _ = feed(write+finish)
    checks["clipboardReadOnly"] = board.changeCount == beforeWrite
    view.readOnly = false
    _ = feed(osc("72;t=a:i=7:m=1;text/")+osc("72;i=8;plain"))
    checks["dragMixedRoutes"] = !view.protocols.acceptsDrops
    checks["dragDetection"] = feed(osc("72;t=q:i=17")) == osc("72;t=q:i=17;")
    _ = feed(osc("72;t=a:i=5;text/plain"))
    _ = view.protocols.hover(board,at:.zero,copy:true)
    checks["dragHover"] = output().contains("72;t=m:i=5:")
    checks["dragReadBeforeDrop"] = feed(osc("72;t=r:x=1")) == osc("72;t=R:x=1:i=5;EPERM")
    _ = feed(osc("72;t=m:o=1;text/plain"))
    checks["dragDrop"] = view.protocols.drop(board,at:.zero) && output().contains("72;t=M:i=5:")
    checks["dragRead"] = feed(osc("72;t=r:x=1")).contains(":m=1;YWJj"+st)
    _ = feed(osc("72;t=r:o=1"))
    checks["dragRelease"] = feed(osc("72;t=r:x=1")).contains("EPERM")
    _ = view.protocols.hover(board,at:.zero,copy:true)
    _ = output()
    view.protocols.exit()
    checks["dragLeave"] = output().contains(":x=-1:y=-1;") && !view.protocols.drop(board,at:.zero)
    checks["dragOfferRequiresGesture"] = feed(osc("72;t=o:x=1:i=8")+osc("72;t=o:o=1;text/plain")) == osc("72;t=E:i=8;EPERM")
    _ = feed(csi+"5522h"+csi+"2033h"+esc+"c")
    checks["protocolReset"] = !view.protocols.acceptsDrops && view.protocols.summary == nil && !terminal.pasteEvents && feed(csi+"2033$p") == csi+"2033;2$y"
    view.replayingSession = true
    let change = board.changeCount
    checks["protocolReplay"] = feed(write+finish+osc("72;t=a")+osc("7501;state=error")).isEmpty && board.changeCount == change && !view.protocols.acceptsDrops && view.protocols.summary == nil
}
