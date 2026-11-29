#if os(macOS)
import Foundation
import Dispatch
import Darwin
import Testing
@testable import SwiftTerm

private final class PTYCollector: LocalProcessDelegate {
    let condition = NSCondition()
    var bytes: [UInt8] = []
    var retainedSlices: [ArraySlice<UInt8>] = []
    var exitCode: Int32?
    var bytesAtExit: [UInt8]?
    var exitNotifications = 0
    func dataReceived(slice: ArraySlice<UInt8>) {
        condition.lock(); retainedSlices.append(slice); bytes.append(contentsOf:slice); condition.broadcast(); condition.unlock()
    }
    func processTerminated(_ source: LocalProcess,exitCode: Int32?) {
        condition.lock(); self.exitCode = exitCode; bytesAtExit = bytes; exitNotifications += 1; condition.broadcast(); condition.unlock()
    }
    func getWindowSize() -> winsize { winsize(ws_row:30,ws_col:100,ws_xpixel:0,ws_ypixel:0) }
    func wait(seconds: Double = 10,for predicate: () -> Bool) -> Bool {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(seconds)
        while !predicate() { if !condition.wait(until:deadline) { return predicate() } }
        return true
    }
}

@Suite(.serialized)
struct LocalProcessIOTests {
    @Test func failedExecExitsWithoutReturningIntoTheHost() throws {
        for _ in 0..<20 {
            let collector = PTYCollector(),queue = DispatchQueue(label:"test.pty.failed-exec")
            let process = LocalProcess(delegate:collector,dispatchQueue:queue)
            defer { process.terminate() }
            process.startProcess(executable:"/moth-missing-executable-"+UUID().uuidString)
            let delivered = collector.wait(seconds:2) { collector.exitNotifications > 0 }
            try #require(delivered)
            collector.condition.lock();defer { collector.condition.unlock() }
            #expect(collector.exitCode == 127 && collector.exitNotifications == 1)
            #expect(collector.bytes.isEmpty)
        }
    }

    @Test func launchPreservesArgumentEnvironmentAndWorkingDirectory() throws {
        let directory = URL(fileURLWithPath:"/private/tmp/moth-pty-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:directory) }
        let collector = PTYCollector(),queue = DispatchQueue(label:"test.pty.arguments")
        let process = LocalProcess(delegate:collector,dispatchQueue:queue)
        defer { process.terminate() }
        let argument = "quotes ' ; $dollar 🦋",value = "literal environment value"
        process.startProcess(executable:"/bin/sh",args:["-c","printf '%s|%s|%s' \"$1\" \"$MOTH_PTY_FIXTURE\" \"$PWD\"","fixture",argument],
                             environment:["MOTH_PTY_FIXTURE="+value],currentDirectory:directory.path)
        #expect(collector.wait { collector.exitCode != nil })
        collector.condition.lock();defer { collector.condition.unlock() }
        #expect(collector.exitCode == 0 && collector.exitNotifications == 1)
        #expect(String(decoding:collector.bytes,as:UTF8.self) == argument+"|"+value+"|"+directory.path)
    }

    @Test func continuousPTYReadDeliversSmallBurstsAndDrainsExitInOrder() {
        let collector = PTYCollector(),queue = DispatchQueue(label:"test.pty.delivery")
        let process = LocalProcess(delegate:collector,dispatchQueue:queue)
        defer { process.terminate() }
        let script = "stty -echo; printf READY; read answer; /usr/bin/awk 'BEGIN { for(i=0;i<20000;i++) printf \"%08d abcdefg\\n\", i }'; printf FINAL; exit 7"
        process.startProcess(executable:"/bin/sh",args:["-c",script])
        // Five bytes must be delivered immediately, not held until the read's
        // high-water mark is full. Also verifies shell input still works.
        #expect(collector.wait { collector.bytes == Array("READY".utf8) })
        #expect(fcntl(process.childfd,F_GETFD) & FD_CLOEXEC != 0)
        process.send(data:Array("go\n".utf8)[...])
        let expected = Array(("READY"+(0..<20000).map { String(format:"%08d abcdefg\r\n",$0) }.joined()+"FINAL").utf8)
        #expect(expected.count > process.readSize*2)
        #expect(collector.wait { collector.bytes.count >= expected.count && collector.exitCode != nil })
        collector.condition.lock()
        #expect(collector.bytes == expected)
        #expect(collector.retainedSlices.allSatisfy { !$0.isEmpty && $0.count <= process.readSize })
        #expect(collector.retainedSlices.flatMap { Array($0) } == expected)
        #expect(collector.exitCode == 7)
        #expect(collector.bytesAtExit == expected)
        #expect(collector.exitNotifications == 1)
        collector.condition.unlock()
    }

    @Test func smallInteractiveBurstsNeverWaitForBatchCapacity() {
        let collector = PTYCollector(),queue = DispatchQueue(label:"test.pty.interactive")
        let process = LocalProcess(delegate:collector,dispatchQueue:queue)
        defer { process.terminate() }
        let script = "stty -echo; i=0; while [ \"$i\" -lt 12 ]; do printf 'P%02d:' \"$i\"; IFS= read -r answer || exit 4; printf '<%s>' \"$answer\"; i=$((i+1)); done; printf DONE; exit 0"
        process.startProcess(executable:"/bin/sh",args:["-c",script])
        var expected = ""
        for i in 0..<12 {
            expected += String(format:"P%02d:",i)
            #expect(collector.wait(seconds:2) { collector.bytes == Array(expected.utf8) })
            let reply = "reply\(i)"
            process.send(data:Array((reply+"\n").utf8)[...])
            expected += "<\(reply)>"
        }
        expected += "DONE"
        #expect(collector.wait { collector.exitCode != nil })
        collector.condition.lock()
        #expect(collector.bytesAtExit == Array(expected.utf8))
        #expect(collector.retainedSlices.flatMap { Array($0) } == Array(expected.utf8))
        #expect(collector.exitNotifications == 1)
        collector.condition.unlock()
    }

    @Test func cancellingSaturatedPTYStopsDeliveryAfterExit() {
        let collector = PTYCollector(),queue = DispatchQueue(label:"test.pty.saturated-cancel")
        let process = LocalProcess(delegate:collector,dispatchQueue:queue)
        defer { process.terminate() }
        var signals = sigset_t(), previousMask = sigset_t()
        sigemptyset(&signals); sigaddset(&signals,SIGTERM)
        pthread_sigmask(SIG_UNBLOCK,&signals,&previousMask)
        process.startProcess(executable:"/bin/sh",args:["-c","stty -echo; printf READY; exec /usr/bin/yes GATHER_BURST"])
        pthread_sigmask(SIG_SETMASK,&previousMask,nil)
        #expect(collector.wait(seconds:3) { collector.bytes.count > process.readSize })
        queue.sync { process.terminate() }
        #expect(collector.wait(seconds:3) { collector.exitNotifications > 0 })
        collector.condition.lock()
        let atExit = collector.bytesAtExit ?? []
        #expect(Array(atExit.prefix(5)) == Array("READY".utf8))
        let pattern = Array("GATHER_BURST\r\n".utf8)
        #expect(atExit.dropFirst(5).enumerated().allSatisfy { index,byte in byte == pattern[index % pattern.count] })
        #expect(collector.retainedSlices.flatMap { Array($0) } == atExit)
        #expect(collector.retainedSlices.allSatisfy { $0.count <= process.readSize })
        #expect(collector.exitNotifications == 1)
        collector.condition.unlock()
        Thread.sleep(forTimeInterval:0.05)
        collector.condition.lock(); #expect(collector.bytes == atExit); collector.condition.unlock()
    }

    @Test func immediateExitNeverOvertakesFinalPTYBytes() {
        for iteration in 0..<12 {
            let collector = PTYCollector(),queue = DispatchQueue(label:"test.pty.immediate.\(iteration)")
            let process = LocalProcess(delegate:collector,dispatchQueue:queue)
            let expected = Array("FINAL_\(iteration)".utf8)
            process.startProcess(executable:"/bin/sh",args:["-c","printf FINAL_\(iteration); exit 9"])
            #expect(collector.wait { collector.exitCode != nil })
            collector.condition.lock()
            #expect(collector.bytesAtExit == expected)
            #expect(collector.exitCode == 9)
            #expect(collector.exitNotifications == 1)
            collector.condition.unlock()
            process.terminate()
        }
    }

    @Test func explicitTerminationCancelsContinuousReadAndReportsExit() {
        let collector = PTYCollector(),queue = DispatchQueue(label:"test.pty.cancel")
        let process = LocalProcess(delegate:collector,dispatchQueue:queue)
        defer { process.terminate() }
        // Swift Testing runs this on a worker whose signal mask can block
        // SIGTERM. Unlike the app's main-thread launch, fork/exec would carry
        // that mask into sleep and make the cancellation fixture unkillable.
        var signals = sigset_t(), previousMask = sigset_t()
        sigemptyset(&signals); sigaddset(&signals,SIGTERM)
        pthread_sigmask(SIG_UNBLOCK,&signals,&previousMask)
        process.startProcess(executable:"/bin/sh",args:["-c","printf READY; exec /bin/sleep 30"])
        pthread_sigmask(SIG_SETMASK,&previousMask,nil)
        #expect(collector.wait { collector.bytes == Array("READY".utf8) })
        queue.sync { process.terminate() }
        #expect(collector.wait(seconds:3) { collector.exitNotifications > 0 })
        collector.condition.lock()
        #expect(collector.bytesAtExit == Array("READY".utf8))
        #expect(collector.exitNotifications == 1)
        collector.condition.unlock()
    }


    @Test func directChildExitDoesNotWaitForDescendantsPTYHandle() {
        let collector = PTYCollector(),queue = DispatchQueue(label:"test.pty.descendant")
        let process = LocalProcess(delegate:collector,dispatchQueue:queue)
        defer { process.terminate() }
        // The background child deliberately retains stdout/stderr on the PTY
        // after its parent exits. Its PID is captured for guaranteed cleanup.
        let script = "(trap '' HUP; exec /bin/sleep 30) & child=$!; printf 'BG:%s\\n' \"$child\"; printf FINAL; exit 11"
        process.startProcess(executable:"/bin/sh",args:["-c",script])
        let slavePath = ptsname(process.childfd).map { String(cString:$0) }
        #expect(collector.wait(seconds:3) { collector.exitNotifications > 0 })
        collector.condition.lock()
        let bytes = collector.bytesAtExit ?? collector.bytes
        let text = String(decoding:bytes,as:UTF8.self)
        #expect(text.hasSuffix("FINAL"))
        #expect(collector.exitCode == 11)
        #expect(collector.exitNotifications == 1)
        collector.condition.unlock()
        // A writer which keeps the slave open must not inject more bytes after
        // the direct-child callback has finalized the terminal's transcoder.
        if let slavePath {
            let writer = open(slavePath,O_WRONLY | O_NOCTTY | O_NONBLOCK)
            if writer >= 0 {
                _ = "LATE".withCString { write(writer,$0,4) }
                close(writer)
                Thread.sleep(forTimeInterval:0.05)
                collector.condition.lock()
                #expect(collector.bytes == bytes)
                collector.condition.unlock()
            }
        }
        if let first = text.split(separator:"\n").first,let pid = Int32(first.replacingOccurrences(of:"BG:",with:"").trimmingCharacters(in:.whitespacesAndNewlines)) {
            kill(pid,SIGKILL)
        }
    }

}
#endif
