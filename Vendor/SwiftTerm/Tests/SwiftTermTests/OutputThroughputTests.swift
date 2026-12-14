import Foundation
#if os(macOS)
import AppKit
#endif
import Testing
@testable import SwiftTerm

/// Short opt-in Release benchmark. No PTY, GUI, or persistent configuration.
@Suite(.serialized)
struct OutputThroughputTests {
    @Test func synchronizedProgress() {
        guard ProcessInfo.processInfo.environment["MOTH_CORE_BENCH"] == "1" else { return }
        for history in [0, 10000, 100000] {
            let (terminal, delegate) = TerminalTestHarness.makeTerminal(cols:120, rows:40, scrollback:history)
            withExtendedLifetime(delegate) {
                terminal.feed(text:String(repeating:"build output\r\n", count:history+50))
                let frame = Array("\u{1b}[?2026h\r\u{1b}[2Kbuilding...\u{1b}[?2026l".utf8)
                terminal.feed(buffer:frame[...])
                let repeats = 200
                let start = ProcessInfo.processInfo.systemUptime
                for _ in 0..<repeats { terminal.feed(buffer:frame[...]) }
                let elapsed = ProcessInfo.processInfo.systemUptime-start
                print("SYNC_BENCH history=\(history) \(elapsed*1000/Double(repeats)) ms/frame")
                #expect(terminal.buffer.x == 11)
            }
        }
    }

    @Test func outputThroughput() {
        guard ProcessInfo.processInfo.environment["MOTH_CORE_BENCH"] == "1" else { return }
        let workloads = [
            ("plain", String(repeating:"abcdefgh ijklmnop qrstuvwx yz012345 6789ABCD EFGHIJKL MNOPQRST UVWXYZ12\r\n",count:4096)),
            ("ansi", (0..<4096).map { "\u{1b}[38;2;\($0%256);49;174mabcdefgh ijklmnop qrstuvwx yz012345 6789ABCD EFGHIJKL MNOPQRST UVWXYZ12\u{1b}[0m\r\n" }.joined()),
            ("unicode", String(repeating:"\u{1b}[32m日本語 🦋 café e\u{301} 👩‍💻 terminal\u{1b}[0m\r\n",count:4096)),
            ("cells", String(repeating:"\u{1b}[31ma\u{1b}[32mb\u{1b}[33mc\u{1b}[0md",count:65536)),
            ("cursor", String(repeating:"\u{1b}[12;20H\u{1b}[2Kupdated text\u{1b}[4;6Hnext",count:8192))
        ]
        for (name,text) in workloads {
            let bytes = Array(text.utf8)
            let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:120,rows:40,scrollback:10000)
            withExtendedLifetime(delegate) {
                terminal.feed(buffer:bytes[...])
                let start = ProcessInfo.processInfo.systemUptime
                let repeats = 12
                for _ in 0..<repeats {
                    var offset = 0
                    while offset < bytes.count {
                        let end = min(bytes.count,offset+65536)
                        terminal.feed(buffer:bytes[offset..<end]);offset = end
                    }
                }
                let elapsed = ProcessInfo.processInfo.systemUptime-start
                print("CORE_BENCH \(name) \(Double(bytes.count*repeats)/1048576/elapsed) MiB/s \(elapsed) seconds")
                #expect(terminal.buffer.lines.count >= terminal.rows)
            }
        }
    }
}

#if os(macOS)
/// Isolates AppKit feed/callback overhead without a window or transport.
@MainActor
@Suite(.serialized)
struct ViewOutputThroughputTests {
    @Test func viewOutputThroughput() {
        guard ProcessInfo.processInfo.environment["MOTH_VIEW_BENCH"] == "1" else { return }
        let workloads = [
            ("plain",Array(String(repeating:"abcdefgh ijklmnop qrstuvwx yz012345 6789ABCD EFGHIJKL MNOPQRST UVWXYZ12\r\n",count:32768).utf8)),
            ("ansi",Array(String(repeating:"\u{1b}[38;2;17;91;163mabcdefgh ijklmnop qrstuvwx yz012345 6789ABCD EFGHIJKL MNOPQRST UVWXYZ12\u{1b}[0m\r\n",count:32768).utf8))
        ]
        for round in 1...3 {
            for (name,bytes) in workloads {
                for coalescing in (round%2 == 1 ? [false,true]:[true,false]) {
                    let view = TerminalView(frame:CGRect(x:0,y:0,width:800,height:480))
                    view.notifyScrollChanges = false;view.coalesceOutputCallbacks = coalescing
                    let model = view.getTerminal()
                    model.resize(cols:100,rows:30);model.buffer.changeHistorySize(10000)
                    model.setAlternateScreenScrollback(true)
                    view.feed(text:"\u{1b}[?1049h")
                    view.feed(byteArray:bytes.prefix(65536))
                    let start = ProcessInfo.processInfo.systemUptime
                    for _ in 0..<4 {
                        for offset in stride(from:0,to:bytes.count,by:65536) {
                            view.feed(byteArray:bytes[offset..<min(offset+65536,bytes.count)])
                        }
                    }
                    let elapsed = ProcessInfo.processInfo.systemUptime-start
                    print("VIEW_BENCH round=\(round) workload=\(name) coalescing=\(coalescing) mibPerSecond=\(Double(bytes.count*4)/1048576/elapsed)")
                    #expect(model.buffer.x == 0)
                }
            }
        }
    }
}
#endif
