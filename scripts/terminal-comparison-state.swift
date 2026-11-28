// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics
let args=CommandLine.arguments
if args.count==3,args[1]=="activate",let pid=Int32(args[2]) {
    NSRunningApplication(processIdentifier:pid)?.activate(options:[.activateIgnoringOtherApps])
}
if args.count==6,args[1]=="watch",let pid=Int32(args[2]),let expectedWindow=Int(args[3]) {
    var samples:[[String:Any]] = [],failures:[String] = []
    let stop=URL(fileURLWithPath:args[5]),deadline=Date().addingTimeInterval(240)
    while !FileManager.default.fileExists(atPath:stop.path),Date()<deadline {
        autoreleasepool {
            let front=NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            let windows=(CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] ?? []).filter { ($0[kCGWindowLayer as String] as? Int)==0 }
            let owner=windows.first?[kCGWindowOwnerPID as String] as? Int32 ?? 0
            let windowID=windows.first?[kCGWindowNumber as String] as? Int ?? 0
            let thermal=ProcessInfo.processInfo.thermalState.rawValue,lowPower=ProcessInfo.processInfo.isLowPowerModeEnabled
            samples.append(["uptime":ProcessInfo.processInfo.systemUptime,"frontPID":front,"topWindowPID":owner,"topWindowID":windowID,"thermalState":thermal,"lowPowerMode":lowPower])
            if front != pid || owner != pid || windowID != expectedWindow { failures.append("Benchmark window lost foreground visibility") }
            if thermal >= 2 { failures.append("Serious or critical thermal throttling") }
            if lowPower { failures.append("Low Power Mode enabled") }
        }
        RunLoop.current.run(until:Date().addingTimeInterval(0.1))
    }
    let result:[String:Any] = ["samples":samples,"failures":Array(Set(failures)).sorted()]
    try! JSONSerialization.data(withJSONObject:result,options:[.sortedKeys]).write(to:URL(fileURLWithPath:args[4]),options:.atomic)
    exit(0)
}
let apps=NSWorkspace.shared.runningApplications.compactMap { app -> [String:Any]? in
    guard let path=app.bundleURL?.path else { return nil }
    return ["pid":app.processIdentifier,"path":path,"active":app.isActive]
}
let windows=(CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] ?? []).filter { ($0[kCGWindowLayer as String] as? Int)==0 }.map { w -> [String:Any] in
    ["pid":w[kCGWindowOwnerPID as String] ?? 0,"id":w[kCGWindowNumber as String] ?? 0,"bounds":w[kCGWindowBounds as String] ?? [:]]
}
let result:[String:Any] = ["apps":apps,"windows":windows,"frontPID":NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0,"thermalState":ProcessInfo.processInfo.thermalState.rawValue,"lowPowerMode":ProcessInfo.processInfo.isLowPowerModeEnabled]
print(String(data:try! JSONSerialization.data(withJSONObject:result,options:[.sortedKeys]),encoding:.utf8)!)
