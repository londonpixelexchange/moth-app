// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit

@available(macOS 26, *)
private final class WindowGlassEffect: NSGlassEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@available(macOS 26, *)
private final class WindowGlassView: NSView {
    let effect = WindowGlassEffect()
    let contentView: FlowBackgroundView

    init(content: FlowBackgroundView, size: NSSize) {
        contentView = content
        super.init(frame: NSRect(origin: .zero, size: size))
        effect.style = .regular
        effect.contentView = NSView()
        effect.autoresizingMask = [.width, .height]
        addSubview(effect)
        // Blend only the material. The terminal paints its own fixed palette and
        // must retain full text opacity even when the glass strength is zero.
        content.translatesAutoresizingMaskIntoConstraints = true
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        effect.frame = bounds; content.frame = bounds
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ config: Configuration) {
        effect.alphaValue = CGFloat(config.window.liquidGlassIntensity)
        // Native glass drops its colour treatment when the window resigns key.
        // FlowBackgroundView owns a tint overlay that remains visible during edits.
        effect.tintColor = nil
        updateCorners()
    }
    private func updateCorners() {
        effect.cornerRadius = window?.styleMask.contains(.fullScreen) == true ? 0 : 16
    }
    override func layout() {
        super.layout()
        effect.frame = bounds; contentView.frame = bounds
        updateCorners()
    }
}

extension TerminalWindowController {
    func applyWindowGlass() {
        guard #available(macOS 26, *), let window else { return }
        let enabled = config.usesLiquidGlass
        if let glass = window.contentView as? WindowGlassView, enabled {
            glass.apply(config)
            return
        }
        guard enabled != (window.contentView is WindowGlassView) else { return }
        let responder = window.firstResponder
        let size = window.contentView?.bounds.size ?? content.bounds.size
        content.removeFromSuperview()
        if enabled {
            let glass = WindowGlassView(content: content, size: size)
            window.contentView = glass
            glass.apply(config)
        } else {
            content.translatesAutoresizingMaskIntoConstraints = true
            content.autoresizingMask = [.width, .height]
            content.frame = NSRect(origin: .zero, size: size)
            window.contentView = content
        }
        window.contentView?.layoutSubtreeIfNeeded()
        if let responder { window.makeFirstResponder(responder) }
    }
}

extension NSWindow {
    var mothBackgroundView: FlowBackgroundView? {
        (windowController as? TerminalWindowController)?.content ?? contentView as? FlowBackgroundView
    }
}

enum WindowGlassChecks {
    static func run(_ app: App) {
        var checks: [String: Bool] = [:]
        SelfTest.windowGlassChecks(into: &checks)
        let saved = app.config
        app.config.window.liquidGlass = true
        app.config.window.opacity = 0.25
        app.config.background.style = "solid"
        app.config.closeConfirmation.enabled = false
        let controller = TerminalWindowController(application: app)
        app.windows.append(controller)
        controller.presentAndFocus()
        let window = controller.window!
        let terminal = controller.workspace.active.terminal
        window.makeFirstResponder(terminal)
        window.setContentSize(NSSize(width: 900, height: 580))
        window.contentView?.layoutSubtreeIfNeeded()
        checks["liquidGlassKeepsBackgroundLookup"] = window.mothBackgroundView === controller.content
        checks["liquidGlassKeepsKeyboardFocus"] = window.firstResponder === terminal
        checks["liquidGlassFillsWindow"] = abs(controller.content.bounds.width - 900) < 1 && abs(controller.content.bounds.height - 580) < 1
        if #available(macOS 26, *) {
            let glass = window.contentView as? WindowGlassView
            checks["liquidGlassUsesNativeContainer"] = app.config.usesLiquidGlass ? glass?.contentView === controller.content && glass?.effect is NSGlassEffectView : glass == nil
            checks["liquidGlassAvoidsDoubleFrosting"] = !app.config.usesLiquidGlass || controller.content.frost.isHidden
        }
        app.config.window.glassIntensity = 0.4
        app.config.window.glassTintColor = "CC6699"
        app.config.window.glassTintStrength = 0.35
        controller.applyAppearance()
        if #available(macOS 26, *), app.config.usesLiquidGlass {
            let glass = window.contentView as? WindowGlassView
            checks["liquidGlassIntensityUpdatesLive"] = abs((glass?.effect.alphaValue ?? -1) - 0.4) < 0.001
            checks["liquidGlassTintUpdatesLive"] = controller.content.glassTintLayer.backgroundColor == NSColor.hex("CC6699").cgColor && abs(controller.content.glassTintLayer.opacity - 0.35) < 0.001
            checks["liquidGlassIntensityKeepsTextOpaque"] = controller.content.alphaValue == 1 && terminal.alphaValue == 1
            checks["liquidGlassDoesNotInterceptInput"] = glass?.effect.hitTest(.zero) == nil
        }
        app.config.window.glassIntensity = 0
        controller.applyAppearance()
        checks["zeroGlassIntensityRemovesMaterial"] = window.contentView === controller.content && controller.content.frost.isHidden
        app.config.window.glassIntensity = 0.4
        controller.applyAppearance()
        let fixture = Configuration.url.deletingLastPathComponent().appendingPathComponent("liquid-glass.toml")
        do {
            try Configuration.save(app.config, to: fixture)
            let loaded = try Configuration.load(from: fixture)
            checks["liquidGlassConfigRoundTrips"] = loaded.window.liquidGlass && loaded.window.liquidGlassIntensity == 0.4 && loaded.window.glassTintColor == "CC6699" && loaded.window.glassTintStrength == 0.35
        } catch { checks["liquidGlassConfigRoundTrips"] = false }
        app.config.window.liquidGlass = false
        controller.applyAppearance()
        checks["liquidGlassCanBeDisabled"] = window.contentView === controller.content && window.firstResponder === terminal
        app.config.window.liquidGlass = true
        controller.applyAppearance()
        checks["liquidGlassCanBeReenabled"] = window.firstResponder === terminal && window.mothBackgroundView === controller.content
        app.config.window.glassMode = "frosted"
        controller.applyAppearance()
        checks["glassStylesAreMutuallyExclusive"] = app.config.window.frosted && !app.config.window.liquidGlass && window.contentView === controller.content
        checks["frostedGlassHasTint"] = abs(controller.content.glassTintLayer.opacity - 0.35) < 0.001
        app.config.window.glassMode = "liquid"
        checks["selectingLiquidGlassClearsFrosting"] = app.config.window.liquidGlass && !app.config.window.frosted
        app.config.window.glassMode = "clear"
        checks["selectingClearDisablesBothEffects"] = !app.config.window.liquidGlass && !app.config.window.frosted
        var invalid = app.config
        invalid.window.liquidGlassIntensity = .nan
        do { try invalid.validate(); checks["invalidGlassIntensityRejected"] = false } catch { checks["invalidGlassIntensityRejected"] = true }
        invalid = app.config; invalid.window.glassTintColor = "invalid"
        do { try invalid.validate(); checks["invalidGlassTintRejected"] = false } catch { checks["invalidGlassTintRejected"] = true }
        app.config = saved
        let output = ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!
        try! JSONSerialization.data(withJSONObject: checks, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: output))
        print(checks)
        app.windows.forEach { $0.stop() }
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
}


/// Exercise live drawable presentation while installing and removing window glass.
final class WindowGlassMotionChecks {
    let app: App
    var checks: [String: Bool] = [:]
    var controller: TerminalWindowController!
    var phase = 0
    let modes = ["clear", "liquid", "liquid", "frosted", "liquid", "liquid"]
    init(_ app: App) { self.app = app }
    func run() {
        app.config.background.style = "flow"
        app.config.background.animated = true
        app.config.background.intensity = 1
        app.config.background.speed = 3
        app.config.background.effectColors = ["FF2244", "2266FF", "22FF88"]
        app.config.window.opacity = 0.5
        app.config.window.glassTintStrength = 0
        app.config.window.glassIntensity = 1
        app.config.window.glassMode = "clear"
        app.config.closeConfirmation.enabled = false
        controller = TerminalWindowController(application: app)
        app.windows.append(controller)
        controller.presentAndFocus()
        step()
    }
    func step() {
        guard phase < modes.count else { finish(); return }
        let label = "\(phase)-\(modes[phase])"
        app.config.window.glassMode = modes[phase]
        app.config.window.opacity = phase == 2 || phase == 5 ? 0 : 0.5
        app.config.background.intensity = phase == 5 ? 0 : 1
        controller.applyAppearance()
        controller.window?.setContentSize(NSSize(width: phase >= 4 ? 980 : 800, height: 520))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let before = controller.content.presentedFrames
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            checks["motionPresentsFrames-" + label] = reduced || controller.content.presentedFrames > before + 3
            checks["motionRetainsBackgroundSize-" + label] = controller.content.backgroundSurface.bounds.size == controller.content.bounds.size
            print("GLASS_MOTION",label,"frames",controller.content.presentedFrames-before,"timer",controller.content.animationCount,"bounds",controller.content.bounds)
            if let index = CommandLine.arguments.firstIndex(of: "--glass-capture-directory"), index + 1 < CommandLine.arguments.count {
                let directory = URL(fileURLWithPath: CommandLine.arguments[index+1])
                let image = directory.appendingPathComponent(label+".png")
                let request = directory.appendingPathComponent("request.json")
                try? JSONSerialization.data(withJSONObject: ["windowID": controller.window!.windowNumber,"path": image.path]).write(to: request, options: .atomic)
                let deadline = Date().addingTimeInterval(10)
                while !FileManager.default.fileExists(atPath: image.path), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            }
            phase += 1
            step()
        }
    }
    func finish() {
        app.windows.forEach { $0.stop() }
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
        try! JSONSerialization.data(withJSONObject: checks, options: [.prettyPrinted,.sortedKeys]).write(to: output)
        print(checks)
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
}


final class WindowAppearanceChecks {
    let app: App
    var checks: [String: Bool] = [:]
    var picker: AppearancePanel!
    var controller: TerminalWindowController!
    init(_ app: App) { self.app = app }
    func run() {
        SelfTest.appearanceFeatureChecks(app: app, into: &checks)
        SelfTest.themeCatalogueChecks(app: app, into: &checks)
        colourOpacityChecks()
        app.config.background.style = "solid"
        app.config.window.glassMode = "liquid"
        app.config.window.opacity = 0
        app.config.window.glassTintColor = "FF3344"
        app.config.window.glassTintStrength = 0.1
        app.config.closeConfirmation.enabled = false
        controller = TerminalWindowController(application: app)
        app.windows.append(controller); controller.presentAndFocus()
        picker = AppearancePanel(application: app)
        app.appearancePanel = picker
        picker.tabs.selectTabViewItem(withIdentifier: "Window")
        picker.selectWindowSection(1)
        picker.showWindow(nil); picker.window?.makeKeyAndOrderFront(nil)
        checks["windowConsolidatesBackgroundAndGlass"] = picker.pages["Background"] == nil && picker.fields["background.style"] != nil && picker.windowSections.segmentCount == 3
        if let slider = picker.fields["window.glassTintStrength"] as? NSSlider {
            checks["tintSliderUpdatesContinuously"] = slider.isContinuous
            slider.doubleValue = 0.65
            _ = NSApp.sendAction(slider.action!, to: slider.target, from: slider)
            checks["tintUpdatesWhileSettingsIsKey"] = picker.window?.isKeyWindow == true && controller.window?.isKeyWindow == false && abs(controller.content.glassTintLayer.opacity - 0.65) < 0.001
        } else { checks["tintSliderUpdatesContinuously"] = false }
        capture("Tint-While-Settings-Is-Key", window: controller.window!)
        capture("Window-Glass-Settings", window: picker.window!)
        picker.selectWindowSection(0)
        var background = app.config.background
        background.style = "flow"; background.effectColors = ["FF0000","0000FF","00FF00"]; background.effectOpacities = [0.2,0.6,1]
        app.config.background = background; picker.refresh()
        checks["dynamicColourWellsLoadOpacity"] = abs(picker.animatedControls.wells[0].color.alphaComponent - 0.2) < 0.001
        picker.animatedControls.wells[0].color = NSColor.hex("FF0000").withAlphaComponent(0.35)
        picker.animatedControls.edited(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [self] in
            checks["dynamicColourOpacityPersistsFromPicker"] = abs(((try? Configuration.load().background.effectOpacities.first) ?? -1) - 0.35) < 0.001
            // Check the model separately to retain a useful failure if persistence fails.
            checks["dynamicColourOpacityUpdatesLive"] = abs((app.config.background.effectOpacities.first ?? -1) - 0.35) < 0.001
            for (index,name) in ["Background","Glass","Frame"].enumerated() {
                picker.selectWindowSection(index)
                capture("Window-"+name,window:picker.window!)
                if let scroll = picker.scrollViews["Window"],let document = scroll.documentView {
                    checks["windowGroupFitsWidth-"+name] = abs(document.frame.width-scroll.contentView.bounds.width) < 1
                }
            }
            finish()
        }
    }
    func colourOpacityChecks() {
        var config = Configuration(); config.background.effectColors = ["FF0000","00FF00","0000FF"]
        config.background.effectOpacities = [0.25,0.25,0.25]
        let size = NSSize(width:120,height:80)
        if let image = FlowBackgroundView.render(config:config,size:size,time:2),let data = image.dataProvider?.data as Data? {
            checks["dynamicColoursRenderQuarterOpacity"] = stride(from:3,to:data.count,by:4).allSatisfy { abs(Int(data[$0])-64) <= 1 }
            var premultiplied = true
            for offset in stride(from: 0, to: data.count, by: 4) {
                let alpha: UInt8 = data[offset + 3]
                let red: UInt8 = data[offset]
                let green: UInt8 = data[offset + 1]
                let blue: UInt8 = data[offset + 2]
                if red > alpha || green > alpha || blue > alpha { premultiplied = false; break }
            }
            checks["dynamicColourPixelsArePremultiplied"] = premultiplied
        } else { checks["dynamicColoursRenderQuarterOpacity"] = false }
        config.background.effectOpacities = [0,0,0]
        if let image = FlowBackgroundView.render(config:config,size:size,time:2),let data = image.dataProvider?.data as Data? {
            checks["zeroOpacityColoursRenderTransparent"] = data.allSatisfy { $0 == 0 }
        } else { checks["zeroOpacityColoursRenderTransparent"] = false }
        config.background.effectOpacities = [0,1,0]
        if let image = FlowBackgroundView.render(config:config,size:size,time:2),let data = image.dataProvider?.data as Data? {
            let alpha = stride(from:3,to:data.count,by:4).map { Int(data[$0]) }
            checks["individualColourOpacitiesBlendAcrossField"] = (alpha.max() ?? 0) - (alpha.min() ?? 0) > 16
        } else { checks["individualColourOpacitiesBlendAcrossField"] = false }
        let path = Configuration.url.deletingLastPathComponent().appendingPathComponent("colour-alpha.toml")
        do {
            try Configuration.save(config,to:path)
            checks["dynamicColourOpacitiesRoundTrip"] = try Configuration.load(from:path).background.effectOpacities == [0,1,0]
        } catch { checks["dynamicColourOpacitiesRoundTrip"] = false }
        config.background.effectOpacities = [0,1]
        do { try config.validate(); checks["mismatchedColourOpacityCountRejected"] = false } catch { checks["mismatchedColourOpacityCountRejected"] = true }
    }
    func capture(_ name: String, window: NSWindow) {
        guard let index = CommandLine.arguments.firstIndex(of:"--glass-capture-directory"),index+1 < CommandLine.arguments.count else { return }
        window.contentView?.layoutSubtreeIfNeeded()
        let directory = URL(fileURLWithPath:CommandLine.arguments[index+1])
        let image = directory.appendingPathComponent(name+".png")
        try? JSONSerialization.data(withJSONObject:["windowID":window.windowNumber,"path":image.path]).write(to:directory.appendingPathComponent("request.json"),options:.atomic)
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath:image.path),Date() < deadline { RunLoop.current.run(until:Date().addingTimeInterval(0.05)) }
    }
    func finish() {
        picker.window?.orderOut(nil); app.windows.forEach { $0.stop() }
        let output = URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_TEST_RESULT"]!)
        try! JSONSerialization.data(withJSONObject:checks,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        print(checks)
        exit(checks.values.allSatisfy { $0 } ? 0 : 1)
    }
}
