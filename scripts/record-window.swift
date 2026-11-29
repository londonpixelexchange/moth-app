// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import AppKit
import ScreenCaptureKit
import AVFoundation

@available(macOS 15.0, *)
final class RecordingDelegate: NSObject, SCRecordingOutputDelegate {
    let started: URL
    private let lock = NSLock()
    private var complete = false
    private var failure: Error?
    init(started: URL) { self.started = started }
    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        FileManager.default.createFile(atPath:started.path,contents:Data())
    }
    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        lock.lock(); complete = true; lock.unlock()
    }
    func recordingOutput(_ recordingOutput: SCRecordingOutput,didFailWithError error: Error) {
        lock.lock(); failure = error; complete = true; lock.unlock()
    }
    func state() -> (Bool,Error?) { lock.lock(); defer { lock.unlock() }; return (complete,failure) }
}

@main struct WindowRecorder {
    @MainActor static func main() async {
        NSApplication.shared.setActivationPolicy(.prohibited)
        do {
            guard #available(macOS 15.0, *) else { throw error("Native movie recording requires macOS 15 or later.") }
            let args = CommandLine.arguments
            guard args.count == 5,let id = UInt32(args[1]),let seconds = Double(args[3]),(1...30).contains(seconds) else { throw error("Use record-window WINDOW_ID OUTPUT SECONDS STARTED_FILE") }
            let content = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
            guard let window = content.windows.first(where: { $0.windowID == id }) else { throw error("The requested capture window is unavailable.") }
            guard let display = content.displays.max(by: { $0.frame.intersection(window.frame).area < $1.frame.intersection(window.frame).area }) else { throw error("The capture display is unavailable.") }
            let filter = SCContentFilter(display:display,excludingWindows:content.windows.filter {
                $0.windowID != id && !($0.owningApplication?.processID == window.owningApplication?.processID && $0.title == "Moth capture background")
            })
            filter.includeMenuBar = false
            let configuration = SCStreamConfiguration()
            configuration.sourceRect = window.frame.insetBy(dx:-56,dy:-56).offsetBy(dx:-display.frame.minX,dy:-display.frame.minY)
            configuration.width = 2664; configuration.height = 1744
            configuration.minimumFrameInterval = CMTime(value:1,timescale:60)
            configuration.queueDepth = 5
            configuration.showsCursor = false
            configuration.showMouseClicks = false
            configuration.capturesAudio = false
            configuration.captureMicrophone = false
            configuration.ignoreShadowsSingleWindow = false
            configuration.ignoreShadowsDisplay = false
            configuration.captureResolution = .best
            configuration.preservesAspectRatio = true
            configuration.scalesToFit = false
            let matte = CGColor(red:16/255,green:16/255,blue:16/255,alpha:1)
            configuration.backgroundColor = matte
            let recordingConfiguration = SCRecordingOutputConfiguration()
            recordingConfiguration.outputURL = URL(fileURLWithPath:args[2])
            recordingConfiguration.videoCodecType = .h264
            recordingConfiguration.outputFileType = .mov
            let delegate = RecordingDelegate(started:URL(fileURLWithPath:args[4]))
            let output = SCRecordingOutput(configuration:recordingConfiguration,delegate:delegate)
            let stream = SCStream(filter:filter,configuration:configuration,delegate:nil)
            try stream.addRecordingOutput(output)
            try await stream.startCapture()
            let startDeadline = Date().addingTimeInterval(15)
            while !FileManager.default.fileExists(atPath:delegate.started.path),Date() < startDeadline {
                if let failure = delegate.state().1 { throw failure }
                try await Task.sleep(nanoseconds:20_000_000)
            }
            guard FileManager.default.fileExists(atPath:delegate.started.path) else { throw error("The recorder did not deliver its start event.") }
            try await Task.sleep(nanoseconds:UInt64(seconds*1_000_000_000))
            try await stream.stopCapture()
            let finishDeadline = Date().addingTimeInterval(15)
            while !delegate.state().0,Date() < finishDeadline { try await Task.sleep(nanoseconds:20_000_000) }
            if let failure = delegate.state().1 { throw failure }
            guard delegate.state().0 else { throw error("The recording did not finish writing.") }
            withExtendedLifetime((delegate,output,stream,matte)) {}
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription+"\n").utf8)); exit(1)
        }
    }
    static func error(_ message: String) -> NSError { NSError(domain:"MothWindowRecorder",code:1,userInfo:[NSLocalizedDescriptionKey:message]) }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width*height }
}
