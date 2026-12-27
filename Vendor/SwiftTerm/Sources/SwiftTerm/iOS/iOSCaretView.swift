//
//  iOSCaretView.swift
//
// Implements the caret in the iOS caret view
//
//  Created by Miguel de Icaza on 3/20/20.
//

#if os(iOS) || os(visionOS)
import Foundation
import UIKit
import CoreText
import CoreGraphics

// The CaretView is used to show the cursor
class CaretView: UIView {
    weak var terminal: TerminalView?
    var ctline: CTLine?
    var bgColor: CGColor
    var paintType = "solid"
    var paintColors: [CGColor] = []
    var paintAngle: Double = 90
    func fillPaint(in context: CGContext, region: CGRect) {
        guard let first = paintColors.first else { context.fill([region]); return }
        guard paintType != "solid", paintColors.count > 1,
              let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: paintColors as CFArray, locations: nil) else {
            context.setFillColor(first); context.fill([region]); return
        }
        context.saveGState(); defer { context.restoreGState() }; context.clip(to: region)
        let center = CGPoint(x: region.midX, y: region.midY)
        if paintType == "radial" {
            context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: max(region.width, region.height)/2, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        } else {
            let a = paintAngle * .pi/180
            let dx = cos(a)*region.width/2, dy = sin(a)*region.height/2
            context.drawLinearGradient(gradient, start: CGPoint(x: center.x-dx, y: center.y-dy), end: CGPoint(x: center.x+dx, y: center.y+dy), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
    }
    var cornerRadius: CGFloat = 0
    var thickness: CGFloat = 2
    var tracksFocus = true
    var animationMode = "breathe"
    var animationPeriod: TimeInterval = 1.4
    
    public init (frame: CGRect, cursorStyle: CursorStyle, terminal: TerminalView)
    {
        style = cursorStyle
        bgColor = caretColor.cgColor
        self.terminal = terminal
        super.init(frame: frame)
        layer.isOpaque = false
        isUserInteractionEnabled = false
        updateView()
    }
    
    @objc func foreground () {
        updateCursorStyle()
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    var style: CursorStyle {
        didSet {
            updateCursorStyle ()
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow != nil {
            updateCursorStyle()
        }
    }
    
    override func didMoveToWindow() {
        if window != nil {
            NotificationCenter.default.addObserver(self, selector: #selector(foreground), name: NSNotification.Name(rawValue: UIApplication.willEnterForegroundNotification.rawValue), object: nil)
        } else {
            NotificationCenter.default.removeObserver(self,  name: NSNotification.Name(rawValue: UIApplication.willEnterForegroundNotification.rawValue), object: nil)
        }
        updateCursorStyle ();
    }
    
    private var activeAnimationSignature: String?
    func updateAnimation(to animate: Bool) {
        guard window != nil, animate, animationMode != "noblink" else { disableAnimations(); return }
        let signature = "\(animationMode):\(animationPeriod)"
        // Rendering and host config refreshes must not restart an unchanged blink cycle.
        if activeAnimationSignature == signature, layer.animation(forKey:"opacity") != nil { return }
        disableAnimations()
        activeAnimationSignature = signature
        if animationMode == "blink" {
            let animation = CAKeyframeAnimation(keyPath: "opacity")
            animation.values = [1, 0, 1]
            animation.keyTimes = [0, 0.5, 1]
            animation.calculationMode = .discrete
            animation.duration = animationPeriod
            animation.repeatCount = .infinity
            layer.add(animation, forKey: "opacity")
        } else {
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = 1; animation.toValue = 0.12
            animation.duration = animationPeriod / 2
            animation.autoreverses = true; animation.repeatCount = .infinity
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(animation, forKey: "opacity")
        }
    }

    func setText (ch: CharData) {
        let character = terminal?.terminal.getCharacter(for: ch) ?? " "
        let res = NSAttributedString (
            string: String (character),
            attributes: terminal?.getAttributedValue(ch.attribute, usingFg: caretColor, andBg: caretTextColor ?? terminal?.nativeForegroundColor ?? TTColor.black))
        ctline = CTLineCreateWithAttributedString(res)
        setNeedsDisplay(bounds)
    }
    
    func updateCursorStyle () {
        switch style {
        case .blinkUnderline, .blinkBlock, .blinkBar:
            updateAnimation(to: true)
        case .steadyBar, .steadyBlock, .steadyUnderline:
            updateAnimation(to: false)
        }
        updateView()
    }
    
    func disableAnimations() {
        activeAnimationSignature = nil
        layer.removeAnimation(forKey: "opacity")
        layer.opacity = 1
    }
    
    public var defaultCaretColor = UIColor.gray
    
    public var caretColor: UIColor = UIColor.gray {
        didSet {
            bgColor = caretColor.cgColor
            updateView()
        }
    }

    public var defaultCaretTextColor: UIColor? = nil
    public var caretTextColor: UIColor? = nil {
        didSet {
            updateView()
        }
    }

    func updateView() {
        setNeedsDisplay()
    }

    override public func draw (_ dirtyRect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext () else {
            return
        }
        context.scaleBy (x: 1, y: -1)
        context.translateBy(x: 0, y: -frame.height)

        drawCursor(in: context, hasFocus: tracksFocus ? (superview?.isFirstResponder ?? true) : true)
    }

}

extension TerminalView {
    public func configureCaret(animation: String, period: Double, radius: CGFloat, thickness: CGFloat,
                               colors: [UIColor], angle: Double) {
        guard let caret = caretView else { return }
        caret.animationMode = animation
        caret.animationPeriod = min(5, max(0.2, period))
        caret.cornerRadius = min(16, max(0, radius))
        caret.thickness = min(8, max(0.5, thickness))
        caret.paintType = colors.count > 1 ? "linear" : "solid"
        caret.paintColors = colors.prefix(6).map { $0.cgColor }
        caret.paintAngle = angle
        caret.updateCursorStyle()
    }
}
#endif
