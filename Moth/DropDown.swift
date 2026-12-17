// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Licensed under GNU GPL version 3 or later. See LICENSE.

import AppKit
import CoreVideo
import Carbon

/// Carbon hot keys work across applications without an Accessibility permission.
final class DropDownController {
    unowned let application: App
    private var hotkey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var configured: String?
    private(set) var hotkeyRegistered = false
    private(set) var controller: TerminalWindowController?
    private var previousApplication: NSRunningApplication?
    private var slide: DropDownTransition?
    private var shown = false
    var adjacentDisplays: (NSScreen) -> [NSRect] = { screen in
        NSScreen.screens.filter { $0 != screen }.map(\.frame)
    }
    var preferredRate: (NSScreen) -> Int = { $0.maximumFramesPerSecond }
    init(application: App) { self.application = application }
    deinit { if let hotkey { UnregisterEventHotKey(hotkey) }; if let handler { RemoveEventHandler(handler) } }
    static let keyCodes: [String:UInt32] = ["`":50,"a":0,"s":1,"d":2,"f":3,"h":4,"g":5,"z":6,"x":7,"c":8,"v":9,"b":11,"q":12,"w":13,"e":14,"r":15,"y":16,"t":17,"1":18,"2":19,"3":20,"4":21,"6":22,"5":23,"=":24,"9":25,"7":26,"-":27,"8":28,"0":29,"]":30,"o":31,"u":32,"[":33,"i":34,"p":35,"l":37,"j":38,"'":39,"k":40,";":41,"\\":42,",":43,"/":44,"n":45,"m":46,".":47," ":49,"\r":36]
    func configure(_ config: Configuration.DropDown) {
        if slide != nil && (!config.animate || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) { finish() }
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

    func closed(_ sender: TerminalWindowController) {
        guard controller === sender else { return }
        slide?.stop()
        slide = nil
        controller = nil
        previousApplication = nil
        shown = false
    }

    func toggle() {
        if shown, controller?.window?.isVisible == true { hide(); return }
        if let slide, !shown, let controller, controller.window?.isVisible == true {
            shown = true
            slide.reverse()
            controller.presentAndFocus()
            return
        }
        slide?.stop()
        slide = nil
        guard let screen = NSScreen.screens.first(where:{ NSMouseInRect(NSEvent.mouseLocation,$0.frame,false) }) ?? NSScreen.main else { return }
        if controller == nil {
            let created = TerminalWindowController(application:application,dropDown:true)
            application.windows.append(created)
            controller = created
        }
        guard let controller, let window = controller.window as? DropDownWindow else { return }
        let front = NSWorkspace.shared.frontmostApplication
        previousApplication = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        window.animationBehavior = .none
        shown = true
        window.place(on:screen,height:application.config.dropDown.height)
        transition(window,on:screen)
    }

    func hide() {
        guard shown, let window = controller?.window as? DropDownWindow else { return }
        shown = false
        if let slide { slide.reverse() }
        else {
            window.rememberPlacement()
            transition(window,on:window.screen)
        }
    }

    private func transition(_ window: DropDownWindow, on screen: NSScreen?) {
        if shown { invalidateRenderers() }
        let config = application.config.dropDown
        if config.animate, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let screen {
            slide = DropDownTransition(window:window,screen:screen,config:config,revealing:shown,
                                  neighbours:adjacentDisplays(screen),rate:preferredRate(screen)) { [weak self] in
                self?.finish()
            }
        }
        if shown {
            // Order on the destination screen so AppKit resolves the correct Space,
            // backing scale and key window. Only expose the window at the entry edge.
            if slide != nil {
                window.alphaValue = 0
                controller?.workspace.panes.forEach { $0.terminal.prepareGPUForPresentation() }
            }
            controller?.presentAndFocus()
            if let slide { slide.prepareReveal() }
            else { window.alphaValue = 1 }
        }
        if let slide { slide.start() } else { finish() }
    }

    private func invalidateRenderers() {
        controller?.workspaces.flatMap(\.panes).forEach { $0.terminal.invalidateRendererVisibility() }
    }

    private func finish() {
        let restoreFocus = !shown && NSApp.isActive && controller?.window?.isKeyWindow == true
        if !shown {
            controller?.window?.orderOut(nil)
            invalidateRenderers()
        }
        slide?.stop()
        slide = nil
        if !shown {
            if restoreFocus { previousApplication?.activate(options:[]) }
            previousApplication = nil
        }
        application.scheduleRecoveryCheckpoint()
    }
}

/// Store only the dimensions that changed. A width-only resize should still
/// follow the configured height when the usable screen area changes.
struct DropDownPlacement {
    var left: CGFloat = 0
    var top: CGFloat = 0
    var width: CGFloat?
    var height: CGFloat?

    func frame(in visible: NSRect, fraction: Double, minimum: NSSize) -> NSRect {
        let w = min(visible.width,max(minimum.width,width ?? visible.width))
        let h = min(visible.height,max(minimum.height,height ?? visible.height*fraction))
        let x = visible.minX + min(max(0,left),visible.width-w)
        let y = visible.maxY - min(max(0,top),visible.height-h) - h
        return NSRect(x:x,y:y,width:w,height:h)
    }
}

final class DropDownWindow: NSWindow {
    var restingFrame: NSRect?
    var frameSample: ((Double) -> Void)?
    private var placements: [CGDirectDisplayID:DropDownPlacement] = [:]
    private var placedFrame = NSRect.zero
    private var placedDisplay: CGDirectDisplayID?
    private var heightFraction: Double?

    func place(on screen: NSScreen, height: Double) {
        if heightFraction != height {
            for id in placements.keys { placements[id]?.height = nil }
            heightFraction = height
        }
        placedDisplay = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let placement = placedDisplay.flatMap { placements[$0] } ?? DropDownPlacement()
        let target = placement.frame(in:screen.visibleFrame,fraction:height,minimum:minSize)
        if frame != target { setFrame(target,display:false) }
        placedFrame = frame
    }

    // Sample once before dismissal, never while the slide is moving the window.
    func rememberPlacement() {
        guard let screen, !isMiniaturized, !styleMask.contains(.fullScreen),
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              frame != placedFrame || id != placedDisplay else { return }
        let visible = screen.visibleFrame
        var placement = placements[id] ?? DropDownPlacement()
        placement.left = frame.minX-visible.minX
        placement.top = visible.maxY-frame.maxY
        if frame.width != placedFrame.width || id != placedDisplay {
            placement.width = frame.width >= visible.width ? nil : frame.width
        }
        if frame.height != placedFrame.height || id != placedDisplay {
            placement.height = frame.height
        }
        placements[id] = placement
    }

    // A titled window normally keeps its title bar below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        restingFrame == nil ? super.constrainFrameRect(frameRect,to:screen) : frameRect
    }
}

struct DropDownPath {
    let target: NSRect
    let hidden: NSRect

    init(target: NSRect, screen: NSRect, direction: String) {
        self.target = target
        // Clear the native shadow as well as the frame.
        let margin: CGFloat = 48
        switch direction {
        case "bottom": hidden = target.offsetBy(dx:0,dy:screen.minY-target.maxY-margin)
        case "left": hidden = target.offsetBy(dx:screen.minX-target.maxX-margin,dy:0)
        case "right": hidden = target.offsetBy(dx:screen.maxX-target.minX+margin,dy:0)
        default: hidden = target.offsetBy(dx:0,dy:screen.maxY-target.minY+margin)
        }
    }

    func isClear(of otherDisplays: [NSRect]) -> Bool {
        let sweep = hidden.union(target)
        return !otherDisplays.contains { $0.intersects(sweep) }
    }

    func confinedOrigin(_ origin: NSPoint, to screen: NSRect) -> NSPoint {
        NSPoint(x:min(max(screen.minX,origin.x),screen.maxX-target.width),
                y:min(max(screen.minY,origin.y),screen.maxY-target.height))
    }

    static func smootherstep(_ t: Double) -> Double { t*t*t*(10 + t*(6*t - 15)) }

    func origin(at t: Double, scale: CGFloat, glide: Bool = false) -> NSPoint {
        if t <= 0 { return hidden.origin }
        if t >= 1 { return target.origin }
        // Bias Glide towards the landing while retaining smooth endpoints.
        let eased = Self.smootherstep(glide ? t*(2-t) : t)
        func interpolate(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
            guard a != b else { return b }
            let position = b + ((a-b)*(1-eased)*scale).rounded()/scale
            // A fractional window height can put the hidden edge between pixels.
            return a < b ? max(a,position) : min(a,position)
        }
        return NSPoint(x:interpolate(hidden.minX,target.minX),y:interpolate(hidden.minY,target.minY))
    }
}

/// At a shared display edge the window stays inside its own screen. Translate
/// only the excess travel in the common layer of the live title bar and content.
/// Neither the window nor the terminal needs to change size for clipping.
private final class DropDownClip {
    private let window: DropDownWindow
    private let layer: CALayer
    private let flipped: Bool
    private let opaque: Bool
    private let background: NSColor
    private let ignoredMouseEvents: Bool
    private var offset = NSPoint.zero
    private var shade: CAGradientLayer?
    private var silhouette: CAShapeLayer?

    init?(_ window: DropDownWindow) {
        guard let frameView = window.contentView?.superview,
              let layer = frameView.layer, CATransform3DIsIdentity(layer.sublayerTransform),
              window.standardWindowButton(.closeButton)?.isDescendant(of:frameView) == true else { return nil }
        self.window = window
        self.layer = layer
        flipped = frameView.isFlipped
        opaque = window.isOpaque
        background = window.backgroundColor
        ignoredMouseEvents = window.ignoresMouseEvents
        // During clipping the unshifted hit regions no longer match the chrome.
        window.ignoresMouseEvents = true
        if opaque {
            window.isOpaque = false
            window.backgroundColor = .clear
        }
    }

    func translate(_ point: NSPoint) {
        guard offset != point else { return }
        offset = point
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.sublayerTransform = CATransform3DMakeTranslation(point.x,flipped ? -point.y : point.y,0)
        CATransaction.commit()
        window.invalidateShadow()
    }

    // All geometry is a function of the same reversible clock. The frame view
    // keeps its full bounds, so the renderer and the PTY never see a resize.
    func render(_ name: String, phase: Double, direction: String) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch name {
        case "fold": fold(phase,direction:direction)
        case "powerDown": powerDown(phase)
        default: break
        }
        CATransaction.commit()
        window.invalidateShadow()
    }

    private var size: CGSize { layer.bounds.size }
    private var centre: CGPoint { CGPoint(x:size.width/2,y:size.height/2) }

    private func ramp(_ t: Double, _ start: Double, _ end: Double) -> Double {
        DropDownPath.smootherstep(min(1,max(0,(t-start)/(end-start))))
    }

    // CALayer applies a sublayer transform about its anchor point. Specify the
    // pivot and its destination in frame coordinates instead.
    private func transform(_ linear: CGAffineTransform, from pivot: CGPoint, to destination: CGPoint) {
        let anchor = CGPoint(x:size.width*layer.anchorPoint.x,y:size.height*layer.anchorPoint.y)
        let relative = CGPoint(x:pivot.x-anchor.x,y:pivot.y-anchor.y).applying(linear)
        var result = linear
        result.tx += destination.x-anchor.x-relative.x
        result.ty += destination.y-anchor.y-relative.y
        layer.sublayerTransform = CATransform3DMakeAffineTransform(result)
    }

    private func gradient() -> CAGradientLayer {
        if let shade { return shade }
        let overlay = CAGradientLayer()
        overlay.frame = layer.bounds
        overlay.zPosition = 10000
        overlay.cornerRadius = window.contentView?.layer?.cornerRadius ?? 0
        layer.addSublayer(overlay)
        shade = overlay
        return overlay
    }

    private func mask(_ path: CGPath) {
        if silhouette == nil {
            guard layer.mask == nil else { return }
            let shape = CAShapeLayer()
            shape.frame = layer.bounds
            layer.mask = shape
            silhouette = shape
        }
        silhouette?.path = path
    }

    private func fold(_ t: Double, direction: String) {
        let horizontal = direction == "left" || direction == "right"
        let length = horizontal ? size.width : size.height
        let breadth = horizontal ? size.height : size.width
        let fromEnd = horizontal ? direction == "right" : (direction == "top") != flipped
        let panels = 2 * min(7,max(3,Int(length/220)))
        let openness = ramp(t,0,1)
        let extent = max(0.001,openness)
        let depth = sqrt(max(0,1-extent*extent))
        let pivot = horizontal ? CGPoint(x:fromEnd ? size.width : 0,y:centre.y)
                               : CGPoint(x:centre.x,y:fromEnd ? size.height : 0)
        transform(CGAffineTransform(scaleX:horizontal ? extent : 1,y:horizontal ? 1 : extent),from:pivot,to:pivot)
        if shade == nil {
            let overlay = gradient()
            overlay.startPoint = .zero
            overlay.endPoint = horizontal ? CGPoint(x:1,y:0) : CGPoint(x:0,y:1)
            var colors: [CGColor] = [], positions: [NSNumber] = []
            for i in 0..<panels {
                let light = NSColor(white:1,alpha:0.16).cgColor
                let dark = NSColor(white:0,alpha:0.64).cgColor
                colors += i.isMultiple(of:2) ? [dark,light] : [NSColor(white:0,alpha:0.26).cgColor,dark]
                positions += [NSNumber(value:Double(i)/Double(panels)),NSNumber(value:Double(i+1)/Double(panels))]
            }
            overlay.colors = colors
            overlay.locations = positions
        }
        shade?.opacity = Float(depth)
        let edge = CGMutablePath()
        let inset = min(breadth*0.075,length/CGFloat(panels)*0.34)*depth
        for side in 0...1 {
            for j in 0...panels {
                let i = side == 0 ? j : panels-j
                let u = length*extent*CGFloat(i)/CGFloat(panels)
                let along = fromEnd ? length-u : u
                let margin = i.isMultiple(of:2) ? inset : 0
                let across = side == 0 ? margin : breadth-margin
                let point = horizontal ? CGPoint(x:along,y:across) : CGPoint(x:across,y:along)
                if edge.isEmpty { edge.move(to:point) } else { edge.addLine(to:point) }
            }
        }
        edge.closeSubpath()
        mask(edge)
        window.alphaValue = ramp(t,0,0.13)
    }

    private func powerDown(_ t: Double) {
        // A single rolling dark band precedes loss of vertical deflection.
        // The remaining horizontal trace then contracts to the centre.
        let off = 1-t
        let sync = ramp(off,0,0.18)*(1-ramp(off,0.34,0.64))
        let roll = sin(off*2*Double.pi)*sync
        let height = max(3/size.height,ramp(t,0.30,0.79))
        let width = max(0.001,ramp(t,0.02,0.34))
        let skew = CGAffineTransform(a:width,b:0,c:0.075*roll,d:height,tx:0,ty:0)
        transform(skew,from:centre,to:CGPoint(x:centre.x,y:centre.y+size.height*0.12*roll))
        let overlay = gradient()
        let line = ramp(off,0.61,0.72)
        let band = ramp(off,0,0.54)
        let base = NSColor(white:line,alpha:line).cgColor
        let shadow = NSColor(white:line,alpha:max(line,sync*0.68)).cgColor
        overlay.colors = [base,shadow,shadow,base]
        overlay.locations = [0,0.44,0.54,1]
        overlay.startPoint = CGPoint(x:0.5,y:band*1.6-1.1)
        overlay.endPoint = CGPoint(x:0.5,y:band*1.6-0.5)
        window.alphaValue = ramp(t,0,0.14)
    }

    func restore() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shade?.removeFromSuperlayer()
        if let silhouette, layer.mask === silhouette { layer.mask = nil }
        layer.sublayerTransform = CATransform3DIdentity
        CATransaction.commit()
        window.invalidateShadow()
        window.ignoresMouseEvents = ignoredMouseEvents
        if opaque {
            window.backgroundColor = background
            window.isOpaque = true
        }
    }
}

private final class DropDownTransition: NSObject {
    private let window: DropDownWindow
    private let screen: NSScreen
    private let path: DropDownPath
    private let duration: Double
    private let animation: String
    private let direction: String
    private let rate: Float
    private let clip: DropDownClip?
    private let completion: () -> Void
    private var revealing: Bool
    private var phase: Double
    private var lastTime: Double?
    private var invalidate: (() -> Void)?

    init?(window: DropDownWindow, screen: NSScreen, config: Configuration.DropDown, revealing: Bool,
          neighbours: [NSRect], rate: Int, completion: @escaping () -> Void) {
        let path = DropDownPath(target:window.frame,screen:screen.frame,direction:config.direction)
        let moving = config.animation == "slide" || config.animation == "glide"
        if config.animation == "fade" || (moving && path.isClear(of:neighbours)) {
            clip = nil
        } else {
            guard screen.frame.contains(path.target), let clip = DropDownClip(window) else { return nil }
            self.clip = clip
        }
        self.rate = Float(rate)
        self.path = path
        self.window = window
        self.screen = screen
        self.animation = config.animation
        self.direction = config.direction
        self.duration = config.duration
        self.revealing = revealing
        self.phase = revealing ? 0 : 1
        self.completion = completion
        super.init()
        window.restingFrame = path.target
        NotificationCenter.default.addObserver(self,selector:#selector(screenChanged),name:NSApplication.didChangeScreenParametersNotification,object:nil)
    }

    @objc private func screenChanged() { completion() }

    func prepareReveal() {
        window.displayIfNeeded()
        render()
    }

    func start() {
        if #available(macOS 14, *) {
            let link = screen.displayLink(target:self,selector:#selector(tick(_:)))
            if rate > 0 { link.preferredFrameRateRange = .init(minimum:rate,maximum:rate,preferred:rate) }
            invalidate = { link.invalidate() }
            link.add(to:.main,forMode:.common)
        } else {
            startLegacyLink()
        }
    }

    // Coalesce callbacks if the main thread falls behind on macOS 13.
    private func startLegacyLink() {
        var displayLink: CVDisplayLink?
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              CVDisplayLinkCreateWithCGDisplay(id,&displayLink) == kCVReturnSuccess,
              let link = displayLink else { completion(); return }
        let source = DispatchSource.makeUserDataAddSource(queue:.main)
        source.setEventHandler { [weak self] in self?.advance(CACurrentMediaTime()) }
        source.activate()
        guard CVDisplayLinkSetOutputHandler(link,{ _,_,_,_,_ in source.add(data:1); return kCVReturnSuccess }) == kCVReturnSuccess,
              CVDisplayLinkStart(link) == kCVReturnSuccess else { source.cancel(); completion(); return }
        invalidate = { source.cancel(); CVDisplayLinkStop(link) }
    }

    @available(macOS 14, *)
    @objc private func tick(_ link: CADisplayLink) { advance(link.targetTimestamp) }

    func reverse() {
        revealing.toggle()
        lastTime = nil
    }

    private func advance(_ time: Double) {
        guard invalidate != nil else { return }
        // The first link callback can arrive late while AppKit prepares a new window.
        // Start the clock on that callback, then keep elapsed time across missed frames.
        let delta = max(0,time-(lastTime ?? time))/duration
        lastTime = time
        phase += revealing ? delta : -delta
        window.frameSample?(time)
        if revealing ? phase >= 1 : phase <= 0 {
            completion()
            return
        }
        render()
    }

    private func render() {
        switch animation {
        case "slide", "glide":
            move(to:path.origin(at:phase,scale:screen.backingScaleFactor,glide:animation == "glide"))
            if window.alphaValue != 1 { window.alphaValue = 1 }
        case "fade":
            window.alphaValue = DropDownPath.smootherstep(phase)
        default:
            clip?.render(animation,phase:phase,direction:direction)
        }
    }

    private func move(to point: NSPoint) {
        let origin = clip == nil ? point : path.confinedOrigin(point,to:screen.frame)
        if window.frame.origin != origin { window.setFrameOrigin(origin) }
        clip?.translate(NSPoint(x:point.x-origin.x,y:point.y-origin.y))
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        invalidate?()
        invalidate = nil
        clip?.restore()
        if window.alphaValue != 1 { window.alphaValue = 1 }
        window.restingFrame = nil
        if window.frame.origin != path.target.origin { window.setFrameOrigin(path.target.origin) }
    }
}
