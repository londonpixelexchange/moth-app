#!/bin/bash
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
# Licensed under GNU GPL version 3 or later. See LICENSE.

set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
if [[ ! -x "$ROOT/Build/Moth.app/Contents/MacOS/Moth" ]]; then "$ROOT/build.sh"; fi
python3 -B "$ROOT/scripts/test-privacy.py" "$ROOT/Build/Moth.app"
python3 -B "$ROOT/scripts/test-locales.py" --gui
"$ROOT/test-app.sh"
"$ROOT/test-app.sh" --applescript-only
"$ROOT/test-app.sh" --features-only
"$ROOT/test-app.sh" --renderer-queue-only
"$ROOT/test-app.sh" --updates-only
bash "$ROOT/scripts/test-crash-reporter.sh"
python3 -B "$ROOT/scripts/test-cli-completions.py"
python3 -B "$ROOT/scripts/test-pane-control.py"
python3 -B "$ROOT/scripts/test-detached-sessions.py"
python3 -B "$ROOT/scripts/test-shell-integration.py"
python3 -B "$ROOT/scripts/test-updates.py"
python3 -B "$ROOT/scripts/test-release-artifacts.py"
python3 -B "$ROOT/scripts/test-benchmark-comparison.py"
python3 -B "$ROOT/scripts/test-terminal-comparison.py"
python3 -B "$ROOT/scripts/test-alt-history-comparison.py"
python3 -B "$ROOT/scripts/test-recovery-renderer-comparison.py"
python3 -B "$ROOT/scripts/test-terminal-history-comparison.py"
python3 -B "$ROOT/scripts/test-performance-gate.py"
python3 -B "$ROOT/scripts/test-process-metrics.py"
cat "${MOTH_TEST_RESULT:-$ROOT/TestResults.json}"
"$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift" test --package-path "$ROOT/Vendor/SwiftTerm" --scratch-path "$ROOT/Build/CoreTests" --no-parallel
