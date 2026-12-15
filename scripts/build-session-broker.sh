#!/bin/bash
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
# Licensed under GNU GPL version 3 or later. See LICENSE.
set -euo pipefail
MOTH_BROKER_OUTPUT="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/MothSessionBroker"
MOTH_BROKER_INTERMEDIATES="$DERIVED_FILE_DIR/SessionBroker"
mkdir -p "$MOTH_BROKER_INTERMEDIATES" "$(dirname "$MOTH_BROKER_OUTPUT")"
set --
for MOTH_BROKER_ARCH in $ARCHS; do
 MOTH_BROKER_SLICE="$MOTH_BROKER_INTERMEDIATES/$MOTH_BROKER_ARCH"
 /usr/bin/xcrun --sdk macosx clang -O2 -arch "$MOTH_BROKER_ARCH" \
  -isysroot "$SDKROOT" "-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" \
  "$SRCROOT/Moth/Native/MothSessionBroker.c" "$SRCROOT/Moth/Native/MothSession.c" \
  -lcompression -o "$MOTH_BROKER_SLICE"
 set -- "$@" "$MOTH_BROKER_SLICE"
done
/usr/bin/xcrun lipo -create "$@" -output "$MOTH_BROKER_OUTPUT"
# Xcode signs the containing app after this phase. Standalone builds are
# signed by build.sh or sign-app.sh, including the nested executable.
if [[ "${CODE_SIGNING_ALLOWED:-NO}" == YES && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
 /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --options runtime --timestamp=none "$MOTH_BROKER_OUTPUT"
fi
