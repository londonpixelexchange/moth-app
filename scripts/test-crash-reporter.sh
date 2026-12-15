#!/bin/bash
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
# Licensed under GNU GPL version 3 or later. See LICENSE.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MOTH_CRASH_TEST="$(mktemp -d "${TMPDIR:-/tmp}/moth-crash-tests.XXXXXX")"
trap 'rm -rf "$MOTH_CRASH_TEST"' EXIT
cat > "$MOTH_CRASH_TEST/main.swift" <<'SWIFT'
import Foundation

// This fixture compiles the reporter without the application entry point.
func localized(_ source: String) -> String {
    Bundle.main.localizedString(forKey: source, value: source, table: nil)
}

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let id = "11111111-2222-3333-4444-555555555555"
let header: [String: Any] = ["bundleID": "dev.getmoth.Moth", "app_version": "1.2.3", "build_version": "42", "os_version": "macOS test", "timestamp": "private timestamp", "crashReporterKey": "private-machine-key"]
let body: [String: Any] = ["incident": id, "cpuType": "ARM-64", "procPath": "/home/example/Applications/Moth.app", "terminalOutput": "private terminal text", "exception": ["type": "EXC_BREAKPOINT", "signal": "SIGTRAP"], "threads": [["triggered": true, "frames": [["imageIndex": 0, "imageOffset": 123, "symbol": "CircularBufferLineList.copySnapshot(from:)"], ["imageIndex": 999, "symbol": "/home/example/private/file.swift\nframe"]]]], "usedImages": [["CFBundleIdentifier": "dev.getmoth.Moth", "name": "Moth", "uuid": "test-binary-uuid", "arch": "arm64", "path": "/home/example/private/Moth"]]]
func data(_ header: [String: Any], _ body: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: header) + Data([10]) + JSONSerialization.data(withJSONObject: body)
}
func check(_ condition: Bool, _ name: String) {
    guard condition else { fatalError(name) }
    print("Passed: \(name)")
}
let fixture = try data(header, body)
let report = CrashReport.parse(fixture)!
check(report.id == id && report.text.contains("EXC_BREAKPOINT / SIGTRAP") && report.text.contains("Moth + 123: CircularBufferLineList.copySnapshot(from:)") && report.text.contains("test-binary-uuid"), "diagnostic fields and symbolication identity retained")
check(!report.text.contains("/home/") && !report.text.contains("private") && !report.text.contains(id), "private fields and stack paths omitted")
var foreign = header
foreign["bundleID"] = "example.other.app"
check(CrashReport.parse(try data(foreign, body)) == nil, "foreign app rejected")
check(CrashReport.parse(Data("invalid\n{}".utf8)) == nil && CrashReport.parse(Data()) == nil, "malformed input rejected")
check(CrashReport.parse(Data(repeating: 65, count: 8 * 1024 * 1024 + 1)) == nil, "oversized input rejected")
let file = folder.appendingPathComponent("Moth-fixture.ips")
try fixture.write(to: file)
check(CrashReport.latest(in: folder, since: .distantPast, excluding: [])?.id == id, "recent matching report discovered")
check(CrashReport.latest(in: folder, since: .distantPast, excluding: [id]) == nil, "acknowledged report skipped")
check(CrashReport.latest(in: folder, since: Date().addingTimeInterval(60), excluding: []) == nil, "old report excluded")
try FileManager.default.removeItem(at: file)
let target = folder.appendingPathComponent("unrelated.ips")
try fixture.write(to: target)
try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
check(CrashReport.latest(in: folder, since: .distantPast, excluding: []) == nil, "unrelated names and symlinks excluded")
SWIFT
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
"$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc" -target "$(uname -m)-apple-macosx13.0" -sdk "$(xcrun --sdk macosx --show-sdk-path)" -module-cache-path "$MOTH_CRASH_TEST/cache" "$ROOT/Moth/CrashReporter.swift" "$MOTH_CRASH_TEST/main.swift" -o "$MOTH_CRASH_TEST/checks"
"$MOTH_CRASH_TEST/checks" "$MOTH_CRASH_TEST"
