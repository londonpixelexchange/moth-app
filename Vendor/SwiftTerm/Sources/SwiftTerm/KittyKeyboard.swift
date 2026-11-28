// Kitty keyboard protocol: https://sw.kovidgoyal.net/kitty/keyboard-protocol/
import Foundation

struct KittyKeyboardState {
    var flags = 0
    var stack: [Int] = []
    mutating func update(_ parameters: [Int], prefix: UInt8) {
        let value = parameters.first ?? 0
        switch prefix {
        case 0x3e: // > push
            if stack.count == 32 { stack.removeFirst() }
            stack.append(flags); flags = value & 31
        case 0x3c: // < pop
            let count = max(1,value)
            if count > stack.count { stack.removeAll(); flags = 0 }
            else { flags = stack[stack.count-count]; stack.removeLast(count) }
        case 0x3d: // = set, add, remove
            switch parameters.count > 1 ? parameters[1] : 1 {
            case 1: flags = value & 31
            case 2: flags |= value & 31
            case 3: flags &= ~(value & 31)
            default: break
            }
        default: break
        }
    }
}

extension Terminal {
    public var kittyKeyboardFlags: Int { isCurrentBufferAlternate ? alternateKeyboard.flags : normalKeyboard.flags }
    func cmdKeyboard(_ parameters: [Int], _ collect: cstring) {
        guard collect.count == 1, let prefix = collect.first else {
            if collect.isEmpty { cmdRestoreCursor(parameters,collect) }
            return
        }
        if prefix == 0x3f { sendResponse(cc.CSI,"?\(kittyKeyboardFlags)u"); return }
        if isCurrentBufferAlternate { alternateKeyboard.update(parameters,prefix:prefix) }
        else { normalKeyboard.update(parameters,prefix:prefix) }
    }
}

#if os(macOS)
import AppKit

private enum KittyKeyMap {
    static let special: [UInt16:(Int,String?,Int?)] = [
            53:(27,nil,nil),36:(13,nil,nil),48:(9,nil,nil),51:(127,nil,nil),
            123:(57350,"D",1),124:(57351,"C",1),126:(57352,"A",1),125:(57353,"B",1),
            115:(57356,"H",1),119:(57357,"F",1),114:(57348,"~",2),117:(57349,"~",3),
            116:(57354,"~",5),121:(57355,"~",6),
            122:(57364,"P",1),120:(57365,"Q",1),99:(57366,"~",13),118:(57367,"S",1),
            96:(57368,"~",15),97:(57369,"~",17),98:(57370,"~",18),100:(57371,"~",19),
            101:(57372,"~",20),109:(57373,"~",21),103:(57374,"~",23),111:(57375,"~",24),
            56:(57441,nil,nil),60:(57447,nil,nil),59:(57442,nil,nil),62:(57448,nil,nil),
            58:(57443,nil,nil),61:(57449,nil,nil),55:(57444,nil,nil),54:(57450,nil,nil),
            57:(57358,nil,nil),105:(57376,nil,nil),107:(57377,nil,nil),113:(57378,nil,nil),106:(57379,nil,nil),64:(57380,nil,nil),79:(57381,nil,nil),80:(57382,nil,nil),90:(57383,nil,nil)
        ]
    static let keypad: [UInt16:Int] = [82:57399,83:57400,84:57401,85:57402,86:57403,87:57404,88:57405,89:57406,91:57407,92:57408,65:57409,75:57410,67:57411,78:57412,69:57413,76:57414,81:57415]
}

extension TerminalView {
    /// Returns nil when AppKit should handle text input (including compose/IME).
    func kittyKey(_ event: NSEvent, release: Bool = false) -> String? {
        let flags = terminal.kittyKeyboardFlags
        guard flags != 0, !isComposing else { return nil }
        let all = flags & 8 != 0, types = flags & 2 != 0
        if release && !types { return nil }
        let mods = event.modifierFlags
        var modifier = 1
        if mods.contains(.shift) { modifier += 1 }
        if mods.contains(.option) { modifier += 2 }
        if mods.contains(.control) { modifier += 4 }
        if mods.contains(.command) { modifier += 8 }
        if all && mods.contains(.capsLock) { modifier += 64 }
        let key = KittyKeyMap.special[event.keyCode]
        var code = key?.0
        if (all || flags & 1 != 0), let number = KittyKeyMap.keypad[event.keyCode] { code = number }
        let isModifier = (54...62).contains(event.keyCode)
        if isModifier && !all { return nil }
        if !all, [9,13,127].contains(code ?? -1), !mods.contains(.control), !mods.contains(.option), !mods.contains(.command) { return nil }
        let raw = mods.intersection([.shift,.capsLock]).isEmpty
            ? (event.charactersIgnoringModifiers ?? "")
            : (event.characters(byApplyingModifiers:[]) ?? event.charactersIgnoringModifiers ?? "")
        let text = event.characters ?? ""
        if code == nil {
            // Empty text is a dead-key/input-method event; let AppKit compose it.
            if text.isEmpty && mods.intersection([.control,.command]).isEmpty { return nil }
            if !all,!optionAsMetaKey,mods.contains(.option),!mods.contains(.control),text.unicodeScalars.contains(where:{$0.value > 127}) { return nil }
            guard raw.unicodeScalars.count == 1,let scalar = raw.unicodeScalars.first, scalar.value >= 32, scalar.value < 0xf700 || scalar.value > 0xf8ff else { return nil }
            code = Int(scalar.value)
            if !all && mods.intersection([.control,.option,.command]).isEmpty { return nil }
            if !all && flags & 1 == 0 { return nil }
        }
        guard let code else { return nil }
        let kind = release ? 3 : event.isARepeat ? 2 : 1
        let suffix = types && kind != 1 ? ":\(kind)" : ""
        // Functional keys with legacy CSI encodings retain them in enhanced mode.
        if let key,let final = key.1,let number = key.2 {
            let parameters = modifier == 1 && suffix.isEmpty ? (final == "~" ? "\(number)" : "") : "\(number);\(modifier)\(suffix)"
            return "\u{1b}[\(parameters)\(final)"
        }
        var keyField = "\(code)"
        if flags & 4 != 0,key == nil,mods.contains(.shift), let shifted = event.characters(byApplyingModifiers:.shift)?.unicodeScalars.first, Int(shifted.value) != code {
            keyField += ":\(shifted.value)"
        }
        var result = "\u{1b}[\(keyField);\(modifier)\(suffix)"
        if all && flags & 16 != 0 && !release && !mods.contains(.control) && !mods.contains(.command) {
            let scalars = text.unicodeScalars.filter { $0.value >= 32 && !($0.value >= 0xf700 && $0.value <= 0xf8ff) }
            if !scalars.isEmpty { result += ";" + scalars.map { String($0.value) }.joined(separator:":") }
        }
        return result + "u"
    }
}
#endif
