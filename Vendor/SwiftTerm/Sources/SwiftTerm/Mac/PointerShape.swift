// SPDX-License-Identifier: MIT
#if os(macOS)
import AppKit

extension TerminalView {
    // AppKit has no public busy or diagonal resize cursors on macOS 13.
    private static let pointerShapes: [String: NSCursor] = {
        func symbol(_ name: String, fallback: NSCursor) -> NSCursor {
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 16, weight: .bold)) else { return fallback }
            let size = NSSize(width: image.size.width + 4, height: image.size.height + 4)
            let outlined = NSImage(size: size, flipped: false) { _ in
                func tinted(_ color: NSColor) -> NSImage {
                    NSImage(size: image.size, flipped: false) { rect in
                        image.draw(in: rect)
                        color.setFill()
                        rect.fill(using: .sourceIn)
                        return true
                    }
                }
                let mask = tinted(.white)
                for x in 1...3 {
                    for y in 1...3 {
                        mask.draw(at: NSPoint(x: x, y: y), from: .zero, operation: .sourceOver, fraction: 1)
                    }
                }
                tinted(.black).draw(at: NSPoint(x: 2, y: 2), from: .zero, operation: .sourceOver, fraction: 1)
                return true
            }
            return NSCursor(image: outlined, hotSpot: NSPoint(x: size.width / 2, y: size.height / 2))
        }
        let rising = symbol("arrow.up.right.and.arrow.down.left", fallback: .resizeLeftRight)
        let falling = symbol("arrow.up.left.and.arrow.down.right", fallback: .resizeLeftRight)
        let wait = symbol("hourglass", fallback: .arrow)
        var shapes: [String: NSCursor] = [
            "default": .arrow, "text": .iBeam, "vertical-text": .iBeamCursorForVerticalLayout,
            "pointer": .pointingHand, "grab": .openHand, "grabbing": .closedHand,
            "crosshair": .crosshair, "cell": symbol("plus", fallback: .crosshair),
            "alias": .dragLink, "copy": .dragCopy, "no-drop": .operationNotAllowed,
            "not-allowed": .operationNotAllowed, "wait": wait, "progress": wait,
            "help": symbol("questionmark.circle.fill", fallback: .arrow),
            "move": symbol("arrow.up.and.down.and.arrow.left.and.right", fallback: .openHand),
            "e-resize": .resizeRight, "w-resize": .resizeLeft, "ew-resize": .resizeLeftRight,
            "n-resize": .resizeUp, "s-resize": .resizeDown, "ns-resize": .resizeUpDown,
            "ne-resize": rising, "sw-resize": rising, "nesw-resize": rising,
            "nw-resize": falling, "se-resize": falling, "nwse-resize": falling
        ]
        if #available(macOS 15, *) {
            shapes["zoom-in"] = .zoomIn
            shapes["zoom-out"] = .zoomOut
        } else {
            shapes["zoom-in"] = symbol("plus.magnifyingglass", fallback: .crosshair)
            shapes["zoom-out"] = symbol("minus.magnifyingglass", fallback: .crosshair)
        }
        return shapes
    }()

    func terminalPointer(_ flags: NSEvent.ModifierFlags) -> NSCursor {
        guard let terminal, !flags.contains(.shift) else { return .iBeam }
        if let name = terminal.pointerStack.last, let cursor = Self.pointerShapes[name] { return cursor }
        return allowMouseReporting && terminal.mouseMode != .off ? .arrow : .iBeam
    }

    func setPointerShape(_ bytes: ArraySlice<UInt8>) {
        guard bytes.count <= 4096, let payload = String(bytes: bytes, encoding: .ascii) else { return }
        let previous = terminal.pointerStack.last
        switch payload.first {
        case "?":
            let answers = payload.dropFirst().split(separator: ",", omittingEmptySubsequences: false).map { name -> String in
                switch name {
                case "__current__": return previous ?? "0"
                case "__default__": return "text"
                case "__grabbed__": return "default"
                default: return Self.pointerShapes[String(name)] == nil ? "0" : "1"
                }
            }
            terminal.sendResponse(text: "\u{1b}]22;" + answers.joined(separator: ",") + "\u{1b}\\")
            return
        case "<":
            _ = terminal.pointerStack.popLast()
        case ">":
            for part in payload.dropFirst().split(separator: ",") {
                let name = String(part)
                guard Self.pointerShapes[name] != nil else { continue }
                if terminal.pointerStack.count == 16 { terminal.pointerStack.removeFirst() }
                terminal.pointerStack.append(name)
            }
        default:
            let name = payload.first == "=" ? String(payload.dropFirst()) : payload
            guard name.isEmpty || Self.pointerShapes[name] != nil else { return }
            _ = terminal.pointerStack.popLast()
            if !name.isEmpty { terminal.pointerStack.append(name) }
        }
        if previous != terminal.pointerStack.last { window?.invalidateCursorRects(for: self) }
    }
}
#endif
