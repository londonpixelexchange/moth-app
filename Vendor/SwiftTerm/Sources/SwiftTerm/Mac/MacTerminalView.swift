//
//  MacTerminalView.swift
//
// This is the AppKit version of the TerminalView and holds the state
// variables in the `TerminalView` class, but as much of the terminal
// implementation details live in the Apple/AppleTerminalView which
// contains the shared AppKit/UIKit code
//
//  Created by Miguel de Icaza on 3/4/20.
//

#if os(macOS)
import Foundation
import AppKit
import CoreText
import CoreGraphics

private final class LinkPreviewField: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/**
 * TerminalView provides an AppKit front-end to the `Terminal` termininal emulator.
 * It is up to a subclass to either wire the terminal emulator to a remote terminal
 * via some socket, to an application that wants to run with terminal emulation, or
 * wiring this up to a pseudo-terminal.
 *
 * Users are notified of interesting events in their implementation of the `TerminalViewDelegate`
 * methods - an instance must be provided to the constructor of `TerminalView`.
 *
 * Developers might want to surface UIs for `optionAsMetaKey` and `allowMouseReporting` in
 * their application.  They both default to true, but this means that Option-Letter is hijacked for
 * terminal purposes to send the sequence ESC-Letter, instead of the macOS specific character and
 * means that when mouse-aware applications are running, they hijack the normal selection process.
 *
 * Call the `getTerminal` method to get a reference to the underlying `Terminal` that backs this
 * view.
 *
 * Use the `configureNativeColors()` to set the defaults colors for the view to match the OS
 * defaults, otherwise, this uses its own set of defaults colors.
 */
open class TerminalView: NSView, NSTextInputClient, NSUserInterfaceValidations, TerminalDelegate {
    struct FontSet {
        public let normal: NSFont
        let bold: NSFont
        let italic: NSFont
        let boldItalic: NSFont
        
        static var defaultFont: NSFont {
            if #available(macOS 10.15, *)  {
                return NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            } else {
                return NSFont(name: "Menlo Regular", size: NSFont.systemFontSize) ?? NSFont(name: "Courier", size: NSFont.systemFontSize)!
            }
        }
        
        public init(font baseFont: NSFont, fontSize: CGFloat? = nil,resolver: ((NSFont,NSFontTraitMask)->NSFont?)? = nil) {
            self.normal = baseFont
            func variant(_ traits: NSFontTraitMask) -> NSFont {
                let styled = resolver?(baseFont,traits) ?? NSFontManager.shared.convert(baseFont,toHaveTrait:traits)
                var attributes: [NSFontDescriptor.AttributeName:Any] = [:]
                for key: NSFontDescriptor.AttributeName in [.featureSettings,.cascadeList] {
                    if let value = baseFont.fontDescriptor.object(forKey:key) { attributes[key] = value }
                }
                return NSFont(descriptor:styled.fontDescriptor.addingAttributes(attributes),size:baseFont.pointSize) ?? styled
            }
            self.bold = variant([.boldFontMask])
            self.italic = variant([.italicFontMask])
            self.boldItalic = variant([.italicFontMask,.boldFontMask])
        }

        // Expected by the shared rendering code
        func underlinePosition () -> CGFloat
        {
            return normal.underlinePosition
        }

        // Expected by the shared rendering code
        func underlineThickness () -> CGFloat
        {
            return normal.underlineThickness
        }
    }
    
    /**
     * The delegate that the TerminalView uses to interact with its hosting
     */
    public weak var terminalDelegate: TerminalViewDelegate?
    
    /// If true, the caret view will show different shapes depending on the focus
    /// otherwise, it will behave like it is focused
    public var caretViewTracksFocus: Bool {
        get {
            return caretView.tracksFocus
        }
        set {
            caretView.tracksFocus = newValue
        }
    }

    var accessibility: AccessibilityService = AccessibilityService()
    var search: SearchService!
    var debug: TerminalDebugView?
    var pendingDisplay: Bool = false
    var lastDisplayUpdateNanoseconds: UInt64 = 0
    var outputDisplayIntervalNanoseconds: UInt64 = 16_666_666
    var scheduledOutputTime: UInt64?
    static func outputDisplayInterval(maximumFramesPerSecond: Int) -> UInt64 {
        let rate = maximumFramesPerSecond > 0 ? maximumFramesPerSecond : 60
        return max(1,1_000_000_000/UInt64(rate))
    }
    // Anchor the next interval to the requested refresh when a timer fires
    // slightly late. A stall starts a fresh interval, with no catch-up draws.
    static func outputRefreshTime(now: UInt64, target: UInt64?, interval: UInt64) -> UInt64 {
        guard let target, now >= target, now-target <= interval/4 else { return now }
        return target
    }
    
    var cellDimension: CellDimension!
    var caretView: CaretView!
    public var springCursor = false {
        didSet { if !springCursor { caretView?.layer?.removeAnimation(forKey:"motion") } }
    }
    private var preferredCursorStyle: CursorStyle?

    /// Host preferences are independent of the shell's show/hide-cursor requests.
    public func configureCursor(shape: String, animation: String, period: TimeInterval, cornerRadius: CGFloat = 0, thickness: CGFloat = 2) {
        caretView.cornerRadius = cornerRadius
        caretView.thickness = thickness
        let blinking = animation != "noblink"
        let style: CursorStyle
        switch shape {
        case "underline": style = blinking ? .blinkUnderline : .steadyUnderline
        case "bar": style = blinking ? .blinkBar : .steadyBar
        default: style = blinking ? .blinkBlock : .steadyBlock
        }
        preferredCursorStyle = style
        caretView.animationMode = animation
        caretView.animationPeriod = max(0.2, min(5, period))
        terminal.setCursorStyle(style)
        caretView.style = style
        updateCaretView()
        updateCursorPosition()
    }
    /// Host cursor paint; the shape and animation remain independent.
    public func configureCursorPaint(type: String, colors: [NSColor], angle: Double) {
        caretView.paintType = type; caretView.paintColors = colors.map { $0.cgColor }; caretView.paintAngle = angle
        caretView.updateView()
    }
    public var terminal: Terminal!
    private var progressBarView: TerminalProgressBarView?
    private var progressReportTimer: Timer?
    private var lastProgressValue: UInt8?

    var selection: SelectionService!
    private var scroller: NSScroller!
    private var outputUpdateDepth = 0
    private var ownsOutputCallbackBatch = false
    /// Hosts which only consume final output state can coalesce line-feed
    /// and output-scroll callbacks. User scrolling remains immediate.
    public var coalesceOutputCallbacks = false
    private var pendingScrollerUpdate = false
    
    // Attribute dictionary, maps a console attribute (color, flags) to the corresponding dictionary
    // of attributes for an NSAttributedString
    var attributes: [Attribute: [NSAttributedString.Key:Any]] = [:]
    var urlAttributes: [Attribute: [NSAttributedString.Key:Any]] = [:]
    
    
    // Cache for the colors in the 0..255 range
    var colors: [NSColor?] = Array(repeating: nil, count: 256)
    var trueColors: [Attribute.Color:NSColor] = [:]
    var transparent = TTColor.transparent ()
    var isBigSur = true
    
    /// This flag is automatically set to true after the initializer is called, if running on a system older than BigSur.
    /// Starting with BigSur any screen updates will invoke the draw() method with the whole region, regardless
    /// of how much changed.   Setting this to true, will disable this OS behavior, setting it to false, will keep
    /// the original BigSur behavior to redraw the whole region.
    ///
    /// For more details on this see:
    /// https://gist.github.com/lukaskubanek/9a61ac71dc0db8bb04db2028f2635779
    /// https://developer.apple.com/forums/thread/663256?answerId=646653022#646653022
    public var disableFullRedrawOnAnyChanges = false
    public private(set) var lineHeightMultiplier: CGFloat = 1
    public private(set) var characterSpacing: CGFloat = 0
    public private(set) var antialiasText = true
    public private(set) var usesLigatures = false
    public private(set) var usesBoldFont = true
    public private(set) var usesItalicFont = true
    private(set) var pixelAligned = false
    private(set) var horizontalPadding:CGFloat = 0
    private(set) var verticalPadding:CGFloat = 0
    private(set) var baselineShift:CGFloat = 0
    private(set) var underlineWeight:CGFloat = 0
    private(set) var underlineShift:CGFloat = 0
    private(set) var curlAmplitude:CGFloat = 0
    private(set) var curlCycles:CGFloat = 1
    private(set) var strikeWeight:CGFloat = 1
    private(set) var strikeShift:CGFloat = 0
    public func configureMetrics(pixelAligned:Bool,horizontalPadding:CGFloat, verticalPadding:CGFloat, baselineShift:CGFloat, underlineWeight:CGFloat, underlineShift:CGFloat, curlAmplitude:CGFloat, curlCycles:CGFloat, strikeWeight:CGFloat, strikeShift:CGFloat) {
        guard self.pixelAligned != pixelAligned || self.horizontalPadding != horizontalPadding ||
              self.verticalPadding != verticalPadding ||
              self.baselineShift != baselineShift ||
              self.underlineWeight != underlineWeight ||
              self.underlineShift != underlineShift ||
              self.curlAmplitude != curlAmplitude ||
              self.curlCycles != curlCycles ||
              self.strikeWeight != strikeWeight ||
              self.strikeShift != strikeShift else { return }
        self.pixelAligned = pixelAligned
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.baselineShift = baselineShift
        self.underlineWeight = underlineWeight
        self.underlineShift = underlineShift
        self.curlAmplitude = curlAmplitude
        self.curlCycles = curlCycles
        self.strikeWeight = strikeWeight
        self.strikeShift = strikeShift
        resetFont()
        needsDisplay = true
    }
    var textBaseline:CGFloat {
        let descent = CTFontGetDescent(fontSet.normal)+CTFontGetLeading(fontSet.normal)
        let slack = max(0,cellDimension.height-ceil(CTFontGetAscent(fontSet.normal)+descent))
        return ceil(descent)+min(slack,max(0,floor(slack/2)+baselineShift))
    }
    func decorationMetrics(_ scale:CGFloat) -> TerminalDecorationMetrics {
        let bottom = -textBaseline, top = bottom+cellDimension.height
        let thickness = underlineWeight == 0 ? fontSet.underlineThickness() : underlineWeight
        let position = max(bottom+thickness/2,min(top-thickness/2,fontSet.underlinePosition()+underlineShift))
        let strike = max(bottom+strikeWeight/2,min(top-strikeWeight/2,CTFontGetXHeight(fontSet.normal)/2+strikeShift))
        return TerminalDecorationMetrics(scale:scale,cellWidth:cellDimension.width,underlinePosition:position,underlineThickness:thickness,
            amplitude:curlAmplitude,cycles:curlCycles,strike:strike,strikeWidth:strikeWeight,bottom:bottom,top:top)
    }
    public func configureTypography(lineHeight: Double,characterSpacing: Double,ligatures: Bool,useBold: Bool,useItalic: Bool,antialias: Bool = true) {
        guard lineHeightMultiplier != CGFloat(lineHeight) || self.characterSpacing != CGFloat(characterSpacing) || usesLigatures != ligatures || usesBoldFont != useBold || usesItalicFont != useItalic || antialiasText != antialias else { return }
        lineHeightMultiplier = CGFloat(lineHeight); self.characterSpacing = CGFloat(characterSpacing)
        antialiasText = antialias
        usesLigatures = ligatures; usesBoldFont = useBold; usesItalicFont = useItalic
        resetCaches(); cellDimension = computeFontDimensions()
        _ = processSizeChange(newSize:frame.size); updateCaretView(); updateCursorPosition(); needsDisplay = true
    }
    public var fontVariantResolver: ((NSFont,NSFontTraitMask)->NSFont?)? {
        didSet { fontSet = FontSet(font:font,resolver:fontVariantResolver); resetFont() }
    }
    var playbackUnderlays:[Int:CGImage] = [:]
    private(set) var unicodeFonts:[(ClosedRange<UInt32>,NSFont)] = []
    public func configureUnicodeFonts(_ fonts:[(ClosedRange<UInt32>,NSFont)]) {
        if unicodeFonts.elementsEqual(fonts,by:{ $0.0 == $1.0 && $0.1.isEqual($1.1) }) { return }
        unicodeFonts = fonts
        resetCaches()
        needsDisplay = true
    }
    private var styleOverrides:[String:NSFont] = [:]
    public func configureStyleFonts(_ fonts:[String:NSFont]) {
        if fonts.count == styleOverrides.count && fonts.allSatisfy({ key,value in
            guard let old = styleOverrides[key] else { return false }
            return old.pointSize == value.pointSize && old.fontDescriptor.isEqual(value.fontDescriptor)
        }) { return }
        styleOverrides = fonts
        resetCaches()
        needsDisplay = true
    }
    func styleFont(bold:Bool,italic:Bool,faint:Bool) -> NSFont? {
        if styleOverrides.isEmpty { return nil }
        if faint && !bold { return styleOverrides[italic ? "faintItalic" : "faint"] }
        if bold { return styleOverrides[italic ? "boldItalic" : "bold"] }
        return italic ? styleOverrides["italic"] : nil
    }
    public var fontVariants: [String:NSFont] {
        ["regular":fontSet.normal,"bold":fontSet.bold,"italic":fontSet.italic,"boldItalic":fontSet.boldItalic].merging(styleOverrides) { _,override in override }
    }
    var fontSet: FontSet

    /// When true, repeated text keys are left to AppKit so its accent menu can appear.
    /// By default, repeats bypass AppKit's input context and go to the terminal.
    /// This cannot enable the menu when `ApplePressAndHoldEnabled` is false in defaults.
    public var pressAndHoldShowsAccentMenu = false
    private var repeatableTextKey: (keyCode: UInt16, text: String)?
    private var keyDownCode: UInt16?
    var keyboardInputTime: UInt64?

    // Only a send from a key event can qualify the next small output batch.
    // A single timestamp suffices, even if a key generates several writes.
    func noteKeyboardSend() {
        guard keyDownCode != nil, coalesceOutputCallbacks, usesGPU, !pendingDisplay else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= lastDisplayUpdateNanoseconds, now-lastDisplayUpdateNanoseconds >= outputDisplayIntervalNanoseconds else { return }
        keyboardInputTime = now
    }

    func consumeKeyboardEcho(now: UInt64) -> Bool {
        guard let input = keyboardInputTime else { return false }
        keyboardInputTime = nil
        return now >= input && now-input <= 50_000_000 && coalesceOutputCallbacks && usesGPU &&
            terminal.displayBuffer === terminal.buffer && !terminal.userScrolling &&
            !terminal.buffer.hasAnyImages && !selection.active && !isComposing &&
            terminalEffect == nil && !commandActive && urlPreview == nil
    }

    var isComposing = false
    var metalCaptureStyleGeneration: UInt64 = 0
    private let metalControllerLock = NSLock()
    private var storedMetalRenderController: MetalRenderController?
    // Diagnostics may read counters off-main while main detaches a view. Take
    // a strong controller snapshot under a lock before reading its own stats.
    var metalRenderController: MetalRenderController? {
        get {
            metalControllerLock.lock();defer { metalControllerLock.unlock() }
            return storedMetalRenderController
        }
        set {
            precondition(Thread.isMainThread)
            metalControllerLock.lock()
            let retired = storedMetalRenderController
            storedMetalRenderController = newValue
            metalControllerLock.unlock()
            withExtendedLifetime(retired) {}
        }
    }
    var lineRenderCache: [ObjectIdentifier:CachedViewLine] = [:]
    private var metalUnavailable = false
    private var metalNeedsNativeRecovery = false
    private var metalLifecycleObservers: [NSObjectProtocol] = []
    private struct MetalVisibilityState: Equatable {
        let attached: Bool
        let visible: Bool
        let occluded: Bool
        let miniaturized: Bool
        let hidden: Bool
        let applicationHidden: Bool
        let scale: CGFloat
        let screen: ObjectIdentifier?
    }
    private var metalVisibilityState: MetalVisibilityState?
    /// Expand the post-processing surface to the enclosing pane while keeping
    /// the grid, mouse coordinates and terminal dimensions unchanged.
    public var effectsFillSuperview = false { didSet { needsDisplay = true } }
    public var terminalEffect: TerminalEffect? {
        didSet {
            decayTimer?.invalidate()
            decayTimer = nil
            invalidateRendererVisibility()
        }
    }
    public var effectStrength: Float = 0.8 { didSet { needsDisplay = true } }
    private var decayTimer: Timer?
    var effectDecayActive:Bool { decayTimer != nil }
    private var decayUntil: TimeInterval = 0
    func scheduleEffectDecay() {
        guard terminalEffect?.name == TerminalEffect.Preset.phosphor.rawValue, usesGPU,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        decayUntil = ProcessInfo.processInfo.systemUptime+0.75
        guard decayTimer == nil else { return }
        let t = Timer(timeInterval:1.0/30,repeats:true) { [weak self] timer in
            guard let self,self.decayTimer === timer else { timer.invalidate(); return }
            if !self.metalDisplayVisible || ProcessInfo.processInfo.systemUptime >= self.decayUntil {
                timer.invalidate()
                self.decayTimer = nil
            }
            // One last frame without history clears quantised residual pixels.
            self.needsDisplay = true
        }
        decayTimer = t
        RunLoop.main.add(t,forMode:.common)
    }
    public var usesGPU = true {
        didSet {
            guard usesGPU != oldValue else { return }
            invalidateRendererVisibility()
            metalNeedsNativeRecovery = false
            if !usesGPU { metalRenderController?.layer.isHidden = true }
        }
    }
    /// Invalidates pending/in-flight commit eligibility while retaining the
    /// completed image. Call before an origin-only window visibility animation.
    public func invalidateRendererVisibility() {
        precondition(Thread.isMainThread)
        keyboardInputTime = nil
        metalRenderController?.invalidate()
        needsDisplay = true
    }
    private var metalDisplayVisible: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible) &&
            !isHiddenOrHasHiddenAncestor && !(NSApp?.isHidden ?? false)
    }
    private func prepareMetalController(offscreen: Bool) -> MetalRenderController? {
        precondition(Thread.isMainThread)
        guard usesGPU,!metalUnavailable,let layer,window != nil,
              offscreen || metalDisplayVisible else { return nil }
        if metalNeedsNativeRecovery { metalNeedsNativeRecovery = false;return nil }
        if metalRenderController == nil {
            guard let controller = MetalRenderController() else { metalUnavailable = true;return nil }
            controller.didFail = { [weak self,weak controller] in
                guard let self,let controller,self.metalRenderController === controller else { return }
                self.metalNeedsNativeRecovery = true
                controller.layer.isHidden = true
                self.needsDisplay = true
            }
            metalRenderController = controller
            layer.addSublayer(controller.layer);caretView?.layer?.zPosition = 10
        }
        return metalRenderController
    }
    /// Prepare the pipeline before a live window transition without drawing a frame.
    public func prepareGPUForPresentation() {
        guard metalRenderController == nil, !metalNeedsNativeRecovery else { return }
        _ = prepareMetalController(offscreen:true)
    }

    /// Captures an exact GPU-rendered terminal surface, excluding chrome/caret.
    public func gpuFrameImage(offscreen: Bool = false) -> CGImage? {
        guard let controller = prepareMetalController(offscreen:offscreen) else { return nil }
        return controller.image(self,offscreen:offscreen)
    }
    public var measuresFrames = false {
        didSet { if !measuresFrames { previousGrid = [] } }
    }
    public private(set) var nativeFrames = 0
    public private(set) var nativeFrameTime: Double?
    public private(set) var changedCells = 0
    private var previousGrid: [CharData] = []
    private func measureChanges() {
        let b = terminal.displayBuffer
        guard b.cols*b.rows <= 250000 else { previousGrid = []; changedCells = 0; return }
        var cells: [CharData] = []
        cells.reserveCapacity(b.cols*b.rows)
        var changes = 0
        for y in b.yDisp..<min(b.lines.count,b.yDisp+b.rows) {
            let line = b.lines[y]
            for x in 0..<min(line.count,b.cols) {
                let cell = line[x], i = cells.count
                if i >= previousGrid.count || cell.code != previousGrid[i].code || cell.width != previousGrid[i].width || cell.attribute != previousGrid[i].attribute { changes += 1 }
                cells.append(cell)
            }
        }
        previousGrid = cells
        changedCells = changes
    }
    public var glyphHitRate: Double? {
        guard let s = metalRenderController?.statistics,s.glyphRequests > 0 else { return nil }
        return Double(s.glyphHits)/Double(s.glyphRequests)
    }
    public var shapeHitRate: Double? {
        guard let s = metalRenderController?.statistics,s.shapeCacheHits+s.shapedSegments > 0 else { return nil }
        return Double(s.shapeCacheHits)/Double(s.shapeCacheHits+s.shapedSegments)
    }
    public var gpuPresentedFrames: Int { metalRenderController?.statistics.presentedFrames ?? 0 }
    public var gpuRenderedFrames: Int { metalRenderController?.statistics.renderedFrames ?? 0 }
    public var gpuRasterizedMasks: Int { metalRenderController?.statistics.rasterizedMasks ?? 0 }
    public var gpuAtlasGrowths: Int { metalRenderController?.statistics.atlasGrowths ?? 0 }
    public var gpuAtlasBytes: Int { metalRenderController?.statistics.atlasBytes ?? 0 }
    public var gpuDrawBatches: Int { metalRenderController?.statistics.drawBatches ?? 0 }
    public var gpuRasterizedRows: Int { metalRenderController?.statistics.rasterizedRows ?? 0 }
    public var gpuLastSubmissionSeconds: Double { metalRenderController?.statistics.lastSubmissionSeconds ?? 0 }
    public var gpuLastDrawableWaitSeconds: Double { metalRenderController?.statistics.lastDrawableWaitSeconds ?? 0 }
    public var gpuLastDeviceSeconds: Double? { metalRenderController?.statistics.lastDeviceSeconds }
    /// One lock-backed snapshot. GPU completion age is separate from actual
    /// display presentation; exact capture/wait barriers do not inflate normals.
    public var gpuFrameQueueStatistics: [String:UInt64] {
        guard let stats = metalRenderController?.queueStatistics else { return [:] }
        return [
            "acceptedNormalFrames":stats.acceptedNormalFrames,"committedNormalFrames":stats.committedNormalFrames,
            "completedNormalFrames":stats.completedNormalFrames,"coalescedNormalFrames":stats.coalescedNormalFrames,
            "discardedNormalFrames":stats.discardedNormalFrames,"supersededByBarrierFrames":stats.supersededByBarrierFrames,
            "failedNormalFrames":stats.failedNormalFrames,"acceptedBarriers":stats.acceptedBarriers,
            "completedBarriers":stats.completedBarriers,"activeCount":UInt64(stats.activeCount),
            "pendingCount":UInt64(stats.pendingCount),"maximumActiveCount":UInt64(stats.maximumActiveCount),
            "maximumPendingCount":UInt64(stats.maximumPendingCount),"retainedByteCount":UInt64(stats.retainedByteCount),
            "maximumRetainedByteCount":UInt64(stats.maximumRetainedByteCount),
            "lastCompletionAgeNanoseconds":stats.lastCompletionAgeNanoseconds,
            "maximumCompletionAgeNanoseconds":stats.maximumCompletionAgeNanoseconds,
            "lastAcceptedNormalIdentifier":stats.lastAcceptedNormalIdentifier,
            "lastAcceptedNormalCapturedAtNanoseconds":stats.lastAcceptedNormalCapturedAtNanoseconds,
            "lastCompletedNormalIdentifier":stats.lastCompletedNormalIdentifier,
            "lastCompletedNormalCapturedAtNanoseconds":stats.lastCompletedNormalCapturedAtNanoseconds
        ]
    }
    /// Waiting/capture are exact barriers; ordinary display admission may be
    /// asynchronous and never reports GPU completion merely because accepted.
    @discardableResult public func renderGPUFrame(waitForCompletion: Bool = false,offscreen: Bool = false) -> Bool {
        guard let controller = prepareMetalController(offscreen:offscreen) else { return false }
        let success = controller.render(self,waitForCompletion:waitForCompletion,offscreen:offscreen)
        if !offscreen { controller.layer.isHidden = !success }
        return success
    }

    /// The font to use to render the terminal
    public var font: NSFont {
        get {
            return fontSet.normal
        }
        set {
            let previous = cellDimension
            fontSet = FontSet (font: newValue,resolver:fontVariantResolver)
            resetFont()
            if previous != cellDimension { selectNone() }
        }
    }
    
    public init(frame: CGRect, font: NSFont?) {
        self.fontSet = FontSet (font: font ?? FontSet.defaultFont)

        super.init (frame: frame)
        setup()
    }
    
    public override init (frame: CGRect)
    {
        self.fontSet = FontSet (font: FontSet.defaultFont)
        super.init (frame: frame)
        setup()
    }
    
    public required init? (coder: NSCoder)
    {
        self.fontSet = FontSet (font: FontSet.defaultFont)
        super.init (coder: coder)
        setup()
    }
    
    private func setup()
    {
        wantsLayer = true
        // Preserve the pixel size of a retained native/fallback frame while
        // AppKit resizes the backing layer and schedules its replacement.
        layerContentsPlacement = .topLeft
        layerContentsRedrawPolicy = .duringViewResize
        isBigSur = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 11, minorVersion: 0, patchVersion: 0))
        if isBigSur {
            disableFullRedrawOnAnyChanges = true
        }
        if #available(macOS 14, *) {
            self.clipsToBounds = true
        }
        setupScroller()
        setupOptions()
        terminal.registerOscHandler(code: 21) { [weak self] in self?.dynamicColors($0) }
        terminal.registerOscHandler(code: 22) { [weak self] in self?.setPointerShape($0) }
        setupProgressBar()
        setupFocusNotification()
    }
    
    func startDisplayUpdates ()
    {
        // A PTY chunk may scroll thousands of lines. Preserve the model and
        // delegate events while applying AppKit scrollbar geometry only once,
        // after selection restoration and the complete chunk have settled.
        if outputUpdateDepth == 0,coalesceOutputCallbacks {
            ownsOutputCallbackBatch = terminal.beginCoalescingOutputCallbacks()
        }
        outputUpdateDepth += 1
    }
    
    func suspendDisplayUpdates()
    {
        precondition(outputUpdateDepth > 0)
        if outputUpdateDepth == 1,ownsOutputCallbackBatch {
            ownsOutputCallbackBatch = false
            terminal.endCoalescingOutputCallbacks()
        }
        outputUpdateDepth -= 1
        if outputUpdateDepth == 0 && pendingScrollerUpdate {
            pendingScrollerUpdate = false
            updateScroller()
        }
    }
    
    var becomeMainObserver, resignMainObserver: NSObjectProtocol?
    
    deinit {
        metalRenderController?.close()
        for observer in metalLifecycleObservers { NotificationCenter.default.removeObserver(observer) }
        if let becomeMainObserver {
            NotificationCenter.default.removeObserver (becomeMainObserver)
        }
        if let resignMainObserver {
            NotificationCenter.default.removeObserver (resignMainObserver)
        }
        textBlinkTimer?.invalidate()
        progressReportTimer?.invalidate()
    }
    
    func setupFocusNotification() {
        becomeMainObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] notification in
            guard let self, let changed = notification.object as? NSWindow, changed === self.window else { return }
            self.caretView.updateCursorStyle()
        }
        resignMainObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] notification in
            guard let self, let changed = notification.object as? NSWindow, changed === self.window else { return }
            self.caretView.disableAnimations()
            self.caretView.updateView()
        }
    }

    private func setupProgressBar() {
        let bar = TerminalProgressBarView(frame: .zero)
        bar.isHidden = true
        if let scroller {
            addSubview(bar, positioned: .above, relativeTo: scroller)
        } else {
            addSubview(bar)
        }
        progressBarView = bar
        updateProgressBarFrame()
    }

    private func updateProgressBarFrame() {
        guard let progressBarView else { return }
        let height: CGFloat = 2
        progressBarView.frame = CGRect(x: 0, y: bounds.height - height, width: bounds.width, height: height)
    }

    private func resolveProgress(for report: Terminal.ProgressReport) -> UInt8? {
        switch report.state {
        case .remove:
            return nil
        case .set:
            return report.progress ?? 0
        case .error:
            return report.progress ?? lastProgressValue
        case .indeterminate:
            return nil
        case .pause:
            return report.progress ?? lastProgressValue ?? 100
        }
    }

    private func resetProgressReportTimer() {
        progressReportTimer?.invalidate()
        progressReportTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: false) { [weak self] _ in
            self?.clearProgressReport()
        }
    }

    private func clearProgressReport() {
        progressReportTimer?.invalidate()
        progressReportTimer = nil
        lastProgressValue = nil
        progressBarView?.apply(state: .remove, progress: nil)
    }

    private func handleProgressReport(_ report: Terminal.ProgressReport) {
        if report.state == .remove {
            clearProgressReport()
            return
        }

        let resolvedProgress = resolveProgress(for: report)
        if let resolvedProgress {
            lastProgressValue = resolvedProgress
        }
        progressBarView?.apply(state: report.state, progress: resolvedProgress)
        resetProgressReportTimer()
    }
    
    func setupOptions ()
    {
        setupOptions (width: getEffectiveWidth (size: bounds.size), height: bounds.height)
        layer?.backgroundColor = nativeBackgroundColor.cgColor
    }

    /// This controls whether the backspace should send ^? or ^H, the default is ^?
    public var backspaceSendsControlH: Bool = false
    
    var _nativeFg, _nativeBg: TTColor!
    var settingFg = false, settingBg = false
    /**
     * This will set the native foreground color to the specified native color (UIColor or NSColor)
     * and will have this reflected into the underlying's terminal `foregroundColor` and
     * `backgroundColor`
     */
    public var nativeForegroundColor: NSColor {
        get { _nativeFg }
        set {
            if settingFg { return }
            settingFg = true
            _nativeFg = newValue
            terminal.foregroundColor = nativeForegroundColor.getTerminalColor ()
            settingFg = false
        }
    }

    /**
     * This will set the native foreground color to the specified native color (UIColor or NSColor)
     * and will have this reflected into the underlying's terminal `foregroundColor` and
     * `backgroundColor`
     */
    public var nativeBackgroundColor: NSColor {
        get { _nativeBg }
        set {
            if settingBg { return }
            settingBg = true
            _nativeBg = newValue
            terminal.backgroundColor = nativeBackgroundColor.getTerminalColor ()
            settingBg = false
        }
    }
    
    /// Controls weather to use high ansi colors, if false terminal will use bold text instead of high ansi colors
    public var brightenBold = true { didSet { if oldValue != brightenBold { resetCaches(); needsDisplay = true } } }
    public var faintColour = "dim" { didSet { if oldValue != faintColour { resetCaches(); needsDisplay = true } } }
    public var useBrightColors: Bool = true { didSet { if oldValue != useBrightColors { resetCaches(); needsDisplay = true } } }

    /// When true, block element (U+2580-U+259F) and box drawing (U+2500-U+257F) characters use custom rendering.
    public var customBlockGlyphs: Bool = true {
        didSet {
            resetCaches()
            terminal.updateFullScreen()
            queuePendingDisplay()
        }
    }

    /// When true, custom block/box glyphs use anti-aliasing instead of pixel-aligned edges.
    public var antiAliasCustomBlockGlyphs: Bool = false {
        didSet {
            resetCaches()
            terminal.updateFullScreen()
            queuePendingDisplay()
        }
    }
    
    /// Controls the color for the caret
    public var caretColor: NSColor {
        get { caretView.caretColor }
        set { caretView.caretColor = newValue }
    }

    /// Controls the color for the text in the caret when using a block cursor, if not set
    /// the cursor will render with the foreground color
    public var caretTextColor: NSColor? {
        get { caretView.caretTextColor }
        set { caretView.caretTextColor = newValue }
    }

    var colorDefaults: [String: NSColor?] = [:]
    var selectionInk: NSColor?
    var _selectedTextBackgroundColor = NSColor.selectedTextBackgroundColor
    /// The color used to render the selection
    public var selectedTextBackgroundColor: NSColor {
        get {
            return _selectedTextBackgroundColor
        }
        set {
            if _selectedTextBackgroundColor != newValue { resetCaches() }
            _selectedTextBackgroundColor = newValue
        }
    }

    func backingScaleFactor () -> CGFloat
    {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
    }
    
    @objc
    func scrollerActivated ()
    {
        switch scroller.hitPart {
        case .decrementPage:
            pageUp()
            scroller.doubleValue =  scrollPosition
        case .incrementPage:
            pageDown()
            scroller.doubleValue =  scrollPosition
        case .knob:
            scroll(toPosition: scroller.doubleValue)
        case .knobSlot:
            print ("Scroller .knobSlot clicked")
        case .noPart:
            print ("Scroller .noPart clicked")
        case .decrementLine:
            print ("Scroller .decrementLine clicked")
        case .incrementLine:
            print ("Scroller .incrementLine clicked")
        default:
            print ("Scroller: New value introduced")
        }
    }

    let scrollerStyle: NSScroller.Style = .legacy
    func getScrollerFrame() -> CGRect {
        let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: scrollerStyle)
        return NSRect(x: bounds.maxX - scrollerWidth, y: 0, width: scrollerWidth, height: bounds.height)
    }

    func setupScroller()
    {
        let scrollerFrame = getScrollerFrame()
        if scroller == nil {
            scroller = NSScroller(frame: scrollerFrame)
        } else {
            scroller?.frame = scrollerFrame
        }
        scroller.autoresizingMask = [.minXMargin, .height]
        scroller.scrollerStyle = scrollerStyle
        scroller.knobProportion = 0.1
        scroller.isEnabled = false
        addSubview (scroller)
        if let progressBarView {
            addSubview(progressBarView, positioned: .above, relativeTo: scroller)
        }
        scroller.action = #selector(scrollerActivated)
        scroller.target = self
    }

    func updateScrollerFrame() {
        scroller?.frame = getScrollerFrame()
    }

    /// This method sents the `nativeForegroundColor` and `nativeBackgroundColor`
    /// to match macOS default colors for text and its background.
    public func configureNativeColors ()
    {
        self.nativeForegroundColor = NSColor.textColor
        self.nativeBackgroundColor = NSColor.textBackgroundColor
    }
    
    open func bufferActivated(source: Terminal) {
        window?.invalidateCursorRects(for: self)
        updateScroller ()
    }
    
    open func send(source: Terminal, data: ArraySlice<UInt8>) {
        terminalDelegate?.send (source: self, data: data)
    }
        
    /**
     * Given the current set of columns and rows returns a frame that would host this control.
     */
    open func getOptimalFrameSize () -> NSRect
    {
        return NSRect (x: 0, y: 0, width: cellDimension.width * CGFloat(terminal.cols) + scroller.frame.width, height: cellDimension.height * CGFloat(terminal.rows))
    }
    
    func getEffectiveWidth (size: CGSize) -> CGFloat
    {
        return (size.width-scroller.frame.width)
    }
    
    open func scrolled(source terminal: Terminal, yDisp: Int) {
        //selectionView.notifyScrolled(source: terminal)
        updateScroller()
        if notifyScrollChanges {
            terminalDelegate?.scrolled(source:self,position:scrollPosition)
        }
    }

    /// Emit per-line terminal-output scroll callbacks. Hosts which do not use
    /// them can opt out without changing scrollbar updates or user scrolling.
    public var notifyScrollChanges = true
    
    open func linefeed(source: Terminal) {
        // Selection ranges are adjusted after the complete output chunk is parsed.
    }
    
    /// This vaiable controls whether mouse events are sent to the application running under the
    /// terminal if it has requested the data.   This poses a problem for selection, so users
    /// need a way of toggling this behavior.
    public var allowMouseReporting: Bool = true {
        didSet {
            if oldValue != allowMouseReporting { window?.invalidateCursorRects(for: self) }
        }
    }

    /**
     * If set to true, this will call the TerminalViewDelegate's rangeChanged method
     * when there are changes that are being performed on the UI
     */
    public var notifyUpdateChanges = false

    func updateDebugDisplay()
    {
        debug?.update()
    }
    
    func updateScroller () {
        guard outputUpdateDepth == 0 else {
            pendingScrollerUpdate = true
            return
        }
        // AppKit recomputes the scroller's layer geometry even for redundant
        // assignments. Alternate-screen output and a full history often leave
        // these values unchanged across successive chunks.
        let enabled = canScroll, position = scrollPosition, proportion = scrollThumbsize
        if scroller.isEnabled != enabled { scroller.isEnabled = enabled }
        if scroller.doubleValue != position { scroller.doubleValue = position }
        if scroller.knobProportion != proportion { scroller.knobProportion = proportion }
    }
    
    var userScrolling = false

    override open func viewWillDraw() {
        
        // Starting with BigSur, it looks like even sending one pixel to be redrawn will trigger
        // a call to draw() for the whole surface
        if disableFullRedrawOnAnyChanges {
            let layer = self.layer
            layer?.contentsFormat = .RGBA8Uint
        }
    }
    #if false
    override open func setNeedsDisplay(_ invalidRect: NSRect) {
        print ("setNeeds: \(invalidRect)")
        super.setNeedsDisplay(invalidRect)
    }
    #endif
    
    func getCurrentGraphicsContext () -> CGContext?
    {
        NSGraphicsContext.current?.cgContext
    }
    
    private var textBlinkTimer: Timer?
    public private(set) var textBlinkVisible = true
    public var textBlinkTimerRunning: Bool { textBlinkTimer != nil }
    private func blinkingTextRows() -> [Int] {
        let buffer = terminal.displayBuffer
        let end = min(buffer.lines.count,buffer.yDisp+terminal.rows)
        guard buffer.yDisp < end else { return [] }
        let columns = terminal.cols
        return (buffer.yDisp..<end).filter { buffer.lines[$0].hasBlink(inFirst: columns) }
    }
    private func updateTextBlinkTimer() {
        guard window?.isVisible == true,!isHiddenOrHasHiddenAncestor,!blinkingTextRows().isEmpty else {
            textBlinkTimer?.invalidate(); textBlinkTimer = nil
            if !textBlinkVisible { textBlinkVisible = true; needsDisplay = true }
            return
        }
        guard textBlinkTimer == nil else { return }
        let timer = Timer(timeInterval:0.5,repeats:true) { [weak self] _ in
            guard let self else { return }
            self.updateTextBlinkTimer()
            guard self.textBlinkTimer != nil else { return }
            self.textBlinkVisible.toggle()
            let buffer = self.terminal.displayBuffer
            for row in self.blinkingTextRows() {
                self.setNeedsDisplay(NSRect(x:0,y:self.bounds.height-CGFloat(row-buffer.yDisp+1)*self.cellDimension.height,width:self.bounds.width,height:self.cellDimension.height))
            }
        }
        timer.tolerance = 0.025; RunLoop.main.add(timer,forMode:.common); textBlinkTimer = timer
    }
    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        invalidateRendererVisibility()
        super.viewWillMove(toWindow:newWindow)
    }
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        invalidateRendererVisibility()
        if window == nil {
            metalRenderController?.close();metalRenderController?.layer.removeFromSuperlayer()
            metalRenderController = nil
        }
        installMetalLifecycleObservers();refreshMetalVisibility();updateTextBlinkTimer()
    }
    private func installMetalLifecycleObservers() {
        let center = NotificationCenter.default
        for observer in metalLifecycleObservers { center.removeObserver(observer) }
        metalLifecycleObservers.removeAll()
        if let window {
            let notifications: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,NSWindow.didExposeNotification,
                NSWindow.didChangeBackingPropertiesNotification,NSWindow.didChangeScreenNotification,
                NSWindow.willCloseNotification
            ]
            for name in notifications {
                metalLifecycleObservers.append(center.addObserver(forName:name,object:window,queue:.main) { [weak self] note in
                    guard let self else { return }
                    if note.name == NSWindow.willCloseNotification {
                        self.invalidateRendererVisibility();self.metalRenderController?.close()
                        self.metalRenderController?.layer.removeFromSuperlayer();self.metalRenderController = nil
                    } else {
                        self.refreshMetalVisibility()
                        if note.name == NSWindow.didExposeNotification,self.metalDisplayVisible {
                            self.metalRenderController?.invalidateViewport()
                            self.needsDisplay = true
                        }
                    }
                })
            }
        }
        for name in [NSApplication.didHideNotification,NSApplication.didUnhideNotification,NSApplication.didChangeScreenParametersNotification] {
            metalLifecycleObservers.append(center.addObserver(forName:name,object:NSApp,queue:.main) { [weak self] _ in self?.refreshMetalVisibility() })
        }
    }
    public var terminalCellSize: CGSize {
        CGSize(width: cellDimension.width, height: cellDimension.height)
    }

    private func refreshMetalVisibility() {
        terminal?.updateVisibility(metalDisplayVisible)
        if #available(macOS 12.0, *) {
            outputDisplayIntervalNanoseconds = Self.outputDisplayInterval(maximumFramesPerSecond:window?.screen?.maximumFramesPerSecond ?? 60)
        }
        let state = MetalVisibilityState(attached:window != nil,visible:window?.isVisible ?? false,
            occluded:!(window?.occlusionState.contains(.visible) ?? false),miniaturized:window?.isMiniaturized ?? false,
            hidden:isHiddenOrHasHiddenAncestor,applicationHidden:NSApp?.isHidden ?? false,scale:backingScaleFactor(),
            screen:window?.screen.map(ObjectIdentifier.init))
        guard state != metalVisibilityState else { return }
        metalVisibilityState = state
        invalidateRendererVisibility()
    }
    public override func viewDidHide() { super.viewDidHide();refreshMetalVisibility() }
    public override func viewDidUnhide() { super.viewDidUnhide();refreshMetalVisibility() }
    public override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties();refreshMetalVisibility() }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance();invalidateRendererVisibility() }
    private func rasterizedImage(in rect: NSRect,width: Int,height: Int) -> CGImage? {
        guard rect.width > 0,rect.height > 0,width > 0,height > 0,
              let context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext:context,flipped:false)
        context.scaleBy(x:CGFloat(width)/rect.width,y:CGFloat(height)/rect.height)
        context.translateBy(x:-rect.minX,y:-rect.minY)
        draw(rect); NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
    public override func cacheDisplay(in rect: NSRect,to bitmap: NSBitmapImageRep) {
        // NSView cannot snapshot a CAMetalLayer. Render explicitly, independent
        // of the backing layer's AppKit clipping and coordinate state.
        guard usesGPU,bitmap.bitsPerPixel == 32,bitmap.bitsPerSample == 8,!bitmap.isPlanar,
              let target = bitmap.bitmapData,
              let image = rasterizedImage(in:rect,width:bitmap.pixelsWide,height:bitmap.pixelsHigh),
              let data = image.dataProvider?.data,let source = CFDataGetBytePtr(data) else { super.cacheDisplay(in:rect,to:bitmap); return }
        let first = bitmap.bitmapFormat.contains(.alphaFirst)
        let straight = bitmap.bitmapFormat.contains(.alphaNonpremultiplied)
        let little = bitmap.bitmapFormat.contains(.thirtyTwoBitLittleEndian)
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let input = source+y*image.bytesPerRow+x*4,output = target+y*bitmap.bytesPerRow+x*4
                let alpha = Int(input[3])
                var rgba = [input[0],input[1],input[2],input[3]]
                if straight,alpha > 0 { for channel in 0..<3 { rgba[channel] = UInt8(min(255,(Int(rgba[channel])*255+alpha/2)/alpha)) } }
                var ordered = first ? [rgba[3],rgba[0],rgba[1],rgba[2]] : rgba
                if little { ordered.reverse() }
                for channel in 0..<4 { output[channel] = ordered[channel] }
            }
        }
    }
    public override var wantsUpdateLayer: Bool { usesGPU }
    // For a focused, idle terminal the first echo can join the compositor's
    // upcoming frame without waiting for AppKit to request a layer update.
    // Keep layout, overlays and in-flight work on the normal display path.
    func submitKeyboardEcho() -> Bool {
        guard usesGPU, !metalNeedsNativeRecovery, !measuresFrames,
              !needsDisplay, !needsLayout, !inLiveResize, metalDisplayVisible,
              window?.isKeyWindow == true, window?.firstResponder === self,
              let controller = metalRenderController, !controller.layer.isHidden,
              controller.queueStatistics.activeCount == 0 else { return false }
        return updateMetalContents()
    }

    private func updateMetalContents() -> Bool {
        guard renderGPUFrame() else { return false }
        layer?.contents = nil
        updateTextBlinkTimer()
        return true
    }

    public override func updateLayer() {
        if measuresFrames { measureChanges() }
        // Hidden windows keep their completed image and admit no normal work.
        if usesGPU,!metalDisplayVisible { return }
        if updateMetalContents() { return }
        let scale = backingScaleFactor()
        metalRenderController?.layer.isHidden = true
        layer?.contents = rasterizedImage(in:bounds,width:Int(ceil(bounds.width*scale)),height:Int(ceil(bounds.height*scale)))
        layer?.contentsScale = scale
    }
    /// Completes only the terminal surface in the supplied bitmap context.
    /// Caret, link previews and AppKit timer maintenance are separate UI work.
    public func renderCPUFrame(in context: CGContext,dirtyRect: NSRect? = nil,inkOnly:Bool = false) {
        let rect = dirtyRect ?? bounds
        let replaceContext = NSGraphicsContext.current?.cgContext !== context
        if replaceContext { NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext:context,flipped:false) }
        defer { if replaceContext { NSGraphicsContext.restoreGraphicsState() } }
        context.clear(rect)
        drawTerminalContents(dirtyRect:rect,context:context,bufferOffset:terminal.displayBuffer.yDisp,inkOnly:inkOnly)
    }

    override public func draw (_ dirtyRect: NSRect) {
        if measuresFrames { measureChanges() }
        let begin = measuresFrames ? CACurrentMediaTime() : 0
        defer {
            if measuresFrames { nativeFrames &+= 1; nativeFrameTime = CACurrentMediaTime()-begin }
        }
        guard let currentContext = getCurrentGraphicsContext() else {
            return
        }
        // A transparent cell fill uses source-over; it cannot erase old glyph pixels.
        // Clear the terminal's isolated backing layer before repainting the damaged area.
        currentContext.clear(dirtyRect)
        drawTerminalContents (dirtyRect: dirtyRect, context: currentContext, bufferOffset: terminal.displayBuffer.yDisp)
        drawLinkUnderline(currentContext)
        updateTextBlinkTimer()
    }
    
    public override func cursorUpdate(with event: NSEvent)
    {
        if event.modifierFlags.contains(.command),link(at:event) != nil { NSCursor.pointingHand.set() } else { terminalPointer(event.modifierFlags).set() }
    }
    
    func makeFirstResponder ()
    {
        window?.makeFirstResponder (self)
    }

    private static var pendingGridResizes: [ObjectIdentifier: TerminalView]?

    /// Apply only the final grid size from a synchronous group of nested
    /// layout changes. Reflow at a temporary width can truncate the cursor row.
    public static func withDeferredGridResizes(_ layout: () -> Void) {
        if pendingGridResizes != nil { layout(); return }
        pendingGridResizes = [:]
        layout()
        let pending = pendingGridResizes
        pendingGridResizes = nil
        for view in pending?.values ?? [:].values {
            view.processSizeChange(newSize: view.frame.size)
            view.updateCursorPosition(animate: false)
        }
    }

    open override func setFrameSize(_ newSize: NSSize) {
        let resizing = newSize != frame.size
        if resizing { invalidateRendererVisibility() }
        super.setFrameSize(newSize)
        updateScrollerFrame()
        updateProgressBarFrame()
        if TerminalView.pendingGridResizes != nil {
            TerminalView.pendingGridResizes?[ObjectIdentifier(self)] = self
            return
        }
        processSizeChange(newSize: frame.size)
        // Reflow can move the cursor and the viewport before the next PTY write.
        updateCursorPosition(animate: !resizing)
    }

    public override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        updateScroller()
        updateProgressBarFrame()
    }
    
    private var _hasFocus = false
    open var hasFocus : Bool {
        get {
            //print ("hasFocus: \(_hasFocus) window=\(window?.isKeyWindow)")
            return _hasFocus && (window?.isKeyWindow ?? true)
        }
        set {
            _hasFocus = newValue
            caretView.focused = newValue
        }
    }

    //
    // NSTextInputClient protocol implementation
    //
    open override func becomeFirstResponder() -> Bool {
        let response = super.becomeFirstResponder()
        if response {
            hasFocus = true
            caretView.updateCursorStyle()
            terminal.setTerminalFocus(true)
        }
        return response
    }
    
    public override func resignFirstResponder() -> Bool {
        let response = super.resignFirstResponder()
        if response {
            caretView.disableAnimations()
            hasFocus = false
            terminal.setTerminalFocus(false)
        }
        return response
    }
    
    open override var acceptsFirstResponder: Bool {
        get {
            return true
        }
    }
    
    // Tracking object, maintained by `startTracking` and `deregisterTrackingInterest`
    var tracking: NSTrackingArea? = nil
    
    // Turns on AppKit mouse event tracking - used both by the url highlighter and the mouse move,
    // when the client application has set MouseMove.anyEvent
    //
    // Can be invoked multiple times, use the "deregisterTrackingInterest" method to turn it off
    // which will take into account both the url highlighter state (which is bound to the command
    // key being pressed) and the client requirements
    func startTracking ()
    {
        if tracking == nil {
            tracking = NSTrackingArea (rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self, userInfo: [:])
            addTrackingArea(tracking!)
        }
    }
    
    // Can be invoked by both the keyboard handler monitoring the command key, and the
    // mouse tracking system, only when both are off, this is turned off.
    func deregisterTrackingInterest () {
        // Keep pointer tracking available in every pane, including a pane entered
        // with Command already held. Mouse reporting still follows the host mode.
    }
    public override func updateTrackingAreas() { super.updateTrackingAreas(); startTracking() }
    public override func mouseEntered(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { commandActive = true; previewLink(at:event) }
    }

    func turnOffUrlPreview ()
    {
        if commandActive {
            commandActive = false
            deregisterTrackingInterest()
            removePreviewUrl(); linkHoverPoint = nil; needsDisplay = true
        }
    }
    
    // If true, the Command key has been pressed
    var commandActive = false
    
    // We monitor the flags changed to enable URL previews on mouse-hover like iTerm
    // when the Command key is pressed.
    
    public override func flagsChanged(with event: NSEvent) {
        let modifierKeys: [UInt16:NSEvent.ModifierFlags] = [54:.command,55:.command,56:.shift,60:.shift,58:.option,61:.option,59:.control,62:.control,57:.capsLock]
        if let flag = modifierKeys[event.keyCode], let encoded = kittyKey(event,release:!event.modifierFlags.contains(flag)) { send(txt:encoded) }
        // Modifier events go to the first responder, even over another view.
        let inside = event.window === window && visibleRect.contains(convert(event.locationInWindow, from: nil))
        if inside && event.modifierFlags.contains(.command) {
            commandActive = true
            startTracking()
            
            previewLink(at:event)
        } else {
            if inside && (commandActive || event.keyCode == 56 || event.keyCode == 60) { terminalPointer(event.modifierFlags).set() }
            turnOffUrlPreview ()
        }
        needsDisplay = true
        super.flagsChanged(with: event)
    }
    
    public override func mouseExited(with event: NSEvent) {
        turnOffUrlPreview()
        super.mouseExited(with: event)
    }
    
    /// If set to true, the terminal treats the "Option" key as the Meta key in old terminals,
    /// which has the effect of sending the ESC character before the character that was
    /// entered.  Applications use this to provide bindings for Alt-keys, or in Emacs terms
    /// the Meta key (M-x stands for Meta-x, or pressing the option key and x).
    ///
    /// If this is set to `false`, then the key is passed to the OS, which produces the
    /// OS specific feature.
    public var optionAsMetaKey: Bool = true
    
    //
    // We capture a handful of keydown events and pre-process those, and then let
    // interpretKeyEvents do the rest of the work, that includes text-insertion, and
    // keybinding mapping.
    //
    // That is why we do not handle things like the return key here, instead those are
    // handled by doCommand below.
    //
    // This currently handles the function keys here, but probably should be done in
    // doCommand/noop: - but more research needs to take place to figure out the priority
    // of those keys.
    //
    open override func keyUp(with event: NSEvent) {
        if let encoded = kittyKey(event,release:true) { send(txt:encoded); return }
        super.keyUp(with:event)
    }

    open override func keyDown(with event: NSEvent) {
        let previousKeyDownCode = keyDownCode
        keyDownCode = event.keyCode
        defer { keyDownCode = previousKeyDownCode }
        if let encoded = kittyKey(event) { selection.active = false; send(txt:encoded); return }
        if !event.isARepeat { repeatableTextKey = nil }

        selection.active = false
        let eventFlags = event.modifierFlags
        
        // Handle Option-letter to send the ESC sequence plus the letter as expected by terminals
        if eventFlags.contains ([.option, .command]) {
            if event.charactersIgnoringModifiers == "o" {
                optionAsMetaKey.toggle()
            }
        } else if optionAsMetaKey && eventFlags.contains (.option) {
            if let rawCharacter = event.charactersIgnoringModifiers {
                if let fs = rawCharacter.unicodeScalars.first {
                    switch Int (fs.value) {
                    case NSLeftArrowFunctionKey:
                        send (EscapeSequences.emacsBack)
                        return
                    case NSRightArrowFunctionKey:
                        send (EscapeSequences.emacsForward)
                        return
                    default: break
                    }
                }
                send (EscapeSequences.cmdEsc)
                send (txt: rawCharacter)
            }
            return
        } else if eventFlags.contains (.control) {
            // Sends the control sequence
            if let ch = event.charactersIgnoringModifiers {
                if let fs = ch.unicodeScalars.first {
                    switch Int (fs.value) {
                    case NSLeftArrowFunctionKey:
                        send (EscapeSequences.controlLeft)
                        return
                    case NSRightArrowFunctionKey:
                        send (EscapeSequences.controlRight)
                        return
                    default:
                        break
                    }
                }
                send (applyControlToEventCharacters (ch))
                return
            }
        } else if eventFlags.contains (.function) {
            if let str = event.charactersIgnoringModifiers {
                if let fs = str.unicodeScalars.first {
                    let c = Int (fs.value)
                    switch c {
                    case NSF1FunctionKey:
                        send (EscapeSequences.cmdF [0])
                    case NSF2FunctionKey:
                        send (EscapeSequences.cmdF [1])
                    case NSF3FunctionKey:
                        send (EscapeSequences.cmdF [2])
                    case NSF4FunctionKey:
                        send (EscapeSequences.cmdF [3])
                    case NSF5FunctionKey:
                        send (EscapeSequences.cmdF [4])
                    case NSF6FunctionKey:
                        send (EscapeSequences.cmdF [5])
                    case NSF7FunctionKey:
                        send (EscapeSequences.cmdF [6])
                    case NSF8FunctionKey:
                        send (EscapeSequences.cmdF [7])
                    case NSF9FunctionKey:
                        send (EscapeSequences.cmdF [8])
                    case NSF10FunctionKey:
                        send (EscapeSequences.cmdF [9])
                    case NSF11FunctionKey:
                        send (EscapeSequences.cmdF [10])
                    case NSF12FunctionKey:
                        send (EscapeSequences.cmdF [11])
                    case NSDeleteFunctionKey:
                        send (EscapeSequences.cmdDelKey)
                        //                    case NSUpArrowFunctionKey:
                        //                        send (EscapeSequences.MoveUpNormal)
                        //                    case NSDownArrowFunctionKey:
                        //                        send (EscapeSequences.MoveDownNormal)
                        //                    case NSLeftArrowFunctionKey:
                        //                        send (EscapeSequences.MoveLeftNormal)
                        //                    case NSRightArrowFunctionKey:
                    //                        send (EscapeSequences.MoveRightNormal)
                    case NSPageUpFunctionKey:
                        pageUp ()
                    case NSPageDownFunctionKey:
                        pageDown()
                    default:
                        if !repeatText(event) { interpretKeyEvents([event]) }
                    }
                }
            }
            return
        }

        if !repeatText(event) { interpretKeyEvents([event]) }
    }

    /// Re-send committed plain text without letting AppKit's input context consume a repeat.
    private func repeatText(_ event: NSEvent) -> Bool {
        guard event.isARepeat, !isComposing, !pressAndHoldShowsAccentMenu,
              let key = repeatableTextKey,
              key.keyCode == event.keyCode,
              key.text == event.characters else {
            return false
        }
        insertText(key.text, replacementRange: NSRange(location: NSNotFound, length: 0))
        return true
    }

    private func isPlainPrintableText(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy {
            $0.value >= 0x20 && !($0.value >= 0x7f && $0.value <= 0x9f)
        }
    }
    
    public override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(insertNewline(_:)):
            send (EscapeSequences.cmdRet)
        case #selector(cancelOperation(_:)):
            send (EscapeSequences.cmdEsc)
        case #selector(deleteBackward(_:)):
            send ([(terminal.backarrowSendsBackspace ?? backspaceSendsControlH) ? 8 : 0x7f])
        case #selector(moveUp(_:)):
            sendKeyUp()
        case #selector(moveDown(_:)):
            sendKeyDown()
        case #selector(moveLeft(_:)):
            sendKeyLeft()
        case #selector(moveRight(_:)):
            sendKeyRight()
        case #selector(insertTab(_:)):
            send (EscapeSequences.cmdTab)
        case #selector(insertBacktab(_:)):
            send (EscapeSequences.cmdBackTab)
        case #selector(moveToBeginningOfLine(_:)):
            send (terminal.applicationCursor ? EscapeSequences.moveHomeApp : EscapeSequences.moveHomeNormal)
        case #selector(moveToEndOfLine(_:)):
            send (terminal.applicationCursor ? EscapeSequences.moveEndApp : EscapeSequences.moveEndNormal)
        case #selector(scrollPageUp(_:)):
            fallthrough
        case #selector(pageUp(_:)):
            if terminal.applicationCursor {
                send (EscapeSequences.cmdPageUp)
            } else {
                pageUp()
            }
        case #selector(scrollPageDown(_:)):
            fallthrough
        case #selector(pageDown(_:)):
            if terminal.applicationCursor {
                send (EscapeSequences.cmdPageDown)
            } else {
                pageDown()
            }
        case #selector(pageDownAndModifySelection(_:)):
            if terminal.applicationCursor {
                // TODO: view should scroll one page up.
            } else {
                send (EscapeSequences.cmdPageDown)
            }
        case #selector(moveWordLeft(_:)), #selector(moveWordBackward(_:)), #selector(moveToLeftEndOfLine(_:)):
            // Preserve native Option-word navigation without treating typed Option characters as Meta.
            send (EscapeSequences.emacsBack)
        case #selector(moveWordRight(_:)), #selector(moveWordForward(_:)), #selector(moveToRightEndOfLine(_:)):
            send (EscapeSequences.emacsForward)
        default:
            print ("Unhandle selector \(selector)")
        }
    }
    
    // NSTextInputClient protocol implementation
    open func insertText(_ string: Any, replacementRange: NSRange) {
        let wasComposing = isComposing
        isComposing = false
        let text = (string as? String) ?? (string as? NSString).map { $0 as String }
        if let keyDownCode, !wasComposing, let text, isPlainPrintableText(text) {
            repeatableTextKey = (keyDownCode, text)
        }
        insertText(string, replacementRange: replacementRange, isPaste: false)
    }
    
    func insertText(_ string: Any, replacementRange: NSRange, isPaste: Bool) {
        if let str = string as? NSString {
            if isPaste, terminal.bracketedPasteMode {
                send(data: EscapeSequences.bracketedPasteStart[0...])
            }
            // Pasted line endings must use the same CR byte as the Return key.
            // Raw-mode programs may ignore LF; collapse CRLF before converting LF.
            let text = isPaste
                ? (str as String).replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
                : str as String
            if !isPaste,terminal.kittyKeyboardFlags & 8 != 0 {
                let associated = terminal.kittyKeyboardFlags & 16 != 0 ? ";1;"+text.unicodeScalars.map { String($0.value) }.joined(separator:":") : ""
                send(txt:"\u{1b}[0"+associated+"u")
            } else { send (txt: text) }
            if isPaste, terminal.bracketedPasteMode {
                send(data: EscapeSequences.bracketedPasteEnd[0...])
            }
        }
        // TODO: I do not think we actually need this needsDisplay, the data fed should bubble this up
        // needsDisplay = true
    }
    
    // NSTextInputClient protocol implementation
    open func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        isComposing = true
        repeatableTextKey = nil
    }
    
    // NSTextInputClient protocol implementation
    open func unmarkText() {
        isComposing = false
    }
    
    // NSTextInputClient protocol implementation
    open func selectedRange() -> NSRange {
        guard let selection = self.selection, selection.active else {
            // This means "no selection":
            return NSRange.empty
        }
        
        let displayBuffer = terminal.displayBuffer
        var startLocation = (selection.start.row * displayBuffer.rows) + selection.start.col
        var endLocation = (selection.end.row * displayBuffer.rows) + selection.end.col
        if startLocation > endLocation {
            swap(&startLocation, &endLocation)
        }
        let length = endLocation - startLocation
        if length == 0 {
            return NSRange.empty
        }
        return NSRange(location: startLocation, length: endLocation - startLocation)
    }
    
    // NSTextInputClient protocol implementation
    open func markedRange() -> NSRange {
        print ("markedRange: This should return the actual range from the selection")
        
        // This means "no marked" - when we fix, we should address
        return NSRange.empty
    }
    
    // NSTextInputClient protocol implementation
    open func hasMarkedText() -> Bool {
        // print ("hasMarkedText: This should return the actual range from the selection")
        // TODO
        return false
    }
    
    // NSTextInputClient protocol implementation
    open func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        print ("Attribuetd string")
        return nil
    }
    
    // NSTextInputClient Protocol implementation
    open func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        // TODO print ("validAttributesForMarkedText: This should return the actual range from the selection")
        return []
    }
    
    // NSTextInputClient protocol implementation
    open func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = range
        
        if let r = window?.convertToScreen(convert(caretView!.frame, to: nil)) {
            return r
        }
        
        return .zero
    }
    
    // NSTextInputClient protocol implementation
    open func characterIndex(for point: NSPoint) -> Int {
        print ("characterIndex:for point: This should return the actual range from the selection")
        return NSNotFound
    }
    
    open func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        //print ("Validating selector: \(item.action)")
        switch item.action {
        case #selector(performTextFinderAction(_:)):
            if let fa = NSTextFinder.Action (rawValue: item.tag) {
                switch fa {
                case .showFindInterface:
                    return true
                case .showReplaceInterface:
                    return true
                case .hideReplaceInterface:
                    return true
                default:
                    return false
                }
            }
            return false
        case #selector(paste(_:)):
            return true
        case #selector(selectAll(_:)):
            return true
        case #selector(copy(_:)):
            return selection.active
        default:
            print ("Validating User Interface Item: \(item)")
            return false
        }
    }
    
    open func selectionChanged(source: Terminal) {
        needsDisplay = true
    }
    
    func cut (sender: Any?) {}
    
    @objc
    open func paste(_ sender: Any)
    {
        let clipboard = NSPasteboard.general
        let text = clipboard.string(forType: .string)
        insertText(text ?? "", replacementRange: NSRange(location: 0, length: 0), isPaste: true)
    }
    
    @objc
    open func copy(_ sender: Any)
    {
        // find the selected range of text in the buffer and put in the clipboard
        let str = selection.getSelectedText()
        
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        clipboard.setString(str, forType: .string)
    }
    
    public override func selectAll(_ sender: Any?)
    {
        selectAll ()
    }
    
    //func undo (sender: Any) {}
    //func redo (sender: Any) {}
    func zoomIn (sender: Any) {}
    func zoomOut (sender: Any) {}
    func zoomReset (sender: Any) {}
    
    // Returns the vt100 mouseflags
    func encodeMouseEvent (with event: NSEvent, overwriteRelease: Bool = false) -> Int
    {
        let flags = event.modifierFlags
        let isReleaseEvent = overwriteRelease || [NSEvent.EventType.leftMouseUp, .otherMouseUp, .rightMouseUp].contains(event.type)
        
        return terminal.encodeButton(button: event.buttonNumber, release: isReleaseEvent, shift: flags.contains(.shift), meta: flags.contains(.option), control: flags.contains(.control))
    }
    
    private func orderedSelection() -> (Position, Position) {
        Position.compare(selection.start,selection.end) == .after ? (selection.end,selection.start) : (selection.start,selection.end)
    }

    /// Resolve selected text (or the word under a contextual click) and its native
    /// definition-popover anchor without sending mouse or keyboard input to the PTY.
    public func definitionTarget(at point: CGPoint? = nil) -> (text: NSAttributedString, baselineOrigin: CGPoint)? {
        guard let cellDimension else { return nil }
        let buffer = terminal.displayBuffer
        if let point {
            guard bounds.contains(point),point.x < CGFloat(terminal.cols)*cellDimension.width else { return nil }
            let hit = calculateMouseHit(at:point).grid
            let (start,end) = orderedSelection()
            let inside = selection.active && Position.compare(hit,start) != .before && Position.compare(hit,end) == .before
            if !inside {
                let character = terminal.getCharacter(for:buffer.lines[hit.row][hit.col])
                guard character != "\0",!String(character).trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return nil }
                selection.selectWordOrExpression(at:hit,in:buffer)
                needsDisplay = true
            }
        }
        guard let text = getSelection(),!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return nil }
        let (start,_) = orderedSelection()
        guard start.row >= buffer.yDisp,start.row < buffer.yDisp+terminal.rows,start.row < buffer.lines.count else { return nil }
        let scale: CGFloat = buffer.lines[start.row].renderMode == .single ? 1 : 2
        let origin = CGPoint(x:CGFloat(start.col)*cellDimension.width*scale,
                             y:bounds.height-CGFloat(start.row-buffer.yDisp+1)*cellDimension.height-font.descender)
        return (NSAttributedString(string:text,attributes:[.font:font]),origin)
    }

    func calculateMouseHit (with event: NSEvent) -> (grid: Position, pixels: Position)
    {
        let point = convert(event.locationInWindow, from: nil)
        return calculateMouseHit(at: point)
    }

    func calculateMouseHit (at point: CGPoint) -> (grid: Position, pixels: Position)
    {
        func toInt (_ p: NSPoint) -> Position {

            let x = min (max (p.x, 0), bounds.width)
            let y = min (max (p.y, 0), bounds.height)
            return Position (col: Int (x), row: Int (bounds.height-y))
        }
        let displayBuffer = terminal.displayBuffer
        let col = Int (point.x / cellDimension.width)
        let row = Int ((frame.height-point.y) / cellDimension.height)
        let bufferRow = row + displayBuffer.yDisp
        let maxRow = max (0, displayBuffer.lines.count - 1)
        let rowValue = min (max (0, bufferRow), maxRow)
        let scale = displayBuffer.lines[rowValue].renderMode == .single ? 1 : 2
        let colValue = min(max(0, col / scale), max(1, terminal.cols / scale)-1)
        let logicalColumn = bidiLayout(line:displayBuffer.lines[rowValue],cols:displayBuffer.cols)?.logical(colValue) ?? colValue
        return (Position(col: logicalColumn, row: rowValue), toInt (point))
    }
    
    private func sharedMouseEvent (with event: NSEvent)
    {
        let displayBuffer = terminal.displayBuffer
        let hit = calculateMouseHit(with: event)
        let buttonFlags = encodeMouseEvent(with: event)
        let screenRow = max (0, min (displayBuffer.rows - 1, hit.grid.row - displayBuffer.yDisp))
        terminal.sendEvent(buttonFlags: buttonFlags, x: hit.grid.col, y: screenRow, pixelX: hit.pixels.col, pixelY: hit.pixels.row)
    }
    
    private var autoScrollDelta = 0
    // Callback from when the mouseDown autoscrolling timer goes off
    private func scrollingTimerElapsed (source: Timer)
    {
        if autoScrollDelta == 0 {
            return
        }
        if autoScrollDelta < 0 {
            scrollUp(lines: autoScrollDelta * -1)
        } else {
            scrollUp(lines: autoScrollDelta)
        }
    }
    
    // Keep the entire gesture with the recipient of the initial press.
    private var localSelectionGesture = false
    private var selectionDragAnchor: Position?

    func adjustSelectionDragAnchor(rowOffset: Int, bufferChanged: Bool) {
        guard let anchor = selectionDragAnchor else { return }
        let row = anchor.row+rowOffset
        guard !bufferChanged, row >= 0, row < terminal.displayBuffer.lines.count else {
            selectionDragAnchor = nil
            return
        }
        selectionDragAnchor = Position(col: anchor.col, row: row)
    }
    private var commandLinkGesture = false
    private var pressedLink: String?
    private var commandLinkStart = NSPoint.zero
    private func hyperlinkPayload(column: Int,row: Int) -> String? {
        let buffer = terminal.displayBuffer
        var column = column
        if column > 0,buffer.lines[row][column].width == 0 { column -= 1 }
        return buffer.lines[row][column].getPayload() as? String
    }
    /// Resolves OSC 8 hyperlinks first, then ordinary URLs in the displayed text.
    public func linkAt(column: Int,bufferRow: Int) -> (link:String,params:[String:String])? {
        let buffer = terminal.displayBuffer
        guard bufferRow >= 0,bufferRow < buffer.lines.count,column >= 0,column < terminal.cols else { return nil }
        if let payload = hyperlinkPayload(column:column,row:bufferRow),let parsed = urlAndParamsFrom(payload:payload) { return parsed }
        return terminal.detectedLink(column:column,bufferRow:bufferRow).map { ($0,[:]) }
    }
    public func link(at event: NSEvent) -> (link:String,params:[String:String])? {
        let point = convert(event.locationInWindow,from:nil)
        guard bounds.contains(point),point.x < CGFloat(terminal.cols)*cellDimension.width else { return nil }
        let hit = calculateMouseHit(with:event).grid
        return linkAt(column:hit.col,bufferRow:hit.row)
    }
    /// Test the selected cells without changing the selection or sending a mouse report.
    public func canDragSelection(at point: CGPoint) -> Bool {
        guard selection.active, let cellDimension, visibleRect.contains(point),
              point.x < CGFloat(terminal.cols) * cellDimension.width,
              bounds.maxY - point.y < CGFloat(terminal.rows) * cellDimension.height,
              !allowMouseReporting || terminal.mouseMode == .off else { return false }
        let hit = calculateMouseHit(at: point).grid
        let (start, end) = orderedSelection()
        return Position.compare(hit, start) != .before && Position.compare(hit, end) == .before
    }

    /// Keep the physical line breaks and cell positions for AppKit hit testing.
    /// Clipboard text comes from getSelection(), which joins soft wraps.
    public func visibleSelectionLayout() -> (text: String, frame: CGRect, lineHeight: CGFloat, indent: CGFloat)? {
        guard selection.active, let cellDimension else { return nil }
        let buffer = terminal.displayBuffer
        let (start, end) = orderedSelection()
        let first = max(start.row, buffer.yDisp)
        let last = min(end.row, buffer.yDisp + terminal.rows - 1, buffer.lines.count - 1)
        guard first <= last else { return nil }
        var rows = [String]()
        for row in first...last {
            let line = buffer.lines[row]
            let from = row == start.row ? start.col : 0
            let to = row == end.row ? end.col : terminal.cols
            let text = line.translateToString(startCol: from, endCol: min(to, buffer.cols),
                                              skipNullCellsFollowingWide: true) { self.terminal.getCharacter(for: $0) }
            rows.append(text.replacingOccurrences(of: "\0", with: " "))
        }
        let height = cellDimension.height
        let frame = CGRect(x: 0, y: bounds.maxY - CGFloat(last - buffer.yDisp + 1) * height,
                           width: bounds.width, height: CGFloat(rows.count) * height)
        return (rows.joined(separator: "\n"), frame, height, first == start.row ? CGFloat(start.col) * cellDimension.width : 0)
    }

    open override func mouseDown(with event: NSEvent) {
        commandLinkGesture = false; pressedLink = nil; didSelectionDrag = false; selectionDragAnchor = nil
        if event.modifierFlags.contains(.command) {
            if let link = link(at:event) { commandLinkGesture = true; pressedLink = link.link; commandLinkStart = event.locationInWindow; return }
        }
        localSelectionGesture = event.modifierFlags.contains(.shift) || !allowMouseReporting || terminal.mouseMode == .off
        if !localSelectionGesture {
            sharedMouseEvent(with: event)
            return
        }
        
        let hit = calculateMouseHit(with: event).grid
        selectionDragAnchor = hit
        switch event.clickCount {
        case 1:
            if selection.active == true {
                if event.modifierFlags.contains(.shift) {
                    selection.shiftExtend(bufferPosition: Position(col: hit.col, row: hit.row))
                } else {
                    selection.active = false
                }
            }
        case 2:
            let displayBuffer = terminal.displayBuffer
            selection.selectWordOrExpression(at: Position(col: hit.col, row: hit.row), in: displayBuffer)
            
        default:
            // 3 and higher
            
            selection.select(row: hit.row)
        }
        setNeedsDisplay(bounds)
    }
    
    func getPayload (for event: NSEvent) -> Any?
    {
        let hit = calculateMouseHit(with: event).grid
        let displayBuffer = terminal.displayBuffer
        let cd = displayBuffer.lines [hit.row][hit.col]
        return cd.getPayload()
    }
    
    var didSelectionDrag: Bool = false
    
    open override func mouseUp(with event: NSEvent) {
        selectionDragAnchor = nil
        defer { localSelectionGesture = false }
        if commandLinkGesture {
            let distance = hypot(event.locationInWindow.x-commandLinkStart.x,event.locationInWindow.y-commandLinkStart.y)
            if !didSelectionDrag,distance < 4,event.modifierFlags.contains(.command),let link = link(at:event),link.link == pressedLink {
                terminalDelegate?.requestOpenLink(source:self,link:link.link,params:link.params)
            }
            commandLinkGesture = false; pressedLink = nil; didSelectionDrag = false; return
        }
        if !localSelectionGesture && allowMouseReporting && terminal.mouseMode != .x10 && terminal.mouseMode.sendButtonRelease() {
            sharedMouseEvent(with: event)
            return
        }
        
        #if DEBUG
        // let hit = calculateMouseHit(with: event)
        //print ("Up at col=\(hit.col) row=\(hit.row) count=\(event.clickCount) selection.active=\(selection.active) didSelectionDrag=\(didSelectionDrag) ")
        #endif
        
        didSelectionDrag = false
    }
    
    open override func mouseDragged(with event: NSEvent) {
        if commandLinkGesture { if hypot(event.locationInWindow.x-commandLinkStart.x,event.locationInWindow.y-commandLinkStart.y) >= 4 { didSelectionDrag = true }; return }
        let displayBuffer = terminal.displayBuffer
        let mouseHit = calculateMouseHit(with: event)
        let hit = mouseHit.grid
        if !localSelectionGesture {
            if allowMouseReporting && terminal.mouseMode.sendButtonTracking() {
                let flags = encodeMouseEvent(with: event)
                let screenRow = max (0, min (displayBuffer.rows - 1, hit.row - displayBuffer.yDisp))
                terminal.sendMotion(buttonFlags: flags, x: hit.col, y: screenRow, pixelX: mouseHit.pixels.col, pixelY: mouseHit.pixels.row)
            
                return
            }
            return
        }
                
        if selection.active {
            selection.dragExtend(bufferPosition: Position(col: hit.col, row: hit.row))
        } else {
            selection.setSoftStart(bufferPosition: selectionDragAnchor ?? Position(col:hit.col,row:hit.row))
            selection.startSelection()
            selection.dragExtend(bufferPosition:Position(col:hit.col,row:hit.row))
        }
        didSelectionDrag = true
        autoScrollDelta = 0
        let screenRow = hit.row - displayBuffer.yDisp
        if selection.active {
            if screenRow <= 0 {
                autoScrollDelta = calcScrollingVelocity(delta: screenRow * -1) * -1
            } else if screenRow >= displayBuffer.rows {
                autoScrollDelta = calcScrollingVelocity(delta: screenRow - displayBuffer.rows)
            }
        }
        setNeedsDisplay(bounds)
    }
    
    func tryUrlFont () -> NSFont
    {
        NSFont(name: "WumpusMonoPro-Italic", size: 11)
            ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    }
    
    // The payload contains the terminal data which is expected to be of the form
    // params;URL, so we need to extract the second component, but we also assume that
    // the input might be ill-formed, so we might return nil in that case
    func urlAndParamsFrom (payload: String) -> (String, [String:String])?
    {
        let split = payload.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
        if split.count > 1 {
            let pairs = split [0].split (separator: ":")
            var params: [String:String] = [:]
            for p in pairs {
                let kv = p.split (separator: "=")
                if kv.count == 2 {
                    params [String (kv [0])] = String (kv[1])
                }
            }
            return (String (split [1]), params)
        }
        return nil
    }
    
    private var linkHoverPoint: NSPoint?
    public var hoveredLinkRanges: [TerminalSearchMatch] {
        guard commandActive,let point = linkHoverPoint,bounds.contains(point),point.x < CGFloat(terminal.cols)*cellDimension.width else { return [] }
        let hit = calculateMouseHit(at:point).grid,buffer = terminal.displayBuffer
        guard hit.row >= 0,hit.row < buffer.lines.count else { return [] }
        if let payload = hyperlinkPayload(column:hit.col,row:hit.row),urlAndParamsFrom(payload:payload) != nil {
            let cols = terminal.cols,count = buffer.lines.count*cols,origin = hit.row*cols+hit.col
            func same(_ index: Int) -> Bool {
                guard index >= 0,index < count else { return false }
                let cell = buffer.lines[index/cols][index%cols]
                return (cell.width == 0 || terminal.getCharacter(for:cell) != "\0") && hyperlinkPayload(column:index%cols,row:index/cols) == payload
            }
            var first = origin,last = origin
            while origin-first < cols*64,same(first-1) { first -= 1 }
            while last-origin < cols*64,same(last+1) { last += 1 }
            return [TerminalSearchMatch(startRow:first/cols,startColumn:first%cols,endRow:last/cols,endColumn:last%cols+1)]
        }
        return terminal.detectedLinkMatch(column:hit.col,bufferRow:hit.row).map { [$0.range] } ?? []
    }
    var linkUnderlineRects:[CGRect] {
        guard commandActive else { return [] }
        var rects:[CGRect] = []
        let buffer = terminal.displayBuffer
        for range in hoveredLinkRanges {
            let first = max(buffer.yDisp,range.startRow),last = min(buffer.yDisp+terminal.rows-1,range.endRow)
            guard first <= last else { continue }
            for row in first...last {
                let left = row == range.startRow ? range.startColumn : 0,right = row == range.endRow ? range.endColumn : terminal.cols
                rects.append(CGRect(x:CGFloat(left)*cellDimension.width,y:bounds.height-CGFloat(row-buffer.yDisp+1)*cellDimension.height+1,width:CGFloat(right-left)*cellDimension.width,height:1/max(1,window?.backingScaleFactor ?? 1)))
            }
        }
        return rects
    }
    private func drawLinkUnderline(_ context: CGContext) {
        guard commandActive else { return }
        context.saveGState(); defer { context.restoreGState() }; context.clip(to:bounds)
        context.setFillColor(nativeForegroundColor.cgColor)
        for rect in linkUnderlineRects { context.fill(rect) }
    }
    func previewLink(at event: NSEvent) {
        linkHoverPoint = convert(event.locationInWindow,from:nil); needsDisplay = true
        if let link = link(at:event) { previewUrl(payload:";"+link.link); NSCursor.pointingHand.set() }
        else { removePreviewUrl(); terminalPointer(event.modifierFlags).set() }
    }
    var urlPreview: NSTextField?
    func previewUrl (payload: String)
    {
        if let (url, _) = urlAndParamsFrom(payload: payload) {
            if let up = urlPreview {
                up.stringValue = url
                up.sizeToFit()
            } else {
                let nup: NSTextField
                if #available(macOS 10.12, *) {
                    nup = LinkPreviewField(string:url)
                } else {
                    nup = LinkPreviewField()
                }
                nup.isBezeled = false; nup.isEditable = false; nup.isSelectable = false
                nup.font = tryUrlFont ()
                nup.backgroundColor = nativeForegroundColor
                nup.textColor = nativeBackgroundColor.withAlphaComponent(1)
                nup.sizeToFit()
                nup.frame = CGRect (x: 0, y: 0, width: nup.frame.width, height: nup.frame.height)
                addSubview(nup)
                nup.layer?.zPosition = 11
                urlPreview = nup
            }
        }
    }
    
    func removePreviewUrl ()
    {
        if let urlPreview = self.urlPreview {
            urlPreview.removeFromSuperview()
            self.urlPreview = nil
        }
    }
    
    public override func mouseMoved(with event: NSEvent) {
        let hit = calculateMouseHit(with: event)
        if event.modifierFlags.contains(.command) {
            if !commandActive { commandActive = true; startTracking() }
            previewLink(at:event)
        } else {
            turnOffUrlPreview()
            let pointer = terminalPointer(event.modifierFlags)
            if NSCursor.current != pointer { pointer.set() }
        }
        
        if !commandActive && allowMouseReporting && !event.modifierFlags.contains(.shift) && terminal.mouseMode.sendMotionEvent() {
            let flags = encodeMouseEvent(with: event, overwriteRelease: true)
            terminal.sendMotion(buttonFlags: flags, x: hit.grid.col, y: hit.grid.row, pixelX: hit.pixels.col, pixelY: hit.pixels.row)
        }
    }
    
    private var wheelRemainder: CGFloat = 0
    private var wheelRoute = -1

    public override func scrollWheel(with event: NSEvent) {
        handleScrollWheel(deltaY: event.scrollingDeltaY,
                          precise: event.hasPreciseScrollingDeltas,
                          at: convert(event.locationInWindow, from: nil),
                          modifiers: event.modifierFlags, phase: event.phase)
    }

    /// The native wheel path, also callable by hosts/tests without synthesising global input.
    /// Precise deltas are points; ordinary wheel deltas are line units.
    public func handleScrollWheel(deltaY: CGFloat, precise: Bool, at point: CGPoint,
                                  modifiers: NSEvent.ModifierFlags = [], phase: NSEvent.Phase = []) {
        guard deltaY.isFinite else { return }
        let local = modifiers.contains(.shift)
        let reporting = allowMouseReporting && terminal.mouseMode.sendButtonPress() && !local
        let alternate = terminal.isDisplayBufferAlternate
        let route = (reporting ? 1 : 0) | (alternate ? 2 : 0) | (local ? 4 : 0) | (terminal.alternateScrollMode ? 8 : 0) | (precise ? 16 : 0)
        if phase.contains(.began) || phase.contains(.cancelled) || wheelRoute != route || wheelRemainder * deltaY < 0 { wheelRemainder = 0 }
        wheelRoute = route
        guard !phase.contains(.cancelled), deltaY != 0 else { return }
        wheelRemainder += precise ? deltaY / max(1, cellDimension.height) : deltaY
        let magnitude = abs(wheelRemainder)
        guard magnitude >= 1 else { return }
        let steps = Int(min(40, magnitude))
        let upward = wheelRemainder > 0
        // Keep only the fractional remainder; cap large events rather than flooding the PTY.
        wheelRemainder = (upward ? 1 : -1) * magnitude.truncatingRemainder(dividingBy: 1)
        if reporting {
            let hit = calculateMouseHit(at: point)
            let row = max(0, min(terminal.rows-1, hit.grid.row-terminal.displayBuffer.yDisp))
            let flags = terminal.encodeButton(button: upward ? 4 : 5, release: false,
                                              shift: false, meta: modifiers.contains(.option), control: modifiers.contains(.control))
            for _ in 0..<steps {
                terminal.sendEvent(buttonFlags: flags, x: hit.grid.col, y: row, pixelX: hit.pixels.col, pixelY: hit.pixels.row)
            }
        } else if alternate && terminal.alternateScrollMode && !local {
            for _ in 0..<steps {
                if upward { sendKeyUp() } else { sendKeyDown() }
            }
        } else {
            if upward { scrollUp(lines: steps) } else { scrollDown(lines: steps) }
        }
    }

    private func calcScrollingVelocity(delta: Int) -> Int {
        if delta > 9 { return max(terminal.rows, 20) }
        if delta > 5 { return 10 }
        if delta > 1 { return 3 }
        return 1
    }

    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: terminalPointer(NSEvent.modifierFlags))
    }
    
    public func resetFontSize ()
    {
        fontSet = FontSet (font: FontSet.defaultFont)
    }
    
    func getImageScale () -> CGFloat {
        self.window?.backingScaleFactor ?? 1
    }
    
    func scale (image: NSImage, size: CGSize) -> NSImage {
        guard image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0,
              size.width <= 32_768, size.height <= 32_768 else {
            return image
        }
        let scaledImg = TTImage (size: CGSize (width: size.width, height: size.height))
        let srcRatio = image.size.height/image.size.width
        let scaledRatio = size.width/size.height
        scaledImg.lockFocus()
        let srcRect = CGRect(origin: CGPoint.zero, size: image.size)
        let dstRect: CGRect
        
        if srcRatio < scaledRatio {
            let nw = (size.height * image.size.width) / image.size.height
            dstRect = CGRect (x: (size.width-nw)/2, y: 0, width: nw, height: size.height)
        } else {
            let nh = (size.width * image.size.height) / image.size.width
            dstRect = CGRect (x: 0, y: (size.height-nh)/2, width: size.width, height: nh)
        }
        image.draw(in: dstRect, from: srcRect, operation: .copy, fraction: 1)
        
        scaledImg.unlockFocus()
        return scaledImg
    }
    
    func drawImageInStripe (image: TTImage, srcY: CGFloat, width: CGFloat, srcHeight: CGFloat, dstHeight: CGFloat, size: CGSize) -> TTImage? {
        guard image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0,
              srcY.isFinite, width.isFinite, srcHeight.isFinite, dstHeight.isFinite,
              size.width.isFinite, size.height.isFinite,
              width > 0, srcHeight > 0, dstHeight > 0,
              size.width > 0, size.height > 0,
              size.width <= 32_768, size.height <= 32_768 else {
            return nil
        }
        let pixelsWide = max(1, Int(size.width.rounded(.up)))
        let pixelsHigh = max(1, Int(size.height.rounded(.up)))
        guard let bitmapImage = NSBitmapImageRep (
                bitmapDataPlanes: nil,
                pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
                bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false,
                colorSpaceName: NSColorSpaceName.calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            return nil
        }
        let stripe = NSImage (size: size)
        stripe.addRepresentation (bitmapImage)

        stripe.lockFocus()
        let srcRect = CGRect(x: 0, y: CGFloat(srcY), width: image.size.width, height: srcHeight)
        let destRect = CGRect(x: 0, y: 0, width: width, height: dstHeight)
        image.draw(in: destRect, from: srcRect, operation: .copy, fraction: 1.0)
        stripe.unlockFocus()
        return stripe
    }
    
    open func showCursor(source: Terminal) {
        // Presentation reconciles the final cursor state after the chunk.
        // Intermediate toggles need not cycle the AppKit view hierarchy.
        if coalesceOutputCallbacks && outputUpdateDepth > 0 { return }
        if caretView.superview == nil {
            updateCursorPosition()
        }
    }

    open func hideCursor(source: Terminal) {
        if coalesceOutputCallbacks && outputUpdateDepth > 0 { return }
        caretView.removeFromSuperview()
    }
    
    open func cursorStyleChanged (source: Terminal, newStyle: CursorStyle) {
        caretView.style = preferredCursorStyle ?? newStyle
        updateCaretView()
    }

    /// Override to deliver native desktop notifications requested by terminal programs.
    open func notify(source: Terminal, title: String, body: String) {}

    open func bell(source: Terminal) {
        terminalDelegate?.bell (source: self)
    }

    public func progressReport(source: Terminal, report: Terminal.ProgressReport) {
        if Thread.isMainThread {
            handleProgressReport(report)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.handleProgressReport(report)
            }
        }
    }

    public func isProcessTrusted(source: Terminal) -> Bool {
        true
    }

    public func cellSizeInPixels(source: Terminal) -> (width: Int, height: Int)? {
        let scale = getImageScale()
        let width = Int(round(cellDimension.width * scale))
        let height = Int(round(cellDimension.height * scale))
        return (width, height)
    }
    
    public func mouseModeChanged(source: Terminal) {
        guard source === terminal else { return }
        window?.invalidateCursorRects(for: self)
        if source.mouseMode == .anyEvent {
            startTracking()
        } else {
            if terminal != nil {
                deregisterTrackingInterest()
            }
        }
    }
    
    public func setTerminalTitle(source: Terminal, title: String) {
        terminalDelegate?.setTerminalTitle(source: self, title: title)
    }
    
    public func sizeChanged(source: Terminal) {
        terminalDelegate?.sizeChanged(source: self, newCols: source.cols, newRows: source.rows)
        updateScroller ()
    }
    
    func ensureCaretIsVisible ()
    {
        let displayBuffer = terminal.displayBuffer
        let realCaret = displayBuffer.y + displayBuffer.yBase
        let viewportEnd = displayBuffer.yDisp + displayBuffer.rows
        
        if realCaret >= viewportEnd || realCaret < displayBuffer.yDisp {
            scrollTo (row: displayBuffer.yBase)
        }
    }
    
    public func setTerminalIconTitle(source: Terminal, title: String) {
        //
    }
    
    // Terminal.Delegate method implementation
    public func windowCommand(source: Terminal, command: Terminal.WindowManipulationCommand) -> [UInt8]? {
        switch command {
        case .bringToFront:
            return nil
        case .deiconifyWindow:
            return nil
        case .iconifyWindow:
            return nil
        case .maximizeWindow:
            return nil
        case .maximizeWindowHorizontally:
            return nil
        case .maximizeWindowVertically:
            return nil
        case .moveWindowTo(let newX, let newY):
            return nil
        case .refreshWindow:
            return nil
        case .reportCellSizeInPixels:
            if let cellDimension {
                let h = Int(cellDimension.height * self.backingScaleFactor())
                let w = Int(cellDimension.width * self.backingScaleFactor())
                return terminal.cc.CSI + "6;\(h);\(w)t".utf8
            }
            return nil
        case .reportIconLabel:
            return nil
        case .reportScreenSizeCharacters:
            return nil
        case .resizeWindowTo(width: let width, height: let height):
            print("Request to resize to \(width)x\(height)")
            return nil
        case .sendToBack:
            return nil
        case .restoreMaximizedWindow:
            return nil
        case .undoFullScreen:
            return nil
        case .switchToFullScreen:
            return nil
        case .toggleFullScreen:
            return nil
        case .reportTerminalState:
            return nil
        case .reportTerminalPosition:
            return nil
        case .reportTextAreaPosition:
            return nil
        case .reportTextAreaPixelDimension:
            guard let cellDimension else { return nil }
            let factor = self.backingScaleFactor()
            let h = Int(round(cellDimension.height * factor * CGFloat(terminal.rows)))
            let w = Int(round(cellDimension.width * factor * CGFloat(terminal.cols)))
            return terminal.cc.CSI + "4;\(h);\(w)t".utf8
        case .reportSizeOfScreenInPixels:
            return nil
        case .reportTextAreaCharacters:
            // The base implementation is good enough
            return nil
        case .reportWindowTitle:
            return nil
        case .reportTerminalWindowPixelDimension:
            return nil
        default:
            // WindowManipulationCommand defines two cases named `resizeTo`
            // (`resizeTo(cols:rows:)` and `resizeTo(lines:)`). Matching
            // `case .resizeTo(_):` only covers one of them and traps at
            // runtime on the other; `default:` handles both safely.
            return nil
        }
    }
    
    public func iTermContent (source: Terminal, content: ArraySlice<UInt8>) {
        terminalDelegate?.iTermContent(source: self, content: content)
    }
}


// Default implementations for TerminalViewDelegate

extension TerminalViewDelegate {
    public func requestOpenLink (source: TerminalView, link: String, params: [String:String])
    {
        guard let url = URL(string:link),let scheme = url.scheme?.lowercased(),!["javascript","data","vbscript"].contains(scheme) else { return }
        NSWorkspace.shared.open(url)
    }
    
    public func bell (source: TerminalView)
    {
        NSSound.beep()
    }
    
    public func iTermContent (source: TerminalView, content: ArraySlice<UInt8>) {
    }
}
#endif
