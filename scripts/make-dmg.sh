#!/bin/bash
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
# Licensed under GNU GPL version 3 or later. See LICENSE.

set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
: "${1:?Supply the signed app path}"
: "${2:?Supply the output disk image path}"
APP="$1"
OUTPUT="$2"
trap 'echo "Installer preparation failed." >&2' ERR
codesign --verify --deep --strict "$APP" 2>/dev/null
DMGBUILD="${MOTH_DMGBUILD:-dmgbuild}"
command -v "$DMGBUILD" >/dev/null || {
    echo 'Install dmgbuild or set MOTH_DMGBUILD to its executable path.' >&2
    exit 1
}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/moth-dmg.XXXXXX")
cleanup() {
    rm -rf "$WORK"
}
trap cleanup EXIT
"$DMGBUILD" -s "$ROOT/Packaging/dmg-settings.py" \
    -D "app=$APP" -D "background=$ROOT/Packaging/installer-background.tiff" \
    Moth "$WORK/installer.dmg" >/dev/null 2>&1
python3 -B "$ROOT/scripts/release-artifacts.py" "$APP" --dmg "$WORK/installer.dmg"
mv -f "$WORK/installer.dmg" "$OUTPUT" 2>/dev/null
