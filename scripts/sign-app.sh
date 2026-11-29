#!/bin/bash
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
# Licensed under GNU GPL version 3 or later. See LICENSE.

# Sign the pinned Sparkle distribution from the inside out, then its host.
# Code Sign on Copy does not re-sign Sparkle's nested tools for distribution:
# https://sparkle-project.org/documentation/sandboxing/#code-signing
set -euo pipefail
if [[ $# -lt 1 || $# -gt 2 ]]; then
 echo 'Usage: sign-app.sh APP [DEVELOPER_ID_IDENTITY]' >&2; exit 2
fi
APP="$1"
IDENTITY="${2:-${MOTH_SIGNING_IDENTITY:-Developer ID Application: Thom Vaughan (2DGZBJB93C)}}"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
VERSION="$SPARKLE/Versions/B"
[[ -d "$APP/Contents" && -d "$VERSION" ]] || { echo 'Expected Moth app with pinned Sparkle framework.' >&2; exit 1; }

# Keep each component's own entitlements, including optional Downloader
# sandbox entitlements. Never propagate host entitlements with --deep signing.
for COMPONENT in \
 "$VERSION/XPCServices/Installer.xpc" \
 "$VERSION/XPCServices/Downloader.xpc" \
 "$VERSION/Autoupdate" \
 "$VERSION/Updater.app" \
 "$SPARKLE" \
 "$APP/Contents/MacOS/MothSessionBroker" \
 "$APP"; do
 [[ -e "$COMPONENT" ]] || { echo "Missing signing component: $COMPONENT" >&2; exit 1; }
 codesign --force --sign "$IDENTITY" --timestamp --options runtime \
  --preserve-metadata=entitlements "$COMPONENT"
done
codesign --verify --deep --strict --verbose=2 "$APP"
