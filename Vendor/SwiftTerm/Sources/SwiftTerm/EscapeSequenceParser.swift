//
//  EscapeSequenceParser.swift
//  SwiftTerm
//
//  Created by Miguel de Icaza on 3/28/19.
//  Copyright © 2019 Miguel de Icaza. All rights reserved.
//
// The state machien has been extended to allow ":" in the CSI Param state to initiate a new
// parameter value.   This is strictly not part of the spec, but necessary to parse the
// color scheme CSI [ 48:2:R:G:B m sequence which uses ":" instead of the more common ";"
//
// Alternative approaches:
//   * only allow ":" as a CsiParam if the first param is a 48/38.
//   * create an additiona "ignoredBuffer" that is passed to functions interested in those,
//     and this could be one of those.   Would be a little stricter, and probably better

import Foundation

enum ParserState : UInt8 {
    case ground = 0
    case escape
    case escapeIntermediate
    case csiEntry
    case csiParam
    case csiIntermediate
    case csiIgnore
    case sosPmApcString
    case oscString
    case apcString
    case dcsEntry
    case dcsParam
    case dcsIgnore
    case dcsIntermediate
    case dcsPassthrough
}

typealias cstring = [UInt8]

class ParsingState {
    var position: Int
    var code: UInt8
    var currentState: ParserState
    var print: Int
    var dcs: Int
    var osc: cstring
    var apc: cstring
    var collect: cstring
    var parameters: [Int32]
    var abort: Bool
    
    init ()
    {
        position = 0
        code = 0
        currentState = .ground
        print = 0
        dcs = 0
        osc = []
        apc = []
        collect = []
        parameters = []
        abort = false
    }
}

enum ParserAction : UInt8 {
    case ignore = 0
    case error
    case print
    case execute
    case oscStart
    case oscPut
    case oscEnd
    case csiDispatch
    case param
    case collect
    case escDispatch
    case clear
    case dcsHook
    case dcsPut
    case dcsUnhook
}

struct FastCSI {
    let end: Int,kind: Int,first: Int,second: Int,third: Int
    // Indexed foreground/background use private kinds 138/148; wire
    // parameters remain the ordinary 38/48;5;index sequence.
    @inline(__always) func applyingColor(to previous: Attribute) -> Attribute? {
        if kind == 0 { return CharData.defaultAttr }
        if kind == 38 || kind == 48 {
            let color = Attribute.Color.trueColor(red:UInt8(min(first,255)),green:UInt8(min(second,255)),blue:UInt8(min(third,255)))
            return Attribute(fg:kind == 38 ? color:previous.fg,bg:kind == 48 ? color:previous.bg,style:previous.style,
                             underlineStyle:previous.underlineStyle,underlineColor:previous.underlineColor)
        }
        var foreground = previous.fg,background = previous.bg
        switch kind {
        case 138: foreground = .ansi256(code:UInt8(min(first,255)))
        case 148: background = .ansi256(code:UInt8(min(first,255)))
        case 30...37: foreground = .ansi256(code:UInt8(kind-30))
        case 40...47: background = .ansi256(code:UInt8(kind-40))
        case 90...97: foreground = .ansi256(code:UInt8(kind-82))
        case 100...107: background = .ansi256(code:UInt8(kind-92))
        case 39: foreground = CharData.defaultAttr.fg
        case 49: background = CharData.defaultAttr.bg
        default: return nil
        }
        return Attribute(fg:foreground,bg:background,style:previous.style,
                         underlineStyle:previous.underlineStyle,underlineColor:previous.underlineColor)
    }
}

struct TransitionTable {
    // data is packed like this:
    // currentState << 8 | characterCode  -->  action << 4 | nextState
    var table: [UInt8]
    
    init (len: Int)
    {
        table = Array.init (repeating: 0, count: len)
    }
    
    mutating func add (code: UInt8, state: ParserState, action: ParserAction, next: ParserState)
    {
        let v = (UInt8 (action.rawValue) << 4) | next.rawValue
        table [(Int (state.rawValue) << 8) | Int(code)] = v
    }
    
    mutating func add (codes: [UInt8], state: ParserState, action: ParserAction, next: ParserState)
    {
        for c in codes {
            add (code: c, state: state, action: action, next: next)
        }
    }
    
    subscript (idx: Int) -> UInt8 {
        get {
            return table [idx]
        }
    }
}

protocol  DcsHandler {
    func hook (collect: cstring, parameters: [Int],  flag: UInt8)
    func put (data : ArraySlice<UInt8>)
    func unhook ()
}

/// The engine that drives the parsing of the data stream for the terminal.
///
/// It is used by the ``Terminal`` to interpret the sequence of bytes coming, and
/// it is possible for users to hook up Operating System Command handlers (OSC -
/// they begin with the two byte sequence ESC and ]).   These are typically used
/// to implement custom communication channels.
///
public class EscapeSequenceParser {
    
    static func r (low: UInt8, high: UInt8) -> [UInt8]
    {
        let c = high-low
        var ret = [UInt8]()
        for x in 0..<c {
            ret.append(low + x)
        }
        return ret;
    }
    
    static func rinclusive (low: ParserState, high: ParserState)-> [ParserState]
    {
        let c = high.rawValue-low.rawValue
        var ret = [ParserState]()
        for x in 0...c {
            ret.append(ParserState (rawValue: low.rawValue + x)!)
        }
        return ret;
    }
    
    static let NonAsciiPrintable : UInt8 = 0xa0
    private static let vt500Transitions = buildVt500TransitionTable()

    
    static func buildVt500TransitionTable () -> TransitionTable
    {
        var table = TransitionTable(len: 4095)
        let states = rinclusive(low: .ground, high: .dcsPassthrough)
        
        // table with default transition
        for state in states {
            for code in 0...NonAsciiPrintable {
                table.add(code: code, state: state, action: .error, next: .ground)
            }
        }
        
        // printables
        let printables = r (low: 0x20, high: 0x7f)
        let executables = r (low: 0x00, high: 0x19) + r (low: 0x1c, high: 0x20)
        table.add (codes: printables, state: .ground, action: .print, next: .ground)
        
        // global anywhere rules
        for state in states {
            table.add (codes: [0x18, 0x1a, 0x99, 0x9a], state: state, action: .execute, next: .ground)
            table.add (codes: r (low: 0x80, high: 0x90), state: state, action: .execute, next: .ground)
            table.add (codes: r (low: 0x90, high: 0x98), state: state, action: .execute, next: .ground)
            table.add (code: 0x9c, state: state, action: .ignore, next: .ground) // ST as terminator
            table.add (code: 0x1b, state: state, action: .clear, next: .escape)  // ESC
            table.add (code: 0x9d, state: state, action: .oscStart, next: .oscString)  // OSC
            table.add (codes: [0x98, 0x9e], state: state, action: .ignore, next: .sosPmApcString)
            table.add (code: 0x9f, state: state, action: .oscStart, next: .apcString)
            table.add (code: 0x9b, state: state, action: .clear, next: .csiEntry)  // CSI
            table.add (code: 0x90, state: state, action: .clear, next: .dcsEntry)  // DCS
        }
        // rules for executable and 0x7f
        table.add (codes: executables, state: .ground, action: .execute, next: .ground)
        table.add (codes: executables, state: .escape, action: .execute, next: .escape)
        table.add (code: 0x7f, state: .escape, action: .ignore, next: .escape)
        table.add (codes: executables, state: .oscString, action: .ignore, next: .oscString)
        table.add (codes: executables, state: .apcString, action: .ignore, next: .apcString)
        table.add (codes: executables, state: .csiEntry, action: .execute, next: .csiEntry)
        table.add (code: 0x7f, state: .csiEntry, action: .ignore, next: .csiEntry)
        table.add (codes: executables, state: .csiParam, action: .execute, next: .csiParam)
        table.add (code: 0x7f, state: .csiParam, action: .ignore, next: .csiParam)
        table.add (codes: executables, state: .csiIgnore, action: .execute, next: .csiIgnore)
        table.add (codes: executables, state: .csiIntermediate, action: .execute, next: .csiIntermediate)
        table.add (code: 0x7f, state: .csiIntermediate, action: .ignore, next: .csiIntermediate)
        table.add (codes: executables, state: .escapeIntermediate, action: .execute, next: .escapeIntermediate)
        table.add (code: 0x7f, state: .escapeIntermediate, action: .ignore, next: .escapeIntermediate)
        // osc
        table.add (code: 0x5d, state: .escape, action: .oscStart, next: .oscString)
        table.add (codes: printables, state: .oscString, action: .oscPut, next: .oscString)
        table.add (code: 0x7f, state: .oscString, action: .oscPut, next: .oscString)
        table.add (codes: [0x9c, 0x1b, 0x18, 0x1a, 0x07], state: .oscString, action: .oscEnd, next: .ground)
        table.add (codes: r (low: 0x1c, high: 0x20), state: .oscString, action: .ignore, next: .oscString)
        // apc
        table.add (code: 0x5f, state: .escape, action: .oscStart, next: .apcString)
        table.add (codes: printables, state: .apcString, action: .oscPut, next: .apcString)
        table.add (code: 0x7f, state: .apcString, action: .oscPut, next: .apcString)
        table.add (codes: [0x9c, 0x1b, 0x18, 0x1a, 0x07], state: .apcString, action: .oscEnd, next: .ground)
        table.add (codes: r (low: 0x1c, high: 0x20), state: .apcString, action: .ignore, next: .apcString)
        // sos/pm does nothing
        table.add (codes: [0x58, 0x5e], state: .escape, action: .ignore, next: .sosPmApcString)
        table.add (codes: printables, state: .sosPmApcString, action: .ignore, next: .sosPmApcString)
        table.add (codes: executables, state: .sosPmApcString, action: .ignore, next: .sosPmApcString)
        table.add (code: 0x9c, state: .sosPmApcString, action: .ignore, next: .ground)
        table.add (code: 0x7f, state: .sosPmApcString, action: .ignore, next: .sosPmApcString)
        // csi entries
        table.add (code: 0x5b, state: .escape, action: .clear, next: .csiEntry)
        table.add (codes: r (low: 0x40, high: 0x7f), state: .csiEntry, action: .csiDispatch, next: .ground)
        table.add (codes: r (low: 0x30, high: 0x3a), state: .csiEntry, action: .param, next: .csiParam)
        table.add (code: 0x3b, state: .csiEntry, action: .param, next: .csiParam)
        table.add (codes: [0x3c, 0x3d, 0x3e, 0x3f], state: .csiEntry, action: .collect, next: .csiParam)
        table.add (codes: r (low: 0x30, high: 0x3a), state: .csiParam, action: .param, next: .csiParam)
        table.add (code: 0x3b, state: .csiParam, action: .param, next: .csiParam)
        table.add (codes: r (low: 0x40, high: 0x7f), state: .csiParam, action: .csiDispatch, next: .ground)
        table.add (codes: [0x3c, 0x3d, 0x3e, 0x3f], state: .csiParam, action: .ignore, next: .csiIgnore)
        
        // csi for ":"
        table.add (code: 0x3a, state: .csiParam, action: .param, next: .csiParam)
        table.add (codes: r (low: 0x20, high: 0x40), state: .csiIgnore, action: .ignore, next: .csiIgnore)
        table.add (code: 0x7f, state: .csiIgnore, action: .ignore, next: .csiIgnore)
        table.add (codes: r (low: 0x40, high: 0x7f), state: .csiIgnore, action: .ignore, next: .ground)
        //table.Add (code: 0x3a, state: .CsiEntry, action: .Ignore, next: .CsiIgnore)
        table.add (codes: r (low: 0x20, high: 0x30), state: .csiEntry, action: .collect, next: .csiIntermediate)
        table.add (codes: r (low: 0x20, high: 0x30), state: .csiIntermediate, action: .collect, next: .csiIntermediate)
        table.add (codes: r (low: 0x30, high: 0x40), state: .csiIntermediate, action: .ignore, next: .csiIgnore)
        table.add (codes: r (low: 0x40, high: 0x7f), state: .csiIntermediate, action: .csiDispatch, next: .ground)
        table.add (codes: r (low: 0x20, high: 0x30), state: .csiParam, action: .collect, next: .csiIntermediate)
        // escIntermediate
        table.add (codes: r (low: 0x20, high: 0x30), state: .escape, action: .collect, next: .escapeIntermediate)
        table.add (codes: r (low: 0x20, high: 0x30), state: .escapeIntermediate, action: .collect, next: .escapeIntermediate)
        table.add (codes: r (low: 0x30, high: 0x7f), state: .escapeIntermediate, action: .escDispatch, next: .ground)
        table.add (codes: r (low: 0x30, high: 0x50), state: .escape, action: .escDispatch, next: .ground)
        table.add (codes: r (low: 0x51, high: 0x58), state: .escape, action: .escDispatch, next: .ground)
        table.add (codes: [0x59, 0x5a, 0x5c], state: .escape, action: .escDispatch, next: .ground)
        table.add (codes: r (low: 0x60, high: 0x7f), state: .escape, action: .escDispatch, next: .ground)
        // dcs entry
        table.add (code: 0x50, state: .escape, action: .clear, next: .dcsEntry)
        table.add (codes: executables, state: .dcsEntry, action: .ignore, next: .dcsEntry)
        table.add (code: 0x7f, state: .dcsEntry, action: .ignore, next: .dcsEntry)
        table.add (codes: r (low: 0x1c, high: 0x20), state: .dcsEntry, action: .ignore, next: .dcsEntry)
        table.add (codes: r (low: 0x20, high: 0x30), state: .dcsEntry, action: .collect, next: .dcsIntermediate)
        table.add (code: 0x3a, state: .dcsEntry, action: .ignore, next: .dcsIgnore)
        table.add (codes: r (low: 0x30, high: 0x3a), state: .dcsEntry, action: .param, next: .dcsParam)
        table.add (code: 0x3b, state: .dcsEntry, action: .param, next: .dcsParam)
        table.add (codes: [0x3c, 0x3d, 0x3e, 0x3f], state: .dcsEntry, action: .collect, next: .dcsParam)
        table.add (codes: executables, state: .dcsIgnore, action: .ignore, next: .dcsIgnore)
        table.add (codes: r (low: 0x20, high: 0x80), state: .dcsIgnore, action: .ignore, next: .dcsIgnore)
        table.add (codes: r (low: 0x1c, high: 0x20), state: .dcsIgnore, action: .ignore, next: .dcsIgnore)
        table.add (codes: executables, state: .dcsParam, action: .ignore, next: .dcsParam)
        table.add (code: 0x7f, state: .dcsParam, action: .ignore, next: .dcsParam)
        table.add (codes: r (low: 0x1c, high: 0x20), state: .dcsParam, action: .ignore, next: .dcsParam)
        table.add (codes: r (low: 0x30, high: 0x3a), state: .dcsParam, action: .param, next: .dcsParam)
        table.add (code: 0x3b, state: .dcsParam, action: .param, next: .dcsParam)
        table.add (codes: [0x3a, 0x3c, 0x3d, 0x3e, 0x3f], state: .dcsParam, action: .ignore, next: .dcsIgnore)
        table.add (codes: r (low: 0x20, high: 0x30), state: .dcsParam, action: .collect, next: .dcsIntermediate)
        table.add (codes: executables, state: .dcsIntermediate, action: .ignore, next: .dcsIntermediate)
        table.add (code: 0x7f, state: .dcsIntermediate, action: .ignore, next: .dcsIntermediate)
        table.add (codes: r (low: 0x1c, high: 0x20), state: .dcsIntermediate, action: .ignore, next: .dcsIntermediate)
        table.add (codes: r (low: 0x20, high: 0x30), state: .dcsIntermediate, action: .collect, next: .dcsIntermediate)
        table.add (codes: r (low: 0x30, high: 0x40), state: .dcsIntermediate, action: .ignore, next: .dcsIgnore)
        table.add (codes: r (low: 0x40, high: 0x7f), state: .dcsIntermediate, action: .dcsHook, next: .dcsPassthrough)
        table.add (codes: r (low: 0x40, high: 0x7f), state: .dcsParam, action: .dcsHook, next: .dcsPassthrough)
        table.add (codes: r (low: 0x40, high: 0x7f), state: .dcsEntry, action: .dcsHook, next: .dcsPassthrough)
        table.add (codes: executables, state: .dcsPassthrough, action: .dcsPut, next: .dcsPassthrough)
        table.add (codes: printables, state: .dcsPassthrough, action: .dcsPut, next: .dcsPassthrough)
        table.add (code: 0x7f, state: .dcsPassthrough, action: .ignore, next: .dcsPassthrough)
        table.add (codes: [0x1b, 0x9c], state: .dcsPassthrough, action: .dcsUnhook, next: .ground)
        // CAN belongs to the executable range above, but cancels a DCS just
        // like SUB rather than becoming part of its payload.
        table.add (codes: [0x18, 0x1a], state: .dcsPassthrough, action: .execute, next: .ground)
        table.add (code: NonAsciiPrintable, state: .oscString, action: .oscPut, next: .oscString)
        table.add (code: NonAsciiPrintable, state: .apcString, action: .oscPut, next: .apcString)
        return table
    }
    
    // Array of parameters, and "collect" string
    typealias CsiHandler = ([Int],cstring) -> ()
    typealias CsiHandlerFallback = ([Int],cstring,UInt8) -> ()
    
    /// Signature for an OSC handler, it will receive the byte array containing the data to this OSC sequence
    public typealias OscHandler = (ArraySlice<UInt8>) -> ()
    
    /// If no OSC handler is found, this is the signature of a fallback method that will
    /// receive both the OSC code as the first parameter, along with a byte array containing
    /// the payload for the OSC message.
    public typealias OscHandlerFallback = (Int, ArraySlice<UInt8>) -> ()

    /// Signature for an APC handler, it will receive the byte array containing the data to this APC sequence
    public typealias ApcHandler = (ArraySlice<UInt8>) -> ()
    public typealias ApcHandlerFallback = (UInt8, ArraySlice<UInt8>) -> ()
    
    typealias DscHandlerFallback = (UInt8, [Int]) -> ()
    
    // Collect + flag
    typealias EscHandler = (cstring, UInt8) -> ()
    typealias EscHandlerFallback = (cstring, UInt8) -> ()
    
    // Range of bytes to print out
    typealias PrintHandler = (ArraySlice<UInt8>) -> ()
    
    typealias ExecuteHandler = () -> ()
    
    /// Maps an integer code to a custom OSC handler that will be invoked when this value is
    /// found. Custom handlers are checked before built-in handlers, allowing overrides.
    /// For example, to set a handler for the OSC 123, you would do:
    /// ```
    /// terminal.parser.oscHandlers [123] = { [unowned self] data in
    ///     guard let cmd = String (bytes: data, encoding: .utf8) else { return }
    ///     print ("The parameters to my OSC handler are: \(cmd)")
    /// }
    /// ```
    public var oscHandlers: [Int:OscHandler] = [:]
    
    var activeDcsHandler: DcsHandler? = nil
    var errorHandler: (ParsingState) -> ParsingState = { (state : ParsingState) -> ParsingState in return state; }

    // Reference to the terminal for direct dispatch. A callback can reassign
    // this association; invalidate the per-parse execute target in that case.
    private var terminalAssociationVersion: UInt64 = 0
    unowned var terminal: Terminal? {
        didSet { terminalAssociationVersion &+= 1 }
    }

    var initialState: ParserState = .ground
    var currentState: ParserState = .ground
    
    // buffers over several calls
    var _osc: cstring
    static let maximumRetainedOscBytes = 1024 * 1024
    private let maximumOscBytes: Int
    private let maximumApcBytes: Int
    private var stringDiscarded = false
    private var oscLimit = Int.max
    var oscPayloadLimits: [Int:(bytes: Int, reject: () -> Void)] = [:]
    private var activePayloadLimit = Int.max
    var _apc: cstring
    var _pars: [Int]
    // Empty for the common semicolon-only form. After the first colon this
    // records one separator per preceding parameter, without retaining digits.
    var _paramSeparators: [UInt8]
    var _collect: cstring
    // An optional sink for spans already known to contain only printable ASCII.
    // Replacing the regular handler restores its ownership of every print span.
    private var printTerminalIdentity: ObjectIdentifier?
    private var printHandlerVersion: UInt64 = 0
    private func invalidateDirectPrint() {
        printTerminalIdentity = nil
        printHandlerVersion &+= 1
    }
    var asciiPrintHandler: PrintHandler? {
        didSet { invalidateDirectPrint() }
    }
    var printHandler: PrintHandler = { (slice : ArraySlice<UInt8>) -> () in } {
        didSet { asciiPrintHandler = nil;invalidateDirectPrint() }
    }
    var printStateReset: () -> () = {  } {
        didSet { invalidateDirectPrint() }
    }

    /// Standard sinks have a single immutable owner during a parse. Custom
    /// callbacks invalidate this shortcut immediately, including mid-feed.
    func setTerminalPrintHandlers(_ terminal: Terminal) {
        printHandler = { [unowned terminal] in terminal.handlePrint($0) }
        asciiPrintHandler = { [unowned terminal] in terminal.handleASCII($0) }
        printStateReset = { [unowned terminal] in terminal.printStateReset() }
        printTerminalIdentity = ObjectIdentifier(terminal)
    }

    @inline(__always)
    private func resetPrintState(on target: Terminal?,version: UInt64) {
        if let target,printHandlerVersion == version { target.printStateReset() }
        else { printStateReset() }
    }
    
    // The transition map is built once and never changes during parsing.
    // Value storage avoids a dynamically dispatched, retained object lookup
    // for each control/escape byte.
    let table: TransitionTable
    
    init (terminal: Terminal? = nil, maximumOscBytes: Int = 65 * 1024 * 1024,
          maximumApcBytes: Int = 65 * 1024 * 1024)
    {
        self.maximumOscBytes = max(0, maximumOscBytes)
        self.maximumApcBytes = max(0, maximumApcBytes)
        self.terminal = terminal
        table = EscapeSequenceParser.vt500Transitions
        _osc = []
        _apc = []
        _pars = [0]
        _paramSeparators = []
        _collect = []
    }

    // MARK: - Dispatch Methods

    func dispatchExecute(code: UInt8) {
        guard let terminal = terminal else { return }
        execute(code:code,on:terminal)
    }

    private func execute(code: UInt8,on terminal: borrowing Terminal) {
        switch code {
        case 7:    terminal.tdel?.bell(source: terminal)
        case 8:    terminal.cmdBackspace()
        case 9:    terminal.cmdTab()
        case 10:   terminal.cmdLineFeed()
        case 11:   terminal.cmdLineFeedBasic()
        case 12:   terminal.cmdLineFeedBasic()
        case 13:   terminal.cmdCarriageReturn()
        case 14:   terminal.cmdShiftOut()
        case 15:   terminal.cmdShiftIn()
        case 0x84: terminal.cmdIndex()
        case 0x85: terminal.cmdNextLine()
        case 0x88: terminal.cmdTabSet()
        default:   break
        }
    }

    func dispatchCsi(code: UInt8, pars: [Int], collect: cstring) {
        guard let terminal = terminal else {
            csiHandlerFallback(pars, collect, code)
            return
        }
        dispatchCsi(code:code,pars:pars,collect:collect,on:terminal)
    }

    private func dispatchCsi(code: UInt8,pars: [Int],collect: cstring,on terminal: borrowing Terminal) {
        switch code {
        case 0x40: terminal.cmdInsertChars(pars, collect)       // @
        case 0x41: terminal.cmdCursorUp(pars, collect)          // A
        case 0x42: terminal.cmdCursorDown(pars, collect)        // B
        case 0x43: terminal.cmdCursorForward(pars, collect)     // C
        case 0x44: terminal.cmdCursorBackward(pars, collect)    // D
        case 0x45: terminal.cmdCursorNextLine(pars, collect)    // E
        case 0x46: terminal.cmdCursorPrecedingLine(pars, collect) // F
        case 0x47: terminal.cmdCursorCharAbsolute(pars, collect) // G
        case 0x48: terminal.cmdCursorPosition(pars, collect)    // H
        case 0x49: terminal.cmdCursorForwardTab(pars, collect)  // I
        case 0x4a: terminal.cmdEraseInDisplay(pars, collect)    // J
        case 0x4b: terminal.cmdEraseInLine(pars, collect)       // K
        case 0x4c: terminal.cmdInsertLines(pars, collect)       // L
        case 0x4d: terminal.cmdDeleteLines(pars, collect)       // M
        case 0x50: terminal.cmdDeleteChars(pars, collect)       // P
        case 0x53: terminal.cmdScrollUp(pars, collect)          // S
        case 0x54: terminal.csiT(pars, collect)                 // T
        case 0x58: terminal.cmdEraseChars(pars, collect)        // X
        case 0x5a: terminal.cmdCursorBackwardTab(pars, collect) // Z
        case 0x60: terminal.cmdCharPosAbsolute(pars, collect)   // `
        case 0x61: terminal.cmdHPositionRelative(pars, collect) // a
        case 0x62: terminal.cmdRepeatPrecedingCharacter(pars, collect) // b
        case 0x63: terminal.cmdSendDeviceAttributes(pars, collect) // c
        case 0x64: terminal.cmdLinePosAbsolute(pars, collect)   // d
        case 0x65: terminal.cmdVPositionRelative(pars, collect) // e
        case 0x66: terminal.cmdHVPosition(pars, collect)        // f
        case 0x67: terminal.cmdTabClear(pars, collect)          // g
        case 0x68: terminal.cmdSetMode(pars, collect)           // h
        case 0x6c: terminal.cmdResetMode(pars, collect)         // l
        case 0x6d: terminal.cmdCsiM(pars, collect)              // m
        case 0x6e: terminal.cmdDeviceStatus(pars, collect)      // n
        case 0x70: terminal.csiPHandler(pars, collect)          // p
        case 0x71: terminal.cmdSetCursorStyle(pars, collect)    // q
        case 0x72: terminal.cmdSetScrollRegion(pars, collect)   // r
        case 0x73:                                              // s
            if terminal.marginMode {
                terminal.cmdSetMargins(pars, collect)
            } else {
                terminal.cmdSaveCursor(pars, collect)
            }
        case 0x74: terminal.csit(pars, collect)                 // t
        case 0x75: terminal.cmdKeyboard(pars, collect)     // u
        case 0x76: terminal.csiCopyRectangularArea(pars, collect) // v
        case 0x78: terminal.csiX(pars, collect)                 // x (DECFRA)
        case 0x79: terminal.cmdDECRQCRA(pars, collect)          // y
        case 0x7a: terminal.csiZ(pars, collect)                 // z (DECERA)
        case 0x7b: terminal.csiOpenBrace(pars, collect)         // {
        case 0x7d: terminal.csiCloseBrace(pars, collect)        // }
        case 0x7e: terminal.cmdDeleteColumns(pars, collect)     // ~
        default:
            csiHandlerFallback(pars, collect, code)
        }
    }

    func dispatchEsc(collect: cstring, code: UInt8) {
        guard let terminal = terminal else {
            escHandlerFallback(collect, code)
            return
        }

        if collect.isEmpty {
            // Single-character ESC sequences
            switch code {
            case 0x36: terminal.columnIndex(back: true)         // 6
            case 0x37: terminal.cmdSaveCursor([], [])           // 7
            case 0x38: terminal.cmdRestoreCursor([], [])        // 8
            case 0x39: terminal.columnIndex(back: false)        // 9
            case 0x44: terminal.cmdIndex()                      // D
            case 0x45: terminal.cmdNextLine()                   // E
            case 0x48: terminal.cmdTabSet()                     // H
            case 0x4d: terminal.reverseIndex()                  // M
            case 0x3c: break                                    // ESC < returns to ANSI mode, already active
            case 0x3d: terminal.cmdKeypadApplicationMode()      // =
            case 0x3e: terminal.cmdKeypadNumericMode()          // >
            case 0x63: terminal.cmdReset()                      // c
            case 0x6e: terminal.setgLevel(2)                    // n
            case 0x6f: terminal.setgLevel(3)                    // o
            case 0x7c: terminal.setgLevel(3)                    // |
            case 0x7d: terminal.setgLevel(2)                    // }
            case 0x7e: terminal.setgLevel(1)                    // ~
            case 0x5c: break                                    // \ (ST terminator, no-op)
            default:
                escHandlerFallback(collect, code)
            }
        } else if collect.count == 1 {
            let prefix = collect[0]
            switch prefix {
            case 0x25: // "%" prefix
                switch code {
                case 0x40, 0x47: terminal.cmdSelectDefaultCharset() // %@ or %G
                default: escHandlerFallback(collect, code)
                }
            case 0x23: // "#" prefix
                switch code {
                case 0x33: terminal.cmdSetDoubleHeightTop()     // #3
                case 0x34: terminal.cmdSetDoubleHeightBottom()  // #4
                case 0x35: terminal.cmdSingleWidthSingleHeight() // #5
                case 0x36: terminal.cmdDoubleWidthSingleHeight() // #6
                case 0x38: terminal.cmdScreenAlignmentPattern() // #8
                default: escHandlerFallback(collect, code)
                }
            case 0x20: // " " prefix
                switch code {
                case 0x47: terminal.cmdSet8BitControls()        // space + G
                case 0x46: terminal.cmdSet7BitControls()        // space + F
                default: escHandlerFallback(collect, code)
                }
            case 0x28, 0x29, 0x2a, 0x2b, 0x2d, 0x2e, 0x2f: // ( ) * + - . /
                // Charset designation
                if CharSets.all.keys.contains(code) {
                    terminal.selectCharset([prefix, code])
                } else {
                    escHandlerFallback(collect, code)
                }
            default:
                escHandlerFallback(collect, code)
            }
        } else {
            escHandlerFallback(collect, code)
        }
    }

    func dispatchOsc(code: Int, data: ArraySlice<UInt8>) {
        // Check user-registered handlers first (allows override)
        if let handler = oscHandlers[code] {
            handler(data)
            return
        }

        guard let terminal = terminal else {
            oscHandlerFallback(code, data)
            return
        }

        switch code {
        case 0:    terminal.setTitle(text: String(bytes: data, encoding: .utf8) ?? "")
        case 1:    terminal.setIconTitle(text: String(bytes: data, encoding: .utf8) ?? "")
        case 2:    terminal.setTitle(text: String(bytes: data, encoding: .utf8) ?? "")
        case 4:    terminal.oscChangeOrQueryColorIndex(data)
        case 6:    terminal.oscSetCurrentDocument(data)
        case 7:    terminal.oscSetCurrentDirectory(data)
        case 8:    terminal.oscHyperlink(data)
        case 9:
            if !terminal.oscProgressReport(data) {
                oscHandlerFallback(code, data)
            }
        case 10:   terminal.oscSetColors(data, startAt: 0)
        case 11:   terminal.oscSetColors(data, startAt: 1)
        case 12:   terminal.oscSetColors(data, startAt: 2)
        case 52:   terminal.oscClipboard(data)
        case 66:   terminal.sizedText(data)
        case 104:  terminal.oscResetColor(data)
        case 112:  terminal.tdel?.setCursorColor(source: terminal, color: nil)
        case 133:  terminal.oscShellIntegration(data)
        case 777:  terminal.oscNotification(data)
        case 1337: terminal.osciTerm2(data)
        default:
            oscHandlerFallback(code, data)
        }
    }

    func dispatchApc(command: UInt8, content: ArraySlice<UInt8>) {
        guard let terminal = terminal else {
            apcHandlerFallback(command, content)
            return
        }

        switch command {
        case 0x47: terminal.handleKittyGraphics(content)  // G
        #if canImport(CoreGraphics)
        case 0x32: terminal.handleGlyphProtocol(content) // 25a1
        #endif
        default:
            apcHandlerFallback(command, content)
        }
    }

    func dispatchDcs(collect: cstring, code: UInt8, pars: [Int]) -> DcsHandler? {
        guard let terminal = terminal else { return nil }

        // Match on collect + code
        if collect == [0x24] && code == 0x71 {  // "$q"
            return Terminal.DECRQSS(terminal: terminal)
        } else if collect == [0x2b] && code == 0x71 {  // "+q"
            return Terminal.XTGETTCAP(terminal: terminal)
        } else if collect.isEmpty && code == 0x71 {  // "q"
            return SixelDcsHandler(terminal: terminal)
        }
        return nil
    }

    var escHandlerFallback: EscHandlerFallback = { (collect: cstring, flag: UInt8) in
    }

    var dscHandlerFallback: DscHandlerFallback = { code, pars in }
    
    var executeHandlerFallback : ExecuteHandler = { () -> () in
    }
    
    var csiHandlerFallback : CsiHandlerFallback = { (pars: [Int], collect: cstring, code: UInt8) -> () in
        print ("Cannot handle ESC-\(code)")
    }
    
    var oscHandlerFallback: OscHandlerFallback = { code, data -> () in
        
    }
    var apcHandlerFallback: ApcHandlerFallback = { code, data -> () in
        
    }
    
    @inline(__always)
    private static func clearParameters(_ parameters: inout [Int], separators: inout [UInt8]) {
        // Reuse ordinary small CSI storage, but do not retain an allocation
        // grown by an unusually long command. Array COW preserves any handler
        // which kept the previous parameter array after dispatch.
        if parameters.capacity <= 128 {
            parameters.removeAll(keepingCapacity:true)
            parameters.append(0)
        } else { parameters = [0] }
        if separators.capacity <= 128 { separators.removeAll(keepingCapacity:true) }
        else { separators = [] }
    }

    @inline(__always)
    private static func decimalComponent(_ data: ArraySlice<UInt8>,from start: Int) -> (value: Int,end: Int)? {
        var index = start,value = 0,count = 0
        while index < data.endIndex,data[index] >= 48,data[index] <= 57 {
            guard count < 3 else { return nil }
            value = value*10+Int(data[index])-48;index += 1;count += 1
        }
        return count == 0 ? nil : (value,index)
    }

    // The caller already checked ESC. Complete row batches only need the
    // end of a reset and can skip the general parameter decoder.
    @inline(__always)
    static func sgrResetEnd(_ data: ArraySlice<UInt8>,from start: Int) -> Int? {
        let p = start+2
        guard p < data.endIndex,data[start+1] == 0x5b else { return nil }
        if data[p] == 0x6d { return p+1 }
        if data[p] == 0x30,p+1 < data.endIndex,data[p+1] == 0x6d { return p+2 }
        return nil
    }

    @inline(never)
    static func decodeFastCSI(_ data: ArraySlice<UInt8>,from start: Int) -> FastCSI? {
        let end = data.endIndex,p = start+2
        guard p < end,data[start+1] == 0x5b else { return nil }
        if let reset = sgrResetEnd(data,from:start) { return FastCSI(end:reset,kind:0,first:0,second:0,third:0) }
        let extended = p+4 < end && (data[p] == 0x33 || data[p] == 0x34) && data[p+1] == 0x38
            && data[p+2] == 0x3b && data[p+4] == 0x3b
        if !extended {
            guard let head = decimalComponent(data,from:p),head.end < end else { return nil }
            if data[head.end] == 0x3b {
                guard let column = decimalComponent(data,from:head.end+1),column.end < end,data[column.end] == 0x48 else { return nil }
                return FastCSI(end:column.end+1,kind:72,first:head.value,second:column.value,third:0)
            }
            guard data[head.end] == 0x6d else { return nil }
            let code = head.value
            guard (30...37).contains(code) || code == 39 || (40...47).contains(code) || code == 49 || (90...97).contains(code) || (100...107).contains(code) else { return nil }
            return FastCSI(end:head.end+1,kind:code,first:0,second:0,third:0)
        }
        if data[p+3] == 0x35 {
            guard let color = decimalComponent(data,from:p+5),color.end < end,data[color.end] == 0x6d else { return nil }
            return FastCSI(end:color.end+1,kind:data[p] == 0x33 ? 138:148,first:color.value,second:0,third:0)
        }
        guard data[p+3] == 0x32 else { return nil }
        guard let red = decimalComponent(data,from:p+5),red.end < end,data[red.end] == 0x3b,
              let green = decimalComponent(data,from:red.end+1),green.end < end,data[green.end] == 0x3b,
              let blue = decimalComponent(data,from:green.end+1),blue.end < end,data[blue.end] == 0x6d else { return nil }
        return FastCSI(end:blue.end+1,kind:data[p] == 0x33 ? 38 : 48,first:red.value,second:green.value,third:blue.value)
    }

    private static func materializeFastCSI(_ value: FastCSI,parameters: inout [Int],separators: inout [UInt8]) {
        clearParameters(&parameters,separators:&separators)
        if value.kind == 72 {
            parameters[0] = value.first;parameters.append(value.second)
        } else if value.kind == 138 || value.kind == 148 {
            parameters[0] = value.kind-100;parameters.append(5);parameters.append(value.first)
        } else if value.kind == 38 || value.kind == 48 {
            parameters[0] = value.kind
            parameters.append(2);parameters.append(value.first);parameters.append(value.second);parameters.append(value.third)
        } else { parameters[0] = value.kind
        }
    }

    func reset ()
    {
        currentState = initialState
        _osc = []
        _apc = []
        Self.clearParameters(&_pars,separators:&_paramSeparators)
        _collect = []
        activeDcsHandler = nil
        printStateReset()
    }

    var logFileCounter = 1
    func dump (_ data: ArraySlice<UInt8>)
    {
        let dir = "/tmp"
        let path = dir + "/log-\(logFileCounter)"
        do {
            let dataCopy = Data (data)
            try dataCopy.write(to: URL.init(fileURLWithPath: path))
            logFileCounter += 1
        } catch {
            // Ignore write error
            //print ("Got error while logging data dump to \(path)")
        }
    }
    
    @inline(__always)
    static func printableASCIIEnd(_ bytes: UnsafeBufferPointer<UInt8>,from start: Int) -> Int {
        var index = start
        // Subtracting space wraps control bytes above the printable range.
        // A lane maximum therefore validates sixteen independent bytes without
        // carrying between them. The established paths locate any boundary.
        while bytes.count-index >= 16 {
            let block = UnsafeRawPointer(bytes.baseAddress!.advanced(by:index)).loadUnaligned(as:SIMD16<UInt8>.self)
            guard (block &- SIMD16<UInt8>(repeating:32)).max() <= 94 else { break }
            index += 16
        }
        let high: UInt64 = 0x8080808080808080
        while bytes.count-index >= 8 {
            let raw = UnsafeRawPointer(bytes.baseAddress!.advanced(by:index)).loadUnaligned(as:UInt64.self)
            let word = UInt64(littleEndian:raw)
            // A carry can only originate at a non-ASCII byte, so all lanes
            // through the first invalid byte have exact high bits.
            let invalid = (word | ~(word &+ 0x6060606060606060) | (word &+ 0x0101010101010101)) & high
            if invalid != 0 { return index + invalid.trailingZeroBitCount / 8 }
            index += 8
        }
        while index < bytes.count,bytes[index] >= 32,bytes[index] < 127 { index += 1 }
        return index
    }

    func parse (data: ArraySlice<UInt8>)
    {
        // The ordinary parser has one associated terminal throughout a feed.
        // Load its unowned reference once rather than retaining/releasing it
        // for every control byte. Custom dispatch subclasses keep their path.
        // This is an owned local, never a borrow of mutable parser storage.
        let executeTarget = type(of:self) == EscapeSequenceParser.self ? terminal : nil
        let executeVersion = terminalAssociationVersion
        let printTarget = executeTarget.flatMap { printTerminalIdentity == ObjectIdentifier($0) ? $0 : nil }
        let printVersion = printHandlerVersion
        var code : UInt8 = 0
        var transition : UInt8 = 0
        var error = false
        var currentState = self.currentState
        var print = -1
        var dcs = -1
        var osc = self._osc
        var apc = self._apc
        // Keep fragmented input uniquely owned across feeds.
        self._osc = []
        self._apc = []
        var collect = self._collect
        var pars = self._pars
        var separators = self._paramSeparators
        var dcsHandler = activeDcsHandler
        // SGR changes attributes only. Reuse validated steady-state row
        // geometry across those commands; every other dispatch discards it.
        var asciiRowContext: Terminal.ASCIIRowContext?
        let fastCSIAllowed = printTarget?.allowsBatchedCSI ?? false
        var pendingCSI: FastCSI?
        let screenCoalescing = printTarget?.allowsScreenUpdateCoalescing ?? false
        var triedScreenUpdatePlan = false
        
        //dump (data)
            
        // process input string
        var i = data.startIndex
        // let len = data.count
        let end = data.endIndex
        while i < end {
            code = data[i]
            if screenCoalescing,!triedScreenUpdatePlan,currentState == .ground,print < 0,
               code == 0x1b,i+5 < end,data[i+1] == 0x5b,data[i+2] == 0x3f,
               data[i+3] == 0x32,data[i+4] == 0x35,data[i+5] == 0x6c,
               let target = printTarget,printHandlerVersion == printVersion,terminalAssociationVersion == executeVersion {
                triedScreenUpdatePlan = true
                let next = target.consumeScreenUpdatePrefix(data,from:i)
                if next > i { asciiRowContext = nil;i = next;continue }
            }
            // 1f..80 are printable ascii characters
            // c2..f3 are valid utf8 beginning of sequence elements, and most importantly,
            // does not cover 0x90 which is the DCS initiator in 8 bit mode.
            
            // The nice code is commented out, because this ends up consuming valid utf8 code when
            // we are in the middle of things (force a small reading buffer to see more easily)
            if currentState == .ground, print < 0, code >= 0x20, code < 0x7f,
               asciiPrintHandler != nil {
                let start = i
                i = data.withUnsafeBufferPointer { bytes in
                    data.startIndex + Self.printableASCIIEnd(bytes,from:i-data.startIndex)
                }
                if let printTarget,printHandlerVersion == printVersion {
                    if terminalAssociationVersion == executeVersion,i < end,!printTarget.printingHyperlink {
                        if fastCSIAllowed,data[i] == 13,i+1 < end,data[i+1] == 10 {
                            if asciiRowContext == nil { asciiRowContext = printTarget.asciiRowContext() }
                            if let context = asciiRowContext {
                                let next = printTarget.consumeASCIIRows(data,from:start,firstEnd:i,context:context)
                                if next > start { i = next;continue }
                            }
                        } else if data[i] >= 0x80 {
                            asciiRowContext = nil
                            let next = printTarget.consumeOrdinaryRows(data,from:start)
                            if next > start { i = next;continue }
                            let prefixEnd = printTarget.consumeOrdinaryPrefix(data,from:start,asciiEnd:i)
                            if prefixEnd > start { i = prefixEnd;continue }
                        } else if data[i] == 0x1b,i+2 < end,data[i+1] == 0x5b {
                            // Start only on a two- or three-digit SGR. Cursor
                            // movement and erase commands keep their existing paths.
                            if i+5 < end, data[i+4] == 0x6d || data[i+5] == 0x6d,
                               let batch = printTarget.consumeColoredSpans(data, from:start, firstEnd:i) {
                                asciiRowContext = nil
                                pendingCSI = batch.lastCSI
                                _paramSeparators = []; collect = []; osc = []; apc = []; dcs = -1
                                resetPrintState(on:printTarget,version:printVersion)
                                i = batch.end
                                continue
                            }
                            let eraseEnd: Int
                            if data[i+2] == 0x4b { eraseEnd = i+3 }
                            else if data[i+2] == 0x30,i+3 < end,data[i+3] == 0x4b { eraseEnd = i+4 }
                            else { eraseEnd = i }
                            if eraseEnd > i,printTarget.handleASCIIAndEraseTail(data[start..<i]) {
                                // The same two row operations share one lookup
                                // and damage mark. Preserve the final CSI state.
                                asciiRowContext = nil
                                pendingCSI = nil
                                Self.clearParameters(&pars,separators:&separators)
                                _paramSeparators = separators;collect = [];osc = [];apc = [];dcs = -1
                                resetPrintState(on:printTarget,version:printVersion)
                                i = eraseEnd;continue
                            }
                        }
                    }
                    asciiRowContext = nil
                    printTarget.handleASCII(data[start..<i])
                } else { asciiPrintHandler!(data[start..<i]) }
                continue
            }
            if currentState == .ground && code > 0x1f  {
                asciiRowContext = nil
                if print < 0,code >= 0xc2,code <= 0xf4,let printTarget,!printTarget.printingHyperlink,
                   printHandlerVersion == printVersion,terminalAssociationVersion == executeVersion {
                    let next = printTarget.consumeOrdinaryRows(data,from:i)
                    if next > i { i = next;continue }
                }
                print = (~print != 0) ? print : i
                repeat {
                    i += 1
                } while i < end && data[i] > 0x1f
                continue;
            }
            
            // shortcut for CSI params
            if currentState == .csiParam && (code >= 0x30 && code <= 0x39) {
                // Accumulate a decimal run in a register. Mutating Array for
                // every digit repeats its copy-on-write uniqueness check.
                let parameterIndex = pars.count-1
                var value = pars[parameterIndex]
                repeat {
                    let next = value * 10 + Int(data[i]) - 48
                    value = next > ((Int.max/10)-10) ? 0 : next
                    i += 1
                } while i < end && data[i] >= 0x30 && data[i] <= 0x39
                pars[parameterIndex] = value
                if i < end,data[i] == 0x3b,separators.isEmpty {
                    // Copy a bounded group of semicolon parameters into Array
                    // once. Colons and fragmented input retain the ordinary
                    // separator/parameter path, including empty parameters.
                    withUnsafeTemporaryAllocation(of:Int.self,capacity:32) { values in
                        var count = 0
                        while i < end,data[i] == 0x3b,count < values.count {
                            i += 1
                            var parameter = 0
                            while i < end,data[i] >= 0x30,data[i] <= 0x39 {
                                let next = parameter*10 + Int(data[i])-48
                                parameter = next > ((Int.max/10)-10) ? 0 : next
                                i += 1
                            }
                            values.initializeElement(at:count,to:parameter)
                            count += 1
                        }
                        pars.append(contentsOf:UnsafeBufferPointer(start:values.baseAddress,count:count))
                    }
                }
                continue
            }
            
            // A complete EL has no intermediate callback with the standard
            // sinks. Keep the normal erase implementation and final parameter.
            if code == 0x1b, currentState == .ground, print < 0,
               i+3 < end, data[i+1] == 0x5b, data[i+3] == 0x4b,
               (0x30...0x32).contains(data[i+2]),
               let target = printTarget, printHandlerVersion == printVersion,
               terminalAssociationVersion == executeVersion {
                asciiRowContext = nil
                pendingCSI = nil
                Self.clearParameters(&pars,separators:&separators)
                pars[0] = Int(data[i+2]-0x30)
                _paramSeparators = []; collect = []; osc = []; apc = []; dcs = -1
                resetPrintState(on:printTarget,version:printVersion)
                target.cmdEraseInLine(pars,collect)
                i += 4
                continue
            }
            if code == 0x1b,fastCSIAllowed,currentState == .ground,print < 0,i+2 < end,data[i+1] == 0x5b,
               (data[i+2] == 0x6d || (data[i+2] >= 0x30 && data[i+2] <= 0x39)),
               let target = printTarget,printHandlerVersion == printVersion,terminalAssociationVersion == executeVersion,
               !target.printingHyperlink,let sgr = Self.decodeFastCSI(data,from:i) {
                if sgr.kind != 72,data.endIndex-i >= 512 {
                    let next = target.consumeColoredASCIIRows(data,from:i,firstCSI:sgr)
                    if next > i {
                        asciiRowContext = nil;pendingCSI = FastCSI(end:next,kind:0,first:0,second:0,third:0)
                        _paramSeparators = [];osc = [];apc = [];collect = [];dcs = -1
                        resetPrintState(on:printTarget,version:printVersion)
                        i = next;continue
                    }
                }
                if sgr.kind == 72,sgr.end < end,data[sgr.end] == 0x1b,
                   let batch = target.consumeColoredPositionedPrefixes(data,from:sgr.end,row:sgr.first,column:sgr.second,lastCSI:sgr) {
                    asciiRowContext = nil;pendingCSI = batch.lastCSI
                    _paramSeparators = [];osc = [];apc = [];collect = [];dcs = -1
                    resetPrintState(on:printTarget,version:printVersion)
                    i = batch.end;continue
                }
                if sgr.kind == 72,sgr.end < end,data[sgr.end] >= 32,data[sgr.end] < 127 {
                    if let written = target.consumePositionedASCII(data,from:sgr.end,row:sgr.first,column:sgr.second) {
                        asciiRowContext = nil
                        // Keep CUP's parameters unless EL0 follows the text.
                        // Materialize the final command before a generic action
                        // or at feed completion.
                        pendingCSI = written.erasedTail ? FastCSI(end:written.end,kind:0,first:0,second:0,third:0) : sgr
                        _paramSeparators = [];osc = [];apc = [];collect = [];dcs = -1
                        resetPrintState(on:printTarget,version:printVersion)
                        i = written.end;continue
                    }
                }
                if sgr.kind == 72,sgr.end < end,data[sgr.end] >= 0xc2,data[sgr.end] <= 0xf4,
                   let batch = target.consumePositionedOrdinaryRuns(data,firstCSI:sgr) {
                    asciiRowContext = nil;pendingCSI = batch.lastCSI
                    _paramSeparators = [];osc = [];apc = [];collect = [];dcs = -1
                    resetPrintState(on:printTarget,version:printVersion)
                    i = batch.end;continue
                }
                if sgr.kind == 72,sgr.end < end,data[sgr.end] >= 32,data[sgr.end] < 127,
                   max(1,sgr.second) == 1,
                   let row = target.consumeCompletePositionedRow(data,firstCSI:sgr) {
                    asciiRowContext = nil;pendingCSI = row.lastCSI
                    _paramSeparators = [];osc = [];apc = [];collect = [];dcs = -1
                    resetPrintState(on:printTarget,version:printVersion)
                    i = row.end;continue
                }
                if target.applyBatchedCSI(kind:sgr.kind,first:sgr.first,second:sgr.second,third:sgr.third) {
                    // No callback observes intermediate parameter storage during
                    // coalesced ordinary output. Materialize it before any other
                    // parser action or at the end of this feed.
                    pendingCSI = sgr;_paramSeparators = []
                    if sgr.kind == 72 { asciiRowContext = nil }
                    osc = [];apc = [];collect = [];dcs = -1
                    resetPrintState(on:printTarget,version:printVersion)
                    i = sgr.end;continue
                }
            }

            // Normal transition and action loop
            if let sgr = pendingCSI {
                Self.materializeFastCSI(sgr,parameters:&pars,separators:&separators);pendingCSI = nil
            }
            transition = table [(Int(currentState.rawValue) << 8) | Int (UInt8 ((code < 0xa0 ? code : EscapeSequenceParser.NonAsciiPrintable)))]
            let action = ParserAction (rawValue: transition >> 4)!
            switch action {
            case .print:
                asciiRowContext = nil
                print = (~print != 0) ? print : i
            case .execute:
                asciiRowContext = nil
                if currentState == .dcsPassthrough && (code == 0x18 || code == 0x1a) {
                    // Cancellation discards the handler without completing it.
                    // A later DCS terminator must not finalize this old payload.
                    dcsHandler = nil
                    dcs = -1
                }
                if ~print != 0 {
                    printHandler (data [print..<i])
                    print = -1
                }
                switch executeTarget {
                case .some(let target) where terminalAssociationVersion == executeVersion:
                    execute(code:code,on:target)
                default:
                    dispatchExecute(code:code)
                }
            case .ignore:
                asciiRowContext = nil
                // handle leftover print or dcs chars
                if ~print != 0 {
                    printHandler (data [print..<i])
                    print = -1
                } else if ~dcs != 0 {
                    dcsHandler?.put (data: data [dcs..<i])
                    dcs = -1
                }
            case .error:
                asciiRowContext = nil
                // chars higher than 0x9f are handled by this action
                // to keep the transition table small
                if code > 0x9f {
                    switch (currentState) {
                    case .ground:
                        print = (~print != 0) ? print : i;
                    case .csiIgnore:
                        transition |= ParserState.csiIgnore.rawValue;
                    case .dcsIgnore:
                        transition |= ParserState.dcsIgnore.rawValue;
                    case .dcsPassthrough:
                        dcs = (~dcs != 0) ? dcs : i;
                        transition |= ParserState.dcsPassthrough.rawValue;
                        break;
                    default:
                        error = true;
                        break;
                    }
                } else {
                    error = true;
                }
                // if we end up here a real error happened
                if error {
                    let state = ParsingState ()
                    state.position = i
                    state.code = code
                    state.currentState = currentState
                    state.print = print
                    state.dcs = dcs
                    state.osc = osc
                    state.apc = apc
                    state.collect = collect
                    let inject = errorHandler (state)
                    if inject.abort {
                        return;
                    }
                    error = false;
                }
            case .csiDispatch:
                if code != UInt8(ascii:"m") { asciiRowContext = nil }
                _paramSeparators = separators
                switch executeTarget {
                case .some(let target) where terminalAssociationVersion == executeVersion:
                    dispatchCsi(code:code,pars:pars,collect:collect,on:target)
                default:
                    dispatchCsi(code:code,pars:pars,collect:collect)
                }
            case .param:
                if code == 0x3b || code == 0x3a {
                    if code == 0x3a || !separators.isEmpty {
                        if separators.isEmpty {
                            // Before the first colon, every separator was ';'.
                            separators = Array(repeating:0x3b,count:pars.count-1)
                        }
                        separators.append(code)
                    }
                    pars.append (0)
                } else {
                    let newV = pars [pars.count - 1] * 10 + Int(code) - 48
                    
                    // Prevent attempts at overflowing - crash
                    let willOverflow =  newV > ((Int.max/10)-10)
                    pars [pars.count - 1] = willOverflow ? 0 : newV
                }
            case .escDispatch:
                asciiRowContext = nil
                dispatchEsc(collect: collect, code: code)
            case .collect:
                collect.append (code)
            case .clear:
                if ~print != 0 {
                    printHandler (data [print..<i])
                    print = -1
                }
                osc = []
                apc = []
                Self.clearParameters(&pars,separators:&separators)
                collect = []
                dcs = -1
                resetPrintState(on:printTarget,version:printVersion)
            case .dcsHook:
                asciiRowContext = nil
                if let handler = dispatchDcs(collect: collect, code: code, pars: pars) {
                    dcsHandler = handler
                    handler.hook(collect: collect, parameters: pars, flag: code)
                }
            case .dcsPut:
                dcs = (~dcs != 0) ? dcs : i
            case .dcsUnhook:
                if let d = dcsHandler {
                    if ~dcs != 0 {
                        d.put (data: data[dcs..<i])
                    }
                    // Earlier chunks have already been put. ST must still
                    // complete the handler when this chunk contains no payload.
                    d.unhook ()
                    dcsHandler = nil
                }
                if code == 0x1b {
                    transition |= ParserState.escape.rawValue
                }
                osc = []
                apc = []
                Self.clearParameters(&pars,separators:&separators)
                collect = []
                dcs = -1
                resetPrintState(on:printTarget,version:printVersion)
            case .oscStart:
                stringDiscarded = false
                asciiRowContext = nil
                if ~print != 0 {
                    printHandler (data[print..<i])
                    print = -1
                }
                let nextState = ParserState (rawValue: transition & 15)!
                if nextState == .apcString {
                    apc = []
                } else {
                    osc = []
                    oscLimit = Int.max
                    activePayloadLimit = Int.max
                }
            case .oscPut:
                var j = i
                while j < end {
                    let c = data[j]
                    if c == ControlCodes.BEL || c == ControlCodes.CAN || c == ControlCodes.SUB || c == ControlCodes.ESC {
                        break
                    } else if c >= 0x20 && !stringDiscarded {
                        if currentState == .apcString ? apc.count >= maximumApcBytes : osc.count >= maximumOscBytes {
                            stringDiscarded = true
                            apc = []
                            osc = []
                        } else if currentState == .apcString {
                            // Bound Glyph Protocol control strings before an
                            // unterminated or oversized request can grow storage.
                            // Keep a large enough prefix to return the size error.
                            if apc.count < 65536 || !apc.starts(with:[0x32,0x35,0x61,0x31,0x3b]) { apc.append(c) }
                        } else {
                            // Retain one excess byte so the handler rejects the
                            // entire packet even when ST arrives in a later feed.
                            if osc.count < oscLimit {
                                if osc.count == 32 && !osc.contains(59) {
                                    // Discard an overlong selector through the terminator.
                                    oscLimit = 0
                                    osc = []
                                } else if c == 59 && osc.count < 32 && !osc.contains(59) {
                                    let selector = Self.parseInt(osc[...])
                                    switch selector {
                                    case 8: oscLimit = osc.count + 2 + Terminal.maximumHyperlinkBytes
                                    case 72, 5522: oscLimit = osc.count + 2 + 16384
                                    case 7501: oscLimit = osc.count + 2 + 4096
                                    default: break
                                    }
                                    if let limit = oscPayloadLimits[selector] {
                                        let prefix = osc.count + 2
                                        activePayloadLimit = min(limit.bytes, oscLimit - prefix)
                                        oscLimit = prefix + activePayloadLimit
                                    }
                                }
                                if oscLimit != 0 { osc.append(c) }
                            }
                        }
                    }
                    j += 1
                }
                i = j - 1
            case .oscEnd:
                if currentState == .apcString {
                    if apc.count != 0 && code != ControlCodes.CAN && code != ControlCodes.SUB {
                        let command = apc[apc.startIndex]
                        let content = apc.count > 1 ? apc[(apc.startIndex+1)...] : ArraySlice<UInt8>()
                        dispatchApc(command: command, content: content)
                    }
                } else {
                    if osc.count != 0 && code != ControlCodes.CAN && code != ControlCodes.SUB {
                        var oscCode: Int
                        var content: ArraySlice<UInt8>
                        let semiColonAscii = 59 // ';'

                        if let idx = osc.firstIndex(of: UInt8(semiColonAscii)) {
                            oscCode = EscapeSequenceParser.parseInt(osc[0..<idx])
                            content = osc[(idx+1)...]
                        } else {
                            oscCode = EscapeSequenceParser.parseInt(osc[0...])
                            content = []
                        }
                        // A handler can be replaced between feeds. Never present
                        // an already truncated prefix as a complete message.
                        let limit = oscPayloadLimits[oscCode]
                        if content.count > min(activePayloadLimit, limit?.bytes ?? Int.max) {
                            limit?.reject()
                        } else {
                            dispatchOsc(code: oscCode, data: content)
                        }
                    }
                }
                if code == 0x1b {
                    transition |= ParserState.escape.rawValue
                }
                osc = []
                apc = []
                Self.clearParameters(&pars,separators:&separators)
                collect = []
                dcs = -1
                resetPrintState(on:printTarget,version:printVersion)
            }
            currentState = ParserState (rawValue: transition & 15)!
            i += 1
        }
        if let sgr = pendingCSI { Self.materializeFastCSI(sgr,parameters:&pars,separators:&separators) }
        // push leftover pushable buffers to terminal
        if currentState == .ground && (~print != 0) {
            printHandler (data [print..<end])
        } else if currentState == .dcsPassthrough && (~dcs != 0) && dcsHandler != nil {
            dcsHandler!.put (data: data [dcs..<end])
        }
        // save non pushable buffers
        _osc = osc
        _apc = apc
        _collect = collect
        _pars = pars
        _paramSeparators = separators
        
        // save active dcs handler reference
        activeDcsHandler = dcsHandler
        
        // save state
        
        self.currentState = currentState
        
    }
    
    static func parseInt (_ str: ArraySlice<UInt8>) -> Int
    {
        var result = 0
        for x in str {
            if x < 48 || x > 57 {
                return result
            }
            
            let newV = result * 10 + Int ((x - 48))
            let willOverflow =  newV > ((Int.max/10)-10)
            if willOverflow {
                return 0
            }
            result = newV
        }
        return result
    }
}
