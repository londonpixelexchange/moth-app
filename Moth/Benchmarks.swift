// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit
import QuartzCore
import Darwin
import SwiftTerm
import CryptoKit

/// Opt-in, isolated release-build measurements. Never runs during ordinary app use.
enum MothBenchmark {
    static let enabled = CommandLine.arguments.contains("--benchmark")
    static var mainStarted = ProcessInfo.processInfo.systemUptime
    private static let gpuLock = NSLock()
    private static var gpuSeconds: Double = 0
    private static var frames = 0
    private static var receivedBytes: UInt64 = 0
    private static var result: [String:Any] = [:]
    private static var stages: [[String:Any]] = []
    private static var ownedApp: App?
    private static var window: TerminalWindowController?
    private static var intervalTimer: Timer?
    private static var inputMonitor: Any?
    private static var sleepObservers: [NSObjectProtocol] = []
    private static var renderCount = 0
    private static var renderWallSeconds: Double = 0
    private static var reportURL: URL { URL(fileURLWithPath:ProcessInfo.processInfo.environment["MOTH_BENCH_RESULT"]!) }
    static var mode: String { ProcessInfo.processInfo.environment["MOTH_BENCH_MODE"] ?? "default" }
    static func prepare() {
        guard enabled else { return }
        if FeatureBenchmark.enabled { FeatureBenchmark.prepare(); return }
        guard ProcessInfo.processInfo.environment["MOTH_BENCH_RESULT"] != nil else { fputs("MOTH_BENCH_RESULT is required.\n",stderr); exit(2) }
        do {
            var config = Configuration()
            config.showLayoutsOnLaunch = false; config.closeOnExit = false
            if let renderer = ProcessInfo.processInfo.environment["MOTH_BENCH_GPU"] { config.advanced.gpuAcceleration = renderer != "0" }
            config.shell = "/bin/zsh"; config.advanced.loginShell = false
            config.advanced.environment["ZDOTDIR"] = Configuration.url.deletingLastPathComponent().path
            config.advanced.workingDirectory = Configuration.url.deletingLastPathComponent().path
            if mode == "minimal" { config.background.style = "solid"; config.cursor.animation = "noblink"; config.window.frosted = false; config.window.opacity = 1 }
            try Configuration.save(config)
        } catch { fputs("Benchmark configuration: \(error)\n",stderr); exit(2) }
    }
    static func recordGPU(seconds: Double) {
        guard enabled,seconds.isFinite,seconds >= 0 else { return }
        gpuLock.lock(); gpuSeconds += seconds; frames += 1; gpuLock.unlock()
    }
    static func recordReceivedBytes(_ count: Int) { gpuLock.lock(); receivedBytes += UInt64(count); gpuLock.unlock() }
    private static func receivedSample() -> UInt64 { gpuLock.lock(); defer { gpuLock.unlock() }; return receivedBytes }
    private static func gpuSample() -> (Double,Int) { gpuLock.lock(); defer { gpuLock.unlock() }; return (gpuSeconds,frames) }
    private static func metrics(_ pid: pid_t = getpid()) -> MothProcessMetrics {
        var metrics = MothProcessMetrics(); guard moth_benchmark_metrics(pid,&metrics) == 0 else { fail("Cannot read process metrics for \(pid)") }; return metrics
    }
    private static func saveProgress(_ phase: String,complete: Bool = false) {
        result["phase"] = phase; result["complete"] = complete; result["stages"] = stages
        if let data = try? JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]) { try? data.write(to:reportURL,options:.atomic) }
    }
    private static func fail(_ text: String) -> Never {
        result["error"] = text; saveProgress("failed"); ownedApp?.windows.forEach { $0.stop() }; fputs("\(text)\n",stderr); exit(2)
    }
    private static func waitFor(_ condition: @escaping ()->Bool,timeout: Double,_ done: @escaping ()->Void) {
        let end = ProcessInfo.processInfo.systemUptime+timeout
        func poll() {
            if condition() { done() }
            else if ProcessInfo.processInfo.systemUptime >= end { fail("Timed out in \(result["phase"] ?? "unknown phase")") }
            else { DispatchQueue.main.asyncAfter(deadline:.now()+0.015) { poll() } }
        }
        poll()
    }
    static func run(_ app: App) {
        guard enabled else { return }
        // Benchmark windows must not turn incidental typing into shell commands.
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.keyUp]) { _ in nil }
        app.windows.flatMap(\.workspaces).flatMap(\.panes).forEach { $0.terminal.readOnly = true }
        if FeatureBenchmark.enabled { FeatureBenchmark(app).run(); return }
        sleepObservers = [NSWorkspace.willSleepNotification,NSWorkspace.screensDidSleepNotification].map { name in
            NSWorkspace.shared.notificationCenter.addObserver(forName:name,object:nil,queue:.main) { _ in
                fail("Visible-window sample rejected: sleep or display sleep interrupted the benchmark")
            }
        }
        ownedApp = app; window = app.active
        guard let host = window else { fail("No benchmark window") }
        let screenScale = host.window?.backingScaleFactor ?? 1
        result = ["pid":getpid(),"shellPid":host.workspace.active.terminal.process.shellPid,"mode":mode,
                  "buildIdentifier":MothBuild.identifier,"commit":MothBuild.identity?.commit ?? "",
                  "version":Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") ?? "", "build":Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") ?? "",
                  "windowWidthPoints":host.window!.contentView!.bounds.width,"windowHeightPoints":host.window!.contentView!.bounds.height,"backingScale":screenScale,"windowOccludedAtStart":!(host.window?.occlusionState.contains(.visible) ?? false),
                  "terminalRenderer":app.config.advanced.gpuAcceleration ? "metal":"native","scrollbackLimit":app.config.scrollback,"font":app.config.fontName,"fontSize":app.config.fontSize,
                  "reduceMotion":NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,"reduceTransparency":NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
                  "lowPowerMode":ProcessInfo.processInfo.isLowPowerModeEnabled,"thermalStateAtStart":ProcessInfo.processInfo.thermalState.rawValue,
                  "cpuPercentDefinition":"100% equals one fully occupied logical CPU core", "memoryDefinition":"OS physical footprint, app process only; shell reported separately",
                  "gpuDefinition":"Background/effects Metal command-buffer durations only; terminal GPU device times are measured by the feature suite. Excludes WindowServer and compositor work."]
        DispatchQueue.main.asyncAfter(deadline:.now()+100) { fail("Benchmark watchdog expired") }
        saveProgress("starting")
        let marker = "MOTH_BENCH_READY_"+UUID().uuidString
        host.workspace.active.terminal.sendUserText("unsetopt zle; stty -echo; printf '\\r\\n\(marker)\\r\\n'\r")
        waitFor({ host.workspace.active.terminal.getTerminal().exportPlainText().components(separatedBy:"\n").contains(marker) },timeout:10) {
            host.content.layoutSubtreeIfNeeded(); host.content.displayIfNeeded(); CATransaction.flush()
            let now = ProcessInfo.processInfo.systemUptime, process = metrics()
            result["processToReadySeconds"] = now-process.process_start_seconds; result["mainToReadySeconds"] = now-mainStarted
            result["terminalCols"] = host.workspace.active.terminal.getTerminal().cols; result["terminalRows"] = host.workspace.active.terminal.getTerminal().rows
            result["processClockSanitySeconds"] = mainStarted-process.process_start_seconds
            saveProgress("warming")
            if ProcessInfo.processInfo.environment["MOTH_BENCH_QUICK"] == "1" {
                result["quickWorkloadValidation"] = true
                DispatchQueue.main.asyncAfter(deadline:.now()+0.3) { workload("plain") { workload("ansi") { renderWorkload { finish() } } } }; return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+3) {
                sampleIdle("idle_visible",seconds:15) {
                    func minimized() {
                        host.window?.miniaturize(nil)
                        DispatchQueue.main.asyncAfter(deadline:.now()+1) {
                            sampleIdle("idle_minimized",seconds:10) {
                                host.window?.deminiaturize(nil); host.window?.makeKeyAndOrderFront(nil)
                                DispatchQueue.main.asyncAfter(deadline:.now()+1) {
                                    workload("plain") { workload("ansi") { renderWorkload { finish() } } }
                                }
                            }
                        }
                    }
                    if mode == "default" {
                        let original = app.config
                        app.config.background.style = "solid"; app.config.cursor.animation = "noblink"; app.applyAppearance()
                        DispatchQueue.main.asyncAfter(deadline:.now()+1) {
                            sampleIdle("idle_effects_disabled_after_use",seconds:10) {
                                app.config = original; app.applyAppearance(); minimized()
                            }
                        }
                    } else { minimized() }
                }
            }
        }
    }
    private static func sampleIdle(_ name: String,seconds: Double,_ done: @escaping ()->Void) {
        func checkVisibility(){
            if name != "idle_minimized",window?.window?.occlusionState.contains(.visible) != true { fail("Visible-window sample rejected: window is fully occluded or the desktop is locked") }
        }
        checkVisibility()
        saveProgress(name)
        let start = metrics(), startGPU = gpuSample(), startTime = ProcessInfo.processInfo.systemUptime
        var footprints: [UInt64] = [start.physical_bytes], resident: [UInt64] = [start.resident_bytes], shellFootprints: [UInt64] = []
        intervalTimer = Timer.scheduledTimer(withTimeInterval:1,repeats:true) { _ in
            checkVisibility()
            let sample = metrics(); footprints.append(sample.physical_bytes); resident.append(sample.resident_bytes)
            if let pid = window?.workspace.active.terminal.process.shellPid { shellFootprints.append(metrics(pid).physical_bytes) }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+seconds) {
            intervalTimer?.invalidate(); intervalTimer = nil
            checkVisibility()
            let end = metrics(), gpu = gpuSample(), duration = ProcessInfo.processInfo.systemUptime-startTime
            let cpu = Double(end.cpu_ns-start.cpu_ns)/1e9
            func median(_ values: [UInt64]) -> Double { let ordered = values.sorted(); return ordered.isEmpty ? 0 : Double(ordered[ordered.count/2]) }
            var stage: [String:Any] = ["name":name,"durationSeconds":duration,"cpuSeconds":cpu,"cpuPercentOneCore":cpu/duration*100,
                "physicalFootprintMedianBytes":median(footprints),"physicalFootprintMaxBytes":footprints.max() ?? 0,"residentMedianBytes":median(resident),
                "shellPhysicalFootprintMedianBytes":median(shellFootprints),"interruptWakeupsPerSecond":Double(end.interrupt_wakeups-start.interrupt_wakeups)/duration,
                "packageIdleWakeupsPerSecond":Double(end.package_idle_wakeups-start.package_idle_wakeups)/duration,"metalSeconds":gpu.0-startGPU.0,"metalFrames":gpu.1-startGPU.1,
                "appActiveAtEnd":NSApp.isActive,"thermalStateAtEnd":ProcessInfo.processInfo.thermalState.rawValue,"windowVisible":window?.window?.isVisible ?? false,"windowOccluded":!(window?.window?.occlusionState.contains(.visible) ?? false)]
            if end.energy_supported != 0,end.energy_nj > start.energy_nj { stage["osAccountedEnergyJoules"] = Double(end.energy_nj-start.energy_nj)/1e9 }
            stages.append(stage); saveProgress(name+"_complete"); done()
        }
    }
    private static func workload(_ name: String,_ done: @escaping ()->Void) {
        guard let terminal = window?.workspace.active.terminal,let folder = ProcessInfo.processInfo.environment["MOTH_BENCH_PAYLOADS"] else { fail("Missing workload folder") }
        let file = URL(fileURLWithPath:folder).appendingPathComponent(name+".txt")
        guard let bytes = (try? FileManager.default.attributesOfItem(atPath:file.path)[.size]) as? NSNumber else { fail("Missing workload: \(name)") }
        terminal.getTerminal().resetFromHost()
        let marker = "MOTH_BENCH_DONE_"+UUID().uuidString
        let before = metrics(), beforeGPU = gpuSample(), beforeBytes = receivedSample(), start = ProcessInfo.processInfo.systemUptime
        saveProgress("output_"+name)
        terminal.sendUserText("\u{15}/bin/cat \(ShellView.quotePath(file.path)); moth_bench_status=$?; printf '\\r\\n\(marker):%s\\r\\n' \"$moth_bench_status\"\r")
        var completionLine: String?
        func visibleLines() -> [String] { let row = terminal.getTerminal().buffer.y; return (max(0,row-5)...row).compactMap { terminal.getTerminal().getLine(row:$0)?.translateToString(trimRight:true) } }
        waitFor({ completionLine = visibleLines().first { $0.hasPrefix(marker+":") }; return completionLine != nil },timeout:30) {
            let received = receivedSample()-beforeBytes
            guard completionLine == marker+":0",received >= bytes.uint64Value,terminal.getTerminal().buffer.yDisp == 10000 else {
                result["invalidWorkload"] = ["name":name,"status":completionLine ?? "","receivedBytes":received,"expectedBytes":bytes,"scrollbackPosition":terminal.getTerminal().buffer.yDisp,"lastVisibleLines":visibleLines()]
                fail("Incomplete output workload rejected")
            }
            let duration = ProcessInfo.processInfo.systemUptime-start, after = metrics(), afterGPU = gpuSample()
            stages.append(["name":"output_"+name,"bytes":bytes.intValue,"durationSeconds":duration,"mibPerSecond":bytes.doubleValue/1048576/duration,
                "verifiedCommandExitStatus":0,"receivedPTYBytes":received,"cpuSeconds":Double(after.cpu_ns-before.cpu_ns)/1e9,"physicalFootprintAfterBytes":after.physical_bytes,"lifetimePeakPhysicalBytes":after.peak_physical_bytes,
                "metalSeconds":afterGPU.0-beforeGPU.0,"metalFrames":afterGPU.1-beforeGPU.1,"scrollbackPosition":terminal.getTerminal().buffer.yDisp])
            DispatchQueue.main.asyncAfter(deadline:.now()+0.3) { done() }
        }
    }
    private static func renderWorkload(_ done: @escaping ()->Void) {
        guard let terminal = window?.workspace.active.terminal else { fail("Missing renderer") }
        saveProgress("render_visible_grid")
        terminal.getTerminal().resetFromHost()
        let line = "\u{1b}[38;2;170;190;230m"+String(repeating:"abc->!=0123456789 ",count:10)+"\u{1b}[0m\r\n"
        terminal.feed(text:String(repeating:line,count:terminal.getTerminal().rows))
        let scale: CGFloat = window?.window?.backingScaleFactor ?? 2, size = terminal.bounds.size
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:Int(size.width*scale),pixelsHigh:Int(size.height*scale),bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),let context = NSGraphicsContext(bitmapImageRep:bitmap) else { fail("Cannot allocate render target") }
        renderCount = 0; renderWallSeconds = 0
        func frame() {
            let start = ProcessInfo.processInfo.systemUptime
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
            context.cgContext.saveGState(); context.cgContext.scaleBy(x:scale,y:scale); terminal.draw(terminal.bounds); context.cgContext.restoreGState()
            NSGraphicsContext.restoreGraphicsState()
            renderWallSeconds += ProcessInfo.processInfo.systemUptime-start; renderCount += 1
            if renderCount < 30 { DispatchQueue.main.async { frame() } }
            else { stages.append(["name":"render_visible_grid","frames":renderCount,"meanMilliseconds":renderWallSeconds/Double(renderCount)*1000,"pixelsWide":bitmap.pixelsWide,"pixelsHigh":bitmap.pixelsHigh]); done() }
        }
        frame()
    }
    private static func finish() {
        result["finalPhysicalFootprintBytes"] = metrics().physical_bytes
        saveProgress("complete",complete:true)
        ownedApp?.windows.forEach { $0.stop() }; exit(0)
    }
}

/// Renderer/protocol benchmarks kept separate from the historical benchmark protocol.
private final class FeatureBenchmark {
    static let enabled = ProcessInfo.processInfo.environment["MOTH_BENCH_SUITE"] == "features"
    private static let environment = ProcessInfo.processInfo.environment
    private static var metal: Bool { environment["MOTH_FEATURE_GPU"] != "0" }
    private static var integration: Bool { environment["MOTH_FEATURE_SHELL"] != "0" }
    private static var offscreen: Bool { environment["MOTH_FEATURE_TARGET"] == "offscreen" }
    private static var extended: Bool { environment["MOTH_FEATURE_EXTENDED"] == "1" }
    static func prepare() {
        guard let path = environment["MOTH_CONFIG_PATH"],environment["MOTH_BENCH_RESULT"] != nil else { fputs("Feature benchmarks require isolated configuration and result paths.\n",stderr); exit(2) }
        do {
            let folder = URL(fileURLWithPath:path).deletingLastPathComponent()
            var config = Configuration()
            config.shell = "/bin/zsh"; config.closeOnExit = false; config.showLayoutsOnLaunch = false
            config.background.style = "solid"; config.background.animated = false; config.cursor.animation = "noblink"
            config.advanced.gpuAcceleration = metal; config.advanced.shellIntegration = integration
            config.advanced.loginShell = false; config.advanced.sessionRecovery = false
            config.advanced.environment = ["HOME":folder.path,"ZDOTDIR":folder.path]
            config.advanced.workingDirectory = folder.path
            config.typography.ligatures = true
            try Configuration.save(config)
        } catch { fputs("Feature benchmark setup: \(error)\n",stderr); exit(2) }
    }
    let app: App
    var report: [String:Any] = [:], stages: [[String:Any]] = []
    var pane: Pane?, sampleWindow: NSWindow?
    var context: CGContext?
    var sleepObservers: [NSObjectProtocol] = []
    let count = max(5,min(500,Int(environment["MOTH_FEATURE_FRAMES"] ?? "60") ?? 60))
    let warmup = max(2,min(100,Int(environment["MOTH_FEATURE_WARMUP"] ?? "10") ?? 10))
    var workloads: [String] { ["cached_grid","changing_styles_unicode","scrollback","inline_images","synchronized_output"]+(Self.extended ? ["unique_text","sparse_dirty"]:[]) }
    var output: URL { URL(fileURLWithPath:Self.environment["MOTH_BENCH_RESULT"]!) }
    init(_ app: App) { self.app = app }
    func save(_ phase: String) {
        report["phase"] = phase; report["stages"] = stages
        do { try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:output,options:.atomic) }
        catch { fputs("Cannot write benchmark result: \(error)\n",stderr); exit(2) }
    }
    func fail(_ message: String) -> Never {
        report["error"] = message; report["complete"] = false; save("failed")
        app.windows.forEach { $0.stop() }; fputs(message+"\n",stderr); exit(2)
    }
    func metrics() -> MothProcessMetrics {
        var value = MothProcessMetrics()
        guard moth_benchmark_metrics(getpid(),&value) == 0 else { fail("Cannot read process metrics") }
        return value
    }
    func poll(timeout: Double,condition: @escaping ()->Bool,done: @escaping ()->Void) {
        let deadline = ProcessInfo.processInfo.systemUptime+timeout
        func tick() {
            if condition() { done(); return }
            if ProcessInfo.processInfo.systemUptime > deadline { fail("Timeout: \(report["phase"] ?? "unknown")") }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01) { tick() }
        }
        tick()
    }
    static func statistics(_ values: [Double]) -> [String:Double] {
        let sorted = values.sorted()
        func percentile(_ fraction: Double) -> Double { sorted[max(0,Int(ceil(Double(sorted.count)*fraction))-1)] }
        return ["meanMilliseconds":values.reduce(0,+)/Double(values.count),"p50Milliseconds":percentile(0.5),"p95Milliseconds":percentile(0.95),"maxMilliseconds":sorted.last!]
    }
    func run() {
        guard let host = app.active,let identity = MothBuild.identity else { fail("Missing benchmark window or build identity") }
        report = ["protocolVersion":1,"suite":"features","pid":getpid(),"complete":false,
                  "version":Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "",
                  "build":Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "",
                  "commit":identity.commit,"dirty":identity.dirty,"buildIdentifier":MothBuild.identifier,
                  "renderer":Self.metal ? "metal":"native","shellIntegration":Self.integration,"renderTarget":Self.offscreen ? "offscreen":"drawable","extendedWorkloads":Self.extended,"framesPerWorkload":count,"warmupFrames":warmup,
                  "osVersion":ProcessInfo.processInfo.operatingSystemVersionString,"logicalCPUs":ProcessInfo.processInfo.processorCount,
                  "physicalMemoryBytes":ProcessInfo.processInfo.physicalMemory,"lowPowerMode":ProcessInfo.processInfo.isLowPowerModeEnabled,
                  "thermalStateAtStart":ProcessInfo.processInfo.thermalState.rawValue,
                  "offscreenScope":"Offscreen mode completes a CPU bitmap or Metal texture with matching dimensions. Caret, link preview and AppKit timer work are excluded from both; Metal completion is awaited. It excludes presentation for both renderers, includes GPU command submission/wait, and is not screen FPS or input latency.",
                  "measurementScope":"Metal drawable-mode wall time includes drawable acquisition, submission and command completion; native wall time is bitmap rasterization. Both exclude WindowServer/compositor presentation. GPU device time and drawable acquisition wait are reported separately; renderWork excludes drawable wait. Original renderWall measurements are retained. Not screen FPS or keyboard-to-display latency."]
        sleepObservers = [NSWorkspace.willSleepNotification,NSWorkspace.screensDidSleepNotification].map { name in
            NSWorkspace.shared.notificationCenter.addObserver(forName:name,object:nil,queue:.main) { _ in
                self.fail("Visible-window sample rejected: sleep or display sleep interrupted the benchmark")
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+180) { self.fail("Feature benchmark watchdog") }
        save("shell_ready")
        let marker = "READY_"+UUID().uuidString
        host.workspace.active.terminal.sendUserText("unsetopt zle; stty -echo; printf '\\n\(marker)\\n'\r")
        poll(timeout:10,condition:{host.workspace.active.terminal.getTerminal().exportPlainText().split(separator:"\n").contains(Substring(marker))}) {
            self.report["mainToReadySeconds"] = ProcessInfo.processInfo.systemUptime-MothBenchmark.mainStarted
            self.shellWorkload(host)
        }
    }
    func shellWorkload(_ host: TerminalWindowController) {
        save("shell_command_batch")
        let terminal = host.workspace.active.terminal, prefix = "CMD_"+UUID().uuidString.prefix(8)+"_"
        let commands = 40, initial = terminal.getTerminal().shellCommands.count
        let input = (0..<commands).map { "printf '\\n\(prefix)\($0)\\n'\r" }.joined()
        let start = ProcessInfo.processInfo.systemUptime, before = metrics()
        terminal.sendUserText(input)
        poll(timeout:20,condition:{
            let text = terminal.getTerminal().exportPlainText()
            return (0..<commands).allSatisfy { text.contains("\(prefix)\($0)\n") } && (!Self.integration || terminal.getTerminal().shellCommands.count >= initial+commands)
        }) {
            let elapsed = ProcessInfo.processInfo.systemUptime-start,after = self.metrics()
            self.stages.append(["name":"shell_command_batch","commands":commands,"durationSeconds":elapsed,"cpuSeconds":Double(after.cpu_ns-before.cpu_ns)/1e9,"commandsPerSecond":Double(commands)/elapsed,"scope":"40 real interactive commands, PTY output and prompt processing; includes polling and display work"])
            host.stop(); host.window?.orderOut(nil)
            self.setupRenderer()
        }
    }
    func setupRenderer() {
        var config = app.config; config.typography.ligatures = true
        if let name = Self.environment["MOTH_FEATURE_FONT"] {
            config.fontName = name
            do {
                if let json = Self.environment["MOTH_FEATURE_AXES"] {
                    let axes = try JSONDecoder().decode([String:Double].self,from:Data(json.utf8))
                    for (tag,value) in axes { config.typography.variations[name+"/"+tag] = value }
                    report["axes"] = axes
                }
                try config.validate()
            } catch { fail("Invalid benchmark font or variation settings") }
        }
        let pane = Pane(config:config,start:false)
        let window = NSWindow(contentRect:NSRect(x:80,y:80,width:900,height:540),styleMask:[.titled],backing:.buffered,defer:false)
        window.contentView = pane; window.makeKeyAndOrderFront(nil); pane.layoutSubtreeIfNeeded()
        self.pane = pane; sampleWindow = window
        let terminal = pane.terminal,scale = window.backingScaleFactor
        let width = Int(ceil(terminal.bounds.width*scale)),height = Int(ceil(terminal.bounds.height*scale))
        context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard context != nil else { fail("Cannot allocate native render target") }
        report["pixelsWide"] = width; report["pixelsHigh"] = height; report["backingScale"] = scale
        report["cols"] = terminal.getTerminal().cols; report["rows"] = terminal.getTerminal().rows
        report["font"] = config.fontName; report["fontSize"] = config.fontSize
        DispatchQueue.main.asyncAfter(deadline:.now()+0.5) { self.renderWorkload(0) }
    }
    func grid(_ index: Int) -> String {
        guard let terminal = pane?.terminal else { return "" }
        let core = terminal.getTerminal()
        var text = "\u{1b}[H"
        for row in 0..<max(1,core.rows-1) {
            text += "\u{1b}[4:\(row%5+1);58:2::255:80:40;38;2;\((row*17+index*7)%256);180;210m"
            text += String(repeating:"-> != 界 e\u{301} ",count:max(1,core.cols/16))+"\u{1b}[0m\u{1b}[K\r\n"
        }
        return text+"frame \(index)\u{1b}[K"
    }
    func uniqueGrid(_ frame: Int) -> String {
        guard let core = pane?.terminal.getTerminal() else { return "" }
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 !?界語é")
        var state = UInt64(frame+1),text = "\u{1b}[H"
        for row in 0..<max(1,core.rows-1) {
            text += "\u{1b}[38;2;\((row*17+frame*7)%256);180;210m"
            // Leave spare columns for the randomly chosen double-width glyphs.
            for _ in 0..<max(1,core.cols*3/5) { state = state &* 6364136223846793005 &+ 1442695040888963407; text.append(alphabet[Int(state>>32)%alphabet.count]) }
            text += "\u{1b}[0m\u{1b}[K\r\n"
        }
        return text
    }
    /// Check finished pixels outside the timed region. A fast incomplete frame
    /// must never count as an acceleration result.
    func checkPixels(_ terminal: ShellView) -> [String:Any] {
        guard let reference = context,let image = Self.metal ? terminal.gpuFrameImage(offscreen:true) : reference.makeImage(),let data = image.dataProvider?.data else { fail("Cannot verify rendered pixels") }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext:reference,flipped:false)
        reference.saveGState(); let scale = sampleWindow!.backingScaleFactor
        reference.scaleBy(x:scale,y:scale); terminal.renderCPUFrame(in:reference); reference.restoreGState()
        NSGraphicsContext.restoreGraphicsState()
        guard let target = reference.data else { fail("Cannot read reference pixels") }
        let actual = CFDataGetBytePtr(data)!,expected = target.assumingMemoryBound(to:UInt8.self)
        var error: Double = 0,occupied = 0,mismatched = 0
        for y in 0..<image.height { for x in 0..<image.width {
            let a = actual+y*image.bytesPerRow+x*4,b = expected+y*reference.bytesPerRow+x*4
            if max(a[3],b[3]) < 3 { continue }
            occupied += 1; var maximum = 0
            for channel in 0..<4 { let delta = abs(Int(a[channel])-Int(b[channel])); error += Double(delta); maximum = max(maximum,delta) }
            if maximum > 10 { mismatched += 1 }
        } }
        let mean = error/Double(max(1,occupied)*4*255),fraction = Double(mismatched)/Double(max(1,occupied))
        guard occupied > 0,mean < 0.003,fraction < 0.005 else {
            let folder = URL(fileURLWithPath:Self.environment["MOTH_BENCH_RESULT"]!).deletingLastPathComponent()
            let label = report["phase"] as? String ?? "pixels"
            try? NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])?.write(to:folder.appendingPathComponent(label+"-actual.png"))
            if let expectedImage = reference.makeImage() { try? NSBitmapImageRep(cgImage:expectedImage).representation(using:.png,properties:[:])?.write(to:folder.appendingPathComponent(label+"-reference.png")) }
            fail("Renderer pixel verification failed: mean \(mean), mismatched fraction \(fraction)")
        }
        return ["referenceMeanError":mean,"referenceMismatchFraction":fraction,"verifiedPixels":occupied]
    }
    func renderWorkload(_ number: Int) {
        guard number < workloads.count else { protocolWorkloads(); return }
        guard let terminal = pane?.terminal,let context else { fail("Missing renderer") }
        let name = workloads[number],core = terminal.getTerminal()
        save("render_"+name); core.resetFromHost()
        if name == "scrollback" { terminal.feed(text:(0..<600).map { "scroll row \($0) 日本語 -> !=\r\n" }.joined()) }
        else if name == "inline_images" {
            // Fixed Sixel image; decoding is measured separately from repainting.
            terminal.feed(text:"\u{1b}Pq\"1;1;240;60#0;2;100;50;10"+String(repeating:"#0!240~-",count:10)+"\u{1b}\\\r\nimage complete")
            guard core.buffer.hasAnyImages else { fail("Image workload did not attach its image") }
        } else { terminal.feed(text:grid(0)) }
        var feeds: [Double] = [],renders: [Double] = [],submissions: [Double] = [],device: [Double] = [],drawableWait: [Double] = [],work: [Double] = []
        var firstFrameMilliseconds: Double = 0
        var initialRows = 0,initialFrames = 0,initialMasks = 0,baseline: MothProcessMetrics?
        var queueAtWarmup: [String:UInt64] = [:]
        var maximumFootprint: UInt64 = 0
        let scale = sampleWindow!.backingScaleFactor
        func frame(_ index: Int) {
            guard sampleWindow?.occlusionState.contains(.visible) == true else { fail("Visible-window sample rejected: feature benchmark is covered or desktop is locked") }
            if index == warmup {
                baseline = metrics(); initialRows = terminal.gpuRasterizedRows
                initialFrames = terminal.gpuRenderedFrames; initialMasks = terminal.gpuRasterizedMasks
                if Self.metal { queueAtWarmup = terminal.gpuFrameQueueStatistics }
            }
            let input: String
            if name == "changing_styles_unicode" { input = grid(index) }
            else if name == "synchronized_output" { input = "\u{1b}[?2026h"+grid(index)+"\u{1b}[?2026l" }
            else if name == "unique_text" { input = uniqueGrid(index) }
            else if name == "sparse_dirty" { input = "\u{1b}[\(2+index%max(1,core.rows-3));1Hchanged row \(index) -> != 界 e\u{301}\u{1b}[K" }
            else { input = "" }
            if name == "sparse_dirty",index == 0,!Self.metal {
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext:context,flipped:false)
                context.saveGState(); context.scaleBy(x:scale,y:scale); terminal.draw(terminal.bounds); context.restoreGState(); NSGraphicsContext.restoreGraphicsState()
            }
            let start = ProcessInfo.processInfo.systemUptime
            if name == "scrollback" { if core.buffer.yDisp > 0 { terminal.scrollUp(lines:1) } else { terminal.scrollDown(lines:500) } }
            if !input.isEmpty { terminal.feed(text:input) }
            let fed = ProcessInfo.processInfo.systemUptime
            if Self.metal {
                guard terminal.renderGPUFrame(waitForCompletion:true,offscreen:Self.offscreen) else { fail("Metal frame failed; native fallback is not a valid GPU measurement") }
            } else {
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext:context,flipped:false)
                context.saveGState(); context.scaleBy(x:scale,y:scale)
                if name == "sparse_dirty" {
                    let height = terminal.getOptimalFrameSize().height/CGFloat(core.rows),row = 1+index%max(1,core.rows-3)
                    let rect = CGRect(x:0,y:terminal.bounds.height-CGFloat(row+1)*height-1/scale,width:terminal.bounds.width,height:height+2/scale).intersection(terminal.bounds)
                    context.clip(to:rect); if Self.offscreen { terminal.renderCPUFrame(in:context,dirtyRect:rect) } else { terminal.draw(rect) }
                } else if Self.offscreen { terminal.renderCPUFrame(in:context) } else { terminal.draw(terminal.bounds) }
                context.restoreGState()
                NSGraphicsContext.restoreGraphicsState()
            }
            let end = ProcessInfo.processInfo.systemUptime
            if index == 0 { firstFrameMilliseconds = (end-fed)*1000 }
            if index >= warmup {
                feeds.append((fed-start)*1000); renders.append((end-fed)*1000)
                let acquisition = Self.metal ? terminal.gpuLastDrawableWaitSeconds*1000 : 0
                drawableWait.append(acquisition); work.append(max(0,(end-fed)*1000-acquisition))
                if Self.metal {
                    submissions.append(terminal.gpuLastSubmissionSeconds*1000)
                    guard let measured = terminal.gpuLastDeviceSeconds else { fail("GPU device timestamps are unavailable") }
                    device.append(measured*1000)
                }
                maximumFootprint = max(maximumFootprint,metrics().physical_bytes)
            }
            if index+1 < warmup+count { DispatchQueue.main.async { frame(index+1) }; return }
            let after = metrics(),newRows = terminal.gpuRasterizedRows-initialRows
            if name == "cached_grid",Self.metal,newRows != 0 { fail("Cached repaint unexpectedly re-rasterized rows") }
            guard !core.exportPlainText().isEmpty else { fail("Render workload produced no terminal content") }
            var stage: [String:Any] = ["name":"render_"+name,"samples":count,"warmupFrames":warmup,"feed":Self.statistics(feeds),"renderWall":Self.statistics(renders),"cpuSeconds":Double(after.cpu_ns-baseline!.cpu_ns)/1e9,"physicalFootprintMaxBytes":maximumFootprint,"physicalFootprintDeltaBytes":Double(after.physical_bytes)-Double(baseline!.physical_bytes),"metalFrames":terminal.gpuRenderedFrames-initialFrames,"rasterizedRows":newRows,"rasterizedMasks":terminal.gpuRasterizedMasks-initialMasks]
            if name == "sparse_dirty" { stage["scope"] = "One changed row per frame; native retains bitmap and redraws the damaged row plus one-pixel edges; GPU composes full surface. Both complete resulting target." }
            stage["contentSHA256"] = SHA256.hash(data:Data(core.exportPlainText().utf8)).map { String(format:"%02x",$0) }.joined()
            stage["viewportRow"] = core.buffer.yDisp
            stage["firstFrameRenderMilliseconds"] = firstFrameMilliseconds
            if Self.metal {
                stage["atlasGrowths"] = terminal.gpuAtlasGrowths; stage["atlasBytes"] = terminal.gpuAtlasBytes; stage["drawBatches"] = terminal.gpuDrawBatches
                stage["queueAtWarmup"] = queueAtWarmup
                stage["queueAfterTimedFrames"] = terminal.gpuFrameQueueStatistics
                stage["queueStatisticsScope"] = "Untimed snapshots before pixel-verification readback. Ordinary display frames and exact completion barriers are counted separately; completion age is not keyboard-to-screen latency."
            }
            stage.merge(checkPixels(terminal)) { _,new in new }
            stage["renderWork"] = Self.statistics(work)
            if Self.metal { stage["submission"] = Self.statistics(submissions); stage["gpuDevice"] = Self.statistics(device); stage["drawableWait"] = Self.statistics(drawableWait) }
            stages.append(stage); save("render_"+name+"_complete")
            DispatchQueue.main.async { self.renderWorkload(number+1) }
        }
        frame(0)
    }
    private final class InputView: ShellView {
        var bytes = 0,callbacks = 0
        var last = ""
        override func send(source: TerminalView,data: ArraySlice<UInt8>) { bytes += data.count; callbacks += 1; last = String(bytes:data,encoding:.utf8) ?? "" }
    }
    func protocolWorkloads() {
        save("protocols")
        let view = InputView(frame:NSRect(x:0,y:0,width:900,height:540))
        let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.control,timestamp:0,windowNumber:0,context:nil,characters:"a",charactersIgnoringModifiers:"a",isARepeat:false,keyCode:0)!
        for enhanced in [false,true] {
            view.feed(text:enhanced ? "\u{1b}[=3u":"\u{1b}[=0u")
            var times: [Double] = []
            let expected = enhanced ? "\u{1b}[97;5u":"\u{1}"
            for batch in 0..<22 {
                let before = view.callbacks,start = ProcessInfo.processInfo.systemUptime
                for _ in 0..<1000 { view.keyDown(with:event) }
                let elapsed = ProcessInfo.processInfo.systemUptime-start
                guard view.callbacks-before == 1000,view.last == expected else { fail("Keyboard benchmark encoded the wrong event") }
                if batch >= 2 { times.append(elapsed*1000) }
            }
            stages.append(["name":enhanced ? "keyboard_kitty":"keyboard_legacy","eventsPerSample":1000,"samples":times.count,"batchWall":Self.statistics(times),"eventsPerSecond":Double(times.count*1000)/(times.reduce(0,+)/1000),"scope":"Synthetic AppKit Control-A dispatch and encoding; excludes PTY and display latency"])
        }
        let packet = "\u{1b}[?2026h\u{1b}[4:3;58:2::255:0:0m界 e\u{301} -> !=\u{1b}[0m\r\n\u{1b}[?2026l"
        let block = String(repeating:packet,count:500)
        var times: [Double] = []
        for batch in 0..<12 {
            view.getTerminal().resetFromHost()
            let start = ProcessInfo.processInfo.systemUptime; view.feed(text:block)
            let elapsed = ProcessInfo.processInfo.systemUptime-start
            guard view.getTerminal().exportPlainText().contains("-> !=") else { fail("Protocol parse workload was incomplete") }
            if batch >= 2 { times.append(elapsed*1000) }
        }
        stages.append(["name":"parse_styled_unicode_sync","bytesPerSample":block.utf8.count,"samples":times.count,"batchWall":Self.statistics(times),"mibPerSecond":Double(block.utf8.count*times.count)/1048576/(times.reduce(0,+)/1000)])
        report["complete"] = true; report["thermalStateAtEnd"] = ProcessInfo.processInfo.thermalState.rawValue
        save("complete"); app.windows.forEach { $0.stop() }; exit(0)
    }
}
