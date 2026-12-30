#if os(macOS) || os(iOS) || os(visionOS)
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension TerminalView {
    private static func parseDynamicColor(_ value: String) -> Color? {
        let named = ["black":"000000", "white":"ffffff", "red":"ff0000", "green":"00ff00",
                     "blue":"0000ff", "yellow":"ffff00", "magenta":"ff00ff", "cyan":"00ffff",
                     "gray":"bebebe", "grey":"bebebe", "orange":"ffa500", "purple":"a020f0",
                     "pink":"ffc0cb", "brown":"a52a2a", "navy":"000080", "gold":"ffd700"]
        let text = value.lowercased()
        var components: [UInt16] = []
        if let hex = named[text] {
            return Color.parseColor(Array(("#"+hex).utf8)[...])
        } else if text.hasPrefix("#") {
            let digits = text.dropFirst()
            guard [3,6,9,12].contains(digits.count), digits.allSatisfy(\.isHexDigit) else { return nil }
            let length = digits.count / 3
            for i in 0..<3 {
                guard let number = UInt16(digits.dropFirst(i * length).prefix(length),radix:16) else { return nil }
                components.append(number << (16 - length * 4))
            }
        } else if text.hasPrefix("rgb:") || text.hasPrefix("rgbi:") {
            let floating = text.hasPrefix("rgbi:")
            let parts = text.dropFirst(floating ? 5 : 4).split(separator:"/",omittingEmptySubsequences:false)
            guard parts.count == 3 else { return nil }
            for part in parts {
                if floating {
                    guard let number = Double(part), number.isFinite else { return nil }
                    components.append(UInt16((min(1,max(0,number)) * 65535).rounded()))
                } else {
                    guard (1...4).contains(part.count), part.allSatisfy(\.isHexDigit),
                          let number = UInt32(part,radix:16) else { return nil }
                    components.append(UInt16(number * 65535 / ((1 << (4 * part.count)) - 1)))
                }
            }
        } else { return nil }
        return Color(red:components[0],green:components[1],blue:components[2])
    }

    func dynamicColors(_ data: ArraySlice<UInt8>) {
        guard data.count <= 16384, let text = String(bytes:data,encoding:.utf8) else { return }
        var replies = [String]()
        var changed = false
        for item in text.split(separator:";") {
            let fields = item.split(separator:"=",maxSplits:1,omittingEmptySubsequences:false)
            let key = String(fields[0])
            let value = fields.count == 2 ? String(fields[1]) : nil
            let index = Int(key).flatMap { terminal.ansiColors.indices.contains($0) && String($0) == key ? $0 : nil }
            let current: TTColor?
            switch key {
            case "foreground": current = nativeForegroundColor
            case "background": current = nativeBackgroundColor
            case "cursor": current = caretColor
            case "cursor_text": current = caretTextColor
            case "selection_background": current = selectedTextBackgroundColor
            case "selection_foreground": current = selectionInk
            default:
                guard let index else {
                    if value == "?" {
                        let encoded = Data(key.utf8).base64EncodedString().replacingOccurrences(of:"=",with:"")
                        replies.append("unknown=" + encoded)
                    }
                    continue
                }
                current = TTColor.make(color:terminal.ansiColors[index])
            }
            if value == "?" {
                let reply = index.map { terminal.indexedColourReply($0) } ??
                    terminal.colourReply(current?.getTerminalColor(), background: nativeBackgroundColor.getTerminalColor(),
                                         isBackground: key == "background" || key == "cursor_text" || key == "selection_foreground")
                replies.append(key + "=" + reply)
                continue
            }
            let next: TTColor?
            if let value {
                if value.isEmpty {
                    guard index == nil else { continue }
                    next = nil
                } else {
                    guard let color = Self.parseDynamicColor(value) else { continue }
                    if let index {
                        terminal.ansiColors[index] = color
                        changed = true
                        continue
                    }
                    next = TTColor.make(color:color)
                }
                if colorDefaults[key] == nil { colorDefaults[key] = .some(current) }
            } else if let index {
                terminal.ansiColors[index] = terminal.defaultAnsiColors[index]
                changed = true
                continue
            } else {
                guard let original = colorDefaults.removeValue(forKey:key) else { continue }
                next = original
            }
            switch key {
            case "foreground": if let next { nativeForegroundColor = next }
            case "background": if let next { nativeBackgroundColor = next }
            case "cursor": caretColor = next ?? nativeForegroundColor
            case "cursor_text": caretTextColor = next
            case "selection_background": selectedTextBackgroundColor = next ?? nativeForegroundColor
            case "selection_foreground": selectionInk = next
            default: break
            }
            changed = true
        }
        if changed { colorsChanged() }
        if !replies.isEmpty { terminal.sendResponse(text:"\u{1b}]21;" + replies.joined(separator:";") + "\u{1b}\\") }
    }
}
#endif
